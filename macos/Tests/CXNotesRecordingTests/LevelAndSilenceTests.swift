import XCTest
import CXNotesKit
@testable import CXNotesRecording

func appendSamples(_ file: String, _ n: Int, _ fn: (Int) -> Int) {
    var d = Data(count: n * 2)
    d.withUnsafeMutableBytes { raw in
        let dst = raw.bindMemory(to: Int16.self)
        for i in 0..<n { dst[i] = Int16(clamping: fn(i)).littleEndian }
    }
    let h = FileHandle(forWritingAtPath: file)!
    h.seekToEndOfFile(); h.write(d); try? h.close()
}

func statSize(_ p: String) -> Int64? { FS.size(p) }

/// Port of services/levelMonitor.test.js.
final class LevelMonitorTests: XCTestCase {
    var dir = ""
    override func setUp() { dir = makeTempDir("cxnotes-levels-") }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }
    func monitor() -> LevelMonitor { LevelMonitor(callback: { _, _ in }, clock: ManualClock()) }

    func testTruePeak() {
        let f = TestWAV.write(join(dir, "mic.wav"), sampleCount: 1000) { _ in 9000 }
        let m = monitor(); m.addTrack("mic", f)
        XCTAssertEqual(m.readPeak(track: "mic"), 9000)
    }

    func testZeroFilledIsZeroAndLevelCannotTell() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 1000) { _ in 0 }
        let m = monitor(); m.addTrack("system", f)
        XCTAssertEqual(m.readPeak(track: "system"), 0)
        XCTAssertEqual(LevelMonitor.readLevel(f), 0)
    }

    func testUnreadableIsNil() {
        let m = monitor(); m.addTrack("system", "/nope/missing.wav")
        XCTAssertNil(m.readPeak(track: "system"))
    }

    func testReadsOnlyWhatIsNew() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 1000) { _ in 5000 }
        let m = monitor(); m.addTrack("system", f)
        XCTAssertEqual(m.readPeak(track: "system"), 5000)
        XCTAssertNil(m.readPeak(track: "system"), "nothing new is NOT silence")
        appendSamples(f, 1000) { _ in 0 }
        XCTAssertEqual(m.readPeak(track: "system"), 0)
    }

    func testCoversEverySample() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 10) { _ in 0 }
        let m = monitor(); m.addTrack("system", f)
        _ = m.readPeak(track: "system")
        appendSamples(f, 5000) { $0 == 2500 ? 12000 : 0 }
        XCTAssertEqual(m.readPeak(track: "system"), 12000)
    }

    func testTruncatedRewinds() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 5000) { _ in 7000 }
        let m = monitor(); m.addTrack("system", f)
        _ = m.readPeak(track: "system")
        TestWAV.write(f, sampleCount: 100) { _ in 3000 }
        XCTAssertEqual(m.readPeak(track: "system"), 3000)
    }

    func testRetargetRestartsScan() {
        let p1 = TestWAV.write(join(dir, "system.wav"), sampleCount: 5000) { _ in 0 }
        let p2 = TestWAV.write(join(dir, "system.part2.wav"), sampleCount: 5000) { _ in 6000 }
        let m = monitor(); m.addTrack("system", p1)
        XCTAssertEqual(m.readPeak(track: "system"), 0)
        m.retargetTrack("system", p2)
        XCTAssertEqual(m.tracks["system"]?.path, p2)
        XCTAssertEqual(m.readPeak(track: "system"), 6000)
    }

    func testRetargetIgnoresUnknownTrack() {
        let m = monitor(); m.retargetTrack("system", "/some/file.wav")
        XCTAssertTrue(m.tracks.isEmpty)
    }

    func testRestartedTrackLiveOnceGrowthCleared() {
        let p1 = TestWAV.write(join(dir, "system.wav"), sampleCount: 100000) { _ in 5000 }
        let p2 = TestWAV.write(join(dir, "system.part2.wav"), sampleCount: 10) { _ in 5000 }
        let m = monitor(); m.addTrack("system", p1)
        var growth: [String: TrackGrowth] = [:]
        var now = 1000.0
        let stall = SilenceDefaults.stallTimeoutMs
        _ = computeTrackHealth(tracks: m.trackPaths, trackGrowth: &growth, now: now, stallMs: stall, readSize: statSize)
        appendSamples(p1, 1000) { _ in 5000 }; now += 150
        var h = computeTrackHealth(tracks: m.trackPaths, trackGrowth: &growth, now: now, stallMs: stall, readSize: statSize)
        XCTAssertEqual(h["system"], .live)
        m.retargetTrack("system", p2)
        growth["system"] = nil
        now += 150
        _ = computeTrackHealth(tracks: m.trackPaths, trackGrowth: &growth, now: now, stallMs: stall, readSize: statSize)
        appendSamples(p2, 1000) { _ in 5000 }; now += 150
        h = computeTrackHealth(tracks: m.trackPaths, trackGrowth: &growth, now: now, stallMs: stall, readSize: statSize)
        XCTAssertEqual(h["system"], .live)
    }

    func testPollHandsPeaksAlongsideLevels() {
        let f = TestWAV.write(join(dir, "system.wav"), sampleCount: 1000) { _ in 4000 }
        var got: ([String: Double], [String: Int?])?
        let m = LevelMonitor(callback: { got = ($0, $1) }, clock: ManualClock())
        m.addTrack("system", f)
        m.poll()
        XCTAssertEqual(got?.1["system"], .some(4000))
        XCTAssertNotNil(got?.0["system"])
    }

    func testStartPollsOnTheClock() {
        let clock = ManualClock()
        var polls = 0
        let m = LevelMonitor(callback: { _, _ in polls += 1 }, intervalMs: 150, clock: clock)
        m.start(); m.start()
        clock.advance(byMs: 450)
        XCTAssertEqual(polls, 3)
        m.stop()
        clock.advance(byMs: 450)
        XCTAssertEqual(polls, 3)
        XCTAssertTrue(m.tracks.isEmpty)
    }
}

