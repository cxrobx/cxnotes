import Foundation
import XCTest
@testable import CXNotesCapture
import CXNotesKit

final class FakeSegment: CallTapSegment {
    let index: Int
    let reportedRate: Int
    var currentNominalRate: Int?
    var progress: (frames: Int, peak: Int) = (0, 0)
    var writeError: String?
    private(set) var stoppedWith: String?

    init(index: Int, rate: Int) {
        self.index = index
        self.reportedRate = rate
        self.currentNominalRate = rate
    }

    func stop(reason: String) -> CallSegmentRecord {
        stoppedWith = reason
        return CallSegmentRecord(index: index, file: "call.\(index).wav", sampleRate: reportedRate,
                                 startEpochMs: 1_000, endEpochMs: 2_000, frames: progress.frames,
                                 peak: progress.peak, endReason: reason)
    }
}

/// A scripted Core Audio: one daemon object whose playing state the test sets.
final class FakeCallAudio {
    var daemon: AudioObjectIDish? = 7
    var playing: Bool? = false
    var nextRate = 48000
    var failNextTap = false
    var segments: [FakeSegment] = []

    typealias AudioObjectIDish = UInt32

    var backend: CallTapBackend {
        CallTapBackend(
            callDaemon: { self.daemon },
            processObject: { pid in pid == 4242 ? 99 : nil },
            isRunningOutput: { _ in self.playing },
            makeTap: { _, index, _ in
                if self.failNextTap {
                    throw NSError(domain: "CallTap", code: -1, userInfo: [NSLocalizedDescriptionKey: "start aggregate device failed (OSStatus -1)"])
                }
                let s = FakeSegment(index: index, rate: self.nextRate)
                self.segments.append(s)
                return s
            }
        )
    }
}

final class CallArgumentTests: XCTestCase {
    func testUnsupportedMacOSIsUnavailableExit69EvenForRequestAccess() throws {
        let p = CallHelper.parse(["--request-access"], supported: false)
        XCTAssertEqual(p.exitCode, 69)
        let event = try JSONSerialization.jsonObject(with: Data(p.stdout[0].utf8)) as? [String: String]
        XCTAssertEqual(event, ["event": "unavailable", "detail": "Core Audio process taps need macOS 14.2 or later"])
    }

    func testUsageIs64() {
        XCTAssertEqual(CallHelper.parse([], supported: true).exitCode, 64)
        let p = CallHelper.parse(["--poll-ms", "100"], supported: true)
        XCTAssertEqual(p.exitCode, 64)
        XCTAssertEqual(p.stderr, ["[call-audio-tap] usage: call-audio-tap <session-dir> [--poll-ms N] | --request-access"])
    }

    func testWatchOptions() {
        XCTAssertEqual(CallHelper.parse(["/s"], supported: true).command, .watch(CallOptions(directory: "/s")))
        XCTAssertEqual(CallHelper.parse(["/s", "--poll-ms", "100", "--target-pid", "12"], supported: true).command,
                       .watch(CallOptions(directory: "/s", pollMs: 100, targetPid: 12)))
        // Below 50 ms the default stands.
        XCTAssertEqual(CallHelper.parse(["/s", "--poll-ms", "10"], supported: true).command, .watch(CallOptions(directory: "/s")))
        XCTAssertEqual(CallHelper.parse(["/s", "--request-access"], supported: true).command, .requestAccess)
    }

    func testEventLinesAreSortedKeyJSON() {
        XCTAssertEqual(callEventLine("segment-start", ["rate": 48000, "index": 1, "file": "call.1.wav"]),
                       #"{"event":"segment-start","file":"call.1.wav","index":1,"rate":48000}"#)
    }
}

final class CallWatcherTests: XCTestCase {
    private var events: [(String, [String: Any])] = []
    private var logs: [String] = []
    private var clock: Int64 = 0

    private func watcher(_ audio: FakeCallAudio, dir: String, targetPid: pid_t? = nil) -> CallWatcher {
        CallWatcher(directory: URL(fileURLWithPath: dir), targetPid: targetPid, backend: audio.backend,
                    emit: { self.events.append(($0, $1)) }, log: { self.logs.append($0) }, now: { self.clock })
    }

    private var names: [String] { events.map { $0.0 } }

    func testIdleDaemonNeverTaps() {
        let audio = FakeCallAudio()
        let w = watcher(audio, dir: tempDir())
        for _ in 0..<5 { w.tick() }
        XCTAssertTrue(audio.segments.isEmpty)
        XCTAssertEqual(names, [])
    }

