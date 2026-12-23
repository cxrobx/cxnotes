import Foundation
import CXNotesKit
import CXNotesRecording
import CXNotesFiling

/// The outcome of the one stop path — `stopRecording()`'s normalised result.
public struct StopOutcome: Equatable, Sendable {
    public var success: Bool
    public var skipped: Bool = false
    public var mode: String?
    public var sessionDir: String?
    public var filepath: String?
    public var duration: Double = 0
    public var systemSize: Int64 = 0
    public var micSize: Int64 = 0
    public var size: Int64 = 0
    public var error: String?

    static let skippedResult = StopOutcome(success: false, skipped: true)
}

extension Coordinator {
    // MARK: initRecorder

    /// Run blocking host work (a `system_profiler`/`pmset` child, a full-file
    /// scan) on a background thread and await it, so the main thread — the
    /// menu bar, the panel, every window — never waits on it.
    nonisolated func offMain<T>(_ work: @escaping () -> T) async -> T {
        let box = UncheckedBox(work)
        return await Task.detached(priority: .userInitiated) { box.value() }.value
    }

    /// Resolve the mic device and slide source hint off the main thread, and
    /// remember them for `initRecorder()`.
    @discardableResult
    func refreshRecorderInputs() async -> RecorderInputs {
        let host = self.host
        let saved = store.string("micDevice").flatMap { $0.isEmpty ? nil : $0 }
        let dual = recordingMode == "dual"
        let slides = store.bool("slideCaptureEnabled")
        let probed = await offMain { () -> (savedOK: Bool, def: String?, pmset: String?) in
            let savedOK = dual ? saved.map { host.verifyInputDevice($0) } ?? false : false
            let def = dual && !savedOK ? host.findDefaultMicrophone() : nil
            return (savedOK, def, dual && slides ? host.pmsetAssertions() : nil)
        }
        var inputs = RecorderInputs()
        if let saved, probed.savedOK { inputs.mic = saved }
        else {
            if let saved, dual { warn("Saved mic device \"\(saved)\" not available (disconnected?), falling back to default") }
            if let def = probed.def { log("Using default microphone: \(def)"); inputs.mic = def }
        }
        if dual && slides {
            let resolved = SlideCapture.resolveAudioSourceBundle(assertions: probed.pmset)
            log("Slide capture: source hint — \(resolved.why)\(resolved.sourceBundle.map { " (\($0))" } ?? "")")
            inputs.slideSourceBundle = resolved.sourceBundle
        }
        resolvedRecorderInputs = inputs
        return inputs
    }

    /// Resolve the mic device name to use: the saved one if it is still
    /// connected, else the default input. Blocking — call via `offMain` or use
    /// `refreshRecorderInputs()`.
    func resolveMicDevice() -> String? {
        if let saved = store.string("micDevice"), !saved.isEmpty {
            if host.verifyInputDevice(saved) { return saved }
            warn("Saved mic device \"\(saved)\" not available (disconnected?), falling back to default")
        }
        if let def = host.findDefaultMicrophone() {
            log("Using default microphone: \(def)")
            return def
        }
        return nil
    }

    /// The slide-capture source hint, read at RECORDING START rather than
    /// cached: which application is making the meeting noise is only knowable
    /// now, and it is the single input that decides what the slide capture is
    /// allowed to look at (invariant #24).
    func slideSourceBundle() -> String? {
        guard store.bool("slideCaptureEnabled") else { return nil }
        // No assertions is a weaker hint, not a failure — the capture still
        // refuses anything it cannot name.
        let resolved = SlideCapture.resolveAudioSourceBundle(assertions: host.pmsetAssertions())
        log("Slide capture: source hint — \(resolved.why)\(resolved.sourceBundle.map { " (\($0))" } ?? "")")
        return resolved.sourceBundle
    }

    /// `initRecorder()` unless a recording is live, starting or still stopping
    /// (invariant #11). Every caller OUTSIDE the start path goes through here,
    /// checked after its own awaits: the state it saw before awaiting is not
    /// the state it acts in (third review, item 1).
    @discardableResult
    func initRecorderIfIdle(_ caller: String) -> Bool {
        guard !isRecorderBusy() else {
            log("\(caller) — skipping initRecorder() while a recording is active, starting or stopping")
            return false
        }
        initRecorder()
        return true
    }

