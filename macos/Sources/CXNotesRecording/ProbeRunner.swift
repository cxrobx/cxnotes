import Foundation
import CXNotesKit

// Port of `services/probeRunner.js` — the impure half of capture verification
// (invariant #23, gotcha #17).
//
// Public surface (enum ProbeRunner):
//   afplay, audioProofPeak, probeSettleMs, playbackTimeoutMs
//   readWavSamplesFrom(_:fromByte:) -> [Int16]
//   peakOf(_:) -> Int
//   playSignature(amplitude:tmpDir:registry:spawn:clock:timeoutMs:) async -> PlaybackResult
//   verifyCapture(filePath:amplitude:...) async -> ProbeResult   (.alive / .dead / .inconclusive)
//   probeCostMs(settleMs:) -> Double
//
// `CaptureProbe` synthesises a signature and finds it in samples. This plays
// the sound, reads the file the capture is writing, and turns the two into a
// verdict.
//
// ## The rule that makes this safe: a probe only decides when the capture is quiet
//
// The Monte Carlo behind `defaultMinRatio` establishes two things about
// detection under loud broadband audio: false positives are possible at a low
// rate, and true positives collapse outright because the tones are masked.
// Neither matters here, because of how the verdict is composed:
//
//   - If the captured region contains REAL AUDIO, the capture has already
//     proven itself. The probe is not consulted, so a masked probe cannot raise
//     a false alarm and a lucky one cannot flatter a broken capture.
//   - Only when the region is DIGITALLY SILENT does the probe decide — and in
//     that regime it is unambiguous, because there is nothing to mask it. That
//     is the case the passive `SignalWatcher` can never resolve on its own:
//     "the capture is dead" and "nothing is playing yet" look identical until
//     we are the thing that is playing.
//
// So the loud case is answered by the audio, the quiet case by the probe, and
// neither is asked a question it cannot answer. The failure that lost four
// meetings — a full-length track of exact zeros — falls squarely in the second
// case and is now provable in about two seconds rather than inferable,
// unreliably, after forty-five.

public enum ProbeVerdict: String, Sendable, Equatable {
    case alive, dead, inconclusive
}

public struct ProbeResult: Equatable, Sendable {
    public var verdict: ProbeVerdict
    /// "signature-detected", "audio-present", "faint-signal",
    /// "silent-under-probe", "probe-not-played".
    public var confidence: String
    public var reason: String?
    public var probed: Bool
    public var peak: Int?
    public var detection: SignatureDetection?

    public var json: JSONValue {
        ["verdict": .string(verdict.rawValue), "confidence": .string(confidence),
         "reason": reason.map(JSONValue.string) ?? .null, "probed": .bool(probed),
         "peak": peak.map { .number(Double($0)) } ?? .null, "detection": detection?.json ?? .null]
    }
}

public struct PlaybackResult: Equatable, Sendable {
    public var played: Bool
    public var reason: String?
}

/// A spawned player: something the quit drain can take down, whose exit we await.
public protocol PlayerHandle: Drainable {
    @discardableResult func waitForExit() async -> Int32
}
extension ManagedProcess: PlayerHandle {}

public enum ProbeRunner {
    /// macOS's own player, by absolute path. `/usr/bin` survives a Dock launch
    /// (invariant #20, gotcha #14), but it is still written absolute: a
    /// verification step that silently fails to run reports "probe not
    /// detected" and blames the capture.
    public static let afplay = "/usr/bin/afplay"

    /// Peak above which the captured region counts as holding real audio.
    /// Comfortably above a stray LSB (gotcha #16) and the shared silence
    /// threshold, but below the ~259 the quietest probe lands at, so a captured
    /// probe always also satisfies the cruder test.
    public static let audioProofPeak = 200

    /// How long to wait after playback before reading the capture. SCK flushes
    /// in buffers; 900 ms was reliably enough end-to-end, so this carries a
    /// margin. It is dead time on the recording-start path, so not padded further.
    public static let probeSettleMs: Double = 1500

    /// Ceiling on the player. A hung `afplay` must never hold a recording hostage.
    public static let playbackTimeoutMs: Double = 6000

    /// Spawns `executable args` and returns the running child (not yet registered).
    public typealias Spawner = (_ executable: String, _ arguments: [String]) throws -> PlayerHandle

    public static let defaultSpawner: Spawner = { exe, args in
        let p = ManagedProcess(executable: exe, arguments: args)
        try p.launch(registry: nil)
        return p
    }

    /// Read 16-bit mono PCM from a WAV starting at a byte offset. Tolerant: a
    /// missing or truncated file yields [] rather than throwing — an exception
    /// would turn a diagnosable silent capture into a crashed start.
    public static func readWavSamplesFrom(_ filePath: String, fromByte: Int64 = 44) -> [Int16] {
        guard let h = FileHandle(forReadingAtPath: filePath) else { return [] }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return [] }
        let start = max(44, fromByte) & ~1 // whole samples only
        let length = (Int64(size) - start) & ~1
        if length <= 0 { return [] }
        guard (try? h.seek(toOffset: UInt64(start))) != nil, let buf = try? h.read(upToCount: Int(length)) else { return [] }
        let n = buf.count / 2
        return buf.withUnsafeBytes { raw in
            (0..<n).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
    }

    /// Largest absolute sample in a block.
    public static func peakOf(_ samples: [Int16]) -> Int {
        samples.reduce(0) { max($0, abs(Int($1))) }
    }

    /// Current size of a file, or 44 (an empty WAV) if it cannot be read.
    static func currentSize(_ filePath: String) -> Int64 { FS.size(filePath) ?? 44 }