/// Port of services/silenceWatcher.test.js + silenceWatcher.integration.test.js.
final class SilenceWatcherTests: XCTestCase {
    let STALL = SilenceDefaults.stallTimeoutMs
    final class H {
        var t = 0.0
        var triggers: [Double] = []
        var resumes: [Double] = []
        var w: SilenceWatcher!
        init(mode: RecordingMode = .dual, required: Double = 1000) {
            w = SilenceWatcher(requiredSilenceMs: required, mode: mode, thresholdLevel: 0.12,
                               onTrigger: { [unowned self] in triggers.append(t) },
                               onResume: { [unowned self] in resumes.append(t) }, now: { [unowned self] in t })
        }
    }
    let SILENT: [String: Double] = ["system": 0, "mic": 0]
    let BOTH: [String: TrackHealth] = ["system": .live, "mic": .live]

    func testTriggersOnce() {
        let h = H()
        h.t = 0; h.w.update(levels: SILENT, trackHealth: BOTH); XCTAssertEqual(h.triggers.count, 0)
        h.t = 1000; h.w.update(levels: SILENT, trackHealth: BOTH); XCTAssertEqual(h.triggers.count, 1)
        h.t = 2000; h.w.update(levels: SILENT, trackHealth: BOTH); XCTAssertEqual(h.triggers.count, 1)
    }

    func testOneSideSpeakingNeverTriggers() {
        let h = H()
        for t in [0.0, 1000, 2000, 3000] { h.t = t; h.w.update(levels: ["system": 0.5, "mic": 0], trackHealth: BOTH) }
        XCTAssertEqual(h.triggers.count, 0)
    }

    func testTransientUnknownResetsStreak() {
        let h = H()
        h.t = 0; h.w.update(levels: SILENT, trackHealth: BOTH)
        h.t = 500; h.w.update(levels: SILENT, trackHealth: ["system": .unknown, "mic": .live])
        h.t = 1000; h.w.update(levels: SILENT, trackHealth: BOTH)
        XCTAssertEqual(h.triggers.count, 0)
        h.t = 2000; h.w.update(levels: SILENT, trackHealth: BOTH)
        XCTAssertEqual(h.triggers.count, 1)
    }

