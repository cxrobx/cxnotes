import Foundation

/// Rotating file log at `~/Library/Logs/CXNotes/cxnotes.log` — the port of
/// `utils/fileLog.js`. A menu-bar app has no console anyone reads, so this is
/// the only after-the-fact record of what happened in a session. A write
/// failure disables the log rather than taking the app down.
public final class FileLog: @unchecked Sendable {
    public static let shared = FileLog()
    public static let skipPatterns = [#"^whisper stdout:"#]

    public let file: String
    private let dir: String
    private let maxBytes: Int
    private let keep: Int
    private let lock = NSLock()
    private var handle: FileHandle?
    private var size: Int = 0
    private var disabled = false
    public var echoToStderr = true

    public init(dir: String = AppPaths.default.logsDir, name: String = "cxnotes.log",
                maxBytes: Int = 5 * 1024 * 1024, keep: Int = 3) {
        self.dir = dir
        self.file = join(dir, name)
        self.maxBytes = maxBytes
        self.keep = keep
    }

    public func info(_ message: String) { write("info", message) }
    public func warn(_ message: String) { write("warn", message) }
    public func error(_ message: String) { write("error", message) }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    @discardableResult
    public func write(_ level: String, _ text: String) -> Bool {
        if echoToStderr { try? FileHandle.standardError.write(contentsOf: Data("[\(level)] \(text)\n".utf8)) }
        lock.lock(); defer { lock.unlock() }
        if disabled { return false }
        if Self.skipPatterns.contains(where: { text.range(of: $0, options: .regularExpression) != nil }) { return false }
        do {
            if handle == nil { try open() }
            let line = "\(Self.iso.string(from: Date())) \(level.uppercased().padding(toLength: 5, withPad: " ", startingAt: 0)) \(text)\n"
            let data = Data(line.utf8)
            try handle?.write(contentsOf: data)
            size += data.count
            if size >= maxBytes { try rotate() }
            return true
        } catch {
            disabled = true
            try? handle?.close()
            handle = nil
            try? FileHandle.standardError.write(contentsOf: Data("[fileLog] disabled — could not write \(file): \(error)\n".utf8))
            return false
        }
    }

    private func open() throws {
        FS.mkdirp(dir)
        if !FS.exists(file) { FileManager.default.createFile(atPath: file, contents: nil) }
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
        size = Int(try h.seekToEnd())
        handle = h
    }

    private func rotate() throws {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        if keep >= 1 {
            for i in stride(from: keep - 1, through: 1, by: -1) {
                let from = "\(file).\(i)"
                if FS.exists(from) {
                    try? fm.removeItem(atPath: "\(file).\(i + 1)")
                    try? fm.moveItem(atPath: from, toPath: "\(file).\(i + 1)")
                }
            }
        }
        try? fm.removeItem(atPath: "\(file).1")
        if FS.exists(file) { try? fm.moveItem(atPath: file, toPath: "\(file).1") }
        try? fm.removeItem(atPath: "\(file).\(keep + 1)")
        try open()
    }
}

/// Shorthand for the shared log.
public let cxlog = FileLog.shared
