import XCTest
@testable import CXNotesKit
@testable import CXNotesRecording

/// Regressions from the adversarial review of the native port. The JS
/// recorder ran each of these sections without yielding; the async Swift
/// port opened windows in them, and each test holds one open.
extension RecorderTests {
    // MARK: #2 — two restarts at once (invariant #22)

    func testConcurrentRestartsClaimOnceAndNeverShareAPartFile() async {
        let (rec, h) = recordingRecorder()
        let gate = AsyncGate()
        rec.resolveCapture = { await gate.wait(); return "sck" }
        // A stream exit and a dead verdict, back to back.
        let first = Task { await rec.restartSystemCapture("system capture exited (code 4)") }
        await until { gate.arrivals == 1 }
        let second = Task { await rec.restartSystemCapture("no audio since the recording began") }
        try? await Task.sleep(nanoseconds: 50_000_000)
        gate.open()
        let a = await first.value, b = await second.value
        XCTAssertEqual([a, b].filter(\.restarted).count, 1, "exactly one restart wins")
        XCTAssertEqual(b.reason, "a restart is already in progress")
        XCTAssertEqual(spawned(h).map(\.lastPathComponent), ["system.part2.wav"], "one capture, one part file")
        XCTAssertEqual(rec.systemParts.count, 2)
    }

    // MARK: #6 — a stop between the recheck and publication

    func testAStopLandingWhileTheReplacementSpawnsTerminatesIt() async {
        let (rec, h) = recordingRecorder()
        var moved: [String] = []
        rec.onSystemPartChange = { moved.append($0) }
        // Stop's first critical section (isRecording off, stopping on, the
        // kill list snapshotted) lands while the replacement is being spawned.
        h.onStart = { _ in rec.sync { rec.isRecording = false; rec.stopping = true } }
        let r = await rec.restartSystemCapture("test")
        XCTAssertFalse(r.restarted)
        let replacement = h.started(.sckAudio)[0]
        XCTAssertEqual(replacement.signals.first, "SIGTERM", "nobody else will ever reap it (gotcha #4)")
        XCTAssertTrue(replacement.hasExited)
        XCTAssertFalse(rec.systemProcess.map { $0 === replacement as AnyObject } ?? false, "never published")
        XCTAssertEqual(rec.systemParts.count, 1)
        XCTAssertEqual(moved, [])
    }

    // MARK: #4 — the session contract must exist before any capture (invariant #2)

    func testStartFailsLoudlyWhenTheSessionFolderCannotBeCreated() async {
        let dir = makeTempDir()
        XCTAssertTrue(FS.writeText("a file where the folder should be", to: join(dir, "recordings")))
        let h = FakeCaptureHelpers()
        let (rec, mics) = liveRecorder(h, dir: dir)
        do { _ = try await rec.start(); XCTFail("must refuse") } catch {
            XCTAssertTrue("\(error)".contains("session folder"), "\(error)")
        }
        XCTAssertTrue(h.started.isEmpty, "no capture without a session"); XCTAssertTrue(mics().isEmpty)
        XCTAssertFalse(rec.isRecording)
        rec.cleanup()
    }

    func testStartFailsLoudlyWhenTheManifestCannotBeWritten() async {
        let dir = makeTempDir()
        let clock = ManualClock()
        let stamp = RecorderCore.sessionTimestamp(Date(timeIntervalSince1970: clock.now() / 1000))
        // A directory where manifest.json must go: the atomic rename fails.
        FS.mkdirp(join(dir, "recordings", "\(stamp)_session", "manifest.json"))
        let h = FakeCaptureHelpers()
        var mics = 0
        let rec = DualTrackRecorder(outputDir: dir, micDevice: "Studio Mic", helpers: h, clock: clock)
        rec.soxPath = { "/usr/local/bin/sox" }
        rec.outputDeviceName = { nil }
        rec.micSpawner = { _, args, io in mics += 1; return FakeHelperHandle(arguments: args, io: io) }
        do { _ = try await rec.start(); XCTFail("must refuse") } catch {
            XCTAssertTrue("\(error)".contains("manifest"), "\(error)")
        }
        XCTAssertTrue(h.started.isEmpty); XCTAssertEqual(mics, 0)
        XCTAssertFalse(rec.isRecording)
        rec.cleanup()
    }

    // MARK: #5 — an exit that arrives before the recording is live

    func testAStreamDeathDuringStartIsHandledOnceLive() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        var first = true
        h.onStart = { handle in
            writeCapture(handle.arguments[0], 1)
            // The in-process helper can report exit 4 before start() returns.
            if first { first = false; handle.exit(RecorderCore.exitStreamDied) }
        }
        let (rec, _) = liveRecorder(h, dir: dir)
        let moved = expectation(description: "restarted in place")
        rec.onSystemPartChange = { _ in moved.fulfill() }
        _ = try await rec.start()
        await fulfillment(of: [moved], timeout: 2)
        XCTAssertEqual(spawned(h).map(\.lastPathComponent), ["system.wav", "system.part2.wav"])
        XCTAssertEqual(rec.manifest["tracks"]["system"]["restarts"], 1)
        rec.cleanup()
    }

    func testAnUnrestartableDeathDuringStartIsNotReportedComplete() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        h.onStart = { handle in
            writeCapture(handle.arguments[0], 1)
            handle.exit(RecorderCore.exitStreamDied)
        }
        let (rec, _) = liveRecorder(h, dir: dir)
        rec.resolveCapture = { throw CXNotesError("capture module unavailable") }
        // Locked: the warning arrives on the recorder's queue while the test
        // polls it (a plain captured var was a data race, caught by TSan).
        let warnings = LockedStrings()
        _ = try await rec.start(warningCallback: { warnings.append($0) })
        await until { !warnings.all.isEmpty }
        let stopped = try await rec.stop()
        XCTAssertEqual(stopped.manifest["tracks"]["system"]["status"], "failed", "a 1 s prefix is not a complete track")
        XCTAssertTrue(warnings.all.contains { $0.contains("could not be restarted") })
    }
}


final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
