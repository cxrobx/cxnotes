import XCTest
import CXNotesKit
@testable import CXNotesRecording

/// Port of services/slideCapture.test.js. Binary-path resolution has no
/// equivalent: the capture runs in-process behind `CaptureHelpers`.
final class SlideCaptureTests: XCTestCase {
    func sessionWith(csv: String? = "offset_ms,file,width,height,mode,source\n") -> (SlideCaptureSession, FakeCaptureHelpers) {
        let h = FakeCaptureHelpers()
        return (SlideCaptureSession(helpers: h, clock: ManualClock(), readFile: { _ in csv }), h)
    }

    func testBuildSlideArgs() {
        XCTAssertEqual(SlideCapture.buildSlideArgs("/s/slides"), ["/s/slides"])
        XCTAssertEqual(SlideCapture.buildSlideArgs("/s/slides", options: SlideOptions(sourceBundle: "us.zoom.xos", startEpochMs: 1700, stabilityMs: 2000)),
                       ["/s/slides", "--source-bundle", "us.zoom.xos", "--start-epoch-ms", "1700", "--stability-ms", "2000"])
    }

    func testParseSlideEvent() {
        XCTAssertEqual(SlideCapture.parseSlideEvent(#"{"event":"resolved","mode":"meeting-window"}"#), ["event": "resolved", "mode": "meeting-window"])
        XCTAssertNil(SlideCapture.parseSlideEvent("STATUS: capturing"))
        XCTAssertNil(SlideCapture.parseSlideEvent(#"{"nope":1}"#))
        XCTAssertNil(SlideCapture.parseSlideEvent("{broken"))
        XCTAssertNil(SlideCapture.parseSlideEvent(""))
    }

    func testParseSlidesCsv() {
        let rows = SlideCapture.parseSlidesCsv([
            "offset_ms,file,width,height,mode,source",
            "683,slide-000-00000683.jpg,586,476,meeting-window,\"Zoom Meeting\"",
            "9210,slide-001-00009210.jpg,1440,900,shared-window,\"Keynote\"",
        ].joined(separator: "\n"))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0], SlideRow(offsetMs: 683, file: "slide-000-00000683.jpg", width: 586, height: 476, mode: "meeting-window", source: "Zoom Meeting"))
        XCTAssertEqual(rows[1].mode, "shared-window")
        XCTAssertEqual(SlideCapture.parseSlidesCsv("offset_ms,file,width,height,mode,source\n683,a.jpg,1,1,m,\"s\"\n12,par").count, 1)
    }

    func testResolveAudioSourceBundle() {
        XCTAssertEqual(SlideCapture.resolveAudioSourceBundle(detected: "zoom").sourceBundle, "us.zoom.xos")
        XCTAssertEqual(SlideCapture.resolveAudioSourceBundle(detected: "facetime").sourceBundle, "com.apple.FaceTime")
        let a = ["pid 411(Music): [0x01] Active PreventUserIdleSystemSleep",
                 "pid 902(zen): [0x0f] Active PreventUserIdleSystemSleep named: \"audio-capture\""].joined(separator: "\n")
        XCTAssertEqual(SlideCapture.resolveAudioSourceBundle(assertions: a).sourceBundle, "app.zen-browser.zen")
        XCTAssertNil(SlideCapture.resolveAudioSourceBundle(assertions: "pid 902(Google Chrome Helper): [0x0f] Active PreventUserIdleDisplaySleep").sourceBundle)
        let none = SlideCapture.resolveAudioSourceBundle()
        XCTAssertNil(none.sourceBundle); XCTAssertTrue(none.why.contains("no audio source"))
    }

    func testMissingHelperIsUnavailable() {
        let (s, h) = sessionWith(); h.available = []
        let r = s.start("/session")
        XCTAssertFalse(r.started); XCTAssertEqual(r.status, "unavailable")
        XCTAssertTrue(h.started.isEmpty)
    }

    func testStartFailureWarns() {
        let (s, h) = sessionWith(); h.startError = CXNotesError("EACCES")
        var warnings: [String] = []
        let r = s.start("/session", warningCallback: { warnings.append($0) })
        XCTAssertFalse(r.started); XCTAssertEqual(r.status, "error"); XCTAssertEqual(warnings.count, 1)
    }

    func testEventsMoveStatus() {
        let (s, h) = sessionWith()
        XCTAssertEqual(s.start("/session").status, "waiting")
        XCTAssertEqual(h.started[0].kind, .slides)
        XCTAssertEqual(h.started[0].arguments, ["/session/slides"])
        h.started[0].stdout(#"{"event":"unresolved","detail":"no meeting window"}"#)
        XCTAssertEqual(s.status, "waiting"); XCTAssertTrue(s.reason!.contains("no meeting window"))
        h.started[0].stdout(#"{"event":"resolved","mode":"meeting-window","detail":"Zoom"}"#)
        XCTAssertEqual(s.status, "capturing"); XCTAssertNil(s.reason)
    }

    func testLostSourceReturnsToWaiting() {
        let (s, h) = sessionWith(); s.start("/session")
        h.started[0].stdout(#"{"event":"resolved","mode":"meeting-window"}"#)
        h.started[0].stdout(#"{"event":"source-lost","detail":"window navigated away"}"#)
        XCTAssertEqual(s.status, "waiting"); XCTAssertTrue(s.reason!.contains("navigated away"))
    }

    func testExitCodes() {
        let (s, h) = sessionWith(); s.start("/session")
        h.started[0].exit(SlideCapture.exitUnresolved)
        XCTAssertEqual(s.status, "unresolved")
        let (s2, h2) = sessionWith(); s2.start("/session")
        h2.started[0].exit(1)
        XCTAssertEqual(s2.status, "error")
    }

    func testStopSignalsAndReports() async {
        let csv = ["offset_ms,file,width,height,mode,source",
                   "683,slide-000.jpg,1440,900,meeting-window,\"Zoom Meeting\"",
                   "40210,slide-001.jpg,1440,900,shared-window,\"Keynote\""].joined(separator: "\n")
        let (s, h) = sessionWith(csv: csv); s.start("/session")
        h.started[0].exitOnTerminate = nil
        h.started[0].stdout(#"{"event":"resolved","mode":"meeting-window"}"#)
        let sum = await s.stop(flushTimeout: 0.05)
        // It ignored SIGTERM past the flush deadline, so it is reaped and the
        // summary says why (third review, item 11).
        XCTAssertEqual(h.started[0].signals, ["SIGTERM", "SIGKILL"])
        XCTAssertEqual(sum.reason, "flush-timeout")
        XCTAssertEqual(sum.keyframes, 2); XCTAssertEqual(sum.slides[1].mode, "shared-window")
        XCTAssertEqual(sum.directory, "/session/slides"); XCTAssertEqual(sum.events.count, 1)
    }

    func testStopSafeWhenNothingStarted() async {
        let (s, h) = sessionWith(); h.available = []
        let sum = await s.stop()
        XCTAssertEqual(sum.keyframes, 0); XCTAssertNil(sum.directory)
    }

    /// The final slide is appended by the capture's own stop; the summary
    /// must be read AFTER that, not straight after the signal.
    func testStopWaitsForTheFinalSlideBeforeReporting() async {
        let csv = SlideCSVBox("offset_ms,file,width,height,mode,source\n683,slide-000.jpg,1440,900,meeting-window,\"Zoom\"")
        let h = FakeCaptureHelpers()
        let s = SlideCaptureSession(helpers: h, clock: ManualClock(), readFile: { _ in csv.text })
        s.start("/session")
        h.started[0].exitOnTerminate = nil
        h.started[0].onTerminate = { [h] in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                csv.text += "\n9000,slide-001.jpg,1440,900,meeting-window,\"Zoom\""
                h.started[0].exit(0)
            }
        }
        let sum = await s.stop(flushTimeout: 2)
        XCTAssertEqual(sum.keyframes, 2, "the slide settled during stop is in the manifest")
    }

    func testUnreadableCsvIsZero() {
        let (s, _) = sessionWith(csv: nil); s.start("/session")
        XCTAssertEqual(s.summary().keyframes, 0)
    }
}


final class SlideCSVBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _text: String
    init(_ text: String) { _text = text }
    var text: String {
        get { lock.lock(); defer { lock.unlock() }; return _text }
        set { lock.lock(); _text = newValue; lock.unlock() }
    }
}
