import XCTest
import CXNotesKit
@testable import CXNotesApp

/// A `SettingsBackend` that records every call and answers from canned JSON.
final class FakeSettingsBackend: SettingsBackend {
    var calls: [String] = []
    var patches: [JSONValue] = []
    var previews: [Double] = []
    var confirmAnswer = true
    var confirmOptions: [JSONValue] = []
    var handler: ((String, JSONValue) -> Void)?
    var unsubscribed: [UUID] = []

    var settings: JSONValue = [
        "outputDirectory": "/Users/someone/CXNotes",
        "retentionDays": 7,
        "autoProcess": true,
        "recordingMode": "dual",
        "micDevice": .null,
        "systemLabel": "Remote",
        "micLabel": "Me",
        "meetingDetectionEnabled": true,
        "calendarSuggestionsEnabled": false,
        "calendarAutoTemplateEnabled": false,
        "calendarLeadTimeMinutes": 2,
        "calendarDenylist": ["Lunch", "Gym"],
        "silenceAutoStopEnabled": true,
        "silenceAutoStopMinutes": 5,
        "vaultAutoFilingEnabled": true,
        "slideCaptureEnabled": false,
        "callCaptureEnabled": false,
        "llmProvider": "auto",
        "llmProviderStrict": false,
        "llmModels": ["alpha": "alpha-large"],
        "llmProviders": [
            ["id": "alpha", "label": "Alpha", "kind": "cloud", "defaultModel": "a-1", "install": "Install Alpha.", "available": true],
            ["id": "beta", "label": "Beta", "kind": "local", "defaultModel": "b-1", "install": "Install Beta.", "available": false],
        ],
        "windowTransparency": 0.5,
        "vaultDirectory": "/Users/someone/Vault",
        "vaultStatus": ["path": "/Users/someone/Vault", "configured": true, "exists": true, "isObsidianVault": true],
        "launchAtStartup": false,
        "launchAtStartupAvailable": true,
        "launchAtStartupStatus": "not-registered",
        "launchAtStartupError": "",
    ]
    var updateResult: JSONValue = ["success": true, "launchAtStartup": true, "launchAtStartupAvailable": true,
                                   "launchAtStartupStatus": "enabled", "launchAtStartupError": ""]
    var recordings: JSONValue = [
        ["filename": "2026-08-01_10-00-00_session", "filepath": "/r/2026-08-01_10-00-00_session", "size": 1024,
         "created": "2026-08-01T10:00:00Z", "isDualTrack": true, "transcribed": true, "summarised": true,
         "canResummarise": true],
        ["filename": "2026-07-01_09-00-00.wav", "filepath": "/r/2026-07-01_09-00-00.wav", "size": 2048,
         "created": "2026-07-01T09:00:00Z", "isDualTrack": false, "transcribed": false, "summarised": false],
    ]
    var preflight: JSONValue = [["name": "sox", "pass": true, "message": "sox is installed and available"]]
    var resummariseResult: JSONValue = ["success": true]
    var processResult: JSONValue = ["success": true]

