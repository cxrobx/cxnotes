import CXNotesKit
import Foundation

// Port of `services/companionTranscript.js` — reading Meeting Copilot's shared
// live transcript (`~/.meeting-shared`) and writing it in the same shapes the
// whisper + merger pipeline produces.
//
// Public surface:
//   CompanionSegment, CompanionProvider
//   CompanionTranscript(home:)                     — the shared dir is per home
//     .checkForProvider() -> CompanionProvider?
//   CompanionTranscript.readSharedTranscript(_:) -> [CompanionSegment]
//   CompanionTranscript.convertToCSV(_:sourceFilter:) / convertToMerged(_:)
//   CompanionTranscript.writeCompanionOutputs(_:outputDir:)
//   CompanionTranscript.entriesToCSV(_:) / shiftEntries(_:offsetSec:)

/// One line of `live-transcript.jsonl`: `{id, text, source, label, timestamp, duration, wordCount}`.
public struct CompanionSegment: Equatable, Sendable {
    public var id: String?
    public var text: String
    /// "meeting" or "mic".
    public var source: String
    public var label: String?
    /// Seconds since the companion's session start.
    public var timestamp: Double
    public var duration: Double?

    public init(id: String? = nil, text: String, source: String, label: String? = nil, timestamp: Double, duration: Double? = nil) {
        self.id = id; self.text = text; self.source = source; self.label = label
        self.timestamp = timestamp; self.duration = duration
    }

    /// `seg.duration || 10` — a missing or zero duration reads as ten seconds.
    public var effectiveDuration: Double {
        if let d = duration, d != 0, !d.isNaN { return d }
        return 10
    }

    public var endSec: Double { timestamp + effectiveDuration }
}

public struct CompanionProvider: Equatable, Sendable {
    public let app: String
    public let transcriptFile: String
    /// The companion clock's zero: its segment timestamps are seconds since
    /// this. Needed to put CXNotes' own mic track on the same clock.
    public let startedAt: String?
}

public struct CompanionTranscript: Sendable {
    public let sharedDir: String
    public var presenceFile: String { join(sharedDir, "active-session.json") }
    /// Is a PID alive? Injectable for tests.
    public var isAlive: @Sendable (Int32) -> Bool

    public init(home: String = NSHomeDirectory(), isAlive: @escaping @Sendable (Int32) -> Bool = { kill($0, 0) == 0 }) {
        self.sharedDir = join(home, ".meeting-shared")
        self.isAlive = isAlive
    }

    /// Is a transcript provider (Meeting Copilot) actively running? Reads the
    /// presence file and verifies the PID is alive.
    public func checkForProvider() -> CompanionProvider? {
        guard FS.exists(presenceFile) else { return nil }
        guard let presence = JSONFile.read(presenceFile), presence.objectValue != nil else {
            cxlog.warn("[Companion] Failed to check for provider: unreadable presence file")
            return nil
        }
        let pid = presence["pid"].doubleValue.map { Int32(truncatingIfNeeded: Int($0)) } ?? 0
        guard pid > 0, isAlive(pid) else {
            cxlog.info("[Companion] Stale presence — PID \(presence["pid"].doubleValue.map(jsNumber) ?? "undefined") is dead, ignoring")
            return nil
        }
        return CompanionProvider(app: presence["app"].stringValue ?? "",
                                 transcriptFile: presence["transcriptFile"].stringValue ?? "",
                                 startedAt: presence["startedAt"].stringValue.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Read the shared JSONL transcript. Malformed lines are skipped.
    public static func readSharedTranscript(_ jsonlPath: String) -> [CompanionSegment] {
        guard FS.exists(jsonlPath), let content = FS.readText(jsonlPath) else { return [] }
        var segments: [CompanionSegment] = []
        for line in content.components(separatedBy: "\n") where !line.jsTrim.isEmpty {
            guard let v = try? JSONValue.parse(line), v.objectValue != nil,
                  let ts = v["timestamp"].doubleValue else { continue }
            segments.append(CompanionSegment(id: v["id"].stringValue, text: v["text"].stringValue ?? "",
                                             source: v["source"].stringValue ?? "", label: v["label"].stringValue,
                                             timestamp: ts, duration: v["duration"].doubleValue))
        }
        return segments
    }

    static func csvQuote(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Whisper-style CSV (`start,end,text`, ms) for one source.
    public static func convertToCSV(_ segments: [CompanionSegment], sourceFilter: String) -> String {
        var lines = ["start,end,text"]
        for seg in segments where seg.source == sourceFilter {
            let startMs = jsRound(seg.timestamp * 1000)
            let endMs = jsRound(seg.endSec * 1000)
            lines.append("\(jsNumber(startMs)),\(jsNumber(endMs)),\(csvQuote(seg.text))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Seconds → `MM:SS` / `HH:MM:SS`.
    public static func formatTimestamp(_ seconds: Double) -> String {
        TranscriptMerger.formatTimestamp(seconds.rounded(.down) * 1000)
    }

    /// The merged-transcript shape `transcriptMerger` produces.
    public static func convertToMerged(_ segments: [CompanionSegment]) -> String {
        if segments.isEmpty { return "(No transcript entries found)\n" }
        let sorted = segments.enumerated().sorted { a, b in
            a.element.timestamp == b.element.timestamp ? a.offset < b.offset : a.element.timestamp < b.element.timestamp
        }.map(\.element)
        return sorted.map { seg in
            // Source-based names match transcriptMerger's output (CXNotes uses Me/Remote).
            let speaker = seg.source == "mic" ? "Me" : "Remote"
            return "[\(formatTimestamp(seg.timestamp)) - \(formatTimestamp(seg.endSec))] \(speaker): \(seg.text)"
        }.joined(separator: "\n") + "\n"
    }

    /// system_transcript.csv, mic_transcript.csv and merged_transcript.txt,
    /// exactly as the normal pipeline would produce them.
    public static func writeCompanionOutputs(_ segments: [CompanionSegment], outputDir: String) {
        FS.mkdirp(outputDir)
        FS.writeText(convertToCSV(segments, sourceFilter: "meeting"), to: join(outputDir, "system_transcript.csv"))
        FS.writeText(convertToCSV(segments, sourceFilter: "mic"), to: join(outputDir, "mic_transcript.csv"))
        FS.writeText(convertToMerged(segments), to: join(outputDir, "merged_transcript.txt"))
        cxlog.info("[Companion] Wrote companion outputs to \(outputDir) (\(segments.count) segments)")
    }

    /// Whisper-style CSV from `{start, end, text}` entries (ms).
    public static func entriesToCSV(_ entries: [TranscriptEntry]) -> String {
        var lines = ["start,end,text"]
        for e in entries {
            lines.append("\(jsNumber(jsRound(e.start))),\(jsNumber(jsRound(e.end))),\(csvQuote(e.text))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Move own-clock entries (ms into mic.wav) onto the companion clock:
    /// `companion = own + offsetSec`. Anything landing before the companion's
    /// zero is clamped to it rather than dropped.
    public static func shiftEntries(_ entries: [TranscriptEntry], offsetSec: Double) -> [TranscriptEntry] {
        let shift = offsetSec * 1000
        return entries.map { e in
            var o = e
            o.start = max(0, e.start + shift)
            o.end = max(0, e.end + shift)
            return o
        }
    }
}
