import Foundation

// MARK: - The quit drain (invariants #3 and #21)

/// Anything the quit drain must take down: a child process, or an in-process
/// capture that has to finalise a file (the ScreenCaptureKit WAV header is
/// written on stop, and skipping that leaves a file every player reads as
/// zero-length).
public protocol Drainable: AnyObject {
    /// Ask politely (SIGTERM for a child, a graceful stop for a capture).
    func terminate()
    /// Insist (SIGKILL / abandon).
    func forceKill()
    /// Has it actually gone? For a child this reads the exit status — never
    /// "a signal was sent" (the Node `proc.killed` trap in invariant #21).
    var hasExited: Bool { get }
}

/// Every child and capture the app has started, and how they are torn down.
///
/// An orphaned `sox` keeps the microphone open, so the next recording gets a
/// held device and captures silence (gotcha #4). `shutdown()` sends terminate
/// to everything, waits a grace period, then force-kills the survivors, and
/// ALWAYS returns — an unquittable menu-bar app has to be force-killed, which
/// orphans everything anyway.
public final class ProcessRegistry: @unchecked Sendable {
    public static let defaultGraceMs = 2000
    public static let pollMs = 50
    public static let shared = ProcessRegistry()

    private let lock = NSLock()
    private var live: [ObjectIdentifier: Drainable] = [:]
    public let graceMs: Int

    public init(graceMs: Int = ProcessRegistry.defaultGraceMs) {
        self.graceMs = graceMs
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        prune()
        return live.count
    }

    @discardableResult
    public func register<T: Drainable>(_ item: T) -> T {
        lock.lock(); live[ObjectIdentifier(item)] = item; lock.unlock()
        return item
    }

    public func forget(_ item: Drainable) {
        lock.lock(); live.removeValue(forKey: ObjectIdentifier(item)); lock.unlock()
    }

    /// Caller holds the lock.
    private func prune() {
        for (k, v) in live where v.hasExited { live.removeValue(forKey: k) }
    }

    private func snapshot() -> [Drainable] {
        lock.lock(); defer { lock.unlock() }
        prune()
        return Array(live.values)
    }

    @discardableResult
    public func terminateAll() -> Int {
        let items = snapshot()
        items.forEach { $0.terminate() }
        return items.count
    }

    public struct ShutdownResult: Sendable, Equatable {
        public let termed: Int
        public let killed: Int
        public let waitedMs: Int
    }

    public func shutdown(graceMs: Int? = nil) async -> ShutdownResult {
        let grace = graceMs ?? self.graceMs
        let started = Date()
        let termed = terminateAll()
        if snapshot().isEmpty { return ShutdownResult(termed: termed, killed: 0, waitedMs: 0) }
        let deadline = started.addingTimeInterval(Double(grace) / 1000)
        while Date() < deadline {
            if snapshot().allSatisfy({ $0.hasExited }) { break }
            try? await Task.sleep(nanoseconds: UInt64(Self.pollMs) * 1_000_000)
        }
        let survivors = snapshot().filter { !$0.hasExited }
        survivors.forEach { $0.forceKill() }
        removeAll(survivors)
        return ShutdownResult(termed: termed, killed: survivors.count,
                              waitedMs: Int(Date().timeIntervalSince(started) * 1000))
    }

    private func removeAll(_ items: [Drainable]) {
        lock.lock(); items.forEach { live.removeValue(forKey: ObjectIdentifier($0)) }; lock.unlock()
    }

    /// Synchronous variant for paths that cannot await (signal handlers).
    public func shutdownBlocking(graceMs: Int? = nil) -> ShutdownResult {
        let grace = Double(graceMs ?? self.graceMs) / 1000
        let started = Date()
        let termed = terminateAll()
        while Date().timeIntervalSince(started) < grace, !snapshot().allSatisfy({ $0.hasExited }) {
            usleep(UInt32(Self.pollMs) * 1000)
        }
        let survivors = snapshot().filter { !$0.hasExited }
        survivors.forEach { $0.forceKill() }
        return ShutdownResult(termed: termed, killed: survivors.count,
                              waitedMs: Int(Date().timeIntervalSince(started) * 1000))
    }
}

// MARK: - A child process

