import XCTest
import CXNotesKit
@testable import CXNotesRecording

/// A stand-in for afplay: runs `onPlay` (what SCK did — or did not — write
/// while the sound played) and exits with `code`.
final class FakePlayer: PlayerHandle, @unchecked Sendable {
    let code: Int32
    var exited = false
    init(code: Int32) { self.code = code }
    func terminate() {}
    func forceKill() {}
    var hasExited: Bool { exited }
    func waitForExit() async -> Int32 { exited = true; return code }
}

func fakePlayer(onPlay: @escaping () -> Void = {}, code: Int32 = 0, failSpawn: Bool = false,
                spawned: ((String, [String]) -> Void)? = nil) -> ProbeRunner.Spawner {
    { exe, args in
        if failSpawn { throw CXNotesError("spawn refused") }
        spawned?(exe, args)
        onPlay()
        return FakePlayer(code: code)
    }
}

/// Port of services/probeRunner.test.js.
final class ProbeRunnerTests: XCTestCase {
    let FS = CaptureProbe.captureSampleRate
    var dir = ""
    override func setUp() { dir = makeTempDir("cxnotes-probe-test-") }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    func writeCapture(_ name: String, _ samples: [Int16] = []) -> String {
        let f = join(dir, name)
        FileManager.default.createFile(atPath: f, contents: CaptureProbe.encodeWav(samples, sampleRate: Int(FS)))
        return f
    }