    func testACallIsOneSegmentWrittenToCallJSON() throws {
        let dir = tempDir()
        let audio = FakeCallAudio()
        let w = watcher(audio, dir: dir)
        audio.playing = true
        w.tick()
        XCTAssertEqual(names, ["segment-start"])
        XCTAssertEqual(events[0].1["file"] as? String, "call.1.wav")
        XCTAssertEqual(events[0].1["rate"] as? Int, 48000)
        audio.segments[0].progress = (480, 1200)
        audio.playing = false
        w.tick()
        XCTAssertEqual(names, ["segment-start", "segment-end"])
        XCTAssertEqual(events[1].1["reason"] as? String, "call-ended")
        XCTAssertEqual(audio.segments[0].stoppedWith, "call-ended")

        let json = try XCTUnwrap(FileManager.default.contents(atPath: (dir as NSString).appendingPathComponent("call.json")))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 1)
        let segment = try XCTUnwrap((object["segments"] as? [[String: Any]])?.first)
        XCTAssertEqual(segment["file"] as? String, "call.1.wav")
        XCTAssertEqual(segment["sampleRate"] as? Int, 48000)
        XCTAssertEqual(segment["frames"] as? Int, 480)
        XCTAssertEqual(segment["peak"] as? Int, 1200)
        XCTAssertEqual(segment["endReason"] as? String, "call-ended")
        XCTAssertEqual(segment["startEpochMs"] as? Int, 1000)
        XCTAssertEqual(segment["endEpochMs"] as? Int, 2000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent("call.json.tmp")))
    }

    func testManifestFormatIsPrettySortedVersionOne() throws {
        let data = try XCTUnwrap(CallWatcher.manifestData([
            CallSegmentRecord(index: 1, file: "call.1.wav", sampleRate: 24000, startEpochMs: 5, endEpochMs: 9,
                              frames: 96, peak: 3, endReason: "rate-changed")
        ]))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(text, """
        {
          "segments" : [
            {
              "endEpochMs" : 9,
              "endReason" : "rate-changed",
              "file" : "call.1.wav",
              "frames" : 96,
              "index" : 1,
              "peak" : 3,
              "sampleRate" : 24000,
              "startEpochMs" : 5
            }
          ],
          "version" : 1
        }
        """)
    }

    /// AirPods drop to a call rate mid-call: every segment must be one rate.
    func testRateChangeOpensANewSegment() {
        let audio = FakeCallAudio()
        let w = watcher(audio, dir: tempDir())
        audio.playing = true
        w.tick()
        audio.segments[0].currentNominalRate = 24000
        audio.nextRate = 24000
        clock = 500
        w.tick()
        XCTAssertEqual(names, ["segment-start"], "rate is checked at most once a second")
        clock = 1000
        w.tick()
        XCTAssertEqual(names, ["segment-start", "segment-end", "segment-start"])
        XCTAssertEqual(events[1].1["reason"] as? String, "rate-changed")
        XCTAssertEqual(events[2].1["file"] as? String, "call.2.wav")
        XCTAssertEqual(events[2].1["rate"] as? Int, 24000)
        XCTAssertEqual(w.records.count, 1)
    }

    /// Gotcha #24: no grant → exact zeros, no error. Warn once after 20 s.
    func testSilentTapWarnsOnce() {
        let audio = FakeCallAudio()
        let w = watcher(audio, dir: tempDir())
        audio.playing = true
        w.tick()
        audio.segments[0].progress = (48000 * 19, 0)
        clock = 19_000
        w.tick()
        XCTAssertFalse(names.contains("silent-tap"))
        audio.segments[0].progress = (48000 * 20, 0)
        clock = 20_000
        w.tick()
        clock = 22_000
        w.tick()
        XCTAssertEqual(names.filter { $0 == "silent-tap" }.count, 1)
        XCTAssertEqual(events.last?.1["index"] as? Int, 1)
    }

    func testAudibleTapNeverWarns() {
        let audio = FakeCallAudio()
        let w = watcher(audio, dir: tempDir())
        audio.playing = true
        w.tick()
        audio.segments[0].progress = (48000 * 30, 900)
        clock = 30_000
        w.tick()
        XCTAssertFalse(names.contains("silent-tap"))
    }

    func testAFailedTapIsNotRetriedUntilTheCallEnds() {
        let audio = FakeCallAudio()
        let w = watcher(audio, dir: tempDir())
        audio.failNextTap = true
        audio.playing = true
        w.tick(); w.tick(); w.tick()
        XCTAssertEqual(names, ["error"])
        XCTAssertEqual(events[0].1["detail"] as? String, "start aggregate device failed (OSStatus -1)")
        audio.failNextTap = false
        audio.playing = false
        w.tick()
        audio.playing = true
        w.tick()
        XCTAssertEqual(names, ["error", "segment-start"])
    }

    func testDaemonRestartClosesTheSegmentAndReResolves() {
        let audio = FakeCallAudio()
        let w = watcher(audio, dir: tempDir())
        audio.playing = true
        w.tick()
        audio.playing = nil // stale object
        w.tick()
        XCTAssertEqual(events.last?.1["reason"] as? String, "daemon-lost")
        XCTAssertNil(w.target)
        audio.playing = true
        w.tick()
        XCTAssertEqual(w.target, 7)
        XCTAssertEqual(names.last, "segment-start")
    }

    func testTargetPidIsDiagnosticOnlyAndNeverFallsBackToTheDaemon() {
        let audio = FakeCallAudio()
        let unknown = watcher(audio, dir: tempDir(), targetPid: 1)
        unknown.tick()
        XCTAssertNil(unknown.target, "an unknown pid must not fall back to avconferenced")
        let known = watcher(audio, dir: tempDir(), targetPid: 4242)
        known.tick()
        XCTAssertEqual(known.target, 99)
    }

    func testShutdownRecordsRecordingStopped() {
        let audio = FakeCallAudio()
        let w = watcher(audio, dir: tempDir())
        audio.playing = true
        w.tick()
        w.shutdown()
        XCTAssertEqual(events.last?.1["reason"] as? String, "recording-stopped")
        w.shutdown() // nothing open: no-op
        XCTAssertEqual(w.records.count, 1)
    }
}

