import Foundation
import CXNotesKit
import CXNotesRecording
import CXNotesFiling
import CXNotesProcessing

/// The settings window's backend: one method per former `ipcMain.handle`
/// settings channel, each a port of that handler's body, returning the SAME
/// JSON shapes `renderer/app.js` consumed. The window is a VIEW — every effect
/// goes through the coordinator's guarded paths (stop is still the one stop
/// path, invariant #9; settings:update still skips `initRecorder()`
/// mid-recording, invariant #11).
@MainActor
public final class AppBackend: @preconcurrency SettingsBackend {
    let c: Coordinator

    public init(coordinator: Coordinator) { self.c = coordinator }

    static func ok(_ extra: [String: JSONValue] = [:]) -> JSONValue { .object(["success": true].merging(extra) { $1 }) }
    static func fail(_ message: String, _ extra: [String: JSONValue] = [:]) -> JSONValue {
        .object(["success": false, "error": .string(message)].merging(extra) { $1 })
    }

    // MARK: Recording controls

    /// `recording:start` — the settings window's direct start, which (as in the
    /// JS) skips the pre-record prompt and keeps the stored context.
    public func startRecording() async -> JSONValue {
        let ctx = c.storedMeetingContext
        await c.startRecordingWithContext(CXNotesFiling.MeetingContext(title: ctx.title, participants: ctx.participants,
                                                                       agenda: ctx.agenda), trigger: "settings-window")
        guard c.isRecordingActive(), let active = c.liveRecorder else { return Self.fail("Recording did not start") }
        c.setTrayToolTip("CXNotes • Recording")
        return active.isDual ? Self.ok(["sessionDir": active.sessionDir.map(JSONValue.string) ?? .null])
                             : Self.ok(["filepath": active.systemCaptureFile.map(JSONValue.string) ?? .null])
    }

    /// `recording:stop` — the guarded stop path owns everything; this only
    /// shapes the result for the window.
    public func stopRecording() async -> JSONValue {
        let r = await c.stopRecording("settings-window")
        guard r.success else {
            var o: [String: JSONValue] = ["success": false, "skipped": .bool(r.skipped)]
            if let e = r.error { o["error"] = .string(e) }
            return .object(o)
        }
        if r.mode == "dual" {
            return Self.ok(["sessionDir": r.sessionDir.map(JSONValue.string) ?? .null, "duration": .number(r.duration),
                            "systemSize": .number(Double(r.systemSize)), "micSize": .number(Double(r.micSize))])
        }
        return Self.ok(["filepath": r.filepath.map(JSONValue.string) ?? .null, "duration": .number(r.duration),
                        "size": .number(Double(r.size))])
    }

    public func getRecordingStatus() async -> JSONValue {
        guard c.isRecordingActive(), let active = c.liveRecorder else { return ["isRecording": false] }
        var o: [String: JSONValue] = ["isRecording": true, "mode": .string(active.isDual ? "dual" : "system"),
                                      "duration": .number(active.durationMs()),
                                      "startTime": active.startTime.map(JSONValue.number) ?? .null]
        if active.isDual { o["tracks"] = .object(active.trackStatuses().mapValues { ["status": .string($0)] }) }
        return .object(o)
    }

    // MARK: Stored recordings

    public func listRecordings() async -> JSONValue {
        let out = c.outputDirectory
        let rows = RecordingsList.build(
            recordingsDir: join(out, "recordings"), processedDir: join(out, "processed"),
            deps: RecordingsList.Dependencies(isPoisoned: { [c] in c.detectPoisonedNote($0) != nil },
                                              hasReusableTranscript: { [c] in c.reusableTranscriptFor($0) != nil }))
        return .array(rows.map(Self.rowJSON))
    }