/// A spawned child with line-oriented stdout/stderr callbacks, registered for
/// the quit drain on launch. Always launch by ABSOLUTE path (invariant #20).
public final class ManagedProcess: Drainable, @unchecked Sendable {
    public let executable: String
    public let arguments: [String]
    public let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let stdinPipe: Pipe?
    private let lock = NSLock()
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var stdoutAll = Data()
    private var stderrAll = Data()
    private let captureOutput: Bool
    private var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    private var exited = false

    public var onStdoutLine: ((String) -> Void)?
    public var onStderrLine: ((String) -> Void)?
    public var onExit: ((Int32, Process.TerminationReason) -> Void)?

    /// - Parameter captureOutput: keep the full stdout/stderr in memory (for
    ///   short commands). Long-running children should leave it off.
    public init(executable: String, arguments: [String], environment: [String: String]? = nil,
                currentDirectory: String? = nil, withStdin: Bool = false, captureOutput: Bool = false) {
        self.executable = executable
        self.arguments = arguments
        self.captureOutput = captureOutput
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment ?? BinaryResolver.childEnvironment()
        if let currentDirectory { process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory) }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        if withStdin {
            let p = Pipe()
            stdinPipe = p
            process.standardInput = p
        } else {
            stdinPipe = nil
            process.standardInput = FileHandle.nullDevice
        }
    }

    public var pid: Int32 { process.processIdentifier }
    public var isRunning: Bool { process.isRunning }
    public var hasExited: Bool {
        lock.lock(); defer { lock.unlock() }
        return exited
    }
    public var exitStatus: Int32? { hasExited ? process.terminationStatus : nil }
    public var terminationReason: Process.TerminationReason? { hasExited ? process.terminationReason : nil }

    public var capturedStdout: String { lock.lock(); defer { lock.unlock() }; return String(decoding: stdoutAll, as: UTF8.self) }
    public var capturedStderr: String { lock.lock(); defer { lock.unlock() }; return String(decoding: stderrAll, as: UTF8.self) }

    public func launch(registry: ProcessRegistry? = .shared) throws {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in self?.readable(h, stderr: false) }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in self?.readable(h, stderr: true) }
        process.terminationHandler = { [weak self] p in self?.finish(p) }
        try process.run()
        registry?.register(self)
    }

    /// Write to the child's stdin. Uses the throwing API and ignores SIGPIPE:
    /// a child that exits before reading its input (a CLI refusing on startup)
    /// must cost an error, not crash the app with EPIPE/SIGPIPE.
    @discardableResult
    public func write(_ data: Data) -> Bool {
        guard let handle = stdinPipe?.fileHandleForWriting else { return false }
        ManagedProcess.ignoreSigpipe()
        do { try handle.write(contentsOf: data); return true } catch { return false }
    }

    private static let sigpipeOnce: Void = { _ = Darwin.signal(SIGPIPE, SIG_IGN) }()
    static func ignoreSigpipe() { _ = sigpipeOnce }

    public func closeStdin() {
        try? stdinPipe?.fileHandleForWriting.close()
    }

    public func signal(_ sig: Int32) {
        guard !hasExited, pid > 0 else { return }
        kill(pid, sig)
    }

    public func terminate() { signal(SIGTERM) }
    public func forceKill() { signal(SIGKILL) }

    /// Resolves with the exit status once the child has gone.
    @discardableResult
    public func waitForExit() async -> Int32 {
        await withCheckedContinuation { (c: CheckedContinuation<Int32, Never>) in
            lock.lock()
            if exited {
                let status = process.terminationStatus
                lock.unlock()
                c.resume(returning: status)
            } else {
                exitWaiters.append(c)
                lock.unlock()
            }
        }
    }

    /// Wait up to `timeout` seconds; true if it exited.
    public func waitForExit(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !hasExited && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return hasExited
    }

    private func consume(_ data: Data, stderr: Bool) {
        guard !data.isEmpty else { return }
        var lines: [String] = []
        lock.lock()
        if captureOutput { if stderr { stderrAll.append(data) } else { stdoutAll.append(data) } }
        let wantsLines = stderr ? onStderrLine != nil : onStdoutLine != nil
        if wantsLines {
            if stderr { stderrBuffer.append(data) } else { stdoutBuffer.append(data) }
            var buffer = stderr ? stderrBuffer : stdoutBuffer
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
            if stderr { stderrBuffer = buffer } else { stdoutBuffer = buffer }
        }
        let handler = stderr ? onStderrLine : onStdoutLine
        lock.unlock()
        lines.forEach { handler?($0) }
    }

    private var stdoutEOF = false
    private var stderrEOF = false

    private func readable(_ h: FileHandle, stderr: Bool) {
        // A raw read(2) of what is available — what `availableData` does, but
        // `availableData` raises an ObjC exception on a read error, which would
        // abort the app. (`read(upToCount:)` would block until the count fills.)
        var buffer = [UInt8](repeating: 0, count: 65536)
        let n = Darwin.read(h.fileDescriptor, &buffer, buffer.count)
        if n < 0 && (errno == EINTR || errno == EAGAIN) { return } // retried on the next readability
        let data = n > 0 ? Data(buffer[0..<n]) : Data() // an error reads as EOF
        if data.isEmpty {
            h.readabilityHandler = nil
            lock.lock(); if stderr { stderrEOF = true } else { stdoutEOF = true }; lock.unlock()
            return
        }
        consume(data, stderr: stderr)
    }

    private func finish(_ p: Process) {
        // Give the pipes a moment to reach EOF so trailing output is not lost —
        // but bounded: a grandchild that inherited the pipe (e.g. `sh -c` left
        // a `sleep` behind) holds it open indefinitely, and the exit must still
        // be reported.
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline {
            lock.lock(); let done = stdoutEOF && stderrEOF; lock.unlock()
            if done { break }
            usleep(5_000)
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        lock.lock()
        let tailOut = stdoutBuffer, tailErr = stderrBuffer
        stdoutBuffer = Data(); stderrBuffer = Data()
        let outHandler = onStdoutLine, errHandler = onStderrLine
        lock.unlock()
        if !tailOut.isEmpty { outHandler?(String(decoding: tailOut, as: UTF8.self)) }
        if !tailErr.isEmpty { errHandler?(String(decoding: tailErr, as: UTF8.self)) }

        lock.lock()
        exited = true
        let waiters = exitWaiters
        exitWaiters = []
        lock.unlock()
        let status = p.terminationStatus
        onExit?(status, p.terminationReason)
        waiters.forEach { $0.resume(returning: status) }
    }
}

