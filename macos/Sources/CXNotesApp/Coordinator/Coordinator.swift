import Foundation
import CXNotesKit
import CXNotesRecording
import CXNotesFiling
import CXNotesProcessing

/// The port of `main.js` — the one object that owns recording state and every
/// guarded path into it. Split by area across `Coordinator+*.swift`, each
/// porting the matching block of main.js function by function:
///
///   +Recording    initRecorder, startRecordingWithContext, stopRecording (the
///                 ONE idempotent stop path, invariant #9), markers, skeleton,
///                 the audio-hang handler (gotcha #26)
///   +Monitoring   level monitor, signal watcher, capture probe (#23), silence
///                 prompt + 60 s grace (#10)
///   +Processing   processRecording / processSession / summariseAndFileSession /
///                 resummariseSession and the manifest bookkeeping around them
///   +Filing       getVaultDirectory (#17), fileAndExportNotes (never lose a
///                 note), the filing prompt, openArtefact
///   +Calendar     meeting detector, calendar suggester, banners (#8), the
///                 prepared-meeting claim (#12), the pre-record prompt
///   +Panel        tray title + menu, the menu-bar panel (a VIEW, #15), note menu
///   +Host         dependency check, setup, storage, retention
///
/// Everything it touches outside itself is injected (`AppEnvironment`), so the
/// stop path, banner mode, filing fallback and probe gating are unit-tested
/// without a window. All state lives on the main actor; callbacks from capture
/// queues hop here before touching it.
@MainActor
public final class Coordinator {
    // MARK: Injected

    public let store: SettingsStore
    public let ui: AppUI
    public let scheduler: AppScheduler
    public let services: ProcessingServices
    public let host: HostProbes
    let env: AppEnvironment

    // MARK: State — the module-level `let`s of main.js

    var recorder: RecorderHandle?
    var dualRecorder: RecorderHandle?
    var currentRecordingPath: String?
    var statusUpdateTimer: AppTimer?
    var latestLevels: [String: Double] = ["system": 0, "mic": 0]
    var levelHistory: [String: [Double]] = [:]
    var stopInProgress = false
    /// Set the instant a stop begins and cleared once it returns. The JS
    /// recorders flipped `isRecording = false` synchronously before `stop()`
    /// returned its promise, and the resume calls in `stopRecording` depended
    /// on that; the Swift recorders flip it inside an async `stop()`, so this
    /// flag reproduces the synchronous flip for `isRecordingActive()`.
    var stopFlipped = false
    /// True from the moment a start is accepted until the recorder's awaited
    /// `start()` returns or throws. main.js had no such window — its start
    /// was in flight only between ticks of one synchronous section — so here a
    /// start in flight IS a recording: a settings save must not rebuild the
    /// recorders under it (invariant #11), and a second start is refused.
    /// Identifies the start that holds `startInProgress` (see `endStartInProgress`).
    var startClaimToken = 0
    var startInProgress = false
    /// Bumped at every accepted start. Anything that awaits (a probe, the
    /// startup watchdog's evidence collection) captures it first and acts only
    /// if it still names the current recording — a verdict about one meeting
    /// must never mark, restart or stop the next one.
    var recordingGeneration = 0
    /// The device answers `initRecorder()` builds from, resolved OFF the main
    /// thread (`system_profiler` can take seconds, and twice that when it
    /// retries). The start path refreshes them just before building; other
    /// callers reuse the last answer instead of probing on the main thread
    /// (second review, item 5).
    var resolvedRecorderInputs = RecorderInputs()
    var activeMarkers: [Marker] = []
    var latestTrackHealth: [String: TrackHealth] = [:]
    var trackGrowth: [String: TrackGrowth] = [:]
    var systemSignalDead = false
    var deadSignalVerdicts = 0
    var captureVerification: CaptureVerdict?
    /// The recording whose capture probe is out, if any. Scoped to one
    /// recording: a previous meeting's probe still answering must never make
    /// the next meeting's one-shot startup probe return early and leave the
    /// panel on "probing" (third review, item 6).
    var probeInFlightGeneration: Int?
    var probeInFlight: Bool { probeInFlightGeneration != nil }
    /// Stops that arrived while a start was in flight, waiting for it to
    /// finish so they can stop what it started (third review, item 5).
    var startCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    var levelMonitor: LevelMonitor?
    var signalWatcher: SignalWatcher?
    var silenceWatcher: SilenceWatcher?
    var silenceGraceTimer: AppTimer?
    /// Which prompt is up, and when its grace timer stops the recording.
    var autoStopPrompt: AutoStopReason?
    var autoStopDeadline: Double?
    var speechGate = SpeechGate()
    /// Recording length at which the backstop next asks.
    var longRecordingAskAtMs = Coordinator.longRecordingMs
    var markerHotKeyHeld = false
    var processingState: JSONValue = .null
    var panelPushTimer: AppTimer?
    var panelClosedAt: Double = 0
    var dependenciesStatus = DependencyReport()