    static func rowJSON(_ r: RecordingsList.Row) -> JSONValue {
        var o: [String: JSONValue] = [
            "filename": .string(r.filename), "filepath": .string(r.filepath), "size": .number(Double(r.size)),
            "created": .string(JSDate.isoString(r.created)), "modified": .string(JSDate.isoString(r.modified)),
            "isDualTrack": .bool(r.isDualTrack), "transcribed": .bool(r.transcribed), "summarised": .bool(r.summarised),
        ]
        if r.isDualTrack {
            o["processingError"] = r.processingError.map(JSONValue.string) ?? .null
            if let v = r.summaryFailed { o["summaryFailed"] = .bool(v) }
            if let v = r.systemSilent { o["systemSilent"] = .bool(v) }
            if let v = r.canResummarise { o["canResummarise"] = .bool(v) }
            if let m = r.manifest { o["manifest"] = m }
        }
        return .object(o)
    }

    public func getStorageStats() async -> JSONValue {
        let s = RecordingFiles.getStorageStats(c.outputDirectory)
        let summary = RecordingsList.toStorageSummary(RecordingsList.StorageStats(
            totalSize: s.totalSize, totalSizeFormatted: s.totalSizeFormatted, audioSize: s.audioSize,
            audioSizeFormatted: s.audioSizeFormatted, generatedSize: s.generatedSize,
            generatedSizeFormatted: s.generatedSizeFormatted, recordingCount: s.recordingCount,
            transcriptCount: s.transcriptCount, notesCount: s.notesCount))
        return summary.json
    }

    /// `files:delete` — the settings list's delete (permanent, as in the JS;
    /// the panel's delete goes to the Trash).
    public func deleteRecording(_ filename: String) async -> JSONValue {
        let recordingsDir = join(c.outputDirectory, "recordings")
        let processedDir = join(c.outputDirectory, "processed")
        var deleted: [String] = []
        let fm = FileManager.default
        c.log("[Delete] user deleted from the recordings list: \(filename)")
        do {
            if filename.hasSuffix("_session") {
                let sessionPath = join(recordingsDir, filename)
                if FS.exists(sessionPath) {
                    var sessionId = filename.replacingOccurrences(of: "_session", with: "")
                    if let m = JSONFile.read(join(sessionPath, "manifest.json")), let id = m["sessionId"].stringValue {
                        sessionId = id
                    }
                    try fm.removeItem(atPath: sessionPath)
                    deleted.append(filename)
                    let processed = join(processedDir, "\(sessionId)_session")
                    if FS.exists(processed) {
                        try fm.removeItem(atPath: processed)
                        deleted.append("\(sessionId)_session (processed)")
                    }
                }
            } else {
                let base = filename.hasSuffix(".wav") ? String(filename.dropLast(4)) : filename
                for (path, label) in [(join(recordingsDir, filename), filename),
                                      (join(processedDir, "\(base)_transcript.txt"), "\(base)_transcript.txt"),
                                      (join(processedDir, "\(base)_notes.md"), "\(base)_notes.md")] where FS.exists(path) {
                    try fm.removeItem(atPath: path)
                    deleted.append(label)
                }
            }
            return Self.ok(["deletedFiles": .array(deleted.map(JSONValue.string))])
        } catch {
            c.error("IPC files:delete failed: \(error.localizedDescription)")
            return Self.fail(error.localizedDescription)
        }
    }

    public func cleanupOldRecordings() async -> JSONValue {
        let deleted = c.runCleanup()
        return Self.ok(["deletedCount": .number(Double(deleted.count)), "deletedFiles": .array(deleted.map(JSONValue.string)),
                        "freedSpace": 0])
    }

    public func openFile(_ path: String) async -> JSONValue {
        let r = await c.openArtefact(path)
        return r.success ? Self.ok(r.via.map { ["via": .string($0)] } ?? [:]) : Self.fail(r.error ?? "Could not open")
    }

    // MARK: Processing

    public func transcribeRecording(_ wavPath: String) async -> JSONValue {
        do {
            let t = try await c.services.transcribe(wavPath, c.outputDirectory) { [weak c] p in
                c?.onMain { c?.broadcastProgress(wavPath, "Transcribing", p, "Processing audio: \(p)%") }
            }
            return Self.ok(["transcriptPath": .string(t)])
        } catch {
            return Self.fail(error.localizedDescription)
        }
    }

