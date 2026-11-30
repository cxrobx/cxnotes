import Foundation
import CXNotesKit

// Small JavaScript-semantics helpers the ports lean on, so each function can
// be ported line for line: `Date.parse` / `toISOString`, `Number(x)`,
// `parseFloat`, `String(x)`, and a regex wrapper. Internal to the target
// except where the app shell genuinely needs one (ISO formatting).

// MARK: - Dates

public enum JSDate {
    /// `new Date(ms).toISOString()` — UTC, millisecond precision, trailing `Z`.
    public static func isoString(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }

    public static func isoString(ms: Double) -> String {
        isoString(Date(timeIntervalSince1970: ms / 1000))
    }

    nonisolated(unsafe) private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private static let isoRe = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?)?\s*(Z|[+-]\d{2}:?\d{2})?$"#,
        options: [.caseInsensitive])

    /// `Date.parse(s)` for the ISO-8601 shapes calendars produce. Mirrors the
    /// ECMAScript rules that matter here: a bare date is UTC midnight, a
    /// date-time with no offset is LOCAL wall time, `Z`/`±HH:MM` is absolute.
    /// Anything else is nil (`NaN`).
    public static func parse(_ value: String?, timeZone: TimeZone = .current) -> Date? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let ns = raw as NSString
        guard let m = isoRe.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func group(_ i: Int) -> String? {
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        guard let y = Int(group(1)!), let mo = Int(group(2)!), let d = Int(group(3)!) else { return nil }
        let hasTime = group(4) != nil
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = d
        comps.hour = Int(group(4) ?? "0"); comps.minute = Int(group(5) ?? "0"); comps.second = Int(group(6) ?? "0")
        guard (1...12).contains(mo), (1...31).contains(d), (comps.hour ?? 0) <= 24, (comps.minute ?? 0) < 60,
              (comps.second ?? 0) < 60 else { return nil }
        var fraction = 0.0
        if let f = group(7) { fraction = Double("0." + f) ?? 0 }

        var tz: TimeZone
        if let offset = group(8) {
            if offset.uppercased() == "Z" { tz = TimeZone(identifier: "UTC")! }
            else {
                let sign = offset.hasPrefix("-") ? -1 : 1
                let digits = offset.dropFirst().replacingOccurrences(of: ":", with: "")
                let hh = Int(digits.prefix(2)) ?? 0, mm = Int(digits.suffix(2)) ?? 0
                tz = TimeZone(secondsFromGMT: sign * (hh * 3600 + mm * 60)) ?? TimeZone(identifier: "UTC")!
            }
        } else {
            // ECMAScript: date-only forms are UTC, date-time forms are local.
            tz = hasTime ? timeZone : TimeZone(identifier: "UTC")!
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        guard let base = cal.date(from: comps) else { return nil }
        // Reject impossible dates (2026-02-31) rather than rolling them over.
        let check = cal.dateComponents([.year, .month, .day], from: base)
        if check.year != y || check.month != mo || check.day != d, comps.hour != 24 { return nil }
        return base.addingTimeInterval(fraction)
    }

    public static func parseMs(_ value: String?) -> Double? {
        parse(value).map { $0.timeIntervalSince1970 * 1000 }
    }
}

func nowMs(_ date: Date = Date()) -> Double { date.timeIntervalSince1970 * 1000 }

// MARK: - Numbers and strings

/// `Number(x)` for JSON values (NaN when unusable).
func jsNumber(_ value: JSONValue?) -> Double {
    guard let value else { return .nan }
    switch value {
    case .null: return 0
    case .bool(let b): return b ? 1 : 0
    case .number(let n): return n
    case .string(let s):
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return 0 }
        if t == "Infinity" || t == "+Infinity" { return .infinity }
        if t == "-Infinity" { return -.infinity }
        if t.lowercased() == "nan" || t.lowercased().contains("inf") { return .nan }
        return Double(t) ?? .nan
    case .array(let a):
        if a.isEmpty { return 0 }
        if a.count == 1 { return jsNumber(a[0]) }
        return .nan
    case .object: return .nan
    }
}