    static func append(_ file: String, _ samples: [Int16]) {
        var d = Data(count: samples.count * 2)
        d.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for (i, s) in samples.enumerated() { dst[i] = s.littleEndian }
        }
        let h = FileHandle(forWritingAtPath: file)!
        h.seekToEndOfFile(); h.write(d); try? h.close()
    }

    func noise(_ n: Int, _ amp: Double) -> [Int16] {
        var seed: UInt32 = 4242
        return (0..<n).map { _ in
            seed = seed &* 1664525 &+ 1013904223
            return Int16(jsRound((Double(seed) / 4294967296 - 0.5) * 2 * amp))
        }
    }

    func verify(_ file: String, amplitude: Double = CaptureProbe.probeAmplitude, spawn: @escaping ProbeRunner.Spawner,
                registry: ProcessRegistry? = nil) async -> ProbeResult {
        await ProbeRunner.verifyCapture(filePath: file, amplitude: amplitude, registry: registry,
                                        tmpDir: makeTempDir("cxnotes-probe-sig-"), spawn: spawn, sleep: { _ in })
    }

    func testReadWavSamplesFrom() {
        let f = writeCapture("c.wav", [1, -2, 3, -4])
        XCTAssertEqual(ProbeRunner.readWavSamplesFrom(f), [1, -2, 3, -4])
        let g = writeCapture("d.wav", [1, 2, 3, 4])
        XCTAssertEqual(ProbeRunner.readWavSamplesFrom(g, fromByte: 48), [3, 4])
        XCTAssertEqual(ProbeRunner.readWavSamplesFrom("/nope/nothing.wav"), [])
        XCTAssertEqual(ProbeRunner.readWavSamplesFrom(writeCapture("e.wav")), [])
    }

    func testNeverHalfASample() {
        let f = writeCapture("c.wav", [7, 8])
        let h = FileHandle(forWritingAtPath: f)!; h.seekToEndOfFile(); h.write(Data([1])); try? h.close()
        XCTAssertEqual(ProbeRunner.readWavSamplesFrom(f), [7, 8])
    }

    func testPeakOf() {
        XCTAssertEqual(ProbeRunner.peakOf([0, 5, -9, 2]), 9)
        XCTAssertEqual(ProbeRunner.peakOf([Int16](repeating: 0, count: 10)), 0)
        XCTAssertEqual(ProbeRunner.peakOf([]), 0)
    }

    func testPlaySignatureSpawnFailure() async {
        let r = await ProbeRunner.playSignature(registry: nil, spawn: fakePlayer(failSpawn: true))
        XCTAssertFalse(r.played); XCTAssertTrue(r.reason!.contains("spawn-failed"))
    }

    func testPlaySignatureNonZeroExit() async {
        let r = await ProbeRunner.playSignature(registry: nil, spawn: fakePlayer(code: 3))
        XCTAssertFalse(r.played); XCTAssertEqual(r.reason, "player-exit-3")
    }

    func testPlaySignatureDeletesTempFile() async {
        let tmp = makeTempDir()
        var arg = ""
        _ = await ProbeRunner.playSignature(tmpDir: tmp, registry: nil, spawn: fakePlayer(spawned: { exe, a in
            XCTAssertEqual(exe, "/usr/bin/afplay"); arg = a[0]
        }))
        XCTAssertTrue(arg.hasPrefix(tmp))
        XCTAssertEqual(CXNotesKit.FS.list(tmp), [String]())
    }

    func testPlaySignatureRegistersPlayer() async {
        // Invariant #3: anything spawned must be reapable, including a hung afplay.
        final class Hung: PlayerHandle, @unchecked Sendable {
            // Locked: forceKill lands on the registry's queue while
            // waitForExit polls (a plain var was a data race under TSan).
            private let lock = NSLock()
            private var _killed = false
            var killed: Bool { lock.lock(); defer { lock.unlock() }; return _killed }
            func terminate() {}; func forceKill() { lock.lock(); _killed = true; lock.unlock() }
            var hasExited: Bool { killed }
            func waitForExit() async -> Int32 { while !killed { try? await Task.sleep(nanoseconds: 5_000_000) }; return 9 }
        }
        let reg = ProcessRegistry()
        let hung = Hung()
        let clock = ManualClock()
        let t = Task { await ProbeRunner.playSignature(registry: reg, spawn: { _, _ in hung }, clock: clock) }
        while reg.count == 0 { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(reg.count, 1, "registered while it runs")
        while clock.pendingCount == 0 { try? await Task.sleep(nanoseconds: 2_000_000) }
        clock.advance(byMs: ProbeRunner.playbackTimeoutMs)
        let r = await t.value
        XCTAssertEqual(r.reason, "playback-timeout")
        XCTAssertTrue(hung.killed)
        XCTAssertEqual(reg.count, 0)
    }

    func testSilentCaptureIsDead() async {
        let f = writeCapture("system.wav", [Int16](repeating: 0, count: Int(FS)))
        let r = await verify(f, spawn: fakePlayer(onPlay: { Self.append(f, [Int16](repeating: 0, count: 16000)) }))
        XCTAssertEqual(r.verdict, .dead); XCTAssertEqual(r.confidence, "silent-under-probe"); XCTAssertEqual(r.peak, 0)
    }

    func testSignatureIsAlive() async {
        let f = writeCapture("system.wav")
        let sig = CaptureProbe.renderSignaturePcm(SignatureOptions(sampleRate: FS))
        let r = await verify(f, spawn: fakePlayer(onPlay: {
            Self.append(f, [Int16](repeating: 0, count: 2000)); Self.append(f, sig); Self.append(f, [Int16](repeating: 0, count: 2000))
        }))
        XCTAssertEqual(r.verdict, .alive); XCTAssertEqual(r.confidence, "signature-detected")
        XCTAssertEqual(r.detection?.detected, true)
    }

    func testLiveSignatureAlive() async {
        let f = writeCapture("system.wav")
        let sig = CaptureProbe.renderSignaturePcm(SignatureOptions(sampleRate: FS, amplitude: CaptureProbe.probeAmplitudeLive))
        let r = await verify(f, amplitude: CaptureProbe.probeAmplitudeLive, spawn: fakePlayer(onPlay: { Self.append(f, sig) }))
        XCTAssertEqual(r.verdict, .alive)
    }

    func testRealAudioAliveWithoutSignature() async {
        let f = writeCapture("system.wav")
        let n = noise(Int(FS), 9000)
        let r = await verify(f, spawn: fakePlayer(onPlay: { Self.append(f, n) }))
        XCTAssertEqual(r.verdict, .alive); XCTAssertEqual(r.confidence, "audio-present")
        XCTAssertEqual(r.detection?.detected, false); XCTAssertGreaterThanOrEqual(r.peak!, ProbeRunner.audioProofPeak)
    }

    func testFaintSignalInconclusive() async {
        let f = writeCapture("system.wav")
        let n = noise(Int(FS), 60)
        let r = await verify(f, spawn: fakePlayer(onPlay: { Self.append(f, n) }))
        XCTAssertEqual(r.verdict, .inconclusive); XCTAssertEqual(r.confidence, "faint-signal")
    }

    func testCannotPlayIsInconclusive() async {
        let f = writeCapture("system.wav", [Int16](repeating: 0, count: Int(FS)))
        let r = await verify(f, spawn: fakePlayer(failSpawn: true))
        XCTAssertEqual(r.verdict, .inconclusive); XCTAssertEqual(r.confidence, "probe-not-played"); XCTAssertFalse(r.probed)
    }

    func testIgnoresAudioBeforeProbe() async {
        let f = writeCapture("system.wav", noise(Int(FS) * 3, 12000))
        let r = await verify(f, spawn: fakePlayer(onPlay: { Self.append(f, [Int16](repeating: 0, count: 16000)) }))
        XCTAssertEqual(r.verdict, .dead); XCTAssertEqual(r.peak, 0)
    }

    func testVanishedFileIsDead() async {
        let r = await verify(join(dir, "gone.wav"), spawn: fakePlayer())
        XCTAssertEqual(r.verdict, .dead)
    }

    func testBudgeting() {
        let cost = ProbeRunner.probeCostMs(settleMs: 1000)
        XCTAssertGreaterThan(cost, 1000); XCTAssertLessThan(cost, 4000)
        XCTAssertLessThan(Double(ProbeRunner.audioProofPeak), CaptureProbe.probeAmplitudeLive * 32767)
        XCTAssertEqual(ProbeRunner.audioProofPeak, 200); XCTAssertEqual(ProbeRunner.probeSettleMs, 1500)
        XCTAssertEqual(ProbeRunner.playbackTimeoutMs, 6000)
    }
}
