import Foundation
import CXNotesKit

// The pure and near-pure half of `services/recorder.js`: the SCK startup
// verdict and its poller, the silent-capture warning, the capture-method
// resolution (one success + three throws, invariant #1), restart stitching
// arithmetic (invariant #22), final track status (gotcha #16), and naming.
//
// Public surface (enum RecorderCore):
//   wavHeaderBytes, exitStreamDied, sckHealthPollMs, sckStartTimeoutMs,
//   systemRestartMax, systemRestartMinIntervalMs, restartStopGraceMs,
//   sizeCheckIntervalMs, maxRecordingBytes, stopGraceMs, postKillSettleMs
//   sckStartupVerdict(_:elapsedMs:timeoutMs:) -> .alive/.wait/.dead
//   watchSckStartup(getFilePath:isRecording:onNoAudio:onDecided:pollMs:timeoutMs:readSize:clock:) -> Cancellable
//   sckSilentWarning(_:) -> String
//   resolveSystemCaptureMethod(helpers:osMajorVersion:) async throws -> String ("sck")
//   wavDurationMs(_:) · planStitch(_:) · resolveFinalTrackStatus(_:sizeBytes:measuredSilent:)
//   sessionTimestamp(_:) · oversizeWarning(_:)

public struct StitchPart: Equatable, Sendable {
    public var file: String
    public var bytes: Int64
    public var stoppedAt: Double?
    public var spawnedAt: Double?
    public init(file: String, bytes: Int64, stoppedAt: Double?, spawnedAt: Double? = nil) {
        self.file = file; self.bytes = bytes; self.stoppedAt = stoppedAt; self.spawnedAt = spawnedAt
    }
}

public enum StitchSegment: Equatable, Sendable {
    case part(file: String)
    case pad(ms: Double)
}

public enum RecorderCore {
    /// Bytes in a bare WAV header — a file this size holds no audio frames yet.
    public static let wavHeaderBytes: Int64 = 44

    /// Exit code the SCK capture uses when its stream dies mid-session. It used
    /// to log the failure, stop writing, idle, and exit 0 when asked to stop —
    /// a 29-minute meeting captured as 114 seconds was filed as complete. A
    /// non-zero exit is the channel the recorder already watches.
    public static let exitStreamDied = CaptureHelperKind.exitStreamDied

    /// How often to re-check whether SCK has started producing audio.
    public static let sckHealthPollMs: Double = 500

    /// How long to wait for SCK's FIRST audio bytes before declaring it dead.
    ///
    /// SCK enumerates every display, window and app before its stream delivers
    /// a frame, so first-audio latency scales with how busy the machine is:
    /// ~1.7 s warm, ~2.5-3 s cold on a Mac with several displays and hundreds of
    /// windows. The old single-shot 3000 ms check lost that race and declared a
    /// healthy SCK dead. 8 s gives headroom while still raising the alarm inside
    /// a meeting's opening remarks.
    ///
    /// Crossing it is a WARNING, not a switch (gotcha #2): it used to hand the
    /// session to sox+BlackHole, which records silence, converting a
    /// slow-but-healthy SCK into a meeting that captured nothing.
    public static let sckStartTimeoutMs: Double = 8000

    /// A session gets at most this many restarts (invariant #22).
    public static let systemRestartMax = 2
    /// Minimum gap between restarts: a capture that dies instantly and
    /// repeatedly must not burn the budget inside a second.
    public static let systemRestartMinIntervalMs: Double = 30000
    /// How long the outgoing capture gets to finalise its WAV during a restart.
    /// Every second here is a second neither part records.
    public static let restartStopGraceMs: Double = 2000
    /// 16 kHz, 16-bit, mono — the format both tracks are recorded in.
    public static let bytesPerSecond: Double = 16000 * 2

    /// How often the size monitor looks at the growing file.
    public static let sizeCheckIntervalMs: Double = 30000
    /// Warn once a single recording passes this.
    public static let maxRecordingBytes: Int64 = 1024 * 1024 * 1024
    /// How long a capture gets to exit on terminate before force-kill.
    public static let stopGraceMs: Double = 10000
    /// Breathing room after a force-kill for the last bytes to reach disk.
    public static let postKillSettleMs: Double = 200
    /// Breathing room after both tracks stop, for files to flush.
    public static let stopFlushMs: Double = 500

