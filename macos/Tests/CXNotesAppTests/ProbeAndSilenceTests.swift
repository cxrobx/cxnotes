import XCTest
@testable import CXNotesApp
import CXNotesKit
import CXNotesRecording

/// Probe gating (invariant #23), the dead-signal response, the track retarget
/// (#22) and the silence prompt + grace timer (#10).
@MainActor
final class ProbeAndSilenceTests: XCTestCase {
    var h: Harness!
    var fileMs = 0.0
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    /// A recording whose system file has started streaming.
    func startStreaming() async throws {
        await h.startRecording()
        let file = try XCTUnwrap(h.dual?.systemCaptureFile)
        XCTAssertTrue(FS.writeText(String(repeating: "x", count: 200), to: file))
    }

    func testStreamThatNeverStartsIsInconclusiveAndNeverProbes() async throws {
        await h.startRecording()
        await h.coordinator.verifyCaptureAtStart()
        XCTAssertEqual(h.coordinator.captureVerification?.verdict, "inconclusive")
        XCTAssertEqual(h.coordinator.captureVerification?.confidence, "stream-never-started")
        XCTAssertEqual(h.verifyCalls, 0)
        XCTAssertTrue(h.ui.notifications.isEmpty)
    }

    func testAFirstDeadVerdictIsConfirmedBeforeAnyAlarm() async throws {
        try await startStreaming()
        h.verdicts = [CaptureVerdict(verdict: "dead"), CaptureVerdict(verdict: "alive", confidence: "signature-detected")]
        await h.coordinator.verifyCaptureAtStart()
        XCTAssertEqual(h.verifyCalls, 2)
        XCTAssertEqual(h.coordinator.captureVerification?.verdict, "alive")
        XCTAssertFalse(h.coordinator.systemSignalDead)
        XCTAssertTrue(h.ui.notifications.isEmpty, "a disagreeing second probe means healthy")
    }

    func testDeadTwiceAtStartWarnsEverywhereButKeepsRecording() async throws {
        try await startStreaming()
        h.verdicts = [CaptureVerdict(verdict: "dead", reason: "silence"), CaptureVerdict(verdict: "dead", reason: "silence")]
        h.ui.alertResponse = 0 // Keep Recording Anyway
        await h.coordinator.verifyCaptureAtStart()
        await drainMainQueue()
        XCTAssertTrue(h.coordinator.systemSignalDead)
        XCTAssertEqual(h.dual?.silentMarks, 1)
        XCTAssertEqual(h.ui.notifications.last?.title, "System audio is NOT being recorded")
        XCTAssertEqual(h.ui.alerts.last?.buttons, ["Keep Recording Anyway", "Stop Recording"])
        XCTAssertTrue(h.coordinator.isRecordingActive(), "the mic track is still good")
        XCTAssertTrue(h.coordinator.trayTitle(durationMs: 1000).hasPrefix("⚠️ NO SYSTEM AUDIO"))
    }

    func testInconclusiveIsNeverRoundedIntoAVerdict() async throws {
        try await startStreaming()
        h.verdicts = [CaptureVerdict(verdict: "inconclusive", reason: "probe-not-played")]
        await h.coordinator.verifyCaptureAtStart()
        XCTAssertEqual(h.verifyCalls, 1)
        XCTAssertFalse(h.coordinator.systemSignalDead)
        XCTAssertTrue(h.ui.notifications.isEmpty)
    }

    func testAnAliveProbeClearsASuspicion() async throws {
        try await startStreaming()
        h.verdicts = [CaptureVerdict(verdict: "alive")]
        await h.coordinator.confirmDeadSystemSignal()
        XCTAssertFalse(h.coordinator.systemSignalDead)
        XCTAssertEqual(h.dual?.restartCalls, 0)
        XCTAssertTrue(h.ui.notifications.isEmpty)
    }

    func testNoVerdictFallsBackToQuietFirstLoudSecond() async throws {
        try await startStreaming()
        h.verdicts = [nil, nil]
        h.dual?.restartResult = (false, nil)
        await h.coordinator.confirmDeadSystemSignal()
        XCTAssertTrue(h.coordinator.systemSignalDead)
        XCTAssertTrue(h.ui.notifications.isEmpty, "inference has to earn the interruption")
        XCTAssertEqual(h.dual?.restartCalls, 1)
        await h.coordinator.confirmDeadSystemSignal()
        XCTAssertEqual(h.ui.notifications.last?.title, "No system audio")
    }

