import Foundation

// MARK: - Vault locator (invariant #17) — port of services/vaultLocator.js

/// Resolve and describe the Obsidian vault. Knows no personal paths: the legacy
/// `~/Documents/CX` preference is passed in by the caller as `preferPaths`.
/// Null ("no vault") is a first-class state — notes stay in the recordings
/// folder and the export is skipped.
public enum VaultLocator {
    public static let obsidianMarkerDir = ".obsidian"

    /// Expand a leading `~` and resolve to an absolute path. Nil for blank input.
    public static func normalise(_ value: String?, home: String = AppPaths.currentHome) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        var expanded = trimmed
        if expanded == "~" { expanded = home }
        else if expanded.hasPrefix("~/") { expanded = join(home, String(expanded.dropFirst(2))) }
        if !expanded.hasPrefix("/") { expanded = join(FileManager.default.currentDirectoryPath, expanded) }
        return (expanded as NSString).standardizingPath
    }

    public static func looksLikeObsidianVault(_ dir: String?) -> Bool {
        guard let dir else { return false }
        return FS.exists(join(dir, obsidianMarkerDir))
    }

    public struct RegisteredVault: Equatable, Sendable {
        public let path: String
        public let ts: Double
        public let open: Bool
    }

    /// Obsidian's own registry: open vault first, then most recently used;
    /// entries whose folder no longer exists are pruned.
    public static func listObsidianVaults(home: String = AppPaths.currentHome,
                                          exists: (String) -> Bool = FS.exists) -> [RegisteredVault] {
        let registry = AppPaths(home: home).obsidianRegistry
        guard let parsed = JSONFile.read(registry), let vaults = parsed["vaults"].objectValue else { return [] }
        var out: [RegisteredVault] = []
        for entry in vaults.values {
            guard entry.objectValue != nil, let dir = normalise(entry["path"].stringValue, home: home), exists(dir) else { continue }
            let ts = entry["ts"].doubleValue ?? Double(entry["ts"].stringValue ?? "") ?? 0
            out.append(RegisteredVault(path: dir, ts: ts.isFinite ? ts : 0, open: entry["open"].boolValue == true))
        }
        return out.sorted { a, b in a.open == b.open ? a.ts > b.ts : a.open }
    }

    public static func detect(home: String = AppPaths.currentHome, preferPaths: [String] = [],
                              exists: (String) -> Bool = FS.exists) -> String? {
        for candidate in preferPaths {
            if let dir = normalise(candidate, home: home), exists(dir) { return dir }
        }
        return listObsidianVaults(home: home, exists: exists).first?.path
    }

    /// The stored `vaultDirectory`, distinguishing absent from cleared.
    public static func readStoredSetting(home: String = AppPaths.currentHome) -> (present: Bool, path: String?) {
        for candidate in AppPaths(home: home).storeConfigCandidates {
            guard let parsed = JSONFile.read(candidate)?.objectValue else { continue }
            if let value = parsed["vaultDirectory"] {
                return (true, normalise(value.stringValue, home: home))
            }
        }
        return (false, nil)
    }

    /// For non-app callers (scripts, the Watch path): override → stored → detect.
    public static func resolveForScript(overridePath: String? = nil, home: String = AppPaths.currentHome,
                                        preferPaths: [String] = []) -> String? {
        if let o = normalise(overridePath, home: home) { return o }
        let stored = readStoredSetting(home: home)
        if stored.present { return stored.path }
        return detect(home: home, preferPaths: preferPaths)
    }

    public struct Description: Equatable, Sendable {
        public let path: String?
        public let configured: Bool
        public let exists: Bool
        public let isObsidianVault: Bool
    }

    public static func describe(_ vaultDir: String?) -> Description {
        guard let dir = normalise(vaultDir) else {
            return Description(path: nil, configured: false, exists: false, isObsidianVault: false)
        }
        let exists = FS.exists(dir)
        return Description(path: dir, configured: true, exists: exists, isObsidianVault: exists && looksLikeObsidianVault(dir))
    }

    /// Containment on a path-SEGMENT boundary (a bare prefix would also match
    /// `~/Documents/CX-archive`); logical first, then with symlinks resolved,
    /// because the vault symlinks some folders.
    public static func isInsideVault(_ vaultDir: String?, _ filePath: String?) -> Bool {
        guard let vaultDir, let filePath, !vaultDir.isEmpty, !filePath.isEmpty else { return false }
        func contains(_ parent: String, _ child: String) -> Bool {
            child == parent || child.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
        }
        if contains(vaultDir.resolvedPath, filePath.resolvedPath) { return true }
        guard let rv = FS.realpath(vaultDir), let rf = FS.realpath(filePath) else { return false }
        return contains(rv, rf)
    }
}

// MARK: - Vault profile (invariant #25) — port of services/vaultProfile.js

/// Everything personal to one vault: own names, category codes, discovery
/// folders. Empty is valid and is the default. Never a literal in code.
public struct VaultProfile: Equatable, Sendable {
    public static let builtInSelfNames = ["me", "self"]

