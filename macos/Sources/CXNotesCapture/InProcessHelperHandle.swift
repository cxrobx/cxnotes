import Foundation
import CXNotesKit

/// A helper "process" that runs inside the app.
///
/// Public surface:
///   `InProcessHelperHandle` — conforms to `HelperHandle` (and so `Drainable`):
///   `terminate()` is the old SIGTERM, `forceKill()` the old SIGKILL,
///   `hasExited` / `exitStatus` / `waitForExit()` read the completion.
///
/// What used to be `exit(n)` in a helper's `main()` is `finish(n)` here, and
/// what used to be `fputs(…, stderr)` / `print(…)` is `err(…)` / `out(…)`,
/// routed through the caller's `HelperIO`. The first `finish` wins and nothing
/// is emitted after it — exactly what a process that has exited can do.
///
/// SIGTERM semantics are kept per helper: a helper that installed a stop
/// handler (the binaries' `DispatchSource` signal sources) gets it called ONCE;
/// a helper that never installed one (calendar queries, `--check`, `--probe`)
/// "dies of the signal", i.e. finishes with 15, as the binary did.
public final class InProcessHelperHandle: HelperHandle, @unchecked Sendable {
    public let kind: CaptureHelperKind
    private let io: HelperIO
    private let lock = NSLock()
    private var status: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var terminateHandler: (() -> Void)?
    private var forceKillHandler: (() -> Void)?
    private var terminateRequested = false
    private var forceKilled = false
    /// Set when the handle finished because a signal had no handler — the CLI
    /// re-raises the signal so a parent sees a signal death, not an exit code.
    private(set) var unhandledSignal: Int32?

    init(kind: CaptureHelperKind, io: HelperIO) {
        self.kind = kind
        self.io = io
    }

    // MARK: HelperHandle

    public var hasExited: Bool {
        lock.lock(); defer { lock.unlock() }
        return status != nil
    }

    public var exitStatus: Int32? {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    @discardableResult
    public func waitForExit() async -> Int32 {
        await withCheckedContinuation { (c: CheckedContinuation<Int32, Never>) in
            lock.lock()
            if let status {
                lock.unlock()
                c.resume(returning: status)
            } else {
                waiters.append(c)
                lock.unlock()
            }
        }
    }

    /// Wait up to `timeout` seconds; true if it finished.
    public func waitForExit(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !hasExited && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return hasExited
    }

    /// Blocking wait for synchronous call sites. Never call on a queue the
    /// helper itself needs.
    @discardableResult
    public func waitForExitBlocking(timeout: TimeInterval? = nil) -> Bool {
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while !hasExited {
            if let deadline, Date() >= deadline { return false }
            usleep(5_000)
        }
        return true
    }

    /// The old SIGTERM: a graceful stop. Called at most once into the helper.
    public func terminate() {
        lock.lock()
        if status != nil || terminateRequested { lock.unlock(); return }
        terminateRequested = true
        let handler = terminateHandler
        lock.unlock()
        if let handler {
            handler()
        } else {
            // Like `ManagedProcess.exitStatus`, a signal death reports the
            // signal number.
            lock.lock(); unhandledSignal = SIGTERM; lock.unlock()
            finish(SIGTERM)
        }
    }

    /// The old SIGKILL: report gone NOW, then tear down whatever is live so an
    /// in-process stream cannot outlive its handle (a killed process took its
    /// streams with it; an abandoned in-process one would keep running).
    public func forceKill() {
        lock.lock()
        // Once: a second kill must not re-enter abandon while the first is
        // still in it (fifth review, item 3).
        if status != nil || forceKilled { lock.unlock(); return }
        let handler = forceKillHandler
        unhandledSignal = SIGKILL
        forceKilled = true
        lock.unlock()
        // Abandon FIRST, then report the exit. A caller that waits for the
        // exit and then reads what the capture wrote (the slide inventory)
        // must not see "exited" while teardown can still write (fourth
        // review, item 6). The handlers do not block on the capture.
        handler?()
        finish(SIGKILL)
    }

    // MARK: For the helper bodies

    var isTerminateRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return terminateRequested
    }

    /// Install the stop handler (the binaries' signal sources). If a terminate
    /// already arrived, it runs now — a signal that landed before the handler
    /// was installed is not lost.
    func onTerminate(_ handler: @escaping () -> Void) {
        lock.lock()
        terminateHandler = handler
        let pending = terminateRequested && status == nil
        lock.unlock()
        if pending { handler() }
    }

    /// Install the kill handler. A SIGKILL that landed BEFORE it was installed
    /// (the registry can drain a handle the moment it is registered, before
    /// the helper body has run this far) runs it now: the handle already
    /// reports exit 9, so whatever the helper built must be torn down rather
    /// than left running with no owner (invariants #3/#21).
    func onForceKill(_ handler: @escaping () -> Void) {
        lock.lock()
        let killed = forceKilled
        if !killed { forceKillHandler = handler }
        lock.unlock()
        if killed { handler() }
    }

    /// stdout. A multi-line string (pretty-printed JSON) becomes several lines.
    func out(_ text: String) {
        guard !hasExited else { return }
        for line in Self.lines(text) { io.onStdoutLine(line) }
    }

    /// stderr.
    func err(_ text: String) {
        guard !hasExited else { return }
        for line in Self.lines(text) { io.onStderrLine(line) }
    }

    /// What `exit(code)` was. Idempotent: the first code wins.
    func finish(_ code: Int32) {
        lock.lock()
        if status != nil { lock.unlock(); return }
        // A kill in progress owns the outcome: a graceful stop that completes
        // while abandon is still running must not publish 0 over it (fifth
        // review, item 3). Only the kill's own SIGKILL finishes the handle.
        if forceKilled && code != SIGKILL { lock.unlock(); return }
        status = code
        let pending = waiters
        waiters = []
        // Dropping the handlers breaks the handle ↔ capture reference cycle:
        // a running capture is kept alive by its handle (as a process is kept
        // alive by running), and released once it has finished.
        terminateHandler = nil
        forceKillHandler = nil
        lock.unlock()
        io.onExit(code)
        pending.forEach { $0.resume(returning: code) }
    }

    static func lines(_ text: String) -> [String] {
        var parts = text.components(separatedBy: "\n")
        // `fputs("…\n")` ends in a newline: that is a terminator, not an empty line.
        if parts.count > 1, parts.last == "" { parts.removeLast() }
        return parts
    }
}

/// The outcome of parsing a helper's arguments: the stderr lines it would
/// have printed (warnings, errors) and either a command to run or an exit code.
struct HelperParse<Command> {
    enum Outcome {
        case run(Command)
        case exit(Int32)
    }

    var stderr: [String] = []
    var stdout: [String] = []
    var outcome: Outcome

    var command: Command? {
        if case .run(let c) = outcome { return c }
        return nil
    }

    var exitCode: Int32? {
        if case .exit(let c) = outcome { return c }
        return nil
    }
}
