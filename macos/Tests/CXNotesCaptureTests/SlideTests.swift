import Foundation
import XCTest
import CoreGraphics
@testable import CXNotesCapture
import CXNotesKit

final class SlideArgumentTests: XCTestCase {
    func testCheckFirst() {
        XCTAssertEqual(SlideHelper.parse(["--check"]).command, .check)
    }

    func testUsageWhenNoDirectoryAndNoListingMode() {
        XCTAssertEqual(SlideHelper.parse([]).exitCode, 1)
        let flagOnly = SlideHelper.parse(["--fps", "2"])
        XCTAssertEqual(flagOnly.exitCode, 1)
        XCTAssertEqual(flagOnly.stderr, [SlideHelper.usage])
    }

    func testCaptureSettingsAndResolverHints() {
        let p = SlideHelper.parse(["/s", "--source-pid", "42", "--source-bundle", "us.zoom.xos", "--fps", "3",
                                   "--max-width", "1280", "--stability-ms", "1500", "--speaker-sample-ms", "0",
                                   "--change-threshold", "9", "--start-epoch-ms", "1700000000000.5", "--window-title", "Deck"])
        var settings = SlideCaptureSettings(outputDirectory: "/s")
        settings.fps = 3
        settings.maxWidth = 1280
        settings.stabilityMs = 1500
        settings.speakerSampleMs = 0
        settings.changeThreshold = 9
        settings.startEpochMs = 1_700_000_000_000.5
        XCTAssertEqual(p.command, .capture(settings, SlideResolverConfig(sourcePID: 42, sourceBundle: "us.zoom.xos", windowTitle: "Deck")))
        XCTAssertEqual(p.stderr, [])
    }

    func testBadValueExitsOneAfterEarlierWarnings() {
        let p = SlideHelper.parse(["/s", "--wat", "--fps", "many"])
        XCTAssertEqual(p.exitCode, 1)
        XCTAssertEqual(p.stderr, ["WARNING: Unknown argument: --wat", "ERROR: Invalid --fps"])
        XCTAssertEqual(SlideHelper.parse(["/s", "--source-pid", "abc"]).stderr, ["ERROR: Invalid --source-pid"])
        XCTAssertEqual(SlideHelper.parse(["/s", "--window-title"]).stderr, ["ERROR: Invalid --window-title"])
    }

    func testListingModes() {
        XCTAssertEqual(SlideHelper.parse(["--list-windows"]).command, .listWindows)
        XCTAssertEqual(SlideHelper.parse(["--ocr", "/slides"]).command, .ocr(directory: "/slides"))
        let missing = SlideHelper.parse(["--ocr"])
        XCTAssertEqual(missing.exitCode, 1)
        XCTAssertEqual(missing.stderr, ["ERROR: --ocr needs a slides directory"])
        XCTAssertEqual(SlideHelper.parse(["--probe", "--source-pid", "7"]).command,
                       .probe(SlideResolverConfig(sourcePID: 7)))
        // --list-windows outranks --ocr, as the binary checked it first.
        XCTAssertEqual(SlideHelper.parse(["--ocr", "/s", "--list-windows"]).command, .listWindows)
    }

    func testOCRMissingCSVIsExitOne() async {
        let dir = tempDir()
        let r = await helpers(.test()).run(.slides, arguments: ["--ocr", dir], timeout: 5)
        XCTAssertEqual(r.exitCode, 1)
        XCTAssertEqual(r.stderr, "ERROR: no slides.csv in \(dir)\n")
    }

