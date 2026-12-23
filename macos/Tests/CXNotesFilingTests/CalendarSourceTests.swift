import XCTest
import SQLite3
import CXNotesKit
@testable import CXNotesFiling

private func iso(_ s: String) -> Date { JSDate.parse(s)! }

/// Canned rows in, recorded SQL out — the Swift stand-in for the JS fake spawn.
final class FakeQuery: @unchecked Sendable {
    let result: SQLiteReader.Result
    /// What the Google Calendar query answers (`gcal_events`).
    let gcalResult: SQLiteReader.Result
    /// The invite query (`calendar_events`).
    let sql = Box<String>()
    let gcalSQL = Box<String>()
    init(_ result: SQLiteReader.Result, gcal: SQLiteReader.Result = .rows([])) { self.result = result; self.gcalResult = gcal }
    var runner: CxmailCalendarSource.QueryRunner {
        { [self] _, sql in
            if sql.contains("FROM gcal_events") { self.gcalSQL.set(sql); return self.gcalResult }
            self.sql.set(sql); return self.result
        }
    }
}

func makeCxmail(rows: [[String: JSONValue]] = [], result: SQLiteReader.Result? = nil, available: Bool = true,
                minConfidence: JSONValue = 0.7, now: Date? = nil,
                gcal: SQLiteReader.Result = .rows([])) -> (CxmailCalendarSource, FakeQuery) {
    let q = FakeQuery(result ?? .rows(rows), gcal: gcal)
    let fixedNow = now
    let src = CxmailCalendarSource(dbPath: "/fake/cxmail.db", getMinConfidence: { minConfidence },
                                   fileExists: { _ in available }, runQuery: q.runner,
                                   now: { fixedNow ?? Date() })
    return (src, q)
}

final class CxmailHelperTests: XCTestCase {
    func testIsDateOnly() {
        XCTAssertTrue(CxmailCalendarSource.isDateOnly("2026-06-17"))
        XCTAssertFalse(CxmailCalendarSource.isDateOnly("2026-06-17T14:00:00Z"))
        XCTAssertFalse(CxmailCalendarSource.isDateOnly("2026-06-17T14:00:00"))
    }

    func testParseCxmailDate() {
        XCTAssertEqual(CxmailCalendarSource.parseCxmailDate("2026-06-17T14:00:00Z").map(JSDate.isoString), "2026-06-17T14:00:00.000Z")
        XCTAssertNil(CxmailCalendarSource.parseCxmailDate("nonsense"))
        XCTAssertNil(CxmailCalendarSource.parseCxmailDate(""))
        XCTAssertNil(CxmailCalendarSource.parseCxmailDate(nil))
    }

    func testFloatingIsLocalDistinctFromUTC() {
        let chicago = TimeZone(identifier: "America/Chicago")!
        let floating = CxmailCalendarSource.parseCxmailDate("2026-06-19T10:00:00", timeZone: chicago)!
        XCTAssertEqual(JSDate.isoString(floating), "2026-06-19T15:00:00.000Z", "10:00 CDT is 15:00 UTC")
        XCTAssertNotEqual(floating, CxmailCalendarSource.parseCxmailDate("2026-06-19T10:00:00Z"))
    }

    func testParseIcsAttendeesUnfoldsAndReadsPartstat() {
        let ics = ["BEGIN:VEVENT", "ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=ACCEPTED;CN=Bob",
                   " bee:mailto:bob@example.com", "ATTENDEE;PARTSTAT=NEEDS-ACTION;CN=Chris:mailto:chris@example.com",
                   "SUMMARY:Sync", "END:VEVENT"].joined(separator: "\r\n")
        let att = CxmailCalendarSource.parseIcsAttendees(ics)
        XCTAssertEqual(att.count, 2)
        XCTAssertEqual(att[0].email, "bob@example.com")
        XCTAssertEqual(att[0].status, "accepted")
        XCTAssertEqual(att[1].name, "Chris")
        XCTAssertEqual(att[1].status, "needs-action")
        XCTAssertEqual(CxmailCalendarSource.parseIcsAttendees(nil), [])
        XCTAssertEqual(CxmailCalendarSource.parseIcsAttendees(""), [])
    }

    func testRoomsDroppedAndLocalPartFallback() {
        let ics = ["ATTENDEE;CN=Alice:mailto:alice@x.com",
                   "ATTENDEE;CUTYPE=ROOM;CN=Big Conf Room:mailto:room-big@resource.calendar.google.com",
                   "ATTENDEE;CUTYPE=RESOURCE;CN=Projector:mailto:proj@resource.calendar.google.com"].joined(separator: "\r\n")
        let att = CxmailCalendarSource.parseIcsAttendees(ics)
        XCTAssertEqual(att.map(\.email), ["alice@x.com"], "only the human attendee survives")
        let dana = CxmailCalendarSource.parseIcsAttendees("ATTENDEE;PARTSTAT=ACCEPTED:mailto:dana@example.com")
        XCTAssertEqual(dana.first?.name, "dana")
        XCTAssertEqual(dana.first?.email, "dana@example.com")
    }

    func testCleanTitle() {
        XCTAssertEqual(CxmailCalendarSource.cleanTitle("Accepted: Weekly Sync"), "Weekly Sync")
        XCTAssertEqual(CxmailCalendarSource.cleanTitle("Declined: 1:1"), "1:1")
        XCTAssertEqual(CxmailCalendarSource.cleanTitle("Tentatively accepted: Review"), "Review")
        XCTAssertEqual(CxmailCalendarSource.cleanTitle("Plain Title"), "Plain Title")
        XCTAssertEqual(CxmailCalendarSource.cleanTitle("   "), "Untitled meeting")
        XCTAssertEqual(CxmailCalendarSource.cleanTitle(nil), "Untitled meeting")
    }

