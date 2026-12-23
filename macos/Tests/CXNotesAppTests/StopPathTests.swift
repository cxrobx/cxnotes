import XCTest
@testable import CXNotesApp
import CXNotesKit
import CXNotesFiling

/// The one idempotent stop path (invariant #9) and the start path around it.
@MainActor
final class StopPathTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    func testNothingRecordingIsSkippedAndClosesAnOrphanedSilencePrompt() async {
        h.ui.silencePromptOpen = true
        let r = await h.coordinator.stopRecording("tray-menu")
        XCTAssertEqual(r, StopOutcome.skippedResult)
        XCTAssertFalse(h.ui.silencePromptOpen)
    }

    func testDualStartWritesSkeletonAndStopReturnsDualShape() async throws {
        await h.startRecording(title: "Atlas kickoff")
        let dual = try XCTUnwrap(h.dual)
        XCTAssertTrue(h.coordinator.isRecordingActive())
        XCTAssertTrue(h.ui.hotKeyRegistered, "the marker shortcut is held only while recording")
        // Invariant #13: the skeleton is a sibling file of the session.
        XCTAssertTrue(FS.exists(join(dual.sessionDir!, "meeting-skeleton.md")))
        // Only the flat subset reaches the store (invariant #2).
        XCTAssertEqual(h.store.get("meetingContext")["title"].stringValue, "Atlas kickoff")
        XCTAssertNil(h.store.get("meetingContext")["attendees"].arrayValue)

        let r = await h.coordinator.stopRecording("tray-menu")
        XCTAssertTrue(r.success)
        XCTAssertEqual(r.mode, "dual")
        XCTAssertEqual(r.sessionDir, dual.sessionDir)
        XCTAssertEqual(dual.stopCalls, 1)
        XCTAssertFalse(h.ui.hotKeyRegistered)
        XCTAssertFalse(h.coordinator.isRecordingActive())
    }

    func testConcurrentStopsCallTheRecorderOnce() async throws {
        await h.startRecording()
        let dual = try XCTUnwrap(h.dual)
        dual.stopDelayNs = 50_000_000
        // "User clicks Stop just as the grace timer fires".
        async let a = h.coordinator.stopRecording("tray-menu")
        async let b = h.coordinator.stopRecording("silence-auto-stop")
        let results = await [a, b]
        XCTAssertEqual(dual.stopCalls, 1)
        XCTAssertEqual(results.filter(\.success).count, 1)
        XCTAssertEqual(results.filter(\.skipped).count, 1)
    }

    func testStopIsSeenAsStoppedImmediatelySoDetectionResumes() async throws {
        await h.startRecording()
        let dual = try XCTUnwrap(h.dual)
        dual.stopDelayNs = 50_000_000
        var sawActiveDuringStop: Bool?
        _ = h.coordinator.backendSubscribe { channel, payload in
            if channel == "recording:update", payload["state"].stringValue == "stopped" {
                sawActiveDuringStop = self.h.coordinator.isRecordingActive()
            }
        }
        _ = await h.coordinator.stopRecording("menubar-panel")
        // The JS recorders flipped isRecording synchronously, which the resume
        // calls relied on; the coordinator reproduces that flip.
        XCTAssertEqual(sawActiveDuringStop, false)
    }

    func testSystemOnlyModeHasNoSkeletonAndReturnsSystemShape() async throws {
        h.store.set("recordingMode", "system")
        await h.startRecording()
        XCTAssertNil(h.dual)
        let single = try XCTUnwrap(h.single)
        XCTAssertTrue(single.isRecording)
        let r = await h.coordinator.stopRecording("tray-menu")
        XCTAssertEqual(r.mode, "system")
        XCTAssertEqual(r.filepath, single.systemCaptureFile)
    }

    func testAFailedStartNotifiesAndLeavesNothingRecording() async {
        h.nextDualStartError = CXNotesError("Screen Recording permission is required\nmore detail")
        await h.startRecording()
        XCTAssertFalse(h.coordinator.isRecordingActive())
        XCTAssertEqual(h.ui.notifications.last?.title, "Cannot Start Recording")
        XCTAssertEqual(h.ui.notifications.last?.body, "Screen Recording permission is required")
        XCTAssertTrue(h.ui.notifications.last?.isError ?? false)
    }

    func testAMissingSoxOffersSetup() async {
        h.nextDualStartError = CXNotesError("sox not found. brew install sox")
        h.ui.alertResponse = 2 // Cancel
        await h.startRecording()
        XCTAssertEqual(h.ui.alerts.last?.message, "sox is missing")
    }

    func testAHangAbortedStartIsNotAutoProcessed() async throws {
        h.store.set("autoProcess", true)
        await h.startRecording()
        let r = await h.coordinator.stopRecording("audio-system-hang")
        XCTAssertTrue(r.success)
        await drainMainQueue()
        // processSession would have broadcast progress for the session.
        XCTAssertTrue(h.coordinator.processingState.isNull)
    }

    func testAudioHangStopsThroughTheOneStopPathAndOffersARestart() async throws {
        await h.startRecording()
        h.ui.alertResponse = 1 // Not Now
        await h.coordinator.handleAudioSystemHang(AudioHang())
        XCTAssertFalse(h.coordinator.isRecordingActive())
        XCTAssertEqual(h.dual?.stopCalls, 1)
        XCTAssertEqual(h.ui.alerts.last?.buttons, ["Restart Audio System", "Not Now"])
    }

    func testMarkersPersistToDiskTheMomentTheyAreDropped() async throws {
        XCTAssertEqual(h.coordinator.dropMarker("too early").reason, "not-recording")
        await h.startRecording()
        let r = h.coordinator.dropMarker("Decision on pricing")
        XCTAssertTrue(r.ok)
        let dir = try XCTUnwrap(h.dual?.sessionDir)
        XCTAssertEqual(Markers.read(dir).map(\.label), ["Decision on pricing"])
        _ = await h.coordinator.stopRecording()
        await h.startRecording()
        XCTAssertTrue(h.coordinator.activeMarkers.isEmpty, "markers never bleed into the next recording")
    }

    func testSettingsSaveMidRecordingDoesNotReinitialiseTheRecorder() async {
        await h.startRecording()
        let made = h.recordersMade.count
        let live = h.dual!
        // Saved for real, as settings:update does — the stored mode now says
        // "system" while the dual recorder is the one recording.
        h.store.set("recordingMode", "system")
        h.coordinator.applySettingsSideEffects(["recordingMode": "system"])
        XCTAssertEqual(h.recordersMade.count, made, "invariant #11")
        XCTAssertTrue(live.isRecording)
        let r = await h.coordinator.stopRecording()
        // Stop targets the recorder that is RECORDING, not the stored mode.
        XCTAssertEqual(live.stopCalls, 1)
        XCTAssertFalse(live.isRecording, "the dual capture must not run on")
        XCTAssertEqual(r.mode, "dual")
        XCTAssertEqual(h.single?.stopCalls, 0, "the idle recorder is never 'stopped'")
        h.store.set("recordingMode", "dual")
        h.coordinator.applySettingsSideEffects(["recordingMode": "dual"])
        XCTAssertGreaterThan(h.recordersMade.count, made)
    }
}

extension Coordinator {
    /// Test hook mirroring `AppBackend.subscribe`.
    func backendSubscribe(_ handler: @escaping (String, JSONValue) -> Void) -> UUID {
        let id = UUID()
        eventHandlers[id] = handler
        return id
    }
}
