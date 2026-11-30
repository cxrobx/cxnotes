import Foundation
import CXNotesKit

// Port of `services/slideCapture.js` — slide keyframe capture orchestration
// (invariant #24).
//
// Deliberately a SEPARATE capture from system audio, not a second stream inside
// it. Invariant #1 says system audio has no fallback and fails loudly; that
// guarantee is worth more than slides are, so nothing here is allowed to be in
// a position to take audio down with it. A crash, a permission change or a
// wedged stream in slide capture costs slides and nothing else. Every failure
// path here therefore ends in a warning, never a throw.
//
// Public surface:
//   SlideCapture.exitUnresolved / slidesDirname / meetingAppBundles
//   SlideCapture.buildSlideArgs(_:options:) · parseSlideEvent(_:) · parseSlidesCsv(_:)
//   SlideCapture.resolveAudioSourceBundle(detected:assertions:)
//   SlideCaptureSession(helpers:clock:readFile:)
//     .start(_:options:warningCallback:) -> SlideStartResult  .stop() -> SlideSummary  .summary()

public struct SlideOptions: Sendable {
    public var sourcePid: Int?
    public var sourceBundle: String?
    /// Recording start, so slide offsets share the transcript's clock.
    public var startEpochMs: Double?
    public var fps: Double?
    public var maxWidth: Int?
    public var stabilityMs: Int?
    public init(sourcePid: Int? = nil, sourceBundle: String? = nil, startEpochMs: Double? = nil,
                fps: Double? = nil, maxWidth: Int? = nil, stabilityMs: Int? = nil) {
        self.sourcePid = sourcePid; self.sourceBundle = sourceBundle; self.startEpochMs = startEpochMs
        self.fps = fps; self.maxWidth = maxWidth; self.stabilityMs = stabilityMs
    }
}

public struct SlideRow: Equatable, Sendable {
    public var offsetMs: Int
    public var file: String
    public var width: Int
    public var height: Int
    public var mode: String
    public var source: String
    public var json: JSONValue {
        ["offsetMs": .number(Double(offsetMs)), "file": .string(file), "width": .number(Double(width)),
         "height": .number(Double(height)), "mode": .string(mode), "source": .string(source)]
    }
}

public struct SlideStartResult: Equatable, Sendable {
    public var started: Bool
    public var status: String
    public var reason: String?
}

public struct SlideSummary: Sendable {
    public var status: String
    public var reason: String?
    public var directory: String?
    public var keyframes: Int
    public var slides: [SlideRow]
    public var events: [JSONValue]
    public var json: JSONValue {
        ["status": .string(status), "reason": reason.map(JSONValue.string) ?? .null,
         "directory": directory.map(JSONValue.string) ?? .null, "keyframes": .number(Double(keyframes)),
         "slides": .array(slides.map(\.json)), "events": .array(events)]
    }
}

public enum SlideCapture {
    /// The capture exits 3 when it deliberately captured nothing. Not a failure.
    public static let exitUnresolved = CaptureHelperKind.exitUnresolved
    /// Directory, relative to the session, that keyframes are written into.
    public static let slidesDirname = "slides"

    public static func buildSlideArgs(_ slidesDir: String, options o: SlideOptions = SlideOptions()) -> [String] {
        var args = [slidesDir]
        if let v = o.sourcePid, v != 0 { args += ["--source-pid", String(v)] }
        if let v = o.sourceBundle, !v.isEmpty { args += ["--source-bundle", v] }
        if let v = o.startEpochMs, v != 0 { args += ["--start-epoch-ms", AudioProcessing.jsNumber(v)] }
        if let v = o.fps, v != 0 { args += ["--fps", AudioProcessing.jsNumber(v)] }
        if let v = o.maxWidth, v != 0 { args += ["--max-width", String(v)] }
        if let v = o.stabilityMs, v != 0 { args += ["--stability-ms", String(v)] }
        return args
    }

    public static func parseSlideEvent(_ line: String) -> JSONValue? {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("{"), let parsed = try? JSONValue.parse(t), parsed["event"].stringValue != nil else { return nil }
        return parsed
    }