    public func generateNotes(_ transcriptPath: String) async -> JSONValue {
        do {
            let notes = try await c.services.generateNotes(transcriptPath, c.summaryProgress(transcriptPath), c.llmOptions())
            let filed = try await c.fileAndExportNotes(notes, FileOptions(
                title: Coordinator.buildSingleTrackNoteTitle(transcriptPath),
                startTime: Coordinator.getFileStartTime(transcriptPath)))
            return Self.ok(["notesPath": .string(notes), "obsidianPath": filed.obsidianPath.map(JSONValue.string) ?? .null])
        } catch {
            return Self.fail(error.localizedDescription)
        }
    }

    /// `process:full` — a session directory or a flat WAV.
    public func processRecording(_ target: String) async -> JSONValue {
        let out = c.outputDirectory
        do {
            if FS.exists(join(target, "manifest.json")) {
                let t = try await c.services.transcribeSession(target, out, { [weak c] p in
                    c?.onMain { c?.broadcastProgress(target, "Transcribing", p, "Processing dual tracks: \(p)%") }
                }, c.store.get("useSharedTranscript").boolValue != false)
                // Shared with processSession/resummariseSession — an inlined copy
                // once silently skipped the marker folding (invariant #16).
                let r = try await c.summariseAndFileSession(target, t.mergedTranscript)
                c.broadcastComplete()
                return Self.ok(["mergedTranscript": .string(t.mergedTranscript), "notesPath": .string(r.notesPath),
                                "obsidianPath": r.obsidianPath.map(JSONValue.string) ?? .null])
            }
            let transcript = try await c.services.transcribe(target, out) { [weak c] p in
                c?.onMain { c?.broadcastProgress(target, "Transcribing", p, "Processing audio: \(p)%") }
            }
            c.broadcastProgress(target, "Summarising", 0, "Generating notes...")
            let notes = try await c.services.generateNotes(transcript, c.summaryProgress(target), c.llmOptions())
            let filed = try await c.fileAndExportNotes(notes, FileOptions(
                title: Coordinator.buildSingleTrackNoteTitle(transcript), startTime: Coordinator.getFileStartTime(target)))
            c.broadcastComplete()
            return Self.ok(["transcriptPath": .string(transcript), "notesPath": .string(notes),
                            "obsidianPath": filed.obsidianPath.map(JSONValue.string) ?? .null])
        } catch {
            c.error("IPC process:full failed: \(error.localizedDescription)")
            c.broadcastComplete(error.localizedDescription)
            return Self.fail(error.localizedDescription)
        }
    }

    public func reprocessSession(_ sessionDir: String) async -> JSONValue {
        guard FS.exists(sessionDir) else { return Self.fail("Session directory not found") }
        let manifestPath = join(sessionDir, "manifest.json")
        guard FS.exists(manifestPath) else { return Self.fail("Session manifest not found") }
        // Clear the previous error before retrying.
        if var m = JSONFile.read(manifestPath), var p = m["processing"].objectValue {
            p.removeValue(forKey: "error")
            p.removeValue(forKey: "failedAt")
            m["processing"] = .object(p)
            JSONFile.write(m, to: manifestPath)
        }
        Task { @MainActor [c] in await c.processSession(sessionDir) }
        return Self.ok()
    }

    /// Notes only, from the existing transcript. Returns `needsFullReprocess`
    /// rather than silently escalating to a surprise hour-long job.
    public func resummariseSession(_ sessionDir: String) async -> JSONValue {
        guard FS.exists(sessionDir) else { return Self.fail("Session directory not found") }
        guard FS.exists(join(sessionDir, "manifest.json")) else { return Self.fail("Session manifest not found") }
        guard let merged = c.reusableTranscriptFor(sessionDir) else {
            return Self.fail("No usable transcript for this session — a full reprocess is required.",
                             ["needsFullReprocess": true])
        }
        Task { @MainActor [c] in await c.resummariseSession(sessionDir, merged) }
        return Self.ok()
    }

    public func getProcessingStatus() async -> JSONValue { c.processingState }

    // MARK: Audio

    public func listInputDevices() async -> JSONValue {
        let host = c.host
        return .array(await c.offMain { host.listInputDevices() }.map {
            ["name": .string($0.name), "channels": .number(Double($0.channels)), "sampleRate": .string($0.sampleRate),
             "transport": .string($0.transport), "isDefault": .bool($0.isDefault)]
        })
    }

