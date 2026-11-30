import CXNotesKit
import Foundation

// Port of `services/transcriptMerger.js`.
//
// Public surface:
//   TranscriptEntry                                  — one CSV line (ms)
//   TranscriptMerger.parseCsvTranscript(_:) throws   — whisper `start,end,"text"`
//   TranscriptMerger.formatTimestamp(_:)             — `MM:SS` / `HH:MM:SS`
//   TranscriptMerger.suppressMicBleed(_:micLabel:systemLabel:)
//   TranscriptMerger.mergeTranscripts(systemCsvPath:micCsvPath:outputPath:systemLabel:micLabel:suppressBleed:) throws

public struct TranscriptEntry: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String
    public var speaker: String?

    public init(start: Double, end: Double, text: String, speaker: String? = nil) {
        self.start = start; self.end = end; self.text = text; self.speaker = speaker
    }
}

public struct BleedResult: Sendable {
    public let entries: [TranscriptEntry]
    public let suppressed: Int
    public let strictMatches: Int
    public let micTotal: Int
    public let bleedRatio: Double
    public let relaxed: Bool
}

public enum TranscriptMerger {
    /* ── mic-bleed suppression ───────────────────────────────────────
     * An open speaker (or an AirPods mic sitting next to one) puts the REMOTE
     * side's audio into the mic track too, so whisper transcribes the same words
     * twice and the merge emits every line under both labels. That is not a
     * cosmetic duplicate: the summariser reads it as the user having SAID the
     * remote side's words, which is why a bled session files with no
     * commitments attributed to them. Seen end-to-end on 2026-08-20.
     *
     * The mic copy is the spurious one: system audio is captured ahead of the
     * output device and never contains the user's own voice
     * (`excludesCurrentProcessAudio`), so an overlapping near-identical pair can
     * only be the mic hearing the room.
     */

    /// Interval slop when pairing a mic entry against a system entry, in ms.
    public static let bleedTimeToleranceMs: Double = 1500
    /// Dice coefficient above which two utterances are "the same words".
    public static let bleedSimilarityThreshold = 0.75
    /// Below this many tokens, fuzzy matching is unsafe — require exact equality.
    public static let bleedShortUtteranceTokens = 4
    /// Fraction of the mic track that must match strictly before the relaxed
    /// pass may run. A clean session sits near zero; the bled 2026-08-20 seminar
    /// sat at 0.78, so the margin either side is wide.
    public static let bleedSessionThreshold = 0.3
    /// Containment above which a mic fragment is the system track, once bled.
    public static let bleedContainmentThreshold = 0.8
    /// Half-width of the neighbourhood used to decide "the bleed is dense here".
    public static let bleedRegionWindowMs: Double = 30_000
    /// Strict matches needed inside that neighbourhood to call it a bleed region.
    public static let bleedRegionMinMatches = 2

    // MARK: CSV

    /// Parse a whisper.cpp CSV transcript: `start,end,text`, times in ms.
    public static func parseCsvTranscript(_ csvPath: String) throws -> [TranscriptEntry] {
        guard FS.exists(csvPath), let content = FS.readText(csvPath) else {
            throw CXNotesError("CSV transcript not found: \(csvPath)")
        }
        return parseCsvText(content)
    }

    static func parseCsvText(_ content: String) -> [TranscriptEntry] {
        let lines = content.components(separatedBy: "\n").filter { !$0.jsTrim.isEmpty }
        var entries: [TranscriptEntry] = []
        for (i, raw) in lines.enumerated() {
            let line = raw.jsTrim
            // Skip header row
            if i == 0 && (line.lowercased().hasPrefix("start") || line.lowercased().hasPrefix("\"start")) { continue }
            if line.isEmpty { continue }

            // Split on the first two commas, then strip surrounding quotes from text.
            let ns = line as NSString
            let firstComma = ns.range(of: ",").location
            guard firstComma != NSNotFound else { continue }
            let secondComma = ns.range(of: ",", range: NSRange(location: firstComma + 1, length: ns.length - firstComma - 1)).location
            guard secondComma != NSNotFound else { continue }

            let startStr = line.jsSlice(0, firstComma).jsTrim
            let endStr = line.jsSlice(firstComma + 1, secondComma).jsTrim
            var text = line.jsSlice(secondComma + 1).jsTrim

            guard let start = jsParseInt(startStr), let end = jsParseInt(endStr) else { continue }

            if text.hasPrefix("\"") && text.hasSuffix("\"") && text.jsLength >= 1 {
                text = text.jsSlice(1, -1)
            }
            text = text.jsTrim
            if !text.isEmpty { entries.append(TranscriptEntry(start: start, end: end, text: text)) }
        }
        return entries
    }