    func testPromptedResumeRearms() {
        let h = H()
        h.t = 0; h.w.update(levels: SILENT, trackHealth: BOTH)
        h.t = 1000; h.w.update(levels: SILENT, trackHealth: BOTH)
        XCTAssertEqual(h.w.state, .prompted)
        h.t = 1500; h.w.update(levels: ["system": 0.5, "mic": 0], trackHealth: BOTH)
        XCTAssertEqual(h.resumes.count, 1); XCTAssertEqual(h.w.state, .active)
        h.t = 2000; h.w.update(levels: SILENT, trackHealth: BOTH)
        h.t = 3000; h.w.update(levels: SILENT, trackHealth: BOTH)
        XCTAssertEqual(h.triggers.count, 2)
    }

    func testPromptedStillSilentNoRefire() {
        let h = H()
        h.t = 0; h.w.update(levels: SILENT, trackHealth: BOTH)
        h.t = 1000; h.w.update(levels: SILENT, trackHealth: BOTH)
        h.t = 9000; h.w.update(levels: SILENT, trackHealth: BOTH)
        XCTAssertEqual(h.triggers.count, 1); XCTAssertEqual(h.resumes.count, 0)
    }

    func testBareUpdateNeverTriggers() {
        let h = H()
        for t in [0.0, 1000, 2000] { h.t = t; h.w.update(levels: SILENT) }
        XCTAssertEqual(h.triggers.count, 0)
    }

    func testSystemEndedMicLiveSilentTriggers() {
        let h = H(); let hl: [String: TrackHealth] = ["system": .ended, "mic": .live]
        h.t = 0; h.w.update(levels: SILENT, trackHealth: hl)
        h.t = 1000; h.w.update(levels: SILENT, trackHealth: hl)
        XCTAssertEqual(h.triggers.count, 1)
    }

    func testSystemEndedMicSpeakingNoTrigger() {
        let h = H(); let hl: [String: TrackHealth] = ["system": .ended, "mic": .live]
        for t in [0.0, 1000, 2000] { h.t = t; h.w.update(levels: ["system": 0, "mic": 0.5], trackHealth: hl) }
        XCTAssertEqual(h.triggers.count, 0)
    }

    func testBothEndedTriggersLevelsIgnored() {
        let h = H(); let hl: [String: TrackHealth] = ["system": .ended, "mic": .ended]
        h.t = 0; h.w.update(levels: ["system": 0.9, "mic": 0.9], trackHealth: hl)
        h.t = 1000; h.w.update(levels: ["system": 0.9, "mic": 0.9], trackHealth: hl)
        XCTAssertEqual(h.triggers.count, 1)
    }

    func testSystemModeEndedTriggersUnknownNever() {
        let h = H(mode: .system)
        h.t = 0; h.w.update(levels: ["system": 0.9], trackHealth: ["system": .ended])
        h.t = 1000; h.w.update(levels: ["system": 0.9], trackHealth: ["system": .ended])
        XCTAssertEqual(h.triggers.count, 1)
        let u = H(mode: .system)
        for t in [0.0, 1000, 2000] { u.t = t; u.w.update(levels: ["system": 0], trackHealth: ["system": .unknown]) }
        XCTAssertEqual(u.triggers.count, 0)
    }

    func testLiveToEndedMidStreakKeepsStreak() {
        let h = H()
        h.t = 0; h.w.update(levels: SILENT, trackHealth: BOTH)
        h.t = 500; h.w.update(levels: SILENT, trackHealth: ["system": .ended, "mic": .live])
        XCTAssertEqual(h.triggers.count, 0)
        h.t = 1000; h.w.update(levels: SILENT, trackHealth: ["system": .ended, "mic": .live])
        XCTAssertEqual(h.triggers.count, 1)
    }