// MARK: - Run-to-completion

public struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool
    /// True when the child died of a signal rather than exiting.
    public let signalled: Bool
    public var succeeded: Bool { exitCode == 0 && !timedOut && !signalled }
}

public enum ProcessRunner {
    /// Run a command to completion, registered for the quit drain while it runs.
    /// A timeout sends SIGTERM, then SIGKILL two seconds later.
    public static func run(
        _ executable: String,
        _ arguments: [String],
        input: Data? = nil,
        environment: [String: String]? = nil,
        currentDirectory: String? = nil,
        timeout: TimeInterval? = nil,
        registry: ProcessRegistry? = .shared
    ) async throws -> ProcessResult {
        let child = ManagedProcess(executable: executable, arguments: arguments, environment: environment,
                                   currentDirectory: currentDirectory, withStdin: input != nil, captureOutput: true)
        try child.launch(registry: registry)
        if let input {
            // Off the caller's thread: a large prompt fills the pipe buffer and
            // would block until the child reads it.
            DispatchQueue.global().async {
                child.write(input)
                child.closeStdin()
            }
        }
        var timedOut = false
        if let timeout {
            let exitedInTime = await child.waitForExit(timeout: timeout)
            if !exitedInTime {
                timedOut = true
                child.terminate()
                if !(await child.waitForExit(timeout: 2)) { child.forceKill() }
            }
        }
        let status = await child.waitForExit()
        registry?.forget(child)
        return ProcessResult(exitCode: status, stdout: child.capturedStdout, stderr: child.capturedStderr,
                             timedOut: timedOut, signalled: child.terminationReason == .uncaughtSignal)
    }

    /// Blocking variant for synchronous call sites (startup probes, CLI modes).
    public static func runSync(_ executable: String, _ arguments: [String], timeout: TimeInterval? = nil,
                               environment: [String: String]? = nil) -> ProcessResult? {
        let box = ResultBox()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = try? await run(executable, arguments, environment: environment, timeout: timeout)
            sem.signal()
        }
        sem.wait()
        return box.value
    }

    private final class ResultBox: @unchecked Sendable { var value: ProcessResult? }
}
