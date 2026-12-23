import XCTest
@testable import CXNotesKit
@testable import CXNotesRecording

/// Writes `seconds` of non-silent 16 kHz 16-bit mono audio (or a bare header at 0).
func writeCapture(_ file: String, _ seconds: Double) {
    TestWAV.write(file, sampleCount: Int((seconds * 16000).rounded())) { _ in 6000 }
}

final class FakeCallCapture: CallCapturing {
    let segments: [CallSegment]
    var stopped = false
    init(_ segments: [CallSegment]) { self.segments = segments }
    func start(_ sessionDir: String, warningCallback: ((String) -> Void)?) -> CallStartResult {
        CallStartResult(started: true, status: "watching", reason: nil)
    }
    func stop() async -> CallSummary { stopped = true; return CallSummary(status: "stopped", reason: nil, segments: segments, events: []) }
    func kill() {}
}

/// Port of services/recorder.test.js + the two DualTrackRecorder cases of
/// startupWatchdog.test.js, plus start→stop through the fake helpers.
final class RecorderTests: XCTestCase {
    typealias R = RecorderCore
    let H = RecorderCore.wavHeaderBytes

    // MARK: sckStartupVerdict

    func testHeaderOnlyAt3sIsWarmingUp() {
        // THE REGRESSION: a one-shot 3000 ms check lost the cold-start race
        // (session 2026-07-31_16-45-59).
        XCTAssertEqual(R.sckStartupVerdict(H, elapsedMs: 3000), .wait)
        for e in [1650.0, 1680, 2500, 2900, 3000, 4000] { XCTAssertEqual(R.sckStartupVerdict(H, elapsedMs: e), .wait, "\(e)") }
    }

    func testVerdictAliveDeadMissing() {
        XCTAssertEqual(R.sckStartupVerdict(H + 1, elapsedMs: 0), .alive)
        XCTAssertEqual(R.sckStartupVerdict(30764, elapsedMs: 3000), .alive)
        XCTAssertEqual(R.sckStartupVerdict(H, elapsedMs: R.sckStartTimeoutMs), .dead)
        XCTAssertEqual(R.sckStartupVerdict(0, elapsedMs: R.sckStartTimeoutMs + 1), .dead)
        XCTAssertEqual(R.sckStartupVerdict(0, elapsedMs: 500), .wait)
        XCTAssertEqual(R.sckStartupVerdict(999999, elapsedMs: R.sckStartTimeoutMs * 10), .alive)
    }

    // MARK: watchSckStartup

    final class Harness {
        let clock = ManualClock()
        var idx = 0
        var calls: [String] = []
        var handle: Cancellable!
        init(sizes: [Int64?], recording: Bool = true) {
            handle = RecorderCore.watchSckStartup(
                getFilePath: { "/fake/system.wav" }, isRecording: { recording },
                onNoAudio: { [unowned self] in calls.append("warned") },
                onDecided: { [unowned self] in calls.append("decided:\($0.rawValue)") },
                readSize: { [unowned self] _ in sizes[min(idx, sizes.count - 1)] }, clock: clock)
        }
        func advance(_ ms: Double) { idx += 1; clock.advance(byMs: ms) }
        var isCleared: Bool { clock.pendingCount == 0 }
    }

    func testSlowStartRaisesNoWarning() {
        let h = Harness(sizes: [44, 44, 44, 44, 44, 30764])
        for _ in 0..<5 { h.advance(500) }
        XCTAssertEqual(h.calls, ["decided:alive"]); XCTAssertTrue(h.isCleared)
    }

    func testDeadSckWarnsAfterTimeout() {
        let h = Harness(sizes: [44])
        for _ in 0..<16 { h.advance(500) }
        XCTAssertTrue(h.calls.contains("warned")); XCTAssertTrue(h.isCleared)
    }

    func testNoWarningBeforeTimeout() {
        let h = Harness(sizes: [44])
        for _ in 0..<15 { h.advance(500) }
        XCTAssertFalse(h.calls.contains("warned"))
    }

    func testStopsQuietlyWhenRecordingEnds() {
        let h = Harness(sizes: [44], recording: false)
        h.advance(500)
        XCTAssertEqual(h.calls, ["decided:stopped"])
    }

    func testMissingFileKeepsWaiting() {
        let h = Harness(sizes: [nil])
        for _ in 0..<4 { h.advance(500) }
        XCTAssertEqual(h.calls, [])
    }

    // MARK: sckSilentWarning