    // Calendar / banners
    var meetingDetector: MeetingDetector?
    var calendarSuggester: CalendarSuggester?
    var dismissalRegistry: DismissalRegistry?
    var preparedMeetingStore: PreparedMeetingStore?
    var cachedUpcomingMeetings: [CalendarEvent] = []
    var currentDetection: Detection?
    var pendingPreRecordContext: MeetingContextDraft?
    var preRecordPrefillInFlight = false
    var meetingBannerTimer: AppTimer?
    var meetingBannerOpen = false

    // Filing prompt
    var pendingFilingEscalation: FilingEscalation?
    var filingPromptTimer: AppTimer?

    // Settings-window push channels
    var eventHandlers: [UUID: (String, JSONValue) -> Void] = [:]

    public private(set) lazy var startupLaunch: StartupLaunch = env.makeStartupLaunch(store)

    public init(environment: AppEnvironment) {
        self.env = environment
        self.store = environment.store
        self.ui = environment.ui
        self.scheduler = environment.scheduler
        self.services = environment.services
        self.host = environment.host
    }

    // MARK: Constants (unchanged from main.js)

    static let markerShortcut = "CommandOrControl+Shift+M"
    static let panelPushIntervalMs: Double = 250
    static let panelReopenGuardMs: Double = 350
    static let panelRecentNotesLimit = 4
    static let poisonedNoteMaxBytes: Int64 = 2048
    static let meetingBannerAutoHideMs: Double = 4 * 60 * 1000
    static let silenceGraceMs: Double = 60000
    static let longRecordingMs: Double = 3 * 60 * 60 * 1000
    static let promptChimeMs: Double = 3000
    static let filingPromptAutoHideMs: Double = 4 * 60 * 1000
    nonisolated static let captureStreamWaitMs: Double = 9000
    nonisolated static let captureStreamPollMs: Double = 200
    static let skeletonMarkersHeading = "## Flagged Moments"
    static let levelBlocks = [" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
    static let levelHistoryLength = 40

    // MARK: Small shared helpers

    func log(_ s: String) { cxlog.info(s) }
    func warn(_ s: String) { cxlog.warn(s) }
    func error(_ s: String) { cxlog.error(s) }

    var outputDirectory: String { store.string("outputDirectory") ?? AppPaths.default.defaultOutputDirectory }
    var recordingMode: String { store.string("recordingMode") ?? "dual" }

    /// The flat `{title, participants, agenda}` stored context.
    var storedMeetingContext: MeetingContextDraft {
        let c = store.get("meetingContext")
        return MeetingContextDraft(title: c["title"].stringValue ?? "", participants: c["participants"].stringValue ?? "",
                                   agenda: c["agenda"].stringValue ?? "")
    }

    /// Is any recording currently active?
    /// May the recorders be rebuilt or a new recording begin? No while a
    /// recording is live, starting, OR still draining after a stop.
    /// `isRecordingActive()` deliberately turns false the moment a stop begins
    /// (the resume logic relies on that), but the old recorder can take 10 s or
    /// more to drain; rebuilding during that window, or starting a second
    /// recording, orphaned the first one's sox and stream (second review,
    /// item 1). Use this for every `initRecorder()` gate.
    public func isRecorderBusy() -> Bool {
        stopInProgress || startInProgress || isRecordingActive()
            || (recorder?.isRecording ?? false) || (dualRecorder?.isRecording ?? false)
    }

    public func isRecordingActive() -> Bool {
        if stopFlipped { return false }
        if startInProgress { return true }
        return (recorder?.isRecording ?? false) || (dualRecorder?.isRecording ?? false)
    }

    /// The recorder that is recording right now (dual wins), else nil.
    var liveRecorder: RecorderHandle? {
        if let d = dualRecorder, d.isRecording { return d }
        if let r = recorder, r.isRecording { return r }
        return nil
    }

    /// The user's LLM provider preference (invariant #19). Read fresh at every
    /// call rather than captured once, so changing the provider in Settings
    /// takes effect on the very next summary without a restart. Every path
    /// that reaches an LLM goes through here.
    public func llmOptions() -> LLMOptions { LLMOptions.from(store: store) }

    /// `runLLM` bound to the current preference, for injection into noteFiler,
    /// which calls it as `runLLM(prompt)`.
    func filingRunLLM() -> NoteFiler.RunLLM {
        let run = services.runLLM
        let options = llmOptions()
        // Captured per classification, read fresh each time this is built.
        let box = UncheckedBox(run)
        return { prompt in try await box.value(prompt, options) }
    }

    /// Install instructions for every provider, from the registry — never
    /// hand-written (the old dialogs offered a Codex package that 404s).
    func providerInstallLines(_ indent: String = "  ") -> String {
        LLMProviders.ids.compactMap { id in LLMProviders.all[id].map { "\(indent)\($0.label): \($0.install)" } }
            .joined(separator: "\n")
    }

    /// Every provider with its live availability, for the settings UI.
    /// `available` means installed — not authenticated, not in quota.
    func describeProviders() -> JSONValue {
        let available = host.providerAvailability()
        return .array(LLMProviders.ids.compactMap { id in
            guard let p = LLMProviders.all[id] else { return nil }
            return ["id": .string(id), "label": .string(p.label), "kind": .string(p.kind),
                    "defaultModel": .string(p.defaultModel), "install": .string(p.install),
                    "available": .bool(available[id] == true)]
        })
    }

    /// Surface a message through Notification Centre.
    func showNotification(_ title: String, _ body: String, isError: Bool = false) {
        ui.notify(title: title, body: body, isError: isError)
    }

    /// Push to every subscribed settings window (the old `webContents.send`).
    func emit(_ channel: String, _ payload: JSONValue = .null) {
        for handler in eventHandlers.values { handler(channel, payload) }
    }

    func setTrayToolTip(_ tip: String) { ui.setTrayToolTip(tip) }

    /// First line of an error message, as the JS `err.message.split('\n')[0]`.
    static func firstLine(_ error: Error) -> String {
        String(error.localizedDescription.split(separator: "\n", omittingEmptySubsequences: false).first ?? "")
    }
}

/// The dependency status the tray, panel and settings read. `codex` keeps its
/// old name — it means "some summariser is installed".
public struct DependencyReport: Equatable, Sendable {
    public var sox = false
    public var parakeet = false
    public var whisper = false
    public var transcription = false
    public var codex = false
    public var mic = false
    public var systemAudio = false
    public var lastChecked: Double?
    public init() {}

    var dependencyStatus: Dependencies.Status {
        Dependencies.Status(sox: sox, systemAudio: systemAudio, parakeet: parakeet, whisper: whisper, codex: codex, mic: mic)
    }
}

/// A detected or suggested meeting the banner is showing (`currentDetection`).
public struct Detection: Equatable, Sendable {
    public var app: String
    public var displayName: String
    public var fingerprint: String
    public var calendarEvent: CalendarEvent?
    public var bannerMode: String
    public init(app: String, displayName: String, fingerprint: String, calendarEvent: CalendarEvent?, bannerMode: String) {
        self.app = app; self.displayName = displayName; self.fingerprint = fingerprint
        self.calendarEvent = calendarEvent; self.bannerMode = bannerMode
    }
}

/// A note filed to Inbox/ waiting on the triage prompt.
public struct FilingEscalation: Equatable, Sendable {
    public var exportedPath: String
    public var candidates: [FilingCandidateInfo]
    public var manifestPath: String?
    public var noteTitle: String
}

/// Lets a non-Sendable closure ride inside a `@Sendable` one. Safe here because
/// the wrapped closures are themselves thread-safe service calls.
final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
