import XCTest
import CXNotesKit
@testable import CXNotesFiling

private let me = CalendarAttendee(name: "Chris", email: "chris@example.com", role: "required", status: "accepted", isCurrentUser: true)
private let bob = CalendarAttendee(name: "Bob", email: "bob@example.com", role: "required", status: "accepted", isCurrentUser: false)

/// The `makeEvent` of the JS suites: an eligible two-person meeting.
func makeEvent(title: String = "Project Kickoff", start: Date = Date().addingTimeInterval(60),
               end: Date? = nil, isAllDay: Bool = false, declinedByMe: Bool = false,
               attendees: [CalendarAttendee]? = nil, notes: String = "Agenda: align on Q3", location: String = "",
               fingerprint: String? = nil) -> CalendarEvent {
    let startISO = JSDate.isoString(start)
    let id = "cal-id-\(UUID().uuidString.prefix(6))"
    return CalendarEvent(id: id, occurrenceFingerprint: fingerprint ?? "cal:\(id):\(startISO)", title: title,
                         startTime: startISO, endTime: JSDate.isoString(end ?? Date().addingTimeInterval(30 * 60)),
                         isAllDay: isAllDay, calendarTitle: "Work",
                         organizer: CalendarOrganiser(name: "Alice", email: "alice@example.com"),
                         attendees: attendees ?? [bob, me], notes: notes, location: location, declinedByMe: declinedByMe)
}

final class MeetingFilterTests: XCTestCase {
    func ev(title: String = "Project Kickoff", allDay: Bool = false, declined: Bool = false,
            attendees: [CalendarAttendee] = [bob, me], worthy: Bool = false) -> CalendarEvent {
        CalendarEvent(title: title, isAllDay: allDay, attendees: attendees, declinedByMe: declined, meetingWorthy: worthy)
    }

    func testRules() {
        XCTAssertTrue(MeetingFilter.passes(ev(), denylist: ["Lunch", "Focus"]))
        XCTAssertFalse(MeetingFilter.passes(ev(attendees: [me])), "fewer than 2 attendees")
        XCTAssertFalse(MeetingFilter.passes(ev(allDay: true)))
        XCTAssertFalse(MeetingFilter.passes(ev(declined: true)))
        XCTAssertFalse(MeetingFilter.passes(ev(title: "Lunch with Bob"), denylist: ["Lunch", "Focus"]))
        XCTAssertFalse(MeetingFilter.passes(ev(title: "FOCUS Friday"), denylist: ["Lunch", "Focus"]))
        XCTAssertTrue(MeetingFilter.passes(ev(title: "Lunch with Bob")))
        XCTAssertTrue(MeetingFilter.passes(ev(title: "Lunch with Bob"), denylist: []))
        XCTAssertFalse(MeetingFilter.passes(nil))
        XCTAssertFalse(MeetingFilter.passes(json: "nope", denylist: []))
        XCTAssertTrue(MeetingFilter.passes(ev(title: "Standup"), denylist: ["", "   "]))
        XCTAssertEqual(MeetingFilter.defaultDenylist, ["Lunch", "Gym", "Focus", "Block", "OOO", "Holiday"])
        XCTAssertEqual(MeetingFilter.defaultDenylist, SettingsStore.defaults()["calendarDenylist"]?.stringArray)
    }

    func testMeetingWorthyBypassesOnlyTheAttendeeRule() {
        XCTAssertTrue(MeetingFilter.passes(ev(title: "ZPR Zoom Meeting", attendees: [], worthy: true)))
        XCTAssertFalse(MeetingFilter.passes(ev(allDay: true, attendees: [], worthy: true)))
        XCTAssertFalse(MeetingFilter.passes(ev(declined: true, attendees: [], worthy: true)))
        XCTAssertFalse(MeetingFilter.passes(ev(title: "Lunch break", attendees: [], worthy: true), denylist: ["Lunch"]))
        XCTAssertFalse(MeetingFilter.passes(ev(title: "Sync", attendees: [])), "EventKit path unchanged")
    }
}

final class MeetingTemplateTests: XCTestCase {
    let stamp = "2026-06-17T14:58:00.000Z"

    func event(title: String = "Project Kickoff", notes: String = "Agenda: align on Q3", location: String = "",
               attendees: [CalendarAttendee]? = nil) -> CalendarEvent {
        CalendarEvent(id: "evt-1", occurrenceFingerprint: "cal:ABC123:2026-06-17T15:00:00Z", title: title,
                      startTime: "2026-06-17T15:00:00Z", endTime: "2026-06-17T15:30:00Z",
                      organizer: CalendarOrganiser(name: "Alice", email: "alice@example.com"),
                      attendees: attendees ?? [bob, me], notes: notes, location: location)
    }