    func testSilentWarning() {
        let msg = R.sckSilentWarning("Sam’s AirPods Pro")
        XCTAssertTrue(msg.contains("system track will be silent")); XCTAssertTrue(msg.lowercased().contains("microphone is still recording"))
        for d in ["Sam’s AirPods Pro", "BlackHole 2ch", "Some Aggregate Device"] { XCTAssertTrue(R.sckSilentWarning(d).contains(d)) }
        let base = R.sckSilentWarning(nil)
        XCTAssertTrue(base.contains("system track will be silent")); XCTAssertFalse(base.contains("Current output device"))
        for d in [nil, "MacBook Pro Speakers"] {
            XCTAssertNil(R.sckSilentWarning(d).range(of: "BlackHole|Multi-Output", options: [.regularExpression, .caseInsensitive]))
        }
    }

    // MARK: resolveSystemCaptureMethod — one success, three throws, no fallback

    func helpers(available: Bool = true, exit: Int32 = 0, stderr: String = "") -> FakeCaptureHelpers {
        let h = FakeCaptureHelpers()
        if !available { h.available = [] }
        h.runResult = { _, _ in HelperRunResult(exitCode: exit, stdout: "", stderr: stderr, timedOut: false) }
        return h
    }

    func message(_ body: () async throws -> String) async -> String? {
        do { _ = try await body(); return nil } catch { return "\(error)" }
    }

    func testResolveSuccess() async throws {
        let h = helpers()
        let m = try await R.resolveSystemCaptureMethod(helpers: h, osMajorVersion: 26)
        XCTAssertEqual(m, "sck")
        XCTAssertEqual(h.runs.first?.1, ["--check"])
    }

    func testResolveEachFailureNamesOneFix() async {
        let cases: [(String, FakeCaptureHelpers, String, String)] = [
            ("helper missing", helpers(available: false), "was not found", "permission|macOS 13"),
            ("grant refused", helpers(exit: 2), "Screen Recording", "build|macOS 13"),
            ("SCK unavailable", helpers(exit: 1, stderr: "no SCK on this OS"), "macOS 13", "build|Screen Recording"),
        ]
        for (label, h, wants, rejects) in cases {
            guard let msg = await message({ try await R.resolveSystemCaptureMethod(helpers: h, osMajorVersion: 26) }) else {
                XCTFail("\(label): should throw"); continue
            }
            XCTAssertTrue(msg.contains(wants), "\(label): \(msg)")
            XCTAssertNil(msg.range(of: rejects, options: .regularExpression), "\(label): \(msg)")
            XCTAssertNil(msg.range(of: "BlackHole", options: .caseInsensitive), label)
        }
        XCTAssertTrue(helpers(available: false).runs.isEmpty, "never probes without a capture")
    }

    func testResolveOldOS() async {
        let msg = await message({ try await R.resolveSystemCaptureMethod(helpers: self.helpers(), osMajorVersion: 12) })
        XCTAssertTrue(msg?.contains("macOS 13") ?? false)
    }

    // MARK: naming

