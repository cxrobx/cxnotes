import XCTest
@testable import CXNotesFiling
import CXNotesKit

final class ThirdReviewFilingTests: XCTestCase {
    /// 12: a previous run's poll still in flight held the overlap guard
    /// across stop/start, so the new run's immediate poll was dropped.
    func testAPreviousRunsPollInFlightNeverDropsTheNextRunsFirstPoll() async {
        let gate = Gate()
        let pmsetCalls = Counter()
        let d = MeetingDetector(scheduler: ManualScheduler(),
                                runPmset: {
                                    pmsetCalls.bump()
                                    if pmsetCalls.value == 1 { await gate.wait() }
                                    return ""
                                }, pgrepCptHost: { false })
        d.detectZoom = { _ in true }; d.detectFaceTime = { _ in false }; d.detectMeet = { _ in false }
        let fires = ListBox<MeetingDetection>()
        d.onMeetingDetected { fires.append($0) }
        let first = d.start()
        while pmsetCalls.value == 0 { await Task.yield() }
        d.stop() // a recording started…
        let second = d.start() // …and ended, with the old poll still out
        await second.value
        XCTAssertEqual(fires.all.count, 1, "the new run's immediate poll must run")
        gate.release()
        await first.value
        XCTAssertEqual(fires.all.count, 1, "the stale poll fires nothing")
        d.stop()
    }

    /// 12: the on-demand current-event refresh could repopulate the cache
    /// after stop() cleared it.
    func testAnOnDemandRefreshInFlightAcrossStopLeavesTheCacheEmpty() async {
        let gate = Gate()
        let now = Date()
        let ev = CalendarEvent(occurrenceFingerprint: "fp:now", title: "Now", startTime: JSDate.isoString(now.addingTimeInterval(-60)),
                               endTime: JSDate.isoString(now.addingTimeInterval(1800)), attendees: [], meetingWorthy: true)
        let src = StubSource("s", current: { await gate.wait(); return CurrentEventResult(event: ev) })
        let sg = CalendarSuggester(store: InMemorySettings(), source: src, dismissalRegistry: StubRegistry(), scheduler: ManualScheduler())
        sg.running = true // as start() leaves it, without its own polls
        let refreshing = Task { await sg.refreshCurrentEvent() }
        while src.currentCalls.value == 0 { await Task.yield() }
        sg.stop()
        gate.release()
        let got = await refreshing.value
        XCTAssertNil(got, "a refresh that outlived stop() reports nothing")
        XCTAssertNil(sg.getCurrentMeetingEventSync(), "and leaves the cache stop() cleared empty")
    }
}
