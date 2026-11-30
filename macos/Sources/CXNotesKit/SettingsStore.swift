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
/// - Unknown keys are preserved on write.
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

    public func set(_ key: String, _ value: JSONValue) {
        set([key: value])
    }

    public func set(_ values: [String: JSONValue]) {
        lock.lock()
        for (k, v) in values { stored[k] = v }
        let snapshot = stored
        lock.unlock()
        persist(snapshot)
        notify(Array(values.keys))
    }

    public func delete(_ key: String) {
        lock.lock()
        stored.removeValue(forKey: key)
        let snapshot = stored
        lock.unlock()
        persist(snapshot)
        notify([key])
    }

    /// electron-store's `store.clear()`: forget everything stored, so every
    /// key reads its default again.
    public func clear() {
        lock.lock()
        let keys = Array(stored.keys)
        stored = [:]
        lock.unlock()
        persist([:])
        notify(keys)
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

    private func persist(_ values: [String: JSONValue]) {
        // electron-store writes tab-indented JSON; the exact whitespace is not
        // load-bearing for any reader, so two-space pretty output is fine.
        JSONFile.write(.object(values), to: path, pretty: true, mode: 0o600)
    }
}