    func testSessionTimestamp() {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = R.sessionTimestamp(f.date(from: "2026-08-07T14:23:45.678Z")!)
        XCTAssertEqual(stamp, "2026-08-07_14-23-45"); XCTAssertEqual(stamp.count, 19)
        XCTAssertNotNil("\(R.sessionTimestamp(Date(timeIntervalSince1970: 1767323045)))_session"
            .range(of: #"(\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2})_session"#, options: .regularExpression))
        let g = ISO8601DateFormatter()
        XCTAssertLessThan(R.sessionTimestamp(g.date(from: "2026-08-07T09:00:00Z")!), R.sessionTimestamp(g.date(from: "2026-08-07T14:00:00Z")!))
    }

    func testOversizeWarning() {
        XCTAssertEqual(R.oversizeWarning(1024 * 1024 * 1024), "Recording size is 1024MB. Consider stopping to avoid disk space issues.")
        XCTAssertTrue(R.oversizeWarning(Int64(1.6 * 1024 * 1024)).contains("is 2MB"))
        let m = R.oversizeWarning(2 * 1024 * 1024 * 1024)
        XCTAssertTrue(m.contains("Consider stopping"))
        XCTAssertNil(m.range(of: "stopped|aborted|cancelled", options: [.regularExpression, .caseInsensitive]))
    }

    // MARK: single-track Recorder lifecycle

    func testFreshRecorder() async {
        let rec = Recorder(outputDir: "/tmp/does-not-matter", helpers: FakeCaptureHelpers())
        XCTAssertNil(rec.getStatus()); XCTAssertFalse(rec.isRecording); XCTAssertNil(rec.captureProcess)
        let msg = await message({ _ = try await rec.stop(); return "" })
        XCTAssertTrue(msg?.contains("Nothing is being recorded") ?? false)
    }

    func testRecorderRefusesSecondStart() async {
        let rec = Recorder(outputDir: "/tmp/does-not-matter", helpers: FakeCaptureHelpers())
        rec.isRecording = true
        let msg = await message({ _ = try await rec.start(); return "" })
        XCTAssertTrue(msg?.contains("already running") ?? false)
    }

    func testRecorderStatusElapsed() {
        let clock = ManualClock()
        let rec = Recorder(outputDir: "/tmp", helpers: FakeCaptureHelpers(), clock: clock)
        rec.isRecording = true; rec.startTime = clock.now() - 5000; rec.currentFile = "/tmp/x_recording.wav"
        let s = rec.getStatus()!
        XCTAssertTrue(s.isRecording); XCTAssertEqual(s.filepath, "/tmp/x_recording.wav"); XCTAssertEqual(s.duration, 5000)
    }

    func testRecorderCleanupClearsBothTimers() {
        let clock = ManualClock()
        let rec = Recorder(outputDir: "/tmp", helpers: FakeCaptureHelpers(), clock: clock)
        rec.sizeInterval = clock.repeating(everyMs: 1000) {}
        rec.sckHealthInterval = clock.repeating(everyMs: 1000) {}
        rec.cleanup()
        XCTAssertNil(rec.sizeInterval); XCTAssertNil(rec.sckHealthInterval, "the SCK timer must go too")
        XCTAssertEqual(clock.pendingCount, 0); XCTAssertFalse(rec.isRecording)
        Recorder(outputDir: "/tmp", helpers: FakeCaptureHelpers()).cleanup()
    }

    func testRecorderCleanupKillsLiveOnly() {
        let rec = Recorder(outputDir: "/tmp", helpers: FakeCaptureHelpers())
        let p = FakeHelperHandle(); p.exitOnKill = nil
        rec.isRecording = true; rec.captureProcess = p
        rec.cleanup()
        XCTAssertEqual(p.signals, ["SIGKILL"])
        let rec2 = Recorder(outputDir: "/tmp", helpers: FakeCaptureHelpers())
        let q = FakeHelperHandle()
        rec2.isRecording = false; rec2.captureProcess = q
        rec2.cleanup()
        XCTAssertEqual(q.signals, [])
    }

    func testRecorderStartStopThroughHelpers() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        h.onStart = { handle in
            writeCapture(handle.arguments[0], 1)
            handle.onTerminate = { writeCapture(handle.arguments[0], 2) }
        }
        let rec = Recorder(outputDir: dir, helpers: h, outputDeviceName: { nil })
        let r = try await rec.start()
        XCTAssertEqual(h.started[0].kind, .sckAudio)
        XCTAssertEqual(Array(h.started[0].arguments.dropFirst()), ["--sample-rate", "16000", "--channels", "1", "--bit-depth", "16"])
        XCTAssertTrue(r.filepath.hasSuffix("_recording.wav")); XCTAssertTrue(r.filepath.contains("/recordings/"))
        let s = try await rec.stop()
        XCTAssertEqual(s.size, 44 + 64000); XCTAssertEqual(h.started[0].signals, ["SIGTERM"])
        XCTAssertFalse(rec.isRecording)
    }

    func testRecorderStreamDeathEndsAndSays() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        let rec = Recorder(outputDir: dir, helpers: h, outputDeviceName: { nil })
        var warnings: [String] = []
        _ = try await rec.start(warningCallback: { warnings.append($0) })
        h.started[0].exit(RecorderCore.exitStreamDied)
        XCTAssertFalse(rec.isRecording)
        XCTAssertTrue(warnings.last?.contains("stopped unexpectedly — the recording has ended") ?? false)
        let rec2 = Recorder(outputDir: dir, helpers: h, outputDeviceName: { nil })
        _ = try await rec2.start(warningCallback: { warnings.append($0) })
        h.started[1].exit(2)
        XCTAssertTrue(warnings.last?.contains("Screen Recording permission denied") ?? false)
    }

    // MARK: stitching arithmetic

    func partOf(_ file: String, _ seconds: Double, _ stoppedAt: Double) -> StitchPart {
        StitchPart(file: file, bytes: H + Int64((seconds * 16000 * 2).rounded()), stoppedAt: stoppedAt)
    }

    func testWavDurationMs() {
        XCTAssertEqual(R.wavDurationMs(H + 16000 * 2 * 10), 10000)
        XCTAssertEqual(R.wavDurationMs(H), 0); XCTAssertEqual(R.wavDurationMs(0), 0); XCTAssertEqual(R.wavDurationMs(nil), 0)
    }

