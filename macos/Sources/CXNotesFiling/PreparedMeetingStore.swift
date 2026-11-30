import Foundation
import CXNotesKit

/// Prepared-meeting store — port of `services/preparedMeetingStore.js` (invariant #12).
///
/// The filesystem handoff between the standalone MCP server (writer) and the
/// app (reader/claimer): one JSON file per prepared occurrence under
/// `<handoff>/prepared`. The ONLY cross-process channel — never the settings
/// store, where a second writer would clobber it.
///
/// Authoritative state is the FILENAME SUFFIX, not a body field:
///   `<base>.json` live · `<base>.applied` claimed by the app · `<base>.cancelled`
/// `rename(.json → .applied)` makes claiming race-safe: exactly one caller wins;
/// the ENOENT loser falls back gracefully.
///
/// The record format is shared with the Node MCP server and MUST NOT change:
///   { schemaVersion, occurrenceFingerprint, eventId, title, startTime, endTime,
///     template (opaque), source ('mcp'|'auto'), createdAt, expiresAt }
/// No method throws; a corrupt file can never crash a poll.
public final class PreparedMeetingStore: @unchecked Sendable {
    public static let schemaVersion = 1
    /// Grace after a meeting ends before its file may be pruned (meetings run long).
    public static let defaultGraceMs: Double = 60 * 60 * 1000
    /// Unparseable files older than this are swept.
    public static let corruptSweepMs: Double = 24 * 60 * 60 * 1000

    public static let liveExt = ".json"
    public static let appliedExt = ".applied"
    public static let cancelledExt = ".cancelled"

    public let preparedDir: String
    public let tmpDir: String

    private static let counterLock = NSLock()
    nonisolated(unsafe) private static var tmpCounter = 0

    public init(preparedDir: String? = nil, tmpDir: String? = nil, paths: AppPaths = .default) {
        self.preparedDir = preparedDir ?? paths.preparedDir
        self.tmpDir = tmpDir ?? paths.handoffTmpDir
    }

    /// Deterministic, filesystem-safe base name: `cal:<id>:<ISO>` → `cal_<id>_<ISO…>`.
    public static func fingerprintToBase(_ fingerprint: String?) -> String {
        let s = JSRegex("[^A-Za-z0-9]+").replaceAll(fingerprint ?? "", with: "_")
        return "cal_" + JSRegex("^_+|_+$").replaceAll(s, with: "")
    }

    func livePath(_ fp: String) -> String { join(preparedDir, Self.fingerprintToBase(fp) + Self.liveExt) }
    func appliedPath(_ fp: String) -> String { join(preparedDir, Self.fingerprintToBase(fp) + Self.appliedExt) }
    func cancelledPath(_ fp: String) -> String { join(preparedDir, Self.fingerprintToBase(fp) + Self.cancelledExt) }

    /// Complete a record; nil when there is no usable fingerprint.
    func normalise(_ record: JSONValue, now: Date = Date()) -> JSONValue? {
        guard record.objectValue != nil, let fp = record["occurrenceFingerprint"].stringValue, !fp.isEmpty else { return nil }
        let createdAt: JSONValue = record["createdAt"].truthy ? record["createdAt"] : .string(JSDate.isoString(now))
        var expiresAt = record["expiresAt"]
        if !expiresAt.truthy {
            if let endMs = JSDate.parseMs(record["endTime"].stringValue) {
                expiresAt = .string(JSDate.isoString(ms: endMs + Self.defaultGraceMs))
            } else {
                expiresAt = .string(JSDate.isoString(ms: nowMs(now) + Self.defaultGraceMs))
            }
        }
        func orNull(_ v: JSONValue) -> JSONValue { v.truthy ? v : .null }
        return [
            "schemaVersion": .number(Double(Self.schemaVersion)),
            "occurrenceFingerprint": .string(fp),
            "eventId": orNull(record["eventId"]),
            "title": .string(record["title"].stringValue ?? ""),
            "startTime": orNull(record["startTime"]),
            "endTime": orNull(record["endTime"]),
            "template": record["template"],
            "source": .string(record["source"].stringValue == "auto" ? "auto" : "mcp"),
            "createdAt": createdAt,
            "expiresAt": expiresAt,
        ]
    }

    public struct PrepareResult: Equatable, Sendable {
        public let ok: Bool
        public let record: JSONValue?
        public let path: String?
        public let error: String?
    }

