import Foundation
import CXNotesKit

// Port of `services/callCapture.js` — call audio, the remote party of
// iPhone-handoff and FaceTime calls (T206, invariant #26, gotcha #24).
//
// Those calls are played by the system daemon `avconferenced`, not by an app,
// and ScreenCaptureKit cannot hear it with either filter shape: measured
// 2026-09-25, a voicemail greeting left nothing above -60 dBFS in `system.wav`
// while the start probe reported the capture healthy (gotcha #24).
//
// The fix is ADDITIVE and built so a Meet or Zoom recording cannot tell it
// exists (invariant #26):
//  - The call tap is its own capture (`CaptureHelperKind.callTap`), like slide
//    capture, so it can never take system audio or the mic down with it.
//  - It only builds a tap while `avconferenced` is playing audio, so a normal
//    meeting gets no tap, no device and no file.
//  - At stop, a session with no audible call segment leaves `system.wav`
//    exactly as ScreenCaptureKit wrote it. `planCallMix` returning `[]` is that
//    gate, and it is pinned by tests.
// Every failure path here ends in a warning or a recorded reason, never a throw.
//
// Public surface (enum CallCapture + CallCaptureSession):
//   CallCapture.callManifest / sckOriginal / callStopGraceMs / standardRates
//   buildCallArgs(_:pollMs:) · parseCallEvent(_:) · parseCallManifest(_:)
//   effectiveSampleRate(_:) · planCallMix(segments:micAudioStartMs:threshold:)
//   segmentPrepArgs · mixArgs · withSampleRate · mixCallAudio(...) async
//   CallCaptureSession(helpers:clock:readFile:onSpawn:)
//     .start(_:warningCallback:) -> CallStartResult  .stop() async -> CallSummary  .kill()

public struct CallSegment: Equatable, Sendable {
    public var index: Int?
    public var file: String
    public var sampleRate: Double
    public var startEpochMs: Double
    public var endEpochMs: Double
    public var frames: Double
    public var peak: Double
    public var endReason: String

    public init(index: Int? = 1, file: String, sampleRate: Double, startEpochMs: Double, endEpochMs: Double,
                frames: Double, peak: Double, endReason: String = "unknown") {
        self.index = index; self.file = file; self.sampleRate = sampleRate; self.startEpochMs = startEpochMs
        self.endEpochMs = endEpochMs; self.frames = frames; self.peak = peak; self.endReason = endReason
    }

    public var json: JSONValue {
        ["index": index.map { .number(Double($0)) } ?? .null, "file": .string(file), "sampleRate": .number(sampleRate),
         "startEpochMs": .number(startEpochMs), "endEpochMs": .number(endEpochMs), "frames": .number(frames),
         "peak": .number(peak), "endReason": .string(endReason)]
    }
}

public struct CallMixPlan: Equatable, Sendable {
    public var file: String
    public var offsetMs: Double
    public var trimHeadMs: Double
    public var sampleRate: Double
    public var headerRate: Double
    public init(file: String, offsetMs: Double, trimHeadMs: Double, sampleRate: Double, headerRate: Double) {
        self.file = file; self.offsetMs = offsetMs; self.trimHeadMs = trimHeadMs
        self.sampleRate = sampleRate; self.headerRate = headerRate
    }
    public var json: JSONValue {
        ["file": .string(file), "offsetMs": .number(offsetMs), "trimHeadMs": .number(trimHeadMs),
         "sampleRate": .number(sampleRate), "headerRate": .number(headerRate)]
    }
}

public struct CallMixResult: Equatable, Sendable {
    public var mixed: Bool
    public var reason: String?
}