    func testSeedAndDisplayNames() {
        let seed = MeetingTemplate.buildPreRecordSeed(from: event())!
        XCTAssertEqual(seed.title, "Project Kickoff")
        XCTAssertEqual(seed.participants, "Bob")
        XCTAssertEqual(seed.agenda, "Agenda: align on Q3")
        XCTAssertEqual(MeetingTemplate.attendeeDisplayName(.init(email: "alice@example.com")), "alice")
        XCTAssertEqual(MeetingTemplate.attendeeDisplayName(.init(name: "Bob", email: "bob@x.com")), "Bob")
        XCTAssertNil(MeetingTemplate.attendeeDisplayName(.init(email: "not-an-email")))
        XCTAssertNil(MeetingTemplate.attendeeDisplayName(nil))
        let emailOnly = MeetingTemplate.buildPreRecordSeed(from: event(attendees: [.init(email: "alice@example.com"),
                                                                                   .init(email: "me@x.com", isCurrentUser: true)]))
        XCTAssertEqual(emailOnly?.participants, "alice")
    }

    func testAgendaStripsBoilerplateAndCaps() {
        let notes = "Agenda: align on Q3\n\nJoin Zoom Meeting\nhttps://zoom.us/j/123?pwd=abc\nMeeting ID: 123 456 7890\nPasscode: 9876"
        let agenda = MeetingTemplate.buildAgendaFromNotes(notes)
        XCTAssertFalse(agenda.contains("zoom.us"))
        XCTAssertFalse(agenda.lowercased().contains("meeting id"))
        XCTAssertFalse(agenda.lowercased().contains("passcode"))
        XCTAssertTrue(agenda.contains("Agenda: align on Q3"))
        XCTAssertEqual(MeetingTemplate.buildAgendaFromNotes(String(repeating: "x", count: 2000)).count, 500)
        XCTAssertEqual(MeetingTemplate.buildAgendaFromNotes(""), "")
        XCTAssertEqual(MeetingTemplate.buildAgendaFromNotes(nil), "")
    }

    func testExtractJoinUrl() {
        XCTAssertEqual(MeetingTemplate.extractJoinUrl(event(notes: "https://meet.google.com/abc-defg-hij", location: "https://zoom.us/j/999")),
                       "https://zoom.us/j/999", "location first")
        XCTAssertEqual(MeetingTemplate.extractJoinUrl(event(notes: "Join: https://meet.google.com/abc-defg-hij please", location: "Conference Room B")),
                       "https://meet.google.com/abc-defg-hij")
        XCTAssertEqual(MeetingTemplate.extractJoinUrl(event(notes: "Call here (https://teams.microsoft.com/l/meetup-join/xyz).")),
                       "https://teams.microsoft.com/l/meetup-join/xyz")
        XCTAssertNil(MeetingTemplate.extractJoinUrl(event(notes: "See https://example.com/doc")))
        XCTAssertNil(MeetingTemplate.extractJoinUrl(nil))
    }

    func testContextSuperset() {
        XCTAssertNil(MeetingTemplate.buildMeetingContext(nil))
        let ctx = MeetingTemplate.buildMeetingContext(event(location: "https://zoom.us/j/555"))!
        XCTAssertEqual(ctx.title, "Project Kickoff")
        XCTAssertEqual(ctx.participants, "Bob")
        XCTAssertEqual(ctx.agenda, "Agenda: align on Q3")
        XCTAssertEqual(ctx.occurrenceFingerprint, "cal:ABC123:2026-06-17T15:00:00Z")
        XCTAssertEqual(ctx.startTime, "2026-06-17T15:00:00Z")
        XCTAssertEqual(ctx.endTime, "2026-06-17T15:30:00Z")
        XCTAssertEqual(ctx.joinUrl, "https://zoom.us/j/555")
        XCTAssertEqual(ctx.organizer, CalendarOrganiser(name: "Alice", email: "alice@example.com"))
        XCTAssertEqual(ctx.attendees.count, 2)
        XCTAssertTrue(ctx.attendees[1].isCurrentUser)
        XCTAssertEqual(ctx.flatJSON, ["title": "Project Kickoff", "participants": "Bob", "agenda": "Agenda: align on Q3"])
        XCTAssertEqual(MeetingContext(json: ctx.json), ctx, "JSON round-trip")
    }

    func frontmatter(_ md: String) -> [String: String] {
        guard md.hasPrefix("---\n"), let end = md.range(of: "\n---\n") else { XCTFail("frontmatter"); return [:] }
        var fm: [String: String] = [:]
        for line in md[md.index(md.startIndex, offsetBy: 4)..<end.lowerBound].split(separator: "\n") {
            guard let i = line.firstIndex(of: ":") else { continue }
            var val = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\"") && val.hasSuffix("\"") {
                val = String(val.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            }
            fm[line[..<i].trimmingCharacters(in: .whitespaces)] = val
        }
        return fm
    }