    private static let csvRow = try! NSRegularExpression(pattern: #"^(\d+),([^,]+),(\d+),(\d+),([^,]*),"?(.*?)"?$"#)

    /// `slides.csv` → rows. The CSV is the record of truth for what was kept —
    /// events describe intent, the file describes what landed.
    public static func parseSlidesCsv(_ csvText: String) -> [SlideRow] {
        var rows: [SlideRow] = []
        for line in csvText.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("offset_ms,") { continue }
            guard let m = AudioDevices.match(csvRow, t) else { continue }
            rows.append(SlideRow(offsetMs: Int(m[0]) ?? 0, file: m[1], width: Int(m[2]) ?? 0, height: Int(m[3]) ?? 0,
                                 mode: m[4], source: m[5]))
        }
        return rows
    }

    /// Processes holding an audio assertion when a meeting runs in a browser,
    /// mapped to the bundle id ScreenCaptureKit will report. A browser TAB is
    /// invisible to the OS; the window TITLE decides the rest.
    static let browserAssertionMap: [(String, String)] = [
        (#"Google Chrome"#, "com.google.Chrome"),
        (#"\bSafari\b"#, "com.apple.Safari"),
        (#"\bzen\b"#, "app.zen-browser.zen"),
        (#"firefox"#, "org.mozilla.firefox"),
        (#"\bArc\b"#, "company.thebrowser.Browser"),
        (#"Brave"#, "com.brave.Browser"),
        (#"Microsoft Edge"#, "com.microsoft.edgemac"),
        (#"Vivaldi"#, "com.vivaldi.Vivaldi"),
    ]

    /// Native meeting apps the detector can name, by its own key.
    public static let meetingAppBundles: [String: String] = [
        "zoom": "us.zoom.xos", "facetime": "com.apple.FaceTime",
        "teams": "com.microsoft.teams", "webex": "Cisco-Systems.Spark",
    ]

    /// Which application the meeting audio belongs to. Prefers a native meeting
    /// app (unambiguous); falls back to whichever browser holds an audio or
    /// microphone assertion in `pmset -g assertions`.
    public static func resolveAudioSourceBundle(detected: String? = nil, assertions: String? = nil) -> (sourceBundle: String?, why: String) {
        if let d = detected, let b = meetingAppBundles[d] { return (b, "\(d) is running") }
        if let assertions {
            for line in assertions.components(separatedBy: "\n") {
                guard line.range(of: "(audio-capture|microphone|AudioIn)", options: [.regularExpression, .caseInsensitive]) != nil else { continue }
                for (pattern, bundle) in browserAssertionMap
                where line.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                    return (bundle, "a browser holds the audio assertion")
                }
            }
        }
        // No hint. The capture falls back to "exactly one native meeting app is
        // running", and refuses if that is not true — which is the right answer.
        return (nil, "no audio source could be identified")
    }
}

/// A running slide capture, owned by one recording session.
public final class SlideCaptureSession: @unchecked Sendable {
    let helpers: CaptureHelpers
    let clock: RecordingClock
    let readFile: (String) -> String?
    private let lock = NSRecursiveLock()

    public private(set) var handle: HelperHandle?
    public private(set) var slidesDir: String?
    public private(set) var events: [JSONValue] = []
    /// idle / unavailable / error / waiting / capturing / unresolved / stopping / stopped
    public private(set) var status = "idle"
    /// Why nothing is being captured, when that is the case.
    public private(set) var reason: String?
    private var generation = 0

    public init(helpers: CaptureHelpers, clock: RecordingClock = DispatchClock.shared,
                readFile: @escaping (String) -> String? = { FS.readText($0) }) {
        self.helpers = helpers
        self.clock = clock
        self.readFile = readFile
    }

    /// Start capturing. Returns a status rather than throwing: a session that
    /// cannot capture slides is still a perfectly good recording.
    @discardableResult
    public func start(_ sessionDir: String, options: SlideOptions = SlideOptions(),
                      warningCallback: ((String) -> Void)? = nil) -> SlideStartResult {
        lock.lock(); defer { lock.unlock() }
        if !helpers.isAvailable(.slides) {
            status = "unavailable"
            reason = "the sck-slide-capture helper was not found"
            return result(false)
        }
        let dir = join(sessionDir, SlideCapture.slidesDirname)
        slidesDir = dir
        generation += 1
        let gen = generation
        status = "waiting"
        reason = nil
        let io = HelperIO(
            onStdoutLine: { [weak self] line in
                guard let self, let e = SlideCapture.parseSlideEvent(line) else { return }
                self.record(e, gen: gen)
            },
            onStderrLine: { line in
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { cxlog.info("[slides] \(t)") }
            },
            onExit: { [weak self] code in self?.exited(code, gen: gen) })
        do {
            let h = try helpers.start(.slides, arguments: SlideCapture.buildSlideArgs(dir, options: options), io: io)
            if !h.hasExited { handle = h }
        } catch {
            status = "error"
            reason = "could not start slide capture: \(error)"
            // Warn, never throw — audio is still recording.
            warningCallback?(reason!)
            return result(false)
        }
        return result(true)
    }

    private func exited(_ code: Int32, gen: Int) {
        lock.lock(); defer { lock.unlock() }
        guard gen == generation else { return }
        handle = nil
        if status == "stopping" || code == 0 { status = "stopped" }
        else if code == SlideCapture.exitUnresolved { status = "unresolved" }
        else {
            status = "error"
            reason = reason ?? "slide capture exited with code \(code)"
        }
    }

    func record(_ event: JSONValue, gen: Int) {
        lock.lock(); defer { lock.unlock() }
        guard gen == generation else { return }
        var e = event
        e["at"] = .number(clock.now())
        events.append(e)
        switch event["event"].stringValue ?? "" {
        case "resolved", "source-changed":
            status = "capturing"; reason = nil
        case "unresolved", "source-lost":
            status = "waiting"; reason = event["detail"].stringValue
        case "stream-died":
            status = "error"; reason = event["detail"].stringValue ?? "the slide stream died"
        default: break
        }
    }

    private func result(_ started: Bool) -> SlideStartResult {
        SlideStartResult(started: started, status: status, reason: reason)
    }

    /// How long `stop()` waits for the capture to flush its last slide.
    public static let stopFlushTimeout: TimeInterval = 3
    /// After a missed flush: how long to wait for the force-kill to land.
    public static let killReapTimeout: TimeInterval = 2
    /// The summary's `reason` when the capture had to be force-killed.
    public static let flushTimeoutReason = "flush-timeout"

    /// Stop and report. Waits (bounded) for the capture to finish: its stop
    /// settles the slide showing at the end and appends it to `slides.csv`, so
    /// reading the CSV straight after `terminate()` — as the JS did, a SIGTERM
    /// being async there too — dropped the final slide from the manifest
    /// (second review, item 9).
    /// Safe to call when nothing is running.
    @discardableResult
    public func stop(flushTimeout: TimeInterval = SlideCaptureSession.stopFlushTimeout) async -> SlideSummary {
        let h: HelperHandle? = lock.withLock {
            if handle != nil { status = "stopping" }
            return handle
        }
        if let h {
            h.terminate()
            let deadline = Date().addingTimeInterval(flushTimeout)
            while h.exitStatus == nil && Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            if h.exitStatus == nil {
                // Missed its flush deadline. Left running, a late slide would
                // change what is on disk after the summary was taken, so reap
                // it now and say so in the summary (third review, item 11).
                cxlog.warn("[slides] the capture did not flush within \(flushTimeout)s — force-killing it")
                lock.withLock { reason = SlideCaptureSession.flushTimeoutReason }
                h.forceKill()
                let reaped = Date().addingTimeInterval(SlideCaptureSession.killReapTimeout)
                while h.exitStatus == nil && Date() < reaped {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
        }
        return summary()
    }

    /// Force-kill for emergency shutdown.
    public func kill() {
        lock.lock(); let h = handle; lock.unlock()
        h?.forceKill()
    }

    /// What this session captured, for the manifest.
    public func summary() -> SlideSummary {
        lock.lock(); defer { lock.unlock() }
        var slides: [SlideRow] = []
        if let dir = slidesDir, let text = readFile(join(dir, "slides.csv")) { slides = SlideCapture.parseSlidesCsv(text) }
        return SlideSummary(status: status, reason: reason, directory: slidesDir, keyframes: slides.count,
                            slides: slides, events: events)
    }
}