    func testClassify() {
        XCTAssertEqual(classifyTrackGrowth(TrackGrowth(status: .live, lastSize: 100, lastGrowthAt: 0), size: 200, now: 50, stallMs: STALL),
                       TrackGrowth(status: .live, lastSize: 200, lastGrowthAt: 50))
        let prev = TrackGrowth(status: .live, lastSize: 200, lastGrowthAt: 0)
        // Unchanged for less than the flush gap is a healthy track between writes.
        XCTAssertEqual(classifyTrackGrowth(prev, size: 200, now: 1000, stallMs: STALL),
                       TrackGrowth(status: .live, lastSize: 200, lastGrowthAt: 0))
        XCTAssertEqual(classifyTrackGrowth(prev, size: 200, now: SilenceDefaults.flushGapMs, stallMs: STALL),
                       TrackGrowth(status: .unknown, lastSize: 200, lastGrowthAt: 0))
        XCTAssertEqual(classifyTrackGrowth(prev, size: 200, now: STALL, stallMs: STALL).status, .ended)
        XCTAssertEqual(classifyTrackGrowth(prev, size: 200, now: STALL - 1, stallMs: STALL).status, .unknown)
        let r1 = classifyTrackGrowth(prev, size: nil, now: 1000, stallMs: STALL)
        XCTAssertEqual(r1, TrackGrowth(status: .unknown, lastSize: 200, lastGrowthAt: 0))
        XCTAssertEqual(classifyTrackGrowth(r1, size: nil, now: STALL, stallMs: STALL).status, .ended)
        XCTAssertEqual(classifyTrackGrowth(nil, size: 1000, now: 999999, stallMs: STALL), TrackGrowth(status: .live, lastSize: 1000, lastGrowthAt: 999999))
        XCTAssertEqual(classifyTrackGrowth(nil, size: 44, now: 999999, stallMs: STALL), TrackGrowth(status: .unknown, lastSize: 44, lastGrowthAt: 999999))
        XCTAssertEqual(classifyTrackGrowth(nil, size: nil, now: 999999, stallMs: STALL), TrackGrowth(status: .unknown, lastSize: 0, lastGrowthAt: 999999))
        XCTAssertEqual(classifyTrackGrowth(TrackGrowth(status: .live, lastSize: 0, lastGrowthAt: 0), size: 44, now: 10, stallMs: STALL).status, .unknown)
        let shrink = classifyTrackGrowth(prev, size: 100, now: 10, stallMs: STALL)
        XCTAssertNotEqual(shrink.status, .live); XCTAssertEqual(shrink.lastSize, 200)
    }

    func testComputeTrackHealth() {
        let tracks = ["system": "/sys", "mic": "/mic"]
        var growth: [String: TrackGrowth] = [:]
        var sizes: [String: Int64] = ["/sys": 1000, "/mic": 1000]
        var h = computeTrackHealth(tracks: tracks, trackGrowth: &growth, now: 0, stallMs: STALL, readSize: { sizes[$0] })
        XCTAssertEqual(h, ["system": .live, "mic": .live])
        XCTAssertEqual(growth["system"]?.lastGrowthAt, 0); XCTAssertEqual(growth["mic"]?.lastSize, 1000)
        sizes["/mic"] = 2000
        h = computeTrackHealth(tracks: tracks, trackGrowth: &growth, now: 1000, stallMs: STALL, readSize: { sizes[$0] })
        XCTAssertEqual(h, ["system": .live, "mic": .live], "one second without a write is a flush gap")
        sizes["/mic"] = 2500
        h = computeTrackHealth(tracks: tracks, trackGrowth: &growth, now: 5000, stallMs: STALL, readSize: { sizes[$0] })
        XCTAssertEqual(h, ["system": .unknown, "mic": .live])
        sizes["/mic"] = 3000
        h = computeTrackHealth(tracks: tracks, trackGrowth: &growth, now: STALL, stallMs: STALL, readSize: { sizes[$0] })
        XCTAssertEqual(h, ["system": .ended, "mic": .live])
        var g2: [String: TrackGrowth] = [:]
        XCTAssertEqual(computeTrackHealth(tracks: ["system": "/s"], trackGrowth: &g2, now: 0, stallMs: STALL, readSize: { _ in nil }), ["system": .unknown])
        XCTAssertEqual(computeTrackHealth(tracks: ["system": "/s"], trackGrowth: &g2, now: STALL, stallMs: STALL, readSize: { _ in nil }), ["system": .ended])
    }

