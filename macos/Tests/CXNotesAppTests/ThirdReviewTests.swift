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

/// Fourth review: a start's "in progress" claim is released by THAT start only.
@MainActor
final class FourthReviewStartTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    /// A failed start shows its setup dialog and only then unwinds. If a second
    /// start began while the dialog was up, the first start's late release used
    /// to end the SECOND start's claim and wake its Stop early: Stop came back
    /// "skipped" and the second recording went live (fourth review, item 2).
    func testAFailedStartsLateReleaseNeverEndsTheNextStartsClaim() async throws {
        h.nextDualStartError = CXNotesError("sox exited 1: no sox")
        let dialog = AsyncGate()
        h.ui.alertGate = dialog
        let first = Task { await h.startRecording(title: "Fails") }
        await until { self.h.ui.alerts.count == 1 }
        h.ui.alertGate = nil
        h.nextDualStartError = nil
        let startGate = AsyncGate()
        h.dualStartGate = startGate
        let second = Task { await h.startRecording(title: "Works") }
        await until { (self.h.recordersMade.last { $0.isDual }?.recorder.startCalls ?? 0) == 1 && self.h.recordersMade.count > 2 }
        let recorder = try XCTUnwrap(h.recordersMade.last { $0.isDual }?.recorder)
        let stopping = Task { await h.coordinator.stopRecording("tray-menu") }
        await drainMainQueue()
        dialog.open()            // the first start unwinds now
        await first.value
        XCTAssertTrue(h.coordinator.isRecorderBusy(), "the second start is still in flight")
        startGate.open()
        await second.value
        let outcome = await stopping.value
        XCTAssertFalse(outcome.skipped, "the Stop belongs to the second recording and must stop it")
        XCTAssertEqual(recorder.stopCalls, 1)
        XCTAssertFalse(recorder.isRecording)
    }
}

/// Fourth review, item 4: part changes inside one recording.
@MainActor
final class FourthReviewPartTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    /// An older part-change callback that arrives after a newer one must not
    /// point the monitor back at the replaced part.
    func testAnOutOfOrderPartChangeNeverRetargetsToAnOlderPart() async throws {
        await h.startRecording(title: "Two restarts")
        let dual = try XCTUnwrap(h.dual)
        let dir = try XCTUnwrap(dual.sessionDir)
        let part2 = join(dir, "system.part2.wav"), part3 = join(dir, "system.part3.wav")
        dual.systemCaptureFile = part3          // the recorder is on part 3…
        dual.onSystemPartChange?(part3)
        dual.onSystemPartChange?(part2)         // …and part 2's callback lands late
        await drainMainQueue()
        XCTAssertEqual(h.coordinator.levelMonitor?.trackPaths["system"], part3)
        _ = await h.coordinator.stopRecording()
    }

    /// The startup check abandoned because the capture restarted onto a new
    /// part must not leave the panel on "probing".
    func testAStartupCheckOverTakenByARestartDoesNotStayProbing() async throws {
        let gate = AsyncGate()
        h.verifyGate = gate
        h.verdicts = [CaptureVerdict(verdict: "alive", confidence: "signature-detected")]
        await h.startRecording(title: "Restarted during the check")
        let dual = try XCTUnwrap(h.dual)
        XCTAssertTrue(FS.writeText(String(repeating: "x", count: 200), to: try XCTUnwrap(dual.systemCaptureFile)))
        await until { gate.arrivals == 1 }
        XCTAssertEqual(h.coordinator.captureVerification?.verdict, "probing")
        let part2 = join(try XCTUnwrap(dual.sessionDir), "system.part2.wav")
        dual.systemCaptureFile = part2
        h.coordinator.retargetSystemTrack(part2)
        gate.open()
        await until { self.h.coordinator.captureVerification?.verdict != "probing" }
        XCTAssertEqual(h.coordinator.captureVerification?.verdict, "inconclusive")
        XCTAssertEqual(h.coordinator.captureVerification?.confidence, "capture-restarted")
        _ = await h.coordinator.stopRecording()
    }
}