    /// The argument list the SCK capture has always taken.
    public static func sckArguments(_ outputFile: String) -> [String] {
        [outputFile, "--sample-rate", "16000", "--channels", "1", "--bit-depth", "16"]
    }

    /// The sox microphone command, verbatim from the JS (gotcha #4: the child
    /// must be registered so a quit drains it).
    public static func micArguments(device: String, micFile: String) -> [String] {
        ["-t", "coreaudio", device, "-r", "16000", "-b", "16", "-c", "1", micFile]
    }

    public static let sckCapturingStatus = "STATUS: Capturing system audio"

    public enum SckVerdict: String, Sendable { case alive, wait, dead, stopped }

    /// Is a starting SCK capture alive, warming up, or dead? Pure.
    public static func sckStartupVerdict(_ sizeBytes: Int64, elapsedMs: Double, timeoutMs: Double = sckStartTimeoutMs) -> SckVerdict {
        // Any bytes beyond the header mean frames are landing — SCK is up.
        if sizeBytes > wavHeaderBytes { return .alive }
        if elapsedMs >= timeoutMs { return .dead }
        return .wait
    }

    /// Poll a freshly started SCK capture until it produces audio (or gives up).
    /// `onNoAudio` WARNS — it does not swap capture methods and does not touch
    /// the file; the mic track is still worth keeping and a late SCK can still
    /// start delivering.
    @discardableResult
    public static func watchSckStartup(getFilePath: @escaping () -> String?, isRecording: @escaping () -> Bool,
                                       onNoAudio: @escaping () -> Void, onDecided: ((SckVerdict) -> Void)? = nil,
                                       pollMs: Double = sckHealthPollMs, timeoutMs: Double = sckStartTimeoutMs,
                                       readSize: @escaping (String) -> Int64? = { FS.size($0) },
                                       clock: RecordingClock = DispatchClock.shared) -> Cancellable {
        let startedAt = clock.now()
        let state = StartupWatchdog.WatchState()
        let settle: (SckVerdict) -> Void = { v in
            guard state.isLive else { return }
            state.settle()
            onDecided?(v)
        }
        state.handle = clock.repeating(everyMs: pollMs) {
            guard state.isLive else { return }
            if !isRecording() { settle(.stopped); return }
            // File not created yet — 0 bytes, keep waiting.
            let size = getFilePath().flatMap(readSize) ?? 0
            let verdict = sckStartupVerdict(size, elapsedMs: clock.now() - startedAt, timeoutMs: timeoutMs)
            if verdict == .wait { return }
            settle(verdict)
            if verdict == .dead {
                cxlog.warn("SCK produced no audio data after \(Int(timeoutMs))ms — warning; capture continues")
                onNoAudio()
            } else {
                cxlog.info("SCK is producing audio — staying on ScreenCaptureKit")
            }
        }
        return state
    }

    /// The user-facing warning for an SCK capture that produced no audio.
    /// Naming the live output device keeps it diagnosable (gotcha #5); it makes
    /// no judgement about whether that device is "right".
    public static func sckSilentWarning(_ outputDevice: String?) -> String {
        let base = "ScreenCaptureKit is producing no audio — the system track will be silent. The microphone is still recording."
        guard let outputDevice, !outputDevice.isEmpty else { return base }
        return "\(base) Current output device: \"\(outputDevice)\"."
    }

