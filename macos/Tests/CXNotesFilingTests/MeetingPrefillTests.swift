import XCTest
@testable import CXNotesFiling
import CXNotesKit

/// What a manual Start opens the pre-record prompt with.
final class MeetingPrefillTests: XCTestCase {
    let now = JSDate.parse("2026-12-01T14:00:00Z")!
    let me = CalendarAttendee(name: "me", email: "me@example.com", isCurrentUser: true)
    let ty = CalendarAttendee(name: "Ty Example", email: "ty@example.com")

    func ev(_ title: String, _ start: String, _ end: String, uid: String? = nil, attendees: [CalendarAttendee]? = nil,
            notes: String? = nil) -> CalendarEvent {
        let s = JSDate.isoString(JSDate.parse(start)!)
        return CalendarEvent(id: title, occurrenceFingerprint: uid.map { "cxmail:\($0):\(s)" } ?? "ek|\(title)",
                             title: title, startTime: s, endTime: JSDate.isoString(JSDate.parse(end)!),
                             attendees: attendees ?? [me, ty], notes: notes)
    }

    func testInProgressBeatsUpcomingAndOnlyWithinFifteenMinutes() {
        let current = ev("Now", "2026-12-01T13:30:00Z", "2026-12-01T14:30:00Z")
        let soon = ev("Soon", "2026-12-01T14:10:00Z", "2026-12-01T14:40:00Z")
        let later = ev("Later", "2026-12-01T14:20:00Z", "2026-12-01T15:00:00Z")
        XCTAssertEqual(MeetingPrefill.pickEvent([soon, current, later], now: now)?.title, "Now")
        XCTAssertEqual(MeetingPrefill.pickEvent([later, soon], now: now)?.title, "Soon")
        XCTAssertNil(MeetingPrefill.pickEvent([later], now: now), "20 minutes out is not this meeting")
    }

    func testOnlyWhatTheBannerWouldOffer() {
        let flight = ev("Flight to Denver", "2026-12-01T13:30:00Z", "2026-12-01T16:00:00Z", attendees: [me])
        let lunch = ev("Lunch with Ty", "2026-12-01T13:45:00Z", "2026-12-01T14:45:00Z")
        XCTAssertNil(MeetingPrefill.pickEvent([flight], now: now), "a one-person entry is not a meeting")
        XCTAssertNil(MeetingPrefill.pickEvent([lunch], now: now, denylist: ["Lunch"]))
    }

    func testCalendarNamesItAndThePrepSuppliesTheAgenda() {
        let event = ev("Chris & Ty Meeting", "2026-12-01T14:05:00Z", "2026-12-01T15:00:00Z", uid: "abc@google.com",
                       notes: "Join: https://meet.google.com/x")
        let prep = CopilotPrep(id: "p1", title: "Ty — pricing", eventUid: "abc@google.com",
                               attendees: ["Ty Example"], agenda: ["Pricing tiers", "Next steps"])
        let other = CopilotPrep(id: "p2", title: "Other", eventUid: "zzz")
        XCTAssertEqual(MeetingPrefill.cxmailEventUid(event), "abc@google.com")
        let matched = MeetingPrefill.matchPrep([other, prep], event: event, now: now)
        XCTAssertEqual(matched?.id, "p1")
        let seed = MeetingPrefill.seed(event: event, prep: matched)
        XCTAssertEqual(seed?.title, "Chris & Ty Meeting")
        XCTAssertEqual(seed?.participants, "Ty Example", "the user is left out")
        XCTAssertEqual(seed?.agenda, "- Pricing tiers\n- Next steps")
    }

    func testAnEventKitMeetingMatchesAPrepByTitleAndTime() {
        let event = ev("Board call", "2026-12-01T14:00:00Z", "2026-12-01T15:00:00Z")
        let near = CopilotPrep(id: "near", title: "board call ", startsAt: JSDate.parse("2026-12-01T14:05:00Z"))
        let lastWeek = CopilotPrep(id: "old", title: "Board call", startsAt: JSDate.parse("2026-11-24T14:00:00Z"))
        XCTAssertNil(MeetingPrefill.cxmailEventUid(event))
        XCTAssertEqual(MeetingPrefill.matchPrep([lastWeek, near], event: event, now: now)?.id, "near")
    }

    func testAPrepAloneFillsTheFormWhenTheCalendarHasNothing() {
        let prep = CopilotPrep(id: "p", title: "Call set up by text", startsAt: JSDate.parse("2026-12-01T14:10:00Z"),
                               attendees: ["Sam Example"], agenda: ["Intro"])
        let tomorrow = CopilotPrep(id: "t", title: "Tomorrow", startsAt: JSDate.parse("2026-12-02T14:00:00Z"))
        let matched = MeetingPrefill.matchPrep([tomorrow, prep], event: nil, now: now)
        XCTAssertEqual(matched?.id, "p")
        let seed = MeetingPrefill.seed(event: nil, prep: matched)
        XCTAssertEqual(seed?.title, "Call set up by text")
        XCTAssertEqual(seed?.participants, "Sam Example")
        XCTAssertEqual(seed?.agenda, "- Intro")
        XCTAssertNil(MeetingPrefill.seed(event: nil, prep: nil))
    }

    func testReadsStagedPrepsAndSkipsWhatItCannotUse() throws {
        let dir = NSTemporaryDirectory() + "cxnotes-preps-\(UUID().uuidString)"
        FS.mkdirp(dir)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let good: JSONValue = ["version": 1, "id": "abc", "title": "Pricing call", "eventUid": "uid-1",
                               "startsAt": "2026-12-01T14:00:00.000Z", "endsAt": .null,
                               "attendees": [["name": "Ty Example", "email": "ty@example.com"], ["name": "", "email": "sam@example.com"]],
                               "agenda": ["Tiers", "  ", "Next steps"]]
        JSONFile.write(good, to: join(dir, "abc.json"))
        JSONFile.write(["version": 2, "title": "future format"], to: join(dir, "v2.json"))
        try "{not json".write(toFile: join(dir, "broken.json"), atomically: true, encoding: .utf8)
        try "ignore me".write(toFile: join(dir, "notes.txt"), atomically: true, encoding: .utf8)
        let preps = MeetingPrefill.loadCopilotPreps(dir: dir)
        XCTAssertEqual(preps.count, 1)
        XCTAssertEqual(preps[0].eventUid, "uid-1")
        XCTAssertEqual(preps[0].attendees, ["Ty Example", "sam@example.com"])
        XCTAssertEqual(preps[0].agenda, ["Tiers", "Next steps"])
        XCTAssertNil(preps[0].endsAt)
        XCTAssertEqual(MeetingPrefill.loadCopilotPreps(dir: join(dir, "missing")), [])
        XCTAssertEqual(MeetingPrefill.copilotStagedDir(home: "/Users/x", environment: [:]), "/Users/x/.meeting-copilot/staged")
        XCTAssertEqual(MeetingPrefill.copilotStagedDir(home: "/Users/x", environment: ["COPILOT_STAGED_DIR": "/d"]), "/d")
    }
}
