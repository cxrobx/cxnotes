import XCTest
@testable import CXNotesFiling
import CXNotesKit

/// cxmail's synced Google Calendar (`gcal_events`) is read alongside its
/// emailed invites. Found on the first real install: a meeting made in Google
/// Calendar with no emailed invite never reached the banner or the panel.
final class CxmailGcalTests: XCTestCase {
    let NOW = JSDate.parse("2026-12-01T13:50:00Z")!

    func gcalRow(id: Int, uid: String?, summary: String, start: String, end: String, status: String = "CONFIRMED",
                 attendees: String? = nil, location: String? = nil, updated: String = "2026-11-30T10:00:00Z") -> [String: JSONValue] {
        ["id": .string("gcal-\(id)"), "event_uid": uid.map(JSONValue.string) ?? .null, "summary": .string(summary),
         "description": "", "location": location.map(JSONValue.string) ?? .null, "dtstart": .string(start), "dtend": .string(end),
         "organizer_name": "", "organizer_email": "", "status": .string(status), "method": .null,
         "rsvp_status": "accepted", "source": "gcal", "confidence": 1, "raw_ics": .null,
         "created_at": .string(updated), "attendees_json": attendees.map(JSONValue.string) ?? .null]
    }

    func testAGoogleOnlyMeetingIsAnEventWithItsRosterAndMeetLink() async {
        let attendees = #"[{"email":"me@example.com","responseStatus":"accepted","self":true,"organizer":true},"# +
            #"{"email":"ty@example.com","displayName":"Ty Example","responseStatus":"accepted"},"# +
            #"{"email":"room@resource.example.com","resource":true}]"#
        let (src, _) = makeCxmail(rows: [], now: NOW, gcal: .rows([
            gcalRow(id: 1, uid: "abc123@google.com", summary: "Chris & Ty Meeting", start: "2026-12-01T14:00:00Z",
                    end: "2026-12-01T15:00:00Z", attendees: attendees, location: "https://meet.google.com/abc-defg-hij"),
        ]))
        let r = await src.getUpcomingEvents(windowMinutes: 60)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.events.count, 1)
        let ev = r.events[0]
        XCTAssertEqual(ev.title, "Chris & Ty Meeting")
        XCTAssertEqual(ev.occurrenceFingerprint, "cxmail:abc123@google.com:2026-12-01T14:00:00.000Z")
        XCTAssertEqual(ev.attendees.map { $0.name }, ["me", "Ty Example"], "the room is not a person")
        XCTAssertEqual(ev.attendees.first?.isCurrentUser, true, "Google says which attendee is the user")
        XCTAssertEqual(MeetingTemplate.buildPreRecordSeed(from: ev)?.participants, "Ty Example")
        XCTAssertEqual(MeetingTemplate.extractJoinUrl(ev), "https://meet.google.com/abc-defg-hij")
    }

    func testGoogleIsTheRecordForAnInviteItAlsoHas() async {
        // The invite says 14:00; the meeting was moved to 14:30 in Google.
        let invite: [String: JSONValue] = [
            "id": 7, "event_uid": "uid-1", "summary": "Check In", "description": "", "location": "",
            "dtstart": "2026-12-01T14:00:00Z", "dtend": "2026-12-01T14:30:00Z", "organizer_name": "", "organizer_email": "",
            "status": "CONFIRMED", "method": "REQUEST", "rsvp_status": "needs-action", "source": "ics", "confidence": .null,
            "raw_ics": .null, "created_at": "2026-11-20 10:00:00"]
        let (src, _) = makeCxmail(rows: [invite], now: NOW, gcal: .rows([
            gcalRow(id: 2, uid: "uid-1", summary: "Check In", start: "2026-12-01T14:30:00Z", end: "2026-12-01T15:00:00Z"),
        ]))
        let r = await src.getUpcomingEvents(windowMinutes: 120)
        XCTAssertEqual(r.events.count, 1, "one meeting, not two")
        XCTAssertEqual(r.events[0].startTime, "2026-12-01T14:30:00.000Z", "the rescheduled time wins")
    }

    func testAGoogleCancellationRetiresTheInvite() async {
        let invite: [String: JSONValue] = [
            "id": 7, "event_uid": "uid-2", "summary": "Sync", "dtstart": "2026-12-01T14:00:00Z", "dtend": "2026-12-01T14:30:00Z",
            "status": "CONFIRMED", "method": "REQUEST", "rsvp_status": "accepted", "source": "ics", "confidence": .null,
            "raw_ics": .null, "created_at": "2026-11-20 10:00:00"]
        let (src, _) = makeCxmail(rows: [invite], now: NOW, gcal: .rows([
            gcalRow(id: 3, uid: "uid-2", summary: "Sync", start: "2026-12-01T14:00:00Z", end: "2026-12-01T14:30:00Z",
                    status: "CANCELLED"),
        ]))
        let r = await src.getUpcomingEvents(windowMinutes: 120)
        XCTAssertTrue(r.events.isEmpty, "cancelled in Google, so not offered")
    }

    func testRecurringInstancesStaySeparateAndTwoAccountsCollapse() async {
        let (src, _) = makeCxmail(rows: [], now: NOW, gcal: .rows([
            gcalRow(id: 4, uid: "weekly", summary: "Standup", start: "2026-12-01T14:00:00Z", end: "2026-12-01T14:15:00Z"),
            gcalRow(id: 5, uid: "weekly", summary: "Standup", start: "2026-12-01T14:00:00Z", end: "2026-12-01T14:15:00Z",
                    updated: "2026-11-30T11:00:00Z"),   // the same meeting on a second account
            gcalRow(id: 6, uid: "weekly", summary: "Standup", start: "2026-12-08T14:00:00Z", end: "2026-12-08T14:15:00Z"),
        ]))
        let r = await src.getUpcomingEvents(windowMinutes: 60 * 24 * 10)
        XCTAssertEqual(r.events.map { $0.startTime }, ["2026-12-01T14:00:00.000Z", "2026-12-08T14:00:00.000Z"])
    }

    func testAMissingGoogleTableLeavesInvitesAsBefore() async {
        let invite: [String: JSONValue] = [
            "id": 8, "event_uid": "uid-3", "summary": "Invite only", "dtstart": "2026-12-01T14:00:00Z", "dtend": "2026-12-01T14:30:00Z",
            "status": "CONFIRMED", "method": "REQUEST", "rsvp_status": "accepted", "source": "ics", "confidence": .null,
            "raw_ics": .null, "created_at": "2026-11-20 10:00:00"]
        let (src, _) = makeCxmail(rows: [invite], now: NOW, gcal: .error("no such table: gcal_events"))
        let r = await src.getUpcomingEvents(windowMinutes: 120)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.events.map { $0.title }, ["Invite only"])
    }

    func testAFlightIsNotAMeetingButAOneToOneAndACallAre() async {
        let me = #"{"email":"me@example.com","self":true}"#
        let (src, _) = makeCxmail(rows: [], now: NOW, gcal: .rows([
            gcalRow(id: 10, uid: "flight", summary: "Flight to Denver", start: "2026-12-01T14:00:00Z", end: "2026-12-01T16:00:00Z",
                    attendees: "[\(me)]", location: "Atlanta ATL"),
            gcalRow(id: 11, uid: "one2one", summary: "Coffee", start: "2026-12-01T14:05:00Z", end: "2026-12-01T14:35:00Z",
                    attendees: #"[{"email":"me@example.com","self":true},{"email":"x@example.com"}]"#),
            gcalRow(id: 12, uid: "solo-call", summary: "Office hours", start: "2026-12-01T14:10:00Z", end: "2026-12-01T15:00:00Z",
                    attendees: "[\(me)]", location: "https://zoom.us/j/123456789"),
            gcalRow(id: 13, uid: "bday", summary: "Happy birthday!", start: "2026-12-01", end: "2026-12-02"),
        ]))
        let r = await src.getUpcomingEvents(windowMinutes: 60 * 24)
        let offered = r.events.filter { MeetingFilter.passes($0) }.map { $0.title }
        XCTAssertEqual(offered, ["Coffee", "Office hours"])
    }

    func testCurrentEventComesFromGoogleToo() async {
        let (src, _) = makeCxmail(rows: [], now: NOW, gcal: .rows([
            gcalRow(id: 9, uid: "now", summary: "In progress", start: "2026-12-01T13:30:00Z", end: "2026-12-01T14:30:00Z"),
        ]))
        let r = await src.getCurrentEvent()
        XCTAssertEqual(r.event?.title, "In progress")
    }

    /// The real SQL against a real SQLite file in cxmail's shape: proves the
    /// Google query parses, its `Z` timestamps pass the coarse window, and a
    /// cancelled Google row retires its invite end to end.
    func testTheRealQueriesRunAgainstACxmailShapedDatabase() async throws {
        let dir = NSTemporaryDirectory() + "cxnotes-gcal-\(UUID().uuidString)"
        FS.mkdirp(dir)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let db = join(dir, "cxmail.db")
        let soon = Date().addingTimeInterval(20 * 60), end = soon.addingTimeInterval(30 * 60)
        let s = JSDate.isoString(soon).replacingOccurrences(of: ".000", with: "")
        let e = JSDate.isoString(end).replacingOccurrences(of: ".000", with: "")
        let sql = """
        CREATE TABLE calendar_events (id INTEGER PRIMARY KEY, event_uid TEXT, summary TEXT, description TEXT, location TEXT,
          dtstart TEXT, dtend TEXT, organizer_name TEXT, organizer_email TEXT, status TEXT, method TEXT, rsvp_status TEXT,
          source TEXT, confidence REAL, raw_ics TEXT, created_at TEXT, dismissed INTEGER DEFAULT 0);
        CREATE TABLE gcal_events (id INTEGER PRIMARY KEY, ical_uid TEXT, summary TEXT, description TEXT, location TEXT,
          hangout_link TEXT, dtstart TEXT, dtend TEXT, organizer_name TEXT, organizer_email TEXT, status TEXT,
          self_response_status TEXT, attendees_json TEXT, updated TEXT, created_at TEXT);
        INSERT INTO calendar_events (event_uid, summary, dtstart, dtend, status, method, source, created_at)
          VALUES ('gone', 'Cancelled in Google', '\(s)', '\(e)', 'CONFIRMED', 'REQUEST', 'ics', '2026-11-01');
        INSERT INTO gcal_events (ical_uid, summary, dtstart, dtend, status, updated)
          VALUES ('gone', 'Cancelled in Google', '\(s)', '\(e)', 'cancelled', '2026-11-30T00:00:00Z');
        INSERT INTO gcal_events (ical_uid, summary, hangout_link, dtstart, dtend, status, self_response_status, attendees_json, updated)
          VALUES ('live', 'Google only', 'https://meet.google.com/xyz', '\(s)', '\(e)', 'confirmed', 'accepted',
                  '[{"email":"a@example.com","self":true},{"email":"b@example.com","displayName":"Bee"}]', '2026-11-30T00:00:00Z');
        """
        let made = try await ProcessRunner.run("/usr/bin/sqlite3", [db, sql], timeout: 10)
        XCTAssertEqual(made.exitCode, 0, made.stderr)
        let src = CxmailCalendarSource(dbPath: db)
        let r = await src.getUpcomingEvents(windowMinutes: 60)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.events.map { $0.title }, ["Google only"])
        XCTAssertEqual(r.events.first?.location, "https://meet.google.com/xyz")
        XCTAssertEqual(MeetingTemplate.buildPreRecordSeed(from: r.events[0])?.participants, "Bee")
    }
}
