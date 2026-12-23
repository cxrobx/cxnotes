import Foundation
import CXNotesKit
import CXNotesCapture
import CXNotesRecording
import CXNotesFiling
import CXNotesProcessing

/// Everything the coordinator is built from. `AppEnvironment.live(ui:)` is the
/// real app; tests assemble one from fakes.
@MainActor
public struct AppEnvironment {
    public var store: SettingsStore
    public var ui: AppUI
    public var scheduler: AppScheduler
    public var services: ProcessingServices
    public var host: HostProbes
    public var paths: AppPaths
    public var isPackaged: Bool
    public var resourcesPath: String
    public var repoDir: String?
    public var version: String
    /// Build a recorder (`isDual`: DualTrackRecorder, else the single-track
    /// Recorder). Nil when a dual recorder cannot be built.
    public var makeRecorder: (RecorderConfig, _ isDual: Bool) -> RecorderHandle?
    public var makeLevelMonitor: (@escaping LevelMonitor.Callback) -> LevelMonitor
    public var makeCalendarSource: (SettingsStore) -> CalendarSource
    public var makeStartupLaunch: (SettingsStore) -> StartupLaunch
    public var detectVault: (_ preferPaths: [String]) -> String?
    public var verifyCapture: (_ file: String, _ amplitude: Double) async -> CaptureVerdict?
    public var runCommand: (_ exe: String, _ args: [String]) async -> ProcessResultLite
    public var drainProcesses: () async -> (termed: Int, killed: Int)
    public var quit: () -> Void
    /// Ask macOS for System Audio Recording now, outside a meeting (invariant
    /// #26): the first-ever tap blocks about a minute on the prompt.
    public var requestCallAudioAccess: () -> Void = {}
    /// How sure we are (0…1) that someone is speaking at the end of this WAV;
    /// nil = could not tell, and the silence watcher judges by level alone.
    public var speechConfidence: @Sendable (String) async -> Double? = { _ in nil }

    public init(store: SettingsStore, ui: AppUI, scheduler: AppScheduler, services: ProcessingServices, host: HostProbes,
                paths: AppPaths, isPackaged: Bool, resourcesPath: String, repoDir: String?, version: String,
                makeRecorder: @escaping (RecorderConfig, Bool) -> RecorderHandle?,
                makeLevelMonitor: @escaping (@escaping LevelMonitor.Callback) -> LevelMonitor,
                makeCalendarSource: @escaping (SettingsStore) -> CalendarSource,
                makeStartupLaunch: @escaping (SettingsStore) -> StartupLaunch,
                detectVault: @escaping ([String]) -> String?,
                verifyCapture: @escaping (String, Double) async -> CaptureVerdict?,
                runCommand: @escaping (String, [String]) async -> ProcessResultLite,
                drainProcesses: @escaping () async -> (termed: Int, killed: Int),
                quit: @escaping () -> Void) {
        self.store = store; self.ui = ui; self.scheduler = scheduler; self.services = services; self.host = host
        self.paths = paths; self.isPackaged = isPackaged; self.resourcesPath = resourcesPath; self.repoDir = repoDir
        self.version = version; self.makeRecorder = makeRecorder; self.makeLevelMonitor = makeLevelMonitor
        self.makeCalendarSource = makeCalendarSource; self.makeStartupLaunch = makeStartupLaunch
        self.detectVault = detectVault; self.verifyCapture = verifyCapture; self.runCommand = runCommand
        self.drainProcesses = drainProcesses; self.quit = quit
    }
}

/// A finished command (the parts the coordinator reads).
public struct ProcessResultLite: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr
    }
}

// MARK: - Live wiring

extension AppEnvironment {
    /// The bundle is "packaged" when it runs from a `.app`; only the installed
    /// `/Applications/CXNotes.app` may register a login item.
    static var bundlePath: String { Bundle.main.bundlePath }
    public static var runningAsApp: Bool { bundlePath.hasSuffix(".app") }
    public static var runningInstalled: Bool { bundlePath == AppPaths.installedAppPath }