    /// Build the recorders for the current settings. Never called while a
    /// recording is live (invariant #11) — the callers check.
    public func initRecorder() {
        let outputDir = outputDirectory
        RecordingFiles.ensureDirectoryStructure(outputDir)

        var config = RecorderConfig(outputDir: outputDir, micDevice: nil,
                                    systemLabel: store.string("systemLabel") ?? "Remote",
                                    micLabel: store.string("micLabel") ?? "Me",
                                    meetingContext: CXNotesRecording.MeetingContext(
                                        title: storedMeetingContext.title, participants: storedMeetingContext.participants,
                                        agenda: storedMeetingContext.agenda),
                                    slideCaptureEnabled: store.bool("slideCaptureEnabled"),
                                    slideSourceBundle: nil,
                                    callCaptureEnabled: store.bool("callCaptureEnabled"))

        // Always create the single-track recorder (system-only mode).
        recorder = env.makeRecorder(config, false)
        log("Recorder ready, writing to \(outputDir)")

        if recordingMode == "dual" {
            // Never probes here: `refreshRecorderInputs()` (awaited by the
            // start path just before this runs) resolved them off-main.
            if let mic = resolvedRecorderInputs.mic {
                config.micDevice = mic
                config.slideSourceBundle = resolvedRecorderInputs.slideSourceBundle
                // The hang callback is wired at start, with that recording's
                // generation (see `startRecordingWithContext`).
                dualRecorder = env.makeRecorder(config, true)
                log("DualTrackRecorder initialised with mic: \(mic)")
            } else {
                warn("No mic device available - dual mode will fall back to system-only")
                dualRecorder = nil
            }
        } else {
            dualRecorder = nil
        }
    }

    // MARK: Audio-system hang (gotcha #26)

    /// Neither track could open its device at start: coreaudiod has stopped
    /// answering. On 2026-11-20 this froze the whole Mac 53 s later. Stop
    /// through the one stop path (invariant #9) so our captures stop adding to
    /// the pile-up, then offer the fix that clears it without a reboot.
    ///
    /// `generation` is the recording the hang was detected in. Evidence
    /// collection runs for seconds before this is called, so by then that
    /// recording may have been stopped and another started; the stop belongs
    /// to the recording that hung, never to the next one.
    func handleAudioSystemHang(_ hang: AudioHang, generation: Int? = nil) async {
        if let generation, generation != recordingGeneration {
            warn("[startup] ignoring an audio-hang report from an earlier recording")
            return
        }
        error("[startup] audio system hang — stopping and offering a coreaudiod restart")
        _ = await stopRecording("audio-system-hang")
        let (message, detail) = StartupWatchdog.audioHangMessage(hang.evidence)
        let fullDetail = hang.evidence.map { "\(detail)\n\nEvidence saved to \($0.dir)" } ?? detail
        let response = await ui.alert(AlertSpec(style: .warning, message: message, detail: fullDetail,
                                                buttons: ["Restart Audio System", "Not Now"]))
        guard response == 0 else { return }
        // coreaudiod runs as _coreaudiod and ignores SIGTERM when deadlocked, so
        // it needs -9 with admin rights; launchd relaunches it within a second.
        let result = await env.runCommand("/usr/bin/osascript",
                                          ["-e", "do shell script \"/usr/bin/killall -9 coreaudiod\" with administrator privileges"])
        log("[startup] coreaudiod restart exited with \(result.exitCode)")
        if result.exitCode == 0 { showNotification("Audio System Restarted", "Try recording again.") }
    }

    // MARK: Skeleton (invariant #13) and markers (#16)

    /// Write the structured note skeleton beside a dual-track session. The
    /// human jots live notes into `meeting-skeleton.md`; the AI summary still
    /// lands in `notes.md`. Non-fatal: a failure must never abort a recording
    /// that has already started.
    func writeMeetingSkeleton(_ sessionDir: String?, _ context: CXNotesFiling.MeetingContext) {
        guard let sessionDir else { return }
        let md = MeetingTemplate.renderSkeletonMarkdown(context)
        let path = join(sessionDir, "meeting-skeleton.md")
        if FS.writeText(md, to: path) {
            log("Meeting skeleton written: \(path)")
        } else {
            warn("Failed to write meeting skeleton (non-fatal): \(path)")
        }
    }

    /// Append the dropped markers to the skeleton under their own heading.
    /// Idempotent: a reprocess replaces the block rather than stacking a copy.
    func appendMarkersToSkeleton(_ sessionDir: String, _ markers: [Marker]) {
        guard !markers.isEmpty else { return }
        let path = join(sessionDir, "meeting-skeleton.md")
        guard FS.exists(path), let existing = FS.readText(path) else { return }
        let heading = Self.skeletonMarkersHeading
        let block = "\(heading)\n\n\(Markers.renderMarkdown(markers))\n"
        let next: String
        if let r = existing.range(of: heading) {
            next = String(existing[..<r.lowerBound]) + block
        } else {
            next = existing.trimmingTrailingWhitespace() + "\n\n" + block
        }
        if !FS.writeText(next, to: path) { warn("Failed to add markers to skeleton (non-fatal)") }
    }

