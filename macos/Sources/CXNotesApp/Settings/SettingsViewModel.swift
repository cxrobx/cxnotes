import Foundation
import CXNotesKit
import CXNotesFiling

/// The settings window's state and behaviour — the port of `renderer/app.js`.
///
/// The window is a VIEW (invariant #15 applies to it as to the panel): every
/// effect goes through `SettingsBackend`, one method per former IPC channel,
/// with the payloads `app.js` sent and the results it read. SwiftUI views stay
/// thin over this object so every rule here is testable with a fake backend.
///
/// Public surface: `SettingsViewModel(backend:)`, `start()` (initial load +
/// push subscription, the `DOMContentLoaded` handler), `stop()` (unsubscribe),
/// the `@Published` form fields, and one async method per user action.
public enum SettingsPane: String, CaseIterable, Identifiable {
    case recording, calendar, notes, recordings, storage, appearance, general
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .recording: return "Recording"
        case .calendar: return "Calendar"
        case .notes: return "Notes & filing"
        case .recordings: return "Recordings"
        case .storage: return "Storage"
        case .appearance: return "Appearance"
        case .general: return "General"
        }
    }

    public var symbol: String {
        switch self {
        case .recording: return "mic"
        case .calendar: return "calendar"
        case .notes: return "folder"
        case .recordings: return "chart.bar"
        case .storage: return "cylinder"
        case .appearance: return "circle.lefthalf.filled"
        case .general: return "clock"
        }
    }
}

public struct SettingsToast: Identifiable, Equatable {
    public let id = UUID()
    public var message: String
    public var type: String
    public var kind: ToastKind { SettingsPresenters.toastKind(type) }
}

public struct ProcessingOverlay: Equatable {
    public var stage: String
    public var message: String
    public var progress: Double
}

public enum LoadState: Equatable { case loading, loaded, failed }

public enum PreflightState: Equatable {
    case running
    case results([PreflightCheck])
    case failed(String)
}

@MainActor
public final class SettingsViewModel: ObservableObject {
    public let backend: SettingsBackend

    @Published public var pane: SettingsPane = .recording

    /// `currentSettings` — the last `settings:get`, merged with what was saved.
    @Published public private(set) var settings: JSONValue = .object([:])

    // Recording pane
    @Published public var recordingMode = "dual"
    @Published public var micDevice = ""
    @Published public var systemLabel = "Remote"
    @Published public var micLabel = "Me"
    @Published public var meetingDetectionEnabled = true
    @Published public var silenceAutoStopEnabled = true
    @Published public var silenceAutoStopMinutes = "5"

    // Calendar pane
    @Published public var calendarSuggestionsEnabled = false
    @Published public var calendarAutoTemplateEnabled = false
    @Published public var calendarLeadTimeMinutes = "2"
    @Published public var calendarDenylist = ""
    @Published public private(set) var calendarPermission = SettingsPresenters.calendarPermission(nil)

    // Notes pane
    @Published public var llmProvider = "auto"
    @Published public var llmProviderStrict = false
    @Published public var llmModels: [String: String] = [:]
    @Published public private(set) var providers: [LLMProviderInfo] = []
    @Published public var autoProcess = false
    @Published public var vaultDirectory = ""
    @Published public private(set) var vaultNote = SettingsPresenters.vaultStatusNote(nil)
    @Published public var slideCaptureEnabled = false
    @Published public var callCaptureEnabled = false
    @Published public var vaultAutoFilingEnabled = true
    @Published public var outputDirectory = ""
    @Published public var retentionDays: Double = 7

    // Appearance
    @Published public var windowTransparency: Double = 0.38

    // General
    @Published public var launchAtStartup = false
    @Published public private(set) var launchAtStartupAvailable = false
    @Published public private(set) var startupStatus = ""

    // Live state
    @Published public private(set) var dependencies: JSONValue?
    @Published public private(set) var devices: [InputDevice] = []
    @Published public private(set) var devicesState: LoadState = .loading
    @Published public private(set) var recordings: [RecordingRow] = []
    @Published public private(set) var recordingsState: LoadState = .loading
    @Published public private(set) var storage: JSONValue = .null
    @Published public private(set) var version = "v1.0.0"
    @Published public private(set) var preflight: PreflightState?