    func testSkeletonRich() {
        let md = MeetingTemplate.renderSkeletonMarkdown(MeetingTemplate.buildMeetingContext(event(location: "https://zoom.us/j/555")),
                                                        generatedAt: stamp)
        let fm = frontmatter(md)
        XCTAssertEqual(fm["title"], "Project Kickoff")
        XCTAssertEqual(fm["start"], "2026-06-17T15:00:00Z")
        XCTAssertEqual(fm["join_url"], "https://zoom.us/j/555")
        XCTAssertEqual(fm["organiser"], "Alice alice@example.com")
        XCTAssertEqual(fm["fingerprint"], "cal:ABC123:2026-06-17T15:00:00Z")
        XCTAssertEqual(fm["generated"], stamp)
        XCTAssertEqual(fm["source"], "cxnotes")
        for needle in ["# Project Kickoff", "## Agenda", "Agenda: align on Q3", "## Attendees", "- Bob", "- Chris (you"] {
            XCTAssertTrue(md.contains(needle), needle)
        }
        for s in MeetingTemplate.skeletonSections { XCTAssertTrue(md.contains("## \(s.heading)"), s.heading) }
        XCTAssertTrue(md.hasSuffix("_\n"), "exactly one trailing newline")
        XCTAssertFalse(md.hasSuffix("\n\n"))
    }

    func testSkeletonDeterministicFlatAndEmpty() {
        let ctx = MeetingTemplate.buildMeetingContext(event())
        XCTAssertEqual(MeetingTemplate.renderSkeletonMarkdown(ctx, generatedAt: stamp), MeetingTemplate.renderSkeletonMarkdown(ctx, generatedAt: stamp))
        let flat = MeetingTemplate.renderSkeletonMarkdown(MeetingContext(json: ["title": "Quick Sync", "participants": "Bob, Carol", "agenda": "Status update"]),
                                                          generatedAt: stamp)
        let fm = frontmatter(flat)
        XCTAssertEqual(fm["title"], "Quick Sync")
        XCTAssertNil(fm["join_url"]); XCTAssertNil(fm["fingerprint"])
        XCTAssertTrue(flat.contains("Status update") && flat.contains("- Bob") && flat.contains("- Carol"))
        let empty = MeetingTemplate.renderSkeletonMarkdown(MeetingContext(title: "Empty"), generatedAt: stamp)
        XCTAssertTrue(empty.contains("_No agenda supplied._"))
        XCTAssertTrue(empty.contains("_No attendees listed._"))
    }

    func testYAMLInjectionTitleStaysOneScalar() {
        let md = MeetingTemplate.renderSkeletonMarkdown(MeetingTemplate.buildMeetingContext(event(title: "Hi\"\ntitle: hacked\nattendees: [evil]")),
                                                        generatedAt: stamp)
        XCTAssertEqual(md.components(separatedBy: "\n").filter { $0 == "---" }.count, 2)
        let block = md.components(separatedBy: "\n---\n")[0]
        XCTAssertEqual(block.components(separatedBy: "\n").filter { $0.hasPrefix("title:") }.count, 1)
        XCTAssertFalse(block.contains("\nattendees:"))
        XCTAssertFalse(block.contains("\ntitle: hacked"))
        XCTAssertTrue(frontmatter(md)["title"]!.contains("hacked"), "survives as inert data")
    }
}

final class PreparedMeetingStoreTests: XCTestCase {
    func makeStore() -> (PreparedMeetingStore, String) {
        let root = Fixture.tempDir("n4c-prepared-")
        let prepared = join(root, "prepared")
        return (PreparedMeetingStore(preparedDir: prepared, tmpDir: join(root, "tmp")), prepared)
    }

    func record(_ fp: String = "cal:ABC123:2026-06-17T15:00:00Z", endTime: String = "2026-06-17T15:30:00Z",
                expiresAt: String? = nil) -> JSONValue {
        var r: JSONValue = ["occurrenceFingerprint": .string(fp), "eventId": "evt-1", "title": "Project Kickoff",
                            "startTime": "2026-06-17T15:00:00Z", "endTime": .string(endTime),
                            "template": ["markdown": "# Project Kickoff"], "source": "mcp"]
        if let expiresAt { r["expiresAt"] = .string(expiresAt) }
        return r
    }

    func testPrepareRoundTripNormalises() {
        let (store, _) = makeStore()
        let res = store.prepare(record())
        XCTAssertTrue(res.ok)
        XCTAssertEqual(res.record?["schemaVersion"], 1)
        let exp = JSDate.parseMs(res.record?["expiresAt"].stringValue)!
        XCTAssertEqual(exp, JSDate.parseMs("2026-06-17T15:30:00Z")! + 3_600_000, "endTime + 1 h grace")
        let got = store.getByFingerprint("cal:ABC123:2026-06-17T15:00:00Z")
        XCTAssertEqual(got?["template"], ["markdown": "# Project Kickoff"])
        XCTAssertEqual(got?["source"], "mcp")
        // The exact key set the Node MCP server writes and reads.
        XCTAssertEqual(Set(got?.objectValue?.keys.map { $0 } ?? []),
                       ["schemaVersion", "occurrenceFingerprint", "eventId", "title", "startTime", "endTime", "template",
                        "source", "createdAt", "expiresAt"])
    }