    public func runPreflight() async -> JSONValue {
        var checks: [JSONValue] = []
        func check(_ name: String, _ pass: Bool, _ message: String) {
            checks.append(["name": .string(name), "pass": .bool(pass), "message": .string(message)])
        }
        let soxOk = c.host.resolveBinary("sox") != nil
        check("sox", soxOk, soxOk ? "sox is installed and available" : "sox not found. Install with: brew install sox")

        let sck = await c.host.checkSck()
        if sck.available && sck.permitted == true {
            check("System Audio", true, "ScreenCaptureKit — system audio capture ready")
        } else if sck.available && sck.permitted == false {
            check("System Audio", false, "Screen Recording permission required. Open System Settings > Privacy & Security > Screen Recording.")
        } else {
            check("System Audio", false, "ScreenCaptureKit unavailable: \(sck.reason ?? "unknown"). Requires macOS 13 or later.")
        }

        if c.recordingMode == "dual" {
            if let mic = await c.refreshRecorderInputs().mic { check("Microphone", true, "Mic device: \(mic)") }
            else { check("Microphone", false, "No microphone detected. Check System Preferences > Sound.") }
        }

        // Parakeet is the default backend; either passing means transcription
        // works. Resolved as the transcriber runs it: a standalone
        // parakeet-mlx counts as well as uv (third review, item 14).
        let parakeet = c.host.findParakeetRunner()
        let whisper = c.host.verifyWhisper()
        let message: String
        if let parakeet {
            message = whisper.installed ? "Parakeet ready (whisper.cpp fallback also available)" : "Parakeet ready (\(parakeet.lastPathComponent))"
        } else if whisper.installed {
            message = "whisper.cpp binary and model found (no parakeet-mlx or uv, so no Parakeet)"
        } else {
            message = whisper.error ?? "No transcriber found. Install uv (brew install uv) or whisper.cpp"
        }
        check("Transcription", parakeet != nil || whisper.installed, message)

        let s = Dependencies.resolveSummariser(c.host.providerAvailability())
        check("AI Summarisation", s.ok, s.ok ? "\(s.label ?? "") available for note generation"
                                             : "No AI provider found. Install one of:\n\(c.providerInstallLines())")
        return .array(checks)
    }

    // MARK: Settings

    /// `settings:get` — EVERYTHING the window reads. A key missing here reads
    /// as unchecked and is written back as false on the next save, which
    /// silently switched slide capture off on every save until 2026-09-25.
    public func getSettings() async -> JSONValue {
        let s = c.store
        var o = c.startupLaunch.getSettings().json.objectValue ?? [:]
        for key in ["outputDirectory", "retentionDays", "autoProcess", "recordingMode", "micDevice", "systemLabel",
                    "micLabel", "meetingContext", "meetingDetectionEnabled", "calendarSuggestionsEnabled",
                    "calendarAutoTemplateEnabled", "calendarLeadTimeMinutes", "calendarDenylist", "calendarSource",
                    "cxmailCalendarMinConfidence", "silenceAutoStopEnabled", "silenceAutoStopMinutes",
                    "vaultAutoFilingEnabled", "vaultFilingRules"] {
            o[key] = s.get(key)
        }
        o["slideCaptureEnabled"] = .bool(s.get("slideCaptureEnabled").boolValue == true)
        o["callCaptureEnabled"] = .bool(s.get("callCaptureEnabled").boolValue == true)
        o["llmProvider"] = .string(LLMProviders.normalisePreference(s.string("llmProvider")))
        o["llmProviderStrict"] = .bool(s.get("llmProviderStrict").boolValue == true)
        o["llmModels"] = s.get("llmModels").objectValue != nil ? s.get("llmModels") : [:]
        // Shipped so the UI can label each option installed / not found.
        o["llmProviders"] = c.describeProviders()
        o["windowTransparency"] = .number(Glass.normaliseTransparency(s.get("windowTransparency")))
        // getVaultDirectory() (not store.get) so the window triggers and then
        // shows the one-time detection rather than a blank field (#17).
        let vault = c.getVaultDirectory()
        o["vaultDirectory"] = .string(vault ?? "")
        o["vaultStatus"] = Self.vaultStatusJSON(VaultLocator.describe(vault))
        return .object(o)
    }

