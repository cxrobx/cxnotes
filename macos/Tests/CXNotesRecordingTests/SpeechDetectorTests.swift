import XCTest
import CXNotesKit
@testable import CXNotesRecording

final class SpeechDetectorTests: XCTestCase {
    var dir = ""
    override func setUp() { dir = makeTempDir("cxnotes-speech-") }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    /// Real speech from the system voice: the classifier is the thing under
    /// test, and a synthetic tone would prove nothing about it.
    func testASpeakingVoiceIsHeard() throws {
        let f = join(dir, "voice.wav")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", f, "--data-format=LEI16@16000", "The next step is the shared folder, and then we can go through the list together."]
        try p.run(); p.waitUntilExit()
        try XCTSkipIf(p.terminationStatus != 0 || (FS.size(f) ?? 0) < 64_000, "no system voice on this Mac")
        XCTAssertGreaterThan(try XCTUnwrap(SpeechDetector.confidence(inTailOf: f)), SpeechGate.voiceConfidence)
    }

    func testKeystrokesAreLoudButNotSpeech() throws {
        var rng = SystemRandomNumberGenerator()
        // A sharp decaying burst every ~170 ms.
        let f = TestWAV.write(join(dir, "typing.wav"), sampleCount: 80_000) { i in
            let phase = i % 2700
            guard phase < 500 else { return 0 }
            let decay = pow(1 - Double(phase) / 500, 4)
            return Int(9000 * decay * Double.random(in: -1...1, using: &rng))
        }
        XCTAssertLessThan(try XCTUnwrap(SpeechDetector.confidence(inTailOf: f)), SpeechGate.voiceConfidence)
    }

    func testUnreadableOrTooShortIsNil() {
        XCTAssertNil(SpeechDetector.confidence(inTailOf: "/nope/missing.wav"))
        let f = TestWAV.write(join(dir, "short.wav"), sampleCount: 800) { _ in 5000 }
        XCTAssertNil(SpeechDetector.confidence(inTailOf: f))
    }
}

final class SpeechGateTests: XCTestCase {
    func testQuietTracksNeedNoCheckAndReadAsNobodySpeaking() {
        var g = SpeechGate()
        XCTAssertEqual(g.poll(levels: ["system": 0.05, "mic": 0.01], now: 0), [])
        XCTAssertEqual(g.poll(levels: ["system": 0.05, "mic": 0.01], now: 4000), [])
        XCTAssertEqual(g.levels(["system": 0.05, "mic": 0.01]), ["system": 0, "mic": 0])
    }

    func testOneLoudPollIsCheckedOnceAndNoiseStopsCounting() {
        var g = SpeechGate()
        _ = g.poll(levels: ["mic": 0], now: 0)
        XCTAssertEqual(g.poll(levels: ["mic": 0.6], now: 150), [])
        XCTAssertEqual(g.levels(["mic": 0.6]), ["mic": 0.6], "no answer yet: the raw level stands")
        XCTAssertEqual(g.poll(levels: ["mic": 0], now: 4000), ["mic"])
        g.record("mic", confidence: 0.01)
        XCTAssertEqual(g.levels(["mic": 0.6]), ["mic": 0])
    }

    func testAVoiceCountsUntilTheNextQuietCheck() {
        var g = SpeechGate()
        _ = g.poll(levels: ["mic": 0.6], now: 0)
        XCTAssertEqual(g.poll(levels: ["mic": 0], now: 4000), ["mic"])
        g.record("mic", confidence: 0.99)
        XCTAssertEqual(g.levels(["mic": 0]), ["mic": 1], "a pause between words is still talking")
        _ = g.poll(levels: ["mic": 0], now: 8000)
        XCTAssertEqual(g.levels(["mic": 0]), ["mic": 0])
    }

    func testNoAnswerFallsBackToTheLevelAndChecksNeverOverlap() {
        var g = SpeechGate()
        _ = g.poll(levels: ["mic": 0.6], now: 0)
        XCTAssertEqual(g.poll(levels: ["mic": 0.6], now: 4000), ["mic"])
        XCTAssertEqual(g.poll(levels: ["mic": 0.6], now: 8000), [], "the first check is still out")
        g.record("mic", confidence: nil)
        XCTAssertEqual(g.levels(["mic": 0.6]), ["mic": 0.6])
    }
}