    func replayIncident(_ derive: (TrackHealth, TrackHealth) -> [String: TrackHealth]) -> [Double] {
        let h = H(required: 300000)
        var sys: TrackGrowth?, mic: TrackGrowth?
        var t = 0.0
        while t <= 1080000 {
            h.t = t
            let systemSize = Int64(1000 + 32 * min(t, 600000))
            let micSize = Int64(1000 + 32 * t)
            sys = classifyTrackGrowth(sys, size: systemSize, now: t, stallMs: STALL)
            mic = classifyTrackGrowth(mic, size: micSize, now: t, stallMs: STALL)
            h.w.update(levels: ["system": 0, "mic": t < 600000 ? 0.5 : 0], trackHealth: derive(sys!.status, mic!.status))
            t += 30000
        }
        return h.triggers
    }

    func testIncidentReplayOldLogicNeverFires() {
        XCTAssertEqual(replayIncident { s, m in s == .live && m == .live ? ["system": .live, "mic": .live] : ["system": .unknown, "mic": .unknown] }.count, 0)
    }

    func testIncidentReplayNewLogicFiresOnce() {
        XCTAssertEqual(replayIncident { ["system": $0, "mic": $1] }.count, 1)
    }

    // --- integration over real files ---

    final class Rig {
        var tracks: [String: String] = [:]
        let h: H
        var growth: [String: TrackGrowth] = [:]
        let stallMs: Double
        init(dir: String, mode: RecordingMode = .dual, stallMs: Double = 1000) {
            self.stallMs = stallMs
            h = H(mode: mode, required: 1000)
            tracks["system"] = join(dir, "system.wav")
            if mode == .dual { tracks["mic"] = join(dir, "mic.wav") }
            for p in tracks.values { FileManager.default.createFile(atPath: p, contents: Data(count: 44 + 3200)) }
        }
        func grow(_ name: String) {
            let fh = FileHandle(forWritingAtPath: tracks[name]!)!; fh.seekToEndOfFile(); fh.write(Data(count: 3200)); try? fh.close()
        }
        func poll(_ levels: [String: Double]) {
            let health = computeTrackHealth(tracks: tracks, trackGrowth: &growth, now: h.t, stallMs: stallMs, flushGapMs: 0, readSize: statSize)
            h.w.update(levels: levels, trackHealth: health)
        }
    }

    func testIntegrationSystemStallsMicSilentFiresOnce() {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let r = Rig(dir: dir)
        r.h.t = 0; r.grow("system"); r.grow("mic"); r.poll(["system": 0, "mic": 0.5])
        r.h.t = 500; r.grow("system"); r.grow("mic"); r.poll(["system": 0, "mic": 0.5])
        r.h.t = 1000; r.grow("mic"); r.poll(SILENT)
        r.h.t = 1400; r.grow("mic"); r.poll(SILENT)
        XCTAssertEqual(r.h.triggers.count, 0)
        r.h.t = 1500; r.grow("mic"); r.poll(SILENT)
        r.h.t = 2000; r.grow("mic"); r.poll(SILENT)
        XCTAssertEqual(r.h.triggers.count, 0)
        r.h.t = 2500; r.grow("mic"); r.poll(SILENT)
        XCTAssertEqual(r.h.triggers.count, 1)
    }

    func testIntegrationStalledSystemMicSpeakingNeverFires() {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let r = Rig(dir: dir)
        r.h.t = 0; r.grow("system"); r.grow("mic"); r.poll(["system": 0, "mic": 0.5])
        for t in [1000.0, 1500, 2000, 3000, 4000] { r.h.t = t; r.grow("mic"); r.poll(["system": 0, "mic": 0.5]) }
        XCTAssertEqual(r.h.triggers.count, 0)
    }

