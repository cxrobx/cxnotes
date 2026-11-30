import CXNotesKit
import Foundation

// Port of `services/companionCoverage.js` (gotcha #23).
//
// Does Meeting Copilot's shared transcript actually carry the mic side?
// Companion mode used to trust the shared transcript whenever it had any
// segments. On 2026-09-25 the companion's mic died 28 s into a call, its
// transcript held only the other side, and CXNotes filed that — while its own
// mic.wav held every word the user said. This decides, from the audio CXNotes
// recorded itself, whether the companion's mic side can be trusted, and if not,
// where CXNotes' own mic transcription sits on the companion's clock.
//
// Two clocks meet here:
//   - companion seconds: relative to Meeting Copilot's session start
//   - own seconds:       offsets inside CXNotes' mic.wav
// `companion = own + offsetSec`. The prior comes from the two start times; it
// is then CHECKED by fit (own turns should fall in the gaps between the other
// side's turns), and a poor or ambiguous fit is refused rather than guessed.
//
// Public surface:
//   SpeechInterval, OffsetFit, OffsetWindow, MicGaps, CompanionDecision (each with `.json`)
//   CompanionCoverage.speechRegionsFromWav(_:) / regionsFromFrameLevels(_:frameSec:)
//   CompanionCoverage.estimateOffset(...) / findMicGaps(...) / offsetWindow(...)
//   CompanionCoverage.decideCompanionPath(segments:micSilent:ownRegions:window:)

public struct SpeechInterval: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public init(start: Double, end: Double) { self.start = start; self.end = end }
}

public struct OffsetFit: Equatable, Sendable {
    public var accepted: Bool
    public var reason: String
    public var offsetSec: Double?
    public var overlapSec: Double?
    public var ownTurnSec: Double?
    public var ratio: Double?
    public var sharpness: Double?

    public var json: JSONValue {
        var o: [String: JSONValue] = ["accepted": .bool(accepted), "reason": .string(reason),
                                      "offsetSec": offsetSec.map(JSONValue.number) ?? .null]
        if let overlapSec { o["overlapSec"] = .number(overlapSec) }
        if let ownTurnSec { o["ownTurnSec"] = .number(ownTurnSec) }
        if let ratio { o["ratio"] = .number(ratio) }
        if let sharpness { o["sharpness"] = .number(sharpness) }
        return .object(o)
    }
}

public struct OffsetWindow: Equatable, Sendable {
    public var minOffset: Double
    public var maxOffset: Double
    public var priorExact: Bool
    public var prior: Double?
    public init(minOffset: Double, maxOffset: Double, priorExact: Bool, prior: Double? = nil) {
        self.minOffset = minOffset; self.maxOffset = maxOffset; self.priorExact = priorExact; self.prior = prior
    }
}

public struct MicGap: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var speechSec: Double
}

public struct MicGaps: Equatable, Sendable {
    public var uncoveredSpeechSec: Double
    public var gaps: [MicGap]
}

/// The decision recorded in `manifest.processing.transcription.companionCheck`.
public struct CompanionDecision: Equatable, Sendable {
    /// "companion", "companion+own-mic" or "own".
    public var decision: String
    public var reason: String
    public var offsetSec: Double?
    public var fit: OffsetFit?
    public var companionMicLines: Int?
    public var ownSpeechSec: Double?
    public var uncoveredSpeechSec: Double?

    public var json: JSONValue {
        var o: [String: JSONValue] = ["decision": .string(decision), "reason": .string(reason),
                                      "offsetSec": offsetSec.map(JSONValue.number) ?? .null]
        if let fit { o["fit"] = fit.json }
        if let companionMicLines { o["companionMicLines"] = .number(Double(companionMicLines)) }
        if let ownSpeechSec { o["ownSpeechSec"] = .number(ownSpeechSec) }
        if let uncoveredSpeechSec { o["uncoveredSpeechSec"] = .number(uncoveredSpeechSec) }
        return .object(o)
    }
}

public enum CompanionCoverage {
    static let sampleRate = 16000
    static let headerBytes = 44
    static let frameSec = 0.03