    static func vaultStatusJSON(_ d: VaultLocator.Description) -> JSONValue {
        ["path": d.path.map(JSONValue.string) ?? .null, "configured": .bool(d.configured), "exists": .bool(d.exists),
         "isObsidianVault": .bool(d.isObsidianVault)]
    }

    /// Preview a dial position on every window WITHOUT persisting it — the
    /// window saves once, on release, through `settings:update`.
    public func previewGlass(_ transparency: Double) {
        c.ui.applyGlass(Glass.normaliseTransparency(transparency))
    }

    /// `settings:update` — through `SettingsSchema.coerceSettings`; a rejected
    /// value leaves the stored one alone.
    public func updateSettings(_ patch: JSONValue) async -> JSONValue {
        let result = SettingsSchema.coerceSettings(patch, providerIds: LLMProviders.ids)
        let accepted = result.accepted
        // The OS login item as it was, to put back if the save fails below.
        let loginItemBefore = readLoginItem()
        do {
            // Verify registration before saving any of the patch, so an OS
            // failure cannot leave a stored switch claiming startup is enabled.
            if let v = accepted["launchAtStartup"] { try c.startupLaunch.setEnabled(json: v) }
        } catch {
            // Registration can succeed and its verification read then throw:
            // put the OS back as it was, as for a failed save (fourth review,
            // item 8).
            let message = error.localizedDescription + restoreLoginItem(loginItemBefore)
            c.error("IPC settings:update failed: \(message)")
            return Self.fail(message)
        }
        // One write for the whole patch; a save that did not reach the disk
        // is reported as one (main.js: store.set threw → ipcFail), and none of
        // its side effects are applied.
        if !accepted.isEmpty && !c.store.set(accepted) {
            // The save failed, so the OS must not keep a change the settings
            // never recorded (third review, item 13).
            let rollback = accepted["launchAtStartup"] != nil ? restoreLoginItem(loginItemBefore) : ""
            let message = "Could not save settings to \(c.store.path)" + rollback
            c.error("IPC settings:update failed: \(message)")
            return Self.fail(message)
        }
        if !result.rejected.isEmpty { c.warn("settings:update ignored invalid: \(result.rejected.joined(separator: ", "))") }
        if !result.unknown.isEmpty { c.warn("settings:update ignored unknown: \(result.unknown.joined(separator: ", "))") }
        c.applySettingsSideEffects(accepted)
        return .object((c.startupLaunch.getSettings().json.objectValue ?? [:]).merging(["success": true]) { $1 })
    }

    /// The OS login item's state, or nil when it cannot be read. "Unreadable"
    /// is not "disabled": treating it as false skipped a needed rollback, or
    /// unregistered an item that had been on (fifth review, item 7).
    func readLoginItem() -> Bool? {
        let state = c.startupLaunch.getSettings()
        guard state.launchAtStartupAvailable, state.launchAtStartupStatus != "error" else { return nil }
        return state.launchAtStartup
    }

    static let loginItemUnverified =
        " Launch on startup could not be confirmed as it was — check System Settings › General › Login Items."

    /// Put the OS login item back after a save that did not reach the disk.
    /// Returns "" when the item is known to be as it was, else a sentence to
    /// append to the reported error, so a mismatch between the login item and
    /// the settings is never silent (fourth review, item 8). Never changes the
    /// item toward a state that could not be read.
    @discardableResult
    func restoreLoginItem(_ before: Bool?) -> String {
        guard c.startupLaunch.available else { return "" }
        guard let before else { return Self.loginItemUnverified }
        // The target is KNOWN, so an unreadable current state is no reason
        // not to restore it: write it and verify. Skipping on a transient
        // read error left a deliberately-on item off (sixth review, item 6).
        if let now = readLoginItem(), now == before { return "" }
        do { try c.startupLaunch.setEnabled(before) }
        catch { c.error("Could not restore launch on startup after a failed save: \(error.localizedDescription)") }
        return readLoginItem() == before ? "" : Self.loginItemUnverified
    }