    func testRejectsMissingFingerprint() {
        let (store, _) = makeStore()
        let res = store.prepare(["title": "no fp"])
        XCTAssertFalse(res.ok)
        XCTAssertTrue(res.error!.contains("occurrenceFingerprint"))
    }

    func testListSkipsCorrupt() {
        let (store, dir) = makeStore()
        _ = store.prepare(record("cal:A:1")); _ = store.prepare(record("cal:B:2"))
        FS.writeText("{not valid", to: join(dir, "cal_corrupt.json"))
        XCTAssertEqual(store.list().compactMap { $0["occurrenceFingerprint"].stringValue }.sorted(), ["cal:A:1", "cal:B:2"])
    }

    func testClaimIsAtomicRenameAndSecondClaimerLoses() {
        let (store, dir) = makeStore()
        let fp = "cal:ABC123:2026-06-17T15:00:00Z"
        _ = store.prepare(record(fp))
        let first = store.claim(fp)
        XCTAssertTrue(first.ok)
        XCTAssertEqual(first.record?["occurrenceFingerprint"].stringValue, fp)
        let base = PreparedMeetingStore.fingerprintToBase(fp)
        XCTAssertTrue(FS.exists(join(dir, base + ".applied")))
        XCTAssertFalse(FS.exists(join(dir, base + ".json")))
        XCTAssertNil(store.getByFingerprint(fp))
        let second = store.claim(fp)
        XCTAssertFalse(second.ok)
        XCTAssertEqual(second.reason, "not-found")
        XCTAssertEqual(store.claim("cal:never:prepared").reason, "not-found")
        XCTAssertEqual(store.claim("").reason, "invalid")
    }

    func testConcurrentClaimHasExactlyOneWinner() {
        let (store, _) = makeStore()
        _ = store.prepare(record("cal:race:1"))
        let wins = Counter()
        DispatchQueue.concurrentPerform(iterations: 16) { _ in if store.claim("cal:race:1").ok { wins.bump() } }
        XCTAssertEqual(wins.value, 1)
    }

    func testCancel() {
        let (store, dir) = makeStore()
        let fp = "cal:ABC123:2026-06-17T15:00:00Z"
        _ = store.prepare(record(fp))
        XCTAssertTrue(store.cancel(fp).ok)
        XCTAssertTrue(FS.exists(join(dir, PreparedMeetingStore.fingerprintToBase(fp) + ".cancelled")))
        XCTAssertNil(store.getByFingerprint(fp))
        XCTAssertEqual(store.cancel("cal:missing:x").reason, "not-found")
    }

    func testPruneExpired() {
        let (store, _) = makeStore()
        let past = JSDate.isoString(Date().addingTimeInterval(-600)), future = JSDate.isoString(Date().addingTimeInterval(3600))
        _ = store.prepare(record("cal:old:1", endTime: past, expiresAt: past))
        _ = store.prepare(record("cal:new:2", endTime: future, expiresAt: future))
        XCTAssertEqual(store.pruneExpired(), 1)
        XCTAssertNil(store.getByFingerprint("cal:old:1"))
        XCTAssertNotNil(store.getByFingerprint("cal:new:2"))
    }

    func testFingerprintToBase() {
        let a = PreparedMeetingStore.fingerprintToBase("cal:ABC123:2026-06-17T15:00:00Z")
        XCTAssertEqual(a, PreparedMeetingStore.fingerprintToBase("cal:ABC123:2026-06-17T15:00:00Z"))
        XCTAssertEqual(a, "cal_cal_ABC123_2026_06_17T15_00_00Z", "same base name the Node store computes")
        XCTAssertFalse(a.contains(":") || a.contains("/"))
    }
}

final class DismissalRegistryTests: XCTestCase {
    func testPersistRoundTrip() {
        let store = InMemorySettings(["calendarDismissedFingerprints": []])
        let reg = DismissalRegistry(store: store)
        let fp = "cal:abc:2026-05-14T15:00:00Z", expiry = JSDate.isoString(Date().addingTimeInterval(60))
        XCTAssertFalse(reg.isDismissed(fp))
        reg.dismiss(fp, kind: .calendar, expiry: expiry)
        XCTAssertTrue(reg.isDismissed(fp))
        XCTAssertEqual(store.get("calendarDismissedFingerprints"), [["fingerprint": .string(fp), "expiry": .string(expiry)]])
    }

