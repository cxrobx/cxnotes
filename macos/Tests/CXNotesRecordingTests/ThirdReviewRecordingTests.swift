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

extension RecorderTests {
    /// Fourth review, item 3: the old capture is seen dead, the replacement is
    /// published healthy, and only THEN does the old capture's exit callback
    /// arrive. It must not mark the replacement failed or restart it.
    func testARetiredCapturesLateExitNeverActsOnItsReplacement() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        h.onStart = { handle in
            writeCapture(handle.arguments[0], 2)
            handle.stderr("STATUS: Capturing system audio")
        }
        let (rec, _) = liveRecorder(h, dir: dir)
        rec.resolveCapture = { "sck" }
        _ = try await rec.start()
        let original = try XCTUnwrap(h.started(.sckAudio).first)
        original.exitDeferringCallback(RecorderCore.exitStreamDied)   // status visible, callback pending
        let r = await rec.restartSystemCapture("no audio since the recording began")
        XCTAssertTrue(r.restarted)
        XCTAssertEqual(rec.manifest["tracks"]["system"]["status"], "recording")
        original.deliverDeferredExit()                                // the retired capture's late exit
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rec.manifest["tracks"]["system"]["status"], "recording",
                       "a retired capture's exit says nothing about the healthy replacement")
        XCTAssertEqual(h.started(.sckAudio).count, 2, "and spends no further restart")
        rec.cleanup()
    }
}

extension RecorderTests {
    /// Fifth review, item 1: the current capture dies while a restart is still
    /// in its preflight, and the preflight then fails. The death must be
    /// recorded — Stop must not file the partial track as `complete`.
    func testADeathDuringAFailedRestartPreflightIsRecorded() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        h.onStart = { handle in
            writeCapture(handle.arguments[0], 2)
            handle.stderr("STATUS: Capturing system audio")
        }
        let (rec, _) = liveRecorder(h, dir: dir)
        _ = try await rec.start()
        let original = try XCTUnwrap(h.started(.sckAudio).first)
        let gate = AsyncGate()
        rec.resolveCapture = { await gate.wait(); throw CXNotesError("capture module unavailable") }
        let restarting = Task { await rec.restartSystemCapture("no audio since the recording began") }
        await until { gate.arrivals == 1 }
        original.exit(RecorderCore.exitStreamDied)      // dies during the preflight
        gate.open()
        let r = await restarting.value
        XCTAssertFalse(r.restarted)
        XCTAssertEqual(rec.manifest["tracks"]["system"]["status"], "failed")
        let stopped = try await rec.stop()
        XCTAssertEqual(stopped.manifest["tracks"]["system"]["status"], "failed", "a partial track is not complete")
    }
}

/// Sixth review: the capture's exit STATUS decides, not when its callback lands.
extension RecorderTests {
    private func liveStarted() async throws -> (DualTrackRecorder, FakeCaptureHelpers, FakeHelperHandle) {
        let h = FakeCaptureHelpers()
        h.onStart = { handle in
            writeCapture(handle.arguments[0], 2)
            handle.stderr("STATUS: Capturing system audio")
        }
        let (rec, _) = liveRecorder(h, dir: makeTempDir())
        _ = try await rec.start()
        return (rec, h, try XCTUnwrap(h.started(.sckAudio).first))
    }

    /// Item 1a: died during preflight, the preflight failed, and the exit
    /// callback only arrives once Stop has begun (when it is suppressed).
    func testAPreflightDeathWhoseCallbackLandsDuringStopIsStillFailed() async throws {
        let (rec, _, original) = try await liveStarted()
        let gate = AsyncGate()
        rec.resolveCapture = { await gate.wait(); throw CXNotesError("capture module unavailable") }
        let restarting = Task { await rec.restartSystemCapture("no audio") }
        await until { gate.arrivals == 1 }
        original.exitDeferringCallback(RecorderCore.exitStreamDied)
        gate.open()
        _ = await restarting.value
        let stopping = Task { try await rec.stop() }
        original.deliverDeferredExit()
        let stopped = try await stopping.value
        XCTAssertEqual(stopped.manifest["tracks"]["system"]["status"], "failed")
    }

    /// Item 1b: died during preflight, preflight succeeded, the replacement
    /// failed to launch, and the callback is still pending.
    func testAPreflightDeathFollowedByAFailedReplacementIsStillFailed() async throws {
        let (rec, h, original) = try await liveStarted()
        let gate = AsyncGate()
        rec.resolveCapture = { await gate.wait(); return "sck" }
        let restarting = Task { await rec.restartSystemCapture("no audio") }
        await until { gate.arrivals == 1 }
        original.exitDeferringCallback(RecorderCore.exitStreamDied)
        h.startError = CXNotesError("could not start the capture")
        gate.open()
        let r = await restarting.value
        XCTAssertFalse(r.restarted)
        XCTAssertEqual(rec.manifest["tracks"]["system"]["status"], "failed")
        h.startError = nil
        let stopped = try await rec.stop()
        XCTAssertEqual(stopped.manifest["tracks"]["system"]["status"], "failed")
    }

    /// Item 4: a system capture whose stop exits 1 (teardown pending) is
    /// recorded as an unclean stop; its measured audio still counts.
    func testAnUncleanSystemStopIsRecorded() async throws {
        let (rec, _, original) = try await liveStarted()
        original.exitOnTerminate = CaptureHelperKind.exitError
        let stopped = try await rec.stop()
        XCTAssertEqual(stopped.manifest["tracks"]["system"]["stopIncomplete"], true)
        XCTAssertNotEqual(stopped.manifest["tracks"]["system"]["status"], "failed", "audible audio is not discarded")
    }

    /// Item 5: the current part comes from the recorder, whatever order the
    /// part-change callbacks are delivered in.
    func testTheCurrentPartIsTheRecordersNotTheLastCallbacks() async throws {
        let (rec, _, _) = try await liveStarted()
        var delivered: [String] = []
        rec.onSystemPartChange = { delivered.append($0) }
        let r = await rec.restartSystemCapture("no audio")
        XCTAssertTrue(r.restarted)
        XCTAssertEqual(rec.currentSystemPartFile, r.file)
        XCTAssertEqual(rec.currentSystemPartFile?.lastPathComponent, "system.part2.wav")
        rec.cleanup()
    }
}