public enum CallCapture {
    /// Written by the tap; the record of truth for what landed on disk.
    public static let callManifest = "call.json"
    /// What `system.wav` is renamed to when call audio is mixed in. Never deleted.
    public static let sckOriginal = "system.sck.wav"
    /// The rate every capture track is stored at.
    public static let targetRate = 16000
    /// terminate → this long to finish the open segment → force-kill.
    public static let callStopGraceMs: Double = 3000
    /// Rates a Core Audio device reports. A measured rate is snapped to one.
    public static let standardRates: [Double] = [8000, 11025, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000]
    /// Below this a segment is too short to measure a rate from — a few
    /// buffers of jitter dominate — so its header rate is trusted.
    public static let minRateCheckMs: Double = 2000

    public static func buildCallArgs(_ sessionDir: String, pollMs: Int? = nil) -> [String] {
        var args = [sessionDir]
        if let pollMs, pollMs != 0 { args += ["--poll-ms", String(pollMs)] }
        return args
    }

    /// One line of the tap's stdout → an event object, or nil.
    public static func parseCallEvent(_ line: String) -> JSONValue? {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("{"), let parsed = try? JSONValue.parse(t), parsed["event"].stringValue != nil else { return nil }
        return parsed
    }

    /// `call.json` → validated segments. Malformed → fewer segments, never a throw.
    public static func parseCallManifest(_ text: String) -> [CallSegment] {
        guard let parsed = try? JSONValue.parse(text), let segs = parsed["segments"].arrayValue else { return [] }
        func count(_ v: JSONValue) -> Double? {
            guard let n = v.doubleValue, n.isFinite, n >= 0 else { return nil }
            return n
        }
        return segs.compactMap { s in
            guard s.objectValue != nil, let file = s["file"].stringValue,
                  file.range(of: #"^call\.\d+\.wav$"#, options: .regularExpression) != nil,
                  let rate = count(s["sampleRate"]), rate > 0,
                  let start = count(s["startEpochMs"]), start > 0,
                  let end = count(s["endEpochMs"]),
                  let frames = count(s["frames"]),
                  let peak = count(s["peak"]) else { return nil }
            return CallSegment(index: s["index"].intValue, file: file, sampleRate: rate, startEpochMs: start,
                               endEpochMs: end, frames: frames, peak: peak, endReason: s["endReason"].stringValue ?? "unknown")
        }
    }

    /// The rate a segment was actually delivered at.
    ///
    /// AirPods drop to a call rate (16/24 kHz) without the reported rate always
    /// following — tap callbacks were measured falling 86/s → 47/s with the
    /// default device unchanged. The tap opens a new segment whenever the
    /// REPORTED rate changes; this is the backstop. Frames over the wall-clock
    /// span is snapped to a standard rate, and only replaces the header rate
    /// when they disagree by more than 25% — well above buffer jitter, well
    /// below the smallest real switch (48 → 32 kHz is 33%).
    public static func effectiveSampleRate(_ s: CallSegment) -> Double {
        let spanMs = s.endEpochMs - s.startEpochMs
        if !(spanMs >= minRateCheckMs) || !(s.frames > 0) { return s.sampleRate }
        let measured = s.frames / (spanMs / 1000)
        if abs(measured - s.sampleRate) / s.sampleRate <= 0.25 { return s.sampleRate }
        return standardRates.reduce(standardRates[0]) { abs($1 - measured) < abs($0 - measured) ? $1 : $0 }
    }

    /// Decide what, if anything, to mix into `system.wav`.
    ///
    /// THE GATE: an empty result means the session is left exactly as it was —
    /// no file is read, written or renamed.
    ///
    /// Placement is on the MIC's clock, not `system.wav`'s: the transcript merge
    /// treats sample 0 of both tracks as the same instant, and on a phone call
    /// what must line up is the other side's turns against YOURS. The mic's
    /// first sample is derived backwards from when it was stopped
    /// (`micAudioStartMs`), the same self-correcting move `planStitch` uses.
    public static func planCallMix(segments: [CallSegment]?, micAudioStartMs: Double?,
                                   threshold: Int = AudioProcessing.silencePeakThreshold) -> [CallMixPlan] {
        guard let segments, let mic = micAudioStartMs, mic.isFinite else { return [] }
        return segments.filter { $0.frames > 0 && $0.peak >= Double(threshold) }.map { s in
            let offset = s.startEpochMs - mic
            // A call already running when recording started: drop the part from
            // before the mic's first sample rather than shift it.
            return CallMixPlan(file: s.file, offsetMs: max(0, jsRound(offset)), trimHeadMs: max(0, jsRound(-offset)),
                               sampleRate: effectiveSampleRate(s), headerRate: s.sampleRate)
        }
    }

    /// sox arguments turning one segment into a 16 kHz mono track at its place
    /// on the recording's clock. `trim` before `pad` on purpose. `-D` (no
    /// dither) here and in `mixArgs` keeps the padding exact zeros, so the mix
    /// leaves every SCK sample outside the call bit-identical.
    public static func segmentPrepArgs(_ input: String, _ output: String, offsetMs: Double, trimHeadMs: Double) -> [String] {
        ["-D", input, "-r", String(targetRate), "-b", "16", "-c", "1", output,
         "trim", String(format: "%.3f", trimHeadMs / 1000), "pad", String(format: "%.3f", offsetMs / 1000)]
    }

    /// sox arguments mixing the prepared segments into the system track.
    /// `-v 1` on every input is load-bearing: `sox -m` otherwise scales each
    /// input by 1/n, quietly halving every system track a call is mixed into.
    public static func mixArgs(_ systemFile: String, _ prepared: [String], _ output: String) -> [String] {
        var args = ["-D", "-m", "-v", "1", systemFile]
        for f in prepared { args += ["-v", "1", f] }
        args.append(output)
        return args
    }

    /// Rewrite a 16-bit mono WAV header's rate fields, in a copy.
    public static func withSampleRate(_ wav: Data, _ rate: Int) -> Data {
        var copy = wav
        func put(_ v: UInt32, _ at: Int) {
            guard copy.count >= at + 4 else { return }
            for i in 0..<4 { copy[copy.startIndex + at + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) }
        }
        put(UInt32(rate), 24)
        put(UInt32(rate * 2), 28)
        return copy
    }

    public typealias SoxRunner = ([String]) async throws -> Void

    /// Run sox by absolute path (invariant #20), throwing on failure.
    public static let defaultSoxRunner: SoxRunner = { args in
        let sox = try BinaryResolver.require("sox", installHint: "brew install sox")
        let r = try await ProcessRunner.run(sox, args)
        if !r.succeeded { throw CXNotesError(r.stderr.isEmpty ? "sox exited with code \(r.exitCode)" : r.stderr) }
    }

    /// Mix planned call segments into `system.wav`.
    ///
    /// Only ever called with a non-empty plan. The original is stepped aside to
    /// `system.sck.wav`, segment files are never deleted, and the two renames
    /// are a pair: if the second fails the first is undone, so the worst outcome
    /// is `system.wav` exactly as ScreenCaptureKit wrote it.
    public static func mixCallAudio(sessionDir: String, systemFile: String, plan: [CallMixPlan],
                                    runSox: SoxRunner = defaultSoxRunner,
                                    rename: (String, String) throws -> Void = { try renameFile($0, $1) }) async -> CallMixResult {
        if plan.isEmpty { return CallMixResult(mixed: false, reason: "no call audio") }
        if !FS.exists(systemFile) { return CallMixResult(mixed: false, reason: "system.wav is missing") }
        var scratch: [String] = []
        defer { for f in scratch where FS.exists(f) { try? FileManager.default.removeItem(atPath: f) } }
        do {
            var prepared: [String] = []
            for (i, seg) in plan.enumerated() {
                var input = join(sessionDir, seg.file)
                if seg.sampleRate != seg.headerRate {
                    // The raw segment is the only copy of the call; correct a copy.
                    let fixed = join(sessionDir, "call.rate\(i).wav")
                    guard let raw = FileManager.default.contents(atPath: input) else { throw CXNotesError("could not read \(seg.file)") }
                    guard FileManager.default.createFile(atPath: fixed, contents: withSampleRate(raw, Int(seg.sampleRate))) else {
                        throw CXNotesError("could not write \(fixed)")
                    }
                    scratch.append(fixed)
                    input = fixed
                }
                let output = join(sessionDir, "call.prep\(i).wav")
                scratch.append(output)
                try await runSox(segmentPrepArgs(input, output, offsetMs: seg.offsetMs, trimHeadMs: seg.trimHeadMs))
                prepared.append(output)
            }
            let mixedFile = join(sessionDir, "system.withcall.wav")
            scratch.append(mixedFile)
            try await runSox(mixArgs(systemFile, prepared, mixedFile))

            let original = join(sessionDir, sckOriginal)
            try rename(systemFile, original)
            do {
                try rename(mixedFile, systemFile)
            } catch {
                try? rename(original, systemFile)
                throw error
            }
            return CallMixResult(mixed: true, reason: nil)
        } catch {
            return CallMixResult(mixed: false, reason: (error as? CXNotesError)?.message ?? "\(error)")
        }
    }
}

/// POSIX rename that throws.
public func renameFile(_ from: String, _ to: String) throws {
    if Darwin.rename(from, to) != 0 {
        throw CXNotesError("rename \(from.lastPathComponent) → \(to.lastPathComponent): \(String(cString: strerror(errno)))")
    }
}

public struct CallStartResult: Equatable, Sendable {
    public var started: Bool
    public var status: String
    public var reason: String?
}

public struct CallSummary: Sendable {
    public var status: String
    public var reason: String?
    public var segments: [CallSegment]
    public var events: [JSONValue]
}

/// A running call tap, owned by one recording session.
public final class CallCaptureSession: @unchecked Sendable {
    let helpers: CaptureHelpers
    let clock: RecordingClock
    let readFile: (String) -> String?
    let onSpawn: ((HelperHandle) -> Void)?
    private let lock = NSRecursiveLock()