    /// Write the signature to a temp file and play it once, to the default
    /// output. Never throws — a verification step that throws would abort a
    /// recording start over a missing sound file.
    public static func playSignature(amplitude: Double = CaptureProbe.probeAmplitude,
                                     tmpDir: String = NSTemporaryDirectory(),
                                     registry: ProcessRegistry? = .shared,
                                     spawn: Spawner = defaultSpawner,
                                     clock: RecordingClock = DispatchClock.shared,
                                     timeoutMs: Double = playbackTimeoutMs,
                                     playerExists: (String) -> Bool = { FS.isExecutable($0) }) async -> PlaybackResult {
        if !playerExists(afplay) { return PlaybackResult(played: false, reason: "afplay-missing") }
        let file = join(tmpDir, "cxnotes-probe-\(getpid())-\(Int(clock.now()))-\(UUID().uuidString.prefix(8)).wav")
        guard FileManager.default.createFile(atPath: file, contents: CaptureProbe.buildSignatureWav(SignatureOptions(amplitude: amplitude))) else {
            return PlaybackResult(played: false, reason: "write-failed: could not create \(file)")
        }
        defer { try? FileManager.default.removeItem(atPath: file) }

        let proc: PlayerHandle
        do {
            proc = try spawn(afplay, [file])
        } catch {
            return PlaybackResult(played: false, reason: "spawn-failed: \(error)")
        }
        // Invariant #3: anything spawned must be reapable, including a hung afplay.
        registry?.register(proc)
        defer { registry?.forget(proc) }

        let once = SettleOnce<PlaybackResult>()
        return await withCheckedContinuation { (c: CheckedContinuation<PlaybackResult, Never>) in
            once.set(c)
            let timer = clock.schedule(afterMs: timeoutMs) {
                proc.forceKill()
                once.finish(PlaybackResult(played: false, reason: "playback-timeout"))
            }
            Task {
                let code = await proc.waitForExit()
                timer.cancel()
                once.finish(code == 0 ? PlaybackResult(played: true) : PlaybackResult(played: false, reason: "player-exit-\(code)"))
            }
        }
    }

    /// Play the signature into a live capture and decide whether it is alive.
    ///
    /// Reads only what was written from the moment playback began, so nothing
    /// earlier in the meeting can influence the result.
    ///   - alive        — the signature came back, or the region holds real audio.
    ///   - dead         — a known sound was played into a capture that recorded
    ///                    digital silence.
    ///   - inconclusive — something too little to call audio and not our
    ///                    signature, or we could not play at all. Never rounded
    ///                    into a verdict.
    public static func verifyCapture(filePath: String,
                                     amplitude: Double = CaptureProbe.probeAmplitude,
                                     registry: ProcessRegistry? = .shared,
                                     tmpDir: String = NSTemporaryDirectory(),
                                     spawn: Spawner = defaultSpawner,
                                     clock: RecordingClock = DispatchClock.shared,
                                     sleep: (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000)) },
                                     settleMs: Double = probeSettleMs,
                                     silenceThreshold: Int = SignalWatcher.defaultSignalThreshold,
                                     audioProofPeak: Int = audioProofPeak,
                                     sampleRate: Double = CaptureProbe.captureSampleRate) async -> ProbeResult {
        let startedAt = currentSize(filePath)
        let playback = await playSignature(amplitude: amplitude, tmpDir: tmpDir, registry: registry, spawn: spawn, clock: clock)
        if !playback.played {
            // We could not make a sound, so we learned nothing about the
            // capture. Blaming the capture for our own inability to play a file
            // is the false alarm that trains people to click past warnings.
            return ProbeResult(verdict: .inconclusive, confidence: "probe-not-played", reason: playback.reason,
                               probed: false, peak: nil, detection: nil)
        }
        await sleep(settleMs)

        let samples = readWavSamplesFrom(filePath, fromByte: startedAt)
        let peak = peakOf(samples)
        let detection = CaptureProbe.detectSignature(samples, DetectOptions(sampleRate: sampleRate))

        if detection.detected {
            return ProbeResult(verdict: .alive, confidence: "signature-detected",
                               reason: "The capture returned the signature that was played into it.",
                               probed: true, peak: peak, detection: detection)
        }
        if peak >= audioProofPeak {
            // Loud content masks the signature. Nothing is wrong: audio is
            // demonstrably reaching the file, which is all that is being tested.
            return ProbeResult(verdict: .alive, confidence: "audio-present",
                               reason: "The signature was not identified, but the capture is recording real audio.",
                               probed: true, peak: peak, detection: detection)
        }
        if peak > silenceThreshold {
            return ProbeResult(verdict: .inconclusive, confidence: "faint-signal",
                               reason: "The capture recorded a faint signal (peak \(peak)) but not the signature.",
                               probed: true, peak: peak, detection: detection)
        }
        return ProbeResult(verdict: .dead, confidence: "silent-under-probe",
                           reason: "A test tone was played and the system capture recorded digital silence.",
                           probed: true, peak: peak, detection: detection)
    }

    /// Rough wall-clock cost of one verification, for callers budgeting a start.
    public static func probeCostMs(settleMs: Double = probeSettleMs) -> Double {
        CaptureProbe.signatureDurationMs() + settleMs
    }
}

/// Resume a continuation exactly once, from whichever path settles first.
final class SettleOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var pending: T?
    private var done = false

    func set(_ c: CheckedContinuation<T, Never>) {
        lock.lock()
        if let p = pending { pending = nil; lock.unlock(); c.resume(returning: p); return }
        continuation = c
        lock.unlock()
    }

    func finish(_ value: T) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        if let c = continuation { continuation = nil; lock.unlock(); c.resume(returning: value); return }
        pending = value
        lock.unlock()
    }
}
