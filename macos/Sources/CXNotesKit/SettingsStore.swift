import Foundation

/// The settings store — a drop-in reader/writer of electron-store's
/// `config.json`, so an existing install's settings (including `vaultProfile`
/// and `vaultFilingRules`) carry over with nothing to migrate, and the Node
/// scripts that read the same file (`readStoredLlmOptions`,
/// `readStoredProfile`, the Watch receiver) keep agreeing with the app.
///
/// Semantics mirror electron-store exactly where it matters:
/// - `get` returns the stored value, else the default (invariant #6).
/// - `has` reports only what is STORED, never a default — the distinction
///   invariant #17 needs ("never configured" vs "cleared on purpose").
///   `vaultDirectory` is deliberately absent from the defaults for that reason.
/// - Unknown keys are preserved on write — including ones another writer
///   added after launch (every write merges into the current file).
/// - Writes are serialised within this process only. There is NO
///   cross-process lock: the app is the only writer, and the Node scripts and
///   the Watch receiver only read (each write is an atomic rename, so a reader
///   sees the old file or the new one, never half of one). A second writer
///   process could lose an update in the read-merge-write window — add a file
///   lock before introducing one.
public final class SettingsStore: @unchecked Sendable {
    public static let launchAtStartupDefault = true
    public static let transparencyDefault = 0.38

    /// The store defaults — the Swift copy of `main.js`'s `new Store({defaults})`.
    /// Changing one changes every user without a saved preference (invariant #6).
    public static func defaults(paths: AppPaths = .default) -> [String: JSONValue] {
        [
            "launchAtStartup": .bool(launchAtStartupDefault),
            "outputDirectory": .string(paths.defaultOutputDirectory),
            "retentionDays": 7,
            "autoProcess": true,
            "recordingMode": "dual",
            "micDevice": .null,
            "systemLabel": "Remote",
            "micLabel": "Me",
            "meetingContext": ["title": "", "participants": "", "agenda": ""],
            "useSharedTranscript": true,
            "meetingDetectionEnabled": true,
            "calendarSuggestionsEnabled": false,
            "calendarAutoTemplateEnabled": false,
            "calendarLeadTimeMinutes": 2,
            "calendarDenylist": ["Lunch", "Gym", "Focus", "Block", "OOO", "Holiday"],
            "calendarSource": "auto",
            "cxmailCalendarMinConfidence": 0.7,
            "calendarDismissedFingerprints": [],
            "silenceAutoStopEnabled": true,
            "silenceAutoStopMinutes": 5,
            "vaultAutoFilingEnabled": true,
            "slideCaptureEnabled": false,
            // Off by default: turning it on is also the moment macOS is asked
            // for System Audio Recording, which must happen outside a meeting
            // (invariant #26).
            "callCaptureEnabled": false,
            "vaultFilingRules": [],
            "vaultProfile": [:],
            "plainTextEditor": "TextEdit",
            "llmProvider": "auto",
            "llmProviderStrict": false,
            "llmModels": [:],
            "windowTransparency": .number(transparencyDefault),
        ]
    }

    public let path: String
    public let defaults: [String: JSONValue]
    private var stored: [String: JSONValue]
    private let lock = NSLock()
    private var observers: [UUID: ([String]) -> Void] = [:]

    /// - Parameters:
    ///   - path: explicit config file (tests). Default: the first existing
    ///     electron-store candidate, else `~/Library/Application Support/CXNotes/config.json`.
    public init(path: String? = nil, paths: AppPaths = .default, defaults: [String: JSONValue]? = nil) {
        let resolved = path ?? paths.storeConfigCandidates.first(where: { FS.exists($0) }) ?? paths.configPath
        self.path = resolved
        self.defaults = defaults ?? Self.defaults(paths: paths)
        self.stored = JSONFile.read(resolved)?.objectValue ?? [:]
    }

    // MARK: Reading

    public func get(_ key: String) -> JSONValue {
        lock.lock(); defer { lock.unlock() }
        return stored[key] ?? defaults[key] ?? .null
    }

    /// Only what is stored — never a default.
    public func has(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stored[key] != nil
    }

    public func string(_ key: String) -> String? { get(key).stringValue }
    public func bool(_ key: String) -> Bool { get(key).boolValue ?? defaults[key]?.boolValue ?? false }
    public func double(_ key: String) -> Double? { get(key).doubleValue }
    public func int(_ key: String) -> Int? {
        guard let d = get(key).doubleValue, d.isFinite else { return nil }
        return Int(d)
    }
    public func stringArray(_ key: String) -> [String] { get(key).stringArray }

    /// Every effective setting (defaults overlaid by stored values).
    public var snapshot: [String: JSONValue] {
        lock.lock(); defer { lock.unlock() }
        return defaults.merging(stored) { _, s in s }
    }

    /// Re-read the file (another process may have edited it).
    public func reload() {
        let fresh = JSONFile.read(path)?.objectValue ?? [:]
        lock.lock(); stored = fresh; lock.unlock()
    }

    // MARK: Writing
    //
    // config.json is shared: the user edits it, and the Node scripts and the
    // Watch receiver read and write it. So every write is a read-modify-write
    // of the CURRENT file under the lock, touching only the keys being set or
    // deleted. Persisting the dictionary cached at launch erased whatever
    // another writer had added since — `llmProviderStrict: true` among them,
    // which is the user's privacy choice (invariant #5).
    //
    // A write that does not reach the disk returns false and changes nothing
    // in memory, like electron-store's `set` (which throws): no caller may
    // report a save that did not happen.

    @discardableResult
    public func set(_ key: String, _ value: JSONValue) -> Bool {
        set([key: value])
    }

    @discardableResult
    public func set(_ values: [String: JSONValue]) -> Bool {
        let ok = mutate { current in for (k, v) in values { current[k] = v } }
        if ok { notify(Array(values.keys)) }
        return ok
    }

    @discardableResult
    public func delete(_ key: String) -> Bool {
        let ok = mutate { current in current.removeValue(forKey: key) }
        if ok { notify([key]) }
        return ok
    }

    /// electron-store's `store.clear()`: forget everything stored, so every
    /// key reads its default again.
    @discardableResult
    public func clear() -> Bool {
        var keys: [String] = []
        let ok = mutate { current in
            keys = Array(current.keys)
            current = [:]
        }
        if ok { notify(keys) }
        return ok
    }

    /// Apply `change` to the file as it is NOW, persist it, and only then
    /// adopt it in memory. An existing file that cannot be parsed is not
    /// treated as empty (that would wipe it): the in-memory copy stands in.
    private func mutate(_ change: (inout [String: JSONValue]) -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var current: [String: JSONValue]
        if let fresh = JSONFile.read(path)?.objectValue {
            current = fresh
        } else {
            current = FS.exists(path) ? stored : [:]
        }
        change(&current)
        guard persist(current) else { return false }
        stored = current
        return true
    }

    @discardableResult
    public func observe(_ handler: @escaping ([String]) -> Void) -> UUID {
        let id = UUID()
        lock.lock(); observers[id] = handler; lock.unlock()
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.lock(); observers.removeValue(forKey: id); lock.unlock()
    }

    private func notify(_ keys: [String]) {
        lock.lock(); let handlers = Array(observers.values); lock.unlock()
        for h in handlers { h(keys) }
    }

    private func persist(_ values: [String: JSONValue]) -> Bool {
        // electron-store writes tab-indented JSON; the exact whitespace is not
        // load-bearing for any reader, so two-space pretty output is fine.
        JSONFile.write(.object(values), to: path, pretty: true, mode: 0o600)
    }
}
