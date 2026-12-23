import Foundation
import XCTest
@testable import CXNotesApp
import CXNotesKit
import CXNotesRecording
import CXNotesFiling
import CXNotesProcessing

// Fakes for the coordinator's seams. Invented fixture names only (public repo).

@MainActor
final class ManualScheduler: AppScheduler {
    final class Timer: AppTimer {
        let at: Double
        let work: @MainActor () -> Void
        var cancelled = false
        init(at: Double, work: @escaping @MainActor () -> Void) { self.at = at; self.work = work }
        func cancel() { cancelled = true }
    }

    var now: Double = 1_800_000_000_000
    var timers: [Timer] = []
    var sleeps: [Double] = []

    func nowMs() -> Double { now }

    @discardableResult
    func after(ms: Double, _ work: @escaping @MainActor () -> Void) -> AppTimer {
        let t = Timer(at: now + ms, work: work)
        timers.append(t)
        return t
    }

    /// Advance the clock; fire due timers in order.
    func advance(_ ms: Double) {
        let target = now + ms
        while let next = timers.filter({ !$0.cancelled && $0.at <= target }).min(by: { $0.at < $1.at }) {
            now = next.at
            next.cancelled = true
            next.work()
        }
        now = target
    }

    var pending: Int { timers.filter { !$0.cancelled }.count }

    func sleep(ms: Double) async {
        sleeps.append(ms)
        now += ms
    }
}

@MainActor
final class FakeUI: AppUI {
    var notifications: [(title: String, body: String, isError: Bool)] = []
    var alerts: [AlertSpec] = []
    var alertResponse = 0
    var trayTitle = ""
    var toolTip = ""
    var trayMenu: [TrayMenuEntry] = []
    var panelOpen = false
    var panelShows = 0
    var panelPushes: [PanelState] = []
    var banners: [MeetingBannerContext] = []
    var bannerOpen = false
    var preRecordDrafts: [MeetingContextDraft] = []
    var preRecordOpen = false
    var silencePromptOpen = false
    var silenceShows = 0
    var silenceReason: AutoStopReason?
    var filingPrompts: [(String, [FilingCandidate])] = []
    var filingOpen = false
    var openedURLs: [String] = []
    var openedPaths: [String] = []
    var editorOpens: [(String, String)] = []
    var editorSucceeds = true
    var hotKeyRegistered = false
    var trashed: [String] = []

    func notify(title: String, body: String, isError: Bool) { notifications.append((title, body, isError)) }
    /// When set, `alert` waits on it — holds a dialog open across other work.
    var alertGate: AsyncGate?
    func alert(_ spec: AlertSpec) async -> Int {
        alerts.append(spec)
        if let gate = alertGate { await gate.wait() }
        return alertResponse
    }
    func setTrayTitle(_ title: String) { trayTitle = title }
    func setTrayToolTip(_ tip: String) { toolTip = tip }
    func setTrayMenu(_ entries: [TrayMenuEntry]) { trayMenu = entries }
    var isPanelOpen: Bool { panelOpen }
    func showPanel(_ state: PanelState) { panelOpen = true; panelShows += 1 }
    func closePanel() { panelOpen = false }
    func pushPanel(_ state: PanelState) { panelPushes.append(state) }
    func showNoteMenu(_ items: [NoteMenuItem], for note: PanelState.RecentNote) {}
    func showMeetingBanner(_ ctx: MeetingBannerContext) { banners.append(ctx); bannerOpen = true }
    func closeMeetingBanner() { bannerOpen = false }
    func showPreRecord(_ draft: MeetingContextDraft) { preRecordDrafts.append(draft); preRecordOpen = true }
    func closePreRecord() { preRecordOpen = false }
    var isPreRecordOpen: Bool { preRecordOpen }
    func showSilencePrompt(_ reason: AutoStopReason, graceSeconds: Int) { silencePromptOpen = true; silenceShows += 1; silenceReason = reason }
    func closeSilencePrompt() { silencePromptOpen = false }
    var isSilencePromptOpen: Bool { silencePromptOpen }
    func showFilingPrompt(noteTitle: String, candidates: [FilingCandidate]) { filingPrompts.append((noteTitle, candidates)); filingOpen = true }
    func closeFilingPrompt() { filingOpen = false }
    func openURL(_ url: String) -> Bool { openedURLs.append(url); return true }
    func openPath(_ path: String) -> String? { openedPaths.append(path); return nil }
    func openWithApplication(_ app: String, path: String) async -> Bool { editorOpens.append((app, path)); return editorSucceeds }
    func revealInFinder(_ path: String) {}
    func copyToClipboard(_ text: String) {}
    func moveToTrash(_ path: String) throws { trashed.append(path) }
    func chooseDirectory(title: String, defaultPath: String?, button: String) async -> String? { nil }
    func openSettingsWindow() {}
    var glassApplied: [Double] = []
    func applyGlass(_ transparency: Double) { glassApplied.append(transparency) }
    func registerMarkerHotKey(_ handler: @escaping () -> Void) -> Bool { hotKeyRegistered = true; return true }
    func unregisterMarkerHotKey() { hotKeyRegistered = false }
}