    func testPlanStitch() {
        XCTAssertEqual(R.planStitch([partOf("system.wav", 60, 100000)]), [.part(file: "system.wav")])
        XCTAssertEqual(R.planStitch([partOf("system.wav", 10, 100000), partOf("system.part2.wav", 5, 108000)]),
                       [.part(file: "system.wav"), .pad(ms: 3000), .part(file: "system.part2.wav")])
        XCTAssertEqual(R.planStitch([partOf("system.wav", 10, 100000), partOf("system.part2.wav", 2, 110000)])[1], .pad(ms: 8000))
        XCTAssertEqual(R.planStitch([partOf("system.wav", 10, 100000), partOf("system.part2.wav", 30, 105000)]),
                       [.part(file: "system.wav"), .part(file: "system.part2.wav")], "no negative pad")
        let three = R.planStitch([partOf("system.wav", 10, 100000), partOf("system.part2.wav", 10, 115000), partOf("system.part3.wav", 10, 132000)])
        XCTAssertEqual(three, [.part(file: "system.wav"), .pad(ms: 5000), .part(file: "system.part2.wav"), .pad(ms: 7000), .part(file: "system.part3.wav")])
    }

    func testStitchedLengthMatchesWallClock() {
        let parts = [partOf("system.wav", 12, 100000), partOf("system.part2.wav", 20, 140000)]
        let total = R.planStitch(parts).reduce(0.0) { acc, seg in
            switch seg {
            case .pad(let ms): return acc + ms
            case .part(let f): return acc + R.wavDurationMs(parts.first { $0.file == f }!.bytes)
            }
        }
        let firstStart = parts[0].stoppedAt! - R.wavDurationMs(parts[0].bytes)
        XCTAssertEqual(total, parts.last!.stoppedAt! - firstStart)
    }

    // MARK: resolveFinalTrackStatus

    func testFinalTrackStatus() {
        XCTAssertEqual(R.resolveFinalTrackStatus("silent", sizeBytes: 5_000_000), "silent")
        XCTAssertEqual(R.resolveFinalTrackStatus("failed", sizeBytes: 5_000_000), "failed")
        XCTAssertEqual(R.resolveFinalTrackStatus("error", sizeBytes: 5_000_000), "error")
        XCTAssertEqual(R.resolveFinalTrackStatus("recording", sizeBytes: 5_000_000), "complete")
        XCTAssertEqual(R.resolveFinalTrackStatus("silent", sizeBytes: 0), "empty")
        XCTAssertEqual(R.resolveFinalTrackStatus("recording", sizeBytes: 0), "empty")
        XCTAssertEqual(R.resolveFinalTrackStatus("recording", sizeBytes: 5_000_000, measuredSilent: true), "silent")
        XCTAssertEqual(R.resolveFinalTrackStatus("recording", sizeBytes: 5_000_000, measuredSilent: false), "complete")
        XCTAssertEqual(R.resolveFinalTrackStatus("failed", sizeBytes: 5_000_000, measuredSilent: true), "failed")
    }

    // MARK: restartSystemCapture

    func recordingRecorder() -> (DualTrackRecorder, FakeCaptureHelpers) {
        let dir = makeTempDir("cxnotes-restart-")
        let h = FakeCaptureHelpers()
        let rec = DualTrackRecorder(outputDir: dir, micDevice: "mic", helpers: h)
        rec.sessionDir = dir
        rec.systemFile = join(dir, "system.wav")
        rec.micFile = join(dir, "mic.wav")
        rec.isRecording = true
        rec.manifest = ["tracks": ["system": [:], "mic": [:]]]
        rec.systemParts = [StitchPart(file: rec.systemFile!, bytes: 0, stoppedAt: nil)]
        rec.systemProcess = FakeHelperHandle()
        rec.resolveCapture = { "sck" }
        rec.outputDeviceName = { nil }
        return (rec, h)
    }

    func spawned(_ h: FakeCaptureHelpers) -> [String] { h.started(.sckAudio).map { $0.arguments[0] } }

    func testOrdinaryRestartSpawnsReplacement() async {
        let (rec, h) = recordingRecorder()
        var moved: [String] = []
        rec.onSystemPartChange = { moved.append($0) }
        let r = await rec.restartSystemCapture("test")
        XCTAssertTrue(r.restarted)
        XCTAssertEqual(spawned(h).count, 1); XCTAssertTrue(spawned(h)[0].hasSuffix("system.part2.wav"))
        XCTAssertEqual(rec.systemParts.count, 2)
        XCTAssertEqual(rec.manifest["tracks"]["system"]["restarts"], 1)
        XCTAssertEqual(rec.manifest["tracks"]["system"]["status"], "recording")
        XCTAssertEqual(moved, [spawned(h)[0]])
        XCTAssertEqual(Array(h.started[0].arguments.dropFirst()), ["--sample-rate", "16000", "--channels", "1", "--bit-depth", "16"])
    }