    /// `parseInt(s, 10)`: leading sign + digits, anything after ignored.
    static func jsParseInt(_ s: String) -> Double? {
        guard let m = RX.match(#"^\s*([+-]?\d+)"#, s), let digits = m[1], let v = Double(digits) else { return nil }
        return v
    }

    /// Milliseconds → `MM:SS`, growing an hours field.
    public static func formatTimestamp(_ ms: Double) -> String {
        let totalSeconds = Int((ms / 1000).rounded(.down))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 { return "\(pad2(hours)):\(pad2(minutes)):\(pad2(seconds))" }
        return "\(pad2(minutes)):\(pad2(seconds))"
    }

    // MARK: Bleed

    /// Lowercase, punctuation stripped, whitespace collapsed. Whisper transcribes
    /// the two tracks independently, so the same speech lands with different
    /// filler and punctuation on each.
    public static func tokeniseForBleed(_ text: String?) -> [String] {
        RX.split(RX.replaceAll((text ?? "").lowercased(), #"[^a-z0-9\s']"#, " "), #"\s+"#).filter { !$0.isEmpty }
    }

    /// Dice coefficient over the two token SETS: 2|A∩B| / (|A|+|B|).
    public static func tokenSimilarity(_ a: [String], _ b: [String]) -> Double {
        if a.isEmpty || b.isEmpty { return 0 }
        let setA = Set(a), setB = Set(b)
        let shared = setA.filter { setB.contains($0) }.count
        return Double(2 * shared) / Double(setA.count + setB.count)
    }

    static func intervalsNear(_ a: TranscriptEntry, _ b: TranscriptEntry, _ toleranceMs: Double) -> Bool {
        a.start - toleranceMs <= b.end && b.start - toleranceMs <= a.end
    }

    /// Short utterances ("Yes.", "Okay") match each other far too easily, and two
    /// people genuinely saying "yes" at once is ordinary — so anything under
    /// `bleedShortUtteranceTokens` must match exactly, not merely closely.
    static func isSameUtterance(_ micTokens: [String], _ systemTokens: [String]) -> Bool {
        let shortest = min(micTokens.count, systemTokens.count)
        if shortest < bleedShortUtteranceTokens {
            return micTokens.joined(separator: " ") == systemTokens.joined(separator: " ")
        }
        return tokenSimilarity(micTokens, systemTokens) >= bleedSimilarityThreshold
    }

    /// Fraction of the mic entry's vocabulary that also appears in the system
    /// audio playing at the same moment. Deliberately ASYMMETRIC: a bled mic line
    /// is routinely a fragment of a longer system line, which symmetric
    /// similarity scores at 0.67 and lets through; containment scores it 1.0.
    static func tokenContainment(_ micTokens: [String], _ windowTokens: Set<String>) -> Double {
        if micTokens.isEmpty || windowTokens.isEmpty { return 0 }
        let unique = Set(micTokens)
        let shared = unique.filter { windowTokens.contains($0) }.count
        return Double(shared) / Double(unique.count)
    }

    /// Index of system entries, queried by the mic interval they overlap.
    final class SystemWindowLookup {
        let systemEntries: [TranscriptEntry]
        let tokenSets: [[String]]
        var cursor = 0

        init(_ systemEntries: [TranscriptEntry]) {
            self.systemEntries = systemEntries
            self.tokenSets = systemEntries.map { TranscriptMerger.tokeniseForBleed($0.text) }
        }

        func windowFor(_ micEntry: TranscriptEntry) -> (tokenSets: [[String]], windowTokens: Set<String>) {
            let tol = TranscriptMerger.bleedTimeToleranceMs
            while cursor < systemEntries.count && systemEntries[cursor].end < micEntry.start - tol { cursor += 1 }
            var sets: [[String]] = []
            var windowTokens = Set<String>()
            var i = cursor
            while i < systemEntries.count {
                let candidate = systemEntries[i]
                if candidate.start - tol > micEntry.end { break }
                if TranscriptMerger.intervalsNear(micEntry, candidate, tol) {
                    sets.append(tokenSets[i])
                    windowTokens.formUnion(tokenSets[i])
                }
                i += 1
            }
            return (sets, windowTokens)
        }
    }

    /// Is this moment inside a stretch where the mic is demonstrably echoing the
    /// room? Built from the STRICT pass's own matches, so it is evidence rather
    /// than assumption. On 2026-08-20 the mic carried a genuine second meeting:
    /// real speech overlapping the seminar but with no strict matches near it.
    /// That gap is the signal that protects it.
    static func insideBleedRegion(_ matched: [TranscriptEntry], _ entry: TranscriptEntry) -> Bool {
        var nearby = 0
        for item in matched {
            if item.end < entry.start - bleedRegionWindowMs { continue }
            if item.start > entry.end + bleedRegionWindowMs { break }
            nearby += 1
            if nearby >= bleedRegionMinMatches { return true }
        }
        return false
    }

    /// Drop mic entries that are the system track bleeding into the microphone.
    ///
    /// Two passes, because the safe rule and the effective rule are different:
    /// 1. STRICT — pair a mic entry against one overlapping system entry and
    ///    require near-identical wording. Safe on every session.
    /// 2. RELAXED — only if the strict pass proved the track is compromised
    ///    (`bleedSessionThreshold` of the mic track matched), fall back to
    ///    containment against everything the system played at that moment.
    /// Gating pass 2 on pass 1's own verdict is what keeps a CLEAN session safe.
    /// The system track is never dropped.
    public static func suppressMicBleed(_ entries: [TranscriptEntry], micLabel: String, systemLabel: String) -> BleedResult {
        let idle = BleedResult(entries: entries, suppressed: 0, strictMatches: 0, micTotal: 0, bleedRatio: 0, relaxed: false)
        if micLabel == systemLabel { return idle }

        let systemEntries = entries.filter { $0.speaker == systemLabel }
        let micIndices = entries.indices.filter { entries[$0].speaker == micLabel }
        if systemEntries.isEmpty || micIndices.isEmpty {
            return BleedResult(entries: entries, suppressed: 0, strictMatches: 0, micTotal: micIndices.count, bleedRatio: 0, relaxed: false)
        }

        // Pass 1 — strict pairing. Identity is the entry's index (JS used object identity).
        let strictWindow = SystemWindowLookup(systemEntries)
        var bled = Set<Int>()
        for idx in micIndices {
            let entry = entries[idx]
            let window = strictWindow.windowFor(entry)
            let micTokens = tokeniseForBleed(entry.text)
            if window.tokenSets.contains(where: { isSameUtterance(micTokens, $0) }) { bled.insert(idx) }
        }

        let strictMatches = bled.count
        let bleedRatio = Double(strictMatches) / Double(micIndices.count)
        let relaxed = bleedRatio >= bleedSessionThreshold

        // Pass 2 — only once the track is known to be compromised.
        if relaxed {
            let matched = micIndices.filter { bled.contains($0) }.map { entries[$0] }
            let relaxedWindow = SystemWindowLookup(systemEntries)
            for idx in micIndices {
                let entry = entries[idx]
                if bled.contains(idx) {
                    _ = relaxedWindow.windowFor(entry) // keep the cursor advancing in lockstep
                    continue
                }
                let window = relaxedWindow.windowFor(entry)
                let micTokens = tokeniseForBleed(entry.text)
                if micTokens.isEmpty { continue }

                if tokenContainment(micTokens, window.windowTokens) >= bleedContainmentThreshold {
                    bled.insert(idx)
                    continue
                }
                // A fragment this small carries no evidence of its own. Inside a
                // dense bleed region the surrounding evidence decides it; in a gap
                // (a genuine second conversation) nothing here fires.
                if micTokens.count < bleedShortUtteranceTokens && insideBleedRegion(matched, entry) {
                    bled.insert(idx)
                }
            }
        }

        return BleedResult(
            entries: entries.indices.filter { !bled.contains($0) }.map { entries[$0] },
            suppressed: bled.count, strictMatches: strictMatches, micTotal: micIndices.count,
            bleedRatio: bleedRatio, relaxed: relaxed)
    }

    // MARK: Merge

    /// Merge two speaker transcripts into one speaker-labelled transcript.
    /// Throws when both tracks are empty, so callers never feed a placeholder
    /// to the LLM.
    @discardableResult
    public static func mergeTranscripts(systemCsvPath: String?, micCsvPath: String?, outputPath: String,
                                        systemLabel: String = "Remote", micLabel: String = "Me",
                                        suppressBleed: Bool = true) throws -> String {
        var entries: [TranscriptEntry] = []
        if let systemCsvPath, FS.exists(systemCsvPath) {
            for var e in try parseCsvTranscript(systemCsvPath) { e.speaker = systemLabel; entries.append(e) }
        }
        if let micCsvPath, FS.exists(micCsvPath) {
            for var e in try parseCsvTranscript(micCsvPath) { e.speaker = micLabel; entries.append(e) }
        }
        if entries.isEmpty {
            throw CXNotesError("Transcript merge produced no entries — both tracks were empty or unparseable")
        }

        // Sort by start (stable, as Array.prototype.sort is).
        entries = entries.enumerated().sorted { a, b in
            a.element.start == b.element.start ? a.offset < b.offset : a.element.start < b.element.start
        }.map(\.element)

        var merged = entries
        if suppressBleed {
            let result = suppressMicBleed(entries, micLabel: micLabel, systemLabel: systemLabel)
            merged = result.entries
            if result.suppressed > 0 {
                let mode = result.relaxed ? "compromised track" : "isolated matches"
                cxlog.info("Mic bleed suppressed (\(mode)): \(result.suppressed) of \(result.micTotal) "
                    + "\"\(micLabel)\" entries were the \"\(systemLabel)\" track heard on the mic "
                    + "(strict pass matched \(jsToFixed(result.bleedRatio * 100, 0))%)")
            }
        }

        let output = merged.map {
            "[\(formatTimestamp($0.start)) - \(formatTimestamp($0.end))] \($0.speaker ?? ""): \($0.text)"
        }.joined(separator: "\n") + "\n"
        guard FS.writeText(output, to: outputPath) else {
            throw CXNotesError("Could not write merged transcript: \(outputPath)")
        }
        cxlog.info("Merged transcript written: \(outputPath) (\(merged.count) entries)")
        return outputPath
    }
}