    func testAppFingerprintsAreNotPersisted() {
        let store = InMemorySettings(["calendarDismissedFingerprints": []])
        let reg = DismissalRegistry(store: store)
        reg.dismiss("zoom-12345", kind: .app)
        XCTAssertTrue(reg.isDismissed("zoom-12345"))
        XCTAssertEqual(store.get("calendarDismissedFingerprints"), [])
        reg.dismiss("facetime-1")
        XCTAssertTrue(reg.isDismissed("facetime-1"), "no kind = app (compat shim)")
    }

    func testBootPruneAndLazyPrune() {
        let past = JSDate.isoString(Date().addingTimeInterval(-60)), future = JSDate.isoString(Date().addingTimeInterval(60))
        let reg = DismissalRegistry(store: InMemorySettings(["calendarDismissedFingerprints": [
            ["fingerprint": "cal:past:x", "expiry": .string(past)], ["fingerprint": "cal:future:y", "expiry": .string(future)]]]))
        XCTAssertFalse(reg.isDismissed("cal:past:x"))
        XCTAssertTrue(reg.isDismissed("cal:future:y"))

        final class Clock: @unchecked Sendable { var now = Date() }
        let clock = Clock()
        let lazy = DismissalRegistry(store: InMemorySettings(), now: { clock.now })
        lazy.dismiss("cal:soon:t", kind: .calendar, expiry: JSDate.isoString(clock.now.addingTimeInterval(1)))
        XCTAssertTrue(lazy.isDismissed("cal:soon:t"))
        clock.now = clock.now.addingTimeInterval(5)
        XCTAssertFalse(lazy.isDismissed("cal:soon:t"))
    }

    func testCorruptDataTolerated() {
        let reg = DismissalRegistry(store: InMemorySettings(["calendarDismissedFingerprints": [
            nil, ["fingerprint": 123, "expiry": "x"], ["fingerprint": "cal:ok", "expiry": "not a date"], "not an object"]]))
        XCTAssertFalse(reg.isDismissed("anything"))
        XCTAssertFalse(reg.isDismissed("cal:ok"))
    }

    func testCalendarDismissalWithoutExpiryDefaultsTo24h() {
        let store = InMemorySettings()
        let reg = DismissalRegistry(store: store)
        reg.dismiss("cal:x:1", kind: .calendar)
        let exp = JSDate.parse(store.get("calendarDismissedFingerprints")[0]["expiry"].stringValue)!
        XCTAssertEqual(exp.timeIntervalSinceNow, 24 * 3600, accuracy: 5)
    }
}

/// A scheduler that never fires on its own (tests drive `poll()` directly).
final class ManualScheduler: RepeatingScheduler, @unchecked Sendable {
    final class Handle: Cancellable { var cancelled = false; func cancel() { cancelled = true } }
    let scheduled = ListBox<Handle>()
    func scheduleRepeating(every interval: TimeInterval, _ block: @escaping @Sendable () -> Void) -> Cancellable {
        let h = Handle(); scheduled.append(h); return h
    }
}

final class StubRegistry: DismissalChecking, @unchecked Sendable {
    func pruneExpired() {}
    func isDismissed(_ fingerprint: String?) -> Bool { false }
}

final class CalendarSuggesterTests: XCTestCase {
    func suggester(_ events: [CalendarEvent], store: InMemorySettings = InMemorySettings(["calendarLeadTimeMinutes": 2, "calendarDenylist": ["Lunch", "Focus"]]),
                   registry: DismissalChecking? = nil, fired: ListBox<CalendarSuggestion>? = nil,
                   current: CalendarEvent? = nil, now: Date? = nil) -> (CalendarSuggester, StubSource) {
        let src = StubSource("s", upcoming: { _ in UpcomingEventsResult(events: events) },
                             current: { CurrentEventResult(event: current) })
        let fixed = now
        let sg = CalendarSuggester(store: store, source: src, dismissalRegistry: registry ?? DismissalRegistry(store: store),
                                   onSuggestion: { s in fired?.append(s) }, now: { fixed ?? Date() }, scheduler: ManualScheduler())
        sg.running = true
        return (sg, src)
    }

    func ev(_ id: String, _ startMs: Double) -> CalendarEvent {
        CalendarEvent(occurrenceFingerprint: "fp:\(id)", title: "Meeting \(id)", startTime: JSDate.isoString(ms: startMs),
                      endTime: JSDate.isoString(ms: startMs + 30 * 60 * 1000), attendees: [], meetingWorthy: true)
    }