    func testCleanDescription() {
        let desc = ["Discuss the roadmap.", "-::~:~::~:~:~:~:~:~:~:~:~:~:~::-",
                    "Join with Google Meet: https://meet.google.com/abc", "-::~:~::~:~:~:~:~:~:~:~:~:~:~::-"].joined(separator: "\n")
        let out = CxmailCalendarSource.cleanDescription(desc)
        XCTAssertTrue(out.contains("Discuss the roadmap."))
        XCTAssertFalse(out.contains("-::~"))
        XCTAssertFalse(out.contains("meet.google.com"))
        XCTAssertEqual(CxmailCalendarSource.cleanDescription("Agenda here\n-::~:~::~:~:~:~:~:~"), "Agenda here")
        XCTAssertEqual(CxmailCalendarSource.cleanDescription(""), "")
        XCTAssertEqual(CxmailCalendarSource.cleanDescription(nil), "")
    }

    func testResolveEventTimeTzidIsDSTCorrect() {
        let resolved = CxmailCalendarSource.resolveEventTime("2026-06-17T09:30:00", rawIcs: "DTSTART;TZID=America/Chicago:20260617T093000",
                                                             prop: "DTSTART")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Chicago")!
        let c = cal.dateComponents([.hour, .minute], from: resolved)
        XCTAssertEqual(c.hour, 9); XCTAssertEqual(c.minute, 30)
        XCTAssertNotEqual(JSDate.isoString(resolved), "2026-06-17T09:30:00.000Z")
        // Winter: CST (UTC-6), so the offset differs from the summer case.
        let winter = CxmailCalendarSource.resolveEventTime("2026-01-15T09:30:00", rawIcs: "DTSTART;TZID=America/Chicago:20260115T093000", prop: "DTSTART")!
        XCTAssertEqual(JSDate.isoString(winter), "2026-01-15T15:30:00.000Z")
        XCTAssertEqual(JSDate.isoString(resolved), "2026-06-17T14:30:00.000Z")
    }

    func testResolveEventTimeZAndFloating() {
        XCTAssertEqual(CxmailCalendarSource.resolveEventTime("2026-06-17T14:00:00Z", rawIcs: nil, prop: "DTSTART").map(JSDate.isoString),
                       "2026-06-17T14:00:00.000Z")
        XCTAssertEqual(CxmailCalendarSource.resolveEventTime("2026-06-19T10:00:00", rawIcs: nil, prop: "DTSTART"),
                       JSDate.parse("2026-06-19T10:00:00"))
        XCTAssertNil(CxmailCalendarSource.resolveEventTime("nonsense", rawIcs: nil, prop: "DTSTART"))
    }
}

final class CxmailSourceTests: XCTestCase {
    let NOW = iso("2026-06-17T13:30:00Z")

    var rows: [[String: JSONValue]] {
        [
            ["id": 58, "summary": "ZPR / Synergy Catalyst Advisors Zoom Meeting", "description": "https://us02web.zoom.us/j/88316438982",
             "location": "", "dtstart": "2026-06-17T14:00:00Z", "dtend": nil, "organizer_name": "", "organizer_email": "",
             "status": "", "method": nil, "rsvp_status": "needs-action", "source": "detected", "confidence": 0.95, "raw_ics": nil],
            ["id": 31, "summary": "Therapy Session", "description": "", "location": "", "dtstart": "2026-06-17T14:30:00Z",
             "dtend": "2026-06-17T15:00:00Z", "organizer_name": "Aaron", "organizer_email": "aaron@example.com",
             "status": "CONFIRMED", "method": "REQUEST", "rsvp_status": "needs-action", "source": "ics", "confidence": nil,
             "raw_ics": "ATTENDEE;CN=Bob:mailto:bob@x.com\r\nATTENDEE;CN=Chris:mailto:chris@x.com"],
            ["id": 99, "summary": "Far future", "dtstart": "2026-06-20T10:00:00Z", "dtend": nil, "rsvp_status": "needs-action",
             "source": "ics", "confidence": nil, "raw_ics": nil],
        ]
    }

