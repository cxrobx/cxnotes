import XCTest
import CXNotesKit
@testable import CXNotesRecording

/// Port of services/callCapture.test.js (invariant #26).
final class CallCaptureTests: XCTestCase {
    typealias C = CallCapture
    func segment(file: String = "call.1.wav", sampleRate: Double = 24000, start: Double = 1_000_000, end: Double = 1_010_000,
                 frames: Double = 240000, peak: Double = 9000) -> CallSegment {
        CallSegment(index: 1, file: file, sampleRate: sampleRate, startEpochMs: start, endEpochMs: end, frames: frames, peak: peak, endReason: "call-ended")
    }

    func testArgsAndEvents() {
        XCTAssertEqual(C.buildCallArgs("/s"), ["/s"])
        XCTAssertEqual(C.buildCallArgs("/s", pollMs: 100), ["/s", "--poll-ms", "100"])
        XCTAssertEqual(C.parseCallEvent(#"{"event":"ready","pollMs":250}"#), ["event": "ready", "pollMs": 250])
        XCTAssertNil(C.parseCallEvent("[call-audio-tap] hello"))
        XCTAssertNil(C.parseCallEvent(#"{"no":"event"}"#))
        XCTAssertNil(C.parseCallEvent("{broken"))
    }

    func testCallManifestDropsMalformed() {
        let good = segment().json
        var traversal = good; traversal["file"] = "../../etc/passwd"
        var zeroRate = good; zeroRate["sampleRate"] = 0
        var badStart = good; badStart["startEpochMs"] = "soon"
        let text = JSONValue.object(["version": 1, "segments": [good, traversal, zeroRate, badStart, .null]]).serializedString()
        let parsed = C.parseCallManifest(text)
        XCTAssertEqual(parsed.count, 1); XCTAssertEqual(parsed[0].file, "call.1.wav")
        XCTAssertEqual(C.parseCallManifest(""), []); XCTAssertEqual(C.parseCallManifest("{not json"), [])
        XCTAssertEqual(C.parseCallManifest(#"{"segments":"no"}"#), [])
    }

    func testGateNoSegmentsEmptyPlan() {
        XCTAssertEqual(C.planCallMix(segments: [], micAudioStartMs: 1), [])
        XCTAssertEqual(C.planCallMix(segments: nil, micAudioStartMs: 1), [])
        let silent = segment(peak: 0), lsb = segment(peak: Double(AudioProcessing.silencePeakThreshold - 1)), empty = segment(frames: 0)
        XCTAssertEqual(C.planCallMix(segments: [silent, lsb, empty], micAudioStartMs: 999_000), [])
        XCTAssertEqual(C.planCallMix(segments: [segment()], micAudioStartMs: .nan), [])
    }

    func testEmptyPlanTouchesNothing() async {
        var renames = 0, sox = 0
        let r = await C.mixCallAudio(sessionDir: "/s", systemFile: "/s/system.wav", plan: [],
                                     runSox: { _ in sox += 1 }, rename: { _, _ in renames += 1 })
        XCTAssertFalse(r.mixed); XCTAssertEqual(sox, 0); XCTAssertEqual(renames, 0)
    }

    func testPlacement() {
        let p = C.planCallMix(segments: [segment(start: 1_012_345)], micAudioStartMs: 1_000_000)[0]
        XCTAssertEqual(p.offsetMs, 12345); XCTAssertEqual(p.trimHeadMs, 0); XCTAssertEqual(p.file, "call.1.wav")
        let q = C.planCallMix(segments: [segment(start: 998_000)], micAudioStartMs: 1_000_000)[0]
        XCTAssertEqual(q.offsetMs, 0); XCTAssertEqual(q.trimHeadMs, 2000)
        let plans = C.planCallMix(segments: [segment(file: "call.1.wav", start: 1_005_000),
                                             segment(file: "call.2.wav", start: 1_060_000, peak: 0),
                                             segment(file: "call.3.wav", start: 1_120_000)], micAudioStartMs: 1_000_000)
        XCTAssertEqual(plans.map(\.file), ["call.1.wav", "call.3.wav"]); XCTAssertEqual(plans.map(\.offsetMs), [5000, 120000])
    }

    func testRate() {
        XCTAssertEqual(C.effectiveSampleRate(segment(sampleRate: 48000, frames: 480_000)), 48000)
        XCTAssertEqual(C.effectiveSampleRate(segment(sampleRate: 48000, frames: 240_000)), 24000)
        XCTAssertEqual(C.effectiveSampleRate(segment(sampleRate: 48000, end: 1_000_500, frames: 12_000)), 48000)
        var header = Data(count: 44)
        header = C.withSampleRate(header, 48000)
        let fixed = C.withSampleRate(header, 24000)
        XCTAssertEqual(fixed.readUInt32LE(at: 24), 24000); XCTAssertEqual(fixed.readUInt32LE(at: 28), 48000)
        XCTAssertEqual(header.readUInt32LE(at: 24), 48000)
    }

    func testSoxArgs() {
        XCTAssertEqual(C.segmentPrepArgs("in.wav", "out.wav", offsetMs: 12345, trimHeadMs: 0),
                       ["-D", "in.wav", "-r", "16000", "-b", "16", "-c", "1", "out.wav", "trim", "0.000", "pad", "12.345"])
        XCTAssertEqual(C.mixArgs("system.wav", ["a.wav", "b.wav"], "out.wav"),
                       ["-D", "-m", "-v", "1", "system.wav", "-v", "1", "a.wav", "-v", "1", "b.wav", "out.wav"])
    }

    func tmpSession() -> String {
        let dir = makeTempDir("cxnotes-call-")
        FS.writeText("SCK", to: join(dir, "system.wav"))
        FileManager.default.createFile(atPath: join(dir, "call.1.wav"), contents: Data(count: 44))
        return dir
    }
    static func lastPath(_ a: [String]) -> String { a[1] == "-m" ? a.last! : a[8] }
    let plan1 = [CallMixPlan(file: "call.1.wav", offsetMs: 0, trimHeadMs: 0, sampleRate: 24000, headerRate: 24000)]

    func testSuccessfulMix() async {
        let dir = tmpSession()
        let r = await C.mixCallAudio(sessionDir: dir, systemFile: join(dir, "system.wav"), plan: plan1,
                                     runSox: { FS.writeText("OUT", to: Self.lastPath($0)) })
        XCTAssertTrue(r.mixed, r.reason ?? "")
        XCTAssertEqual(FS.readText(join(dir, C.sckOriginal)), "SCK")
        XCTAssertEqual(FS.readText(join(dir, "system.wav")), "OUT")
        XCTAssertEqual(FS.list(dir).sorted(), ["call.1.wav", "system.sck.wav", "system.wav"])
    }

    func testFailedSoxLeavesSystem() async {
        let dir = tmpSession()
        let r = await C.mixCallAudio(sessionDir: dir, systemFile: join(dir, "system.wav"), plan: plan1,
                                     runSox: { _ in throw CXNotesError("sox exploded") })
        XCTAssertFalse(r.mixed); XCTAssertTrue(r.reason!.contains("sox exploded"))
        XCTAssertEqual(FS.readText(join(dir, "system.wav")), "SCK")
        XCTAssertFalse(FS.exists(join(dir, C.sckOriginal)))
    }

    func testFailedFinalRenamePutsOriginalBack() async {
        let dir = tmpSession()
        var n = 0
        let r = await C.mixCallAudio(sessionDir: dir, systemFile: join(dir, "system.wav"), plan: plan1,
                                     runSox: { FS.writeText("OUT", to: Self.lastPath($0)) },
                                     rename: { a, b in n += 1; if n == 2 { throw CXNotesError("disk full") }; try renameFile(a, b) })
        XCTAssertFalse(r.mixed)
        XCTAssertEqual(FS.readText(join(dir, "system.wav")), "SCK")
    }

    func testCorrectedRateOnCopy() async {
        let dir = tmpSession()
        FileManager.default.createFile(atPath: join(dir, "call.1.wav"), contents: C.withSampleRate(Data(count: 44), 48000))
        var prepInput: UInt32?
        _ = await C.mixCallAudio(sessionDir: dir, systemFile: join(dir, "system.wav"),
                                 plan: [CallMixPlan(file: "call.1.wav", offsetMs: 0, trimHeadMs: 0, sampleRate: 24000, headerRate: 48000)],
                                 runSox: { a in
                                     if a[1] != "-m" { prepInput = FileManager.default.contents(atPath: a[1])!.readUInt32LE(at: 24) }
                                     FS.writeText("OUT", to: Self.lastPath(a))
                                 })
        XCTAssertEqual(prepInput, 24000)
        XCTAssertEqual(FileManager.default.contents(atPath: join(dir, "call.1.wav"))!.readUInt32LE(at: 24), 48000)
    }

    func testRealSoxCallLandsAtOffsetOthersUntouched() async throws {
        let sox = try soxOrSkip()
        let dir = makeTempDir("cxnotes-call-sox-")
        let systemFile = join(dir, "system.wav")
        _ = try await ProcessRunner.run(sox, ["-n", "-r", "16000", "-b", "16", "-c", "1", systemFile, "synth", "4", "sine", "300", "vol", "0.1"])
        _ = try await ProcessRunner.run(sox, ["-n", "-r", "24000", "-b", "16", "-c", "1", join(dir, "call.1.wav"), "synth", "1", "sine", "440", "vol", "0.5"])
        let before = TestWAV.samples(systemFile)
        let r = await C.mixCallAudio(sessionDir: dir, systemFile: systemFile,
                                     plan: [CallMixPlan(file: "call.1.wav", offsetMs: 2000, trimHeadMs: 0, sampleRate: 24000, headerRate: 24000)])
        XCTAssertTrue(r.mixed, r.reason ?? "")
        let after = TestWAV.samples(systemFile)
        XCTAssertEqual(after.count, before.count)
        let differing = (0..<after.count).filter { after[$0] != before[$0] }.map { Double($0) / 16000 }
        XCTAssertGreaterThan(differing.count, 15000)
        XCTAssertGreaterThanOrEqual(differing.first ?? 0, 1.99)
        XCTAssertLessThan(differing.last ?? 9, 3.0)
        XCTAssertEqual(TestWAV.samples(join(dir, C.sckOriginal)), before)
    }

    // --- the session ---

    func sessionWith(clock: ManualClock = ManualClock()) -> (CallCaptureSession, FakeCaptureHelpers, () -> [HelperHandle]) {
        let h = FakeCaptureHelpers()
        var registered: [HelperHandle] = []
        let text = JSONValue.object(["version": 1, "segments": [segment().json]]).serializedString()
        let s = CallCaptureSession(helpers: h, clock: clock, readFile: { _ in text }, onSpawn: { registered.append($0) })
        return (s, h, { registered })
    }

    func testMissingHelperNeverSpawns() {
        let (s, h, _) = sessionWith(); h.available = []
        let r = s.start("/s")
        XCTAssertFalse(r.started); XCTAssertEqual(r.status, "unavailable"); XCTAssertTrue(h.started.isEmpty)
    }

    func testSpawnThrowsIsReported() {
        let (s, h, _) = sessionWith(); h.startError = CXNotesError("EACCES")
        let r = s.start("/s")
        XCTAssertFalse(r.started); XCTAssertTrue(r.reason!.contains("EACCES"))
    }

    func testRegisteredForDrain() {
        let (s, h, reg) = sessionWith(); s.start("/s")
        XCTAssertEqual(reg().count, 1); XCTAssertTrue(reg()[0] === h.started[0])
        XCTAssertEqual(h.started[0].kind, .callTap); XCTAssertEqual(h.started[0].arguments, ["/s"])
    }

    func testEventsMoveStatusSilentTapWarns() {
        var warnings: [String] = []
        let (s, h, _) = sessionWith(); s.start("/s", warningCallback: { warnings.append($0) })
        let p = h.started[0]
        p.stdout(#"{"event":"ready"}"#); XCTAssertEqual(s.status, "watching")
        p.stdout(#"{"event":"segment-start","index":1}"#); XCTAssertEqual(s.status, "capturing")
        p.stdout(#"{"event":"silent-tap","index":1}"#)
        XCTAssertEqual(warnings.count, 1); XCTAssertTrue(warnings[0].contains("System Audio Recording"))
        p.stdout(#"{"event":"segment-end","index":1}"#); XCTAssertEqual(s.status, "watching")
    }

    func testStopTerminatesAndReturnsSegments() async {
        let (s, h, _) = sessionWith(); s.start("/s")
        let sum = await s.stop()
        XCTAssertEqual(h.started[0].signals, ["SIGTERM"])
        XCTAssertEqual(sum.status, "stopped"); XCTAssertEqual(sum.segments.count, 1)
    }

    func testHungHelperIsKilledAndStopResolves() async {
        let clock = ManualClock()
        let (s, h, _) = sessionWith(clock: clock); s.start("/s")
        h.started[0].exitOnTerminate = nil
        h.started[0].exitOnKill = nil
        let t = Task { await s.stop() }
        while clock.pendingCount == 0 { try? await Task.sleep(nanoseconds: 2_000_000) }
        clock.advance(byMs: C.callStopGraceMs)
        let sum = await t.value
        XCTAssertEqual(h.started[0].signals, ["SIGTERM", "SIGKILL"])
        XCTAssertEqual(sum.segments.count, 1)
    }

    func testStopWithNothingRunning() async {
        let (s, h, _) = sessionWith(); h.available = []
        s.start("/s")
        let sum = await s.stop()
        XCTAssertEqual(sum.status, "unavailable")
    }

    func testRestartForgetsLastSession() {
        let (s, h, _) = sessionWith()
        s.start("/a"); h.started[0].stdout(#"{"event":"ready"}"#)
        s.start("/b")
        XCTAssertEqual(s.sessionDir, "/b"); XCTAssertTrue(s.events.isEmpty)
        h.started[0].stdout(#"{"event":"ready"}"#)
        XCTAssertTrue(s.events.isEmpty, "the old helper's events do not land on the new session")
    }

    func testExit69IsUnavailable() {
        let (s, h, _) = sessionWith(); s.start("/s")
        h.started[0].exit(CaptureHelperKind.exitUnavailable)
        XCTAssertEqual(s.status, "unavailable")
    }
}
