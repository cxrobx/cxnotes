import XCTest
@testable import CXNotesApp
import CXNotesKit
@testable import CXNotesRecording

/// Regressions from the adversarial review of the native port: windows the
/// awaited Swift paths opened that main.js's synchronous ones did not have.
@MainActor
final class CoordinatorRaceTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    // MARK: #3 — a start in flight is a recording (invariant #11)

    func testASettingsSaveDuringTheAwaitedStartDoesNotRebuildTheRecorders() async {
        let gate = AsyncGate()
        h.dualStartGate = gate
        let starting = Task { await h.startRecording() }
        await until { self.h.dual?.startCalls == 1 }
        let original = h.dual!
        let made = h.recordersMade.count
        XCTAssertTrue(h.coordinator.isRecordingActive(), "a start in flight counts as active")
        h.coordinator.applySettingsSideEffects(["systemLabel": "Them"])
        XCTAssertEqual(h.recordersMade.count, made, "no initRecorder() under a starting capture")
        gate.open()
        await starting.value
        XCTAssertTrue(original.isRecording)
        _ = await h.coordinator.stopRecording()
        XCTAssertEqual(original.stopCalls, 1, "Stop reaches the recorder that started")
        XCTAssertFalse(original.isRecording)
    }

    func testASecondStartDuringTheAwaitedStartIsRefused() async {
        let gate = AsyncGate()
        h.dualStartGate = gate
        let first = Task { await h.startRecording(title: "First") }
        await until { self.h.dual?.startCalls == 1 }
        let made = h.recordersMade.count
        let second = Task { await h.startRecording(title: "Second") }
        await drainMainQueue()
        gate.open()
        await first.value
        await second.value
        XCTAssertEqual(h.recordersMade.count, made, "the second start never rebuilt the recorders")
        XCTAssertEqual(h.recordersMade.filter(\.isDual).map(\.recorder.startCalls).reduce(0, +), 1)
    }

    // MARK: #9 — a verdict from one recording never acts on the next

    func testAProbeVerdictFromThePreviousRecordingIsIgnored() async throws {
        h.verdicts = [CaptureVerdict(verdict: "alive", confidence: "signature-detected")]
        await h.startRecording(title: "Earlier")
        let earlier = try XCTUnwrap(h.dual)
        XCTAssertTrue(FS.writeText(String(repeating: "x", count: 200), to: try XCTUnwrap(earlier.systemCaptureFile)))
        // Let the start-time probe finish first, so the one held open below is
        // the dead-signal confirmation's.
        await until { self.h.verifyCalls == 1 && !self.h.coordinator.probeInFlight }
        let gate = AsyncGate()
        h.verifyGate = gate
        h.verdicts = [CaptureVerdict(verdict: "dead")]
        let confirming = Task { await h.coordinator.confirmDeadSystemSignal() }
        await until { gate.arrivals == 1 }
        _ = await h.coordinator.stopRecording()
        await h.startRecording(title: "Later")
        let current = try XCTUnwrap(h.dual)
        gate.open()
        await confirming.value
        XCTAssertFalse(earlier === current)
        XCTAssertEqual(current.silentMarks, 0, "the new meeting is not marked silent")
        XCTAssertEqual(current.restartCalls, 0, "nor is its healthy capture restarted")
        XCTAssertFalse(h.coordinator.systemSignalDead)
        XCTAssertFalse(h.ui.notifications.contains { $0.title == "No system audio" })
    }

    func testAStartupHangFromThePreviousRecordingNeverStopsTheNextOne() async throws {
        await h.startRecording(title: "Earlier")
        let earlier = try XCTUnwrap(h.dual)
        _ = await h.coordinator.stopRecording()
        await h.startRecording(title: "Later")
        let current = try XCTUnwrap(h.dual)
        XCTAssertFalse(earlier === current)
        // The earlier recorder's evidence collection finishes late.
        earlier.onAudioSystemHang?(AudioHang())
        await drainMainQueue()
        XCTAssertTrue(current.isRecording, "gotcha #26's stop belongs to the recording that hung")
        XCTAssertEqual(current.stopCalls, 0)
    }
}