    func testWindowWidensToMenuHorizonButOnlyLeadWindowFires() async {
        let NOW = JSDate.parse("2026-06-17T12:00:00Z")!
        let n = NOW.timeIntervalSince1970 * 1000
        let events = [ev("near", n + 60_000), ev("a", n + 30 * 60_000), ev("b", n + 60 * 60_000), ev("c", n + 120 * 60_000),
                      ev("d", n + 240 * 60_000), ev("e", n + 480 * 60_000)]
        let fired = ListBox<CalendarSuggestion>()
        let upcomingList = ListBox<[CalendarEvent]>()
        let window = Box<Int>()
        let src = StubSource("s", upcoming: { w in window.set(w); return UpcomingEventsResult(events: events) })
        let sg = CalendarSuggester(store: InMemorySettings(["calendarLeadTimeMinutes": 2, "calendarDenylist": []]), source: src,
                                   dismissalRegistry: StubRegistry(), onSuggestion: { fired.append($0) },
                                   onUpcoming: { upcomingList.append($0) }, now: { NOW }, scheduler: ManualScheduler())
        sg.running = true
        await sg.poll()
        XCTAssertEqual(window.get(), CalendarSuggester.menuWindowMinutes)
        XCTAssertEqual(fired.all.map(\.fingerprint), ["fp:near"])
        XCTAssertEqual(fired.all.first?.source, "calendar")
        let menu = sg.getUpcomingMeetings()
        XCTAssertEqual(menu.count, CalendarSuggester.menuMax)
        XCTAssertEqual(menu.first?.occurrenceFingerprint, "fp:near")
        XCTAssertFalse(menu.contains { $0.occurrenceFingerprint == "fp:e" }, "furthest dropped by the cap")
        XCTAssertEqual(upcomingList.all.last?.map(\.occurrenceFingerprint), menu.map(\.occurrenceFingerprint))
        sg.stop()
        XCTAssertEqual(sg.getUpcomingMeetings(), [], "stop() clears the cached list")
    }

    func testFilters() async {
        let soon = Date().addingTimeInterval(30)
        let cases: [(CalendarEvent, Int, String)] = [
            (makeEvent(start: soon, attendees: [me]), 0, "solo event dropped"),
            (makeEvent(start: soon, isAllDay: true), 0, "all-day dropped"),
            (makeEvent(start: soon, declinedByMe: true), 0, "declined dropped"),
            (makeEvent(title: "Lunch with Bob", start: soon), 0, "denylist"),
            (makeEvent(title: "FOCUS Friday", start: soon), 0, "denylist case-insensitive"),
            (makeEvent(start: Date().addingTimeInterval(600)), 0, "outside lead window"),
            (makeEvent(start: Date().addingTimeInterval(60)), 1, "inside lead window"),
            (makeEvent(start: Date().addingTimeInterval(-3600), end: Date().addingTimeInterval(-1800)), 0, "already ended"),
        ]
        for (event, expected, label) in cases {
            let fired = ListBox<CalendarSuggestion>()
            let (sg, _) = suggester([event], fired: fired)
            await sg.poll()
            XCTAssertEqual(fired.all.count, expected, label)
            if expected == 1 { XCTAssertTrue(fired.all[0].fingerprint.hasPrefix("cal:")) }
        }
    }

    func testDedupAcrossPollsAndSharedDismissal() async {
        let e = makeEvent(start: Date().addingTimeInterval(60))
        let fired = ListBox<CalendarSuggestion>()
        let (sg, _) = suggester([e], store: InMemorySettings(["calendarLeadTimeMinutes": 5, "calendarDenylist": []]), fired: fired)
        await sg.poll(); await sg.poll()
        XCTAssertEqual(fired.all.count, 1, "fingerprint dedup across polls")

        let store = InMemorySettings(["calendarLeadTimeMinutes": 5, "calendarDenylist": [],
                                      "calendarDismissedFingerprints": [["fingerprint": .string(e.occurrenceFingerprint!), "expiry": .string(e.endTime!)]]])
        let fired2 = ListBox<CalendarSuggestion>()
        let (sg2, _) = suggester([e], store: store, fired: fired2)
        await sg2.poll()
        XCTAssertEqual(fired2.all.count, 0, "dismissed at boot suppresses the fire (invariant #8)")
    }