    func startRecording() async -> JSONValue { calls.append("recording:start"); return ["success": true] }
    func stopRecording() async -> JSONValue { calls.append("recording:stop"); return ["success": true] }
    func getRecordingStatus() async -> JSONValue { calls.append("recording:status"); return ["isRecording": false] }
    func listRecordings() async -> JSONValue { calls.append("files:list"); return recordings }
    func getStorageStats() async -> JSONValue {
        calls.append("files:stats"); return ["totalSizeFormatted": "3 KB", "recordingsCount": 2]
    }
    func deleteRecording(_ filename: String) async -> JSONValue {
        calls.append("files:delete:\(filename)"); return ["success": true, "deletedFiles": [.string(filename)]]
    }
    func cleanupOldRecordings() async -> JSONValue {
        calls.append("files:cleanup"); return ["success": true, "deletedCount": 3, "deletedFiles": []]
    }
    func openFile(_ path: String) async -> JSONValue { calls.append("files:open:\(path)"); return ["success": true] }
    func transcribeRecording(_ wavPath: String) async -> JSONValue { calls.append("process:transcribe"); return ["success": true] }
    func generateNotes(_ transcriptPath: String) async -> JSONValue { calls.append("process:summarise"); return ["success": true] }
    func processRecording(_ p: String) async -> JSONValue { calls.append("process:full:\(p)"); return processResult }
    func reprocessSession(_ d: String) async -> JSONValue { calls.append("session:reprocess:\(d)"); return ["success": true] }
    func resummariseSession(_ d: String) async -> JSONValue { calls.append("session:resummarise:\(d)"); return resummariseResult }
    func getProcessingStatus() async -> JSONValue { calls.append("processing:status"); return .null }
    func listInputDevices() async -> JSONValue {
        calls.append("audio:listInputDevices")
        return [["name": "Studio Mic", "channels": 1, "isDefault": true]]
    }
    func runPreflight() async -> JSONValue { calls.append("audio:preflight"); return preflight }
    func getSettings() async -> JSONValue { calls.append("settings:get"); return settings }
    func updateSettings(_ patch: JSONValue) async -> JSONValue {
        calls.append("settings:update"); patches.append(patch); return updateResult
    }
    func previewGlass(_ transparency: Double) { previews.append(transparency) }
    func resetSettings() async -> JSONValue { calls.append("settings:reset"); return ["success": true] }
    func getCalendarPermissionState() async -> JSONValue { calls.append("calendar:getPermissionState"); return "denied" }
    func requestCalendarPermission() async -> JSONValue { calls.append("calendar:requestPermission"); return ["state": "granted"] }
    func openCalendarPrivacySettings() { calls.append("calendar:openPrivacySettings") }
    func checkDependencies() async -> JSONValue {
        calls.append("system:dependencies")
        return ["sox": true, "transcription": true, "codex": false, "systemAudio": true, "mic": true]
    }
    func getVersion() -> String { "2.3.4" }
    func openOutputDirectory() { calls.append("system:openOutputDir") }
    func chooseOutputDirectory() async -> JSONValue { calls.append("system:chooseOutputDir"); return ["canceled": false, "path": "/new/out"] }
    func chooseVaultDirectory() async -> JSONValue {
        calls.append("system:chooseVaultDir")
        return ["canceled": false, "path": "/plain", "status": ["path": "/plain", "exists": true, "isObsidianVault": false]]
    }
    func detectVaultDirectory() async -> JSONValue { calls.append("system:detectVaultDir"); return ["path": .null] }
    func requestScreenCapturePermission() async -> JSONValue { ["success": true] }
    func confirmAction(_ options: JSONValue) async -> Bool {
        calls.append("dialog:confirm"); confirmOptions.append(options); return confirmAnswer
    }
    func subscribe(_ handler: @escaping (String, JSONValue) -> Void) -> UUID { self.handler = handler; return UUID() }
    func unsubscribe(_ token: UUID) { unsubscribed.append(token) }
}

@MainActor
final class SettingsViewModelTests: XCTestCase {
    var backend: FakeSettingsBackend!
    var model: SettingsViewModel!

    override func setUp() async throws {
        backend = FakeSettingsBackend()
        model = SettingsViewModel(backend: backend)
        model.toastScheduler = { _, _ in } // toasts stay put so they can be asserted
    }

    func testStartLoadsInTheDOMContentLoadedOrderAndSubscribes() async {
        await model.start()
        XCTAssertEqual(backend.calls, ["settings:get", "calendar:getPermissionState", "system:dependencies",
                                       "audio:listInputDevices", "files:list", "files:stats",
                                       "recording:status", "processing:status"])
        XCTAssertNotNil(backend.handler)
        XCTAssertEqual(model.version, "v2.3.4")
        XCTAssertEqual(model.recordings.count, 2)
        XCTAssertEqual(model.dependencyStatus("codex"), .error)
        XCTAssertEqual(model.calendarPermission.showPrivacy, true)
        model.stop()
        XCTAssertEqual(backend.unsubscribed.count, 1)
    }