    func testStopDuringRestartDoesNotOrphan() async {
        // THE BUG: the guard ran before the drain wait; a stop landing inside
        // that window would leave a replacement owned by nobody (gotcha #4).
        let (rec, h) = recordingRecorder()
        let dying = rec.systemProcess as! FakeHelperHandle
        dying.exitOnTerminate = nil
        let pending = Task { await rec.restartSystemCapture("test") }
        while !dying.signals.contains("SIGTERM") { try? await Task.sleep(nanoseconds: 2_000_000) }
        rec.sync { rec.isRecording = false; rec.stopping = true }
        dying.exit(0)
        let r = await pending.value
        XCTAssertFalse(r.restarted)
        XCTAssertEqual(spawned(h).count, 0); XCTAssertEqual(rec.systemParts.count, 1)
    }

    func testRestartBudgetAndInterval() async {
        let (rec, h) = recordingRecorder()
        rec.systemRestartCount = R.systemRestartMax
        let a = await rec.restartSystemCapture("test")
        XCTAssertFalse(a.restarted)
        let (rec2, h2) = recordingRecorder()
        rec2.systemRestartCount = 1
        rec2.lastSystemRestartAt = rec2.clock.now() - 1000
        let b = await rec2.restartSystemCapture("test")
        XCTAssertFalse(b.restarted); XCTAssertEqual(b.reason, "restarted too recently")
        XCTAssertEqual(spawned(h).count + spawned(h2).count, 0)
    }

    func testRestartNeverSignalsMic() async {
        let (rec, _) = recordingRecorder()
        let mic = FakeHelperHandle(kind: .sckAudio)
        rec.micProcess = mic
        _ = await rec.restartSystemCapture("test")
        XCTAssertEqual(mic.signals, [])
        XCTAssertEqual(rec.micFile, join(rec.sessionDir!, "mic.wav"))
    }

    // MARK: stitchSystemParts

    func testPromotesOnlyPartWithAudio() async {
        let (rec, _) = recordingRecorder()
        let part2 = join(rec.sessionDir!, "system.part2.wav")
        writeCapture(rec.systemFile!, 0); writeCapture(part2, 5)
        rec.systemParts = [StitchPart(file: rec.systemFile!, bytes: 0, stoppedAt: 1000), StitchPart(file: part2, bytes: 0, stoppedAt: 9000)]
        let r = await rec.stitchSystemParts()
        XCTAssertTrue(r.stitched)
        XCTAssertGreaterThan(FS.size(rec.systemFile!)!, H)
        XCTAssertTrue(FS.exists(join(rec.sessionDir!, "system.part1.wav")))
    }

    func testLeavesSystemAloneWhenPartOneIsOnlyAudio() async {
        let (rec, _) = recordingRecorder()
        writeCapture(rec.systemFile!, 5)
        let part2 = join(rec.sessionDir!, "system.part2.wav"); writeCapture(part2, 0)
        rec.systemParts = [StitchPart(file: rec.systemFile!, bytes: 0, stoppedAt: 1000), StitchPart(file: part2, bytes: 0, stoppedAt: 9000)]
        let before = FS.size(rec.systemFile!)
        _ = await rec.stitchSystemParts()
        XCTAssertEqual(FS.size(rec.systemFile!), before)
    }

    func testFailedSwapPutsPartOneBack() {
        let (rec, _) = recordingRecorder()
        writeCapture(rec.systemFile!, 5)
        let original = FS.size(rec.systemFile!)
        XCTAssertThrowsError(try rec.replaceSystemFileWith("/nope/missing.wav"))
        XCTAssertTrue(FS.exists(rec.systemFile!)); XCTAssertEqual(FS.size(rec.systemFile!), original)
        XCTAssertEqual(rec.systemParts[0].file, rec.systemFile!)
    }

    func testStitchFailureLeavesPreRestartAudio() async throws {
        _ = try soxOrSkip()
        let (rec, _) = recordingRecorder()
        writeCapture(rec.systemFile!, 5)
        let part2 = join(rec.sessionDir!, "system.part2.wav"); writeCapture(part2, 5)
        rec.systemParts = [StitchPart(file: rec.systemFile!, bytes: 0, stoppedAt: 1000), StitchPart(file: part2, bytes: 0, stoppedAt: 9000)]
        let before = FS.size(rec.systemFile!)
        rec.replaceSystemFileOverride = { _ in throw CXNotesError("disk full") }
        let r = await rec.stitchSystemParts()
        XCTAssertFalse(r.stitched); XCTAssertEqual(r.reason, "disk full")
        XCTAssertEqual(FS.size(rec.systemFile!), before)
    }