    /// The session directory of the CURRENT recording, or nil in system-only
    /// mode (same gate as the skeleton, invariant #13).
    func activeSessionDir() -> String? {
        guard let d = dualRecorder, d.isRecording else { return nil }
        return d.sessionDir
    }

    /// Drop a marker on the running recording. Persisted the moment it is
    /// dropped (invariant #16) — a failed write never interrupts capture.
    @discardableResult
    public func dropMarker(_ label: String? = nil) -> (ok: Bool, reason: String?, marker: Marker?) {
        guard isRecordingActive(), let active = liveRecorder else { return (false, "not-recording", nil) }
        let marker = Markers.create(label, startTime: active.startTime, now: scheduler.nowMs())
        activeMarkers = Markers.add(activeMarkers, marker)
        if let dir = activeSessionDir() { Markers.write(dir, activeMarkers) }
        log("Marker dropped at \(marker.offset): \(marker.label)")
        pushPanelState()
        return (true, nil, marker)
    }

    /// Hold the global "drop a marker" shortcut only while recording, so the
    /// combination is free for other apps the rest of the time. Failing to
    /// register is a degraded feature, never a failed recording.
    func registerMarkerShortcut() {
        guard !markerHotKeyHeld else { return }
        let ok = ui.registerMarkerHotKey { [weak self] in
            guard let self else { return }
            let result = self.dropMarker()
            if result.ok, let m = result.marker {
                self.showNotification("Marker dropped", "\(m.offset) — flagged for the summary")
            }
        }
        markerHotKeyHeld = ok
        if !ok { warn("Could not register \(Self.markerShortcut) (in use by another app)") }
    }

    func unregisterMarkerShortcut() {
        guard markerHotKeyHeld else { return }
        ui.unregisterMarkerHotKey()
        markerHotKeyHeld = false
    }

    // MARK: Start

