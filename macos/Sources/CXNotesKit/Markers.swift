import Foundation

/// Live meeting markers (invariant #16) — port of `services/markers.js`.
/// Written to `<sessionDir>/markers.json` the moment they are dropped, and read
/// back FROM DISK at process time so a crash keeps them and a reprocess picks
/// them up. An empty list renders an empty prompt block, keeping marker-free
/// prompts byte-identical.
public struct Marker: Equatable, Sendable {
    public var atMs: Double
    public var at: String?
    public var offset: String
    public var label: String

    public init(atMs: Double, at: String?, offset: String, label: String) {
        self.atMs = atMs; self.at = at; self.offset = offset; self.label = label
    }

    public var json: JSONValue {
        ["atMs": .number(atMs), "at": at.map(JSONValue.string) ?? .null, "offset": .string(offset), "label": .string(label)]
    }
}

public enum Markers {
    public static let filename = "markers.json"
    public static let defaultLabel = "Marker"
    public static let maxLabelLength = 120

    public static func formatOffset(_ ms: Double) -> String {
        let total = ms.isFinite && ms > 0 ? Int(floor(ms / 1000)) : 0
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        let pad = { (n: Int) in String(format: "%02d", n) }
        return h > 0 ? "\(h):\(pad(m)):\(pad(s))" : "\(pad(m)):\(pad(s))"
    }

    public static func normaliseLabel(_ label: String?) -> String {
        guard let label else { return defaultLabel }
        let collapsed = label.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if collapsed.isEmpty { return defaultLabel }
        if collapsed.count > maxLabelLength {
            let cut = String(collapsed.prefix(maxLabelLength - 1))
            return cut.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) + "…"
        }
        return collapsed
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func isoString(_ date: Date) -> String { iso.string(from: date) }

    /// - Parameters: startTime / now in epoch milliseconds.
    public static func create(_ label: String?, startTime: Double?, now: Double = Date().timeIntervalSince1970 * 1000) -> Marker {
        let base = (startTime?.isFinite == true) ? startTime! : now
        let atMs = max(0, now - base)
        return Marker(atMs: atMs, at: isoString(Date(timeIntervalSince1970: now / 1000)), offset: formatOffset(atMs),
                      label: normaliseLabel(label))
    }

    public static func add(_ markers: [Marker], _ marker: Marker) -> [Marker] {
        (markers + [marker]).enumerated().sorted { a, b in
            a.element.atMs == b.element.atMs ? a.offset < b.offset : a.element.atMs < b.element.atMs
        }.map(\.element)
    }

    public static func parse(_ raw: String) -> [Marker] {
        guard let parsed = try? JSONValue.parse(raw) else { return [] }
        let list = parsed.arrayValue ?? parsed["markers"].arrayValue
        guard let list else { return [] }
        return list.filter { $0.objectValue != nil }.map { m in
            let a = m["atMs"].doubleValue ?? 0
            let atMs = a.isFinite && a > 0 ? a : 0
            return Marker(atMs: atMs, at: m["at"].stringValue, offset: m["offset"].stringValue ?? formatOffset(atMs),
                          label: normaliseLabel(m["label"].stringValue))
        }.enumerated().sorted { a, b in
            a.element.atMs == b.element.atMs ? a.offset < b.offset : a.element.atMs < b.element.atMs
        }.map(\.element)
    }

    public static func path(_ sessionDir: String) -> String { join(sessionDir, filename) }

    @discardableResult
    public static func write(_ sessionDir: String?, _ markers: [Marker]) -> Bool {
        guard let sessionDir, !sessionDir.isEmpty else { return false }
        return JSONFile.write(.array(markers.map(\.json)), to: path(sessionDir))
    }

    public static func read(_ sessionDir: String?) -> [Marker] {
        guard let sessionDir, !sessionDir.isEmpty, let raw = FS.readText(path(sessionDir)) else { return [] }
        return parse(raw)
    }

    public static func renderBlock(_ markers: [Marker], speakerLabel: String = "the user") -> String {
        guard !markers.isEmpty else { return "" }
        let lines = markers.map { "- \($0.offset.isEmpty ? formatOffset($0.atMs) : $0.offset) — \(normaliseLabel($0.label))" }
            .joined(separator: "\n")
        return "\n\nLive markers dropped by \"\(speakerLabel)\" while the meeting was happening (offsets from the recording start):\n\(lines)\n\n"
            + "Each marker flags a moment the user judged important in real time. Make sure the transcript around every marker is reflected in the notes, and add a \"## Flagged Moments\" section listing each marker with what was actually said there. Do not invent content for a marker the transcript does not support — say the transcript is unclear instead.\n"
    }

    public static func renderMarkdown(_ markers: [Marker]) -> String {
        markers.map { "- **\($0.offset.isEmpty ? formatOffset($0.atMs) : $0.offset)** — \(normaliseLabel($0.label))" }
            .joined(separator: "\n")
    }
}
