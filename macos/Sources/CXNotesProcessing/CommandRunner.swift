import CXNotesKit
import Foundation

// Run-to-completion for the processing pipeline's CLIs (codex/claude/ollama,
// ffmpeg). Every child is a registered `ManagedProcess` (invariants #3/#21) and
// is launched by absolute path (invariant #20).
//
// Why not `ProcessRunner.run`: its timeout sends SIGTERM first, and the JS this
// ports sends SIGKILL straight away; and its stdin write uses the throwing-ObjC
// `FileHandle.write(_:)`, which crashes the app if a CLI exits before reading
// its prompt (EPIPE). Here the prompt is written with the Swift-throwing API on
// a background thread, with SIGPIPE ignored as Node does, so an early exit is
// just a short write.
//
// Public surface:
//   CommandInvocation, CommandOutcome, CommandRunner (a closure type)
//   CommandRunners.live — the default runner

public struct CommandInvocation: Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]?
    public var currentDirectory: String?
    public var input: String?
    public var timeout: TimeInterval?

    public init(executable: String, arguments: [String], environment: [String: String]? = nil,
                currentDirectory: String? = nil, input: String? = nil, timeout: TimeInterval? = nil) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
        self.currentDirectory = currentDirectory; self.input = input; self.timeout = timeout
    }
}

public struct CommandOutcome: Sendable {
    /// Nil when the child died of a signal (Node's `code === null`).
    public var exitCode: Int32?
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    /// Set when the child could not be started at all (Node's `error` event).
    public var launchError: String?

    public init(exitCode: Int32?, stdout: String = "", stderr: String = "", timedOut: Bool = false, launchError: String? = nil) {
        self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr
        self.timedOut = timedOut; self.launchError = launchError
    }
}

public typealias CommandRunner = @Sendable (CommandInvocation) async -> CommandOutcome

public enum CommandRunners {
    private static let sigpipeOnce: Void = { signal(SIGPIPE, SIG_IGN) }()

    /// The real runner. A timeout SIGKILLs the child, as the JS did.
    public static let live: CommandRunner = { inv in
        await run(inv, registry: .shared)
    }

    static func run(_ inv: CommandInvocation, registry: ProcessRegistry?,
                    onStderrLine: (@Sendable (String) -> Void)? = nil) async -> CommandOutcome {
        _ = sigpipeOnce
        let child = ManagedProcess(executable: inv.executable, arguments: inv.arguments, environment: inv.environment,
                                   currentDirectory: inv.currentDirectory, withStdin: false, captureOutput: true)
        let stdin = Pipe()
        if inv.input != nil { child.process.standardInput = stdin }
        if let onStderrLine { child.onStderrLine = onStderrLine }
        do {
            try child.launch(registry: registry)
        } catch {
            return CommandOutcome(exitCode: nil, launchError: error.localizedDescription)
        }
        if let input = inv.input {
            let data = Data(input.utf8)
            let handle = stdin.fileHandleForWriting
            DispatchQueue.global(qos: .userInitiated).async {
                // The child may exit before we finish writing the prompt (EPIPE) — not an error.
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
        }
        var timedOut = false
        if let timeout = inv.timeout {
            if !(await child.waitForExit(timeout: timeout)) {
                timedOut = true
                child.forceKill()
            }
        }
        let status = await child.waitForExit()
        registry?.forget(child)
        let signalled = child.terminationReason == .uncaughtSignal
        return CommandOutcome(exitCode: signalled ? nil : status, stdout: child.capturedStdout,
                              stderr: child.capturedStderr, timedOut: timedOut)
    }
}
