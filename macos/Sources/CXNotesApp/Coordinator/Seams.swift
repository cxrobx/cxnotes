import Foundation
import CXNotesKit
import CXNotesRecording
import CXNotesFiling
import CXNotesProcessing

// The seams the coordinator is written against.
//
// main.js reached straight for `new DualTrackRecorder(...)`, `dialog`,
// `setTimeout` and `fs`, which is why none of its stop path, banner logic,
// filing fallback or probe gating could be tested without Electron. Here every
// one of those is a protocol or a closure, so the coordinator runs headless in
// XCTest against fakes, and `AppEnvironment.live` wires the real thing.
//
// App-level value types (`RecorderStopInfo`, `CaptureVerdict`, `FilingDecision`…)
// mirror the module types whose memberwise initialisers are internal to their
// own module — a test in this target could not construct those.
//
// Public surface:
//   RecorderHandle (+ RecorderStartInfo / RecorderStopInfo / AudioHang)
//   RecorderConfig, AppScheduler / AppTimer, CaptureVerdict, SckStatus
//   FilingDecision / FilingCandidateInfo, ProcessingServices, HostProbes
//   AppUI — everything the coordinator shows, and nothing it decides
//   AlertSpec

// MARK: - Recorders

public struct RecorderStartInfo: Equatable, Sendable {
    public var sessionDir: String?
    public var filepath: String?
    public init(sessionDir: String? = nil, filepath: String? = nil) { self.sessionDir = sessionDir; self.filepath = filepath }
}

public struct RecorderStopInfo: Equatable, Sendable {
    public var sessionDir: String?
    public var filepath: String?
    public var duration: Double
    public var systemSize: Int64
    public var micSize: Int64
    public var size: Int64
    public init(sessionDir: String? = nil, filepath: String? = nil, duration: Double = 0, systemSize: Int64 = 0,
                micSize: Int64 = 0, size: Int64 = 0) {
        self.sessionDir = sessionDir; self.filepath = filepath; self.duration = duration
        self.systemSize = systemSize; self.micSize = micSize; self.size = size
    }
}

/// Neither track opened at start (gotcha #26).
public struct AudioHang: Sendable {
    public var evidence: HangEvidence?
    public init(evidence: HangEvidence? = nil) { self.evidence = evidence }
}

/// One recorder — `DualTrackRecorder` or the single-track `Recorder` — as the
/// coordinator drives it.
public protocol RecorderHandle: AnyObject {
    var isDual: Bool { get }
    var isRecording: Bool { get }
    /// Dual-track only: system-only has no session directory (invariant #13).
    var sessionDir: String? { get }
    /// The file the system capture is writing RIGHT NOW (parts move after a restart, invariant #22).
    var systemCaptureFile: String? { get }
    var micFile: String? { get }
    var startTime: Double? { get }
    var onSystemPartChange: ((String) -> Void)? { get set }
    var onAudioSystemHang: ((AudioHang) -> Void)? { get set }
    func start(warning: @escaping (String) -> Void) async throws -> RecorderStartInfo
    func stop() async throws -> RecorderStopInfo
    func restartSystemCapture(_ reason: String, warning: @escaping (String) -> Void) async -> (restarted: Bool, file: String?)
    func durationMs() -> Double
    func trackStatuses() -> [String: String]
    /// The JS set `manifest.tracks.system.status = 'silent'` here. See the adapter.
    func markSystemSilent()
    func cleanup()
}

public struct RecorderConfig {
    public var outputDir: String
    public var micDevice: String?
    public var systemLabel: String
    public var micLabel: String
    public var meetingContext: CXNotesRecording.MeetingContext
    public var slideCaptureEnabled: Bool
    public var slideSourceBundle: String?
    public var callCaptureEnabled: Bool
}

// MARK: - Time

public protocol AppTimer: AnyObject { func cancel() }

/// `setTimeout` on the main actor. Production uses the main queue; tests use a
/// manual scheduler they advance by hand.
@MainActor
public protocol AppScheduler: AnyObject {
    func nowMs() -> Double
    @discardableResult
    func after(ms: Double, _ work: @escaping @MainActor () -> Void) -> AppTimer
    func sleep(ms: Double) async
}

// MARK: - Probe / capture

/// The probe's verdict in the coordinator's own terms (a `ProbeResult` mapped).
public struct CaptureVerdict: Equatable, Sendable {
    public var verdict: String          // probing / alive / dead / inconclusive
    public var confidence: String?
    public var reason: String?
    public var peak: Int?
    public init(verdict: String, confidence: String? = nil, reason: String? = nil, peak: Int? = nil) {
        self.verdict = verdict; self.confidence = confidence; self.reason = reason; self.peak = peak
    }
}