/// A recorder that records nothing, with a session directory on disk.
final class FakeRecorder: RecorderHandle {
    let isDual: Bool
    // The counters and the recording flag are touched by the recorder's async
    // methods (global executor) while tests poll them; locked so the Thread
    // Sanitizer run is clean.
    private let stateLock = NSLock()
    private var _isRecording = false
    private var _startCalls = 0
    private var _stopCalls = 0
    private var _restartCalls = 0
    private var _silentMarks = 0
    var isRecording: Bool {
        get { stateLock.withLock { _isRecording } }
        set { stateLock.withLock { _isRecording = newValue } }
    }
    var startCalls: Int {
        get { stateLock.withLock { _startCalls } }
        set { stateLock.withLock { _startCalls = newValue } }
    }
    var stopCalls: Int {
        get { stateLock.withLock { _stopCalls } }
        set { stateLock.withLock { _stopCalls = newValue } }
    }
    var restartCalls: Int {
        get { stateLock.withLock { _restartCalls } }
        set { stateLock.withLock { _restartCalls = newValue } }
    }
    var silentMarks: Int {
        get { stateLock.withLock { _silentMarks } }
        set { stateLock.withLock { _silentMarks = newValue } }
    }
    var sessionDir: String?
    var systemCaptureFile: String?
    var micFile: String?
    var startTime: Double?
    var onSystemPartChange: ((String) -> Void)?
    var onAudioSystemHang: ((AudioHang) -> Void)?
    var startError: Error?
    /// When set, `start()` waits on it — holds the awaited start open.
    var startGate: AsyncGate?
    var stopDelayNs: UInt64 = 0
    var duration: Double = 61_000
    /// When set, `stop()` waits on it AFTER flipping `isRecording` — holds the
    /// stop drain open with the recorder already reporting "not recording",
    /// the worst case for anything that only checks `isRecording`.
    var stopGate: AsyncGate?
    let root: String

    init(isDual: Bool, root: String) { self.isDual = isDual; self.root = root }

    func start(warning: @escaping (String) -> Void) async throws -> RecorderStartInfo {
        startCalls += 1
        if let gate = startGate { await gate.wait() }
        if let e = startError { throw e }
        isRecording = true
        startTime = 1_800_000_000_000
        if isDual {
            let dir = join(root, "recordings", "2026-01-01T10-00-00_session")
            FS.mkdirp(dir)
            sessionDir = dir
            systemCaptureFile = join(dir, "system.wav")
            micFile = join(dir, "mic.wav")
            return RecorderStartInfo(sessionDir: dir)
        }
        systemCaptureFile = join(root, "recordings", "single.wav")
        return RecorderStartInfo(filepath: systemCaptureFile)
    }

    func stop() async throws -> RecorderStopInfo {
        stopCalls += 1
        isRecording = false
        if let gate = stopGate { await gate.wait() }
        if stopDelayNs > 0 { try? await Task.sleep(nanoseconds: stopDelayNs) }
        return isDual ? RecorderStopInfo(sessionDir: sessionDir, duration: 60_000, systemSize: 1, micSize: 1)
                      : RecorderStopInfo(filepath: systemCaptureFile, duration: 60_000, size: 1)
    }

    var restartResult: (Bool, String?) = (true, nil)
    /// Whether a gated restart also moves the current part (a test holding the
    /// result back to simulate a NEWER restart turns this off).
    var movesPartOnRestart = true
    /// When set, the restart's result is held until the gate opens.
    var restartGate: AsyncGate?
    func restartSystemCapture(_ reason: String, warning: @escaping (String) -> Void) async -> (restarted: Bool, file: String?) {
        restartCalls += 1
        if let gate = restartGate { await gate.wait() }
        // As the real adapter: a successful restart has already moved the
        // recorder's current part to the new file (the recorder fires
        // `onSystemPartChange` before `restartSystemCapture` returns).
        if restartResult.0, let file = restartResult.1, systemCaptureFile != nil, restartGate == nil || movesPartOnRestart {
            systemCaptureFile = file
        }
        return restartResult
    }

    func durationMs() -> Double { duration }
    func trackStatuses() -> [String: String] { ["system": "recording", "mic": "recording"] }
    func markSystemSilent() { silentMarks += 1 }
    func cleanup() { isRecording = false }
}

