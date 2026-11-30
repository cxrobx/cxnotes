import Foundation
import AppKit
import ScreenCaptureKit
import CXNotesKit

/// sck-slide-capture — scoped slide keyframe capture, in-process.
///
/// Usage:
///   sck-slide-capture <output-dir> [--source-pid N] [--source-bundle ID]
///                     [--fps 2] [--max-width 1440] [--stability-ms 2000]
///                     [--start-epoch-ms N] [--probe] [--check]
///   sck-slide-capture --list-windows
///   sck-slide-capture --ocr <slides-dir>
///
/// Captures still keyframes of the ONE window the meeting audio belongs to.
/// Never captures the display (invariant #24). Exits 3 when no source can be
/// resolved by `--probe`, which is a deliberate outcome rather than a failure.
enum SlideCommand: Equatable {
    case check
    case listWindows
    case ocr(directory: String)
    case probe(SlideResolverConfig)
    case capture(SlideCaptureSettings, SlideResolverConfig)
}

struct SlideResolverConfig: Equatable {
    var sourcePID: pid_t?
    var sourceBundle: String?
    var windowTitle: String?

    var resolver: SourceResolver {
        SourceResolver(sourcePID: sourcePID, sourceBundleID: sourceBundle, windowTitleOverride: windowTitle)
    }
}

enum SlideHelper {
    static let usage = "Usage: sck-slide-capture <output-dir> [--source-pid N] [--source-bundle ID] [--probe]"

    /// The binary's argument handling, in its order: `--check` first, the usage
    /// guard, the flag loop (where a bad value exits 1), then `--list-windows`,
    /// `--ocr`, `--probe`, and the output-directory requirement.
    static func parse(_ arguments: [String]) -> HelperParse<SlideCommand> {
        let args = ["sck-slide-capture"] + arguments

        if args.contains("--check") {
            return HelperParse(outcome: .run(.check))
        }

        let isProbe = args.contains("--probe")
        let isList = args.contains("--list-windows")
        let isOCR = args.contains("--ocr")

        guard args.count >= 2, !args[1].hasPrefix("--") || isProbe || isList || isOCR else {
            return HelperParse(stderr: [usage], outcome: .exit(1))
        }

        var settings = SlideCaptureSettings(outputDirectory: args[1].hasPrefix("--") ? "" : args[1])
        var config = SlideResolverConfig()
        var stderr: [String] = []
        func fail(_ message: String) -> HelperParse<SlideCommand> {
            stderr.append("ERROR: \(message)")
            return HelperParse(stderr: stderr, outcome: .exit(1))
        }

        var i = args[1].hasPrefix("--") ? 1 : 2
        while i < args.count {
            switch args[i] {
            case "--source-pid":
                if i + 1 < args.count, let value = Int32(args[i + 1]) { config.sourcePID = value; i += 2 }
                else { return fail("Invalid --source-pid") }
            case "--source-bundle":
                if i + 1 < args.count { config.sourceBundle = args[i + 1]; i += 2 }
                else { return fail("Invalid --source-bundle") }
            case "--fps":
                if i + 1 < args.count, let value = Int(args[i + 1]) { settings.fps = value; i += 2 }
                else { return fail("Invalid --fps") }
            case "--max-width":
                if i + 1 < args.count, let value = Int(args[i + 1]) { settings.maxWidth = value; i += 2 }
                else { return fail("Invalid --max-width") }
            case "--stability-ms":
                if i + 1 < args.count, let value = Int(args[i + 1]) { settings.stabilityMs = value; i += 2 }
                else { return fail("Invalid --stability-ms") }
            case "--speaker-sample-ms":
                if i + 1 < args.count, let value = Int(args[i + 1]) { settings.speakerSampleMs = value; i += 2 }
                else { return fail("Invalid --speaker-sample-ms") }
            case "--change-threshold":
                if i + 1 < args.count, let value = Int(args[i + 1]) { settings.changeThreshold = value; i += 2 }
                else { return fail("Invalid --change-threshold") }
            case "--start-epoch-ms":
                if i + 1 < args.count, let value = Double(args[i + 1]) { settings.startEpochMs = value; i += 2 }
                else { return fail("Invalid --start-epoch-ms") }
            case "--window-title":
                if i + 1 < args.count { config.windowTitle = args[i + 1]; i += 2 }
                else { return fail("Invalid --window-title") }
            case "--list-windows":
                i += 1
            case "--ocr":
                i += 2  // handled after parsing; skip its directory argument
            case "--probe":
                i += 1
            default:
                stderr.append("WARNING: Unknown argument: \(args[i])")
                i += 1
            }
        }

        if isList {
            return HelperParse(stderr: stderr, outcome: .run(.listWindows))
        }

        if let ocrIndex = args.firstIndex(of: "--ocr") {
            guard ocrIndex + 1 < args.count else { return fail("--ocr needs a slides directory") }
            return HelperParse(stderr: stderr, outcome: .run(.ocr(directory: args[ocrIndex + 1])))
        }

        if isProbe {
            return HelperParse(stderr: stderr, outcome: .run(.probe(config)))
        }

        guard !settings.outputDirectory.isEmpty else {
            return fail("output directory is required unless --probe is given")
        }
        return HelperParse(stderr: stderr, outcome: .run(.capture(settings, config)))
    }