    func testMapsRowsWindowSynthesisedEndMeetingWorthy() async {
        let (src, _) = makeCxmail(rows: rows, now: NOW)
        let r = await src.getUpcomingEvents(windowMinutes: 120)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.events.count, 2, "far-future row dropped by the window")
        let d = r.events[0]
        XCTAssertEqual(d.id, "cxmail-58")
        let startMin = Int(iso("2026-06-17T14:00:00Z").timeIntervalSince1970 * 1000) / 60000
        XCTAssertEqual(d.occurrenceFingerprint, "cxmail:zpr / synergy catalyst advisors zoom meeting|\(startMin):2026-06-17T14:00:00.000Z")
        XCTAssertEqual(d.startTime, "2026-06-17T14:00:00.000Z")
        XCTAssertEqual(d.endTime, "2026-06-17T15:00:00.000Z", "null dtend → start + 60m")
        XCTAssertTrue(d.meetingWorthy)
        XCTAssertEqual(d.cxmailSource, "detected")
        XCTAssertEqual(d.confidence, 0.95)
        XCTAssertEqual(d.attendees, [])
        let ics = r.events[1]
        XCTAssertEqual(ics.id, "cxmail-31")
        XCTAssertEqual(ics.endTime, "2026-06-17T15:00:00.000Z", "real dtend preserved")
        XCTAssertEqual(ics.attendees.count, 2)
        XCTAssertEqual(ics.organizer?.email, "aaron@example.com")
        XCTAssertEqual(ics.confidence, .null)
    }

    func testDeclinedInviteMappedDeclinedByMe() async {
        var row = rows[1]; row["rsvp_status"] = "declined"
        let (src, _) = makeCxmail(rows: [row], now: NOW)
        let r = await src.getUpcomingEvents(windowMinutes: 120)
        XCTAssertTrue(r.events[0].declinedByMe)
    }

    func testEligibilitySQL() async {
        let (src, q) = makeCxmail(minConfidence: 0.8)
        _ = await src.getUpcomingEvents(windowMinutes: 60)
        let sql = q.sql.get()!
        XCTAssertTrue(sql.contains("dismissed = 0"))
        XCTAssertTrue(sql.contains("upper(method) != 'CANCEL'"))
        XCTAssertTrue(sql.contains("source = 'detected' AND confidence >= 0.8"))
        XCTAssertTrue(sql.contains("datetime(dtstart) >= datetime('now', '-1 day')"), "the coarse window stays in SQL (gotcha #9)")
        XCTAssertTrue(sql.contains("event_uid") && sql.contains("created_at"))
    }

    func testConfidenceClampedAndDefaultsAndNeutralisesInjection() async {
        let (hi, qh) = makeCxmail(minConfidence: 5); _ = await hi.getUpcomingEvents(windowMinutes: 60)
        XCTAssertTrue(qh.sql.get()!.contains("confidence >= 1)"))
        let (nan, qn) = makeCxmail(minConfidence: .number(.nan)); _ = await nan.getUpcomingEvents(windowMinutes: 60)
        XCTAssertTrue(qn.sql.get()!.contains("confidence >= 0.7"))
        let (inj, qi) = makeCxmail(minConfidence: "0.7; DROP TABLE calendar_events;--"); _ = await inj.getUpcomingEvents(windowMinutes: 60)
        let sql = qi.sql.get()!
        XCTAssertFalse(sql.contains("DROP TABLE") || sql.contains("--") || sql.uppercased().contains("UNION"))
        XCTAssertTrue(sql.contains("confidence >= 0.7"))
    }

    func testCurrentEventSpansNow() async {
        let (src, _) = makeCxmail(rows: rows, now: iso("2026-06-17T14:15:00Z"))
        let r = await src.getCurrentEvent()
        XCTAssertEqual(r.event?.id, "cxmail-58")
        let (src2, _) = makeCxmail(rows: rows, now: iso("2026-06-17T20:00:00Z"))
        let none = await src2.getCurrentEvent()
        XCTAssertNil(none.event)
        XCTAssertNil(none.error)
    }

    func testUnavailableShortCircuitsWithoutQuerying() async {
        let (src, q) = makeCxmail(available: false)
        let perm = await src.ensurePermission()
        XCTAssertEqual(perm, .denied)
        let u = await src.getUpcomingEvents(windowMinutes: 60)
        XCTAssertEqual(u, UpcomingEventsResult(events: [], error: "cxmail-unavailable"))
        let c = await src.getCurrentEvent()
        XCTAssertEqual(c, CurrentEventResult(event: nil, error: "cxmail-unavailable"))
        XCTAssertNil(q.sql.get(), "never queried")
        let (ok, _) = makeCxmail()
        let granted = await ok.ensurePermission()
        XCTAssertEqual(granted, .granted)
    }

    func testQueryErrorsAreTypedNeverThrown() async {
        let (src, _) = makeCxmail(result: .error("sqlite-error-5: database is locked"))
        let r = await src.getUpcomingEvents(windowMinutes: 60)
        XCTAssertEqual(r.events, [])
        XCTAssertTrue(r.error!.hasPrefix("sqlite-error-5"))
        let (empty, _) = makeCxmail(rows: [])
        let e = await empty.getUpcomingEvents(windowMinutes: 60)
        XCTAssertEqual(e, UpcomingEventsResult(events: []))
    }

    func testFloatingLocalDtstart() async {
        let floating = "2026-06-17T23:00:00"
        let start = JSDate.parse(floating)!
        let (src, _) = makeCxmail(rows: [["id": 7, "summary": "Floating", "dtstart": .string(floating), "dtend": nil, "source": "ics",
                                          "confidence": nil, "rsvp_status": "needs-action", "raw_ics": nil]],
                                  now: start.addingTimeInterval(-30 * 60))
        let r = await src.getUpcomingEvents(windowMinutes: 60)
        XCTAssertEqual(r.events.count, 1)
        XCTAssertEqual(r.events[0].startTime, JSDate.isoString(start))
        XCTAssertEqual(r.events[0].endTime, JSDate.isoString(start.addingTimeInterval(3600)))
    }

    func testDateOnlyIsAllDay() async {
        let (src, _) = makeCxmail(rows: [["id": 8, "summary": "All day", "dtstart": "2026-06-18", "dtend": nil, "source": "ics",
                                          "confidence": nil, "rsvp_status": "needs-action", "raw_ics": nil]],
                                  now: iso("2026-06-17T23:45:00Z"))
        let r = await src.getUpcomingEvents(windowMinutes: 60)
        XCTAssertEqual(r.events.count, 1)
        XCTAssertTrue(r.events[0].isAllDay)
        XCTAssertEqual(r.events[0].startTime, "2026-06-18T00:00:00.000Z")
        XCTAssertEqual(r.events[0].endTime, "2026-06-18T01:00:00.000Z")
    }

    func testDtendSynthesisedWhenNullMalformedOrBeforeStart() async {
        for bad: JSONValue in [nil, "garbage", "2026-06-17T13:00:00Z"] {
            let (src, _) = makeCxmail(rows: [["id": 9, "summary": "X", "dtstart": "2026-06-17T14:00:00Z", "dtend": bad, "source": "detected",
                                              "confidence": 0.95, "rsvp_status": "needs-action", "raw_ics": nil]],
                                      now: iso("2026-06-17T13:45:00Z"))
            let r = await src.getUpcomingEvents(windowMinutes: 60)
            XCTAssertEqual(r.events[0].endTime, "2026-06-17T15:00:00.000Z", "dtend=\(bad)")
        }
    }

    // Normalisation: dedup / reschedule / RSVP union / null-UID / cancellations

    func at(_ name: String, _ email: String) -> JSONValue { .string("ATTENDEE;CN=\(name):mailto:\(email)") }

    func testDedupAcrossMailboxesUnionsAttendees() async {
        let rows: [[String: JSONValue]] = [
            ["id": 10, "event_uid": "g@google.com", "summary": "Sync", "dtstart": "2026-06-17T14:00:00Z", "dtend": "2026-06-17T14:30:00Z",
             "method": "REQUEST", "rsvp_status": "needs-action", "source": "ics", "confidence": nil, "created_at": "2026-06-01T00:00:00Z",
             "raw_ics": at("Alice", "alice@x.com")],
            ["id": 11, "event_uid": "g@google.com", "summary": "Accepted: Sync", "dtstart": "2026-06-17T14:00:00Z", "dtend": "2026-06-17T14:30:00Z",
             "method": "REPLY", "rsvp_status": "accepted", "source": "ics", "confidence": nil, "created_at": "2026-06-02T00:00:00Z",
             "raw_ics": at("Bob", "bob@x.com")],
        ]
        let (src, _) = makeCxmail(rows: rows, now: NOW)
        let r = await src.getUpcomingEvents(windowMinutes: 720)
        XCTAssertEqual(r.events.count, 1)
        XCTAssertEqual(r.events[0].title, "Sync", "Accepted: prefix stripped from the winner")
        XCTAssertEqual(r.events[0].occurrenceFingerprint, "cxmail:g@google.com:2026-06-17T14:00:00.000Z")
        XCTAssertEqual(r.events[0].attendees.map(\.email).sorted(), ["alice@x.com", "bob@x.com"])
    }

    func testRescheduleNewestCreatedAtWins() async {
        let rows: [[String: JSONValue]] = [
            ["id": 20, "event_uid": "r@google.com", "summary": "Standup", "dtstart": "2026-06-17T14:00:00Z", "dtend": "2026-06-17T14:15:00Z",
             "method": "REQUEST", "source": "ics", "created_at": "2026-06-01T00:00:00Z"],
            ["id": 21, "event_uid": "r@google.com", "summary": "Standup (moved)", "dtstart": "2026-06-17T15:00:00Z", "dtend": "2026-06-17T15:15:00Z",
             "method": "REQUEST", "source": "ics", "created_at": "2026-06-10T00:00:00Z"],
        ]
        let (src, _) = makeCxmail(rows: rows, now: NOW)
        let r = await src.getUpcomingEvents(windowMinutes: 720)
        XCTAssertEqual(r.events.count, 1)
        XCTAssertEqual(r.events[0].title, "Standup (moved)")
        XCTAssertEqual(r.events[0].startTime, "2026-06-17T15:00:00.000Z")
        XCTAssertEqual(r.events[0].endTime, "2026-06-17T15:15:00.000Z")
    }

    func testRSVPReplyUnion() async {
        let rows: [[String: JSONValue]] = [
            ["id": 30, "event_uid": "p@google.com", "summary": "Accepted: Planning", "dtstart": "2026-06-17T16:00:00Z", "method": "REPLY",
             "source": "ics", "created_at": "2026-06-05T00:00:00Z", "raw_ics": at("Carol", "carol@x.com")],
            ["id": 31, "event_uid": "p@google.com", "summary": "Accepted: Planning", "dtstart": "2026-06-17T16:00:00Z", "method": "REPLY",
             "source": "ics", "created_at": "2026-06-06T00:00:00Z", "raw_ics": at("Dave", "dave@x.com")],
        ]
        let (src, _) = makeCxmail(rows: rows, now: NOW)
        let r = await src.getUpcomingEvents(windowMinutes: 720)
        XCTAssertEqual(r.events.count, 1)
        XCTAssertEqual(r.events[0].title, "Planning")
        XCTAssertEqual(r.events[0].attendees.map(\.email).sorted(), ["carol@x.com", "dave@x.com"])
    }

    func testNullUidDetectedRowsDoNotCollapse() async {
        let base: [String: JSONValue] = ["dtend": nil, "method": nil, "source": "detected", "confidence": 0.95,
                                         "created_at": "2026-06-17T00:00:00Z", "raw_ics": nil, "event_uid": nil]
        var a = base; a["id"] = 40; a["summary"] = "Zoom with ZPR"; a["dtstart"] = "2026-06-17T14:00:00Z"
        var b = base; b["id"] = 41; b["summary"] = "Zoom with Synergy"; b["dtstart"] = "2026-06-17T14:30:00Z"
        let (src, _) = makeCxmail(rows: [a, b], now: NOW)
        let r = await src.getUpcomingEvents(windowMinutes: 720)
        XCTAssertEqual(r.events.count, 2)
    }

    func testCancelledRowsExcluded() async {
        let rows: [[String: JSONValue]] = [
            ["id": 50, "event_uid": "c@google.com", "summary": "Cancelled meeting", "dtstart": "2026-06-17T14:00:00Z",
             "status": "CANCELLED", "method": "REQUEST", "source": "ics"],
            ["id": 51, "event_uid": "c2@google.com", "summary": "Withdrawn", "dtstart": "2026-06-17T14:00:00Z",
             "status": "CONFIRMED", "method": "CANCEL", "source": "ics"],
        ]
        let (src, _) = makeCxmail(rows: rows, now: NOW)
        let r = await src.getUpcomingEvents(windowMinutes: 720)
        XCTAssertEqual(r.events.count, 0)
    }
}

