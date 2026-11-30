import Foundation
import CXNotesKit

/// cxmail calendar source — port of `services/calendarSources/cxmailCalendarSource.js`.
///
/// Reads meeting events out of cxmail's local SQLite store so CXNotes can
/// surface meetings that never reached the macOS Calendar (an unanswered `.ics`
/// invite, a Zoom link cxmail detected in a body). READ-ONLY (invariant #14):
/// the JS spawned `/usr/bin/sqlite3 -readonly -json`; this opens the file with
/// `SQLITE_OPEN_READONLY` + `query_only` instead, with the same SQL and the same
/// coarse `now - 1 day` window.
///
/// cxmail's DB is foreign, per-mailbox and inconsistent about dates (gotcha #9):
/// one row per invite × mailbox, reschedules share an `event_uid`, RSVPs arrive
/// as `METHOD:REPLY` rows, `dtstart` is UTC `Z`, floating local, or floating
/// with a `TZID` in `raw_ics`, and `detected` rows have no `dtend`. So the source
/// fetches → resolves times → groups by UID → emits ONE clean event per meeting.
/// Precision and dedup live here, never in the SQL (tightening the SQL window
/// would skew by the UTC offset). Fewer events than rows is expected.
///
/// Public surface: `CxmailCalendarSource(...)` (a `CalendarSource`), and the
/// pure helpers `resolveEventTime`, `cleanTitle`, `cleanDescription`,
/// `parseIcsAttendees`, `isDateOnly`, `parseCxmailDate`.
public final class CxmailCalendarSource: CalendarSource, @unchecked Sendable {
    public static let queryTimeoutMs = 5000
    /// Detected events have no dtend — synthesise this span.
    public static let defaultMeetingMinutes = 60
    public static let defaultMinConfidence = 0.7
    /// Cap the description carried into the skeleton.
    public static let maxNotesChars = 2000

    /// The columns mapped; both queries select identically. `event_uid` drives
    /// cross-mailbox dedup; `created_at` picks the winning row.
    public static let columns =
        "id, event_uid, summary, description, location, dtstart, dtend, organizer_name, organizer_email, " +
        "status, method, rsvp_status, source, confidence, raw_ics, created_at"

    public typealias QueryRunner = @Sendable (_ dbPath: String, _ sql: String) async -> SQLiteReader.Result

    let dbPath: String
    let getMinConfidence: @Sendable () -> JSONValue
    let fileExists: @Sendable (String) -> Bool
    let defaultMinutes: Int
    let runQuery: QueryRunner
    let now: @Sendable () -> Date

