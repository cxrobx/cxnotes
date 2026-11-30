import XCTest
@testable import CXNotesFiling
import CXNotesKit

/// A one-shot gate an async fake can wait on, released from the test.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if open { lock.unlock(); c.resume() } else { waiters.append(c); lock.unlock() }
        }
    }
    func release() {
        lock.lock(); open = true; let w = waiters; waiters = []; lock.unlock()
        w.forEach { $0.resume() }
    }
}

/// Review item 11: work that was suspended across a stop() must not act after it.
final class StopRaceTests: XCTestCase {
    func event(_ id: String, startsIn seconds: TimeInterval) -> CalendarEvent {
        CalendarEvent(occurrenceFingerprint: "fp:\(id)", title: "Meeting \(id)",
                      startTime: JSDate.isoString(Date().addingTimeInterval(seconds)),
                      endTime: JSDate.isoString(Date().addingTimeInterval(seconds + 1800)), attendees: [], meetingWorthy: true)
    }

    /// A poll whose source queries were in flight when stop() ran must not fire
    /// a banner or refill the menu cache stop() just cleared.
    func testSuggesterPollInFlightAcrossStopDoesNothing() async {
        let gate = Gate()
        let ev = event("a", startsIn: 30)
        let src = StubSource("s", upcoming: { _ in await gate.wait(); return UpcomingEventsResult(events: [ev]) })
        let fired = ListBox<CalendarSuggestion>()
        let store = InMemorySettings(["calendarLeadTimeMinutes": 2, "calendarDenylist": []])
        let sg = CalendarSuggester(store: store, source: src, dismissalRegistry: StubRegistry(),
                                   onSuggestion: { fired.append($0) }, scheduler: ManualScheduler())
        let started = sg.start()
        while src.upcomingCalls.value == 0 { await Task.yield() }
        sg.stop()
        gate.release()
        await started.value
        XCTAssertEqual(fired.all.count, 0, "no banner after stop")
        XCTAssertEqual(sg.getUpcomingMeetings().count, 0, "no menu cache after stop")
    }

    /// stop() then start() while the first start was awaiting permission must
    /// leave exactly ONE live poll timer.
    func testSuggesterRestartDuringPermissionLeavesOneTimer() async {
        final class GatedPermission: CalendarSource, @unchecked Sendable {
            let gate = Gate()
            func isAvailable() -> Bool { true }
            func ensurePermission() async -> CalendarPermission { await gate.wait(); return .granted }
            func getUpcomingEvents(windowMinutes: Int) async -> UpcomingEventsResult { .init(events: []) }
            func getCurrentEvent() async -> CurrentEventResult { .init(event: nil) }
        }
        let src = GatedPermission()
        let sched = ManualScheduler()
        let sg = CalendarSuggester(store: InMemorySettings(), source: src, dismissalRegistry: StubRegistry(), scheduler: sched)
        let first = sg.start()
        sg.stop()
        let second = sg.start()
        src.gate.release()
        await first.value
        await second.value
        let live = sched.scheduled.all.filter { !$0.cancelled }
        XCTAssertEqual(live.count, 1, "exactly one poll timer is live (scheduled \(sched.scheduled.all.count))")
        sg.stop()
    }

    /// A detection whose calendar enrichment was in flight when the detector
    /// was paused (a recording started) must not raise a banner.
    func testDetectorDetectionInFlightAcrossStopFiresNothing() async {
        let gate = Gate()
        let d = MeetingDetector(enricher: { await gate.wait(); return nil }, scheduler: ManualScheduler(),
                                runPmset: { "" }, pgrepCptHost: { false })
        d.detectZoom = { _ in true }; d.detectFaceTime = { _ in false }; d.detectMeet = { _ in false }
        let fires = ListBox<MeetingDetection>()
        d.onMeetingDetected { fires.append($0) }
        let polled = d.start()
        try? await Task.sleep(nanoseconds: 50_000_000)
        d.stop()
        gate.release()
        await polled.value
        XCTAssertEqual(fires.all.count, 0)
    }

    /// Two overlapping polls (a slow pmset) must not both see the same app as
    /// new: one banner, not two.
    func testDetectorOverlappingPollsFireOnce() async {
        let gate = Gate()
        let pmsetCalls = Counter()
        let d = MeetingDetector(scheduler: ManualScheduler(),
                                runPmset: { pmsetCalls.bump(); await gate.wait(); return "" }, pgrepCptHost: { false })
        d.detectZoom = { _ in true }; d.detectFaceTime = { _ in false }; d.detectMeet = { _ in false }
        let fires = ListBox<MeetingDetection>()
        d.onMeetingDetected { fires.append($0) }
        let a = d.start()
        while pmsetCalls.value == 0 { await Task.yield() }
        let b = Task { await d.poll() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        gate.release()
        await a.value; await b.value
        XCTAssertEqual(fires.all.count, 1)
        d.stop()
    }
}
