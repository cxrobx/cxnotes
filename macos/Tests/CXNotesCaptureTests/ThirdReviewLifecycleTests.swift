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

/// Fifth review, item 3: a kill in progress owns the handle's outcome.
final class FifthReviewKillTests: XCTestCase {
    func testAGracefulFinishCannotWinWhileAKillAbandons() {
        let handle = InProcessHelperHandle(kind: .slides, io: HelperIO())
        let inAbandon = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        handle.onForceKill { inAbandon.signal(); _ = release.wait(timeout: .now() + 2) }
        let killer = Thread { handle.forceKill() }
        killer.start()
        XCTAssertEqual(inAbandon.wait(timeout: .now() + 2), .success)
        handle.finish(0)                          // a graceful stop completes meanwhile
        XCTAssertNil(handle.exitStatus, "the kill has not finished; nothing may claim the outcome")
        release.signal()
        let deadline = Date().addingTimeInterval(2)
        while handle.exitStatus == nil && Date() < deadline { usleep(1000) }
        XCTAssertEqual(handle.exitStatus, SIGKILL)
    }

    func testASecondKillDoesNotReenterAbandon() {
        let handle = InProcessHelperHandle(kind: .slides, io: HelperIO())
        let calls = LockedCounter()
        let release = DispatchSemaphore(value: 0)
        handle.onForceKill { calls.bump(); _ = release.wait(timeout: .now() + 2) }
        let first = Thread { handle.forceKill() }
        first.start()
        while calls.value == 0 { usleep(500) }
        handle.forceKill()                        // returns at once: already killing
        XCTAssertEqual(calls.value, 1)
        XCTAssertNil(handle.exitStatus)
        release.signal()
        let deadline = Date().addingTimeInterval(2)
        while handle.exitStatus == nil && Date() < deadline { usleep(1000) }
        XCTAssertEqual(handle.exitStatus, SIGKILL)
        XCTAssertEqual(calls.value, 1)
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

/// Fifth review, item 5: a stop that did not complete is not a clean exit.
final class FifthReviewStopExitTests: XCTestCase {
    func testAStopWithTeardownPendingDoesNotExitZero() throws {
        let dir = NSTemporaryDirectory() + "cxnotes-sck-\(UUID().uuidString)"
        FS.mkdirp(dir)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = join(dir, "system.wav")
        let audio = Box<FakeAudioCapture?>(nil)
        let io = CapturedIO()
        let handle = try helpers(.test(audio: audio)).startInProcess(.sckAudio, arguments: [path], io: io.io)
        XCTAssertTrue(io.waitFor { $0.stderr.contains { $0.contains("STATUS: Capturing system audio") } })
        audio.value?.stopError = CaptureError.teardownPending
        handle.terminate()
        wait(for: [io.exited], timeout: 5)
        XCTAssertEqual(io.exitCode, CaptureHelperKind.exitError, "the recorder must not read 0 as 'the WAV is final'")
        XCTAssertTrue(io.stderr.contains { $0.contains("had not finished stopping") })
    }
}
