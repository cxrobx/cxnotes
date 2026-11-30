import XCTest
@testable import CXNotesCapture

/// The start/stop handshake both in-process captures publish their stream
/// through (second review, item 3).
final class StreamLifecycleTests: XCTestCase {
    final class FakeStream {}

    /// The reported race: stop() lands after start's "stopped?" check but
    /// before publication. With the check and publication atomic, the start
    /// is told it lost, and it — not nobody — stops the stream.
    func testAStopBeforePublicationMakesTheStartStopItsOwnStream() {
        let life = StreamLifecycle<FakeStream>()
        XCTAssertTrue(life.beginStart())
        XCTAssertNil(life.requestStop(), "nothing published yet")
        XCTAssertFalse(life.publish(FakeStream()), "a stop already requested: the starter must stop the stream itself")
        XCTAssertFalse(life.isRunning)
        XCTAssertNil(life.currentStream)
    }

    func testAStopAfterPublicationTakesTheStream() {
        let life = StreamLifecycle<FakeStream>()
        let s = FakeStream()
        XCTAssertTrue(life.beginStart())
        XCTAssertTrue(life.publish(s))
        XCTAssertTrue(life.isRunning)
        XCTAssertTrue(life.requestStop() === s)
        XCTAssertNil(life.requestStop(), "idempotent")
        XCTAssertFalse(life.isRunning)
    }

    func testASecondStartIsRefusedAndAStopBeforeStartPreventsIt() {
        let life = StreamLifecycle<FakeStream>()
        XCTAssertTrue(life.beginStart())
        XCTAssertFalse(life.beginStart(), "one start at a time")
        let stopped = StreamLifecycle<FakeStream>()
        _ = stopped.requestStop()
        XCTAssertFalse(stopped.beginStart(), "a stop that came first wins")
        XCTAssertTrue(stopped.wasStopRequested)
    }

    /// stop() during a start in flight waits for the start to settle, so
    /// "stopped" is never reported while ScreenCaptureKit is still answering.
    func testStopWaitsForAStartInFlight() async {
        let life = StreamLifecycle<FakeStream>()
        XCTAssertTrue(life.beginStart())
        XCTAssertNil(life.requestStop())
        let settledAt = Date().addingTimeInterval(0.2)
        Task.detached {
            try? await Task.sleep(nanoseconds: 200_000_000)
            // Rejected (a stop was requested): the starter tears its stream
            // down, then ends the start — the contract since review 3, item 8.
            if !life.publish(FakeStream()) { life.abortStart() }
        }
        // Must SETTLE, not merely time out: before the wait reported its
        // outcome this test passed by running out the 5 s clock.
        let settled = await life.waitForStartToSettle(timeout: 5)
        XCTAssertTrue(settled)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(settledAt), -0.02)
        XCTAssertNil(life.currentStream)
    }

    /// Hammer the two sides from many threads: no interleaving may leave a
    /// stream published after a stop.
    func testNoInterleavingLeavesAStreamRunningAfterStop() {
        for _ in 0..<2_000 {
            let life = StreamLifecycle<FakeStream>()
            XCTAssertTrue(life.beginStart())
            var leaked = false
            let group = DispatchGroup()
            DispatchQueue.global().async(group: group) {
                let s = FakeStream()
                if !life.publish(s) { /* starter stops its own stream */ }
            }
            DispatchQueue.global().async(group: group) { _ = life.requestStop() }
            group.wait()
            // After both ran, a stop was requested: nothing may remain published.
            if life.currentStream != nil || life.isRunning { leaked = true }
            XCTAssertFalse(leaked)
            if leaked { break }
        }
    }
}
