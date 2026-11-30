import Foundation

/// The contract between the recorder and the four capture modules that used to
/// be separate helper executables (`sck-audio-capture`, `sck-slide-capture`,
/// `call-audio-tap`, `calendar-helper`).
///
/// They now run IN-PROCESS (`CXNotesCapture`), but each keeps its old interface
/// exactly: the same argument list, the same stdout/stderr lines (the SCK
/// `STATUS: Capturing system audio` line, the slide and call JSON events, the
/// calendar JSON), and the same exit codes. That is deliberate:
///
/// - The recorder and session wrappers port from the JS one-to-one, parsing
///   the same lines — none of the hard-won startup/exit handling (invariants
///   #1, #22, #24, #26, gotcha #26) has to be re-derived.
/// - The same entry points are reachable as CLI modes of the app binary
///   (`CXNotes --sck-audio-capture <args>` etc.), so every diagnostic the docs
///   describe (`--check`, `--filter-shape`, `--probe`, `--list-windows`,
///   `--ocr`, `--request-access`) still works — signed as the app, so it runs
///   under the app's TCC grants.
/// - A subprocess implementation (`SubprocessCaptureHelpers`) satisfies the
///   same protocol, so process isolation can be restored per helper without
///   touching the recorder.
public enum CaptureHelperKind: String, CaseIterable, Sendable {
    case sckAudio = "sck-audio-capture"
    case slides = "sck-slide-capture"
    case callTap = "call-audio-tap"
    case calendar = "calendar-helper"

    /// The CLI flag that selects this helper's entry point on the app binary.
    public var cliFlag: String { "--\(rawValue)" }

    // Exit codes, unchanged from the helpers.
    public static let exitOK: Int32 = 0
    public static let exitError: Int32 = 1
    public static let exitPermissionDenied: Int32 = 2
    /// sck-slide-capture: no source window could be resolved (a deliberate outcome).
    public static let exitUnresolved: Int32 = 3
    /// calendar-helper: permission not determined.
    public static let exitNotDetermined: Int32 = 3
    /// sck-audio-capture: the stream died mid-session.
    public static let exitStreamDied: Int32 = 4
    /// call-audio-tap: bad arguments / macOS too old.
    public static let exitUsage: Int32 = 64
    public static let exitUnavailable: Int32 = 69
}

/// Where a helper's output goes. Lines arrive without their trailing newline.
/// Callbacks may arrive on any queue.
public struct HelperIO: Sendable {
    public var onStdoutLine: @Sendable (String) -> Void
    public var onStderrLine: @Sendable (String) -> Void
    public var onExit: @Sendable (Int32) -> Void

    public init(onStdoutLine: @escaping @Sendable (String) -> Void = { _ in },
                onStderrLine: @escaping @Sendable (String) -> Void = { _ in },
                onExit: @escaping @Sendable (Int32) -> Void = { _ in }) {
        self.onStdoutLine = onStdoutLine
        self.onStderrLine = onStderrLine
        self.onExit = onExit
    }
}

/// A running helper. `terminate()` is the old SIGTERM: stop gracefully and
/// finalise output (e.g. the WAV header). `forceKill()` is SIGKILL: abandon.
public protocol HelperHandle: Drainable {
    var kind: CaptureHelperKind { get }
    /// Exit status once finished, else nil.
    var exitStatus: Int32? { get }
    @discardableResult func waitForExit() async -> Int32
}

public struct HelperRunResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

public protocol CaptureHelpers: Sendable {
    /// Is this helper usable at all (built / supported on this macOS)?
    func isAvailable(_ kind: CaptureHelperKind) -> Bool

    /// Start a long-running helper (a capture). Registered for the quit drain.
    func start(_ kind: CaptureHelperKind, arguments: [String], io: HelperIO) throws -> HelperHandle

    /// Run a helper to completion (`--check`, `--probe`, calendar queries,
    /// `--request-access`, `--ocr`), terminating it after `timeout`.
    func run(_ kind: CaptureHelperKind, arguments: [String], timeout: TimeInterval?) async -> HelperRunResult
}

extension CaptureHelpers {
    public func run(_ kind: CaptureHelperKind, arguments: [String]) async -> HelperRunResult {
        await run(kind, arguments: arguments, timeout: nil)
    }
}

// MARK: - Subprocess implementation (isolation escape hatch / tests)

extension ManagedProcess: HelperHandle {
    public var kind: CaptureHelperKind {
        CaptureHelperKind(rawValue: executable.lastPathComponent) ?? .sckAudio
    }
}

/// Runs helpers as child processes: either standalone binaries in a directory,
/// or the app's own executable re-invoked with `--<helper>` (same signature,
/// same TCC grants, separate process).
public struct SubprocessCaptureHelpers: CaptureHelpers {
    public enum Layout: Sendable {
        /// `<dir>/<helper-name>` executables (the old Electron Resources layout).
        case directory(String)
        /// `<executable> --<helper-name> <args…>`.
        case selfInvocation(executable: String)
    }

    public let layout: Layout
    public let registry: ProcessRegistry

    public init(layout: Layout, registry: ProcessRegistry = .shared) {
        self.layout = layout
        self.registry = registry
    }

    func command(_ kind: CaptureHelperKind, _ arguments: [String]) -> (String, [String]) {
        switch layout {
        case .directory(let dir): return (join(dir, kind.rawValue), arguments)
        case .selfInvocation(let exe): return (exe, [kind.cliFlag] + arguments)
        }
    }

    public func isAvailable(_ kind: CaptureHelperKind) -> Bool {
        FS.isExecutable(command(kind, []).0)
    }

    public func start(_ kind: CaptureHelperKind, arguments: [String], io: HelperIO) throws -> HelperHandle {
        let (exe, args) = command(kind, arguments)
        let child = ManagedProcess(executable: exe, arguments: args)
        child.onStdoutLine = io.onStdoutLine
        child.onStderrLine = io.onStderrLine
        child.onExit = { status, _ in io.onExit(status) }
        try child.launch(registry: registry)
        return child
    }

    public func run(_ kind: CaptureHelperKind, arguments: [String], timeout: TimeInterval?) async -> HelperRunResult {
        let (exe, args) = command(kind, arguments)
        guard let r = try? await ProcessRunner.run(exe, args, timeout: timeout, registry: registry) else {
            return HelperRunResult(exitCode: 1, stdout: "", stderr: "Could not start \(exe)", timedOut: false)
        }
        return HelperRunResult(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr, timedOut: r.timedOut)
    }
}
