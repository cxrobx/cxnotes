import Foundation
import CXNotesKit
import CXNotesRecording
import CXNotesFiling

extension Coordinator {
    // MARK: Dependency check

    /// Probe the host for everything recording and processing need, log the
    /// same console block main.js did, and remember the result.
    @discardableResult
    public func checkDependencies(print: ((String) -> Void)? = nil) async -> DependencyReport {
        let out: (String) -> Void = print ?? { cxlog.info($0) }
        out("\n=== Checking Dependencies ===")
        var status = DependencyReport()
        status.lastChecked = scheduler.nowMs()

        // NOT `which sox` — a Dock-launched app has no Homebrew on its PATH,
        // so that reports "missing" everywhere but the machine that built the
        // app (gotcha #14, invariant #20).
        out("Checking sox...")
        if let sox = host.resolveBinary("sox") {
            out("sox found at: \(sox)")
            status.sox = true
        } else {
            out("sox not found (searched PATH, Homebrew and /usr/local/bin)")
        }

        // Parakeet is the DEFAULT transcriber; counting whisper alone made
        // every Parakeet-only machine look broken (gotcha #18). Resolved the
        // way the transcriber runs it — a standalone `parakeet-mlx`, else
        // `uvx` — so the check and the run cannot disagree (third review, 14).
        out("\nChecking Parakeet...")
        let parakeet = host.findParakeetRunner()
        status.parakeet = parakeet != nil
        out(parakeet.map { "Parakeet runner found at: \($0)" }
            ?? "neither parakeet-mlx nor uvx found — Parakeet unavailable, whisper.cpp would be the only transcriber")

        out("\nChecking whisper.cpp...")
        let whisper = host.verifyWhisper()
        status.whisper = whisper.installed
        if whisper.installed {
            out("whisper binary found at: \(whisper.binaryPath ?? "")")
            out("whisper model found at: \(whisper.modelPath ?? "")")
        } else {
            out("whisper.cpp not found: \(whisper.error ?? "")")
        }
        status.transcription = status.parakeet || status.whisper

        // ScreenCaptureKit — the only route (invariant #1).
        out("\nChecking system audio capture...")
        let sck = await host.checkSck()
        let audio = Dependencies.resolveSystemAudio(sckAvailable: sck.available, sckPermitted: sck.permitted)
        status.systemAudio = audio.ok
        out("System audio: \(audio.reason)")

        out("\nChecking microphone...")
        let mode = recordingMode
        let configured = mode == "dual" ? store.string("micDevice").flatMap { $0.isEmpty ? nil : $0 } : nil
        let host = self.host
        let probed = await offMain { () -> (verifies: Bool, def: String?) in
            (configured.map { host.verifyInputDevice($0) } ?? false,
             mode == "dual" && configured == nil ? host.findDefaultMicrophone() : nil)
        }
        let mic = Dependencies.resolveMicrophone(
            mode: mode, configuredDevice: configured,
            deviceVerifies: probed.verifies,
            defaultDeviceName: probed.def)
        status.mic = mic.ok
        out(mic.detail)

        // Any registered provider counts, Ollama included — never judged by
        // Codex/Claude alone. `codex` keeps its old name for the UI.
        out("\nChecking AI summarisation...")
        let summariser = Dependencies.resolveSummariser(host.providerAvailability())
        status.codex = summariser.ok
        out("AI summarisation: \(summariser.ok ? "available (\(summariser.label ?? ""))" : "not found")")

        out("\n\(Dependencies.summariseToConsole(status.dependencyStatus))\n")
        dependenciesStatus = status
        return status
    }

    /// Report what is installed, and offer to fix what is not.
    func showDependencyStatus() async {
        let status = await checkDependencies()
        let d = Dependencies.describeDependencyStatus(status.dependencyStatus, providerInstallLines: providerInstallLines())
        updateTrayMenu()
        let response = await ui.alert(AlertSpec(style: d.type == "info" ? .info : .warning, title: d.title,
                                                message: d.message, detail: d.detail, buttons: d.buttons))
        if response == 0 && d.canRunSetup { await runSetupScript() }
    }

    /// Hand setup to Terminal, where the user can watch and answer it. A dev
    /// run uses the repo's setup.sh; a packaged app the bundled
    /// setup-packaged.sh via `bash` (gotcha #18).
    func runSetupScript() async {
        let command = Dependencies.resolveSetupCommand(isPackaged: env.isPackaged, repoDir: env.repoDir ?? "",
                                                       resourcesPath: env.resourcesPath)
        let script = Dependencies.buildSetupTerminalScript(command)
        let result = await env.runCommand("/usr/bin/osascript", ["-e", script])
        if result.exitCode != 0 {
            error("Could not hand setup to Terminal: \(result.stderr)")
            _ = await ui.alert(AlertSpec(style: .error, title: "Cannot Run Setup",
                                         message: "Cannot Run Setup", detail: Dependencies.setupFallbackMessage(command)))
            return
        }
        showNotification("Setup Started", "The setup script is running in Terminal. Follow the instructions there.")
    }

