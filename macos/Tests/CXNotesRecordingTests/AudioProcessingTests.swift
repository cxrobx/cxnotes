import XCTest
import CXNotesKit
@testable import CXNotesRecording

/// Port of utils/audioProcessing.test.js.
final class AudioProcessingTests: XCTestCase {
    var dir = ""
    override func setUp() { dir = makeTempDir("cxnotes-peak-") }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    func testZeroFilledCaptureIsSilent() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 160000) { _ in 0 }
        let r = AudioProcessing.measureWavPeak(f)!
        XCTAssertTrue(r.silent); XCTAssertEqual(r.peak, 0)
        XCTAssertEqual(r.samples, 160000, "a silent file is scanned in full")
    }

    func testRealAudioIsNotSilent() {
        let f = TestWAV.write(join(dir, "mic.wav"), sampleCount: 160000) { Int((8000 * sin(Double($0) / 20)).rounded()) }
        let r = AudioProcessing.measureWavPeak(f)!
        XCTAssertFalse(r.silent)
        XCTAssertGreaterThan(r.peak, AudioProcessing.silencePeakThreshold)
    }

    func testPeakExactForSilentApproximateOtherwise() {
        let loud = TestWAV.write(join(dir, "mic.wav"), sampleCount: 160000) { $0 < 4 ? 50 : 30000 }
        let lr = AudioProcessing.measureWavPeak(loud)!
        XCTAssertFalse(lr.silent); XCTAssertLessThan(lr.peak, 30000)
        let dead = TestWAV.write(join(dir, "system.wav"), sampleCount: 160000) { $0 == 99 ? 3 : 0 }
        let dr = AudioProcessing.measureWavPeak(dead)!
        XCTAssertTrue(dr.silent); XCTAssertEqual(dr.peak, 3); XCTAssertEqual(dr.samples, 160000)
    }

    func testStrayLSBIsNotAudio() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 160000) { $0 == 159999 ? 1 : 0 }
        let r = AudioProcessing.measureWavPeak(f)!
        XCTAssertEqual(r.peak, 1); XCTAssertTrue(r.silent)
    }

    func testOneAudibleSampleAtTheEndIsEnough() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 160000) { $0 == 159999 ? 5000 : 0 }
        let r = AudioProcessing.measureWavPeak(f)!
        XCTAssertFalse(r.silent); XCTAssertEqual(r.peak, 5000)
    }

    func testAgreesWithLiveWatcher() {
        XCTAssertEqual(AudioProcessing.silencePeakThreshold, SignalWatcher.defaultSignalThreshold)
        XCTAssertEqual(AudioProcessing.silencePeakThreshold, 4)
    }

    func testStopsAtFirstAudibleSample() {
        let f = TestWAV.write(join(dir, "mic.wav"), sampleCount: 4_000_000) { $0 < 10 ? 9000 : 0 }
        let r = AudioProcessing.measureWavPeak(f)!
        XCTAssertFalse(r.silent); XCTAssertLessThan(r.samples, 100)
    }

    func testNegativeSamplesByAbsoluteValue() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 1000) { _ in -20000 }
        let r = AudioProcessing.measureWavPeak(f)!
        XCTAssertFalse(r.silent); XCTAssertEqual(r.peak, 20000)
    }

    func testHeaderOnlyHoldsNothing() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 0) { _ in 0 }
        let r = AudioProcessing.measureWavPeak(f)!
        XCTAssertTrue(r.silent); XCTAssertEqual(r.samples, 0)
    }

    func testUnreadableIsNilNotSilent() {
        XCTAssertNil(AudioProcessing.measureWavPeak("/nope/does/not/exist.wav"))
    }

    func testOddTrailingByte() throws {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 100) { _ in 0 }
        let h = FileHandle(forWritingAtPath: f)!
        h.seekToEndOfFile(); h.write(Data([0x7f])); try h.close()
        XCTAssertTrue(AudioProcessing.measureWavPeak(f)!.silent)
    }

    func testTrimArgsNeverTrimTheHead() {
        let args = AudioProcessing.trimSilenceArgs("in.wav", "out.wav")
        let firstReverse = args.firstIndex(of: "reverse")!
        let firstSilence = args.firstIndex(of: "silence")!
        XCTAssertGreaterThan(firstReverse, 0)
        XCTAssertGreaterThan(firstSilence, firstReverse)
        XCTAssertEqual(args.filter { $0 == "silence" }.count, 1)
        XCTAssertEqual(args.last, "reverse")
        XCTAssertEqual(args, ["in.wav", "-r", "16000", "-b", "16", "-c", "1", "out.wav",
                              "reverse", "silence", "1", "0.5", "0.1%", "reverse"])
    }

    func testTrimKeepsLeadingSilence() async throws {
        _ = try soxOrSkip()
        let sr = 16000, lead = 3 * sr, tone = 2 * sr, tail = 4 * sr
        let f = TestWAV.write(join(dir, "mic.wav"), sampleCount: lead + tone + tail) {
            $0 >= lead && $0 < lead + tone ? Int((8000 * sin(Double($0) / 8)).rounded()) : 0
        }
        let r = await AudioProcessing.trimSilence(f)
        XCTAssertTrue(r.trimmed); XCTAssertEqual(r.edge, "trailing"); XCTAssertEqual(r.leadingSec, 0)
        let s = TestWAV.samples(f)
        XCTAssertGreaterThanOrEqual(s.count, lead + tone)
        XCTAssertLessThan(Double(s.count), Double(lead + tone) + 0.6 * Double(sr))
        let first = s.firstIndex { abs(Int($0)) > 100 } ?? -1
        XCTAssertLessThan(abs(Double(first - lead)), 0.05 * Double(sr))
    }

    func testRepairWavHeader() {
        let f = join(dir, "zero.wav")
        var d = WAVHeader.canonical(format: WAVFormat(sampleRate: 16000, channels: 1, bitsPerSample: 16), dataBytes: 0)
        d.replaceSubrange(4..<8, with: [0, 0, 0, 0])
        d.append(Data(count: 1000))
        FileManager.default.createFile(atPath: f, contents: d)
        XCTAssertTrue(AudioProcessing.repairWavHeader(f))
        let h = WAVHeader.read(path: f)!
        XCTAssertEqual(h.declaredDataBytes, 1000)
        XCTAssertFalse(AudioProcessing.repairWavHeader(f), "a good header is left alone")
    }
}
