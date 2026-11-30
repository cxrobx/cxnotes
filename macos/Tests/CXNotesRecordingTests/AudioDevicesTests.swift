import XCTest
import CXNotesKit
@testable import CXNotesRecording

/// Port of utils/audioDevices.test.js. Device names at 8-space indent,
/// properties at 10 (gotcha #1 — do not reformat).
final class AudioDevicesTests: XCTestCase {
    static let profilerOutput = [
        "Audio:", "", "    Devices:", "",
        "        MacBook Pro Microphone:", "",
        "          Default Input Device: Yes",
        "          Input Channels: 1",
        "          Manufacturer: Apple Inc.",
        "          Current SampleRate: 48000",
        "          Transport: Built-in", "",
        "        BlackHole 2ch:", "",
        "          Input Channels: 2",
        "          Manufacturer: Existential Audio Inc.",
        "          Current SampleRate: 48000",
        "          Transport: Virtual", "",
        "        MacBook Pro Speakers:", "",
        "          Default Output Device: Yes",
        "          Output Channels: 2", "",
    ].joined(separator: "\n")

    final class Exec {
        var outputs: [Result<String, Error>]
        var calls = 0
        init(_ outputs: [Result<String, Error>]) { self.outputs = outputs }
        var fn: AudioDevices.Exec {
            { [self] in
                let r = outputs[min(calls, outputs.count - 1)]
                calls += 1
                return try r.get()
            }
        }
    }

    func testParsesOnFirstAttemptNoRetry() {
        let e = Exec([.success(Self.profilerOutput)])
        var slept = 0
        let d = AudioDevices.listInputDevices(exec: e.fn, sleep: { _ in slept += 1 })
        XCTAssertEqual(e.calls, 1); XCTAssertEqual(slept, 0)
        XCTAssertEqual(d.map(\.name), ["MacBook Pro Microphone", "BlackHole 2ch"])
        XCTAssertTrue(d[0].isDefault)
        XCTAssertEqual(d[1].transport, "Virtual")
        XCTAssertEqual(d[0].sampleRate, "48000")
        XCTAssertEqual(d[1].channels, 2)
    }

    func testRetriesOnceAfterEmpty() {
        let e = Exec([.success("Audio:\n\n    Devices:\n"), .success(Self.profilerOutput)])
        var slept = 0
        let d = AudioDevices.listInputDevices(exec: e.fn, sleep: { _ in slept += 1 })
        XCTAssertEqual(e.calls, 2); XCTAssertEqual(slept, 1)
        XCTAssertEqual(d.count, 2); XCTAssertEqual(d[0].name, "MacBook Pro Microphone")
    }

    func testRetriesWhenExecThrows() {
        let e = Exec([.failure(CXNotesError("spawn failed")), .success(Self.profilerOutput)])
        let d = AudioDevices.listInputDevices(exec: e.fn, sleep: { _ in })
        XCTAssertEqual(e.calls, 2); XCTAssertEqual(d.count, 2)
    }

    func testEmptyAfterBothAttempts() {
        let e = Exec([.success("Audio:\n\n    Devices:\n")])
        var slept = 0
        let d = AudioDevices.listInputDevices(exec: e.fn, sleep: { _ in slept += 1 })
        XCTAssertEqual(e.calls, 2); XCTAssertEqual(slept, 1); XCTAssertEqual(d, [])
    }

    func testHonoursRetryDelay() {
        let e = Exec([.success(""), .success(Self.profilerOutput)])
        var delays: [Int] = []
        _ = AudioDevices.listInputDevices(retryDelayMs: 50, exec: e.fn, sleep: { delays.append($0) })
        XCTAssertEqual(delays, [50])
    }

    func testIndentIsLoadBearing() {
        // gotcha #1: a name at 6 or 10 spaces is not a device line.
        let shifted = Self.profilerOutput.replacingOccurrences(of: "        MacBook Pro Microphone:", with: "          MacBook Pro Microphone:")
        let names = AudioDevices.parseInputDevices(shifted).map(\.name)
        XCTAssertFalse(names.contains("MacBook Pro Microphone"))
    }

    func testDefaultOutputDevice() {
        XCTAssertEqual(AudioDevices.findDefaultOutputDevice(exec: { Self.profilerOutput }), "MacBook Pro Speakers")
        XCTAssertNil(AudioDevices.findDefaultOutputDevice(exec: { throw CXNotesError("x") }))
    }

    func testDefaultMicrophone() {
        XCTAssertEqual(AudioDevices.findDefaultMicrophone(exec: { Self.profilerOutput })?.name, "MacBook Pro Microphone")
    }

    /// gotcha #2: the BlackHole fallback is deliberately absent. Swift has no
    /// runtime member lookup, so this pins the source instead: a re-added
    /// detector is the first step back toward a path that records silence.
    func testFindBlackHoleDeviceIsGone() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CXNotesRecording")
        for f in FS.list(src.path) where f.hasSuffix(".swift") {
            let text = FS.readText(join(src.path, f)) ?? ""
            XCTAssertFalse(text.contains("func findBlackHoleDevice"), f)
            XCTAssertFalse(text.contains("BLACKHOLE_SOX_DEVICE") || text.contains("blackholeSoxDevice"), f)
        }
    }
}
