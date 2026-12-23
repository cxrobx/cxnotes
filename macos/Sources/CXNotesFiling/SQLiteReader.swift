import Foundation
import SQLite3
import CXNotesKit

/// A read-only SQLite query into loose JSON rows — the replacement for the JS
/// `spawn('/usr/bin/sqlite3', ['-readonly', '-json', db, sql])`.
///
/// cxmail's database is FOREIGN (invariant #14): it is opened with
/// `SQLITE_OPEN_READONLY` and additionally `PRAGMA query_only = ON`, so no code
/// path here can write to it. WAL means these reads never block cxmail's
/// writes. Every failure is a typed result string, never a throw, so a schema
/// change in cxmail degrades the calendar instead of crashing a poll (gotcha #9).
public enum SQLiteReader {
    public enum Result: Equatable, Sendable {
        case rows([[String: JSONValue]])
        case error(String)
    }

    /// Run `sql` against `dbPath`. Bounded by `timeoutMs` (busy wait + a
    /// progress-handler deadline that interrupts a runaway statement).
    public static func query(dbPath: String, sql: String, timeoutMs: Int = 5000) -> Result {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let openRc = sqlite3_open_v2(dbPath, &db, flags, nil)
        defer { if db != nil { sqlite3_close_v2(db) } }
        guard openRc == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            return .error("sqlite-open-\(openRc): \(msg)")
        }
        sqlite3_busy_timeout(db, Int32(timeoutMs))
        _ = sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)

        // Deadline: the progress handler returns non-zero → SQLITE_INTERRUPT.
        let deadline = Deadline(at: Date().addingTimeInterval(Double(timeoutMs) / 1000))
        let box = Unmanaged.passRetained(deadline)
        defer { box.release() }
        sqlite3_progress_handler(db, 1000, { ctx in
            guard let ctx else { return 0 }
            return Unmanaged<Deadline>.fromOpaque(ctx).takeUnretainedValue().expired ? 1 : 0
        }, box.toOpaque())

        var stmt: OpaquePointer?
        let prepRc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard prepRc == SQLITE_OK, let stmt else {
            return .error("sqlite-error-\(prepRc): \(String(cString: sqlite3_errmsg(db)))")
        }

        var rows: [[String: JSONValue]] = []
        let cols = sqlite3_column_count(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            if rc == SQLITE_INTERRUPT || deadline.expired { return .error("timeout") }
            guard rc == SQLITE_ROW else {
                return .error("sqlite-error-\(rc): \(String(cString: sqlite3_errmsg(db)))")
            }
            var row: [String: JSONValue] = [:]
            for i in 0..<cols {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: row[name] = .number(Double(sqlite3_column_int64(stmt, i)))
                case SQLITE_FLOAT: row[name] = .number(sqlite3_column_double(stmt, i))
                case SQLITE_NULL: row[name] = .null
                default:
                    if let text = sqlite3_column_text(stmt, i) {
                        row[name] = .string(String(cString: text))
                    } else {
                        row[name] = .null
                    }
                }
            }
            rows.append(row)
        }
        return .rows(rows)
    }

    final class Deadline {
        let at: Date
        init(at: Date) { self.at = at }
        var expired: Bool { Date() >= at }
    }
}