    func testCurrentEventCacheAndBoundedRefresh() async {
        let inProgress = makeEvent(start: Date().addingTimeInterval(-60), end: Date().addingTimeInterval(1800))
        let (sg, src) = suggester([], current: inProgress)
        XCTAssertNil(sg.getCurrentMeetingEventSync())
        await sg.poll()
        XCTAssertEqual(src.currentCalls.value, 1)
        XCTAssertEqual(sg.getCurrentMeetingEventSync()?.occurrenceFingerprint, inProgress.occurrenceFingerprint)
        let refreshed = await sg.refreshCurrentEvent()
        XCTAssertEqual(refreshed?.occurrenceFingerprint, inProgress.occurrenceFingerprint)
        XCTAssertEqual(src.currentCalls.value, 2)

        let slow = StubSource("slow", current: {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return CurrentEventResult(event: inProgress)
        })
        let sg2 = CalendarSuggester(store: InMemorySettings(), source: slow, dismissalRegistry: StubRegistry(), scheduler: ManualScheduler())
        sg2.running = true
        let t0 = Date()
        let none = await sg2.refreshCurrentEvent()
        XCTAssertNil(none)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.9, "bounded ~500 ms")
    }

    func testSourceErrorsPropagatePermissionAndNeverFire() async {
        let fired = ListBox<CalendarSuggestion>()
        let src = StubSource("d", permission: .denied, upcoming: { _ in UpcomingEventsResult(events: [], error: "permission-denied") },
                             current: { CurrentEventResult(event: nil, error: "permission-denied") })
        let sg = CalendarSuggester(store: InMemorySettings(), source: src, dismissalRegistry: StubRegistry(),
                                   onSuggestion: { fired.append($0) }, scheduler: ManualScheduler())
        sg.running = true
        await sg.poll()
        XCTAssertEqual(fired.all.count, 0)
        XCTAssertEqual(sg.getPermissionState(), .denied)

        let parse = StubSource("p", upcoming: { _ in UpcomingEventsResult(events: [], error: "parse-failed: ...") })
        let sg2 = CalendarSuggester(store: InMemorySettings(), source: parse, dismissalRegistry: StubRegistry(), scheduler: ManualScheduler())
        sg2.running = true
        await sg2.poll()
        XCTAssertEqual(sg2.getUpcomingMeetings(), [])
    }

    func testPermissionGateSelfDisablesNeverLoops() async {
        for state in [CalendarPermission.denied, .notDetermined] {
            let src = StubSource("x", permission: state)
            let sched = ManualScheduler()
            let sg = CalendarSuggester(store: InMemorySettings(), source: src, dismissalRegistry: StubRegistry(), scheduler: sched)
            await sg.start().value
            XCTAssertEqual(src.upcomingCalls.value, 0, "\(state): no polls")
            XCTAssertFalse(sg.isRunning, "\(state): running flipped back off")
            XCTAssertEqual(sg.getPermissionState(), state)
            XCTAssertEqual(sched.scheduled.all.count, 0, "no timer armed (invariant #7)")
        }
        let src = StubSource("g")
        let sched = ManualScheduler()
        let sg = CalendarSuggester(store: InMemorySettings(), source: src, dismissalRegistry: StubRegistry(), scheduler: sched)
        await sg.start().value
        XCTAssertGreaterThanOrEqual(src.upcomingCalls.value, 1, "granted: immediate first poll")
        XCTAssertTrue(sg.isRunning)
        XCTAssertEqual(sched.scheduled.all.count, 1)
        sg.stop()
        XCTAssertTrue(sched.scheduled.all[0].cancelled)
    }

    func testStopDuringPermissionMeansNoPoll() async {
        final class SlowPermission: CalendarSource, @unchecked Sendable {
            let calls = Counter()
            func isAvailable() -> Bool { true }
            func ensurePermission() async -> CalendarPermission { try? await Task.sleep(nanoseconds: 100_000_000); return .granted }
            func getUpcomingEvents(windowMinutes: Int) async -> UpcomingEventsResult { calls.bump(); return .init(events: []) }
            func getCurrentEvent() async -> CurrentEventResult { .init(event: nil) }
        }
        let src = SlowPermission()
        let sg = CalendarSuggester(store: InMemorySettings(), source: src, dismissalRegistry: StubRegistry(), scheduler: ManualScheduler())
        let t = sg.start()
        sg.stop()
        await t.value
        XCTAssertEqual(src.calls.value, 0)
    }
}

final class MeetingDetectorTests: XCTestCase {
    func detector(registry: DismissalChecking? = nil, enricher: MeetingDetector.Enricher? = nil,
                  zoom: Bool = true) -> (MeetingDetector, ListBox<MeetingDetection>) {
        let d = MeetingDetector(dismissalRegistry: registry, enricher: enricher, scheduler: ManualScheduler(),
                                runPmset: { "" }, pgrepCptHost: { false })
        d.detectZoom = { _ in zoom }
        d.detectFaceTime = { _ in false }
        d.detectMeet = { _ in false }
        let fires = ListBox<MeetingDetection>()
        d.onMeetingDetected { fires.append($0) }
        d.running = true
        return (d, fires)
    }

    func testEnricherHitUsesCalendarFingerprint() async {
        let event = makeEvent(start: Date().addingTimeInterval(-60), end: Date().addingTimeInterval(1800))
        let (d, fires) = detector(registry: DismissalRegistry(store: InMemorySettings()), enricher: { event })
        await d.poll()
        XCTAssertEqual(fires.all.count, 1)
        XCTAssertEqual(fires.all[0].fingerprint, event.occurrenceFingerprint)
        XCTAssertTrue(fires.all[0].appFingerprint.hasPrefix("zoom-"))
        XCTAssertEqual(fires.all[0].calendarEvent?.occurrenceFingerprint, event.occurrenceFingerprint)
    }