    public func resetSettings() async -> JSONValue {
        let loginItemBefore = readLoginItem()
        do {
            if c.startupLaunch.available { try c.startupLaunch.setEnabled(SettingsStore.launchAtStartupDefault) }
            guard c.store.clear() else {
                let rollback = restoreLoginItem(loginItemBefore)
                let message = "Could not reset settings in \(c.store.path)" + rollback
                c.error("IPC settings:reset failed: \(message)")
                return Self.fail(message)
            }
            try c.startupLaunch.initialise()
            // Apply the restored defaults to the running app exactly as a save
            // would — glass, detector, suggester, vault profile, recorder.
            // Clearing the store alone left the live windows, detector and
            // suggester in their old state until a relaunch (inherited from
            // main.js; second review, item 14).
            let restored = ["meetingDetectionEnabled", "calendarSuggestionsEnabled", "calendarSource",
                            "windowTransparency", "vaultProfile", "silenceAutoStopEnabled", "silenceAutoStopMinutes"]
            var defaults: [String: JSONValue] = [:]
            for key in restored { defaults[key] = c.store.get(key) }
            c.applySettingsSideEffects(defaults)
            return Self.ok()
        } catch {
            let message = error.localizedDescription + restoreLoginItem(loginItemBefore)
            c.error("IPC settings:reset failed: \(message)")
            return Self.fail(message)
        }
    }

    // MARK: Calendar

    public func getCalendarPermissionState() async -> JSONValue {
        .string(c.calendarSuggester?.getPermissionState().rawValue ?? CalendarPermission.notDetermined.rawValue)
    }

    /// Through the SAME source instance the suggester polls — the grant is
    /// keyed to one signature (invariant #7, gotcha #7).
    public func requestCalendarPermission() async -> JSONValue {
        guard let s = c.calendarSuggester else { return ["state": .string(CalendarPermission.notDetermined.rawValue)] }
        let state = await s.getSource().ensurePermission()
        return ["state": .string(state.rawValue)]
    }

    public func openCalendarPrivacySettings() {
        _ = c.ui.openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
    }

    // MARK: Host system

    public func checkDependencies() async -> JSONValue {
        let s = await c.checkDependencies()
        return ["sox": .bool(s.sox), "parakeet": .bool(s.parakeet), "whisper": .bool(s.whisper),
                "transcription": .bool(s.transcription), "codex": .bool(s.codex), "systemAudio": .bool(s.systemAudio),
                "mic": .bool(s.mic)]
    }

    public func getVersion() -> String { c.env.version }

    public func openOutputDirectory() { _ = c.ui.openPath(c.outputDirectory) }

    public func chooseOutputDirectory() async -> JSONValue {
        guard let p = await c.ui.chooseDirectory(title: "Choose Output Folder", defaultPath: c.outputDirectory,
                                                 button: "Choose Folder") else { return ["canceled": true] }
        return ["canceled": false, "path": .string(p)]
    }

    public func chooseVaultDirectory() async -> JSONValue {
        // Default into the current vault, else Documents — where Obsidian
        // itself proposes creating vaults.
        let current = c.getVaultDirectory()
        let start = current.flatMap { FS.exists($0) ? $0 : nil } ?? join(c.env.paths.home, "Documents")
        guard let p = await c.ui.chooseDirectory(title: "Choose Obsidian Vault Folder", defaultPath: start,
                                                 button: "Choose Vault") else { return ["canceled": true] }
        // Whether it carries `.obsidian`, so the UI can warn without blocking.
        return ["canceled": false, "path": .string(p), "status": Self.vaultStatusJSON(VaultLocator.describe(p))]
    }

    public func detectVaultDirectory() async -> JSONValue {
        let detected = c.env.detectVault([c.env.paths.legacyVaultDirectory])
        return ["path": detected.map(JSONValue.string) ?? .null, "status": Self.vaultStatusJSON(VaultLocator.describe(detected))]
    }