    func testLoadFillsTheFormFromSettings() async {
        await model.loadSettings()
        XCTAssertEqual(model.outputDirectory, "/Users/someone/CXNotes")
        XCTAssertEqual(model.retentionDays, 7)
        XCTAssertEqual(model.calendarDenylist, "Lunch\nGym")
        XCTAssertEqual(model.windowTransparency, 0.5)
        XCTAssertEqual(model.llmModels, ["alpha": "alpha-large", "beta": ""])
        XCTAssertEqual(model.vaultNote, FieldNote("Obsidian vault detected."))
        XCTAssertFalse(model.isDirty)
    }

    func testScreenRecordingFeaturesAreNeverOnBecauseTheSettingWasAbsent() async {
        var s = backend.settings.objectValue!
        s.removeValue(forKey: "slideCaptureEnabled"); s.removeValue(forKey: "callCaptureEnabled")
        s.removeValue(forKey: "meetingDetectionEnabled")
        backend.settings = .object(s)
        await model.loadSettings()
        XCTAssertFalse(model.slideCaptureEnabled)
        XCTAssertFalse(model.callCaptureEnabled)
        XCTAssertTrue(model.meetingDetectionEnabled, "!== false: absent means on")
    }

    func testProviderListIsRenderedFromSettingsGet() async {
        await model.loadSettings()
        XCTAssertEqual(model.providerOptions.map(\.value), ["auto", "alpha", "beta"])
        XCTAssertEqual(model.providerOptions.map(\.label), ["Automatic (Alpha)", "Alpha", "Beta — not installed"])
        XCTAssertEqual(model.providerNote, FieldNote("Tries Alpha."))
        model.llmProvider = "beta"
        XCTAssertEqual(model.providerNote?.isWarning, true)
    }

    func testLoadDirtySaveSendsTheCoercedPatch() async {
        await model.loadSettings()
        model.silenceAutoStopMinutes = "120"
        model.calendarLeadTimeMinutes = "abc"
        model.calendarDenylist = " Lunch \n\n Focus "
        model.systemLabel = ""
        model.llmModels["alpha"] = "  "
        model.llmModels["beta"] = " b-2 "
        XCTAssertTrue(model.isDirty)

        await model.save()

        let p = backend.patches.last!
        XCTAssertEqual(p["silenceAutoStopMinutes"], 60)
        XCTAssertEqual(p["calendarLeadTimeMinutes"], 0)
        XCTAssertEqual(p["calendarDenylist"], ["Lunch", "Focus"])
        XCTAssertEqual(p["systemLabel"], "Remote")
        XCTAssertEqual(p["micDevice"], .null, "an empty selection is sent as null")
        XCTAssertEqual(p["llmModels"], ["beta": "b-2"], "blank overrides are dropped")
        XCTAssertEqual(p["retentionDays"], 7)
        XCTAssertEqual(p["vaultDirectory"], "/Users/someone/Vault")
        XCTAssertNil(p.objectValue?["launchAtStartup"], "unchanged startup toggle is not sent")
        XCTAssertEqual(model.toasts.last?.message, "Settings saved")
        XCTAssertFalse(model.isDirty)
        // Merge, not replace: read-only fields survive the save.
        XCTAssertEqual(model.settings["llmProviders"].arrayValue?.count, 2)
        XCTAssertEqual(model.startupStatus, "CXNotes will be ready in the menu bar when you sign in.")
    }

    func testStartupToggleIsSentOnlyWhenChangedAndAvailable() async {
        await model.loadSettings()
        model.launchAtStartup = true
        await model.save()
        XCTAssertEqual(backend.patches.last?["launchAtStartup"], true)

        var s = backend.settings.objectValue!
        s["launchAtStartupAvailable"] = false
        backend.settings = .object(s)
        await model.loadSettings()
        model.launchAtStartup = true
        await model.save()
        XCTAssertNil(backend.patches.last?.objectValue?["launchAtStartup"], "a disabled control is omitted")
    }