    public static func live(ui: AppUI, store: SettingsStore = SettingsStore(),
                            registry: ProcessRegistry = .shared) -> AppEnvironment {
        let helpers = InProcessCaptureHelpers(registry: registry)
        let paths = AppPaths.default
        let transcriber = Transcriber()
        let llm = LLMRunner()
        let summariser = Summariser(llm: llm)

        let services = ProcessingServices(
            trimSilence: { await AudioProcessing.trimSilence($0) },
            measureWavPeak: { AudioProcessing.measureWavPeak($0) },
            transcribe: { wav, out, progress in try await transcriber.transcribe(wav, outputDir: out, progress: progress) },
            transcribeSession: { dir, out, progress, shared in
                try await transcriber.transcribeSession(sessionDir: dir, outputDir: out, progress: progress,
                                                        useSharedTranscript: shared)
            },
            generateNotes: { t, progress, options in
                try await summariser.generateNotes(transcriptPath: t, progress: progress, options: options)
            },
            generateSessionNotes: { merged, manifest, progress, options in
                try await summariser.generateSessionNotes(mergedTranscriptPath: merged, manifest: manifest,
                                                          progress: progress, options: options)
            },
            runLLM: { prompt, options in try await llm.runLLM(prompt, options: options) },
            classifyNote: { signals, vault, rules, run in
                guard let d = await NoteFiler.classifyNote(signals, vaultDir: vault, rules: rules, runLLM: run) else { return nil }
                return FilingDecision(destinationRel: d.destinationRel, method: d.method.rawValue, confidence: d.confidence,
                                      reason: d.reason,
                                      candidates: d.candidates.map { FilingCandidateInfo(id: $0.id, rel: $0.rel, dir: $0.dir, score: $0.score) })
            },
            exportNotes: { notes, vault, options in
                try NoteNaming.exportNotesToObsidian(notesPath: notes, vaultDir: vault, options: options)
            },
            slideOcr: { dir in await SlideOCRViaHelpers.run(helpers: helpers, slidesDir: dir) })

        let host = HostProbes(
            resolveBinary: { BinaryResolver.resolveCached($0) },
            findUv: { transcriber.findUv() },
            verifyWhisper: {
                let w = transcriber.verifyInstallation()
                return WhisperStatus(installed: w.installed, binaryPath: w.binaryPath, modelPath: w.modelPath, error: w.error)
            },
            providerAvailability: { llm.providerAvailability() },
            checkSck: {
                let s = await AudioDevices.checkSckAvailable(helpers: helpers)
                return SckStatus(available: s.available, permitted: s.permitted, reason: s.reason)
            },
            verifyInputDevice: { AudioDevices.verifyInputDevice($0) },
            findDefaultMicrophone: { AudioDevices.findDefaultMicrophone()?.name },
            listInputDevices: { AudioDevices.listInputDevices() },
            pmsetAssertions: {
                guard let r = ProcessRunner.runSync("/usr/bin/pmset", ["-g", "assertions"], timeout: 3), r.exitCode == 0
                else { return nil }
                return r.stdout
            },
            companionProvider: { CompanionTranscript().checkForProvider()?.app },
            findParakeetRunner: { transcriber.parakeetCommand()?.cmd })

        let resources = Bundle.main.resourcePath ?? bundlePath
        var env = AppEnvironment(
            store: store, ui: ui, scheduler: MainScheduler(), services: services, host: host, paths: paths,
            isPackaged: runningAsApp, resourcesPath: resources, repoDir: Transcriber.defaultDevRepoDir(),
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            makeRecorder: { config, isDual in
                if isDual {
                    guard let mic = config.micDevice else { return nil }
                    let slide = config.slideCaptureEnabled ? SlideCaptureSession(helpers: helpers) : nil
                    // Registered for the quit drain (invariants #3/#21) by the helpers' registry.
                    let call = config.callCaptureEnabled ? CallCaptureSession(helpers: helpers) : nil
                    let dual = DualTrackRecorder(
                        outputDir: config.outputDir, micDevice: mic, systemLabel: config.systemLabel,
                        micLabel: config.micLabel, meetingContext: config.meetingContext, helpers: helpers,
                        slideCapture: slide, slideOptions: SlideOptions(sourceBundle: config.slideSourceBundle),
                        callCapture: call)
                    return DualRecorderAdapter(dual)
                }
                return SingleRecorderAdapter(Recorder(outputDir: config.outputDir, helpers: helpers))
            },
            makeLevelMonitor: { LevelMonitor(callback: $0) },
            makeCalendarSource: { createCalendarSource(store: $0, helpers: helpers, paths: paths) },
            makeStartupLaunch: { store in
                // Only the installed app registers itself; a dev build or a copy
                // in dist/ must never take over the login item.
                StartupLaunch(service: MainAppLoginItemService(), store: store, isPackagedApp: runningInstalled)
            },
            detectVault: { VaultLocator.detect(home: paths.home, preferPaths: $0) },
            verifyCapture: { file, amplitude in
                let r = await ProbeRunner.verifyCapture(filePath: file, amplitude: amplitude, registry: registry)
                return CaptureVerdict(verdict: r.verdict.rawValue, confidence: r.confidence, reason: r.reason, peak: r.peak)
            },
            runCommand: { exe, args in
                guard let r = try? await ProcessRunner.run(exe, args, registry: registry) else {
                    return ProcessResultLite(exitCode: -1, stderr: "Could not start \(exe)")
                }
                return ProcessResultLite(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr)
            },
            drainProcesses: {
                let r = await registry.shutdown()
                return (r.termed, r.killed)
            },
            quit: { AppTerminator.requestQuit() })
        env.speechConfidence = { path in
            await Task.detached(priority: .utility) { SpeechDetector.confidence(inTailOf: path) }.value
        }
        env.requestCallAudioAccess = {
            guard helpers.isAvailable(.callTap) else {
                cxlog.warn("Call audio: call taps unavailable — cannot request System Audio Recording")
                return
            }
            // A denied grant cannot be read back — it records silence — so the
            // result is only ever "asked"; the `silent-tap` warning covers a refusal.
            Task {
                let r = await helpers.run(.callTap, arguments: ["--request-access"], timeout: 180)
                for line in r.stdout.split(separator: "\n") { cxlog.info("[call-audio-tap] \(line)") }
            }
        }
        return env
    }
}