    public func requestScreenCapturePermission() async -> JSONValue {
        let sck = await c.host.checkSck()
        if sck.available && sck.permitted == true { return ["success": true, "message": "Permission already granted"] }
        if !sck.available { return ["success": false, "message": .string(sck.reason ?? "ScreenCaptureKit not available")] }
        let r = await c.ui.alert(AlertSpec(
            style: .info, title: "Screen Recording Permission Required",
            message: "CXNotes needs Screen Recording permission to capture system audio.",
            detail: "This is the only way CXNotes can record the other side of a call.\n\n"
                + "Click \"Open System Settings\" to grant permission, then restart the app.",
            buttons: ["Open System Settings", "Cancel"]))
        if r == 0 { _ = c.ui.openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") }
        return ["success": false, "message": "Permission not yet granted"]
    }

    public func confirmAction(_ options: JSONValue) async -> Bool {
        let r = await c.ui.alert(AlertSpec(
            style: options["destructive"].boolValue == true ? .warning : .info,
            title: options["title"].stringValue ?? "Confirm", message: options["message"].stringValue ?? "Are you sure?",
            detail: options["detail"].stringValue ?? "",
            buttons: [options["confirmLabel"].stringValue ?? "Continue", options["cancelLabel"].stringValue ?? "Cancel"]))
        return r == 0
    }

    // MARK: Push channels

    public func subscribe(_ handler: @escaping (String, JSONValue) -> Void) -> UUID {
        let id = UUID()
        c.eventHandlers[id] = handler
        return id
    }

    public func unsubscribe(_ token: UUID) { c.eventHandlers.removeValue(forKey: token) }
}

extension Coordinator {
    /// The side effects of `settings:update`: each applies a setting to
    /// something already running, so it takes hold without a restart.
    public func applySettingsSideEffects(_ accepted: [String: JSONValue]) {
        func changed(_ k: String) -> Bool { accepted[k] != nil }

        if changed("meetingDetectionEnabled"), let d = meetingDetector {
            if accepted["meetingDetectionEnabled"]?.boolValue == true { startMeetingDetectorIfEnabled() }
            else { d.stop(); closeMeetingBanner(dismiss: false) }
        }
        if changed("calendarSuggestionsEnabled"), let s = calendarSuggester {
            if accepted["calendarSuggestionsEnabled"]?.boolValue == true { startCalendarSuggesterIfEnabled() }
            else {
                s.stop()
                cachedUpcomingMeetings = []
                updateTrayMenu()
            }
        }
        // Bounce the suggester so a new source takes effect now (#11 untouched).
        if changed("calendarSource"), let s = calendarSuggester, store.bool("calendarSuggestionsEnabled"), !isRecordingActive() {
            s.stop()
            startCalendarSuggesterIfEnabled()
        }
        if changed("windowTransparency") { ui.applyGlass(Glass.normaliseTransparency(store.get("windowTransparency"))) }
        if changed("callCaptureEnabled"), accepted["callCaptureEnabled"]?.boolValue == true { env.requestCallAudioAccess() }
        if changed("vaultProfile") { _ = VaultProfile.setActive(store.get("vaultProfile")) }

        // Live-apply silence settings to an in-flight watcher.
        if silenceWatcher != nil {
            if changed("silenceAutoStopMinutes"), let isDual = liveRecorder?.isDual {
                // The Swift watcher's threshold is immutable, so a new one is
                // armed with the new value — its streak restarts, which errs on
                // the side of recording longer.
                armSilenceWatcher(isDual: isDual, minutes: SettingsSchema.clampSilenceMinutes(accepted["silenceAutoStopMinutes"]))
            }
            // Disabled mid-recording: tear the watcher and any prompt down.
            if accepted["silenceAutoStopEnabled"]?.boolValue == false {
                closeSilencePrompt(cancelTimer: true)
                silenceWatcher = nil
            }
        } else if accepted["silenceAutoStopEnabled"]?.boolValue == true, levelMonitor != nil, isRecordingActive(),
                  let isDual = liveRecorder?.isDual {
            // Enabled mid-recording (a save, or a reset restoring the default):
            // arm it now, as the start would have. Without this the switch read
            // on while nothing watched the meeting (third review, item 13).
            armSilenceWatcher(isDual: isDual, minutes: SettingsSchema.clampSilenceMinutes(store.get("silenceAutoStopMinutes")))
        }

        // Reinitialising mid-recording would orphan the live captures, so it is
        // deferred to the next start (invariant #11).
        initRecorderIfIdle("settings:update")
    }
}