final class FakeLoginItems: LoginItemService {
    var openAtLogin = false
    var writes: [Bool] = []
    /// The NEXT read after a write throws (registration done, verification fails).
    var failReadAfterNextWrite = false
    /// How many reads after the next write throw (overrides the flag above).
    var failReadsAfterNextWrite = 0
    /// Reads that throw from now on (an unreadable OS state).
    var failReads = 0
    private var failNextRead = false
    /// Writes after the first are refused (macOS rejecting the rollback).
    var refuseWritesAfterFirst = false
    func read() throws -> (openAtLogin: Bool, status: String) {
        if failReads > 0 { failReads -= 1; throw CXNotesError("could not read login items") }
        if failNextRead { failNextRead = false; throw CXNotesError("could not read login items") }
        return (openAtLogin, openAtLogin ? "enabled" : "not-registered")
    }
    func setOpenAtLogin(_ enabled: Bool) throws {
        if refuseWritesAfterFirst && !writes.isEmpty { writes.append(enabled); return }
        writes.append(enabled); openAtLogin = enabled
        if failReadAfterNextWrite { failReadAfterNextWrite = false; failNextRead = true }
        if failReadsAfterNextWrite > 0 { failReads = failReadsAfterNextWrite; failReadsAfterNextWrite = 0 }
    }
}

/// Counters and canned answers the fake services read.
@MainActor
final class Harness {
    let root: String
    let store: SettingsStore
    let ui = FakeUI()
    /// Whether each blocking host probe ran on the main thread.
    let probeThreads = ThreadLog()
    let scheduler = ManualScheduler()
    let loginItems = FakeLoginItems()
    var recordersMade: [(isDual: Bool, recorder: FakeRecorder)] = []
    var nextDualStartError: Error?
    var dualStartGate: AsyncGate?
    /// When set, every capture probe waits on it before answering.
    var verifyGate: AsyncGate?
    var detectCalls = 0
    var detectResult: String?
    var verdicts: [CaptureVerdict?] = []
    var verifyCalls = 0
    var classifyResult: FilingDecision?
    var classifyCalls = 0
    var exports: [(notes: String, vault: String?, sub: String?, existing: String?)] = []
    var exportThrowsForSubdirectory = false
    var providers: [String: Bool] = ["codex": false, "claude": false, "ollama": false]
    var processedSessions = 0
    /// What the speech check answers (nil = could not tell).
    let speech = LockedValue<Double?>(nil)
    var isPackagedInstall = true
    /// Holds the NEXT default-microphone probe open (one shot) until released.
    let micProbeHold = ProbeHold()
    /// Where the host finds `uvx` (nil = not installed).
    let uvPath = LockedValue<String?>("/opt/homebrew/bin/uvx")
    /// The transcriber's resolved Parakeet runner — a standalone
    /// `parakeet-mlx`, else `uvx` (nil = neither).
    let parakeetRunnerPath = LockedValue<String?>("/opt/homebrew/bin/uvx")
    lazy var coordinator: Coordinator = Coordinator(environment: makeEnvironment())

    init() {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("cxnotes-app-tests-\(UUID().uuidString)")
        FS.mkdirp(root)
        let paths = AppPaths(home: root)
        store = SettingsStore(path: join(root, "config.json"), paths: paths)
        store.set("outputDirectory", .string(join(root, "out")))
        store.set("autoProcess", false)
        store.set("meetingDetectionEnabled", false)
    }

    var dual: FakeRecorder? { recordersMade.last(where: { $0.isDual })?.recorder }
    var single: FakeRecorder? { recordersMade.last(where: { !$0.isDual })?.recorder }