    /// Stage a prepared meeting (the MCP side). Atomic tmp + rename; overwrites
    /// any live file for the same occurrence (re-preparing is idempotent).
    public func prepare(_ record: JSONValue) -> PrepareResult {
        guard let normalised = normalise(record), let fp = normalised["occurrenceFingerprint"].stringValue else {
            return PrepareResult(ok: false, record: nil, path: nil, error: "invalid-record: occurrenceFingerprint required")
        }
        FS.mkdirp(preparedDir)
        FS.mkdirp(tmpDir)
        let dest = livePath(fp)
        let n: Int = Self.counterLock.locked { Self.tmpCounter += 1; return Self.tmpCounter - 1 }
        let tmp = join(tmpDir, "\(Self.fingerprintToBase(fp)).\(getpid()).\(n).tmp")
        guard FileManager.default.createFile(atPath: tmp, contents: normalised.serialized(pretty: true)) else {
            return PrepareResult(ok: false, record: nil, path: nil, error: "could not write \(tmp)")
        }
        if rename(tmp, dest) != 0 {
            let msg = String(cString: strerror(errno))
            unlink(tmp)
            return PrepareResult(ok: false, record: nil, path: nil, error: msg)
        }
        return PrepareResult(ok: true, record: normalised, path: dest, error: nil)
    }

    /// Every LIVE record; corrupt files are skipped.
    public func list() -> [JSONValue] {
        FS.list(preparedDir).sorted().filter { $0.hasSuffix(Self.liveExt) }.compactMap { name in
            guard let rec = JSONFile.read(join(preparedDir, name)), rec.objectValue != nil else { return nil }
            return rec
        }
    }

    public struct RenameResult: Equatable, Sendable {
        public let ok: Bool
        /// The claimed body (nil when it was unparseable — still claimed, so it isn't reprocessed).
        public let record: JSONValue?
        /// `not-found` (ENOENT — someone else won, or it never existed) | `error` | `invalid`.
        public let reason: String?
        public let error: String?
    }

    private func renameResult(_ from: String, _ to: String, record: JSONValue?) -> RenameResult {
        if rename(from, to) != 0 {
            let code = errno
            return RenameResult(ok: false, record: nil, reason: code == ENOENT ? "not-found" : "error",
                                error: String(cString: strerror(code)))
        }
        return RenameResult(ok: true, record: record, reason: nil, error: nil)
    }

    /// Cancel a live prepared meeting: `.json → .cancelled`.
    public func cancel(_ fingerprint: String) -> RenameResult {
        renameResult(livePath(fingerprint), cancelledPath(fingerprint), record: nil)
    }

    /// The LIVE record for a fingerprint (a pure read — does not claim).
    public func getByFingerprint(_ fingerprint: String?) -> JSONValue? {
        guard let fingerprint, !fingerprint.isEmpty, let rec = JSONFile.read(livePath(fingerprint)),
              rec.objectValue != nil else { return nil }
        return rec
    }

    /// Atomically claim: `.json → .applied`. The rename is the synchronisation
    /// point — exactly one caller wins.
    public func claim(_ fingerprint: String?) -> RenameResult {
        guard let fingerprint, !fingerprint.isEmpty else {
            return RenameResult(ok: false, record: nil, reason: "invalid", error: nil)
        }
        let live = livePath(fingerprint)
        // Read BEFORE the rename so we can return it.
        let record = JSONFile.read(live)
        return renameResult(live, appliedPath(fingerprint), record: record)
    }

    /// Remove expired files (any state) past `expiresAt`, plus corrupt files
    /// older than the sweep window. Returns the count removed.
    @discardableResult
    public func pruneExpired(now: Date = Date()) -> Int {
        let nowValue = nowMs(now)
        var removed = 0
        for name in FS.list(preparedDir) {
            guard name.hasSuffix(Self.liveExt) || name.hasSuffix(Self.appliedExt) || name.hasSuffix(Self.cancelledExt) else { continue }
            let full = join(preparedDir, name)
            var expired = false
            if let rec = JSONFile.read(full) {
                if let exp = JSDate.parseMs(rec["expiresAt"].stringValue) { expired = exp < nowValue }
            } else if let mtime = FS.modified(full) {
                expired = nowValue - nowMs(mtime) > Self.corruptSweepMs
            }
            if expired, unlink(full) == 0 { removed += 1 }
        }
        return removed
    }
}
