import XCTest
@testable import CXNotesCapture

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