    /// Actually start the recording after context is collected. The context
    /// may be the flat `{title, participants, agenda}` (manual) or the rich
    /// superset from `buildMeetingContext` (1-click calendar confirm). Only the
    /// flat subset is persisted to the store and manifest (invariant #2); the
    /// rich context drives the skeleton.
    public func startRecordingWithContext(_ context: CXNotesFiling.MeetingContext, trigger: String = "unspecified") async {
        log("[Recording] start requested: trigger=\(trigger), mode=\(recordingMode), mic=\"\(store.string("micDevice") ?? "default")\", title=\"\(context.title)\"")

        // A start still in flight, a live recording, AND a stop still draining
        // all count (invariant #11, second review item 1). Checked before the
        // context is saved, so a refused start cannot overwrite the live
        // meeting's context either.
        if isRecorderBusy() {
            warn("[Recording] start ignored — a recording is running, starting or still stopping")
            return
        }
        store.set("meetingContext", context.flatJSON)
        // Claimed before the first await, so concurrent starts are impossible.
        // The token makes the release belong to THIS start: it is released
        // early on success or failure and again by the defer, and a late
        // release must never end a later start's claim (fourth review, item 2).
        startClaimToken += 1
        let startToken = startClaimToken
        startInProgress = true
        defer { endStartInProgress(startToken) }
        // Fresh device answers for this recording, resolved off-main.
        await refreshRecorderInputs()
        // Reinitialise so the recorder picks up the new context.
        recordingGeneration += 1
        let generation = recordingGeneration
        initRecorder()

        // No polling or banners during a recording.
        meetingDetector?.stop()
        calendarSuggester?.stop()
        cachedUpcomingMeetings = []
        closeMeetingBanner(dismiss: false)

        let useDual = recordingMode == "dual" && dualRecorder != nil
        // Markers belong to one recording — never let the previous one bleed in.
        activeMarkers = []

        do {
            if useDual, let dual = dualRecorder {
                // The recorder can restart its own system capture without being
                // asked (the capture exits 4 when its stream dies). When it
                // does, it writes a NEW file, so the level monitor has to follow
                // or the track reads as stalled for the rest of the meeting.
                // Scoped to THIS recording: a callback queued just before a
                // stop must not retarget the next meeting's monitor (third
                // review, item 7).
                dual.onSystemPartChange = { [weak self] file in
                    Task { @MainActor in
                        guard let self, generation == self.recordingGeneration else { return }
                        // Only the recorder's CURRENT part: callbacks can land
                        // out of order, and an older one must not point the
                        // monitor back at a part that has been replaced
                        // (fourth review, item 4).
                        guard self.dualRecorder?.systemCaptureFile == file else { return }
                        self.retargetSystemTrack(file)
                    }
                }
                dual.onAudioSystemHang = { [weak self] hang in
                    Task { @MainActor in await self?.handleAudioSystemHang(hang, generation: generation) }
                }
                let result = try await dual.start(warning: { cxlog.warn($0) })
                endStartInProgress(startToken)
                log("Dual recording started in: \(result.sessionDir ?? "")")
                writeMeetingSkeleton(result.sessionDir, context)
            } else if let single = recorder {
                let result = try await single.start(warning: { cxlog.warn($0) })
                endStartInProgress(startToken)
                currentRecordingPath = result.filepath
                log("Recording started: \(result.filepath ?? "")")
                log("System-only recording — skipping meeting skeleton (no session directory)")
            }

            statusUpdateTimer?.cancel()
            scheduleStatusTick(useDual: useDual)
            updateTrayMenu()
            startLevelMonitor(isDual: useDual)
            registerMarkerShortcut()
            pushPanelState()

            // Prove the capture is real before the meeting gets going. Not
            // awaited: blocking the start on several seconds of waiting would
            // delay the microphone, the one track that has never failed.
            Task { @MainActor [weak self] in await self?.verifyCaptureAtStart() }

            var companion: String?
            if store.get("useSharedTranscript").boolValue != false {
                companion = host.companionProvider()
                if let c = companion { log("[Companion] Detected provider: \(c)") }
            }
            emit("recording:update", ["state": "recording", "mode": .string(useDual ? "dual" : "system"),
                                      "startTime": .number(scheduler.nowMs())])
            if let c = companion { emit("companion-mode-status", ["active": true, "provider": .string(c)]) }
        } catch {
            endStartInProgress(startToken) // so the resumes below see nothing recording
            self.error("Recording did not start: \(error.localizedDescription)")
            startMeetingDetectorIfEnabled()
            startCalendarSuggesterIfEnabled()
            let message = Self.firstLine(error)
            showNotification("Cannot Start Recording", message, isError: true)
            if error.localizedDescription.contains("sox") {
                let choice = await ui.alert(AlertSpec(style: .error, title: "Dependencies Missing", message: "sox is missing",
                                                      detail: "Recording the microphone needs sox.\n\nRun the setup script now?",
                                                      buttons: ["Run Setup", "Install Manually", "Cancel"]))
                if choice == 0 { await runSetupScript() }
                // Homebrew's own formula page: the canonical place to get sox.
                else if choice == 1 { _ = ui.openURL("https://formulae.brew.sh/formula/sox") }
            }
        }
    }