/// The NSApplication quit, behind a seam so Coordinator stays AppKit-free.
@MainActor
public enum AppTerminator {
    public static var requestQuit: () -> Void = {}
}

// MARK: - Main-queue scheduler

@MainActor
public final class MainScheduler: AppScheduler {
    final class Token: AppTimer {
        let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }

    public init() {}
    public func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

    @discardableResult
    public func after(ms: Double, _ work: @escaping @MainActor () -> Void) -> AppTimer {
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(max(0, ms))), execute: item)
        return Token(item)
    }

    public func sleep(ms: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, ms) * 1_000_000))
    }
}

// MARK: - Recorder adapters

/// `DualTrackRecorder` as a `RecorderHandle`. The CURRENT system part comes
/// from the recorder itself (`currentSystemPartFile`), so the probe and the
/// monitor read the file being written right now whatever order the
/// part-change callbacks arrive in.
final class DualRecorderAdapter: RecorderHandle {
    let recorder: DualTrackRecorder
    private let lock = NSLock()

    init(_ recorder: DualTrackRecorder) {
        self.recorder = recorder
        recorder.onSystemPartChange = { [weak self] file in
            guard let self else { return }
            self.onSystemPartChange?(file)
        }
        recorder.onAudioSystemHang = { [weak self] info in self?.onAudioSystemHang?(AudioHang(evidence: info.evidence)) }
    }

    var isDual: Bool { true }
    var isRecording: Bool { recorder.isRecording }
    var sessionDir: String? { recorder.sessionDir }
    /// The recorder's own current part — never the last callback to arrive,
    /// which a delayed older callback could set back (sixth review, item 5).
    var systemCaptureFile: String? { recorder.currentSystemPartFile }
    var micFile: String? { recorder.micFile }
    var startTime: Double? { recorder.startTime }
    var onSystemPartChange: ((String) -> Void)?
    var onAudioSystemHang: ((AudioHang) -> Void)?