    /// - Parameters:
    ///   - getMinConfidence: live read of `cxmailCalendarMinConfidence`.
    ///   - runQuery: injected for tests; production runs `SQLiteReader.query`
    ///     off the caller's thread with the 5 s bound.
    public init(dbPath: String = AppPaths.default.cxmailDatabase,
                getMinConfidence: @escaping @Sendable () -> JSONValue = { .number(CxmailCalendarSource.defaultMinConfidence) },
                fileExists: @escaping @Sendable (String) -> Bool = { FS.exists($0) },
                defaultMinutes: Int = CxmailCalendarSource.defaultMeetingMinutes,
                timeoutMs: Int = CxmailCalendarSource.queryTimeoutMs,
                runQuery: QueryRunner? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.dbPath = dbPath
        self.getMinConfidence = getMinConfidence
        self.fileExists = fileExists
        self.defaultMinutes = defaultMinutes
        self.now = now
        self.runQuery = runQuery ?? { path, sql in
            await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .utility).async {
                    cont.resume(returning: SQLiteReader.query(dbPath: path, sql: sql, timeoutMs: timeoutMs))
                }
            }
        }
    }

    /// Sync availability gate used by the auto-fallback selector. (The JS also
    /// required the sqlite3 CLI; the C API needs nothing beyond the DB file.)
    public func isAvailable() -> Bool { fileExists(dbPath) }

    /// No TCC prompt for cxmail — availability of its DB is the whole gate.
    public func ensurePermission() async -> CalendarPermission { isAvailable() ? .granted : .denied }

    /// Clamp the live threshold to [0, 1], defaulting on anything non-finite.
    func minConfidence() -> Double {
        let n = jsNumber(getMinConfidence())
        if !n.isFinite { return Self.defaultMinConfidence }
        return min(1, max(0, n))
    }

    /// Not dismissed, not a cancellation, and either an `.ics` invite or a
    /// `detected` event at/above the threshold. The threshold is a clamped number
    /// we control, so inlining it cannot inject.
    func eligibilityClause() -> String {
        "dismissed = 0 AND (method IS NULL OR upper(method) != 'CANCEL') " +
            "AND (source = 'ics' OR (source = 'detected' AND confidence >= \(jsNumberString(minConfidence()))))"
    }

    func upcomingSQL() -> String {
        "SELECT \(Self.columns) FROM calendar_events " +
            "WHERE \(eligibilityClause()) " +
            "AND datetime(dtstart) >= datetime('now', '-1 day') " +
            "ORDER BY dtstart ASC LIMIT 100;"
    }

    func currentSQL() -> String {
        "SELECT \(Self.columns) FROM calendar_events " +
            "WHERE \(eligibilityClause()) " +
            "AND datetime(dtstart) >= datetime('now', '-1 day') " +
            "AND datetime(dtstart) <= datetime('now', '+1 day') " +
            "ORDER BY dtstart ASC LIMIT 100;"
    }

    /// cxmail's synced Google Calendar (`gcal_events`), mapped onto the invite
    /// columns so one normaliser handles both. Google is the calendar of
    /// record: reschedules and cancellations land here, and meetings with no
    /// emailed invite (made in Calendar, or on another account) exist ONLY
    /// here. Cancelled rows are fetched so they can retire the invite rows of
    /// the same meeting. A Meet link stands in for an empty location so the
    /// join URL is found (`extractJoinUrl` reads location first).
    func gcalSQL(withinOneDay: Bool) -> String {
        "SELECT 'gcal-' || id AS id, ical_uid AS event_uid, summary, description, " +
            "coalesce(nullif(location, ''), hangout_link) AS location, dtstart, dtend, organizer_name, organizer_email, " +
            "upper(coalesce(status, '')) AS status, NULL AS method, self_response_status AS rsvp_status, " +
            "'gcal' AS source, 1 AS confidence, NULL AS raw_ics, coalesce(updated, created_at) AS created_at, " +
            "attendees_json FROM gcal_events " +
            "WHERE datetime(dtstart) >= datetime('now', '-1 day') " +
            (withinOneDay ? "AND datetime(dtstart) <= datetime('now', '+1 day') " : "") +
            "ORDER BY dtstart ASC LIMIT 300;"
    }

    /// Invite rows plus Google Calendar rows. The Google table is newer than
    /// the invite table, so its absence (an older cxmail) or a failed read
    /// leaves the invite result exactly as before rather than failing it.
    func fetchRows(current: Bool) async -> SQLiteReader.Result {
        let invites = await runQuery(dbPath, current ? currentSQL() : upcomingSQL())
        guard case .rows(let inviteRows) = invites else { return invites }
        guard case .rows(let gcalRows) = await runQuery(dbPath, gcalSQL(withinOneDay: current)) else { return invites }
        return .rows(inviteRows + gcalRows)
    }

    // MARK: Pure helpers

    /// A bare date (YYYY-MM-DD) is an all-day event.
    public static func isDateOnly(_ s: String?) -> Bool {
        guard let s else { return false }
        return JSRegex(#"^\d{4}-\d{2}-\d{2}$"#).test(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// TZID-unaware parse: `Z` is UTC, a floating date-time is LOCAL wall
    /// clock, a bare date is UTC midnight (the `new Date(s)` rules).
    public static func parseCxmailDate(_ s: String?, timeZone: TimeZone = .current) -> Date? {
        JSDate.parse(s, timeZone: timeZone)
    }

    /// A property's TZID from a raw ICS body, e.g. `DTSTART;TZID=America/Chicago:...`.
    static func extractTzid(_ rawIcs: String?, prop: String) -> String? {
        guard let rawIcs, !rawIcs.isEmpty else { return nil }
        let unfolded = JSRegex(#"\r?\n[ \t]"#).replaceAll(rawIcs, with: "")
        guard let line = JSRegex("^\(prop)([^:\\r\\n]*):", .anchorsMatchLines).exec(unfolded),
              let params = line[1] else { return nil }
        guard let tz = JSRegex("TZID=([^;:]+)", .caseInsensitive).exec(params), let id = tz[1] else { return nil }
        return id.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Wall-clock in an IANA zone → absolute instant, DST-correct. Nil for an unknown zone.
    static func zonedWallTimeToUtc(_ wall: [Int], timeZone id: String) -> Date? {
        guard let tz = TimeZone(identifier: id) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.date(from: DateComponents(year: wall[0], month: wall[1], day: wall[2],
                                             hour: wall[3], minute: wall[4], second: wall[5]))
    }

    /// Resolve a dtstart/dtend: (1) UTC `Z`; (2) floating + a `TZID` in raw_ics →
    /// zoned, DST-correct; (3) anything else → the machine-local parser.
    public static func resolveEventTime(_ value: String?, rawIcs: String?, prop: String,
                                        timeZone: TimeZone = .current) -> Date? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        guard let m = JSRegex(#"^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(Z?)"#).exec(v) else {
            return parseCxmailDate(v, timeZone: timeZone)
        }
        let wall = (1...6).map { Int(m[$0] ?? "0") ?? 0 }
        if m[7] == "Z" {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "UTC")!
            return cal.date(from: DateComponents(year: wall[0], month: wall[1], day: wall[2],
                                                 hour: wall[3], minute: wall[4], second: wall[5]))
        }
        if let tzid = extractTzid(rawIcs, prop: prop), let d = zonedWallTimeToUtc(wall, timeZone: tzid) {
            return d
        }
        return parseCxmailDate(v, timeZone: timeZone)
    }

    static let rsvpPrefix = JSRegex(#"^(Accepted|Declined|Tentatively accepted|Tentative|Updated invitation)\s*:\s*"#,
                                    .caseInsensitive)

    /// Strip Google's RSVP-reply prefixes; empty → "Untitled meeting".
    public static func cleanTitle(_ summary: String?) -> String {
        let t = (summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = rsvpPrefix.replaceFirst(t, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Untitled meeting" : cleaned
    }

    /// Remove Google Calendar's `-::~:~:: … ::~:~::-` block, then any line that is
    /// only marker characters (cxmail sometimes stores just the first physical
    /// ICS line, leaving an unterminated marker). Length-capped.
    public static func cleanDescription(_ description: String?) -> String {
        guard let description, !description.isEmpty else { return "" }
        let markerRe = JSRegex(#"-::~[:~]*::-"#)
        let ns = description as NSString
        let markers = markerRe.re.matches(in: description, range: NSRange(location: 0, length: ns.length))
        var cleaned = description
        if markers.count >= 2 {
            let first = markers[0].range.location
            let last = markers[markers.count - 1].range
            cleaned = ns.substring(to: first) + ns.substring(from: last.location + last.length)
        }
        let bareMarker = JSRegex(#"^[-:~]+$"#)
        cleaned = cleaned.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .filter { line in
                let bare = line.filter { !$0.isWhitespace }
                return !(!bare.isEmpty && bareMarker.test(bare))
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.count > maxNotesChars ? String(cleaned.prefix(maxNotesChars)) + "…" : cleaned
    }

    /// Best-effort attendees from an `.ics` body. Rooms/resources
    /// (`CUTYPE=RESOURCE|ROOM`) are not people and are skipped; the name falls
    /// back to the email local-part. `isCurrentUser` can't be known from the ICS.
    public static func parseIcsAttendees(_ rawIcs: String?) -> [CalendarAttendee] {
        guard let rawIcs, !rawIcs.isEmpty else { return [] }
        let unfolded = JSRegex(#"\r?\n[ \t]"#).replaceAll(rawIcs, with: "")
        let isAttendee = JSRegex("^ATTENDEE[;:]", .caseInsensitive)
        let isRoom = JSRegex("CUTYPE=(RESOURCE|ROOM)", .caseInsensitive)
        let cnRe = JSRegex("CN=([^;:]+)", .caseInsensitive)
        let mailRe = JSRegex(#"mailto:([^\s;:>]+)"#, .caseInsensitive)
        let partRe = JSRegex("PARTSTAT=([^;:]+)", .caseInsensitive)
        var out: [CalendarAttendee] = []
        for line in JSRegex(#"\r?\n"#).split(unfolded) {
            if !isAttendee.test(line) { continue }
            if isRoom.test(line) { continue }
            let email = (mailRe.exec(line)?[1] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var name = ""
            if let cn = cnRe.exec(line)?[1] {
                name = JSRegex(#"^"|"$"#).replaceAll(cn, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if name.isEmpty || name == email, email.contains("@") {
                name = String(email.split(separator: "@", omittingEmptySubsequences: false)[0])
            }
            if name.isEmpty && email.isEmpty { continue }
            let status = partRe.exec(line)?[1]?.lowercased() ?? "unknown"
            out.append(CalendarAttendee(name: name, email: email, role: "", status: status, isCurrentUser: false))
        }
        return out
    }

    /// Google Calendar's `attendees_json`: `[{email, displayName?, responseStatus,
    /// self?, organizer?, resource?}]`. Unlike an ICS, it says which attendee is
    /// the user (`self`), so the seed can leave them out.
    public static func parseGcalAttendees(_ json: String?) -> [CalendarAttendee] {
        guard let json, !json.isEmpty, let list = (try? JSONValue.parse(json))?.arrayValue else { return [] }
        return list.compactMap { a in
            if a["resource"].boolValue == true { return nil }
            let email = (a["email"].stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var name = (a["displayName"].stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty, email.contains("@") { name = String(email.split(separator: "@", omittingEmptySubsequences: false)[0]) }
            if name.isEmpty && email.isEmpty { return nil }
            return CalendarAttendee(name: name, email: email, role: a["organizer"].boolValue == true ? "organizer" : "",
                                    status: (a["responseStatus"].stringValue ?? "unknown").lowercased(),
                                    isCurrentUser: a["self"].boolValue == true)
        }
    }

    // MARK: Normalisation

    struct Resolved {
        let row: [String: JSONValue]
        let start: Date
        let end: Date?
        func str(_ k: String) -> String? { row[k]?.stringValue }
        var createdAt: String { jsString(row["created_at"] ?? .null) }
    }

    struct Group {
        let key: String
        /// The id in the occurrence fingerprint. Equal to `key` for invites; a
        /// Google instance groups on uid + start (every instance of a
        /// recurring meeting shares the uid) but fingerprints on the uid, so
        /// an invite and its Google twin dismiss as one (invariant #8).
        var fingerprintKey: String? = nil
        var winner: Resolved
        var all: [Resolved]
    }

    /// A real invite UID collapses the same meeting across mailboxes and
    /// reschedules; a null-UID `detected` row falls back to `summary|startMinute`
    /// so distinct detected meetings don't collapse into one.
    func dedupKey(_ row: [String: JSONValue], startMs: Double) -> String {
        let uid = jsString(row["event_uid"] ?? .null)
        if !uid.isEmpty { return uid }
        let summary = (row["summary"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(summary)|\(jsNumberString((startMs / 60000).rounded(.down)))"
    }

    /// Raw rows → ONE clean event per meeting.
    ///
    /// Google Calendar rows (`source = 'gcal'`) are the calendar of record: an
    /// invite whose uid Google also has is dropped (Google carries the current
    /// time, roster and status, including a cancellation), and Google rows
    /// group per instance (uid + start minute), deduping the same meeting seen
    /// on two accounts without collapsing a recurring series.
    func normaliseRows(_ rows: [[String: JSONValue]]) -> [CalendarEvent] {
        let isGcal: ([String: JSONValue]) -> Bool = { jsString($0["source"] ?? .null) == "gcal" }
        let gcalUids = Set(rows.filter(isGcal).map { jsString($0["event_uid"] ?? .null) }.filter { !$0.isEmpty })
        var resolved: [Resolved] = []
        for row in rows {
            if !isGcal(row) {
                let uid = jsString(row["event_uid"] ?? .null)
                if !uid.isEmpty && gcalUids.contains(uid) { continue }
            }
            let status = jsString(row["status"] ?? .null).uppercased()
            let method = jsString(row["method"] ?? .null).uppercased()
            if status == "CANCELLED" || method == "CANCEL" { continue }
            let raw = row["raw_ics"]?.stringValue
            guard let start = Self.resolveEventTime(row["dtstart"]?.stringValue, rawIcs: raw, prop: "DTSTART") else { continue }
            let end = Self.resolveEventTime(row["dtend"]?.stringValue, rawIcs: raw, prop: "DTEND")
            resolved.append(Resolved(row: row, start: start, end: end))
        }

        // Group by dedup key, insertion-ordered; newest created_at wins.
        var order: [String] = []
        var groups: [String: Group] = [:]
        for r in resolved {
            var key = dedupKey(r.row, startMs: nowMs(r.start))
            var fingerprintKey: String?
            if isGcal(r.row) {
                fingerprintKey = key
                key = "gcal|\(key)|\(jsNumberString((nowMs(r.start) / 60000).rounded(.down)))"
            }
            if var g = groups[key] {
                g.all.append(r)
                if r.createdAt > g.winner.createdAt { g.winner = r }
                groups[key] = g
            } else {
                groups[key] = Group(key: key, fingerprintKey: fingerprintKey, winner: r, all: [r])
                order.append(key)
            }
        }
        return order.map { buildEvent(groups[$0]!) }
    }

    func buildEvent(_ g: Group) -> CalendarEvent {
        let winner = g.winner
        let startDate = winner.start
        let allDay = Self.isDateOnly(winner.str("dtstart"))
        var endDate = winner.end
        if endDate == nil || endDate! <= startDate {
            endDate = startDate.addingTimeInterval(Double(defaultMinutes) * 60)
        }

        // Newest-first for the "newest row that HAS the value" fallback — RSVP
        // replies carry no description/location/organiser.
        let newestFirst = g.all.enumerated().sorted { a, b in
            a.element.createdAt != b.element.createdAt ? a.element.createdAt > b.element.createdAt : a.offset < b.offset
        }.map(\.element)
        func pick(_ key: String) -> String {
            for r in newestFirst {
                let v = r.row[key] ?? .null
                switch v {
                case .null: continue
                case .string(let s): if s.isEmpty { continue } else { return s }
                case .number(let n): return jsNumberString(n)
                case .bool(let b): return b ? "true" : "false"
                default: continue
                }
            }
            return ""
        }

        // Attendee union across every row (a REPLY lists only the responder),
        // rooms excluded, deduped by email (or name when email-less).
        var attendees: [CalendarAttendee] = []
        var seen = Set<String>()
        for r in g.all {
            for a in Self.parseIcsAttendees(r.str("raw_ics")) + Self.parseGcalAttendees(r.str("attendees_json")) {
                let key = a.email.isEmpty ? "name:\(a.name.lowercased())" : a.email.lowercased()
                if seen.contains(key) { continue }
                seen.insert(key)
                attendees.append(a)
            }
        }

        let startISO = JSDate.isoString(startDate)
        let rowId = winner.row["id"].map { v -> String in
            if case .number(let n) = v { return jsNumberString(n) }
            return v.stringValue ?? "null"
        } ?? "undefined"
        var confidence: JSONValue = .null
        if case .number = winner.row["confidence"] ?? .null { confidence = winner.row["confidence"]! }
        var event = CalendarEvent(
            id: "cxmail-\(rowId)",
            // Per-group, not per-row: one event per UID-group, keyed on the dedup
            // key + the winner's resolved start.
            occurrenceFingerprint: "cxmail:\(g.fingerprintKey ?? g.key):\(startISO)",
            title: Self.cleanTitle(winner.str("summary")),
            startTime: startISO,
            endTime: JSDate.isoString(endDate!),
            isAllDay: allDay,
            calendarTitle: "cxmail",
            organizer: CalendarOrganiser(name: pick("organizer_name"), email: pick("organizer_email")),
            attendees: attendees,
            notes: Self.cleanDescription(pick("description")),
            location: pick("location"),
            declinedByMe: jsString(winner.row["rsvp_status"] ?? .null).lowercased() == "declined",
            meetingWorthy: true,
            cxmailSource: winner.row["source"] ?? .null,
            confidence: confidence)
        // An emailed invite is a meeting by provenance. A Google Calendar row
        // is not: that calendar also holds flights, stays and reminders. So
        // Google events keep the ≥ 2-attendee rule (Google lists the user, so a
        // one-to-one passes and a flight does not), unless a join link says it
        // is a call.
        if jsString(winner.row["source"] ?? .null) == "gcal" {
            event.meetingWorthy = MeetingTemplate.extractJoinUrl(event) != nil
        }
        return event
    }

    // MARK: Queries

    /// Events that START within the next `windowMinutes`: a coarse candidate set
    /// in SQL, normalised and windowed precisely here where date parsing is
    /// timezone-correct.
    public func getUpcomingEvents(windowMinutes: Int) async -> UpcomingEventsResult {
        guard isAvailable() else { return UpcomingEventsResult(events: [], error: "cxmail-unavailable") }
        let res = await fetchRows(current: false)
        guard case .rows(let rows) = res else {
            if case .error(let e) = res { return UpcomingEventsResult(events: [], error: e) }
            return UpcomingEventsResult(events: [])
        }
        let now = self.now()
        let windowEnd = now.addingTimeInterval(Double(windowMinutes) * 60)
        var events = normaliseRows(rows).filter { ev in
            guard let s = ev.startDate else { return false }
            return s >= now && s <= windowEnd
        }
        events = stableSorted(events) { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
        return UpcomingEventsResult(events: events)
    }

    /// The event whose [start, end) span contains now, or nil.
    public func getCurrentEvent() async -> CurrentEventResult {
        guard isAvailable() else { return CurrentEventResult(event: nil, error: "cxmail-unavailable") }
        let res = await fetchRows(current: true)
        guard case .rows(let rows) = res else {
            if case .error(let e) = res { return CurrentEventResult(event: nil, error: e) }
            return CurrentEventResult(event: nil)
        }
        let now = self.now()
        let events = stableSorted(normaliseRows(rows)) { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
        for ev in events where !ev.isAllDay {
            guard let start = ev.startDate, let end = ev.endDate else { continue }
            if start <= now && end > now { return CurrentEventResult(event: ev) }
        }
        return CurrentEventResult(event: nil)
    }
}

/// `Array.prototype.sort` is stable; Swift's `sort` is not guaranteed to be.
func stableSorted<T>(_ items: [T], by less: (T, T) -> Bool) -> [T] {
    items.enumerated().sorted { a, b in
        if less(a.element, b.element) { return true }
        if less(b.element, a.element) { return false }
        return a.offset < b.offset
    }.map(\.element)
}