public struct SckStatus: Equatable, Sendable {
    public var available: Bool
    public var permitted: Bool?
    public var reason: String?
    public init(available: Bool, permitted: Bool?, reason: String?) {
        self.available = available; self.permitted = permitted; self.reason = reason
    }
}

// MARK: - Filing

public struct FilingCandidateInfo: Equatable, Sendable {
    public var id: String
    public var rel: String
    public var dir: String?
    public var score: Double
    public init(id: String, rel: String, dir: String?, score: Double = 0) {
        self.id = id; self.rel = rel; self.dir = dir; self.score = score
    }
}

/// `NoteFiler.Decision` in the coordinator's own terms.
public struct FilingDecision: Equatable, Sendable {
    public var destinationRel: String
    public var method: String           // deterministic / llm / catch-all / inbox
    public var confidence: Double
    public var reason: String
    public var candidates: [FilingCandidateInfo]
    public init(destinationRel: String, method: String, confidence: Double, reason: String,
                candidates: [FilingCandidateInfo] = []) {
        self.destinationRel = destinationRel; self.method = method; self.confidence = confidence
        self.reason = reason; self.candidates = candidates
    }
}

// MARK: - Processing

/// Everything the pipeline calls, as closures (the JS imported these modules).
public struct ProcessingServices {
    public var trimSilence: (String) async -> TrimResult
    public var measureWavPeak: (String) -> WavPeak?
    public var transcribe: (_ wav: String, _ outputDir: String, _ progress: @escaping @Sendable (Int) -> Void) async throws -> String
    public var transcribeSession: (_ sessionDir: String, _ outputDir: String, _ progress: @escaping @Sendable (Int) -> Void,
                                   _ useSharedTranscript: Bool) async throws -> SessionTranscripts
    public var generateNotes: (_ transcript: String, _ progress: @escaping (Int) -> Void, _ options: LLMOptions) async throws -> String
    public var generateSessionNotes: (_ merged: String, _ manifest: JSONValue, _ progress: @escaping (Int) -> Void,
                                      _ options: LLMOptions) async throws -> String
    public var runLLM: (_ prompt: String, _ options: LLMOptions) async throws -> String
    public var classifyNote: (_ signals: NoteFiler.Signals, _ vaultDir: String, _ rules: [JSONValue],
                              _ runLLM: @escaping NoteFiler.RunLLM) async -> FilingDecision?
    public var exportNotes: (_ notesPath: String, _ vaultDir: String?, _ options: ExportOptions) throws -> String?
    /// The slide helper's `--ocr` mode (the old `runSlideOcr(binary, dir)`).
    public var slideOcr: (_ slidesDir: String) async -> (slides: [Slide], error: String?)

    public init(trimSilence: @escaping (String) async -> TrimResult,
                measureWavPeak: @escaping (String) -> WavPeak?,
                transcribe: @escaping (String, String, @escaping @Sendable (Int) -> Void) async throws -> String,
                transcribeSession: @escaping (String, String, @escaping @Sendable (Int) -> Void, Bool) async throws -> SessionTranscripts,
                generateNotes: @escaping (String, @escaping (Int) -> Void, LLMOptions) async throws -> String,
                generateSessionNotes: @escaping (String, JSONValue, @escaping (Int) -> Void, LLMOptions) async throws -> String,
                runLLM: @escaping (String, LLMOptions) async throws -> String,
                classifyNote: @escaping (NoteFiler.Signals, String, [JSONValue], @escaping NoteFiler.RunLLM) async -> FilingDecision?,
                exportNotes: @escaping (String, String?, ExportOptions) throws -> String?,
                slideOcr: @escaping (String) async -> ([Slide], String?)) {
        self.trimSilence = trimSilence; self.measureWavPeak = measureWavPeak; self.transcribe = transcribe
        self.transcribeSession = transcribeSession; self.generateNotes = generateNotes
        self.generateSessionNotes = generateSessionNotes; self.runLLM = runLLM; self.classifyNote = classifyNote
        self.exportNotes = exportNotes
        self.slideOcr = { dir in let r = await slideOcr(dir); return (r.0, r.1) }
    }
}

/// `Transcriber.verifyInstallation()`'s answer in the coordinator's own terms.
public struct WhisperStatus: Equatable, Sendable {
    public var installed: Bool
    public var binaryPath: String?
    public var modelPath: String?
    public var error: String?
    public init(installed: Bool, binaryPath: String? = nil, modelPath: String? = nil, error: String? = nil) {
        self.installed = installed; self.binaryPath = binaryPath; self.modelPath = modelPath; self.error = error
    }
}

