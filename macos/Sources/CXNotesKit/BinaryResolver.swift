import Foundation

/// Resolve an external CLI to an ABSOLUTE path without trusting `$PATH`
/// (invariant #20, gotcha #14).
///
/// A Dock-launched app inherits launchd's `/usr/bin:/bin:/usr/sbin:/sbin`, so a
/// bare `sox`/`codex`/`claude` is never found there — and it never reproduces for
/// whoever built the app, because `open -a` from a terminal passes the shell's
/// PATH through. `$PATH` is searched first (a developer's deliberate choice
/// wins), then the places these tools actually live.
public struct BinaryResolver: Sendable {
    public static let staticSearchDirs = [
        "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",
        "/usr/bin", "/bin", "/usr/sbin", "/sbin",
    ]
    public static let userSearchDirs = [".local/bin", ".bun/bin", ".volta/bin", ".deno/bin", "bin"]

    public var environment: [String: String]
    public var home: String
    public var extraDirs: [String]
    public var isExecutable: @Sendable (String) -> Bool
    public var listDirectory: @Sendable (String) -> [String]

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = AppPaths.currentHome,
        extraDirs: [String] = [],
        isExecutable: @escaping @Sendable (String) -> Bool = { FS.isExecutable($0) },
        listDirectory: @escaping @Sendable (String) -> [String] = { FS.list($0) }
    ) {
        self.environment = environment
        self.home = home
        self.extraDirs = extraDirs
        self.isExecutable = isExecutable
        self.listDirectory = listDirectory
    }

    /// nvm puts each Node version in its own tree, so a global `claude` or
    /// `codex` lands in `~/.nvm/versions/node/<v>/bin`. Newest first.
    func nvmBinDirs() -> [String] {
        let root = join(home, ".nvm", "versions", "node")
        return listDirectory(root)
            .filter { $0.range(of: #"^v?\d"#, options: .regularExpression) != nil }
            .sorted { Self.compareVersionsDesc($0, $1) }
            .map { join(root, $0, "bin") }
    }

    static func compareVersionsDesc(_ a: String, _ b: String) -> Bool {
        func parse(_ s: String) -> [Int] {
            s.replacingOccurrences(of: #"^v"#, with: "", options: .regularExpression)
                .split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        }
        let x = parse(a), y = parse(b)
        for i in 0..<max(x.count, y.count) {
            let xi = i < x.count ? x[i] : 0, yi = i < y.count ? y[i] : 0
            if xi != yi { return xi > yi }
        }
        return false
    }

    /// Every directory to search, in priority order, de-duplicated.
    public func searchDirs() -> [String] {
        let fromPath = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let fromHome = Self.userSearchDirs.map { join(home, $0) }
        var seen = Set<String>()
        return (extraDirs + fromPath + Self.staticSearchDirs + fromHome + nvmBinDirs()).filter {
            guard !$0.isEmpty, !seen.contains($0) else { return false }
            seen.insert($0)
            return true
        }
    }

    /// Absolute path, or nil when it genuinely is not installed.
    public func resolve(_ name: String) -> String? {
        guard !name.isEmpty else { return nil }
        if name.hasPrefix("/") { return isExecutable(name) ? name : nil }
        for dir in searchDirs() {
            let candidate = join(dir, name)
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    // MARK: Shared cached resolution

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String?] = [:]

    /// Cached resolution for hot paths. `clearCache()` after a dependency
    /// install so a re-run preflight sees the new tool.
    public static func resolveCached(_ name: String) -> String? {
        cacheLock.lock()
        if let hit = cache[name] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let resolved = BinaryResolver().resolve(name)
        cacheLock.lock(); cache[name] = resolved; cacheLock.unlock()
        return resolved
    }

    public static func clearCache() {
        cacheLock.lock(); cache.removeAll(); cacheLock.unlock()
    }

    /// Resolve or throw an error that names the tool and how to install it.
    public static func require(_ name: String, installHint: String? = nil) throws -> String {
        if let path = resolveCached(name) { return path }
        var message = "\"\(name)\" was not found on this Mac."
        if let installHint { message += "\nInstall it with: \(installHint)" }
        message += "\n(Searched $PATH, Homebrew, /usr/local/bin and the usual npm-global locations.)"
        throw CXNotesError(message)
    }

    /// A PATH for child processes: the search dirs joined. A CLI like `codex`
    /// is a `#!/usr/bin/env node` script, so its child needs `node` on PATH
    /// even when the app itself was launched with launchd's bare PATH.
    public static func childPATH() -> String {
        BinaryResolver().searchDirs().joined(separator: ":")
    }

    /// The current environment with PATH widened by `childPATH()`.
    public static func childEnvironment(overrides: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = childPATH()
        for (k, v) in overrides { env[k] = v }
        return env
    }
}

/// A plain error carrying a user-facing message.
public struct CXNotesError: LocalizedError, CustomStringConvertible, Sendable {
    public let message: String
    public let code: String?
    public init(_ message: String, code: String? = nil) {
        self.message = message
        self.code = code
    }
    public var errorDescription: String? { message }
    public var description: String { message }
}