    /// How system audio will be captured: ScreenCaptureKit, the ONLY method
    /// (invariant #1). There is deliberately no fallback: sox+BlackHole was
    /// removed because it could not fail loudly (gotcha #2) — in 58 sessions it
    /// engaged once and that session was a total loss. A refusal here is
    /// recoverable in seconds; a silent recording is not recoverable at all.
    ///
    /// The three causes are reported separately because the fixes differ.
    /// Returns "sck" or throws.
    public static func resolveSystemCaptureMethod(helpers: CaptureHelpers,
                                                  osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) async throws -> String {
        // An absent capture and an unsupported OS both surface as "SCK
        // unavailable", but the fixes are opposite, so availability is checked
        // first — never derived from a reason string.
        if !helpers.isAvailable(.sckAudio) {
            throw CXNotesError("System audio capture is unavailable: the sck-audio-capture helper was not found.\n"
                + "Reinstall CXNotes (a development build: swift build in macos/).")
        }
        let status = await AudioDevices.checkSckAvailable(helpers: helpers, osMajorVersion: osMajorVersion)
        if status.available && status.permitted == true {
            cxlog.info("System audio capture: using ScreenCaptureKit")
            return "sck"
        }
        if status.available && status.permitted == false {
            throw CXNotesError("System audio capture is unavailable: Screen Recording permission has not been granted.\n"
                + "Grant it in System Settings > Privacy & Security > Screen Recording, then restart CXNotes.")
        }
        throw CXNotesError("System audio capture is unavailable: \(status.reason ?? "ScreenCaptureKit could not start").\n"
            + "ScreenCaptureKit requires macOS 13 or later.")
    }

    /// How much audio a capture file holds, from its size alone.
    public static func wavDurationMs(_ bytes: Int64?) -> Double {
        let data = max(0, (bytes ?? 0) - wavHeaderBytes)
        return jsRound(Double(data) / bytesPerSecond * 1000)
    }

    /// How to reassemble the capture parts into one continuous track.
    ///
    /// The padding is NOT cosmetic: `transcriptMerger` orders the merged
    /// transcript by each file's own offsets, so a system track shorter than
    /// the wall-clock time it spans attributes everything after the gap to the
    /// wrong moment.
    ///
    /// A part's audio does not begin when it was spawned — SCK takes 1.7-3 s to
    /// deliver its first frame — so each part's true start is derived backwards
    /// from when it stopped: `audioStart = stoppedAt - duration`, which is
    /// self-correcting for startup latency of any size. The gap is always
    /// interior; `trimSilence` is trailing-only (gotcha #23) and cannot eat a pad.
    public static func planStitch(_ parts: [StitchPart]) -> [StitchSegment] {
        var segments: [StitchSegment] = []
        for (i, part) in parts.enumerated() {
            if i > 0 {
                let previous = parts[i - 1]
                let audioStart = (part.stoppedAt ?? 0) - wavDurationMs(part.bytes)
                // Clock skew, or a part outliving its recorded stop, must never
                // produce a negative pad — that would silently shorten the track.
                let gapMs = max(0, audioStart - (previous.stoppedAt ?? 0))
                if gapMs > 0 { segments.append(.pad(ms: gapMs)) }
            }
            segments.append(.part(file: part.file))
        }
        return segments
    }

    /// Statuses a clean stop must NOT overwrite. The stop path used to end with
    /// `size > 0 ? complete : empty` — only a size check, and a zero-filled WAV
    /// has a healthy size — so a track marked `silent` mid-flight was relabelled
    /// `complete` on the way out.
    public static let stickyTrackStatuses: Set<String> = ["silent", "failed", "error"]

    /// The status a track carries once recording has stopped.
    ///
    /// `measuredSilent` outranks the running bookkeeping: a restart resets the
    /// status to `recording` (the replacement may be healthy), which ERASES a
    /// `silent` verdict reached before it. Only reading the file fixes that. A
    /// sticky status still wins, because `failed` explains the silence.
    public static func resolveFinalTrackStatus(_ currentStatus: String?, sizeBytes: Int64, measuredSilent: Bool = false) -> String {
        if sizeBytes == 0 { return "empty" }
        if let s = currentStatus, stickyTrackStatuses.contains(s) { return s }
        if measuredSilent { return "silent" }
        return "complete"
    }

    /// `YYYY-MM-DD_HH-MM-SS` in UTC. Load-bearing: session directories are
    /// matched by the summariser to recover a meeting's date, and the
    /// recordings list sorts on it.
    public static func sessionTimestamp(_ now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f.string(from: now)
    }