    public private(set) var handle: HelperHandle?
    public private(set) var sessionDir: String?
    public private(set) var events: [JSONValue] = []
    /// idle / unavailable / error / starting / watching / capturing / stopping / stopped
    public private(set) var status = "idle"
    public private(set) var reason: String?
    private var exitWaiter: ExitWaiter?
    private var generation = 0

    /// - Parameter onSpawn: receives the running tap (the helpers already
    ///   register it for the quit drain, invariants #3/#21).
    public init(helpers: CaptureHelpers, clock: RecordingClock = DispatchClock.shared,
                readFile: @escaping (String) -> String? = { FS.readText($0) },
                onSpawn: ((HelperHandle) -> Void)? = nil) {
        self.helpers = helpers
        self.clock = clock
        self.readFile = readFile
        self.onSpawn = onSpawn
    }

    private func reset() {
        handle = nil; sessionDir = nil; events = []; status = "idle"; reason = nil; exitWaiter = nil
        generation += 1
    }

    /// Start watching for calls. Reports, never throws.
    @discardableResult
    public func start(_ sessionDir: String, warningCallback: ((String) -> Void)? = nil) -> CallStartResult {
        lock.lock(); defer { lock.unlock() }
        reset()
        self.sessionDir = sessionDir
        let gen = generation
        if !helpers.isAvailable(.callTap) {
            status = "unavailable"
            reason = "the call-audio-tap helper was not found"
            return result(false)
        }
        let waiter = ExitWaiter()
        exitWaiter = waiter
        let io = HelperIO(
            onStdoutLine: { [weak self] line in
                guard let self, let event = CallCapture.parseCallEvent(line) else { return }
                self.record(event, gen: gen, warningCallback)
            },
            onStderrLine: { line in
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { cxlog.info(t) }
            },
            onExit: { [weak self] code in
                self?.exited(code, gen: gen)
                waiter.fire()
            })
        do {
            let h = try helpers.start(.callTap, arguments: CallCapture.buildCallArgs(sessionDir), io: io)
            if generation == gen, status == "idle" { status = "starting" }
            handle = h.hasExited ? nil : h
            if handle == nil, h.hasExited { /* exited synchronously; onExit already ran */ }
            onSpawn?(h)
        } catch {
            status = "error"
            reason = "could not start call audio: \(error)"
            return result(false)
        }
        return result(true)
    }