    /// The start is over (live or failed): release any Stop that arrived
    /// during it. Resumed waiters run after the start's synchronous tail, so
    /// they see the finished recording, never a half-started one.
    /// End the start that holds `token`. A no-op for any other (stale) token,
    /// or when that start has already been ended.
    func endStartInProgress(_ token: Int) {
        guard startInProgress, token == startClaimToken else { return }
        startInProgress = false
        let waiters = startCompletionWaiters
        startCompletionWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// The 1 s tick that keeps the tray's timer moving (the JS setInterval).
    func scheduleStatusTick(useDual: Bool) {
        statusUpdateTimer = scheduler.after(ms: 1000) { [weak self] in
            guard let self else { return }
            let active = useDual ? self.dualRecorder : self.recorder
            guard let active, active.isRecording, self.isRecordingActive() else {
                self.statusUpdateTimer = nil
                return
            }
            self.updateTrayMenu()
            self.scheduleStatusTick(useDual: useDual)
        }
    }

    // MARK: Stop — the ONE path (invariant #9)

    /// The single, idempotent stop path. Every trigger — tray, panel, the
    /// settings window, the silence prompt's "Stop & save", the grace-timer
    /// auto-stop, the dead-capture dialog, the audio-hang handler — routes
    /// through here. The in-flight guard makes "user clicks Stop just as the
    /// grace timer fires" harmless: the second caller no-ops.
    @discardableResult
    public func stopRecording(_ reason: String = "unspecified") async -> StopOutcome {
        // A Stop while a start is in flight is honoured, never dropped: wait
        // for the start to finish, then stop what it started. Returning
        // `skipped` here let the start go live with nobody stopping it (third
        // review, item 5).
        if startInProgress && !stopInProgress {
            log("[Recording] stop requested: reason=\(reason) — a start is in flight; stopping once it has finished")
            await withCheckedContinuation { startCompletionWaiters.append($0) }
        }
        log("[Recording] stop requested: reason=\(reason)\(stopInProgress ? " (already stopping — ignored)" : "")\(!stopInProgress && !isRecordingActive() ? " (nothing recording — ignored)" : "")")
        if stopInProgress { return .skippedResult }
        guard isRecordingActive() else {
            // Nothing to stop; still tear down any orphaned prompt/timer.
            closeSilencePrompt(cancelTimer: true)
            return .skippedResult
        }

        stopInProgress = true
        defer { stopInProgress = false; stopFlipped = false }

        // Whichever recorder is ACTUALLY recording — never derived from the
        // stored `recordingMode`, which a settings save can change mid-meeting
        // (the change applies at the next start, invariant #11). Deriving it
        // from the setting stopped the idle recorder and left the dual capture
        // running with nobody to stop it.
        guard let active = liveRecorder else { return .skippedResult }
        let useDual = active.isDual
        // Captured BEFORE the stop so the marker flush cannot race the
        // recorder's own teardown.
        let markerSessionDir = useDual ? active.sessionDir : nil

        // stopLevelMonitor() also tears down the silence watcher + any prompt.
        stopLevelMonitor()
        unregisterMarkerShortcut()

        // The JS flipped isRecording synchronously before the resume calls, or
        // they would no-op and leave detection off. Same effect here.
        stopFlipped = true
        let stopTask = Task { try await active.stop() }

        startMeetingDetectorIfEnabled()
        startCalendarSuggesterIfEnabled()
        statusUpdateTimer?.cancel()
        statusUpdateTimer = nil
        setTrayToolTip("CXNotes")
        updateTrayMenu()

        // Flush markers before processing reads the manifest.
        if let dir = markerSessionDir, !activeMarkers.isEmpty {
            Markers.write(dir, activeMarkers)
            log("Persisted \(activeMarkers.count) marker(s) to \(dir)")
        }
        emit("recording:update", ["state": "stopped"])
        emit("companion-mode-status", ["active": false])
        pushPanelState()

        do {
            let result = try await stopTask.value
            let autoProcess = store.bool("autoProcess")
            if useDual {
                log("Dual recording stopped: \(result.sessionDir ?? "")")
                log("Duration: \(TrayMenu.formatDuration(result.duration))")
                log(String(format: "System: %.2f MB", Double(result.systemSize) / 1_048_576))
                log(String(format: "Mic: %.2f MB", Double(result.micSize) / 1_048_576))
                // A hang-aborted start has no audio to process (gotcha #26).
                if autoProcess && reason != "audio-system-hang", let dir = result.sessionDir {
                    Task { @MainActor [weak self] in await self?.processSession(dir, duration: result.duration) }
                }
                return StopOutcome(success: true, mode: "dual", sessionDir: result.sessionDir, duration: result.duration,
                                   systemSize: result.systemSize, micSize: result.micSize)
            } else {
                log("Recording stopped: \(result.filepath ?? "")")
                log("Duration: \(TrayMenu.formatDuration(result.duration))")
                log(String(format: "Size: %.2f MB", Double(result.size) / 1_048_576))
                if autoProcess, let file = result.filepath {
                    Task { @MainActor [weak self] in await self?.processRecording(file, duration: result.duration) }
                }
                return StopOutcome(success: true, mode: "system", filepath: result.filepath, duration: result.duration,
                                   size: result.size)
            }
        } catch {
            self.error("Recording did not stop cleanly: \(error.localizedDescription)")
            updateTrayMenu()
            emit("recording:update", ["state": "stopped"])
            emit("companion-mode-status", ["active": false])
            showNotification("Recording Error", "Failed to stop: \(error.localizedDescription)", isError: true)
            return StopOutcome(success: false, error: error.localizedDescription)
        }
    }

    /// Tray "Stop Recording" — a thin wrapper over the one stop path.
    func handleStopRecording() async { _ = await stopRecording("tray-menu") }
}

extension String {
    func trimmingTrailingWhitespace() -> String {
        var s = self
        while let last = s.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) { s.unicodeScalars.removeLast() }
        return s
    }
}


/// What `initRecorder()` builds the recorders from that needs a device probe.
struct RecorderInputs: Equatable {
    var mic: String?
    var slideSourceBundle: String?
}
