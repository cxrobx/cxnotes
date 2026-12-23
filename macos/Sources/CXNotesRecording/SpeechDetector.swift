import AVFoundation
import Foundation
import SoundAnalysis

// "Has anyone SPOKEN?" for the prolonged-silence watcher (invariant #10).
//
// Public surface:
//   SpeechDetector.confidence(inTailOf:seconds:) -> Double?   (nil = could not tell)
//   SpeechGate.poll(levels:now:) -> tracks to check now
//             .record(_:confidence:)  .levels(_:)  .forget(_:)
//
// A level alone cannot answer it: typing, a fan or music after everyone has
// left is as loud as a quiet talker, and each keystroke restarted the count.
// So a track counts as active only when it is loud enough AND sounds like a
// voice. Loudness is still the first test, so this can only ever remove noise
// from the decision; it never turns a quiet track into an active one.

public enum SpeechDetector {
    /// Human-voice classes of Apple's built-in on-device classifier. Singing is
    /// left out: music playing in the room is the case this exists to ignore.
    static let voices: Set<String> = ["speech", "shout", "yell", "whispering", "laughter", "chatter", "babble"]

    /// The best voice confidence (0…1) in the last `seconds` of a WAV that may
    /// still be being written. Nil = unreadable, too short, or the classifier
    /// failed — never "no speech". Synchronous; call it off the main thread.
    public static func confidence(inTailOf path: String, seconds: Double = 5) -> Double? {
        guard let samples = tail(path, seconds: seconds), samples.count >= 16_000,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0],
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        for (i, s) in samples.enumerated() { channel[i] = Float(s) / 32768 }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        request.windowDuration = CMTime(seconds: 1, preferredTimescale: 16_000)
        request.overlapFactor = 0.5
        let observer = Observer()
        let analyser = SNAudioStreamAnalyzer(format: format)
        guard (try? analyser.add(request, withObserver: observer)) != nil else { return nil }
        analyser.analyze(buffer, atAudioFramePosition: 0)
        analyser.completeAnalysis()
        return observer.best
    }

    /// The last `seconds` of a 16 kHz 16-bit mono WAV (what every CXNotes track is).
    static func tail(_ path: String, seconds: Double) -> [Int16]? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let header = Int64(SilenceDefaults.wavHeaderBytes)
        guard let end = try? h.seekToEnd() else { return nil }
        let data = (Int64(end) - header) & ~1 // whole samples
        let length = min(data, Int64(seconds * 16_000) * 2)
        guard length > 0, (try? h.seek(toOffset: UInt64(header + data - length))) != nil,
              let buf = try? h.read(upToCount: Int(length)) else { return nil }
        return buf.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
    }

    private final class Observer: NSObject, SNResultsObserving {
        var best: Double?
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let r = result as? SNClassificationResult else { return }
            for c in r.classifications where SpeechDetector.voices.contains(c.identifier) {
                best = max(best ?? 0, c.confidence)
            }
        }
    }
}

/// Decides when a track needs a speech check, and turns the answers into the
/// levels the `SilenceWatcher` judges. Pure and timer-free: the caller polls it
/// and runs the checks.
public struct SpeechGate {
    public static let checkEveryMs: Double = 4000
    /// Measured 2026-12-23 on synthetic voices: speech scores 0.89–0.99 when
    /// quiet, echoing or phone-band and no lower than 0.59 under loud noise;
    /// typing, chords, tones and fan noise stay under 0.05. Set low in that gap,
    /// because missing a voice costs a meeting and hearing one costs disk space.
    public static let voiceConfidence = 0.3

    let thresholdLevel: Double
    private var lastCheckAt: Double?
    private var loudSinceCheck: Set<String> = []
    private var inFlight: Set<String> = []
    private var speaking: [String: Bool] = [:]

    public init(thresholdLevel: Double = SilenceDefaults.thresholdLevel) { self.thresholdLevel = thresholdLevel }

    /// Feed one poll's raw levels. Returns the tracks to check for speech now:
    /// those that were loud at any point since the last check. A track that was
    /// quiet throughout needs no check; nobody is speaking on it.
    public mutating func poll(levels: [String: Double], now: Double) -> [String] {
        for (track, level) in levels where level >= thresholdLevel { loudSinceCheck.insert(track) }
        guard let last = lastCheckAt else { lastCheckAt = now; return [] }
        guard now - last >= Self.checkEveryMs else { return [] }
        lastCheckAt = now
        for track in levels.keys where !loudSinceCheck.contains(track) && !inFlight.contains(track) { speaking[track] = false }
        let due = loudSinceCheck.subtracting(inFlight).sorted()
        inFlight.formUnion(due)
        loudSinceCheck = []
        return due
    }

    /// A check's answer. Nil (could not tell) falls back to the raw level, so a
    /// broken classifier behaves as CXNotes did before it had one.
    public mutating func record(_ track: String, confidence: Double?) {
        inFlight.remove(track)
        speaking[track] = confidence.map { $0 >= Self.voiceConfidence }
    }

    /// The track moved to a new file (invariant #22): forget what was heard.
    public mutating func forget(_ track: String) {
        speaking[track] = nil
        loudSinceCheck.remove(track)
    }

    /// Levels for the silence watcher: 1 = someone is speaking, 0 = nobody is,
    /// the raw level where there is no answer yet.
    public func levels(_ raw: [String: Double]) -> [String: Double] {
        var out = raw
        for track in raw.keys { if let s = speaking[track] { out[track] = s ? 1 : 0 } }
        return out
    }
}
