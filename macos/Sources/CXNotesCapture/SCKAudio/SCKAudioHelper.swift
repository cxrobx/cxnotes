import Foundation
import ScreenCaptureKit
import CXNotesKit

/// sck-audio-capture — ScreenCaptureKit system audio capture, in-process.
///
/// Usage: sck-audio-capture <output-path> [--sample-rate 48000] [--channels 2] [--bit-depth 16]
///                          [--filter-shape including|excluding] [--check]
///
/// Captures system audio to a WAV file. `terminate()` (the old SIGTERM/SIGINT)
/// stops gracefully and finalises the header. Status messages go to stderr.
/// Exit codes: 0 = success, 1 = error, 2 = permission denied,
///             4 = the capture stream died mid-session (see EXIT_STREAM_DIED)
struct SCKAudioOptions: Equatable {
    var outputPath: String
    var sampleRate = 48000
    var channels = 2
    var bitDepth = 16
    var filterShape = FilterShape.excluding
}

enum SCKAudioCommand: Equatable {
    case check
    case capture(SCKAudioOptions)
}

enum SCKAudioHelper {
    static let usage = "Usage: sck-audio-capture <output-path> [--sample-rate 48000] [--channels 2] [--bit-depth 16] [--check]"

    /// `args` is argv WITHOUT the program name. Parsing is the binary's,
    /// line for line (it indexed `CommandLine.arguments` from 1).
    static func parse(_ arguments: [String]) -> HelperParse<SCKAudioCommand> {
        let args = ["sck-audio-capture"] + arguments

        // Handle --check flag (permission/availability test)
        if args.contains("--check") {
            return HelperParse(outcome: .run(.check))
        }

        guard args.count >= 2 else {
            return HelperParse(stderr: [usage], outcome: .exit(1))
        }

        var options = SCKAudioOptions(outputPath: args[1])
        var stderr: [String] = []

        var i = 2
        while i < args.count {
            switch args[i] {
            case "--sample-rate":
                if i + 1 < args.count, let value = Int(args[i + 1]) {
                    options.sampleRate = value
                    i += 2
                } else {
                    stderr.append("ERROR: Invalid --sample-rate value")
                    return HelperParse(stderr: stderr, outcome: .exit(1))
                }
            case "--channels":
                if i + 1 < args.count, let value = Int(args[i + 1]) {
                    options.channels = value
                    i += 2
                } else {
                    stderr.append("ERROR: Invalid --channels value")
                    return HelperParse(stderr: stderr, outcome: .exit(1))
                }
            case "--bit-depth":
                if i + 1 < args.count, let value = Int(args[i + 1]) {
                    options.bitDepth = value
                    i += 2
                } else {
                    stderr.append("ERROR: Invalid --bit-depth value")
                    return HelperParse(stderr: stderr, outcome: .exit(1))
                }
            case "--filter-shape":
                // Diagnostic only: lets a harness compare the per-app tap against
                // the display-mix shape on the same build (gotchas #5, #15).
                if i + 1 < args.count, let value = FilterShape(rawValue: args[i + 1]) {
                    options.filterShape = value
                    i += 2
                } else {
                    stderr.append("ERROR: --filter-shape must be 'including' or 'excluding'")
                    return HelperParse(stderr: stderr, outcome: .exit(1))
                }
            default:
                stderr.append("WARNING: Unknown argument: \(args[i])")
                i += 1
            }
        }
        return HelperParse(stderr: stderr, outcome: .run(.capture(options)))
    }

    /// The binary's `run()`, against a handle instead of a process.
    static func run(_ handle: InProcessHelperHandle, arguments: [String], hooks: CaptureHooks) async {
        let parsed = parse(arguments)
        parsed.stderr.forEach(handle.err)
        let options: SCKAudioOptions
        switch parsed.outcome {
        case .exit(let code):
            handle.finish(code)
            return
        case .run(.check):
            do {
                try await hooks.sckCheck()
                handle.err("STATUS: ScreenCaptureKit available and permitted")
                handle.finish(0)
            } catch {
                handle.err("ERROR: \(error.localizedDescription)")
                handle.finish(2)
            }
            return
        case .run(.capture(let o)):
            options = o
        }

        handle.err("STATUS: Initialising capture (sample rate: \(options.sampleRate), channels: \(options.channels), bit depth: \(options.bitDepth))")
        handle.err("STATUS: Output: \(options.outputPath)")

        // A handle killed before this point (the quit drain, a stop) has
        // already reported its exit: never start a capture nobody owns.
        guard !handle.hasExited else { return }
        let sink = AudioCaptureSink(
            stderr: { handle.err($0) },
            streamDied: { handle.finish(EXIT_STREAM_DIED) }
        )
        let capture = hooks.makeSystemAudioCapture(options, sink)

        // The binary's signal sources: one graceful stop, then exit 0.
        handle.onTerminate {
            handle.err("STATUS: Signal received, stopping capture...")
            Task {
                do {
                    try await capture.stop()
                    handle.finish(0)
                } catch {
                    // A stop that did not complete is not a clean exit: the
                    // recorder must not read 0 as "the WAV is final" (fifth
                    // review, item 5). The binary exited 0 here because it
                    // could not observe its own teardown; in-process we can.
                    handle.err("ERROR: Failed to stop capture: \(error.localizedDescription)")
                    handle.finish(CaptureHelperKind.exitError)
                }
            }
        }
        handle.onForceKill { capture.abandon() }
        // Killed while the handlers went in: the kill handler has run; do not start.
        guard !handle.hasExited else { return }

        // Start capture
        do {
            try await capture.start()
        } catch {
            let exitCode: Int32
            if let captureError = error as? CaptureError {
                handle.err("ERROR: \(captureError.localizedDescription)")
                switch captureError {
                case .permissionDenied:
                    exitCode = 2
                default:
                    exitCode = 1
                }
            } else {
                handle.err("ERROR: \(error.localizedDescription)")
                exitCode = 1
            }
            handle.finish(exitCode)
            return
        }

        // Killed DURING start: the abandon may have run before the stream
        // existed, so tear down what start just built.
        if handle.hasExited && !handle.isTerminateRequested {
            capture.abandon()
            return
        }
        // Keep alive — terminate() will trigger stop. A stop that landed during
        // start has already torn the stream down; say nothing more.
        guard !handle.isTerminateRequested else { return }
        handle.err("STATUS: Capturing system audio. Send SIGTERM or SIGINT to stop.")
    }
}
