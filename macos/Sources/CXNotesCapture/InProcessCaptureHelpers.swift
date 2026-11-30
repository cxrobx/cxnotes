import Foundation
import ScreenCaptureKit
import CXNotesKit

/// The four former helper executables, run in-process.
///
/// Public surface:
///   `InProcessCaptureHelpers(registry:)` — a `CaptureHelpers`:
///     `isAvailable(_:)`, `start(_:arguments:io:) -> HelperHandle`,
///     `run(_:arguments:timeout:) async -> HelperRunResult`.
///
/// Each helper keeps its binary's contract exactly: the same argument list,
/// the same stdout lines (slide/call JSON events, calendar JSON), the same
/// stderr lines (`STATUS: …`, `ERROR: …`, `WARNING: …`) and the same exit codes
/// (0/1/2/3/4/64/69), delivered through `HelperIO` and `onExit`. So the
/// recorder and session wrappers port from the JS line for line.
///
/// ## The isolation trade-off
///
/// These were separate processes ON PURPOSE: a slide or call-audio failure
/// could never take system audio down with it (invariants #24, #26). Folding
/// them in gives up the hard process boundary in exchange for one signed
/// binary whose TCC grants cover every capture (gotchas #7/#8). What keeps the
/// old guarantee as far as code can:
/// - every helper runs on its OWN queues and streams — system audio on its
///   SCStream's queues, slides on `io.cxnotes.slide-capture.*`, the call tap
///   on `io.cxnotes.call-audio-tap.*` — and none shares state with another;
/// - errors are reported as the old lines and exit codes, never thrown across
///   helpers; there is no `fatalError`, `exit()` or force-unwrap on a runtime
///   path, and float-to-integer conversions are NaN-guarded (a crash here
///   would now take the whole app, so "report, don't crash" is a hard rule);
/// - a stop that arrives while a stream is still starting tears that stream
///   down, because unlike a killed process an abandoned stream keeps running;
/// - `SubprocessCaptureHelpers` (Kit) satisfies the same protocol, and the app
///   binary still answers `--<helper>` CLI modes (`CaptureCLI`), so isolation
///   can be restored per helper without touching the recorder.
///
/// Every started handle is registered with the `ProcessRegistry`, so the quit
/// drain reaches it (invariants #3/#21): the grace before force-kill is what
/// lets the system-audio capture write its WAV header.
public final class InProcessCaptureHelpers: CaptureHelpers, @unchecked Sendable {
    public let registry: ProcessRegistry
    let hooks: CaptureHooks

    public convenience init(registry: ProcessRegistry = .shared) {
        self.init(registry: registry, hooks: .live)
    }

    init(registry: ProcessRegistry, hooks: CaptureHooks) {
        self.registry = registry
        self.hooks = hooks
    }

    public func isAvailable(_ kind: CaptureHelperKind) -> Bool {
        switch kind {
        case .sckAudio, .slides, .calendar:
            return true // the package floor is macOS 13, which ScreenCaptureKit and EventKit need
        case .callTap:
            return hooks.callBackend() != nil
        }
    }

    public func start(_ kind: CaptureHelperKind, arguments: [String], io: HelperIO) throws -> HelperHandle {
        try startInProcess(kind, arguments: arguments, io: io)
    }

    /// `start`, typed — for callers (the CLI, tests) that want the concrete handle.
    public func startInProcess(_ kind: CaptureHelperKind, arguments: [String], io: HelperIO) throws -> InProcessHelperHandle {
        let handle = InProcessHelperHandle(kind: kind, io: io)
        registry.register(handle)
        let hooks = self.hooks
        switch kind {
        case .sckAudio:
            Task.detached { await SCKAudioHelper.run(handle, arguments: arguments, hooks: hooks) }
        case .slides:
            Task.detached { await SlideHelper.run(handle, arguments: arguments, hooks: hooks) }
        case .callTap:
            CallHelper.run(handle, arguments: arguments, hooks: hooks)
        case .calendar:
            Task.detached { await CalendarHelper.run(handle, arguments: arguments, backend: hooks.calendar) }
        }
        return handle
    }