    func makeEnvironment() -> AppEnvironment {
        let services = ProcessingServices(
            trimSilence: { _ in TrimResult(trimmed: false) },
            measureWavPeak: { _ in nil },
            transcribe: { _, _, _ in throw CXNotesError("no transcriber in tests") },
            transcribeSession: { _, _, _, _ in throw CXNotesError("no transcriber in tests") },
            generateNotes: { _, _, _ in throw CXNotesError("no LLM in tests") },
            generateSessionNotes: { _, _, _, _ in throw CXNotesError("no LLM in tests") },
            runLLM: { _, _ in "" },
            classifyNote: { [unowned self] _, _, _, _ in
                await MainActor.run { self.classifyCalls += 1 }
                return await MainActor.run { self.classifyResult }
            },
            exportNotes: { [unowned self] notes, vault, options in
                try MainActor.assumeIsolated {
                    self.exports.append((notes, vault, options.subdirectory, options.existingPath))
                    if options.subdirectory != nil && self.exportThrowsForSubdirectory { throw CXNotesError("disk full") }
                }
                guard let vault else { return nil }
                return join(vault, options.subdirectory ?? "", "Note 01.01.26.md")
            },
            slideOcr: { _ in ([], nil) })
        let host = HostProbes(
            resolveBinary: { $0 == "sox" ? "/opt/homebrew/bin/sox" : nil },
            findUv: { [uvPath] in uvPath.value },
            verifyWhisper: { WhisperStatus(installed: false, error: "not installed") },
            providerAvailability: { [unowned self] in MainActor.assumeIsolated { self.providers } },
            checkSck: { SckStatus(available: true, permitted: true, reason: nil) },
            verifyInputDevice: { [probeThreads] _ in probeThreads.append(Thread.isMainThread); return true },
            findDefaultMicrophone: { [probeThreads, micProbeHold] in
                probeThreads.append(Thread.isMainThread)
                micProbeHold.passThrough()
                return "Built-in Microphone"
            },
            listInputDevices: { [probeThreads] in probeThreads.append(Thread.isMainThread); return [] },
            pmsetAssertions: { [probeThreads] in probeThreads.append(Thread.isMainThread); return nil },
            companionProvider: { nil },
            findParakeetRunner: { [parakeetRunnerPath] in parakeetRunnerPath.value })
        var env = AppEnvironment(
            store: store, ui: ui, scheduler: scheduler, services: services, host: host, paths: AppPaths(home: root),
            isPackaged: true, resourcesPath: join(root, "Resources"), repoDir: nil, version: "test",
            makeRecorder: { [unowned self] config, isDual in
                let r = FakeRecorder(isDual: isDual, root: config.outputDir)
                if isDual, let e = self.nextDualStartError { r.startError = e }
                if isDual { r.startGate = self.dualStartGate }
                self.recordersMade.append((isDual, r))
                return r
            },
            makeLevelMonitor: { LevelMonitor(callback: $0, clock: ManualClock()) },
            makeCalendarSource: { _ in NullCalendarSource() },
            makeStartupLaunch: { [unowned self] store in
                StartupLaunch(service: self.loginItems, store: store, isPackagedApp: self.isPackagedInstall)
            },
            detectVault: { [unowned self] prefer in
                MainActor.assumeIsolated {
                    self.detectCalls += 1
                    return self.detectResult
                }
            },
            verifyCapture: { [unowned self] _, _ in
                let gate: AsyncGate? = await MainActor.run {
                    self.verifyCalls += 1
                    return self.verifyGate
                }
                if let gate { await gate.wait() }
                return await MainActor.run { self.verdicts.isEmpty ? nil : self.verdicts.removeFirst() }
            },
            runCommand: { _, _ in ProcessResultLite(exitCode: 0) },
            drainProcesses: { (0, 0) },
            quit: {})
        env.speechConfidence = { [speech] _ in speech.value }
        return env
    }

    /// Start a recording through the real start path (fake recorder).
    func startRecording(title: String = "Weekly sync") async {
        await coordinator.startRecordingWithContext(CXNotesFiling.MeetingContext(title: title), trigger: "test")
    }

    func cleanup() { try? FileManager.default.removeItem(atPath: root) }
}

final class NullCalendarSource: CalendarSource, @unchecked Sendable {
    func isAvailable() -> Bool { false }
    func ensurePermission() async -> CalendarPermission { .denied }
    func getUpcomingEvents(windowMinutes: Int) async -> UpcomingEventsResult { UpcomingEventsResult(events: []) }
    func getCurrentEvent() async -> CurrentEventResult { CurrentEventResult(event: nil) }
}

/// Let detached `Task { @MainActor … }` work queued by the coordinator run.
@MainActor
func drainMainQueue(_ rounds: Int = 20) async {
    for _ in 0..<rounds { await Task.yield() }
}

/// A gate an async fake waits on until the test opens it.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var _arrivals = 0

    var arrivals: Int { lock.withLock { _arrivals } }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                _arrivals += 1
                if isOpen { return true }
                waiters.append(c)
                return false
            }
            if resumeNow { c.resume() }
        }
    }

    func open() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

/// Poll (yielding the main actor) until `condition` holds, or ~2 s pass.
@MainActor
func until(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<1000 where !condition() { try? await Task.sleep(nanoseconds: 2_000_000) }
}


/// A one-shot hold for a blocking (synchronous, off-main) host probe: once
/// armed, the next caller blocks until `release()`; later callers pass.
final class ProbeHold: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var _arrived = false
    private let semaphore = DispatchSemaphore(value: 0)
    var arrived: Bool { lock.withLock { _arrived } }
    func arm() { lock.withLock { armed = true } }
    func passThrough() {
        let hold: Bool = lock.withLock {
            guard armed else { return false }
            armed = false
            _arrived = true
            return true
        }
        if hold { _ = semaphore.wait(timeout: .now() + 5) }
    }
    func release() { semaphore.signal() }
}

final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

final class ThreadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [Bool] = []
    func append(_ onMain: Bool) { lock.lock(); _all.append(onMain); lock.unlock() }
    var all: [Bool] { lock.lock(); defer { lock.unlock() }; return _all }
}