    func testEnricherMissFallsBackToAppFingerprint() async {
        let (d, fires) = detector(enricher: { nil })
        await d.poll()
        XCTAssertTrue(fires.all[0].fingerprint.hasPrefix("zoom-"))
        XCTAssertNil(fires.all[0].calendarEvent)
    }

    func testSlowEnricherIsBounded() async {
        let (d, fires) = detector(enricher: {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            return makeEvent()
        })
        let t0 = Date()
        await d.poll()
        XCTAssertEqual(fires.all.count, 1, "still fires")
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.9)
        XCTAssertTrue(fires.all[0].fingerprint.hasPrefix("zoom-"))
    }

    func testCalendarDismissalSuppressesDetectorBanner() async {
        let event = makeEvent(start: Date().addingTimeInterval(-60), end: Date().addingTimeInterval(1800))
        let reg = DismissalRegistry(store: InMemorySettings(["calendarDismissedFingerprints": [
            ["fingerprint": .string(event.occurrenceFingerprint!), "expiry": .string(event.endTime!)]]]))
        let (d, fires) = detector(registry: reg, enricher: { event })
        await d.poll()
        XCTAssertEqual(fires.all.count, 0, "shared dismiss (invariant #8)")
    }

    func testHysteresisDropsOnlyAfterThreeMisses() async {
        final class Flag: @unchecked Sendable { var on = true }
        let flag = Flag()
        let (d, fires) = detector()
        d.detectZoom = { _ in flag.on }
        await d.poll()
        XCTAssertEqual(fires.all.count, 1)
        flag.on = false
        await d.poll(); await d.poll()
        XCTAssertTrue(d.isTracking("zoom"), "two misses keep the meeting")
        flag.on = true
        await d.poll()
        XCTAssertEqual(fires.all.count, 1, "a transient miss does not re-fire the banner")
        flag.on = false
        for _ in 0..<MeetingDetector.missThreshold { await d.poll() }
        XCTAssertFalse(d.isTracking("zoom"))
        flag.on = true
        await d.poll()
        XCTAssertEqual(fires.all.count, 2, "a genuinely new meeting fires again")
    }

    func testAssertionMatchingNeedsProcessAndAudioOnOneLine() async {
        let pmset = """
        Assertion status system-wide:
           pid 412(zoom.us): [0x0001] 00:12:00 PreventUserIdleSystemSleep named: "audio-capture"
           pid 900(FaceTime): [0x0002] 00:00:10 PreventUserIdleDisplaySleep named: "FaceTime video"
           pid 1201(Google Chrome Helper): [0x0003] 00:05:00 PreventUserIdleSystemSleep named: "WebRTC has active microphone"
        """
        let d = MeetingDetector(scheduler: ManualScheduler(), runPmset: { pmset }, pgrepCptHost: { false })
        let z = await d.detectZoom(pmset)
        let f = await d.detectFaceTime(pmset)
        let m = await d.detectMeet(pmset)
        XCTAssertTrue(z)
        XCTAssertFalse(f, "FaceTime without an audio assertion is just the app open")
        XCTAssertTrue(m)
        let cpt = MeetingDetector(scheduler: ManualScheduler(), runPmset: { "" }, pgrepCptHost: { true })
        let viaPgrep = await cpt.detectZoom("")
        XCTAssertTrue(viaPgrep, "CptHost alone is enough")
        let none = await d.detectZoom("")
        XCTAssertFalse(none)
    }

    /// Zen (Firefox-based) runs as `zen`, which `firefox` never matched.
    func testAZenBrowserCallIsABrowserCall() async {
        let d = MeetingDetector(scheduler: ManualScheduler(), runPmset: { "" }, pgrepCptHost: { false })
        let zen = "   pid 777(zen): [0x0004] 00:03:00 PreventUserIdleSystemSleep named: \"WebRTC microphone\""
        let zenHit = await d.detectMeet(zen)
        XCTAssertTrue(zenHit)
        let notZen = "   pid 778(Zenith Tool): [0x0005] 00:03:00 PreventUserIdleSystemSleep named: \"AudioIn\""
        let notZenHit = await d.detectMeet(notZen)
        XCTAssertFalse(notZenHit, "word-bounded: another app whose name starts with zen is not Zen")
    }

    func testStartPollsImmediatelyAndStopClearsState() async {
        let sched = ManualScheduler()
        let d = MeetingDetector(scheduler: sched, runPmset: { "" }, pgrepCptHost: { false })
        d.detectZoom = { _ in true }; d.detectFaceTime = { _ in false }; d.detectMeet = { _ in false }
        let fires = ListBox<MeetingDetection>()
        d.onMeetingDetected { fires.append($0) }
        await d.start().value
        XCTAssertEqual(fires.all.count, 1)
        XCTAssertEqual(sched.scheduled.all.count, 1)
        d.stop()
        XCTAssertTrue(sched.scheduled.all[0].cancelled)
        XCTAssertFalse(d.isTracking("zoom"))
    }
}