    func testJoinsTwoPartsWithPad() async throws {
        _ = try soxOrSkip()
        let (rec, _) = recordingRecorder()
        let part2 = join(rec.sessionDir!, "system.part2.wav")
        writeCapture(rec.systemFile!, 4); writeCapture(part2, 5)
        rec.systemParts = [StitchPart(file: rec.systemFile!, bytes: 0, stoppedAt: 100000), StitchPart(file: part2, bytes: 0, stoppedAt: 108000)]
        let r = await rec.stitchSystemParts()
        XCTAssertTrue(r.stitched, r.reason ?? "")
        let seconds = Double(FS.size(rec.systemFile!)! - H) / 32000
        XCTAssertLessThan(abs(seconds - 12), 0.1, "\(seconds)")
        XCTAssertTrue(FS.exists(join(rec.sessionDir!, "system.part1.wav"))); XCTAssertTrue(FS.exists(part2))
        XCTAssertEqual(FS.list(rec.sessionDir!).filter { $0.contains("pad") }, [])
    }

    // MARK: call audio at stop (invariant #26)

    func stoppableRecorder(_ call: CallCapturing?) -> DualTrackRecorder {
        let (rec, _) = recordingRecorder()
        writeCapture(rec.systemFile!, 3); writeCapture(rec.micFile!, 3)
        rec.micProcess = FakeHelperHandle()
        rec.startTime = rec.clock.now() - 3000
        rec.manifest = ["tracks": ["system": ["status": "recording"], "mic": ["status": "recording"]], "slides": [:]]
        rec.callCapture = call
        return rec
    }

    func testStopWithoutCallAudioByteIdentical() async throws {
        let rec = stoppableRecorder(nil)
        let before = FileManager.default.contents(atPath: rec.systemFile!)
        let r = try await rec.stop()
        XCTAssertEqual(FileManager.default.contents(atPath: rec.systemFile!), before)
        XCTAssertFalse(FS.exists(join(rec.sessionDir!, "system.sck.wav")))
        XCTAssertTrue(rec.manifest["callAudio"].isNull)
        XCTAssertEqual(r.manifest["tracks"]["system"]["status"], "complete")
        XCTAssertEqual(r.manifest["tracks"]["mic"]["status"], "complete")
        XCTAssertTrue(FS.exists(join(rec.sessionDir!, "manifest.json")))
    }

    func testStopWithCallOnButNoCallByteIdentical() async throws {
        let call = FakeCallCapture([])
        let rec = stoppableRecorder(call)
        let before = FileManager.default.contents(atPath: rec.systemFile!)
        _ = try await rec.stop()
        XCTAssertTrue(call.stopped)
        XCTAssertEqual(FileManager.default.contents(atPath: rec.systemFile!), before)
        XCTAssertFalse(FS.exists(join(rec.sessionDir!, "system.sck.wav")))
        XCTAssertEqual(rec.manifest["callAudio"]["mixed"], false)
        XCTAssertEqual(rec.manifest["callAudio"]["segments"], [])
    }

    func testStopWithSilentCallSegmentUntouched() async throws {
        let now = Date().timeIntervalSince1970 * 1000
        let rec = stoppableRecorder(FakeCallCapture([CallSegment(file: "call.1.wav", sampleRate: 16000, startEpochMs: now - 2000,
                                                                 endEpochMs: now, frames: 32000, peak: 0, endReason: "call-ended")]))
        let before = FileManager.default.contents(atPath: rec.systemFile!)
        _ = try await rec.stop()
        XCTAssertEqual(FileManager.default.contents(atPath: rec.systemFile!), before)
        XCTAssertEqual(rec.manifest["callAudio"]["segments"].arrayValue?.count, 1)
    }