    func testIntegrationSystemFileVanishes() {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let r = Rig(dir: dir)
        r.h.t = 0; r.grow("system"); r.grow("mic"); r.poll(["system": 0, "mic": 0.5])
        try? FileManager.default.removeItem(atPath: r.tracks["system"]!)
        r.h.t = 500; r.grow("mic"); r.poll(SILENT); XCTAssertEqual(r.h.triggers.count, 0)
        r.h.t = 1000; r.grow("mic"); r.poll(SILENT)
        r.h.t = 1500; r.grow("mic"); r.poll(SILENT); XCTAssertEqual(r.h.triggers.count, 0)
        r.h.t = 2000; r.grow("mic"); r.poll(SILENT); XCTAssertEqual(r.h.triggers.count, 1)
    }

    func testIntegrationBothStall() {
        let dir = makeTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let r = Rig(dir: dir)
        r.h.t = 0; r.grow("system"); r.grow("mic"); r.poll(["system": 0.5, "mic": 0.5])
        r.h.t = 1000; r.poll(["system": 0.5, "mic": 0.5])
        r.h.t = 1500; r.poll(["system": 0.5, "mic": 0.5]); XCTAssertEqual(r.h.triggers.count, 0)
        r.h.t = 2000; r.poll(["system": 0.5, "mic": 0.5]); XCTAssertEqual(r.h.triggers.count, 1)
    }

    // --- the real write timing (the 27-hour recording, 2026-12-23) ---

    /// Drive the watcher as the app does: a 150 ms poll over a mic file that
    /// sox flushes in 8192-byte blocks (256 ms at 16 kHz 16-bit mono), so about
    /// two polls in five see no growth. Every earlier test grew both files on
    /// every poll, which is why none of them saw the streak restart for ever.
    func triggersWithRealWrites(minutes: Double, requiredMinutes: Double = 5, stallMicAtMs: Double? = nil) -> [Double] {
        let h = H(required: requiredMinutes * 60_000)
        var growth: [String: TrackGrowth] = [:]
        var t = 0.0
        while t <= minutes * 60_000 {
            h.t = t
            let micT = min(t, stallMicAtMs ?? .infinity)
            let sizes: [String: Int64] = ["/system": 44 + Int64(32 * t),
                                          "/mic": 44 + Int64(32 * micT) / 8192 * 8192]
            let health = computeTrackHealth(tracks: ["system": "/system", "mic": "/mic"], trackGrowth: &growth, now: t,
                                            stallMs: STALL, readSize: { sizes[$0] })
            h.w.update(levels: SILENT, trackHealth: health)
            t += 150
        }
        return h.triggers
    }

    func testRealWriteTimingTriggersAtFiveMinutes() throws {
        let fired = triggersWithRealWrites(minutes: 10)
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(try XCTUnwrap(fired.first), 300_000, accuracy: 2_000)
    }

    func testTheChimeDoesNotAnswerThePrompt() {
        var t = 0.0, resumes = 0
        let w = SilenceWatcher(requiredSilenceMs: 1000, resumeGuardMs: 3000, onResume: { resumes += 1 }, now: { t })
        w.update(levels: SILENT, trackHealth: BOTH)
        t = 1000; w.update(levels: SILENT, trackHealth: BOTH)
        XCTAssertEqual(w.state, .prompted)
        t = 2500; w.update(levels: ["system": 0, "mic": 0.6], trackHealth: BOTH)
        XCTAssertEqual(resumes, 0)
        t = 4000; w.update(levels: ["system": 0, "mic": 0.6], trackHealth: BOTH)
        XCTAssertEqual(resumes, 1)
    }

    func testAMicThatReallyStallsStillPausesTheCount() {
        // Stalled at 4 min: past the flush gap it is unknown, then ended after
        // 120 s, and only then does the count start again.
        XCTAssertEqual(triggersWithRealWrites(minutes: 10.5, stallMicAtMs: 240_000).count, 0)
        XCTAssertEqual(triggersWithRealWrites(minutes: 11.5, stallMicAtMs: 240_000).count, 1)
    }
}