    /// The message shown when a recording grows past the size ceiling. Warns,
    /// never stops: losing a long meeting to a cut-off is far worse.
    public static func oversizeWarning(_ bytes: Int64) -> String {
        "Recording size is \(Int(jsRound(Double(bytes) / (1024 * 1024))))MB. Consider stopping to avoid disk space issues."
    }

    /// How long one stop-time sox call (stitching restart parts, mixing call
    /// audio) may run. Generous — sox does a two-hour meeting in seconds — but
    /// finite: a wedged sox must not hold `stopInProgress` forever. On timeout
    /// the caller reports "not stitched / not mixed" as a warning and every
    /// part stays on disk (invariant #22: parts are never deleted).
    public static let soxTimeout: TimeInterval = 10 * 60

    /// Run sox by absolute path (invariant #20), throwing `sox exited N: <last line>`.
    /// Shared by part stitching and the call mix, so both are bounded.
    public static let runSox: CallCapture.SoxRunner = { args in
        let sox = try BinaryResolver.require("sox", installHint: "brew install sox")
        try await runSoxProcess(sox, args, timeout: soxTimeout)
    }

    /// The body of `runSox` against a given executable (a seam for tests).
    static func runSoxProcess(_ sox: String, _ args: [String], timeout: TimeInterval) async throws {
        let r: ProcessResult
        do { r = try await ProcessRunner.run(sox, args, timeout: timeout) } catch { throw CXNotesError("sox: \(error)") }
        if r.timedOut { throw CXNotesError("sox did not finish within \(Int(timeout))s and was stopped") }
        if !r.succeeded {
            let last = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? ""
            throw CXNotesError("sox exited \(r.exitCode): \(last)")
        }
    }

    /// sox arguments for a WAV of pure silence in the capture format.
    public static func silenceArgs(_ outputFile: String, ms: Double) -> [String] {
        ["-n", "-r", "16000", "-b", "16", "-c", "1", outputFile, "trim", "0.0", String(format: "%.3f", ms / 1000)]
    }
}

// MARK: - Small concurrency helpers

extension RecordingClock {
    /// Suspend for `ms` on this clock.
    public func sleep(ms: Double) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            schedule(afterMs: ms) { c.resume() }
        }
    }

    /// Wait up to `timeoutMs` for a capture to exit; true if it did.
    public func waitForExit(_ h: HelperHandle, timeoutMs: Double) async -> Bool {
        if h.hasExited { return true }
        let once = SettleOnce<Bool>()
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            once.set(c)
            let timer = schedule(afterMs: timeoutMs) { once.finish(false) }
            Task {
                _ = await h.waitForExit()
                timer.cancel()
                once.finish(true)
            }
        }
    }
}

/// A process id, where the capture has one of its own.
public protocol ProcessIdentified { var pid: Int32 { get } }
extension ManagedProcess: ProcessIdentified {}

/// "Has this capture printed its Capturing line?" — one flag per spawn
/// (the JS `proc.cxCapturing`).
public final class CaptureFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    public init(_ value: Bool = false) { self.value = value }
    public var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    public func set() { lock.lock(); value = true; lock.unlock() }
}

/// One-shot ownership of a capture's death: the first `claim()` wins.
public final class ExitClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    public init() {}
    public func claim() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}

/// What the recorder needs from slide capture. `SlideCaptureSession` conforms.
public protocol SlideCapturing: AnyObject {
    func start(_ sessionDir: String, options: SlideOptions, warningCallback: ((String) -> Void)?) -> SlideStartResult
    func stop(flushTimeout: TimeInterval) async -> SlideSummary
    func kill()
}
extension SlideCaptureSession: SlideCapturing {}

/// What the recorder needs from call capture. `CallCaptureSession` conforms.
public protocol CallCapturing: AnyObject {
    func start(_ sessionDir: String, warningCallback: ((String) -> Void)?) -> CallStartResult
    func stop() async -> CallSummary
    func kill()
}
extension CallCaptureSession: CallCapturing {}