    private func exited(_ code: Int32, gen: Int) {
        lock.lock(); defer { lock.unlock() }
        guard gen == generation else { return }
        handle = nil
        if status == "stopping" || code == 0 { status = "stopped" }
        else if code == CaptureHelperKind.exitUnavailable { status = "unavailable" }
        else {
            status = "error"
            reason = reason ?? "call audio helper exited with code \(code)"
        }
    }

    func record(_ event: JSONValue, gen: Int, _ warningCallback: ((String) -> Void)?) {
        lock.lock()
        guard gen == generation else { lock.unlock(); return }
        // Kept for the manifest but capped: a flapping daemon must not grow the
        // manifest without bound.
        if events.count < 100 {
            var e = event
            e["at"] = .number(clock.now())
            events.append(e)
        }
        var warning: String?
        switch event["event"].stringValue ?? "" {
        case "ready": status = "watching"
        case "segment-start": status = "capturing"
        case "segment-end": status = "watching"
        case "unavailable":
            status = "unavailable"
            reason = event["detail"].stringValue
        case "error":
            reason = event["detail"].stringValue ?? "call audio error"
            warning = "Call audio: \(reason!)"
        case "silent-tap":
            // Only reachable DURING a call — the one place this feature can speak up.
            warning = "Call audio is recording silence. Allow CXNotes under System Settings → Privacy & Security → Screen & System Audio Recording."
        default: break
        }
        lock.unlock()
        if let warning { warningCallback?(warning) }
    }

