import XCTest
@testable import CXNotesApp
import CXNotesKit
@testable import CXNotesRecording

/// Regressions from the third correctness review. Most are one shape: a step
/// that awaits, and state that changes under it — a launch probe outliving a
/// start, a stop landing mid-start, a probe or part change from one recording
/// (or one part file) arriving after the next has begun.
@MainActor
final class ThirdReviewTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    // MARK: 1 — launch's awaited device probe outlives a start

    func testALaunchWhoseDeviceProbeOutlivesAStartNeverReplacesTheRecording() async throws {
        h.micProbeHold.arm()
        let launching = Task { await h.coordinator.launch() }
        await until { self.h.micProbeHold.arrived }
        await h.startRecording(title: "Started during launch")
        let live = try XCTUnwrap(h.dual)
        XCTAssertTrue(live.isRecording)
        h.micProbeHold.release()
        await launching.value
        XCTAssertTrue(h.dual === live, "launch must not rebuild the recorders under a live recording (invariant #11)")
        let stopped = await h.coordinator.stopRecording("test")
        XCTAssertFalse(stopped.skipped, "Stop must reach the recording that is running")
        XCTAssertEqual(live.stopCalls, 1)
        XCTAssertFalse(live.isRecording)
    }

    // MARK: 5 — Stop during a start in flight

    func testAStopDuringAStartInFlightIsHonoured() async throws {
        let gate = AsyncGate()
        h.dualStartGate = gate
        let starting = Task { await h.startRecording(title: "Stopped while starting") }
        await until { self.h.dual?.startCalls == 1 }
        let recorder = try XCTUnwrap(h.dual)
        let stopping = Task { await h.coordinator.stopRecording("tray-menu") }
        await drainMainQueue()
        gate.open()
        await starting.value
        let outcome = await stopping.value
        await drainMainQueue()
        XCTAssertFalse(recorder.isRecording, "a Stop requested during the start must not leave capture live")
        XCTAssertEqual(recorder.stopCalls, 1)
        XCTAssertFalse(outcome.skipped)
        XCTAssertFalse(h.coordinator.isRecorderBusy())
    }

    // MARK: 6 — probe in-flight state belongs to one recording

    func testAnEarlierMeetingsProbeNeverBlocksTheNextMeetingsStartupProbe() async throws {
        h.verdicts = [CaptureVerdict(verdict: "alive", confidence: "signature-detected")]
        await h.startRecording(title: "Earlier")
        let earlier = try XCTUnwrap(h.dual)
        XCTAssertTrue(FS.writeText(String(repeating: "x", count: 200), to: try XCTUnwrap(earlier.systemCaptureFile)))
        await until { self.h.verifyCalls == 1 && self.h.coordinator.captureVerification?.verdict == "alive" }
        // The earlier meeting's dead-signal confirmation is still out…
        let gate = AsyncGate()
        h.verifyGate = gate
        let confirming = Task { await h.coordinator.confirmDeadSystemSignal() }
        await until { gate.arrivals == 1 }
        h.verifyGate = nil
        _ = await h.coordinator.stopRecording()
        // …when the next one starts and runs its one-shot startup probe.
        h.verdicts = [CaptureVerdict(verdict: "alive", confidence: "signature-detected")]
        await h.startRecording(title: "Later")
        XCTAssertTrue(FS.writeText(String(repeating: "x", count: 200), to: try XCTUnwrap(h.dual?.systemCaptureFile)))
        // Wait for the startup probe to begin, then to settle (or not).
        await until { self.h.coordinator.captureVerification != nil }
        await until { self.h.coordinator.captureVerification.map { $0.verdict != "probing" } ?? false }
        XCTAssertEqual(h.coordinator.captureVerification?.verdict, "alive",
                       "the panel must not stay on 'probing' because another meeting's probe was out")
        gate.open()
        await confirming.value
        _ = await h.coordinator.stopRecording()
    }

    // MARK: 7 — part changes and probe results are scoped

    func testAQueuedPartChangeFromThePreviousRecordingIsIgnored() async throws {
        await h.startRecording(title: "Earlier")
        let earlier = try XCTUnwrap(h.dual)
        _ = await h.coordinator.stopRecording()
        await h.startRecording(title: "Later")
        let current = try XCTUnwrap(h.dual)
        XCTAssertFalse(earlier === current)
        earlier.onSystemPartChange?("/somewhere/else/system.part2.wav")
        await drainMainQueue()
        XCTAssertEqual(h.coordinator.levelMonitor?.trackPaths["system"], current.systemCaptureFile,
                       "the next meeting's monitor must keep reading its own file")
        _ = await h.coordinator.stopRecording()
    }

    func testAProbeVerdictAboutAReplacedPartNeverActsOnTheReplacement() async throws {
        h.verdicts = [CaptureVerdict(verdict: "alive", confidence: "signature-detected")]
        await h.startRecording(title: "Restarted mid-probe")
        let dual = try XCTUnwrap(h.dual)
        XCTAssertTrue(FS.writeText(String(repeating: "x", count: 200), to: try XCTUnwrap(dual.systemCaptureFile)))
        await until { self.h.verifyCalls == 1 && self.h.coordinator.captureVerification?.verdict == "alive" }
        let gate = AsyncGate()
        h.verifyGate = gate
        h.verdicts = [CaptureVerdict(verdict: "dead")]
        let confirming = Task { await h.coordinator.confirmDeadSystemSignal() }
        await until { gate.arrivals == 1 }
        // The stream died and the recorder restarted onto a new part while the
        // probe of the OLD part was out (invariant #22).
        let part2 = join(try XCTUnwrap(dual.sessionDir), "system.part2.wav")
        dual.systemCaptureFile = part2
        h.coordinator.retargetSystemTrack(part2)
        gate.open()
        await confirming.value
        XCTAssertEqual(dual.silentMarks, 0, "a verdict about part 1 must not mark part 2 silent")
        XCTAssertEqual(dual.restartCalls, 0, "nor spend a restart on it")
        XCTAssertFalse(h.coordinator.systemSignalDead)
        _ = await h.coordinator.stopRecording()
    }

    // MARK: 13 — failed saves and live silence settings

    func testAFailedSaveLeavesTheLoginItemAsItWas() async {
        h.loginItems.openAtLogin = false
        let backend = AppBackend(coordinator: h.coordinator)
        chmod(h.root, 0o500) // config.json's folder refuses the atomic write
        defer { chmod(h.root, 0o755) }
        let r = await backend.updateSettings(["launchAtStartup": true, "retentionDays": 30])
        XCTAssertEqual(r["success"].boolValue, false)
        XCTAssertFalse(h.loginItems.openAtLogin, "a save that failed must not change the OS login item")
    }

    func testAFailedResetLeavesTheLoginItemAsItWas() async {
        h.loginItems.openAtLogin = false
        let backend = AppBackend(coordinator: h.coordinator)
        chmod(h.root, 0o500)
        defer { chmod(h.root, 0o755) }
        let r = await backend.resetSettings()
        XCTAssertEqual(r["success"].boolValue, false)
        XCTAssertFalse(h.loginItems.openAtLogin, "a reset that failed must not change the OS login item")
    }

    func testEnablingSilenceAutoStopMidRecordingArmsTheWatcher() async {
        h.store.set("silenceAutoStopEnabled", false)
        await h.startRecording(title: "Silence on later")
        XCTAssertNil(h.coordinator.silenceWatcher)
        let backend = AppBackend(coordinator: h.coordinator)
        _ = await backend.updateSettings(["silenceAutoStopEnabled": true])
        XCTAssertNotNil(h.coordinator.silenceWatcher, "turning it on mid-meeting must take effect now")
        _ = await h.coordinator.stopRecording()
    }

    func testAResetThatReEnablesSilenceAutoStopMidRecordingArmsTheWatcher() async {
        h.store.set("silenceAutoStopEnabled", false)
        await h.startRecording(title: "Reset mid-meeting")
        XCTAssertNil(h.coordinator.silenceWatcher)
        let r = await AppBackend(coordinator: h.coordinator).resetSettings()
        XCTAssertEqual(r["success"].boolValue, true)
        XCTAssertNotNil(h.coordinator.silenceWatcher, "the restored default (on) must arm the watcher")
        _ = await h.coordinator.stopRecording()
    }

    // MARK: 14 — a standalone parakeet-mlx is a transcriber

    func testAStandaloneParakeetCountsAsTranscription() async throws {
        h.uvPath.value = nil
        h.parakeetRunnerPath.value = "/opt/homebrew/bin/parakeet-mlx"
        let status = await h.coordinator.checkDependencies(print: { _ in })
        XCTAssertTrue(status.parakeet, "the transcriber runs a standalone parakeet-mlx without uv")
        XCTAssertTrue(status.transcription)
        let checks = await AppBackend(coordinator: h.coordinator).runPreflight()
        let transcription = try XCTUnwrap(checks.arrayValue?.first { $0["name"].stringValue == "Transcription" })
        XCTAssertEqual(transcription["pass"].boolValue, true, "\(transcription)")
    }

    func testNoParakeetRunnerAndNoWhisperIsStillReportedMissing() async {
        h.uvPath.value = nil
        h.parakeetRunnerPath.value = nil
        let status = await h.coordinator.checkDependencies(print: { _ in })
        XCTAssertFalse(status.parakeet)
        XCTAssertFalse(status.transcription)
    }
}