    static func run(_ handle: InProcessHelperHandle, arguments: [String], hooks: CaptureHooks) async {
        let parsed = parse(arguments)
        parsed.stderr.forEach(handle.err)
        guard let command = parsed.command else {
            handle.finish(parsed.exitCode ?? 1)
            return
        }

        switch command {
        case .check:
            do {
                try await hooks.slideCheck()
                handle.err("STATUS: ScreenCaptureKit available and permitted")
                handle.finish(0)
            } catch {
                handle.err("ERROR: \(Self.describe(error))")
                handle.finish(2)
            }
        case .listWindows:
            await listWindows(handle)
        case .ocr(let directory):
            runOCR(handle, directory: directory)
        case .probe(let config):
            await probe(handle, resolver: config.resolver)
        case .capture(let settings, let config):
            await capture(handle, settings: settings, resolver: config.resolver)
        }
    }

    static func describe(_ error: Error) -> String {
        (error as? ResolutionFailure)?.reason ?? error.localizedDescription
    }

    private static func capture(_ handle: InProcessHelperHandle, settings: SlideCaptureSettings, resolver: SourceResolver) async {
        // Never start a capture on a handle that has already been killed.
        guard !handle.hasExited else { return }
        let sink = SlideCaptureSink(
            stdout: { handle.out($0) },
            stderr: { handle.err($0) },
            streamDied: { handle.finish(EXIT_STREAM_DIED) }
        )
        let capture = SlideCapture(settings: settings, resolver: resolver, sink: sink)

        handle.onTerminate {
            handle.err("STATUS: Signal received, stopping slide capture...")
            Task {
                await capture.stop()
                handle.finish(0)
            }
        }
        handle.onForceKill { capture.abandon() }
        guard !handle.hasExited else { return } // killed while the handlers went in

        do {
            // Never throws for an unresolvable source — that is a waiting state,
            // reported as an event, not a failure. Only real errors surface here.
            try await capture.start()
        } catch {
            handle.err("ERROR: \(error.localizedDescription)")
            capture.abandon()
            handle.finish(1)
            return
        }

        // Killed during start: the abandon may have run before the stream
        // existed, so tear down what start just built.
        if handle.hasExited && !handle.isTerminateRequested {
            capture.abandon()
            return
        }
        guard !handle.isTerminateRequested, !handle.hasExited else { return }
        handle.err("STATUS: Slide capture running. Send SIGTERM or SIGINT to stop.")
    }

    /// OCR a finished slides directory and print one JSON object.
    ///
    /// A separate INVOCATION rather than work done during capture: reading text is
    /// processing, it belongs with transcription, and doing it live would put Vision
    /// on the same clock as a meeting for no benefit.
    static func runOCR(_ handle: InProcessHelperHandle, directory: String,
                       recognise: (String) -> [String]? = { SlideOCR.recogniseText(atPath: $0) }) {
        do {
            let results = try SlideOCR.run(directory: directory, recognise: recognise)
            handle.out(try SlideOCR.payload(results))
            handle.finish(0)
        } catch let failure as ResolutionFailure {
            handle.err("ERROR: \(failure.reason)")
            handle.finish(1)
        } catch {
            handle.err("ERROR: \(error.localizedDescription)")
            handle.finish(1)
        }
    }

    /// Print every on-screen window, so a source decision can be checked against
    /// what the OS actually sees rather than against what we assume it sees.
    private static func listWindows(_ handle: InProcessHelperHandle) async {
        guard let content = try? await SlideCapture.shareableContent() else {
            handle.err("ERROR: could not enumerate windows")
            handle.finish(1)
            return
        }
        for window in content.windows where window.isOnScreen {
            guard let title = window.title, !title.isEmpty else { continue }
            let owner = window.owningApplication?.applicationName ?? "?"
            let bundle = window.owningApplication?.bundleIdentifier ?? "?"
            let size = "\(Int(window.frame.width))x\(Int(window.frame.height))"
            handle.out("\(window.windowID)\t\(size)\t\(owner) [\(bundle)]\t\(title)")
        }
        handle.finish(0)
    }

    /// Resolve and report without capturing.
    private static func probe(_ handle: InProcessHelperHandle, resolver: SourceResolver) async {
        do {
            let content = try await SlideCapture.shareableContent()
            let (resolution, _) = try resolver.resolve(
                content: ShareableSnapshot(content),
                lockedShareWindowID: nil,
                frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
            )
            handle.out(probeLine(resolution))
            handle.finish(0)
        } catch let failure as ResolutionFailure {
            handle.out(slideEventLine(["event": "probe", "resolved": "false", "detail": failure.reason]) ?? "")
            handle.finish(EXIT_UNRESOLVED)
        } catch {
            handle.out(slideEventLine(["event": "probe", "resolved": "false", "detail": error.localizedDescription]) ?? "")
            handle.finish(1)
        }
    }

    static func probeLine(_ resolution: Resolution) -> String {
        slideEventLine([
            "event": "probe",
            "resolved": "true",
            "mode": resolution.mode,
            "title": resolution.describedTitle,
            "detail": resolution.detail,
            "windowId": String(resolution.windowID)
        ]) ?? ""
    }
}