    func testAProvenDeadVerdictWarnsAtOnceAndRestartsInPlace() async throws {
        try await startStreaming()
        let next = join(h.dual!.sessionDir!, "system.part2.wav")
        h.dual?.restartResult = (true, next)
        h.verdicts = [CaptureVerdict(verdict: "dead")]
        await h.coordinator.confirmDeadSystemSignal()
        XCTAssertEqual(h.ui.notifications.count, 1)
        XCTAssertEqual(h.dual?.restartCalls, 1)
        // The retarget moved the monitor and cleared the latch (invariant #22).
        XCTAssertEqual(h.coordinator.levelMonitor?.trackPaths["system"], next)
        XCTAssertFalse(h.coordinator.systemSignalDead)
    }

    func testRetargetMovesAllThreePiecesOfTrackState() async throws {
        await h.startRecording()
        h.coordinator.trackGrowth["system"] = TrackGrowth(status: .ended, lastSize: 9_000, lastGrowthAt: 0)
        h.coordinator.latestTrackHealth["system"] = .ended
        h.coordinator.systemSignalDead = true
        h.coordinator.retargetSystemTrack("/tmp/system.part2.wav")
        XCTAssertNil(h.coordinator.trackGrowth["system"])
        XCTAssertNil(h.coordinator.latestTrackHealth["system"])
        XCTAssertFalse(h.coordinator.systemSignalDead)
        XCTAssertEqual(h.coordinator.levelMonitor?.trackPaths["system"], "/tmp/system.part2.wav")
    }

    func testProbesAreSerialised() async throws {
        try await startStreaming()
        // A probe already out for THIS recording blocks a second one.
        h.coordinator.probeInFlightGeneration = h.coordinator.recordingGeneration
        let target = try XCTUnwrap(h.coordinator.currentProbeTarget())
        let r = await h.coordinator.probeSystemCapture(target)
        XCTAssertNil(r)
        XCTAssertEqual(h.verifyCalls, 0)
    }

    // MARK: Silence

    func testSilencePromptAutoStopsAfterTheGraceTimer() async throws {
        await h.startRecording()
        h.coordinator.showSilencePrompt()
        XCTAssertTrue(h.ui.silencePromptOpen)
        h.coordinator.showSilencePrompt()
        XCTAssertEqual(h.ui.silenceShows, 1, "never stack prompts")
        h.scheduler.advance(59_000)
        XCTAssertTrue(h.coordinator.isRecordingActive())
        h.scheduler.advance(1_000)
        await drainMainQueue()
        XCTAssertEqual(h.dual?.stopCalls, 1)
        XCTAssertFalse(h.ui.silencePromptOpen)
    }

    func testKeepRecordingCancelsTheGraceTimer() async throws {
        await h.startRecording()
        h.coordinator.showSilencePrompt()
        h.coordinator.silenceKeepRecording()
        h.scheduler.advance(120_000)
        await drainMainQueue()
        XCTAssertEqual(h.dual?.stopCalls, 0)
        XCTAssertTrue(h.coordinator.isRecordingActive())
    }

    func testStopNowStopsOnce() async throws {
        await h.startRecording()
        h.coordinator.showSilencePrompt()
        await h.coordinator.silenceStopNow()
        h.scheduler.advance(120_000)
        await drainMainQueue()
        XCTAssertEqual(h.dual?.stopCalls, 1)
    }

    /// Poll the coordinator as the level monitor does, over files that grow the
    /// way the real ones do (the mic in 8192-byte blocks).
    func poll(seconds: Double, mic: Double = 0, system: Double = 0) async throws {
        let sys = try XCTUnwrap(h.dual?.systemCaptureFile), micFile = try XCTUnwrap(h.dual?.micFile)
        for path in [sys, micFile] where !FS.exists(path) { FileManager.default.createFile(atPath: path, contents: Data(count: 44)) }
        func resize(_ path: String, _ size: Int) { truncate(path, off_t(size)) }
        for _ in 0..<Int(seconds * 1000 / 150) {
            h.scheduler.advance(150)
            fileMs += 150
            resize(sys, 44 + Int(32 * fileMs))
            resize(micFile, 44 + Int(32 * fileMs) / 8192 * 8192)
            h.coordinator.handleLevels(["system": system, "mic": mic], ["system": 5, "mic": 5])
            await Task.yield(); await Task.yield()
        }
        await drainMainQueue()
    }