    func testRequiresApprovalSaveShowsTheApprovalNote() async {
        await model.loadSettings()
        backend.updateResult = ["success": true, "launchAtStartup": true, "launchAtStartupAvailable": true,
                                "launchAtStartupStatus": "requires-approval", "launchAtStartupError": ""]
        await model.save()
        XCTAssertEqual(model.toasts.last?.type, "info")
        XCTAssertTrue(model.startupStatus.hasPrefix("Approval needed"))
    }

    func testFailedSaveShowsTheError() async {
        await model.loadSettings()
        backend.updateResult = ["success": false, "error": "disk full"]
        await model.save()
        XCTAssertEqual(model.toasts.last?.message, "Could not save your settings: disk full")
        XCTAssertEqual(model.toasts.last?.type, "error")
    }

    func testGlassPreviewsWhileDraggingAndSavesOnRelease() async {
        await model.loadSettings()
        model.previewTransparency(0.2)
        model.previewTransparency(0.25)
        XCTAssertEqual(backend.previews, [0.2, 0.25])
        XCTAssertTrue(backend.patches.isEmpty, "a drag persists nothing")
        await model.commitTransparency()
        XCTAssertEqual(backend.patches, [["windowTransparency": 0.25]])
        XCTAssertFalse(model.isDirty)
    }

    func testPreflightResultMapping() async {
        await model.runPreflight()
        XCTAssertEqual(model.preflight, .results([PreflightCheck(name: "sox", pass: true,
                                                                 message: "sox is installed and available")]))
        backend.preflight = .null
        await model.runPreflight()
        if case .failed = model.preflight {} else { XCTFail("a non-array result is a failed run") }
    }

    func testRecordingActionsCallTheRightBackendMethods() async {
        await model.loadRecordings()
        let session = model.recordings[0], loose = model.recordings[1]

        await model.openRecording(session)
        await model.resummariseSession(session)
        await model.reprocessSession(session)
        await model.processRecording(loose)
        await model.deleteRecording(loose)

        let relevant = backend.calls.filter { !$0.hasPrefix("files:list") && !$0.hasPrefix("files:stats") }
        XCTAssertEqual(relevant, [
            "files:open:/r/2026-08-01_10-00-00_session",
            "session:resummarise:/r/2026-08-01_10-00-00_session",
            "dialog:confirm", "session:reprocess:/r/2026-08-01_10-00-00_session",
            "process:full:/r/2026-07-01_09-00-00.wav",
            "dialog:confirm", "files:delete:2026-07-01_09-00-00.wav",
        ])
        XCTAssertEqual(backend.confirmOptions.last?["destructive"], true)
        XCTAssertEqual(model.toasts.last?.message, "Deleted 1 file(s)")
    }

    func testDeclinedConfirmationsDoNothing() async {
        await model.loadRecordings()
        backend.confirmAnswer = false
        backend.calls.removeAll()
        await model.deleteRecording(model.recordings[0])
        await model.reprocessSession(model.recordings[0])
        await model.cleanup()
        await model.resetSettings()
        XCTAssertEqual(backend.calls, Array(repeating: "dialog:confirm", count: 4))
    }

    func testResummariseWithoutATranscriptSaysSoRatherThanEscalating() async {
        await model.loadRecordings()
        backend.resummariseResult = ["success": false, "needsFullReprocess": true, "error": "No usable transcript"]
        await model.resummariseSession(model.recordings[0])
        XCTAssertNil(model.currentProcessingPath)
        XCTAssertTrue(model.toasts.last!.message.hasPrefix("No transcript for this session"))
        XCTAssertFalse(backend.calls.contains { $0.hasPrefix("session:reprocess") })
    }

