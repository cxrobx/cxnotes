import Foundation
import CXNotesKit

/// The helpers as foreground CLI modes of the app binary.
///
/// Public surface:
///   `CaptureCLI.dispatch(_ argv:) -> Int32?` — nil unless `argv[1]` is a
///     helper flag (`--sck-audio-capture`, `--sck-slide-capture`,
///     `--call-audio-tap`, `--calendar-helper`); otherwise runs it and returns
///     the exit code. Call it from `main.swift` BEFORE NSApplication starts.
///   `CaptureCLI.run(kind:arguments:) -> Int32`.
///
/// `CXNotes --calendar-helper upcoming --window-minutes 30` behaves as the old
/// `calendar-helper` did — same stdout, stderr, exit code — but signed as the
/// app, so it runs under the app's Calendar grant. That is how the Node MCP
/// server keeps working (gotchas #7/#8), and every documented diagnostic
/// (`--check`, `--filter-shape`, `--probe`, `--list-windows`, `--ocr`,
/// `--request-access`) still exists.
public enum CaptureCLI {
    public static func dispatch(_ argv: [String] = CommandLine.arguments) -> Int32? {
        guard argv.count >= 2,
              let kind = CaptureHelperKind.allCases.first(where: { $0.cliFlag == argv[1] }) else { return nil }
        return run(kind: kind, arguments: Array(argv.dropFirst(2)))
    }

    public static func run(kind: CaptureHelperKind, arguments: [String]) -> Int32 {
        run(kind: kind, arguments: arguments, helpers: InProcessCaptureHelpers(registry: .shared),
            stdout: FileHandle.standardOutput, stderr: FileHandle.standardError, reraiseSignals: true)
    }

    /// The seam tests use: injectable helpers and sinks, no signal re-raise.
    static func run(kind: CaptureHelperKind, arguments: [String], helpers: InProcessCaptureHelpers,
                    stdout: FileHandle, stderr: FileHandle, reraiseSignals: Bool) -> Int32 {
        setvbuf(Darwin.stdout, nil, _IOLBF, 0)
        let writer = LineWriter(stdout: stdout, stderr: stderr)
        let handle: InProcessHelperHandle
        do {
            handle = try helpers.startInProcess(kind, arguments: arguments, io: HelperIO(
                onStdoutLine: { writer.write($0, stderr: false) },
                onStderrLine: { writer.write($0, stderr: true) }
            ))
        } catch {
            writer.write("ERROR: \(error.localizedDescription)", stderr: true)
            return 1
        }

        // The binaries' SIGTERM/SIGINT sources: route both to terminate().
        let signalQueue = DispatchQueue(label: "io.cxnotes.capture-cli.signals")
        let previous = [SIGTERM, SIGINT].map { ($0, signal($0, SIG_IGN)) }
        let sources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
            let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            source.setEventHandler { handle.terminate() }
            source.resume()
            return source
        }

        // ScreenCaptureKit and EventKit want a live run loop. On the main
        // thread, spin it (it also drains the main queue); anywhere else, wait.
        if Thread.isMainThread {
            while !handle.hasExited {
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            }
        } else {
            handle.waitForExitBlocking()
        }

        sources.forEach { $0.cancel() }
        for (sig, old) in previous { signal(sig, old) }
        helpers.registry.forget(handle)

        let code = handle.exitStatus ?? 1
        // A signal the helper never handled killed the binary; make the parent
        // see a signal death again, not an exit code that happens to be 15.
        if reraiseSignals, let sig = handle.unhandledSignal {
            signal(sig, SIG_DFL)
            kill(getpid(), sig)
        }
        return code
    }
}

/// Serialised, newline-terminated writes straight to the file descriptors —
/// as line-buffered as `fputs` + `fflush` was.
final class LineWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let stdout: FileHandle
    private let stderr: FileHandle

    init(stdout: FileHandle, stderr: FileHandle) {
        self.stdout = stdout
        self.stderr = stderr
    }

    func write(_ line: String, stderr toStderr: Bool) {
        lock.lock(); defer { lock.unlock() }
        let data = Data((line + "\n").utf8)
        try? (toStderr ? stderr : stdout).write(contentsOf: data)
    }
}
