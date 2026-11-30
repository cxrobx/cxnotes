import Foundation

/// A JSON document as plain data.
///
/// The session manifest, the settings file and the handoff records are all
/// shared with other processes (the Node MCP server, the Watch receiver, older
/// sessions written by the Electron app), so they are read and written as
/// loosely-typed JSON rather than forced through a `Codable` struct that would
/// drop every key it does not know about. Unknown keys must round-trip.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    // MARK: Accessors

    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var doubleValue: Double? { if case .number(let n) = self { return n }; return nil }
    public var intValue: Int? {
        guard case .number(let n) = self, n.isFinite, n.rounded() == n, abs(n) < 9.0e15 else { return nil }
        return Int(n)
    }
    public var arrayValue: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    public var isNull: Bool { if case .null = self { return true }; return false }

    /// Object member lookup; `.null`-safe chaining (`manifest["tracks"]["system"]`).
    public subscript(key: String) -> JSONValue {
        get { objectValue?[key] ?? .null }
        set {
            var o = objectValue ?? [:]
            o[key] = newValue
            self = .object(o)
        }
    }

    public subscript(index: Int) -> JSONValue {
        guard let a = arrayValue, index >= 0, index < a.count else { return .null }
        return a[index]
    }

    /// A string array, dropping non-strings (the shape most list settings take).
    public var stringArray: [String] { (arrayValue ?? []).compactMap { $0.stringValue } }

    /// JavaScript-style truthiness, for porting `if (x)` faithfully.
    public var truthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .number(let n): return n != 0 && !n.isNaN
        case .string(let s): return !s.isEmpty
        case .array, .object: return true
        }
    }

    // MARK: Bridging

    /// Convert from the `Any` graph `JSONSerialization` produces.
    public init(any value: Any?) {
        guard let value else { self = .null; return }
        switch value {
        case is NSNull: self = .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map { JSONValue(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { JSONValue(any: $0) })
        case let b as Bool: self = .bool(b)
        case let i as Int: self = .number(Double(i))
        case let d as Double: self = .number(d)
        case let v as JSONValue: self = v
        default: self = .string(String(describing: value))
        }
    }

    /// The `Any` graph `JSONSerialization` accepts. Integral numbers are
    /// written as integers so `"retentionDays": 7` does not become `7.0`.
    public var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n):
            if n.isFinite, n.rounded() == n, abs(n) < 9.0e15 { return Int(n) }
            return n.isFinite ? n : NSNull()
        case .string(let s): return s
        case .array(let a): return a.map { $0.anyValue }
        case .object(let o): return o.mapValues { $0.anyValue }
        }
    }

    public static func parse(_ data: Data) throws -> JSONValue {
        let any = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return JSONValue(any: any)
    }

    public static func parse(_ text: String) throws -> JSONValue {
        try parse(Data(text.utf8))
    }

    /// Serialise. Pretty output uses two-space indentation like `JSON.stringify(x, null, 2)`.
    public func serialized(pretty: Bool = true, sortedKeys: Bool = true) -> Data {
        var options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        if sortedKeys { options.insert(.sortedKeys) }
        return (try? JSONSerialization.data(withJSONObject: anyValue, options: options)) ?? Data("null".utf8)
    }

    public func serializedString(pretty: Bool = true) -> String {
        String(decoding: serialized(pretty: pretty), as: UTF8.self)
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, b in b }))
    }
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if let i = intValue { try c.encode(i) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

/// Atomic JSON file I/O: write to a sibling temp file, fsync, rename. A crash
/// mid-write leaves the previous file intact rather than a truncated one.
public enum JSONFile {
    public static func read(_ path: String) -> JSONValue? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONValue.parse(data)
    }

    @discardableResult
    public static func write(_ value: JSONValue, to path: String, pretty: Bool = true, mode: Int? = nil) -> Bool {
        AtomicFile.write(value.serialized(pretty: pretty), to: path, mode: mode)
    }
}

public enum AtomicFile {
    @discardableResult
    /// Permission bits of a REGULAR file at `path` (not followed through a
    /// symlink), or nil.
    static func existingRegularFileMode(_ path: String) -> Int? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int(st.st_mode & 0o7777)
    }

    public static func write(_ data: Data, to path: String, mode: Int? = nil) -> Bool {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tmp = "\(path).\(UUID().uuidString).tmp"
        // Rewriting a file must not widen who can read it: with no explicit
        // mode, keep an existing regular file's permission bits (a private
        // 0600 note stayed 0600 before the rewrite became atomic; fourth
        // review, item 7). A symlink at the path is being replaced, not
        // followed, so its target's mode is not inherited.
        let exact = mode ?? Self.existingRegularFileMode(path)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, mode_t(exact ?? 0o644))
        guard fd >= 0 else { return false }
        // open() applies the umask. For an explicit or preserved mode set the
        // exact bits; a brand-new file keeps the umask's say (never wider).
        if let exact { fchmod(fd, mode_t(exact)) }
        var ok = data.withUnsafeBytes { buf -> Bool in
            var offset = 0
            while offset < buf.count {
                let n = Darwin.write(fd, buf.baseAddress!.advanced(by: offset), buf.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        if ok { ok = fsync(fd) == 0 }
        close(fd)
        if !ok || rename(tmp, path) != 0 {
            unlink(tmp)
            return false
        }
        return true
    }
}