    /// The launch-time "Setup Required" welcome, judged across BOTH
    /// transcription backends.
    func showWelcomeIfNeeded(_ deps: DependencyReport) async {
        guard !deps.sox || !deps.transcription else { return }
        let detail = "Some things CXNotes needs are not installed. Run the setup script now?\n\n"
            + "This will install:\n- sox (audio recording)\n- Parakeet via uv (transcription; whisper.cpp as fallback)\n\n"
            + "AI summarisation installs separately — any one of:\n\(providerInstallLines("- "))"
        let r = await ui.alert(AlertSpec(style: .info, title: "Welcome to CXNotes", message: "Setup Required", detail: detail,
                                         buttons: ["Run Setup", "Check Status", "Skip"]))
        if r == 0 { await runSetupScript() } else if r == 1 { await showDependencyStatus() }
    }

    // MARK: Storage + retention

    func showStorageStats() {
        let s = RecordingFiles.getStorageStats(outputDirectory)
        log("Storage Statistics:")
        log("Total Size: \(s.totalSizeFormatted)")
        log("Audio: \(s.audioSizeFormatted)")
        log("AI Output: \(s.generatedSizeFormatted)")
        log("Recordings: \(s.recordingCount)")
        log("Transcripts: \(s.transcriptCount)")
        log("Notes: \(s.notesCount)")
        showNotification("Storage Stats",
                         "Total: \(s.totalSizeFormatted)\nAudio: \(s.audioSizeFormatted)\nAI Output: \(s.generatedSizeFormatted)")
    }

    /// Expire audio past the retention window — audio only, never notes.
    @discardableResult
    func runCleanup() -> [String] {
        let deleted = RecordingFiles.cleanupOldRecordings(outputDirectory, retentionDays: store.double("retentionDays") ?? 7)
        log("Cleanup complete. Deleted \(deleted.count) old recordings.")
        if !deleted.isEmpty { log("Deleted files: \(deleted)") }
        return deleted
    }

    // MARK: Lifecycle

    /// App ready (`app.whenReady()`).
    public func launch() async {
        log("CXNotes starting...")
        log("Version: \(env.version)")
        log("Recording mode: \(recordingMode)")

        // The vault profile is read at start-up; the pure filing and naming
        // modules take it from VaultProfile.active, never a literal.
        _ = VaultProfile.setActive(store.get("vaultProfile"))

        do {
            let s = try startupLaunch.initialise()
            log("Launch on startup: \(s.launchAtStartupStatus)")
        } catch {
            // Startup registration must never prevent the app from running.
            self.error("Could not configure launch on startup: \(error.localizedDescription)")
        }

        await refreshRecorderInputs()
        // A recording may have started while the probe above ran (the tray is
        // live from the first instant); rebuilding now would replace its
        // recorder and Stop would lose it (third review, item 1).
        initRecorderIfIdle("launch")
        let deps = await checkDependencies()
        updateTrayMenu()
        runCleanup()
        initMeetingAndCalendar()
        log("CXNotes ready. Click the menu bar icon to start recording.")
        await showWelcomeIfNeeded(deps)
    }

    /// `before-quit`: stop the pollers, release the hotkey, kill any live
    /// capture (main.js called `cleanup()`, not the stop path — a quit keeps
    /// the session on disk unprocessed), then drain every child (invariant
    /// #21): terminate → grace → kill. Always returns.
    public func shutdown() async {
        log("App quitting, cleaning up...")
        meetingDetector?.stop()
        calendarSuggester?.stop()
        closeMeetingBanner(dismiss: false)
        closeMenubarPanel()
        unregisterMarkerShortcut()
        stopLevelMonitor()
        if let r = recorder, r.isRecording {
            log("Stopping active system recording...")
            r.cleanup()
        }
        if let d = dualRecorder, d.isRecording {
            log("[Recording] stop requested: reason=app-quit — \(d.sessionDir ?? "session") is kept on disk, not processed")
            d.cleanup()
        }
        let result = await env.drainProcesses()
        log("Cleaned up \(result.termed) child process(es), \(result.killed) needed SIGKILL.")
    }
}
