import Foundation

/// Every path more than one process has to agree on — the Swift port of
/// `shared/paths.js`.
///
/// The app-support root is a FROZEN literal (`CXNotes`), never derived from the
/// bundle: the Node MCP server and the Watch receiver compute the same path from
/// the home directory, and the handoff directory is the only channel between
/// them and the app (invariant #12).
public struct AppPaths: Sendable {
    public static let appSupportDirName = "CXNotes"

    /// electron-store's config directory names, in lookup order. The packaged
    /// Electron app used `CXNotes`, a dev run `cxnotes`. The native app reads
    /// both and writes `CXNotes`, so settings carry over (and the Node scripts,
    /// which read the same file, keep working).
    public static let storeDirNames = [appSupportDirName, "cxnotes"]

    /// The installed app bundle. The MCP server runs its calendar queries
    /// through this binary because macOS keys the Calendar grant to the code
    /// signature (gotchas #7/#8).
    public static let installedAppPath = "/Applications/CXNotes.app"
    public static let installedExecutablePath = "/Applications/CXNotes.app/Contents/MacOS/CXNotes"

    public let home: String

    public init(home: String = AppPaths.currentHome) {
        self.home = home
    }

    /// `$HOME` when set, else the account's home directory. Honouring `$HOME`
    /// is what lets a verification launch (`env -i HOME=<scratch> …`) run the
    /// packaged app against a throwaway settings file and recordings folder.
    public static var currentHome: String {
        if let h = ProcessInfo.processInfo.environment["HOME"], h.hasPrefix("/") { return h }
        return NSHomeDirectory()
    }

    public static let `default` = AppPaths()

    public var applicationSupport: String { join(home, "Library", "Application Support") }
    public var appSupportRoot: String { join(applicationSupport, Self.appSupportDirName) }
    public var handoffRoot: String { join(appSupportRoot, "handoff") }
    public var preparedDir: String { join(handoffRoot, "prepared") }
    public var handoffTmpDir: String { join(handoffRoot, "tmp") }
    /// Large assets the app cannot ship (the whisper model). Reachable from a
    /// dev run and a packaged app alike (invariant #20).
    public var modelsDir: String { join(appSupportRoot, "models") }
    public var watchCapturesDir: String { join(appSupportRoot, "watch-captures") }
    public var logsDir: String { join(home, "Library", "Logs", "CXNotes") }
    public var configPath: String { join(appSupportRoot, "config.json") }
    public var defaultOutputDirectory: String { join(home, "Documents", "CXNotesRecordings") }
    public var legacyVaultDirectory: String { join(home, "Documents", "CX") }
    public var cxmailDatabase: String { join(applicationSupport, "com.cxmail.app", "cxmail.db") }
    public var obsidianRegistry: String { join(applicationSupport, "obsidian", "obsidian.json") }

    /// Candidate config.json files, in the order electron-store's two names are tried.
    public var storeConfigCandidates: [String] {
        Self.storeDirNames.map { join(applicationSupport, $0, "config.json") }
    }
}

/// `path.join` for String paths.
public func join(_ parts: String...) -> String {
    joinPath(parts)
}

public func joinPath(_ parts: [String]) -> String {
    var url: String = ""
    for part in parts where !part.isEmpty {
        if url.isEmpty { url = part; continue }
        if part.hasPrefix("/") { url = part; continue }
        url = url.hasSuffix("/") ? url + part : url + "/" + part
    }
    return url
}

extension String {
    /// `path.basename`.
    public var lastPathComponent: String { (self as NSString).lastPathComponent }
    /// `path.dirname`.
    public var deletingLastPathComponent: String { (self as NSString).deletingLastPathComponent }
    /// `path.extname` (with the dot), e.g. ".md". Empty when there is none.
    public var pathExtensionWithDot: String {
        let ext = (self as NSString).pathExtension
        return ext.isEmpty ? "" : "." + ext
    }
    public var deletingPathExtension: String { (self as NSString).deletingPathExtension }
    /// `path.resolve` against the current directory, standardising `..` and `.`.
    public var resolvedPath: String {
        let expanded = (self as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") ? expanded : join(FileManager.default.currentDirectoryPath, expanded)
        return (absolute as NSString).standardizingPath
    }
}

public enum FS {
    public static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    public static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    public static func size(_ path: String) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return (attrs[.size] as? NSNumber)?.int64Value
    }

    public static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    public static func mkdirp(_ path: String) {
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    public static func list(_ path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }

    public static func readText(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    @discardableResult
    public static func writeText(_ text: String, to path: String) -> Bool {
        FS.mkdirp(path.deletingLastPathComponent)
        return FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
    }

    public static func realpath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public static func isExecutable(_ path: String) -> Bool {
        access(path, X_OK) == 0 && !isDirectory(path)
    }
}