    private func result(_ started: Bool) -> CallStartResult {
        CallStartResult(started: started, status: status, reason: reason)
    }

    /// Stop the tap and report what it recorded. Always returns within
    /// `callStopGraceMs` plus a moment: a hung tap costs call audio, never the stop.
    public func stop() async -> CallSummary {
        let (h, waiter) = beginStop()
        if let h {
            h.terminate()
            let killer = clock.schedule(afterMs: CallCapture.callStopGraceMs) {
                h.forceKill()
                waiter?.fire()
            }
            await waiter?.wait()
            killer.cancel()
        }
        return summary()
    }

    private func beginStop() -> (HelperHandle?, ExitWaiter?) {
        lock.lock(); defer { lock.unlock() }
        if handle != nil { status = "stopping" }
        return (handle, exitWaiter)
    }

    /// Force-kill for emergency shutdown.
    public func kill() {
        lock.lock(); let h = handle; lock.unlock()
        h?.forceKill()
    }

    public func summary() -> CallSummary {
        lock.lock(); defer { lock.unlock() }
        var segments: [CallSegment] = []
        if let dir = sessionDir, let text = readFile(join(dir, CallCapture.callManifest)) {
            segments = CallCapture.parseCallManifest(text)
        }
        return CallSummary(status: status, reason: reason, segments: segments, events: events)
    }
}

/// A one-shot latch: `wait()` returns once `fire()` has been called (before or after).
final class ExitWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        lock.lock()
        if fired { lock.unlock(); return }
        fired = true
        let w = waiters; waiters = []
        lock.unlock()
        w.forEach { $0.resume() }
    }

    var hasFired: Bool { lock.lock(); defer { lock.unlock() }; return fired }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired { lock.unlock(); c.resume(); return }
            waiters.append(c)
            lock.unlock()
        }
    }
}