/// Fourth review, item 8: the login item's failure paths.
@MainActor
final class FourthReviewLoginItemTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    /// Registration went through but its verification read failed: the save
    /// fails, and the OS must be put back as it was.
    func testARegistrationWhoseVerificationFailsIsRolledBack() async {
        h.loginItems.openAtLogin = false
        h.loginItems.failReadAfterNextWrite = true
        let r = await AppBackend(coordinator: h.coordinator).updateSettings(["launchAtStartup": true])
        XCTAssertEqual(r["success"].boolValue, false)
        XCTAssertFalse(h.loginItems.openAtLogin, "the login item is back as it was")
    }

    /// The disk save failed AND macOS refused the rollback: the error must say
    /// the login item and the settings now disagree.
    func testARefusedRollbackIsReportedNotHidden() async {
        h.loginItems.openAtLogin = false
        h.loginItems.refuseWritesAfterFirst = true
        chmod(h.root, 0o500)
        defer { chmod(h.root, 0o755) }
        let r = await AppBackend(coordinator: h.coordinator).updateSettings(["launchAtStartup": true, "retentionDays": 30])
        XCTAssertEqual(r["success"].boolValue, false)
        XCTAssertTrue(h.loginItems.openAtLogin, "macOS refused the rollback")
        XCTAssertTrue((r["error"].stringValue ?? "").contains("Login Items"), "and the user is told: \(r["error"])")
    }
}

/// Fifth review, item 6: an awaited restart's (older) result must not point
/// the monitor back over a newer part.
@MainActor
final class FifthReviewRestartResultTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    func testAnOlderRestartResultNeverRetargetsOverANewerPart() async throws {
        h.verdicts = [CaptureVerdict(verdict: "alive", confidence: "signature-detected")]
        await h.startRecording(title: "Two restarts")
        let dual = try XCTUnwrap(h.dual)
        XCTAssertTrue(FS.writeText(String(repeating: "x", count: 200), to: try XCTUnwrap(dual.systemCaptureFile)))
        await until { self.h.verifyCalls == 1 && self.h.coordinator.captureVerification?.verdict == "alive" }
        let dir = try XCTUnwrap(dual.sessionDir)
        let part2 = join(dir, "system.part2.wav"), part3 = join(dir, "system.part3.wav")
        h.verdicts = [CaptureVerdict(verdict: "dead")]
        let gate = AsyncGate()
        dual.restartGate = gate
        dual.movesPartOnRestart = false          // a newer restart owns the current part
        dual.restartResult = (true, part2)
        let confirming = Task { await h.coordinator.confirmDeadSystemSignal() }
        await until { dual.restartCalls == 1 }
        dual.systemCaptureFile = part3            // a newer restart already moved on…
        dual.onSystemPartChange?(part3)
        await drainMainQueue()
        gate.open()                               // …then the older result returns
        await confirming.value
        XCTAssertEqual(h.coordinator.levelMonitor?.trackPaths["system"], part3)
        _ = await h.coordinator.stopRecording()
    }
}

/// Fifth review, item 7: an unreadable login-item state is not "disabled".
@MainActor
final class FifthReviewLoginItemTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    /// Registration went through, then neither the verification read nor the
    /// rollback's read could see the state: the error must say so.
    func testUnreadableStateAfterAFailedVerificationIsReported() async {
        h.loginItems.openAtLogin = false
        h.loginItems.failReadsAfterNextWrite = 3
        let r = await AppBackend(coordinator: h.coordinator).updateSettings(["launchAtStartup": true])
        XCTAssertEqual(r["success"].boolValue, false)
        XCTAssertTrue((r["error"].stringValue ?? "").contains("Login Items"), "\(r["error"])")
    }

    /// The state before the save could not be read: a failed save must not
    /// "restore" an enabled item to off.
    func testAnUnreadableOriginalStateIsNeverRolledBackToOff() async {
        h.loginItems.openAtLogin = true
        let backend = AppBackend(coordinator: h.coordinator)
        chmod(h.root, 0o500)
        defer { chmod(h.root, 0o755) }
        h.loginItems.failReads = 1                // the snapshot read fails
        let r = await backend.updateSettings(["retentionDays": 30, "launchAtStartup": true])
        XCTAssertEqual(r["success"].boolValue, false)
        XCTAssertTrue(h.loginItems.openAtLogin, "an item that was on stays on")
        XCTAssertFalse(h.loginItems.writes.contains(false), "never unregistered toward an unknown state")
    }
}

/// Sixth review, item 6: a KNOWN original state is restored even when the
/// reads around the rollback fail transiently.
@MainActor
final class SixthReviewLoginItemTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    func testAKnownOnStateIsRestoredThroughTransientReadErrors() async {
        h.loginItems.openAtLogin = true
        let backend = AppBackend(coordinator: h.coordinator)
        chmod(h.root, 0o500)                       // the save will fail
        defer { chmod(h.root, 0o755) }
        h.loginItems.failReadsAfterNextWrite = 2   // two reads after disabling fail
        let r = await backend.updateSettings(["launchAtStartup": false, "retentionDays": 30])
        XCTAssertEqual(r["success"].boolValue, false)
        XCTAssertTrue(h.loginItems.openAtLogin, "the item that was on is back on (writes \(h.loginItems.writes))")
    }
}