/// What the dependency check and preflight probe on the host.
public struct HostProbes {
    public var resolveBinary: (String) -> String?
    public var findUv: () -> String?
    /// What the transcriber would run Parakeet with (`parakeetCommand()`): a
    /// standalone `parakeet-mlx`, else `uvx`. Nil when neither is installed.
    public var findParakeetRunner: () -> String?
    public var verifyWhisper: () -> WhisperStatus
    public var providerAvailability: () -> [String: Bool]
    public var checkSck: () async -> SckStatus
    public var verifyInputDevice: (String) -> Bool
    public var findDefaultMicrophone: () -> String?
    public var listInputDevices: () -> [AudioInputDevice]
    /// `pmset -g assertions` (nil on failure) — the slide-capture source hint.
    public var pmsetAssertions: () -> String?
    /// Meeting Copilot's presence file, if a companion is live.
    public var companionProvider: () -> String?

    public init(resolveBinary: @escaping (String) -> String?, findUv: @escaping () -> String?,
                verifyWhisper: @escaping () -> WhisperStatus, providerAvailability: @escaping () -> [String: Bool],
                checkSck: @escaping () async -> SckStatus, verifyInputDevice: @escaping (String) -> Bool,
                findDefaultMicrophone: @escaping () -> String?, listInputDevices: @escaping () -> [AudioInputDevice],
                pmsetAssertions: @escaping () -> String?, companionProvider: @escaping () -> String?,
                findParakeetRunner: (() -> String?)? = nil) {
        self.resolveBinary = resolveBinary; self.findUv = findUv; self.verifyWhisper = verifyWhisper
        self.findParakeetRunner = findParakeetRunner ?? findUv
        self.providerAvailability = providerAvailability; self.checkSck = checkSck
        self.verifyInputDevice = verifyInputDevice; self.findDefaultMicrophone = findDefaultMicrophone
        self.listInputDevices = listInputDevices; self.pmsetAssertions = pmsetAssertions
        self.companionProvider = companionProvider
    }
}

// MARK: - UI

/// A native alert, as `dialog.showMessageBox` options.
public struct AlertSpec: Equatable {
    public enum Style: String { case info, warning, error }
    public var style: Style
    public var title: String
    public var message: String
    public var detail: String
    public var buttons: [String]
    public init(style: Style = .info, title: String = "", message: String, detail: String = "", buttons: [String] = ["OK"]) {
        self.style = style; self.title = title; self.message = message; self.detail = detail; self.buttons = buttons
    }
}

/// Everything the coordinator shows. It decides nothing: every button calls
/// back into one of the coordinator's guarded paths (invariant #15).
@MainActor
public protocol AppUI: AnyObject {
    // Notifications and alerts
    func notify(title: String, body: String, isError: Bool)
    /// Returns the index of the button pressed.
    func alert(_ spec: AlertSpec) async -> Int

    // Status item
    func setTrayTitle(_ title: String)
    func setTrayToolTip(_ tip: String)
    func setTrayMenu(_ entries: [TrayMenuEntry])

    // Menu-bar panel
    var isPanelOpen: Bool { get }
    func showPanel(_ state: PanelState)
    func closePanel()
    func pushPanel(_ state: PanelState)
    func showNoteMenu(_ items: [NoteMenuItem], for note: PanelState.RecentNote)

    // Floating prompts
    func showMeetingBanner(_ ctx: MeetingBannerContext)
    func closeMeetingBanner()
    func showPreRecord(_ draft: MeetingContextDraft)
    func closePreRecord()
    var isPreRecordOpen: Bool { get }
    func showSilencePrompt(_ reason: AutoStopReason, graceSeconds: Int)
    func closeSilencePrompt()
    var isSilencePromptOpen: Bool { get }
    func showFilingPrompt(noteTitle: String, candidates: [FilingCandidate])
    func closeFilingPrompt()

    // System
    func openURL(_ url: String) -> Bool
    /// `shell.openPath`: nil on success, else an error string.
    func openPath(_ path: String) -> String?
    /// `open -a <app> <path>`; false when the app could not open it.
    func openWithApplication(_ app: String, path: String) async -> Bool
    func revealInFinder(_ path: String)
    func copyToClipboard(_ text: String)
    func moveToTrash(_ path: String) throws
    func chooseDirectory(title: String, defaultPath: String?, button: String) async -> String?
    func openSettingsWindow()
    func applyGlass(_ transparency: Double)
    func registerMarkerHotKey(_ handler: @escaping () -> Void) -> Bool
    func unregisterMarkerHotKey()
}
