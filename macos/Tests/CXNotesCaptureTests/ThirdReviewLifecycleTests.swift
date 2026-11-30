import XCTest
@testable import CXNotesCapture
import CXNotesKit

/// 8: a rejected publication cleared `starting` before the starter had torn
/// its stream down, so `stop()` could return with teardown still pending.
final class ThirdReviewLifecycleTests: XCTestCase {
    final class FakeStream {}

    func testARejectedStartStaysInFlightUntilItsOwnTeardownCompletes() async {
        let life = StreamLifecycle<FakeStream>()
        XCTAssertTrue(life.beginStart())
        XCTAssertNil(life.requestStop())
        XCTAssertFalse(life.publish(FakeStream()), "the stop won: the starter must tear its stream down")
        let settled = LockedFlag()
        let waiter = Task.detached { await life.waitForStartToSettle(timeout: 5); settled.set() }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(settled.isSet, "stop() must not report stopped while the rejected stream is still being torn down")
        // The starter's stopCapture() + finalise are done.
        life.abortStart()
        await waiter.value
        XCTAssertTrue(settled.isSet)
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// Fourth review, item 5: the bounded wait says whether it settled.
final class FourthReviewLifecycleTests: XCTestCase {
    final class FakeStream {}

    func testATimedOutWaitReportsThatTeardownIsStillPending() async {
        let life = StreamLifecycle<FakeStream>()
        XCTAssertTrue(life.beginStart())
        XCTAssertNil(life.requestStop())
        XCTAssertFalse(life.publish(FakeStream()))       // rejected; teardown never finishes here
        let settled = await life.waitForStartToSettle(timeout: 0.03)
        XCTAssertFalse(settled, "a deadline is not a completed teardown")
        life.abortStart()
        let after = await life.waitForStartToSettle(timeout: 0.03)
        XCTAssertTrue(after)
    }
}

/// Fourth review, item 6: a force-killed in-process handle reports its exit
/// only after the capture's own teardown, so whoever waits for the exit and
/// then reads what the capture wrote (the slide inventory) reads it final.
final class FourthReviewKillOrderTests: XCTestCase {
    func testTheKillExitIsReportedOnlyAfterTeardown() {
        let handle = InProcessHelperHandle(kind: .slides, io: HelperIO())
        let tornDown = LockedFlag()
        handle.onForceKill {
            Thread.sleep(forTimeInterval: 0.05)   // a teardown still writing
            tornDown.set()
        }
        let observedAtExit = LockedFlag()
        let watcher = Thread {
            while handle.exitStatus == nil { usleep(500) }
            if tornDown.isSet { observedAtExit.set() }
        }
        watcher.start()
        handle.forceKill()
        XCTAssertEqual(handle.exitStatus, SIGKILL)
        let deadline = Date().addingTimeInterval(2)
        while !watcher.isFinished && Date() < deadline { usleep(1000) }
        XCTAssertTrue(observedAtExit.isSet, "the exit was visible before the teardown finished")
    }
}
