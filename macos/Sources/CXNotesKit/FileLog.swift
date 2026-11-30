import Foundation

/// Rotating file log at `~/Library/Logs/CXNotes/cxnotes.log` — the port of
/// `utils/fileLog.js`. A menu-bar app has no console anyone reads, so this is
/// the only after-the-fact record of what happened in a session. A write
/// failure disables the log rather than taking the app down.
///
/// Writes run on one serial background queue, so callers never wait on the
/// disk: the first write opens (and may create) the file, and on a slow or
/// prompting volume that used to stall the main thread at launch. The queue
/// keeps write order; `flush()` waits for everything queued so far.
public final class FileLog: @unchecked Sendable {
    public static let shared = FileLog(dir: FileLog.defaultDirectory())
    public static let skipPatterns = [#"^whisper stdout:"#]

    public let file: String
    private let dir: String
    private let maxBytes: Int
    private let keep: Int
    /// Guards ONLY the caller-facing flags (`disabled`, `echoToStderr`), and is
    /// never held across I/O. The file handle and size belong to `queue`
    /// alone, so they need no lock. Sharing one lock between the two let a
    /// slow open on the queue block the next caller's `write()` — the main
    /// thread, at launch (third review, item 10).
    private let stateLock = NSLock()
    private let queue = DispatchQueue(label: "io.cxnotes.file-log", qos: .utility)
    private var handle: FileHandle?
    private var size: Int = 0
    private var _disabled = false
    private var disabled: Bool {
        get { stateLock.withLock { _disabled } }
        set { stateLock.withLock { _disabled = newValue } }
    }
    private var _echoToStderr = true
    /// Echo each line to stderr too. Read on every write from any thread, so
    /// it lives under the state lock (second review, item 4).
    public var echoToStderr: Bool {
        get { stateLock.withLock { _echoToStderr } }
        set { stateLock.withLock { _echoToStderr = newValue } }
    }
    /// Opens the log for appending (a seam: tests stand in a slow volume).
    let opener: (String) throws -> FileHandle

    public convenience init(dir: String = AppPaths.default.logsDir, name: String = "cxnotes.log",
                            maxBytes: Int = 5 * 1024 * 1024, keep: Int = 3) {
        self.init(dir: dir, name: name, maxBytes: maxBytes, keep: keep, opener: FileLog.openForAppend)
    }

    init(dir: String, name: String = "cxnotes.log", maxBytes: Int = 5 * 1024 * 1024, keep: Int = 3,
         opener: @escaping (String) throws -> FileHandle) {
        self.dir = dir
        self.file = join(dir, name)
        self.maxBytes = maxBytes
        self.keep = keep
        self.opener = opener
    }

    static func openForAppend(_ file: String) throws -> FileHandle {
        FS.mkdirp(file.deletingLastPathComponent)
        if !FS.exists(file) { FileManager.default.createFile(atPath: file, contents: nil) }
        return try FileHandle(forWritingTo: URL(fileURLWithPath: file))
    }

    /// Wait until every write queued so far has reached the file.
    public func flush() { queue.sync {} }

    /// Where the shared log lives: `CXNOTES_LOG_DIR` if set; a temporary
    /// directory when XCTest is loaded, so test runs never write into the
    /// user's real log; otherwise `~/Library/Logs/CXNotes`. The app never
    /// loads XCTest, so production is unchanged.
    static func defaultDirectory(environment: [String: String] = ProcessInfo.processInfo.environment,
                                 underTest: Bool = NSClassFromString("XCTestCase") != nil) -> String {
        if let dir = environment["CXNOTES_LOG_DIR"], !dir.isEmpty { return dir }
        if underTest { return join(NSTemporaryDirectory(), "cxnotes-test-logs-\(getpid())") }
        return AppPaths.default.logsDir
    }

    public func info(_ message: String) { write("info", message) }
    public func warn(_ message: String) { write("warn", message) }
    public func error(_ message: String) { write("error", message) }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Queue one line. Returns false only when the line will not be written
    /// (the log is disabled, or the line is skipped); the write itself is async.
    @discardableResult
    public func write(_ level: String, _ text: String) -> Bool {
        // Stamped now, not when the queue gets to it.
        let at = Date()
        let echo = echoToStderr
        let accepted = !disabled
            && !Self.skipPatterns.contains(where: { text.range(of: $0, options: .regularExpression) != nil })
        queue.async { [self] in
            if echo { try? FileHandle.standardError.write(contentsOf: Data("[\(level)] \(text)\n".utf8)) }
            if accepted { append(level, text, at: at) }
        }
        return accepted
    }

    /// Runs on `queue` only; takes no lock across the I/O.
    private func append(_ level: String, _ text: String, at: Date) {
        if disabled { return }
        do {
            if handle == nil { try open() }
            let line = "\(Self.iso.string(from: at)) \(level.uppercased().padding(toLength: 5, withPad: " ", startingAt: 0)) \(text)\n"
            let data = Data(line.utf8)
            try handle?.write(contentsOf: data)
            size += data.count
            if size >= maxBytes { try rotate() }
        } catch {
            disabled = true
            try? handle?.close()
            handle = nil
            try? FileHandle.standardError.write(contentsOf: Data("[fileLog] disabled — could not write \(file): \(error)\n".utf8))
        }
    }

    private func open() throws {
        let h = try opener(file)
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