    public struct DiscoveryGroup: Equatable, Sendable {
        public let parent: String
        public let subdirs: [String]
        public init(parent: String, subdirs: [String]) { self.parent = parent; self.subdirs = subdirs }
    }

    public var selfNames: [String] = []
    public var filingStopwords: [String] = []
    /// `[folder, code]` pairs, in order.
    public var categoryByDestination: [(folder: String, code: String)] = []
    /// `[code, keywords]` pairs, in order.
    public var categoryByContent: [(code: String, keywords: [String])] = []
    public var discoveryGroups: [DiscoveryGroup] = []

    public init() {}

    public static func == (a: VaultProfile, b: VaultProfile) -> Bool {
        a.selfNames == b.selfNames && a.filingStopwords == b.filingStopwords
            && a.categoryByDestination.map { [$0.folder, $0.code] } == b.categoryByDestination.map { [$0.folder, $0.code] }
            && a.categoryByContent.map { [$0.code] + $0.keywords } == b.categoryByContent.map { [$0.code] + $0.keywords }
            && a.discoveryGroups == b.discoveryGroups
    }

    private static func clean(_ v: JSONValue) -> String {
        (v.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanList(_ v: JSONValue, lower: Bool = false) -> [String] {
        (v.arrayValue ?? []).map(clean).filter { !$0.isEmpty }.map { lower ? $0.lowercased() : $0 }
    }

    private static func cleanFolder(_ v: JSONValue) -> String {
        var s = clean(v).replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Accepts both `[folder, code]` arrays and `{folder, code}` objects, drops
    /// anything malformed — a hand-edited config can never break naming.
    public static func normalise(_ raw: JSONValue) -> VaultProfile {
        var p = VaultProfile()
        guard case .object = raw else { return p }
        for entry in raw["categoryByDestination"].arrayValue ?? [] {
            let pair: (JSONValue, JSONValue)
            if let a = entry.arrayValue { pair = (a.first ?? .null, a.count > 1 ? a[1] : .null) }
            else if entry.objectValue != nil { pair = (entry["folder"], entry["code"]) }
            else { continue }
            let folder = cleanFolder(pair.0), code = clean(pair.1)
            if !folder.isEmpty, !code.isEmpty { p.categoryByDestination.append((folder, code)) }
        }
        for entry in raw["categoryByContent"].arrayValue ?? [] {
            let pair: (JSONValue, JSONValue)
            if let a = entry.arrayValue { pair = (a.first ?? .null, a.count > 1 ? a[1] : .null) }
            else if entry.objectValue != nil { pair = (entry["code"], entry["keywords"]) }
            else { continue }
            let code = clean(pair.0), keywords = cleanList(pair.1, lower: true)
            if !code.isEmpty, !keywords.isEmpty { p.categoryByContent.append((code, keywords)) }
        }
        for entry in raw["discoveryGroups"].arrayValue ?? [] {
            guard entry.objectValue != nil else { continue }
            let parent = cleanFolder(entry["parent"]), subdirs = cleanList(entry["subdirs"])
            if !parent.isEmpty, !subdirs.isEmpty { p.discoveryGroups.append(DiscoveryGroup(parent: parent, subdirs: subdirs)) }
        }
        p.selfNames = cleanList(raw["selfNames"], lower: true)
        p.filingStopwords = cleanList(raw["filingStopwords"], lower: true)
        return p
    }

    public var selfNameSet: Set<String> { Set(Self.builtInSelfNames + selfNames) }

    // The active profile, set once at start-up (and on a settings change).
    private static let lock = NSLock()
    nonisolated(unsafe) private static var activeProfile = VaultProfile()

    public static var active: VaultProfile {
        lock.lock(); defer { lock.unlock() }
        return activeProfile
    }

    @discardableResult
    public static func setActive(_ raw: JSONValue) -> VaultProfile {
        let p = normalise(raw)
        lock.lock(); activeProfile = p; lock.unlock()
        return p
    }

    /// The stored profile + filing rules, as the scripts read them.
    public static func readStored(home: String = AppPaths.currentHome) -> (profile: VaultProfile, filingRules: [JSONValue]) {
        for candidate in AppPaths(home: home).storeConfigCandidates {
            guard let parsed = JSONFile.read(candidate), parsed.objectValue != nil else { continue }
            return (normalise(parsed["vaultProfile"]), parsed["vaultFilingRules"].arrayValue ?? [])
        }
        return (VaultProfile(), [])
    }
}

/// `Name.md` → `Name 2.md` … if taken (filed exports never overwrite).
public func resolveCollision(dir: String, filename: String, exists: (String) -> Bool = FS.exists) -> String {
    let ext = filename.pathExtensionWithDot
    let base = String(filename.dropLast(ext.count))
    if !exists(join(dir, filename)) { return filename }
    for i in 2...200 {
        let candidate = "\(base) \(i)\(ext)"
        if !exists(join(dir, candidate)) { return candidate }
    }
    return "\(base) \(Int(Date().timeIntervalSince1970 * 1000))\(ext)"
}
