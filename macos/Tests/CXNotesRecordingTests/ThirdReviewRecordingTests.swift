import XCTest
@testable import CXNotesKit
@testable import CXNotesRecording

/// Third-review regressions in the recorder and the slide-capture session.
extension RecorderTests {
    // MARK: 2 — a replacement that dies while it is being spawned

    func testAReplacementThatExitsDuringSpawnIsHandledAsADeath() async {
        let (rec, h) = recordingRecorder()
        var moved: [String] = []
        rec.onSystemPartChange = { moved.append($0) }
        // The replacement reports its stream death before publication, while
        // the restart still holds its claim (`restartingSystem`).
        h.onStart = { handle in handle.exit(RecorderCore.exitStreamDied) }
        let r = await rec.restartSystemCapture("system capture exited (code 4)")
        XCTAssertFalse(r.restarted, "a replacement that is already dead is not a restart")
        XCTAssertEqual(rec.manifest["tracks"]["system"]["status"], "failed",
                       "Stop must not write `complete` over a capture that died as it started")
        XCTAssertEqual(moved, [], "nobody is pointed at a dead file")
        XCTAssertEqual(rec.systemParts.count, 2, "the part is kept on disk (invariant #22)")
    }
}

final class ThirdReviewSlideTests: XCTestCase {
    // MARK: 11 — a flush that never comes is reaped and recorded

    func testAFlushTimeoutForceKillsTheCaptureAndSaysSo() async throws {
        let h = FakeCaptureHelpers()
        h.onStart = { handle in handle.exitOnTerminate = nil } // ignores SIGTERM
        let s = SlideCaptureSession(helpers: h, clock: ManualClock(), readFile: { _ in nil })
        let started = s.start(makeTempDir("cxnotes-slides-"))
        XCTAssertTrue(started.started)
        let handle = try XCTUnwrap(h.started(.slides).first)
        let summary = await s.stop(flushTimeout: 0.1)
        XCTAssertEqual(handle.signals, ["SIGTERM", "SIGKILL"], "a capture that missed its flush deadline is reaped")
        XCTAssertTrue(handle.hasExited, "…and has exited before the summary is taken")
        XCTAssertEqual(summary.reason, "flush-timeout")
    }
}

final class ThirdReviewSoxTimeoutTests: XCTestCase {
    /// (a) A hung sox in stitching or the call mix ends as an error the
    /// callers already report as a warning, instead of holding the stop open.
    func testAHungSoxIsStoppedAtItsTimeout() async {
        let began = Date()
        do {
            try await RecorderCore.runSoxProcess("/bin/sleep", ["30"], timeout: 0.3)
            XCTFail("a sox that never finishes must not succeed")
        } catch {
            XCTAssertTrue("\(error)".contains("did not finish"), "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
    }
}