    func testStopWithAudibleCallMixes() async throws {
        _ = try soxOrSkip()
        let rec = stoppableRecorder(nil)
        writeCapture(join(rec.sessionDir!, "call.1.wav"), 1)
        let now = Date().timeIntervalSince1970 * 1000
        rec.callCapture = FakeCallCapture([CallSegment(file: "call.1.wav", sampleRate: 16000, startEpochMs: now - 1500,
                                                       endEpochMs: now - 500, frames: 16000, peak: 6000, endReason: "call-ended")])
        let before = FileManager.default.contents(atPath: rec.systemFile!)
        _ = try await rec.stop()
        XCTAssertEqual(rec.manifest["callAudio"]["mixed"], true, rec.manifest["callAudio"]["mixError"].stringValue ?? "")
        XCTAssertEqual(FileManager.default.contents(atPath: join(rec.sessionDir!, "system.sck.wav")), before)
        XCTAssertNotEqual(FileManager.default.contents(atPath: rec.systemFile!), before)
        XCTAssertTrue(FS.exists(join(rec.sessionDir!, "call.1.wav")))
    }

    func testStopMeasuresSilenceAfterRestartReset() async throws {
        // A restart resets status to 'recording'; only reading the file catches
        // a zero-filled track (gotcha #16).
        let rec = stoppableRecorder(nil)
        TestWAV.write(rec.systemFile!, sampleCount: 48000) { _ in 0 }
        let r = try await rec.stop()
        XCTAssertEqual(r.manifest["tracks"]["system"]["status"], "silent")
        XCTAssertEqual(r.manifest["tracks"]["mic"]["status"], "complete")
    }

    // MARK: startup watchdog on the recorder (gotcha #26)

    func testHangMarksManifestTracesAndCallsOnce() async {
        let dir = makeTempDir("cxn-watchdog-")
        let rec = DualTrackRecorder(outputDir: dir, micDevice: "Mic", helpers: FakeCaptureHelpers())
        rec.sessionDir = dir
        rec.micFile = join(dir, "mic.wav") // never created: sox blocked
        rec.systemProcess = FakeHelperHandle(pid: 13) // never prints Capturing
        rec.micProcess = FakeHelperHandle(pid: 12)
        rec.manifest = [:]
        rec.isRecording = true
        let trace = StartupTrace(sessionDir: dir)
        let clock = ManualClock()
        let got = expectation(description: "hang")
        var infos: [AudioHangInfo] = []
        rec.onAudioSystemHang = { infos.append($0); got.fulfill() }
        let seen = CallLog()
        rec.armStartupWatchdog(trace, collect: { _, pids in
            seen.add(pids.keys.sorted().map { "\($0)=\(pids[$0]!.map(String.init) ?? "nil")" })
            return HangEvidence(json: ["dir": "ev"], dir: "ev")
        }, timeoutMs: 1000, clock: clock)
        clock.advance(byMs: 1000)
        await fulfillment(of: [got], timeout: 2)
        XCTAssertEqual(infos.count, 1)
        XCTAssertEqual(seen.all, [["sck-audio-capture=13", "sox=12"]])
        XCTAssertFalse(rec.manifest["startupHang"].isNull)
        XCTAssertTrue(FS.readText(trace.file)!.contains("HANG: neither track opened"))
        clock.advance(byMs: 5000)
        XCTAssertEqual(infos.count, 1)
    }

    func testCapturingLinePlusMicFileIsNoHang() {
        let dir = makeTempDir("cxn-watchdog-")
        let rec = DualTrackRecorder(outputDir: dir, micDevice: "Mic", helpers: FakeCaptureHelpers())
        rec.sessionDir = dir
        rec.micFile = join(dir, "mic.wav"); FS.writeText("", to: rec.micFile!)
        rec.systemProcess = FakeHelperHandle(pid: 13)
        rec.systemCapturing = CaptureFlag(true)
        rec.micProcess = FakeHelperHandle(pid: 12)
        rec.manifest = [:]
        rec.isRecording = true
        let clock = ManualClock()
        var hung = false
        rec.onAudioSystemHang = { _ in hung = true }
        rec.armStartupWatchdog(StartupTrace(sessionDir: dir), timeoutMs: 1000, clock: clock)
        clock.advance(byMs: 500); clock.advance(byMs: 1000)
        XCTAssertFalse(hung); XCTAssertTrue(rec.manifest["startupHang"].isNull)
    }

    // MARK: start → stop through the fake helpers

    func liveRecorder(_ h: FakeCaptureHelpers, dir: String) -> (DualTrackRecorder, () -> [FakeHelperHandle]) {
        var mics: [FakeHelperHandle] = []
        let rec = DualTrackRecorder(outputDir: dir, micDevice: "Studio Mic", meetingContext: MeetingContext(title: "Weekly sync"), helpers: h)
        rec.soxPath = { "/usr/local/bin/sox" }
        rec.outputDeviceName = { nil }
        rec.micSpawner = { sox, args, io in
            XCTAssertEqual(sox, "/usr/local/bin/sox")
            let m = FakeHelperHandle(kind: .sckAudio, arguments: args, io: io, pid: 12)
            writeCapture(args.last!, 2)
            mics.append(m)
            return m
        }
        return (rec, { mics })
    }