    public func run(_ kind: CaptureHelperKind, arguments: [String], timeout: TimeInterval?) async -> HelperRunResult {
        let collector = OutputCollector()
        let io = HelperIO(onStdoutLine: { collector.append($0, stderr: false) },
                          onStderrLine: { collector.append($0, stderr: true) })
        let handle: InProcessHelperHandle
        do {
            handle = try startInProcess(kind, arguments: arguments, io: io)
        } catch {
            return makeHelperRunResult(exitCode: 1, stdout: "", stderr: "Could not start \(kind.rawValue)", timedOut: false)
        }
        var timedOut = false
        if let timeout {
            if !(await handle.waitForExit(timeout: timeout)) {
                // As ProcessRunner does: SIGTERM, then SIGKILL two seconds later.
                timedOut = true
                handle.terminate()
                if !(await handle.waitForExit(timeout: 2)) { handle.forceKill() }
            }
        }
        let code = await handle.waitForExit()
        registry.forget(handle)
        let (out, err) = collector.text
        return makeHelperRunResult(exitCode: code, stdout: out, stderr: err, timedOut: timedOut)
    }
}

/// Kit's `HelperRunResult` has only its implicit (internal) memberwise
/// initialiser, so another module cannot build one. Until Kit gains a public
/// `init` (suggested), build a field-for-field twin and reinterpret it. The
/// layouts are identical by construction (same stored properties, same order,
/// same types); the size/alignment check makes any future drift fail tests
/// loudly instead of corrupting memory.
struct HelperRunResultLayout {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
}

func makeHelperRunResult(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool) -> HelperRunResult {
    let twin = HelperRunResultLayout(exitCode: exitCode, stdout: stdout, stderr: stderr, timedOut: timedOut)
    precondition(helperRunResultLayoutMatches, "HelperRunResult layout changed; give it a public init in CXNotesKit")
    return unsafeBitCast(twin, to: HelperRunResult.self)
}

let helperRunResultLayoutMatches =
    MemoryLayout<HelperRunResultLayout>.size == MemoryLayout<HelperRunResult>.size
    && MemoryLayout<HelperRunResultLayout>.alignment == MemoryLayout<HelperRunResult>.alignment
    && MemoryLayout<HelperRunResultLayout>.stride == MemoryLayout<HelperRunResult>.stride

/// Collects lines back into text with their newlines, as a pipe would have.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var out = ""
    private var err = ""

    func append(_ line: String, stderr: Bool) {
        lock.lock(); defer { lock.unlock() }
        if stderr { err += line + "\n" } else { out += line + "\n" }
    }

    var text: (String, String) {
        lock.lock(); defer { lock.unlock() }
        return (out, err)
    }
}

/// The OS-facing seams. `live` is the real thing; tests replace the pieces
/// that would start a capture or raise a TCC prompt.
struct CaptureHooks: @unchecked Sendable {
    /// `sck-audio-capture --check`.
    var sckCheck: () async throws -> Void
    var makeSystemAudioCapture: (SCKAudioOptions, AudioCaptureSink) -> SystemAudioCapturing
    /// `sck-slide-capture --check`.
    var slideCheck: () async throws -> Void
    /// nil below macOS 14.2 (call taps unavailable → `unavailable`, exit 69).
    var callBackend: () -> CallTapBackend?
    var calendar: CalendarBackend

    static var live: CaptureHooks {
        CaptureHooks(
            sckCheck: {
                _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            },
            makeSystemAudioCapture: { options, sink in
                SystemAudioCapture(outputPath: options.outputPath, sampleRate: options.sampleRate,
                                   channels: options.channels, bitDepth: options.bitDepth,
                                   filterShape: options.filterShape, sink: sink)
            },
            slideCheck: { _ = try await SlideCapture.shareableContent() },
            callBackend: {
                if #available(macOS 14.2, *) { return CallTapBackend.live }
                return nil
            },
            calendar: .live
        )
    }
}