/// The REAL read path against a temp SQLite file with cxmail's
/// `calendar_events` schema (only the columns the source selects + `dismissed`).
final class CxmailSQLiteTests: XCTestCase {
    var dbPath: String!

    override func setUp() {
        dbPath = join(Fixture.tempDir("cxmail-db-"), "cxmail.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        let schema = """
        CREATE TABLE calendar_events (
          id INTEGER PRIMARY KEY, account_id TEXT, event_uid TEXT, summary TEXT, description TEXT, location TEXT,
          dtstart TEXT, dtend TEXT, organizer_name TEXT, organizer_email TEXT, status TEXT, method TEXT,
          rsvp_status TEXT, source TEXT, confidence REAL, raw_ics TEXT, created_at TEXT, dismissed INTEGER DEFAULT 0);
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    func insert(_ sql: String) {
        var db: OpaquePointer?
        sqlite3_open(dbPath, &db)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        sqlite3_close(db)
    }

    func utc(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    func testReadsEligibleRowsReadOnly() async {
        let soon = Date().addingTimeInterval(20 * 60)
        insert("""
        INSERT INTO calendar_events (id, event_uid, summary, dtstart, dtend, source, confidence, method, rsvp_status, raw_ics, created_at)
        VALUES (1, 'u1@x', 'Planning', '\(utc(soon))', NULL, 'ics', NULL, 'REQUEST', 'needs-action',
                'ATTENDEE;CN=Alice:mailto:alice@x.com', '2026-01-01T00:00:00Z'),
               (2, NULL, 'Low confidence', '\(utc(soon))', NULL, 'detected', 0.2, NULL, 'needs-action', NULL, '2026-01-01T00:00:00Z'),
               (3, 'u3@x', 'Dismissed', '\(utc(soon))', NULL, 'ics', NULL, 'REQUEST', 'needs-action', NULL, '2026-01-01T00:00:00Z');
        UPDATE calendar_events SET dismissed = 1 WHERE id = 3;
        """)
        let src = CxmailCalendarSource(dbPath: dbPath)
        XCTAssertTrue(src.isAvailable())
        let r = await src.getUpcomingEvents(windowMinutes: 60)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.events.map(\.id), ["cxmail-1"])
        XCTAssertEqual(r.events.first?.attendees.first?.email, "alice@x.com")
    }

    func testOpenIsReadOnly() {
        let r = SQLiteReader.query(dbPath: dbPath, sql: "INSERT INTO calendar_events (id) VALUES (9);")
        guard case .error(let e) = r else { return XCTFail("a write must be refused") }
        XCTAssertTrue(e.hasPrefix("sqlite-error-"), e)
        let count = SQLiteReader.query(dbPath: dbPath, sql: "SELECT count(*) AS n FROM calendar_events;")
        XCTAssertEqual(count, .rows([["n": 0]]))
    }

    func testSchemaDriftIsATypedError() async {
        // A cxmail without `created_at` (an older or newer schema).
        let path = join(Fixture.tempDir("cxmail-drift-"), "cxmail.db")
        var db: OpaquePointer?
        sqlite3_open(path, &db)
        sqlite3_exec(db, "CREATE TABLE calendar_events (id INTEGER, summary TEXT, dtstart TEXT, dismissed INTEGER, source TEXT);", nil, nil, nil)
        sqlite3_close(db)
        let r = await CxmailCalendarSource(dbPath: path).getUpcomingEvents(windowMinutes: 60)
        XCTAssertEqual(r.events, [])
        XCTAssertTrue(r.error?.hasPrefix("sqlite-error-") == true, r.error ?? "nil")
    }

    func testMissingDatabaseIsUnavailable() async {
        let src = CxmailCalendarSource(dbPath: "/nope/cxmail.db")
        XCTAssertFalse(src.isAvailable())
        let r = await src.getCurrentEvent()
        XCTAssertEqual(r.error, "cxmail-unavailable")
    }
}

final class AttendeeMergeTests: XCTestCase {
    func who(_ email: String, name: String = "", role: String = "", status: String = "unknown", me: Bool = false) -> CalendarAttendee {
        CalendarAttendee(name: name, email: email, role: role, status: status, isCurrentUser: me)
    }
    let base = CalendarEvent(title: "ZPR sync", startTime: "2026-08-21T14:00:00.000Z")

    func testNormaliseTitle() {
        XCTAssertEqual(AttendeeMerge.normaliseTitle("ZPR Training Academy Studio — Access and Next Steps"),
                       AttendeeMerge.normaliseTitle("ZPR Training Academy Studio - Access and Next Steps"))
        XCTAssertEqual(AttendeeMerge.normaliseTitle("Accepted: Weekly sync"), "weekly sync")
        XCTAssertEqual(AttendeeMerge.normaliseTitle("Updated invitation: Accepted: Weekly sync"), "weekly sync")
        XCTAssertEqual(AttendeeMerge.normaliseTitle("Cancelled: Weekly sync"), "weekly sync")
        XCTAssertNotEqual(AttendeeMerge.normaliseTitle("ZPR sync"), AttendeeMerge.normaliseTitle("QRS sync"))
    }

    func testFindMatch() {
        let skew = CalendarEvent(title: "ZPR sync", startTime: "2026-08-21T14:00:30.000Z")
        XCTAssertEqual(AttendeeMerge.findMatch(base, [skew]), skew)
        XCTAssertNil(AttendeeMerge.findMatch(base, [CalendarEvent(title: "ZPR sync", startTime: "2026-08-21T14:30:00.000Z")]))
        let a = CalendarEvent(title: "ZPR sync", startTime: "2026-08-21T14:00:00.000Z", attendees: [who("a@x.com")])
        let b = CalendarEvent(title: "ZPR sync", startTime: "2026-08-21T14:00:00.000Z", attendees: [who("b@x.com")])
        XCTAssertNil(AttendeeMerge.findMatch(base, [a, b]), "a tie enriches nothing")
        XCTAssertNil(AttendeeMerge.findMatch(CalendarEvent(title: "", startTime: base.startTime), [base]))
        XCTAssertNil(AttendeeMerge.findMatch(CalendarEvent(title: "ZPR sync", startTime: "not-a-date"), [base]))
        XCTAssertNil(AttendeeMerge.findMatch(base, []))
        XCTAssertNil(AttendeeMerge.findMatch(base, nil))
    }

    func testMergeAttendees() {
        let merged = AttendeeMerge.mergeAttendees([who("evan@ibexco06.example", name: "Evan Lewis", status: "accepted")],
                                                  [who("tony@zprcompany.example", name: "Tony Richards", status: "pending")])
        XCTAssertEqual(merged.map(\.email), ["evan@ibexco06.example", "tony@zprcompany.example"])
        let me = AttendeeMerge.mergeAttendees([who("chris@example.org")], [who("chris@example.org", me: true)])
        XCTAssertEqual(me.count, 1)
        XCTAssertTrue(me[0].isCurrentUser, "the user never ends up in their own participant list")
        XCTAssertEqual(AttendeeMerge.mergeAttendees([who("Evan@Ibexco06.example")], [who("evan@ibexco06.example")]).count, 1)
        let filled = AttendeeMerge.mergeAttendees([who("tony@zprcompany.example")],
                                                  [who("tony@zprcompany.example", name: "Tony Richards", role: "required", status: "pending")])
        XCTAssertEqual(filled[0].name, "Tony Richards")
        XCTAssertEqual(filled[0].status, "pending")
        XCTAssertEqual(filled[0].role, "required")
        XCTAssertEqual(AttendeeMerge.mergeAttendees([who("", name: "Victor")], [who("", name: "Victor")]).count, 1)
        XCTAssertEqual(AttendeeMerge.mergeAttendees([who("", name: "")], []), [])
        XCTAssertEqual(AttendeeMerge.mergeAttendees(nil, nil), [])
    }

    func testEnrichRecoversNonRespondersGotcha21() {
        let fromMail = CalendarEvent(title: "ZPR Training Academy Studio — Access and Next Steps", startTime: "2026-08-21T14:00:00.000Z",
                                     attendees: [who("evan@ibexco06.example", name: "Evan Lewis", status: "accepted"),
                                                 who("dominic@acmecatalystadvisors.example", name: "Dominic Sawyer", status: "accepted")])
        let fromEK = CalendarEvent(title: "ZPR Training Academy Studio - Access and Next Steps", startTime: "2026-08-21T14:00:30.000Z",
                                   attendees: [who("chris@example.org", me: true),
                                               who("tony@zprcompany.example", name: "Tony Richards", status: "pending"),
                                               who("victor@zprcompany.example", name: "Victor", status: "pending"),
                                               who("evan@ibexco06.example", name: "Evan Lewis", status: "accepted")])
        let out = AttendeeMerge.enrichEvent(fromMail, [fromEK])
        let emails = out.attendees.map(\.email)
        XCTAssertTrue(emails.contains("tony@zprcompany.example"), "the non-responder is recovered")
        XCTAssertTrue(emails.contains("victor@zprcompany.example"))
        XCTAssertEqual(emails.count, 5)
        XCTAssertEqual(out.attendeesCompletedFrom, "macos")
    }

    func testEnrichNothingToAddOrUnmatchedIsUnchanged() {
        var event = base; event.attendees = [who("evan@ibexco06.example")]
        var cand = base; cand.attendees = [who("evan@ibexco06.example")]
        XCTAssertEqual(AttendeeMerge.enrichEvent(event, [cand]), event)
        XCTAssertNil(AttendeeMerge.enrichEvent(event, [cand]).attendeesCompletedFrom)
        XCTAssertEqual(AttendeeMerge.enrichEvent(event, [CalendarEvent(title: "Other", startTime: base.startTime)]), event)
        XCTAssertEqual(AttendeeMerge.enrichEvents([], []), [])
        XCTAssertEqual(AttendeeMerge.enrichEvents([event], []), [event])
    }

    func testEnrichNeverRemoves() {
        var event = base; event.attendees = [who("gone@x.com"), who("evan@ibexco06.example")]
        var cand = base; cand.attendees = [who("evan@ibexco06.example"), who("new@x.com")]
        XCTAssertTrue(AttendeeMerge.enrichEvent(event, [cand]).attendees.contains { $0.email == "gone@x.com" })
    }
}

/// Configurable stub source.
final class StubSource: CalendarSource, @unchecked Sendable {
    let label: String
    var available: Bool
    var permission: CalendarPermission
    var upcoming: @Sendable (Int) async -> UpcomingEventsResult
    var current: @Sendable () async -> CurrentEventResult
    let upcomingCalls = Counter()
    let currentCalls = Counter()
    let permissionCalls = Counter()

    init(_ label: String, available: Bool = true, permission: CalendarPermission = .granted,
         upcoming: @escaping @Sendable (Int) async -> UpcomingEventsResult = { _ in UpcomingEventsResult(events: []) },
         current: @escaping @Sendable () async -> CurrentEventResult = { CurrentEventResult(event: nil) }) {
        self.label = label; self.available = available; self.permission = permission
        self.upcoming = upcoming; self.current = current
    }
    func isAvailable() -> Bool { available }
    func ensurePermission() async -> CalendarPermission { permissionCalls.bump(); return permission }
    func getUpcomingEvents(windowMinutes: Int) async -> UpcomingEventsResult { upcomingCalls.bump(); return await upcoming(windowMinutes) }
    func getCurrentEvent() async -> CurrentEventResult { currentCalls.bump(); return await current() }
}

final class FallbackSourceTests: XCTestCase {
    func tagged(_ label: String) -> StubSource {
        StubSource(label, upcoming: { _ in UpcomingEventsResult(events: [CalendarEvent(id: label)]) },
                   current: { CurrentEventResult(event: CalendarEvent(id: label)) })
    }

    func testModeMacosAlwaysEventKit() async {
        let c = tagged("cxmail"), m = tagged("macos")
        m.permission = .notDetermined
        let src = FallbackCalendarSource(cxmail: c, macos: m, getMode: { "macos" })
        let p = await src.ensurePermission()
        XCTAssertEqual(p, .notDetermined)
        let u = await src.getUpcomingEvents(windowMinutes: 1)
        XCTAssertEqual(u.events.map(\.id), ["macos"])
        XCTAssertEqual(src.getActiveLabel(), "macos")
    }

    func testModeCxmailForcedEvenWhenUnavailable() async {
        let c = tagged("cxmail"); c.available = false
        let src = FallbackCalendarSource(cxmail: c, macos: tagged("macos"), getMode: { "cxmail" })
        _ = await src.ensurePermission()
        XCTAssertEqual(src.getActiveLabel(), "cxmail")
    }

    func testAutoPicksCxmailWhenAvailableElseMacos() async {
        let src = FallbackCalendarSource(cxmail: tagged("cxmail"), macos: tagged("macos"), getMode: { "auto" })
        _ = await src.ensurePermission()
        let cur = await src.getCurrentEvent()
        XCTAssertEqual(cur.event?.id, "cxmail")
        let c = tagged("cxmail"); c.available = false
        let fb = FallbackCalendarSource(cxmail: c, macos: tagged("macos"), getMode: { nil })
        _ = await fb.ensurePermission()
        XCTAssertEqual(fb.getActiveLabel(), "macos")
    }

    func testLazyPickBeforeEnsurePermission() async {
        let src = FallbackCalendarSource(cxmail: tagged("cxmail"), macos: tagged("macos"))
        let u = await src.getUpcomingEvents(windowMinutes: 1)
        XCTAssertEqual(u.events.map(\.id), ["cxmail"])
    }

    func testOnPickFiresOnChange() async {
        let picks = ListBox<String>()
        let src = FallbackCalendarSource(cxmail: tagged("cxmail"), macos: tagged("macos"), getMode: { "auto" },
                                         onPick: { l, m in picks.append("\(l)/\(m)") })
        _ = await src.ensurePermission()
        _ = await src.ensurePermission()
        XCTAssertEqual(picks.all, ["cxmail/auto"])
    }

    // Attendee completion from EventKit

    static let event = CalendarEvent(title: "ZPR sync", startTime: "2026-08-21T14:00:00.000Z")
    static func person(_ e: String) -> CalendarAttendee { CalendarAttendee(name: "", email: e, role: "", status: "unknown") }

    final class Clock: @unchecked Sendable { var ms: Double = 1000 }

    func completing(macosPermission: CalendarPermission = .granted, macosFails: Bool = false, mode: String = "auto")
        -> (FallbackCalendarSource, StubSource, StubSource, Clock) {
        var one = Self.event; one.attendees = [Self.person("evan@ibexco06.example")]
        var two = Self.event; two.attendees = [Self.person("evan@ibexco06.example"), Self.person("tony@zprcompany.example")]
        let cx = StubSource("cxmail", upcoming: { [one] _ in UpcomingEventsResult(events: [one]) },
                            current: { [one] in CurrentEventResult(event: one) })
        let mac = StubSource("macos", permission: macosPermission,
                             upcoming: { [two] _ in macosFails ? UpcomingEventsResult(events: [], error: "helper-exit-1") : UpcomingEventsResult(events: [two]) },
                             current: { [two] in macosFails ? CurrentEventResult(event: nil, error: "helper-exit-1") : CurrentEventResult(event: two) })
        let clock = Clock()
        let src = FallbackCalendarSource(cxmail: cx, macos: mac, getMode: { mode }, now: { clock.ms }, rosterCacheTtlMs: 60000)
        return (src, cx, mac, clock)
    }

    func testCxmailModeCompletesRosterFromEventKit() async {
        let (src, _, _, _) = completing()
        _ = await src.ensurePermission()
        let u = await src.getUpcomingEvents(windowMinutes: 30)
        XCTAssertEqual(u.events[0].attendees.map(\.email), ["evan@ibexco06.example", "tony@zprcompany.example"])
        let c = await src.getCurrentEvent()
        XCTAssertTrue(c.event!.attendees.contains { $0.email == "tony@zprcompany.example" })
    }

    func testDeniedEventKitCostsOnlyTheCompletion() async {
        let (src, _, mac, _) = completing(macosPermission: .denied)
        let p = await src.ensurePermission()
        XCTAssertEqual(p, .granted, "cxmail's own answer survives")
        let u = await src.getUpcomingEvents(windowMinutes: 30)
        XCTAssertEqual(u.events[0].attendees.map(\.email), ["evan@ibexco06.example"])
        XCTAssertEqual(mac.upcomingCalls.value, 0, "no helper call when it cannot help")
    }

    func testFailingEventKitDegradesToUnenriched() async {
        let (src, _, _, _) = completing(macosFails: true)
        _ = await src.ensurePermission()
        let u = await src.getUpcomingEvents(windowMinutes: 30)
        XCTAssertEqual(u.events[0].attendees.map(\.email), ["evan@ibexco06.example"])
    }

    func testRosterIsCachedPerWindowAndRefreshesAfterTTL() async {
        let (src, _, mac, clock) = completing()
        _ = await src.ensurePermission()
        for _ in 0..<3 { _ = await src.getUpcomingEvents(windowMinutes: 30) }
        XCTAssertEqual(mac.upcomingCalls.value, 1)
        clock.ms += 60001
        _ = await src.getUpcomingEvents(windowMinutes: 30)
        XCTAssertEqual(mac.upcomingCalls.value, 2, "refreshes once the TTL lapses")
        _ = await src.getUpcomingEvents(windowMinutes: 120)
        XCTAssertEqual(mac.upcomingCalls.value, 3, "a different window is a different cache entry")
    }

    func testMacosModeNeverDoubleQueries() async {
        let (src, _, mac, _) = completing(mode: "macos")
        _ = await src.ensurePermission()
        _ = await src.getUpcomingEvents(windowMinutes: 30)
        XCTAssertEqual(mac.upcomingCalls.value, 1)
    }

    func testEmptyCxmailResultSkipsCompletion() async {
        let (src, cx, mac, _) = completing()
        _ = await src.ensurePermission()
        cx.upcoming = { _ in UpcomingEventsResult(events: []) }
        let u = await src.getUpcomingEvents(windowMinutes: 30)
        XCTAssertEqual(u, UpcomingEventsResult(events: []))
        XCTAssertEqual(mac.upcomingCalls.value, 0)
    }
}

final class MacOSSourceTests: XCTestCase {
    func source(_ code: Int32, _ stdout: String = "", calls: ListBox<[String]>? = nil) -> MacOSCalendarSource {
        MacOSCalendarSource { args in
            calls?.append(args)
            return .init(code: code, stdout: stdout, stderr: "")
        }
    }

    func testUpcomingSuccessParsesAndPassesWindow() async {
        let calls = ListBox<[String]>()
        let ev: JSONValue = ["id": "e1", "occurrenceFingerprint": "cal:e1:2026-06-17T15:00:00Z", "title": "Kickoff",
                             "startTime": "2026-06-17T15:00:00Z", "endTime": "2026-06-17T15:30:00Z", "isAllDay": false,
                             "attendees": [["name": "Bob", "email": "bob@x.com", "role": "required", "status": "accepted", "isCurrentUser": false]],
                             "declinedByMe": false]
        let r = await source(0, JSONValue.array([ev]).serializedString(), calls: calls).getUpcomingEvents(windowMinutes: 5)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.events.count, 1)
        XCTAssertEqual(r.events[0].attendees.first?.name, "Bob")
        XCTAssertEqual(calls.all, [["upcoming", "--window-minutes", "5"]])
    }

    func testExitCodesAreTypedErrors() async {
        let denied = await source(2).getUpcomingEvents(windowMinutes: 5)
        XCTAssertEqual(denied.error, "permission-denied")
        let nd = await source(3).getCurrentEvent()
        XCTAssertEqual(nd.error, "not-determined")
        let failed = await source(-1).getCurrentEvent()
        XCTAssertEqual(failed.error, "helper-exit--1")
        let bad = await source(0, "{not valid").getUpcomingEvents(windowMinutes: 5)
        XCTAssertTrue(bad.error?.hasPrefix("parse-failed") == true)
        XCTAssertEqual(bad.events, [])
        let shape = await source(0, "{}").getUpcomingEvents(windowMinutes: 5)
        XCTAssertEqual(shape.error, "unexpected-shape")
    }

    func testCurrentNullIsNotAnError() async {
        let r = await source(0, "null\n").getCurrentEvent()
        XCTAssertNil(r.error)
        XCTAssertNil(r.event)
    }

    func testEnsurePermissionMapping() async {
        let g = await source(0).ensurePermission()
        let d = await source(2).ensurePermission()
        let n = await source(3).ensurePermission()
        let e = await source(1).ensurePermission()
        XCTAssertEqual([g, d, n, e], [.granted, .denied, .notDetermined, .denied], "an error is denied, so nothing loops")
    }
}