    func testAnAbandonedRecordingStopsByItself() async throws {
        await h.startRecording()
        try await poll(seconds: 295)
        XCTAssertFalse(h.ui.silencePromptOpen)
        try await poll(seconds: 10)
        XCTAssertEqual(h.ui.silenceReason, .silence(minutes: 5))
        XCTAssertTrue(h.coordinator.trayTitle(durationMs: 1).hasPrefix("🔇 Stopping in "))
        try await poll(seconds: 60)
        XCTAssertEqual(h.dual?.stopCalls, 1)
        XCTAssertEqual(h.ui.notifications.last?.title, "Recording stopped and saved")
        XCTAssertEqual(h.coordinator.trayTitle(durationMs: nil), "")
    }

    func testTypingAfterTheMeetingDoesNotKeepItGoing() async throws {
        h.speech.value = 0.01
        await h.startRecording()
        try await poll(seconds: 315, mic: 0.5)
        XCTAssertTrue(h.ui.silencePromptOpen)
        try await poll(seconds: 60, mic: 0.5)
        XCTAssertEqual(h.dual?.stopCalls, 1)
    }

    func testEitherSideSpeakingKeepsItGoing() async throws {
        h.speech.value = 0.99
        await h.startRecording()
        try await poll(seconds: 400, system: 0.5)
        XCTAssertEqual(h.ui.silenceShows, 0)
    }

    func testSpeakingAgainCancelsTheSilencePrompt() async throws {
        h.speech.value = 0.99
        await h.startRecording()
        try await poll(seconds: 305)
        XCTAssertTrue(h.ui.silencePromptOpen)
        try await poll(seconds: 12, mic: 0.5)
        XCTAssertFalse(h.ui.silencePromptOpen)
        try await poll(seconds: 90)
        XCTAssertEqual(h.dual?.stopCalls, 0)
    }

    func testAThreeHourRecordingIsAskedAboutEvenWhileSomeoneSpeaks() async throws {
        h.speech.value = 0.99
        await h.startRecording()
        h.dual?.duration = 3 * 3_600_000 - 1
        try await poll(seconds: 10, system: 0.5)
        XCTAssertEqual(h.ui.silenceShows, 0)
        h.dual?.duration = 3 * 3_600_000
        try await poll(seconds: 30, system: 0.5)
        XCTAssertEqual(h.ui.silenceReason, .longRecording(hours: 3))
        XCTAssertTrue(h.ui.silencePromptOpen, "speech does not answer this one")
        try await poll(seconds: 40, system: 0.5)
        XCTAssertEqual(h.dual?.stopCalls, 1)
    }

    func testKeepingALongRecordingAsksAgainThreeHoursLater() async throws {
        h.speech.value = 0.99
        await h.startRecording()
        h.dual?.duration = 3 * 3_600_000
        try await poll(seconds: 1, system: 0.5)
        h.coordinator.silenceKeepRecording()
        h.dual?.duration = 6 * 3_600_000 - 1
        try await poll(seconds: 90, system: 0.5)
        XCTAssertEqual(h.ui.silenceShows, 1)
        XCTAssertEqual(h.dual?.stopCalls, 0)
        h.dual?.duration = 6 * 3_600_000
        try await poll(seconds: 1, system: 0.5)
        XCTAssertEqual(h.ui.silenceReason, .longRecording(hours: 6))
    }

    func testTheSwitchTurnsTheBackstopOffToo() async throws {
        h.store.set("silenceAutoStopEnabled", false)
        await h.startRecording()
        h.dual?.duration = 4 * 3_600_000
        try await poll(seconds: 400)
        XCTAssertEqual(h.ui.silenceShows, 0)
    }

    func testDisablingSilenceMidRecordingTearsTheWatcherDown() async throws {
        await h.startRecording()
        XCTAssertNotNil(h.coordinator.silenceWatcher)
        h.coordinator.applySettingsSideEffects(["silenceAutoStopEnabled": false])
        XCTAssertNil(h.coordinator.silenceWatcher)
    }

    func testAStalledTrackIsVisibleWhileItHappens() async throws {
        await h.startRecording()
        h.coordinator.handleLevels(["system": 0.5, "mic": 0.2], ["system": 100, "mic": 50])
        // Neither file exists, so both read as not growing: unknown, not live.
        XCTAssertEqual(h.coordinator.latestTrackHealth["system"], .unknown)
        XCTAssertEqual(h.coordinator.trayTitle(durationMs: 61_000), "⏺ 1:01 ▄▂")
    }
}