    func testStartWritesSessionContractAndStops() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        h.onStart = { handle in
            writeCapture(handle.arguments[0], 2)
            handle.stderr("STATUS: Capturing system audio")
        }
        let (rec, mics) = liveRecorder(h, dir: dir)
        let r = try await rec.start()
        // invariant #2: recordings/{timestamp}_session/ with manifest + both tracks.
        XCTAssertNotNil(r.sessionDir.range(of: #"/recordings/\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}_session$"#, options: .regularExpression))
        XCTAssertEqual(r.systemFile, join(r.sessionDir, "system.wav")); XCTAssertEqual(r.micFile, join(r.sessionDir, "mic.wav"))
        let m = JSONFile.read(join(r.sessionDir, "manifest.json"))!
        XCTAssertEqual(m["captureMethod"], "sck"); XCTAssertEqual(m["mode"], "dual")
        XCTAssertEqual(m["tracks"]["system"]["label"], "Remote"); XCTAssertEqual(m["tracks"]["mic"]["label"], "Me")
        XCTAssertEqual(m["tracks"]["mic"]["device"], "Studio Mic"); XCTAssertEqual(m["meetingContext"]["title"], "Weekly sync")
        XCTAssertEqual(m["slides"]["status"], "disabled"); XCTAssertEqual(m["callAudio"]["status"], "disabled")
        XCTAssertEqual(mics()[0].arguments, ["-t", "coreaudio", "Studio Mic", "-r", "16000", "-b", "16", "-c", "1", r.micFile])
        XCTAssertTrue(rec.systemCapturing.isSet)
        XCTAssertTrue(FS.readText(join(r.sessionDir, StartupWatchdog.traceFile))!.contains("manifest written"))

        let stopped = try await rec.stop()
        XCTAssertEqual(h.started[0].signals, ["SIGTERM"]); XCTAssertEqual(mics()[0].signals, ["SIGTERM"])
        XCTAssertEqual(stopped.manifest["tracks"]["system"]["status"], "complete")
        XCTAssertEqual(stopped.systemSize, 44 + 64000)
        XCTAssertFalse(stopped.manifest["endTime"].isNull)
        XCTAssertTrue(FS.readText(join(r.sessionDir, StartupWatchdog.traceFile))!.contains("stop requested"))
    }

    func testStreamDeathRestartsInPlaceAndStitches() async throws {
        _ = try soxOrSkip()
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        h.onStart = { handle in writeCapture(handle.arguments[0], 2) }
        let (rec, mics) = liveRecorder(h, dir: dir)
        let moved = expectation(description: "part change")
        rec.onSystemPartChange = { _ in moved.fulfill() }
        _ = try await rec.start()
        h.started(.sckAudio)[0].exit(RecorderCore.exitStreamDied)
        await fulfillment(of: [moved], timeout: 3)
        XCTAssertEqual(spawned(h).map(\.lastPathComponent), ["system.wav", "system.part2.wav"])
        XCTAssertEqual(mics()[0].signals, [], "the mic is never touched (invariant #22)")
        XCTAssertEqual(rec.manifest["tracks"]["system"]["restarts"], 1)
        let stopped = try await rec.stop()
        XCTAssertEqual(stopped.manifest["tracks"]["system"]["stitched"], true)
        XCTAssertEqual(stopped.manifest["tracks"]["system"]["parts"].arrayValue?.count, 2)
        XCTAssertTrue(FS.exists(join(stopped.sessionDir, "system.part1.wav")))
        XCTAssertTrue(FS.exists(join(stopped.sessionDir, "system.part2.wav")))
    }

    func testPermissionDeathWarnsAndStartRefusesWhenSckMissing() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        h.available = []
        let (rec, mics) = liveRecorder(h, dir: dir)
        do { _ = try await rec.start(); XCTFail("must refuse") } catch {
            XCTAssertTrue("\(error)".contains("was not found"))
        }
        XCTAssertTrue(mics().isEmpty, "nothing is started when SCK cannot be")
        XCTAssertFalse(rec.isRecording)
    }

    func testCleanupKillsBothTracks() async throws {
        let dir = makeTempDir()
        let h = FakeCaptureHelpers()
        let (rec, mics) = liveRecorder(h, dir: dir)
        _ = try await rec.start()
        rec.cleanup()
        XCTAssertEqual(h.started[0].signals, ["SIGKILL"]); XCTAssertEqual(mics()[0].signals, ["SIGKILL"])
        XCTAssertFalse(rec.isRecording)
    }
}