final class CallSessionTests: XCTestCase {
    func testUnavailableThroughTheHelpers() async {
        let r = await helpers(.test(callBackend: nil)).run(.callTap, arguments: ["/s"], timeout: 5)
        XCTAssertEqual(r.exitCode, 69)
        XCTAssertTrue(r.stdout.contains("\"event\":\"unavailable\""))
        XCTAssertFalse(helpers(.test(callBackend: nil)).isAvailable(.callTap))
    }

    func testReadyThenTerminateEmitsStoppedAndExitsZero() throws {
        let audio = FakeCallAudio()
        let io = CapturedIO()
        let handle = try helpers(.test(callBackend: audio.backend)).startInProcess(.callTap, arguments: [tempDir(), "--poll-ms", "50"], io: io.io)
        XCTAssertTrue(io.waitFor { $0.stdout.contains { $0.contains("\"event\":\"ready\"") } })
        XCTAssertEqual(io.stdout.first, #"{"daemonListed":true,"event":"ready","pollMs":50}"#)
        handle.terminate()
        wait(for: [io.exited], timeout: 5)
        XCTAssertEqual(io.exitCode, 0)
        XCTAssertEqual(io.stdout.last, #"{"event":"stopped","segments":0}"#)
    }

    func testRequestAccessBuildsAndStopsOneTap() async {
        let audio = FakeCallAudio()
        let r = await helpers(.test(callBackend: audio.backend)).run(.callTap, arguments: ["--request-access"], timeout: 5)
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertEqual(r.stdout, #"{"event":"access-requested","frames":0}"# + "\n")
        XCTAssertEqual(audio.segments.first?.stoppedWith, "access-check")

        audio.daemon = nil
        let unknown = await helpers(.test(callBackend: audio.backend)).run(.callTap, arguments: ["--request-access"], timeout: 5)
        XCTAssertEqual(unknown.exitCode, 0)
        XCTAssertTrue(unknown.stdout.contains("access-unknown"))
    }
}

final class CallWavWriterTests: XCTestCase {
    /// The sizes stay zero until close, so the repair can fix a killed capture.
    func testHeaderSizesStayZeroUntilClose() throws {
        let url = URL(fileURLWithPath: (tempDir() as NSString).appendingPathComponent("call.1.wav"))
        let writer = try CallWavWriter(url: url, sampleRate: 24000)
        let samples: [Float] = [0.5, -0.5, 2, .nan]
        samples.withUnsafeBufferPointer { writer.append($0.baseAddress!, count: $0.count) }
        let open = try XCTUnwrap(wavHeader(url.path))
        XCTAssertEqual(open.riff, 0)
        XCTAssertEqual(open.data, 0)
        writer.close()
        let closed = try XCTUnwrap(wavHeader(url.path))
        XCTAssertEqual(closed.data, 8)
        XCTAssertEqual(closed.riff, 44)
        XCTAssertEqual(closed.rate, 24000)
        XCTAssertEqual(closed.channels, 1)
        XCTAssertEqual(writer.frames, 4)
        let data = try Data(contentsOf: url)
        let pcm = stride(from: 44, to: data.count, by: 2).map { Int16(bitPattern: data.readUInt16LE(at: $0)) }
        XCTAssertEqual(pcm, [16383, -16383, 32767, 0])
    }
}
