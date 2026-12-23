import Foundation

// Internal helpers that let the port keep the JavaScript's exact semantics:
// regular expressions (the patterns are copied verbatim from the JS), UTF-16
// string lengths (JS `.length` and `.slice` count UTF-16 units, and the 40-char
// filename budget is measured that way), JS date parsing (an ISO string with no
// zone is LOCAL time, a bare date is UTC), `Math.round`, and JS number
// printing (`30`, not `30.0`). Nothing here is public.

enum RX {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: NSRegularExpression] = [:]

    static func re(_ pattern: String, ci: Bool = false) -> NSRegularExpression {
        let key = (ci ? "i:" : "s:") + pattern
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[key] { return hit }
        // A pattern here is a literal from the source; a bad one is a programming error.
        let compiled = try! NSRegularExpression(pattern: pattern, options: ci ? [.caseInsensitive] : [])
        cache[key] = compiled
        return compiled
    }

    static func range(_ s: String) -> NSRange { NSRange(location: 0, length: (s as NSString).length) }

    /// `pattern.test(s)`.
    static func test(_ pattern: String, _ s: String, ci: Bool = false) -> Bool {
        re(pattern, ci: ci).firstMatch(in: s, range: range(s)) != nil
    }

    /// `s.match(pattern)` (non-global): the whole match and its groups, nil when no match.
    static func match(_ pattern: String, _ s: String, ci: Bool = false) -> [String?]? {
        guard let m = re(pattern, ci: ci).firstMatch(in: s, range: range(s)) else { return nil }
        let ns = s as NSString
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }

    /// The NSRange of the first match.
    static func firstRange(_ pattern: String, _ s: String, ci: Bool = false) -> NSRange? {
        re(pattern, ci: ci).firstMatch(in: s, range: range(s))?.range
    }

    /// Every match's groups (`matchAll`).
    static func matchAll(_ pattern: String, _ s: String, ci: Bool = false) -> [[String?]] {
        let ns = s as NSString
        return re(pattern, ci: ci).matches(in: s, range: range(s)).map { m in
            (0..<m.numberOfRanges).map { i in
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
        }
    }

    /// `s.replace(/pattern/g, template)` — `$1` templates as in JS.
    static func replaceAll(_ s: String, _ pattern: String, _ template: String, ci: Bool = false) -> String {
        re(pattern, ci: ci).stringByReplacingMatches(in: s, range: range(s), withTemplate: template)
    }

    /// `s.replace(/pattern/, template)` — the first match only.
    static func replaceFirst(_ s: String, _ pattern: String, _ template: String, ci: Bool = false) -> String {
        let regex = re(pattern, ci: ci)
        guard let m = regex.firstMatch(in: s, range: range(s)) else { return s }
        let replacement = regex.replacementString(for: m, in: s, offset: 0, template: template)
        return (s as NSString).replacingCharacters(in: m.range, with: replacement)
    }

    /// `s.split(/pattern/)` — keeps empty pieces, like JS (no capture groups).
    static func split(_ s: String, _ pattern: String, ci: Bool = false) -> [String] {
        let ns = s as NSString
        var out: [String] = []
        var cursor = 0
        for m in re(pattern, ci: ci).matches(in: s, range: range(s)) {
            if m.range.length == 0 { continue }
            out.append(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
            cursor = m.range.location + m.range.length
        }
        out.append(ns.substring(from: cursor))
        return out
    }
}

extension String {
    /// JS `.length` (UTF-16 units).
    var jsLength: Int { (self as NSString).length }

    /// JS `.slice(start, end)` over UTF-16 units, with negative indices.
    func jsSlice(_ start: Int, _ end: Int? = nil) -> String {
        let n = jsLength
        func clamp(_ i: Int) -> Int { i < 0 ? max(0, n + i) : min(i, n) }
        let a = clamp(start)
        let b = clamp(end ?? n)
        guard b > a else { return "" }
        return (self as NSString).substring(with: NSRange(location: a, length: b - a))
    }

    /// JS `.trim()`.
    var jsTrim: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    /// JS `.trimEnd()`.
    var jsTrimEnd: String { RX.replaceAll(self, #"\s+$"#, "") }
}

/// `Math.round`.
func jsRound(_ x: Double) -> Double { (x + 0.5).rounded(.down) }

/// `String(number)` for a JS number: integers print without a decimal point.
func jsNumber(_ x: Double) -> String {
    if x.isNaN { return "NaN" }
    if x.isInfinite { return x > 0 ? "Infinity" : "-Infinity" }
    if x == x.rounded(), abs(x) < 1e21 {
        return x == 0 ? "0" : String(Int64(x))
    }
    return "\(x)"
}

/// `number.toFixed(digits)`.
func jsToFixed(_ x: Double, _ digits: Int) -> String {
    String(format: "%.\(digits)f", x)
}

/// `Date.parse`/`new Date(string)` for the ISO shapes this code meets.
///
/// V8's rules, which the old code relied on: a date-time WITHOUT a zone is
/// local time; a bare date is UTC; `Z` or `±HH:MM` is that zone.
func jsParseDate(_ value: String?) -> Date? {
    guard let value = value?.jsTrim, !value.isEmpty else { return nil }
    let pattern = #"^([+-]?\d{4,6})-(\d{2})(?:-(\d{2}))?(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:[.,](\d{1,9}))?)?)?\s*(Z|z|[+-]\d{2}(?::?\d{2})?)?$"#
    guard let m = RX.match(pattern, value) else { return nil }
    guard let year = Int(m[1] ?? ""), let month = Int(m[2] ?? "") else { return nil }
    let day = Int(m[3] ?? "1") ?? 1
    let hasTime = m[4] != nil
    let hour = Int(m[4] ?? "0") ?? 0
    let minute = Int(m[5] ?? "0") ?? 0
    let second = Int(m[6] ?? "0") ?? 0
    var nanos = 0
    if let frac = m[7] {
        let padded = (frac + "000000000").prefix(9)
        nanos = Int(padded) ?? 0
        // JS keeps milliseconds only.
        nanos = (nanos / 1_000_000) * 1_000_000
    }
    guard (1...12).contains(month), (1...31).contains(day), hour <= 24, minute <= 59, second <= 59 else { return nil }

    var tz: TimeZone
    if let zone = m[8] {
        if zone == "Z" || zone == "z" { tz = TimeZone(identifier: "UTC")! }
        else {
            let sign = zone.hasPrefix("-") ? -1 : 1
            let digits = zone.dropFirst().replacingOccurrences(of: ":", with: "")
            let hh = Int(digits.prefix(2)) ?? 0
            let mm = digits.count >= 4 ? Int(digits.dropFirst(2).prefix(2)) ?? 0 : 0
            tz = TimeZone(secondsFromGMT: sign * (hh * 3600 + mm * 60)) ?? TimeZone(identifier: "UTC")!
        }
    } else {
        tz = hasTime ? TimeZone.current : TimeZone(identifier: "UTC")!
    }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = tz
    var comps = DateComponents()
    comps.year = year; comps.month = month; comps.day = day
    comps.hour = hour; comps.minute = minute; comps.second = second; comps.nanosecond = nanos
    guard let date = cal.date(from: comps) else { return nil }
    // Reject roll-over (Feb 30 → Mar 2) the way an ISO parser does.
    let back = cal.dateComponents([.year, .month, .day], from: date)
    if back.day != day || back.month != month { return hour == 24 ? date : nil }
    return date
}

/// `date.toISOString()`.
func jsISOString(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: date)
}

/// Local calendar components, as `getFullYear()`/`getMonth()`… read them.
func localComponents(_ date: Date) -> DateComponents {
    Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
}

func pad2(_ n: Int) -> String { n < 10 && n >= 0 ? "0\(n)" : String(n) }