    func testOCRPayloadShape() throws {
        let dir = tempDir()
        try "offset_ms,file,width,height,mode,source\n1200,slide-000-00001200.jpg,1440,810,meeting-window,\"Deck\"\nbad,row\n"
            .write(toFile: (dir as NSString).appendingPathComponent("slides.csv"), atomically: true, encoding: .utf8)
        let io = CapturedIO()
        let handle = InProcessHelperHandle(kind: .slides, io: io.io)
        SlideHelper.runOCR(handle, directory: dir) { _ in ["Quarterly plan", "Next steps"] }
        XCTAssertEqual(io.exitCode, 0)
        XCTAssertEqual(io.stdout, [#"{"slides":[{"file":"slide-000-00001200.jpg","lines":["Quarterly plan","Next steps"],"offsetMs":1200,"text":"Quarterly plan\nNext steps"}]}"#])
    }

    func testOCRSkipsUnreadableImages() async throws {
        let dir = tempDir()
        try "offset_ms,file,width,height,mode,source\n5,missing.jpg,1,1,x,\"\"\n"
            .write(toFile: (dir as NSString).appendingPathComponent("slides.csv"), atomically: true, encoding: .utf8)
        let r = await helpers(.test()).run(.slides, arguments: ["--ocr", dir], timeout: 10)
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertEqual(r.stdout, "{\"slides\":[]}\n")
    }

    func testCheckUsesTheHook() async {
        let ok = await helpers(.test()).run(.slides, arguments: ["--check"], timeout: 5)
        XCTAssertEqual(ok.exitCode, 0)
        XCTAssertEqual(ok.stderr, "STATUS: ScreenCaptureKit available and permitted\n")
        let denied = await helpers(.test(slideCheck: { throw ResolutionFailure(reason: "Screen Recording permission denied") }))
            .run(.slides, arguments: ["--check"], timeout: 5)
        XCTAssertEqual(denied.exitCode, 2)
        XCTAssertEqual(denied.stderr, "ERROR: Screen Recording permission denied\n")
    }

    func testUnwritableOutputDirectoryIsExitOne() async {
        let r = await helpers(.test()).run(.slides, arguments: ["/dev/null/slides"], timeout: 5)
        XCTAssertEqual(r.exitCode, 1)
        XCTAssertTrue(r.stderr.hasPrefix("ERROR: "))
    }

    func testProbeLineShape() throws {
        let resolution = Resolution(window: window(9, "Zoom Meeting", owner: zoom), mode: "meeting-window", detail: "d")
        let parsed = try JSONSerialization.jsonObject(with: Data(SlideHelper.probeLine(resolution).utf8)) as? [String: String]
        XCTAssertEqual(parsed, ["event": "probe", "resolved": "true", "mode": "meeting-window",
                                "title": "Zoom Meeting", "detail": "d", "windowId": "9"])
    }

    func testCaptureSizeIsEvenCappedAndAspectTrue() {
        XCTAssertTrue(SlideCapture.captureSize(windowFrame: CGRect(x: 0, y: 0, width: 2001, height: 1001), maxWidth: 1440) == (1440, 720))
        XCTAssertTrue(SlideCapture.captureSize(windowFrame: CGRect(x: 0, y: 0, width: 801, height: 601), maxWidth: 1440) == (800, 600))
        // Never under 240 high.
        XCTAssertTrue(SlideCapture.captureSize(windowFrame: CGRect(x: 0, y: 0, width: 1000, height: 100), maxWidth: 1440) == (1000, 240))
        XCTAssertTrue(SlideCapture.captureSize(windowFrame: .zero, maxWidth: 1440) == (1440, 810))
    }
}

// MARK: - Resolver (invariant #24)

let zoom = ShareableApplication(processID: 100, bundleIdentifier: "us.zoom.xos", applicationName: "zoom.us")
let chrome = ShareableApplication(processID: 200, bundleIdentifier: "com.google.Chrome", applicationName: "Google Chrome")
let keynote = ShareableApplication(processID: 300, bundleIdentifier: "com.apple.iWork.Keynote", applicationName: "Keynote")
let mail = ShareableApplication(processID: 400, bundleIdentifier: "com.apple.mail", applicationName: "Mail")
let teams = ShareableApplication(processID: 500, bundleIdentifier: "com.microsoft.teams2", applicationName: "Microsoft Teams")
let cxnotes = ShareableApplication(processID: 600, bundleIdentifier: "com.christopherrobinson.cxnotes", applicationName: "CXNotes")

func window(_ id: CGWindowID, _ title: String?, owner: ShareableApplication?, onScreen: Bool = true,
            w: CGFloat = 1200, h: CGFloat = 800) -> ShareableWindow {
    ShareableWindow(windowID: id, title: title, isOnScreen: onScreen, frame: CGRect(x: 0, y: 0, width: w, height: h),
                    owningApplication: owner)
}

final class SourceResolverTests: XCTestCase {
    private func resolve(_ resolver: SourceResolver, _ windows: [ShareableWindow], apps: [ShareableApplication],
                         locked: CGWindowID? = nil, front: pid_t? = nil) -> Result<(Resolution, CGWindowID?), ResolutionFailure> {
        do {
            let r = try resolver.resolve(content: ShareableSnapshot(windows: windows, applications: apps),
                                         lockedShareWindowID: locked, frontmostPID: front)
            return .success((r.resolution, r.shareWindowID))
        } catch let failure as ResolutionFailure {
            return .failure(failure)
        } catch {
            return .failure(ResolutionFailure(reason: "unexpected \(error)"))
        }
    }

    func testNativeMeetingAppCapturesItsLargestOnScreenWindow() throws {
        let r = try resolve(SourceResolver(sourcePID: nil, sourceBundleID: nil),
                            [window(1, "Contacts", owner: zoom, w: 400, h: 300), window(2, "Zoom Meeting", owner: zoom),
                             window(3, "Inbox", owner: mail, w: 3000, h: 2000)],
                            apps: [zoom, mail]).get()
        XCTAssertEqual(r.0.windowID, 2)
        XCTAssertEqual(r.0.mode, "meeting-window")
        XCTAssertEqual(r.0.detail, "zoom.us window \"Zoom Meeting\"")
        XCTAssertNil(r.1)
    }

    func testTwoNativeMeetingAppsWithoutAHintRefuses() {
        guard case .failure(let f) = resolve(SourceResolver(sourcePID: nil, sourceBundleID: nil),
                                             [window(1, "Zoom Meeting", owner: zoom), window(2, "Teams", owner: teams)],
                                             apps: [zoom, teams]) else { return XCTFail("should refuse") }
        XCTAssertEqual(f.reason, "no running application matched the meeting audio source")
    }

    func testABrowserIsNeverCapturedWithoutAMeetingTitle() {
        guard case .failure(let f) = resolve(SourceResolver(sourcePID: 200, sourceBundleID: nil),
                                             [window(1, "Bank — statements", owner: chrome)], apps: [chrome]) else {
            return XCTFail("should refuse")
        }
        XCTAssertTrue(f.reason.hasPrefix("Google Chrome holds the meeting audio but no window title identifies a meeting"))
    }

    func testABrowserMeetingWindowIsCaptured() throws {
        let r = try resolve(SourceResolver(sourcePID: nil, sourceBundleID: "com.google.Chrome"),
                            [window(1, "Inbox", owner: chrome), window(2, "Meet – abc-defg-hij", owner: chrome)],
                            apps: [chrome]).get()
        XCTAssertEqual(r.0.windowID, 2)
        XCTAssertEqual(r.0.detail, "browser window \"Meet – abc-defg-hij\" matched a meeting title")
    }

    func testTwoBrowserMeetingWindowsRefuses() {
        guard case .failure(let f) = resolve(SourceResolver(sourcePID: 200, sourceBundleID: nil),
                                             [window(1, "Google Meet A", owner: chrome), window(2, "Google Meet B", owner: chrome)],
                                             apps: [chrome]) else { return XCTFail("should refuse") }
        XCTAssertEqual(f.reason, "2 windows in Google Chrome look like meetings; refusing to guess which one is this meeting")
    }

    func testAppWithNoMeetingWindowCapturesNothing() {
        guard case .failure(let f) = resolve(SourceResolver(sourcePID: 100, sourceBundleID: nil),
                                             [window(1, "Contacts", owner: zoom, w: 300, h: 200)], apps: [zoom]) else {
            return XCTFail("should refuse")
        }
        XCTAssertEqual(f.reason, "zoom.us is running but has no meeting window on screen")
    }

    func testSharingCapturesThePresentedWindowAndLatchesIt() throws {
        let windows = [
            window(1, "zoom share toolbar", owner: zoom, w: 600, h: 60),
            window(2, "Zoom Meeting", owner: zoom),
            window(3, "Inbox", owner: mail),
            window(4, "Q3 Deck", owner: keynote),
            window(5, "CXNotes", owner: cxnotes)
        ]
        let resolver = SourceResolver(sourcePID: 100, sourceBundleID: nil)
        // Frontmost app wins over stacking order.
        let r = try resolve(resolver, windows, apps: [zoom, mail, keynote, cxnotes], front: 300).get()
        XCTAssertEqual(r.0.windowID, 4)
        XCTAssertEqual(r.0.mode, "shared-window")
        XCTAssertEqual(r.1, 4)
        // No frontmost hint → first in front-to-back order that is not the meeting app.
        XCTAssertEqual(try resolve(resolver, windows, apps: [zoom, mail, keynote], front: nil).get().0.windowID, 3)

        // Alt-tabbing away mid-share keeps the latched window.
        let latched = try resolve(resolver, windows, apps: [zoom, mail, keynote], locked: 4, front: 400).get()
        XCTAssertEqual(latched.0.windowID, 4)
        XCTAssertEqual(latched.0.detail, "latched to \"Q3 Deck\" for the duration of the share")
    }

    func testOurOwnWindowIsNeverThePresentedOne() throws {
        let windows = [window(1, "you are sharing", owner: zoom, w: 600, h: 60),
                       window(5, "CXNotes", owner: cxnotes), window(2, "Zoom Meeting", owner: zoom)]
        let r = try resolve(SourceResolver(sourcePID: 100, sourceBundleID: nil), windows, apps: [zoom, cxnotes], front: 600).get()
        XCTAssertEqual(r.0.windowID, 2, "falls through to the meeting window")
        XCTAssertEqual(r.0.mode, "meeting-window")
    }

    func testAnIndicatorFromAnUnrelatedAppIsNotSharing() throws {
        let windows = [window(1, "Screen Sharing", owner: mail, w: 600, h: 400), window(2, "Zoom Meeting", owner: zoom)]
        let r = try resolve(SourceResolver(sourcePID: 100, sourceBundleID: nil), windows, apps: [zoom, mail]).get()
        XCTAssertEqual(r.0.mode, "meeting-window")
    }

    func testTitleOverrideNeedsExactlyOneMatch() throws {
        let windows = [window(1, "Design review", owner: keynote), window(2, "Design notes", owner: mail),
                       window(3, "Budget", owner: keynote, onScreen: false)]
        XCTAssertEqual(try resolve(SourceResolver(sourcePID: nil, sourceBundleID: nil, windowTitleOverride: "REVIEW"),
                                   windows, apps: []).get().0.mode, "diagnostic-window")
        guard case .failure(let many) = resolve(SourceResolver(sourcePID: nil, sourceBundleID: nil, windowTitleOverride: "design"),
                                                windows, apps: []) else { return XCTFail() }
        XCTAssertEqual(many.reason, "2 windows match \"design\"; refusing to guess")
        guard case .failure(let none) = resolve(SourceResolver(sourcePID: nil, sourceBundleID: nil, windowTitleOverride: "Budget"),
                                                windows, apps: []) else { return XCTFail() }
        XCTAssertEqual(none.reason, "no on-screen window title contains \"Budget\"")
    }

    func testMeetingTitlePatterns() {
        XCTAssertTrue(SourceResolver.matchesMeetingTitle("meet.google.com/abc"))
        XCTAssertTrue(SourceResolver.matchesMeetingTitle("Weekly sync | Microsoft Teams"))
        XCTAssertFalse(SourceResolver.matchesMeetingTitle("Meeting notes.docx"))
    }
}

// MARK: - Frames (gotcha #20, SCK frames)

func image(width: Int = 64, height: Int = 48, pixel: (Int, Int) -> UInt8) -> CGImage {
    var bytes = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height { for x in 0..<width { bytes[y * width + x] = pixel(x, y) } }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

final class FrameHasherTests: XCTestCase {
    func testDHashOfGradients() throws {
        let falling = try XCTUnwrap(FrameHasher.reduce(image { x, _ in UInt8(255 - x * 4) }))
        // Left brighter than right sets the bit (resampling can blur an edge
        // column, so the property is asserted rather than an exact constant).
        XCTAssertGreaterThanOrEqual(falling.hash.nonzeroBitCount, 56)
        let rising = try XCTUnwrap(FrameHasher.reduce(image { x, _ in UInt8(x * 4) }))
        XCTAssertEqual(rising.hash, 0, "a brighter right neighbour never sets a bit")
        XCTAssertGreaterThanOrEqual(FrameHasher.distance(falling.hash, rising.hash), 56)
        // The same picture hashes the same.
        XCTAssertEqual(FrameHasher.reduce(image { x, _ in UInt8(255 - x * 4) })?.hash, falling.hash)
    }

    func testMeanLuminanceFlagsBlankFrames() throws {
        let black = try XCTUnwrap(FrameHasher.reduce(image { _, _ in 0 }))
        XCTAssertLessThan(black.meanLuminance, SlideCaptureSettings(outputDirectory: "").blankLuminance)
        let white = try XCTUnwrap(FrameHasher.reduce(image { _, _ in 255 }))
        XCTAssertEqual(white.meanLuminance, 1, accuracy: 0.01)
    }

    func testDistance() {
        XCTAssertEqual(FrameHasher.distance(0b1011, 0b0001), 2)
        XCTAssertEqual(FrameHasher.distance(7, 7), 0)
    }
}

final class FrameSettlerTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.settler")

    private func makeSettler(_ kept: Box<[String]>, stabilityMs: Int = 80, threshold: Int = 12) -> FrameSettler<String> {
        FrameSettler(queue: queue, stabilityMs: stabilityMs, changeThreshold: threshold) { frame, _ in kept.value.append(frame) }
    }

    func testMotionKeepsResettingAndOnlyTheSettledFrameIsKept() {
        let kept = Box<[String]>([])
        let settler = makeSettler(kept)
        queue.sync {
            settler.offer("a", hash: 0x0, atMs: 1)
            settler.offer("b", hash: 0xFFFF, atMs: 2)
            settler.offer("c", hash: 0xFFFF_FFFF, atMs: 3)
        }
        usleep(40_000)
        queue.sync { settler.offer("d", hash: 0xFFFF_FFFF_FFFF, atMs: 4) } // still moving: pushes the timer out
        usleep(40_000)
        queue.sync { XCTAssertEqual(kept.value, []) }
        usleep(120_000)
        queue.sync { XCTAssertEqual(kept.value, ["d"]) }
    }

    /// A static window sends ONE frame and then nothing; the absence of a newer
    /// frame is what settles it.
    func testOneFrameThenSilenceSettles() {
        let kept = Box<[String]>([])
        let settler = makeSettler(kept)
        queue.sync { settler.offer("slide", hash: 1, atMs: 0) }
        usleep(200_000)
        queue.sync { XCTAssertEqual(kept.value, ["slide"]) }
    }

    func testNearDuplicateOfTheLastKeptIsDropped() {
        let kept = Box<[String]>([])
        let settler = makeSettler(kept)
        queue.sync {
            settler.offer("one", hash: 0, atMs: 0); settler.settle()
            settler.offer("same-ish", hash: 0b111, atMs: 0); settler.settle()   // distance 3 < 12
            settler.offer("new", hash: 0xFFFF, atMs: 0); settler.settle()      // distance 16
            XCTAssertEqual(kept.value, ["one", "new"])
            // A source switch forgets the last kept frame.
            settler.reset()
            settler.offer("again", hash: 0xFFFF, atMs: 0); settler.settle()
            XCTAssertEqual(kept.value, ["one", "new", "again"])
        }
    }

    func testSettleAtStopFlushesPendingAndIsANoOpWhenEmpty() {
        let kept = Box<[String]>([])
        let settler = makeSettler(kept, stabilityMs: 10_000)
        queue.sync {
            settler.settle()
            XCTAssertEqual(kept.value, [])
            settler.offer("last", hash: 5, atMs: 0)
            settler.settle()
            XCTAssertEqual(kept.value, ["last"])
            XCTAssertFalse(settler.hasPending)
        }
    }
}