    @Published public private(set) var isRecording = false
    @Published public private(set) var recordingIndicatorMode = "dual"
    /// Epoch milliseconds, as `recording:update` / `recording:status` carry it.
    @Published public private(set) var recordingStartTime: Double?
    @Published public private(set) var systemLevel: Double = 0
    @Published public private(set) var micLevel: Double = 0
    @Published public private(set) var companionProvider: String?

    @Published public private(set) var currentProcessingPath: String?
    @Published public private(set) var manualProcessingActive = false
    @Published public private(set) var overlay: ProcessingOverlay?
    @Published public private(set) var toasts: [SettingsToast] = []

    /// The patch a save would send, as of the last load/save — `isDirty`
    /// compares against it. Save stays always-wired regardless, as in app.js.
    private var savedPatch: JSONValue = .null
    private var subscription: UUID?
    /// Toast lifetimes; tests may shorten or disable them.
    public var toastScheduler: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, block in
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            block()
        }
    }

    public init(backend: SettingsBackend) {
        self.backend = backend
    }

    // MARK: Initialisation

    /// The `DOMContentLoaded` sequence, in the same order.
    public func start() async {
        await loadSettings()
        await loadDependencies()
        await loadMicDevices()
        await loadRecordings()
        await loadStorageStats()
        loadVersion()
        subscribe()
        await checkRecordingStatus()
        await checkProcessingStatus()
    }

    public func subscribe() {
        guard subscription == nil else { return }
        subscription = backend.subscribe { [weak self] channel, payload in
            // The contract delivers on the main thread.
            MainActor.assumeIsolated { self?.handlePush(channel, payload) }
        }
    }

    public func stop() {
        if let token = subscription { backend.unsubscribe(token) }
        subscription = nil
    }

    // MARK: Data loading

    public func loadSettings() async {
        let s = await backend.getSettings()
        guard s.objectValue != nil else {
            showError("Could not read your settings")
            return
        }
        settings = s
        apply(settings: s)
        await loadCalendarPermission()
        savedPatch = buildPatch()
    }

    /// Fill every field from a `settings:get` result. The `=== true` /
    /// `!== false` choice per field is app.js's: a screen-recording feature
    /// (slides, call audio) must never be on because the setting was absent.
    func apply(settings s: JSONValue) {
        outputDirectory = s["outputDirectory"].stringValue ?? ""
        retentionDays = SettingsPresenters.finiteNumber(s["retentionDays"], fallback: 7)
        autoProcess = s["autoProcess"].truthy
        renderStartupLaunch(s)
        meetingDetectionEnabled = s["meetingDetectionEnabled"] != .bool(false)
        silenceAutoStopEnabled = s["silenceAutoStopEnabled"] != .bool(false)
        vaultAutoFilingEnabled = s["vaultAutoFilingEnabled"] != .bool(false)
        slideCaptureEnabled = s["slideCaptureEnabled"] == .bool(true)
        callCaptureEnabled = s["callCaptureEnabled"] == .bool(true)

        // AI provider — options are built from what the coordinator reports
        // (invariant #19: the window never names a provider itself).
        providers = SettingsPresenters.providers(from: s)
        llmProvider = s["llmProvider"].stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "auto"
        llmProviderStrict = s["llmProviderStrict"] == .bool(true)
        var models: [String: String] = [:]
        for p in providers { models[p.id] = s["llmModels"][p.id].stringValue ?? "" }
        llmModels = models

        // The coordinator normalises this on the way out.
        windowTransparency = SettingsPresenters.finiteNumber(s["windowTransparency"], fallback: 0.38)

        // An empty string is a real state ("no vault"), not a missing setting.
        vaultDirectory = s["vaultDirectory"].stringValue ?? ""
        vaultNote = SettingsPresenters.vaultStatusNote(s["vaultStatus"])
        silenceAutoStopMinutes = SettingsPresenters.jsNumberText(
            SettingsPresenters.finiteNumber(s["silenceAutoStopMinutes"], fallback: 5))

        calendarSuggestionsEnabled = s["calendarSuggestionsEnabled"] == .bool(true)
        calendarAutoTemplateEnabled = s["calendarAutoTemplateEnabled"] == .bool(true)
        calendarLeadTimeMinutes = SettingsPresenters.jsNumberText(
            SettingsPresenters.finiteNumber(s["calendarLeadTimeMinutes"], fallback: 2))
        calendarDenylist = s["calendarDenylist"].stringArray.joined(separator: "\n")

        let mode = s["recordingMode"].stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "dual"
        recordingMode = mode == "system" ? "system" : "dual"
        if let l = s["systemLabel"].stringValue, !l.isEmpty { systemLabel = l }
        if let l = s["micLabel"].stringValue, !l.isEmpty { micLabel = l }
        micDevice = s["micDevice"].stringValue ?? ""
    }

    func renderStartupLaunch(_ s: JSONValue) {
        launchAtStartup = s["launchAtStartup"] == .bool(true)
        launchAtStartupAvailable = s["launchAtStartupAvailable"] == .bool(true)
        startupStatus = SettingsPresenters.startupStatusText(s)
    }

    public func loadCalendarPermission() async {
        let state = await backend.getCalendarPermissionState()
        calendarPermission = SettingsPresenters.calendarPermission(state.stringValue)
    }

    public func loadDependencies() async {
        let deps = await backend.checkDependencies()
        dependencies = deps
    }

    public func dependencyStatus(_ key: String) -> DependencyStatus {
        SettingsPresenters.dependencyStatus(dependencies?[key])
    }

    /// A transient enumeration blip can freeze a red status dot until a manual
    /// refresh — re-check when the window regains focus, but only while
    /// something is reported missing.
    public func windowDidFocus() async {
        if SettingsPresenters.shouldRecheckDependencies(dependencies) { await loadDependencies() }
    }

    public func loadMicDevices() async {
        let result = await backend.listInputDevices()
        guard let list = result.arrayValue else {
            devices = []; devicesState = .failed
            return
        }
        devices = list.isEmpty ? [] : SettingsPresenters.visibleDevices(result)
        devicesState = .loaded
    }

    /// The mic picker's options: auto-detect, the visible devices, and — when
    /// the saved device is not connected — the saved one, so a save does not
    /// silently clear it (the HTML select dropped it to "").
    public var micOptions: [(value: String, label: String)] {
        if devicesState == .failed { return [("", "Failed to load devices")] }
        if devicesState == .loaded && devices.isEmpty && micDevice.isEmpty { return [("", "No input devices found")] }
        if devicesState == .loading { return [("", "Loading devices...")] }
        var options: [(value: String, label: String)] = [("", "Auto-detect (default microphone)")]
        options += devices.map { ($0.name, SettingsPresenters.deviceLabel($0)) }
        if !micDevice.isEmpty && !devices.contains(where: { $0.name == micDevice }) {
            options.append((micDevice, "\(micDevice) (not connected)"))
        }
        return options
    }

    public func loadRecordings() async {
        recordingsState = .loading
        let result = await backend.listRecordings()
        guard let list = result.arrayValue else {
            recordingsState = .failed
            showError("Could not list your recordings")
            return
        }
        recordings = list.map(RecordingRow.init(json:))
        recordingsState = .loaded
    }

    public func loadStorageStats() async {
        storage = await backend.getStorageStats()
    }

    public func loadVersion() {
        version = "v\(backend.getVersion())"
    }

    public func checkRecordingStatus() async {
        let status = await backend.getRecordingStatus()
        if status["isRecording"].truthy {
            isRecording = true
            recordingIndicatorMode = status["mode"].stringValue ?? "dual"
            recordingStartTime = status["startTime"].doubleValue
        }
    }

    public func checkProcessingStatus() async {
        let status = await backend.getProcessingStatus()
        if status.truthy {
            currentProcessingPath = status["path"].stringValue
            // Re-render to show the badge (no overlay for background processing).
            await loadRecordings()
        }
    }

    // MARK: Push channels

    public func handlePush(_ channel: String, _ data: JSONValue) {
        switch channel {
        case "recording:update":
            if data["state"].stringValue == "recording" {
                isRecording = true
                recordingIndicatorMode = data["mode"].stringValue ?? "dual"
                recordingStartTime = data["startTime"].doubleValue
            } else {
                isRecording = false
                recordingStartTime = nil
                systemLevel = 0; micLevel = 0
            }
        case "recording:levels":
            systemLevel = data["system"].doubleValue ?? 0
            if data.objectValue?["mic"] != nil { micLevel = data["mic"].doubleValue ?? 0 }
        case "processing:progress":
            currentProcessingPath = data["path"].stringValue
            // Only show the overlay when the user explicitly triggered
            // processing, not for background auto-processing.
            if manualProcessingActive {
                overlay = ProcessingOverlay(stage: data["stage"].stringValue ?? "",
                                            message: data["message"].stringValue ?? "",
                                            progress: data["progress"].doubleValue ?? 0)
            }
        case "processing:complete":
            currentProcessingPath = nil
            manualProcessingActive = false
            overlay = nil
            if let err = data["error"].stringValue, !err.isEmpty {
                showError("Processing failed: \(err.components(separatedBy: "\n")[0])")
            }
        case "recordings:changed":
            Task { await loadRecordings(); await loadStorageStats() }
        case "error":
            showError(data["error"].stringValue ?? "")
            overlay = nil
        case "notification":
            showToast(data["message"].stringValue ?? "", type: data["type"].stringValue ?? "info")
        case "companion-mode-status":
            if data["active"].truthy {
                companionProvider = data["provider"].stringValue.map(SettingsPresenters.companionProviderName)
                    ?? companionProvider ?? "Meeting Copilot"
            } else {
                companionProvider = nil
            }
        default:
            break
        }
    }

    public func timerText(now: Date = Date()) -> String {
        guard let start = recordingStartTime else { return "00:00" }
        return SettingsPresenters.timerText(elapsedSeconds: Int((now.timeIntervalSince1970 * 1000 - start) / 1000))
    }

    // MARK: Derived

    public var providerOptions: [(value: String, label: String)] { SettingsPresenters.providerOptions(providers) }

    public var providerNote: FieldNote? {
        SettingsPresenters.llmProviderStatus(choice: llmProvider, strict: llmProviderStrict, providers: providers)
    }

    public var retentionLabel: String { SettingsPresenters.retentionLabel(Int(retentionDays.rounded())) }

    public var glassAlphas: GlassAlphas { GlassAlphas.from(transparency: windowTransparency) }

    public var isDirty: Bool { buildPatch() != savedPatch }

    // MARK: Save

    /// `handleSaveSettings`'s patch: every field the window shows, coerced as
    /// app.js coerced it. `launchAtStartup` is the one conditional key —
    /// omitted when the control is disabled (dev builds cannot register a login
    /// item, and an ordinary save must still work there) or unchanged.
    public func buildPatch() -> JSONValue {
        var models: [String: JSONValue] = [:]
        // Read off the rendered rows rather than a fixed list, so a new
        // provider in the registry needs no change here.
        for p in providers {
            let v = (llmModels[p.id] ?? "").trimmingCharacters(in: .whitespaces)
            if !v.isEmpty { models[p.id] = .string(v) }
        }
        var patch: [String: JSONValue] = [
            "outputDirectory": .string(outputDirectory),
            "retentionDays": .number(Double(Int(retentionDays.rounded()))),
            "autoProcess": .bool(autoProcess),
            "meetingDetectionEnabled": .bool(meetingDetectionEnabled),
            "recordingMode": .string(recordingMode == "system" ? "system" : "dual"),
            "micDevice": micDevice.isEmpty ? .null : .string(micDevice),
            "systemLabel": .string(systemLabel.isEmpty ? "Remote" : systemLabel),
            "micLabel": .string(micLabel.isEmpty ? "Me" : micLabel),
            "calendarSuggestionsEnabled": .bool(calendarSuggestionsEnabled),
            "calendarAutoTemplateEnabled": .bool(calendarAutoTemplateEnabled),
            "calendarLeadTimeMinutes": .number(Double(max(0, min(15, SettingsPresenters.jsParseInt(calendarLeadTimeMinutes) ?? 0)))),
            "calendarDenylist": .array(SettingsPresenters.denylist(from: calendarDenylist).map(JSONValue.string)),
            "silenceAutoStopEnabled": .bool(silenceAutoStopEnabled),
            "silenceAutoStopMinutes": .number(Double(SettingsPresenters.clampedInt(silenceAutoStopMinutes, lo: 1, hi: 60, fallback: 5))),
            "vaultAutoFilingEnabled": .bool(vaultAutoFilingEnabled),
            "slideCaptureEnabled": .bool(slideCaptureEnabled),
            "callCaptureEnabled": .bool(callCaptureEnabled),
            "llmProvider": .string(llmProvider),
            "llmProviderStrict": .bool(llmProviderStrict),
            "llmModels": .object(models),
            // Every drag was previewed live; this is the value written down.
            "windowTransparency": .number(windowTransparency),
            // Sent verbatim; the coordinator normalises. '' = no vault export.
            "vaultDirectory": .string(vaultDirectory),
        ]
        if launchAtStartupAvailable && launchAtStartup != (settings["launchAtStartup"] == .bool(true)) {
            patch["launchAtStartup"] = .bool(launchAtStartup)
        }
        return .object(patch)
    }

    public func save() async {
        let patch = buildPatch()
        let result = await backend.updateSettings(patch)
        guard result["success"].truthy else {
            showError("Could not save your settings: \(result["error"].stringValue ?? "unknown error")")
            return
        }
        // Merge, not replace: the patch is only the writable subset, so a
        // replace would drop read-only fields shipped alongside it (the
        // provider list, the vault status).
        var merged = settings.objectValue ?? [:]
        for (k, v) in patch.objectValue ?? [:] { merged[k] = v }
        for k in ["launchAtStartup", "launchAtStartupAvailable", "launchAtStartupStatus", "launchAtStartupError"] {
            merged[k] = result[k]
        }
        settings = .object(merged)
        renderStartupLaunch(settings)
        savedPatch = buildPatch()
        if result["launchAtStartupStatus"].stringValue == "requires-approval" {
            showInfo("Settings saved. Allow CXNotes in System Settings > General > Login Items to enable startup.")
        } else {
            showSuccess("Settings saved")
        }
    }

    // MARK: Appearance

    /// Slider moved: preview across every window without writing anything —
    /// a drag emits a value per frame and none of them are a decision.
    /// Fire-and-forget, so the slider never chases a round trip.
    public func previewTransparency(_ value: Double) {
        windowTransparency = value
        backend.previewGlass(value)
    }

    /// Slider released: the one value that is a decision is written down, so
    /// closing the window does not leave a previewed-but-unsaved glass behind.
    public func commitTransparency() async {
        let result = await backend.updateSettings(["windowTransparency": .number(windowTransparency)])
        if result["success"].truthy {
            var merged = settings.objectValue ?? [:]
            merged["windowTransparency"] = .number(windowTransparency)
            settings = .object(merged)
            if case .object(var p) = savedPatch {
                p["windowTransparency"] = .number(windowTransparency)
                savedPatch = .object(p)
            }
        } else {
            showError("Could not save your settings: \(result["error"].stringValue ?? "unknown error")")
        }
    }

    // MARK: Actions

    public func resetSettings() async {
        let confirmed = await backend.confirmAction([
            "title": "Reset Settings",
            "message": "Reset all settings to their defaults?",
            "detail": "This will restore the default output folder, retention period, and recording preferences.",
            "confirmLabel": "Reset", "cancelLabel": "Cancel", "destructive": true,
        ])
        guard confirmed else { return }
        let result = await backend.resetSettings()
        if result["success"].truthy {
            await loadSettings()
            await loadMicDevices()
            showSuccess("Settings restored to defaults")
        } else {
            showError("Could not restore defaults")
        }
    }

    public func refreshMicDevices() async {
        await loadMicDevices()
        showInfo("Mic devices refreshed")
    }

    public func runPreflight() async {
        preflight = .running
        let result = await backend.runPreflight()
        if let checks = SettingsPresenters.preflightChecks(result) {
            preflight = .results(checks)
        } else {
            preflight = .failed(result["error"].stringValue ?? "No result from the preflight check")
        }
    }

    public func requestCalendarPermission() async {
        let result = await backend.requestCalendarPermission()
        let state = result["state"].stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "not-determined"
        calendarPermission = SettingsPresenters.calendarPermission(state)
        if state == "granted" {
            showSuccess("Calendar access granted")
        } else if state == "denied" {
            showInfo("Calendar access denied — you can re-enable it in System Settings")
        }
    }

    public func openCalendarPrivacySettings() { backend.openCalendarPrivacySettings() }

    public func openOutputDirectory() { backend.openOutputDirectory() }

    public func chooseOutputDirectory() async {
        let result = await backend.chooseOutputDirectory()
        if result.isNull { showError("Failed to open folder chooser"); return }
        if let err = result["error"].stringValue, !err.isEmpty { showError("Failed to choose folder: \(err)"); return }
        if result["canceled"].truthy { return }
        if let path = result["path"].stringValue { outputDirectory = path }
    }

    public func chooseVaultDirectory() async {
        let result = await backend.chooseVaultDirectory()
        if result.isNull { showError("Failed to open folder chooser"); return }
        if let err = result["error"].stringValue, !err.isEmpty { showError("Failed to choose folder: \(err)"); return }
        if result["canceled"].truthy { return }
        vaultDirectory = result["path"].stringValue ?? ""
        vaultNote = SettingsPresenters.vaultStatusNote(result["status"])
    }

    /// Re-run detection. Matters for someone who installed Obsidian AFTER
    /// CXNotes: first-launch detection found nothing and persisted ''.
    public func detectVaultDirectory() async {
        let result = await backend.detectVaultDirectory()
        guard let path = result["path"].stringValue, !path.isEmpty else {
            showError("No Obsidian vault found — use Change to pick a folder.")
            return
        }
        vaultDirectory = path
        vaultNote = SettingsPresenters.vaultStatusNote(result["status"])
    }

    /// An explicit "export nowhere", not a reset to a default.
    public func clearVaultDirectory() {
        vaultDirectory = ""
        vaultNote = SettingsPresenters.vaultStatusNote(nil)
    }

    public func deleteRecording(_ rec: RecordingRow) async {
        let confirmed = await backend.confirmAction([
            "title": "Delete Recording",
            "message": .string("Delete \"\(rec.filename)\"?"),
            "detail": "This will also delete the associated transcripts and notes.",
            "confirmLabel": "Delete", "cancelLabel": "Cancel", "destructive": true,
        ])
        guard confirmed else { return }
        let result = await backend.deleteRecording(rec.filename)
        if result["success"].truthy {
            showSuccess("Deleted \(result["deletedFiles"].arrayValue?.count ?? 0) file(s)")
            await loadRecordings()
            await loadStorageStats()
        } else {
            showError("Could not delete that recording: \(result["error"].stringValue ?? "unknown error")")
        }
    }

    public func openRecording(_ rec: RecordingRow) async {
        let result = await backend.openFile(rec.filepath)
        if result["success"] == .bool(false) { showError("Could not open that file") }
    }

    public func processRecording(_ rec: RecordingRow) async {
        currentProcessingPath = rec.filepath
        manualProcessingActive = true
        overlay = ProcessingOverlay(stage: "Processing", message: "Starting transcription...", progress: 0)

        let result = await backend.processRecording(rec.filepath)

        currentProcessingPath = nil
        manualProcessingActive = false
        overlay = nil
        if result["success"].truthy {
            showSuccess("Processing complete!")
        } else {
            showError("Processing failed: \(result["error"].stringValue ?? "unknown error")")
        }
        await loadRecordings()
    }

    /// Regenerate notes from the transcript that already exists — seconds, not
    /// the minutes a re-transcription costs. The right repair for the common
    /// failure: transcription worked, the LLM didn't (gotcha #12).
    public func resummariseSession(_ rec: RecordingRow) async {
        currentProcessingPath = rec.filepath
        let result = await backend.resummariseSession(rec.filepath)
        if result["success"].truthy {
            showInfo("Regenerating notes from the existing transcript…")
            return
        }
        currentProcessingPath = nil
        overlay = nil
        // No transcript to reuse — say so rather than silently starting the
        // expensive job the user didn't ask for.
        if result["needsFullReprocess"].truthy {
            showError("No transcript for this session — use full reprocess (\u{1F504}) instead")
        } else {
            showError("Re-summarise failed: \(result["error"].stringValue ?? "unknown error")")
        }
    }

    /// Full reprocess re-runs transcription over the whole recording —
    /// confirm, since the cheap re-summarise sits right next to it and is
    /// usually what's wanted.
    public func reprocessSession(_ rec: RecordingRow) async {
        let confirmed = await backend.confirmAction([
            "title": "Full Reprocess",
            "message": "Full reprocess re-transcribes the entire recording and can take many minutes.",
            "detail": "If only the notes are wrong, use Re-summarise (\u{2728}) instead — it reuses the existing transcript and takes seconds.\n\nContinue with a full reprocess?",
            "confirmLabel": "Reprocess", "cancelLabel": "Cancel", "destructive": false,
        ])
        guard confirmed else { return }
        currentProcessingPath = rec.filepath
        let result = await backend.reprocessSession(rec.filepath)
        if result["success"].truthy {
            showInfo("Reprocessing started — this may take a while for large files")
        } else {
            currentProcessingPath = nil
            overlay = nil
            showError("Reprocessing failed: \(result["error"].stringValue ?? "unknown error")")
        }
    }

    public func cleanup() async {
        let days = Int(retentionDays.rounded())
        let confirmed = await backend.confirmAction([
            "title": "Cleanup Old Recordings",
            "message": .string("Delete recordings older than \(days) days?"),
            "detail": "Transcripts and notes will be preserved.",
            "confirmLabel": "Clean Up", "cancelLabel": "Cancel", "destructive": true,
        ])
        guard confirmed else { return }
        let result = await backend.cleanupOldRecordings()
        if result["success"].truthy {
            showSuccess("Cleaned up \(result["deletedCount"].intValue ?? 0) old recording(s)")
            await loadRecordings()
            await loadStorageStats()
        } else {
            showError("Cleanup failed: \(result["error"].stringValue ?? "unknown error")")
        }
    }

    /// Cmd-R.
    public func refreshRecordingsShortcut() async {
        showInfo("Refreshing recordings...")
        await loadRecordings()
    }

    /// Cmd-D.
    public func checkDependenciesShortcut() async {
        showInfo("Checking dependencies...")
        await loadDependencies()
    }

    public func isProcessing(_ rec: RecordingRow) -> Bool {
        SettingsPresenters.isRowProcessing(rec, currentProcessingPath)
    }

    // MARK: Toasts

    /// Dismissed by its close button or by timing out, whichever comes first;
    /// both routes go through `dismissToast`, so a toast cannot be removed
    /// twice or left behind.
    public func showToast(_ message: String, type: String = "info") {
        let toast = SettingsToast(message: message, type: type)
        toasts.append(toast)
        let id = toast.id
        toastScheduler(Double(toast.kind.duration) / 1000) { [weak self] in self?.dismissToast(id) }
    }

    public func dismissToast(_ id: UUID) { toasts.removeAll { $0.id == id } }

    public func showSuccess(_ m: String) { showToast(m, type: "success") }
    public func showError(_ m: String) { showToast(m, type: "error") }
    public func showWarning(_ m: String) { showToast(m, type: "warning") }
    public func showInfo(_ m: String) { showToast(m, type: "info") }
}
