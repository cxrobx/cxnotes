import Foundation
import XCTest
import EventKit
@testable import CXNotesCapture
import CXNotesKit

let organiser = CalendarParticipantRecord(name: "Avery Quill", url: URL(string: "mailto:avery@example.test"),
                                          role: "chair", status: "accepted", isCurrentUser: false)
let me = CalendarParticipantRecord(name: nil, url: URL(string: "mailto:me@example.test"),
                                   role: "required", status: "declined", isCurrentUser: true)
let roomResource = CalendarParticipantRecord(name: "Room 4", url: URL(string: "urn:resource:4"),
                                             role: "non-participant", status: "unknown", isCurrentUser: false)

func sampleEvent(start: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> CalendarEventRecord {
    CalendarEventRecord(eventIdentifier: "EV1", calendarItemIdentifier: "ITEM1", title: "Planning",
                        startDate: start, endDate: start.addingTimeInterval(1800), isAllDay: false,
                        calendarTitle: "Work", organiser: organiser, attendees: [organiser, me, roomResource],
                        notes: "Agenda: budget", location: "Video call")
}

final class CalendarTests: XCTestCase {
    func testAccessStateMapping() {
        XCTAssertEqual(CalendarAccessState(.notDetermined), .notDetermined)
        XCTAssertEqual(CalendarAccessState(.denied), .denied)
        XCTAssertEqual(CalendarAccessState(.restricted), .denied)
        XCTAssertEqual(CalendarAccessState(.fullAccess), .granted)
        XCTAssertEqual(CalendarAccessState(.writeOnly), .denied, "write-only cannot read events")
        XCTAssertEqual(CalendarAccessState(EKAuthorizationStatus(rawValue: 3)!), .granted, "pre-14 .authorized")
        XCTAssertEqual(CalendarAccessState.notDetermined.rawValue, "not-determined")
    }

    func testEventDictShape() throws {
        let d = CalendarHelper.eventDict(sampleEvent())
        XCTAssertEqual(d["id"] as? String, "EV1")
        XCTAssertEqual(d["occurrenceFingerprint"] as? String, "cal:ITEM1:2027-01-15T08:00:00Z")
        XCTAssertEqual(d["startTime"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(d["endTime"] as? String, "2027-01-15T08:30:00Z")
        XCTAssertEqual(d["declinedByMe"] as? Bool, true)
        XCTAssertEqual(d["isAllDay"] as? Bool, false)
        XCTAssertEqual(d["organizer"] as? [String: String], ["name": "Avery Quill", "email": "avery@example.test"])
        let attendees = try XCTUnwrap(d["attendees"] as? [[String: Any]])
        XCTAssertEqual(attendees.count, 3)
        XCTAssertEqual(attendees[1]["name"] as? String, "")
        XCTAssertEqual(attendees[1]["email"] as? String, "me@example.test")
        XCTAssertEqual(attendees[2]["email"] as? String, "", "a non-mailto URL is no email")
        XCTAssertEqual(Set(d.keys), ["id", "occurrenceFingerprint", "title", "startTime", "endTime", "isAllDay",
                                     "calendarTitle", "organizer", "attendees", "notes", "location", "declinedByMe"])
    }

    func testIdFallsBackToTheItemIdentifierAndOrganiserMayBeEmpty() {
        var e = sampleEvent()
        e.eventIdentifier = nil
        e.organiser = nil
        e.attendees = nil
        let d = CalendarHelper.eventDict(e)
        XCTAssertEqual(d["id"] as? String, "ITEM1")
        XCTAssertEqual((d["organizer"] as? [String: Any])?.isEmpty, true)
        XCTAssertEqual(d["declinedByMe"] as? Bool, false)
    }

    func testUpcomingPrintsPrettySortedJSONArray() async throws {
        let seen = Box<Int?>(nil)
        let r = await helpers(.test(calendar: .fake(upcoming: [sampleEvent()], windowSeen: seen)))
            .run(.calendar, arguments: ["upcoming", "--window-minutes", "30"], timeout: 5)
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertEqual(seen.value, 30)
        XCTAssertTrue(r.stdout.hasPrefix("[\n  {\n    \"attendees\" : ["), r.stdout)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [[String: Any]])
        XCTAssertEqual(parsed.first?["title"] as? String, "Planning")
    }

    func testUpcomingDefaultsToFifteenMinutesAndWarnsOnUnknownArguments() async {
        let seen = Box<Int?>(nil)
        let r = await helpers(.test(calendar: .fake(windowSeen: seen))).run(.calendar, arguments: ["upcoming", "--soon"], timeout: 5)
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertEqual(seen.value, 15)
        XCTAssertEqual(r.stderr, "WARNING: Unknown argument: --soon\n")
        XCTAssertEqual(r.stdout, "[\n\n]\n")
    }

    func testInvalidWindowIsExitOne() async {
        let r = await helpers(.test()).run(.calendar, arguments: ["upcoming", "--window-minutes", "soon"], timeout: 5)
        XCTAssertEqual(r.exitCode, 1)
        XCTAssertEqual(r.stderr, "ERROR: Invalid --window-minutes value\n")
    }

    func testDeniedAndNotDeterminedComeBeforeArgumentParsing() async {
        let denied = await helpers(.test(calendar: .fake(state: .denied))).run(.calendar, arguments: ["upcoming", "--window-minutes", "x"], timeout: 5)
        XCTAssertEqual(denied.exitCode, 2)
        XCTAssertEqual(denied.stderr, "ERROR: Calendar access denied\n")
        let undecided = await helpers(.test(calendar: .fake(state: .notDetermined))).run(.calendar, arguments: ["current"], timeout: 5)
        XCTAssertEqual(undecided.exitCode, 3)
        XCTAssertEqual(undecided.stderr, "ERROR: Calendar access not determined — run `calendar-helper request-access` first\n")
    }

    func testCurrentPrintsNullOrTheEvent() async {
        let none = await helpers(.test()).run(.calendar, arguments: ["current"], timeout: 5)
        XCTAssertEqual(none.exitCode, 0)
        XCTAssertEqual(none.stdout, "null\n")
        let one = await helpers(.test(calendar: .fake(current: sampleEvent()))).run(.calendar, arguments: ["current"], timeout: 5)
        XCTAssertTrue(one.stdout.hasPrefix("{\n  \"attendees\""))
    }

    func testRequestAccessOnlyPromptsWhenUndecided() async {
        let asked = Box(0)
        let granted = await helpers(.test(calendar: .fake(state: .granted, requested: asked))).run(.calendar, arguments: ["request-access"], timeout: 5)
        XCTAssertEqual(granted.exitCode, 0)
        XCTAssertEqual(granted.stdout, "{\n  \"status\" : \"granted\"\n}\n")
        let denied = await helpers(.test(calendar: .fake(state: .denied, requested: asked))).run(.calendar, arguments: ["request-access"], timeout: 5)
        XCTAssertEqual(denied.exitCode, 2)
        XCTAssertEqual(asked.value, 0, "a decided state never re-prompts (invariant #7)")

        let refused = await helpers(.test(calendar: .fake(state: .notDetermined, requestResult: .denied, requested: asked)))
            .run(.calendar, arguments: ["request-access"], timeout: 5)
        XCTAssertEqual(refused.exitCode, 2)
        XCTAssertEqual(refused.stdout, "{\n  \"status\" : \"denied\"\n}\n")
        XCTAssertEqual(asked.value, 1)
    }

    func testUsageErrorsAreExitOne() async {
        let none = await helpers(.test()).run(.calendar, arguments: [], timeout: 5)
        XCTAssertEqual(none.exitCode, 1)
        XCTAssertTrue(none.stderr.hasPrefix("Usage:\n  calendar-helper request-access\n"))
        let bogus = await helpers(.test()).run(.calendar, arguments: ["tomorrow"], timeout: 5)
        XCTAssertEqual(bogus.exitCode, 1)
    }

    /// A query that hangs is terminated at the timeout; with no stop handler it
    /// dies of the signal, as the binary did.
    func testRunTimeoutTerminates() async {
        let r = await helpers(.test(calendar: .fake(state: .notDetermined, requestDelay: 5)))
            .run(.calendar, arguments: ["request-access"], timeout: 0.2)
        XCTAssertTrue(r.timedOut)
        XCTAssertEqual(r.exitCode, SIGTERM)
    }

    func testRunResultLayoutTwinMatches() {
        XCTAssertTrue(helperRunResultLayoutMatches)
        let r = makeHelperRunResult(exitCode: 3, stdout: "o", stderr: "e", timedOut: true)
        XCTAssertEqual(r.exitCode, 3)
        XCTAssertEqual(r.stdout, "o")
        XCTAssertEqual(r.stderr, "e")
        XCTAssertTrue(r.timedOut)
    }
}

final class CaptureCLITests: XCTestCase {
    private func runCLI(_ kind: CaptureHelperKind, _ args: [String], hooks: CaptureHooks = .test()) -> (Int32, String, String) {
        let out = Pipe(), err = Pipe()
        let code = CaptureCLI.run(kind: kind, arguments: args, helpers: helpers(hooks),
                                  stdout: out.fileHandleForWriting, stderr: err.fileHandleForWriting, reraiseSignals: false)
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        return (code,
                String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testDispatchIgnoresOrdinaryLaunches() {
        XCTAssertNil(CaptureCLI.dispatch(["CXNotes"]))
        XCTAssertNil(CaptureCLI.dispatch(["CXNotes", "--settings"]))
    }

    func testCLIModesKeepTheirExitCodes() {
        XCTAssertEqual(runCLI(.sckAudio, []).0, 1)
        XCTAssertEqual(runCLI(.slides, []).0, 1)
        XCTAssertEqual(runCLI(.callTap, [], hooks: .test(callBackend: FakeCallAudio().backend)).0, 64)
        XCTAssertEqual(runCLI(.callTap, ["/s"]).0, 69)
        XCTAssertEqual(runCLI(.calendar, []).0, 1)
    }

    func testCLIWritesTheSameLines() {
        let (code, out, err) = runCLI(.calendar, ["current"], hooks: .test(calendar: .fake(state: .denied)))
        XCTAssertEqual(code, 2)
        XCTAssertEqual(out, "")
        XCTAssertEqual(err, "ERROR: Calendar access denied\n")

        let (okCode, okOut, _) = runCLI(.calendar, ["current"])
        XCTAssertEqual(okCode, 0)
        XCTAssertEqual(okOut, "null\n")
    }

    func testCLIDispatchByFlag() {
        // Live hooks, but a usage error never reaches Core Audio or EventKit.
        XCTAssertEqual(CaptureCLI.dispatch(["CXNotes", "--sck-audio-capture"]), 1)
        XCTAssertEqual(CaptureCLI.dispatch(["CXNotes", "--calendar-helper"]), 1)
    }

    func testPermissionsSurface() {
        XCTAssertTrue(CapturePermissions.callTapsSupported) // the test host is macOS 14.2+
        XCTAssertEqual(CapturePermissions.microphoneStatus(.authorized), .authorised)
        XCTAssertEqual(CapturePermissions.microphoneStatus(.notDetermined), .notDetermined)
        XCTAssertEqual(CapturePermissions.microphoneStatus(.denied), .denied)
    }
}