    /// Own speech this long or longer counts as a turn for the fit.
    public static let ownTurnMinSec = 3.0
    /// Companion meeting lines this long or longer count as a turn for the fit.
    public static let companionTurnMinSec = 4.0
    /// A companion stretch this long with no mic line is a gap worth checking.
    public static let gapMinSec = 60.0
    /// Own speech inside such a gap that makes the companion's mic side untrustworthy.
    public static let gapSpeechMinSec = 10.0
    /// Fit acceptance: own turns may overlap the other side's turns at most this much.
    public static let maxOverlapRatio = 0.3
    /// Fit acceptance (wide scans): best must beat the typical offset by this factor.
    public static let sharpnessLimit = 0.6
    /// Enough own speech to fit against at all.
    public static let minFitTurns = 4
    public static let minFitSeconds = 20.0

    static func round1(_ x: Double) -> Double { jsRound(x * 10) / 10 }
    static func round3(_ x: Double) -> Double { jsRound(x * 1000) / 1000 }

    /// Speech regions in a 16 kHz mono PCM16 WAV, from frame energy.
    ///
    /// Threshold is relative to the track's own noise floor (20th percentile of
    /// frame level + 12 dB), so a quiet built-in mic and a hot headset both
    /// work. Streamed in chunks: a two-hour track is ~230 MB. Nil if unreadable.
    public static func speechRegionsFromWav(_ wavPath: String) -> [SpeechInterval]? {
        guard let size = FS.size(wavPath), let handle = FileHandle(forReadingAtPath: wavPath) else { return nil }
        defer { try? handle.close() }
        if size <= Int64(headerBytes) { return [] }
        let frameSamples = Int(jsRound(frameSec * Double(sampleRate)))
        let frameBytes = frameSamples * 2
        let chunkBytes = frameBytes * 2000 // ~60 s per read
        let frames = Int((size - Int64(headerBytes)) / Int64(frameBytes))
        var db = [Double](repeating: 0, count: frames)
        var f = 0
        do {
            try handle.seek(toOffset: UInt64(headerBytes))
            while f < frames {
                let want = min(chunkBytes, (frames - f) * frameBytes)
                guard let data = try handle.read(upToCount: want), !data.isEmpty else { break }
                data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    var base = 0
                    while base + frameBytes <= raw.count && f < frames {
                        var sum = 0.0
                        for i in 0..<frameSamples {
                            let lo = UInt16(raw[base + i * 2]), hi = UInt16(raw[base + i * 2 + 1])
                            let v = Double(Int16(bitPattern: lo | (hi << 8))) / 32768
                            sum += v * v
                        }
                        db[f] = 20 * log10((sum / Double(frameSamples)).squareRoot() + 1e-9)
                        base += frameBytes
                        f += 1
                    }
                }
            }
        } catch {
            return nil
        }
        return regionsFromFrameLevels(Array(db[0..<f]), frameSec: frameSec)
    }

    /// The region-building half of `speechRegionsFromWav`, separated for tests.
    /// Regions closer than 0.8 s merge; a region is capped at 25 s so a long
    /// monologue still yields several turns.
    public static func regionsFromFrameLevels(_ db: [Double], frameSec: Double = 0.03) -> [SpeechInterval] {
        if db.isEmpty { return [] }
        let sorted = db.sorted()
        let floor = sorted[Int((Double(sorted.count) * 0.2).rounded(.down))]
        let threshold = floor + 12
        var raw: [(Int, Int)] = []
        var i = 0
        while i < db.count {
            if db[i] > threshold {
                var j = i
                while j < db.count && db[j] > threshold { j += 1 }
                raw.append((i, j))
                i = j
            } else {
                i += 1
            }
        }
        var merged: [(Int, Int)] = []
        for (a, b) in raw {
            if let last = merged.last, Double(a - last.1) * frameSec < 0.8, Double(b - last.0) * frameSec < 25 {
                merged[merged.count - 1].1 = b
            } else {
                merged.append((a, b))
            }
        }
        return merged
            .filter { Double($0.1 - $0.0) * frameSec >= 0.3 }
            .map { SpeechInterval(start: Double($0.0) * frameSec, end: Double($0.1) * frameSec) }
    }

    static func overlapSeconds(_ turns: [SpeechInterval], _ others: [SpeechInterval], _ offset: Double) -> Double {
        var total = 0.0
        for t in turns {
            let s = t.start + offset, e = t.end + offset
            for o in others {
                let d = min(e, o.end) - max(s, o.start)
                if d > 0 { total += d }
            }
        }
        return total
    }

    /// Find where own speech sits on the companion clock, and say whether to trust it.
    public static func estimateOffset(ownRegions: [SpeechInterval], companionMeetingTurns: [SpeechInterval],
                                      minOffset: Double, maxOffset: Double, priorExact: Bool = false,
                                      step: Double = 0.5) -> OffsetFit {
        let own = ownRegions.filter { $0.end - $0.start > ownTurnMinSec }
        let theirs = companionMeetingTurns.filter { $0.end - $0.start >= companionTurnMinSec }
        let ownTurnSec = own.reduce(0) { $0 + ($1.end - $1.start) }
        if own.count < minFitTurns || ownTurnSec < minFitSeconds {
            return OffsetFit(accepted: false, reason: "too little own speech to fit", offsetSec: nil, ownTurnSec: ownTurnSec)
        }
        if theirs.count < minFitTurns {
            return OffsetFit(accepted: false, reason: "too few companion turns to fit", offsetSec: nil, ownTurnSec: ownTurnSec)
        }

        var scores: [(offset: Double, overlap: Double)] = []
        var o = minOffset
        while o <= maxOffset + 1e-9 {
            scores.append((round3(o), overlapSeconds(own, theirs, o)))
            o += step
        }
        guard var best = scores.first else {
            return OffsetFit(accepted: false, reason: "too few companion turns to fit", offsetSec: nil, ownTurnSec: ownTurnSec)
        }
        for s in scores where s.overlap < best.overlap { best = s }
        let ratio = best.overlap / ownTurnSec
        var result = OffsetFit(accepted: false, reason: "", offsetSec: best.offset, overlapSec: round1(best.overlap),
                               ownTurnSec: round1(ownTurnSec), ratio: round3(ratio))

        if ratio > maxOverlapRatio {
            result.reason = "poor fit: \(jsNumber(jsRound(ratio * 100)))% of own speech lands on the other side's turns"
            return result
        }
        if !priorExact {
            let overlaps = scores.map(\.overlap).sorted()
            let median = overlaps[overlaps.count / 2]
            let sharpness = median > 0 ? best.overlap / median : 1
            result.sharpness = round3(sharpness)
            if sharpness > sharpnessLimit {
                result.reason = "ambiguous fit: the best offset is barely better than a typical one"
                return result
            }
            let rival = scores.filter { abs($0.offset - best.offset) > 5 }.reduce(Double.infinity) { min($0, $1.overlap) }
            if rival <= best.overlap * 1.1 + 1 {
                result.reason = "ambiguous fit: another offset fits as well"
                return result
            }
        }
        result.accepted = true
        result.reason = "fit"
        return result
    }

    /// Own speech the companion never transcribed: stretches of at least
    /// `gapMinSec` on the companion clock with no mic line, and how much own
    /// speech falls inside them.
    public static func findMicGaps(companionMicLines: [SpeechInterval], ownRegions: [SpeechInterval],
                                   offsetSec: Double, spanEnd: Double?) -> MicGaps {
        let lines = companionMicLines.enumerated().sorted { a, b in
            a.element.start == b.element.start ? a.offset < b.offset : a.element.start < b.element.start
        }.map(\.element)
        let own = ownRegions.map { SpeechInterval(start: $0.start + offsetSec, end: $0.end + offsetSec) }
        let end = ([spanEnd ?? 0] + own.map(\.end) + lines.map(\.end)).max() ?? 0
        var holes: [SpeechInterval] = []
        var cursor = ([0] + own.map(\.start)).min() ?? 0
        for l in lines {
            if l.start > cursor { holes.append(SpeechInterval(start: cursor, end: l.start)) }
            cursor = max(cursor, l.end)
        }
        if end > cursor { holes.append(SpeechInterval(start: cursor, end: end)) }

        var gaps: [MicGap] = []
        var uncovered = 0.0
        for h in holes {
            if h.end - h.start < gapMinSec { continue }
            var speechSec = 0.0
            for r in own {
                let d = min(r.end, h.end) - max(r.start, h.start)
                if d > 0 { speechSec += d }
            }
            if speechSec >= gapSpeechMinSec {
                gaps.append(MicGap(start: h.start, end: h.end, speechSec: round1(speechSec)))
                uncovered += speechSec
            }
        }
        return MicGaps(uncoveredSpeechSec: round1(uncovered), gaps: gaps)
    }

    /// Companion segments of one source as intervals (companion seconds).
    public static func segmentIntervals(_ segments: [CompanionSegment], source: String) -> [SpeechInterval] {
        segments.filter { $0.source == source }.map { SpeechInterval(start: $0.timestamp, end: $0.endSec) }
    }

    /// Where on the companion clock sample 0 of mic.wav sits, and how sure that is.
    /// - Parameter micTrim: `manifest.tracks.mic.silenceTrimmed`.
    public static func offsetWindow(companionStartedAt: String?, recordingStartTime: String?, micTrim: JSONValue) -> OffsetWindow {
        guard let companion = jsParseDate(companionStartedAt), let rec = jsParseDate(recordingStartTime) else {
            return OffsetWindow(minOffset: -600, maxOffset: 600, priorExact: false, prior: nil)
        }
        let base = rec.timeIntervalSince(companion)
        let trimmed = micTrim["trimmed"].truthy
        if !trimmed || micTrim["edge"].stringValue == "trailing" {
            let leading = micTrim["leadingSec"].doubleValue ?? 0
            let prior = base + (trimmed ? (leading.isNaN ? 0 : leading) : 0)
            return OffsetWindow(minOffset: prior - 5, maxOffset: prior + 5, priorExact: true, prior: prior)
        }
        // A session trimmed before 2026-09-25: some unknown share of savedBytes
        // came off the head, so the head trim is anywhere from none to all of it.
        let savedSec = (micTrim["savedBytes"].doubleValue ?? 0) / Double(sampleRate * 2)
        return OffsetWindow(minOffset: base - 5, maxOffset: base + savedSec + 5, priorExact: false, prior: nil)
    }

    /// Decide how to build the transcript from a companion's segments.
    public static func decideCompanionPath(segments: [CompanionSegment], micSilent: Bool,
                                           ownRegions: [SpeechInterval]?, window: OffsetWindow) -> CompanionDecision {
        let micLines = segmentIntervals(segments, source: "mic")
        let meetingTurns = segmentIntervals(segments, source: "meeting")
        let ownSpeechSec = (ownRegions ?? []).reduce(0) { $0 + ($1.end - $1.start) }
        func make(_ decision: String, _ reason: String, offset: Double? = nil, fit: OffsetFit? = nil,
                  uncovered: Double? = nil) -> CompanionDecision {
            CompanionDecision(decision: decision, reason: reason, offsetSec: offset, fit: fit,
                              companionMicLines: micLines.count, ownSpeechSec: round1(ownSpeechSec),
                              uncoveredSpeechSec: uncovered)
        }

        if micSilent || ownRegions == nil {
            return make("companion", micSilent ? "own mic.wav is silent" : "own mic.wav unreadable")
        }
        if ownSpeechSec < gapSpeechMinSec {
            return make("companion", "little own speech to compare")
        }

        let fit = estimateOffset(ownRegions: ownRegions!, companionMeetingTurns: meetingTurns,
                                 minOffset: window.minOffset, maxOffset: window.maxOffset, priorExact: window.priorExact)

        if micLines.isEmpty {
            return fit.accepted
                ? make("companion+own-mic", "companion has no mic lines; own mic.wav has speech", offset: fit.offsetSec, fit: fit)
                : make("own", "companion has no mic lines, and its clock could not be matched (\(fit.reason))", fit: fit)
        }

        if !fit.accepted {
            // Without a clock we cannot look for gaps; judge on totals instead.
            let companionMicSec = micLines.reduce(0) { $0 + ($1.end - $1.start) }
            if companionMicSec < ownSpeechSec * 0.5 {
                return make("own", "companion mic side covers \(jsNumber(jsRound(companionMicSec)))s of ~\(jsNumber(jsRound(ownSpeechSec)))s own speech, and its clock could not be matched (\(fit.reason))", fit: fit)
            }
            return make("companion", "companion mic side looks complete by total; clock not matched (\(fit.reason))", fit: fit)
        }

        let spanEnd = ([0] + segments.map(\.endSec)).max() ?? 0
        let gaps = findMicGaps(companionMicLines: micLines, ownRegions: ownRegions!, offsetSec: fit.offsetSec ?? 0, spanEnd: spanEnd)
        if !gaps.gaps.isEmpty {
            return make("companion+own-mic", "companion mic side has \(gaps.gaps.count) gap(s) holding \(jsNumber(gaps.uncoveredSpeechSec))s of own speech",
                        offset: fit.offsetSec, fit: fit, uncovered: gaps.uncoveredSpeechSec)
        }
        return make("companion", "companion mic side covers own speech", offset: fit.offsetSec, fit: fit, uncovered: gaps.uncoveredSpeechSec)
    }
}