/// `Number.parseFloat(s)`: the longest leading decimal number, else NaN.
func jsParseFloat(_ s: String) -> Double {
    let t = s.drop { $0.isWhitespace }
    let re = try! NSRegularExpression(pattern: #"^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?"#)
    let str = String(t)
    let ns = str as NSString
    if let m = re.firstMatch(in: str, range: NSRange(location: 0, length: ns.length)) {
        return Double(ns.substring(with: m.range)) ?? .nan
    }
    if str.hasPrefix("Infinity") || str.hasPrefix("+Infinity") { return .infinity }
    if str.hasPrefix("-Infinity") { return -.infinity }
    return .nan
}

/// `String(n)` for a finite number: integral values print without a decimal.
func jsNumberString(_ n: Double) -> String {
    if n.isFinite, n.rounded() == n, abs(n) < 1e15 { return String(Int(n)) }
    return String(n)
}

/// `String(x || '')`.
func jsString(_ value: JSONValue) -> String {
    switch value {
    case .string(let s): return s
    case .number(let n): return n == 0 ? "" : jsNumberString(n)
    case .bool(let b): return b ? "true" : ""
    default: return ""
    }
}

// MARK: - Regex

/// A compiled pattern with the three operations the JS uses (`test`,
/// `replace(/g)`, `exec`). Patterns are literals in this target, so a compile
/// failure is a programming error.
struct JSRegex {
    let re: NSRegularExpression

    init(_ pattern: String, _ options: NSRegularExpression.Options = []) {
        re = try! NSRegularExpression(pattern: pattern, options: options)
    }

    func test(_ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// Replace every match (JS `/g`). The template uses `$1` group syntax.
    func replaceAll(_ s: String, with template: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length),
                                    withTemplate: template)
    }

    /// Replace the first match only (a JS regex without `/g`).
    func replaceFirst(_ s: String, with template: String) -> String {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return s }
        let replacement = re.replacementString(for: m, in: s, offset: 0, template: template)
        return ns.replacingCharacters(in: m.range, with: replacement)
    }

    /// Capture groups of the first match (index 0 = whole match); nil groups are nil.
    func exec(_ s: String) -> [String?]? {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }

    func matches(_ s: String) -> [String] {
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// `str.split(regex)`.
    func split(_ s: String) -> [String] {
        let ns = s as NSString
        var out: [String] = []
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out.append(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            last = m.range.location + m.range.length
        }
        out.append(ns.substring(from: last))
        return out
    }

    static func escape(_ s: String) -> String { NSRegularExpression.escapedPattern(for: s) }
}

// MARK: - Racing a timeout

/// Resolve `operation` against a timeout; the loser is swallowed (nil), so a
/// hung call can never block or throw into the caller. Unlike a task group,
/// this returns at the deadline even if the operation ignores cancellation.
func raceWithTimeout<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async -> T?) async -> T? {
    let gate = OnceGate<T?>()
    return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
        gate.install(cont)
        let work = Task { gate.resolve(await operation()) }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            if gate.resolve(nil) { work.cancel() }
        }
    }
}

final class OnceGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Never>?
    private var pending: T?
    private var done = false

    func install(_ c: CheckedContinuation<T, Never>) {
        lock.lock()
        if done, let p = pending {
            lock.unlock(); c.resume(returning: p); return
        }
        cont = c
        lock.unlock()
    }

    /// True if this call won.
    @discardableResult
    func resolve(_ value: T) -> Bool {
        lock.lock()
        if done { lock.unlock(); return false }
        done = true
        if let c = cont {
            cont = nil
            lock.unlock()
            c.resume(returning: value)
        } else {
            pending = value
            lock.unlock()
        }
        return true
    }
}

// MARK: - Settings access

/// The slice of electron-store the calendar layer reads and writes. The Kit
/// `SettingsStore` conforms; tests use `InMemorySettings`.
public protocol SettingsAccess: AnyObject, Sendable {
    func get(_ key: String) -> JSONValue
    /// False when the value did not reach storage.
    @discardableResult
    func set(_ key: String, _ value: JSONValue) -> Bool
}

extension SettingsStore: SettingsAccess {}

/// A dictionary-backed store (tests, scripts). `get` returns `.null` for an
/// absent key, like `store.get` with no default.
public final class InMemorySettings: SettingsAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: JSONValue]
    public init(_ values: [String: JSONValue] = [:]) { self.values = values }
    public func get(_ key: String) -> JSONValue { lock.lock(); defer { lock.unlock() }; return values[key] ?? .null }
    @discardableResult
    public func set(_ key: String, _ value: JSONValue) -> Bool { lock.lock(); values[key] = value; lock.unlock(); return true }
    public func remove(_ key: String) { lock.lock(); values.removeValue(forKey: key); lock.unlock() }
    public func has(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return values[key] != nil }
}

// MARK: - Repeating timers

public protocol Cancellable: AnyObject { func cancel() }

/// The `setInterval` seam: production uses DispatchQueue timers, tests a
/// manual scheduler they tick by hand.
public protocol RepeatingScheduler: Sendable {
    func scheduleRepeating(every interval: TimeInterval, _ block: @escaping @Sendable () -> Void) -> Cancellable
}

public final class DispatchRepeatingScheduler: RepeatingScheduler, @unchecked Sendable {
    public let queue: DispatchQueue
    public init(queue: DispatchQueue = DispatchQueue(label: "cxnotes.filing.timer")) { self.queue = queue }

    final class Handle: Cancellable {
        let timer: DispatchSourceTimer
        init(_ t: DispatchSourceTimer) { timer = t }
        func cancel() { timer.cancel() }
    }

    public func scheduleRepeating(every interval: TimeInterval, _ block: @escaping @Sendable () -> Void) -> Cancellable {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
        t.setEventHandler(handler: block)
        t.resume()
        return Handle(t)
    }
}

extension NSLock {
    /// Scoped locking that is legal from async contexts (a plain `lock()` is not).
    @discardableResult
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }
        return try body()
    }
}