    func testManualProcessingShowsTheOverlayAndBackgroundDoesNot() async {
        await model.loadRecordings()
        model.handlePush("processing:progress", ["path": "/r/2026-08-01_10-00-00_session", "stage": "Transcribing",
                                                 "progress": 40, "message": "Processing dual tracks: 40%"])
        XCTAssertNil(model.overlay, "background auto-processing gets the badge only")
        XCTAssertTrue(model.isProcessing(model.recordings[0]))
        XCTAssertEqual(SettingsPresenters.recordingBadges(model.recordings[0], isProcessing: true).first?.kind, "processing")

        model.handlePush("processing:complete", ["error": "whisper exited 1\nstack"])
        XCTAssertNil(model.currentProcessingPath)
        XCTAssertEqual(model.toasts.last?.message, "Processing failed: whisper exited 1")
    }

    func testRecordingPushesDriveTheIndicator() {
        model.handlePush("recording:update", ["state": "recording", "mode": "system", "startTime": 1_000])
        XCTAssertTrue(model.isRecording)
        XCTAssertEqual(model.recordingIndicatorMode, "system")
        XCTAssertEqual(model.timerText(now: Date(timeIntervalSince1970: 66)), "01:05")
        model.handlePush("recording:levels", ["system": 0.4])
        XCTAssertEqual(model.systemLevel, 0.4)
        model.handlePush("companion-mode-status", ["active": true, "provider": "meeting-copilot"])
        XCTAssertEqual(model.companionProvider, "Meeting Copilot")
        model.handlePush("recording:update", ["state": "stopped"])
        model.handlePush("companion-mode-status", ["active": false])
        XCTAssertFalse(model.isRecording)
        XCTAssertNil(model.companionProvider)
        XCTAssertEqual(model.timerText(), "00:00")
    }

    func testVaultChooseDetectAndClear() async {
        await model.loadSettings()
        await model.chooseVaultDirectory()
        XCTAssertEqual(model.vaultDirectory, "/plain")
        XCTAssertTrue(model.vaultNote.isWarning)
        await model.detectVaultDirectory()
        XCTAssertEqual(model.vaultDirectory, "/plain", "a failed detection leaves the field alone")
        XCTAssertEqual(model.toasts.last?.message, "No Obsidian vault found — use Change to pick a folder.")
        model.clearVaultDirectory()
        await model.save()
        XCTAssertEqual(backend.patches.last?["vaultDirectory"], "", "'' means export nowhere")
    }

    func testCalendarRequestAndCleanup() async {
        await model.requestCalendarPermission()
        XCTAssertEqual(model.calendarPermission.label, "Status: granted")
        XCTAssertEqual(model.toasts.last?.message, "Calendar access granted")
        model.retentionDays = 14
        await model.cleanup()
        XCTAssertEqual(backend.confirmOptions.last?["message"], "Delete recordings older than 14 days?")
        XCTAssertEqual(model.toasts.last?.message, "Cleaned up 3 old recording(s)")
    }

    func testUnpluggedSavedMicIsKeptRatherThanSilentlyCleared() async {
        var s = backend.settings.objectValue!
        s["micDevice"] = "Travel Mic"
        backend.settings = .object(s)
        await model.loadSettings()
        await model.loadMicDevices()
        XCTAssertEqual(model.micOptions.map(\.value), ["", "Studio Mic", "Travel Mic"])
        await model.save()
        XCTAssertEqual(backend.patches.last?["micDevice"], "Travel Mic")
    }

    func testToastsDismissThroughOneRoute() {
        var scheduled: [() -> Void] = []
        model.toastScheduler = { _, block in scheduled.append { MainActor.assumeIsolated { block() } } }
        model.showError("x")
        let id = model.toasts[0].id
        model.dismissToast(id)
        scheduled.forEach { $0() } // the timer firing after a manual close is harmless
        XCTAssertTrue(model.toasts.isEmpty)
    }
}