    func start(warning: @escaping (String) -> Void) async throws -> RecorderStartInfo {
        let r = try await recorder.start(warningCallback: warning)
        return RecorderStartInfo(sessionDir: r.sessionDir)
    }


    func stop() async throws -> RecorderStopInfo {
        let r = try await recorder.stop()
        return RecorderStopInfo(sessionDir: r.sessionDir, duration: r.duration, systemSize: r.systemSize, micSize: r.micSize)
    }

    func restartSystemCapture(_ reason: String, warning: @escaping (String) -> Void) async -> (restarted: Bool, file: String?) {
        let r = await recorder.restartSystemCapture(reason, warningCallback: warning)
        return (r.restarted, r.file)
    }

    func durationMs() -> Double { recorder.getStatus()?.duration ?? 0 }
    func trackStatuses() -> [String: String] {
        guard let s = recorder.getStatus() else { return [:] }
        return ["system": s.systemStatus ?? "", "mic": s.micStatus ?? ""]
    }

    /// main.js wrote `manifest.tracks.system.status = 'silent'` on a dead
    /// verdict. Measuring the file at stop is NOT a substitute: the probe
    /// proves the other side is missing even when the file holds sound (a
    /// tone, the user's own speakers), so the verdict must reach the manifest
    /// as the sticky `silent` status (gotcha #16).
    func markSystemSilent() { recorder.markSystemSilent() }

    func cleanup() { recorder.cleanup() }
}

/// The single-track `Recorder` as a `RecorderHandle`.
final class SingleRecorderAdapter: RecorderHandle {
    let recorder: Recorder
    init(_ recorder: Recorder) { self.recorder = recorder }

    var isDual: Bool { false }
    var isRecording: Bool { recorder.isRecording }
    var sessionDir: String? { nil }
    var systemCaptureFile: String? { recorder.currentFile }
    var micFile: String? { nil }
    var startTime: Double? { recorder.startTime }
    var onSystemPartChange: ((String) -> Void)?
    var onAudioSystemHang: ((AudioHang) -> Void)?

    func start(warning: @escaping (String) -> Void) async throws -> RecorderStartInfo {
        let r = try await recorder.start(warningCallback: warning)
        return RecorderStartInfo(filepath: r.filepath)
    }

    func stop() async throws -> RecorderStopInfo {
        let r = try await recorder.stop()
        return RecorderStopInfo(filepath: r.filepath, duration: r.duration, size: r.size)
    }

    /// Single-track has no restart path (invariant #22): a stream death ends
    /// that recording, and the recorder warns.
    func restartSystemCapture(_ reason: String, warning: @escaping (String) -> Void) async -> (restarted: Bool, file: String?) {
        (false, nil)
    }

    func durationMs() -> Double { recorder.getStatus()?.duration ?? 0 }
    func trackStatuses() -> [String: String] { [:] }
    func markSystemSilent() {}
    func cleanup() { recorder.cleanup() }
}

// MARK: - Slide OCR through the helpers

/// The old code ran the slide helper binary with `--ocr <dir>`
/// (`SlideText.runSlideOcr(binaryPath:…)`). The helper is in-process now, so
/// this runs the same CLI contract through `CaptureHelpers.run(.slides, …)`
/// and parses the same stdout. Lives here rather than in CXNotesProcessing,
/// which does not depend on the capture layer.
enum SlideOCRViaHelpers {
    static func run(helpers: CaptureHelpers, slidesDir: String) async -> ([Slide], String?) {
        guard FS.exists(slidesDir) else { return ([], nil) }
        let r = await helpers.run(.slides, arguments: ["--ocr", slidesDir], timeout: 120)
        guard r.exitCode == 0 else {
            let detail = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return ([], "slide OCR exited \(r.exitCode)\(detail.isEmpty ? "" : ": \(detail)")")
        }
        do {
            let parsed = try JSONValue.parse(r.stdout)
            return ((parsed["slides"].arrayValue ?? []).compactMap { Slide(json: $0) }, nil)
        } catch {
            return ([], error.localizedDescription)
        }
    }
}
