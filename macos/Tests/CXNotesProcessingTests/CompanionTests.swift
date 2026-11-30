import CXNotesKit
import Foundation
import XCTest
@testable import CXNotesProcessing

/// Ports of `services/companionCoverage.test.js`, `services/transcriber.test.js`
/// and `services/transcriber.companion.test.js` (gotcha #23).
final class CompanionCoverageTests: XCTestCase {
    // A two-person call on the companion clock: the other side's turns, and the
    // gaps between them where the mic owner speaks. Irregular on purpose.
    static let theirTurns: [(Double, Double)] = [(0, 38), (47, 61), (70, 96), (104, 117), (127, 160), (168, 181), (190, 222), (231, 240)]
    static let ownTurnsCompanion: [(Double, Double)] = [(39.5, 45), (62.5, 68.5), (97, 102.5), (118, 125.5), (161.5, 166.5), (182, 188.5), (223, 229.5)]

    let meetingSegments = theirTurns.map { CompanionSegment(text: "", source: "meeting", timestamp: $0.0, duration: $0.1 - $0.0) }
    var meetingIntervals: [SpeechInterval] { meetingSegments.map { SpeechInterval(start: $0.timestamp, end: $0.timestamp + $0.duration!) } }
    func ownRegionsAt(_ offset: Double) -> [SpeechInterval] {
        Self.ownTurnsCompanion.map { SpeechInterval(start: $0.0 - offset, end: $0.1 - offset) }
    }
    func talkOver() -> [SpeechInterval] { stride(from: 0.0, to: 200, by: 8).map { SpeechInterval(start: $0, end: $0 + 7) } }

    func testEstimateOffsetFindsTheOneOffset() {
        let fit = CompanionCoverage.estimateOffset(ownRegions: ownRegionsAt(30), companionMeetingTurns: meetingIntervals, minOffset: 0, maxOffset: 90)
        XCTAssertTrue(fit.accepted, fit.reason)
        XCTAssertLessThanOrEqual(abs((fit.offsetSec ?? 99) - 30), 1)
    }

    func testEstimateOffsetRefusesTalkOver() {
        let fit = CompanionCoverage.estimateOffset(ownRegions: talkOver(), companionMeetingTurns: meetingIntervals, minOffset: 0, maxOffset: 60)
        XCTAssertFalse(fit.accepted)
        XCTAssertMatches(fit.reason, "poor fit|ambiguous")
    }

    func testEstimateOffsetRefusesAPeriodicCall() {
        var theirs: [SpeechInterval] = [], own: [SpeechInterval] = []
        for t in stride(from: 0.0, to: 400, by: 20) {
            theirs.append(SpeechInterval(start: t, end: t + 14)); own.append(SpeechInterval(start: t + 15, end: t + 19))
        }
        let fit = CompanionCoverage.estimateOffset(ownRegions: own, companionMeetingTurns: theirs, minOffset: -30, maxOffset: 30)
        XCTAssertFalse(fit.accepted)
        XCTAssertMatches(fit.reason, "ambiguous")
    }

    func testTooLittleOwnSpeechIsNotFitted() {
        let fit = CompanionCoverage.estimateOffset(ownRegions: [SpeechInterval(start: 1, end: 5)], companionMeetingTurns: meetingIntervals, minOffset: 0, maxOffset: 10)
        XCTAssertFalse(fit.accepted)
        XCTAssertMatches(fit.reason, "too little own speech")
    }

    func testOffsetWindow() {
        let companionStartedAt = "2026-09-25T14:01:16.555Z", rec = "2026-09-25T14:10:14.979Z"
        let exact = CompanionCoverage.offsetWindow(companionStartedAt: companionStartedAt, recordingStartTime: rec,
                                                   micTrim: ["trimmed": true, "edge": "trailing", "leadingSec": 0, "savedBytes": 999])
        XCTAssertTrue(exact.priorExact)
        XCTAssertLessThan(abs((exact.prior ?? 0) - 538.424), 0.01)
        // The 09-25 manifest: 102.9 s trimmed from both ends, split unknown.
        let old = CompanionCoverage.offsetWindow(companionStartedAt: companionStartedAt, recordingStartTime: rec,
                                                 micTrim: ["trimmed": true, "savedBytes": 3291970])
        XCTAssertFalse(old.priorExact)
        XCTAssertTrue(old.minOffset < 538.424 && old.maxOffset > 538.424 + 102.8)
        XCTAssertFalse(CompanionCoverage.offsetWindow(companionStartedAt: nil, recordingStartTime: rec, micTrim: .null).priorExact)
    }

    func testDecideTheNineTwentyFiveShape() {
        let d = CompanionCoverage.decideCompanionPath(segments: meetingSegments, micSilent: false, ownRegions: ownRegionsAt(30),
                                                      window: OffsetWindow(minOffset: 0, maxOffset: 90, priorExact: false))
        XCTAssertEqual(d.decision, "companion+own-mic", d.reason)
        XCTAssertLessThanOrEqual(abs((d.offsetSec ?? 99) - 30), 1)
        XCTAssertEqual(d.companionMicLines, 0)
    }

    func testDecideNoMicLinesNoClockMatchIsOwn() {
        let d = CompanionCoverage.decideCompanionPath(segments: meetingSegments, micSilent: false, ownRegions: talkOver(),
                                                      window: OffsetWindow(minOffset: 0, maxOffset: 60, priorExact: false))
        XCTAssertEqual(d.decision, "own", d.reason)
    }

    func testDecideACompanionCarryingTheMicSideIsTrusted() {
        let micLines = Self.ownTurnsCompanion.map { CompanionSegment(text: "", source: "mic", timestamp: $0.0, duration: $0.1 - $0.0) }
        let d = CompanionCoverage.decideCompanionPath(segments: meetingSegments + micLines, micSilent: false, ownRegions: ownRegionsAt(30),
                                                      window: OffsetWindow(minOffset: 25, maxOffset: 35, priorExact: true))
        XCTAssertEqual(d.decision, "companion", d.reason)
    }

    func testSilentOwnMicNeverOverridesTheCompanion() {
        let d = CompanionCoverage.decideCompanionPath(segments: meetingSegments, micSilent: true, ownRegions: [],
                                                      window: OffsetWindow(minOffset: 0, maxOffset: 1, priorExact: true))
        XCTAssertEqual(d.decision, "companion")
    }

    func testFindMicGapsMinutePlusWithOwnSpeech() {
        let lines = [SpeechInterval(start: 5, end: 10), SpeechInterval(start: 30, end: 36), SpeechInterval(start: 50, end: 55)]
        let own = stride(from: 5.0, to: 200, by: 20).map { SpeechInterval(start: $0, end: $0 + 6) }
        let g = CompanionCoverage.findMicGaps(companionMicLines: lines, ownRegions: own, offsetSec: 0, spanEnd: 200)
        XCTAssertEqual(g.gaps.count, 1)
        XCTAssertTrue(g.gaps[0].start >= 55 && g.gaps[0].end >= 200)
        XCTAssertGreaterThanOrEqual(g.uncoveredSpeechSec, 10)
    }

    func testShortPausesAreNotGaps() {
        let both = stride(from: 0.0, to: 300, by: 40).map { SpeechInterval(start: $0, end: $0 + 6) }
        XCTAssertEqual(CompanionCoverage.findMicGaps(companionMicLines: both, ownRegions: both, offsetSec: 0, spanEnd: 300).gaps.count, 0)
    }

    func testRegionsFromFrameLevels() {
        var db = [Double](repeating: -60, count: 1000)
        for i in 100..<300 { db[i] = -30 } // 6 s at 30 ms frames
        for i in 500..<520 { db[i] = -30 } // 0.6 s
        let regions = CompanionCoverage.regionsFromFrameLevels(db, frameSec: 0.03)
        XCTAssertEqual(regions.count, 2)
        XCTAssertLessThan(abs(regions[0].start - 3), 0.05)
        XCTAssertLessThan(abs(regions[0].end - 9), 0.05)
    }

    func testSpeechRegionsFromAWav() throws {
        let file = join(makeTempDir(), "mic.wav")
        writeTestWav(file, seconds: 20, loudAt: { ($0 >= 2 && $0 < 6) || ($0 >= 12 && $0 < 15) })
        let regions = try XCTUnwrap(CompanionCoverage.speechRegionsFromWav(file))
        XCTAssertEqual(regions.count, 2)
        XCTAssertLessThan(abs(regions[0].start - 2), 0.1)
        XCTAssertNil(CompanionCoverage.speechRegionsFromWav("/no/such.wav"))
    }

    func testDecisionJsonCarriesTheJsKeys() {
        let d = CompanionCoverage.decideCompanionPath(segments: meetingSegments, micSilent: true, ownRegions: [],
                                                      window: OffsetWindow(minOffset: 0, maxOffset: 1, priorExact: true))
        XCTAssertEqual(d.json, ["decision": "companion", "reason": "own mic.wav is silent", "offsetSec": nil,
                                "companionMicLines": 0, "ownSpeechSec": 0])
    }
}

final class CompanionTranscriptTests: XCTestCase {
    func testConvertsToTheWhisperAndMergerShapes() {
        let segs = [CompanionSegment(text: "Say \"hi\"", source: "meeting", timestamp: 1.2345, duration: 2),
                    CompanionSegment(text: "Me too", source: "mic", timestamp: 0.5, duration: nil)]
        XCTAssertEqual(CompanionTranscript.convertToCSV(segs, sourceFilter: "meeting"), "start,end,text\n1235,3234,\"Say \"\"hi\"\"\"\n")
        XCTAssertEqual(CompanionTranscript.convertToMerged(segs), "[00:00 - 00:10] Me: Me too\n[00:01 - 00:03] Remote: Say \"hi\"\n")
        XCTAssertEqual(CompanionTranscript.convertToMerged([]), "(No transcript entries found)\n")
        let shifted = CompanionTranscript.shiftEntries([TranscriptEntry(start: 1000, end: 2000, text: "x")], offsetSec: -1.5)
        XCTAssertEqual(shifted, [TranscriptEntry(start: 0, end: 500, text: "x")], "clamped to the companion's zero")
    }

    func testStalePresenceIsIgnored() {
        let home = makeTempDir()
        FS.writeText("{\"app\":\"meeting-copilot\",\"pid\":424242,\"transcriptFile\":\"/x\"}", to: join(home, ".meeting-shared", "active-session.json"))
        XCTAssertNil(CompanionTranscript(home: home, isAlive: { _ in false }).checkForProvider())
        XCTAssertEqual(CompanionTranscript(home: home, isAlive: { _ in true }).checkForProvider()?.app, "meeting-copilot")
    }
}

final class TranscriberTests: XCTestCase {
    func testParakeetCommandPrefersTheInstalledTool() {
        XCTAssertEqual(Transcriber.parakeetCommand(installed: "/u/.local/bin/parakeet-mlx", uvx: "/u/.local/bin/uvx"),
                       ParakeetCommand(cmd: "/u/.local/bin/parakeet-mlx", prefix: []))
    }

    func testParakeetCommandFallsBackToUvx() {
        XCTAssertEqual(Transcriber.parakeetCommand(installed: nil, uvx: "/u/.local/bin/uvx"),
                       ParakeetCommand(cmd: "/u/.local/bin/uvx", prefix: ["parakeet-mlx"]))
    }

    func testParakeetCommandIsNilWhenNeitherIsAvailable() {
        XCTAssertNil(Transcriber.parakeetCommand(installed: nil, uvx: nil))
    }

    func testWhisperHelpers() {
        XCTAssertEqual(Transcriber.whisperTimeoutMs(0), 5 * 60 * 1000)
        XCTAssertEqual(Transcriber.whisperTimeoutMs(1024), 10 * 60 * 1000, "one step is already more than the floor")
        XCTAssertEqual(Transcriber.whisperTimeoutMs(50 * 1024 * 1024), 30 * 60 * 1000)
        XCTAssertEqual(Transcriber.whisperArgs(modelPath: "m", wavPath: "w", prefix: "p", outputCsv: true),
                       ["-m", "m", "-f", "w", "-otxt", "-of", "p", "--print-progress", "--language", "en", "--threads", "4", "--processors", "2", "-ocsv"])
        XCTAssertEqual(Transcriber.parseWhisperProgress("progress = 10%\nprogress =  45%\n"), 45)
        XCTAssertNil(Transcriber.parseWhisperProgress("nothing"))
    }

    func testModelSearchFindsTheAppSupportModelFirstAfterVoiceInk() throws {
        let home = makeTempDir()
        let t = Transcriber(home: home, bundledResourcesDir: nil, devRepoDir: nil, exists: { $0.hasSuffix("models/ggml-base.en.bin") })
        XCTAssertEqual(try t.findWhisperModel(), join(home, "Library/Application Support/CXNotes/models/ggml-base.en.bin"))
        let none = Transcriber(home: home, bundledResourcesDir: nil, devRepoDir: nil, exists: { _ in false })
        XCTAssertThrowsError(try none.findWhisperBinary()) { XCTAssertMatches($0.localizedDescription, "brew install whisper-cpp") }
        XCTAssertEqual(none.verifyInstallation().installed, false)
        XCTAssertMatches(none.verifyInstallation().error, "whisper.cpp not found")
    }

    /// The 2026-09-25 shape, end to end through `transcribeSession`: Meeting
    /// Copilot's shared transcript holds only the other side, while CXNotes'
    /// own mic.wav holds the owner's speech.
    func testCompanionWithoutAMicSideMergesOwnMicOnTheCompanionClock() async throws {
        let home = makeTempDir("cxnotes-companion-")
        let offset = 30.0
        let startedAt = "2026-09-25T14:01:16.555Z"
        let shared = join(home, ".meeting-shared")
        let transcriptFile = join(shared, "live-transcript.jsonl")
        let lines = CompanionCoverageTests.theirTurns.enumerated().map { i, t in
            JSONValue.object(["id": .string("m\(i)"), "text": .string("They said \(i)"), "source": "meeting", "label": "[Meeting]",
                              "timestamp": .number(t.0), "duration": .number(t.1 - t.0), "wordCount": 3]).serializedString(pretty: false)
        }
        FS.writeText(lines.joined(separator: "\n") + "\n", to: transcriptFile)
        FS.writeText(JSONValue.object(["app": "meeting-copilot", "pid": .number(Double(getpid())), "transcriptFile": .string(transcriptFile),
                                       "startedAt": .string(startedAt)]).serializedString(), to: join(shared, "active-session.json"))

        let outputDir = join(home, "out")
        let sessionDir = join(outputDir, "recordings", "s1_session")
        let own = CompanionCoverageTests.ownTurnsCompanion.map { ($0.0 - offset, $0.1 - offset) }
        writeTestWav(join(sessionDir, "mic.wav"), seconds: 215, loudAt: { t in own.contains { t >= $0.0 && t < $0.1 } })
        writeTestWav(join(sessionDir, "system.wav"), seconds: 5, loudAt: { _ in true })
        let start = jsParseDate(startedAt)!.addingTimeInterval(offset)
        JSONFile.write(["sessionId": "s1", "startTime": .string(jsISOString(start)),
                        "tracks": ["system": ["file": "system.wav", "label": "Sean"],
                                   "mic": ["file": "mic.wav", "label": "Chris", "silent": false,
                                           "silenceTrimmed": ["trimmed": true, "edge": "trailing", "leadingSec": 0, "savedBytes": 0]]]],
                       to: join(sessionDir, "manifest.json"))

        // Stands in for Parakeet: one line per own turn, on the mic.wav clock.
        let transcribeImpl: TranscribeFn = { _, _, _, prefix, _ in
            let rows = ["start,end,text"] + own.enumerated().map { i, t in "\(jsNumber(t.0 * 1000)),\(jsNumber(t.1 * 1000)),\"I said \(i)\"" }
            FS.writeText(rows.joined(separator: "\n") + "\n", to: "\(prefix!).csv")
            return "\(prefix!).csv"
        }
        let t = Transcriber(home: home, bundledResourcesDir: nil, devRepoDir: nil)
        let result = try await t.transcribeSession(sessionDir: sessionDir, outputDir: outputDir, useSharedTranscript: true, transcribeImpl: transcribeImpl)
        let merged = FS.readText(result.mergedTranscript) ?? ""
        XCTAssertMatches(merged, "Chris: I said 0", "the owner's side is in the transcript")
        XCTAssertMatches(merged, "Sean: They said 0", "the other side is still the companion's")
        let line = merged.components(separatedBy: "\n").first { $0.contains("I said 0") }
        XCTAssertMatches(line, "00:00:39|00:00:40|00:39|00:40")

        let manifest = try XCTUnwrap(JSONFile.read(join(sessionDir, "manifest.json")))
        let tr = manifest["processing"]["transcription"]
        XCTAssertEqual(tr["source"].stringValue, "companion:meeting-copilot+own-mic")
        XCTAssertEqual(tr["companionCheck"]["decision"].stringValue, "companion+own-mic")
        XCTAssertLessThanOrEqual(abs((tr["companionCheck"]["offsetSec"].doubleValue ?? 99) - offset), 1)
        XCTAssertEqual(tr["ownMicLines"].intValue, own.count)
        XCTAssertEqual(manifest["sessionId"].stringValue, "s1", "unknown manifest keys round-trip")
    }

    func testOwnTwoTrackPathMergesAndRecordsTheManifest() async throws {
        let outputDir = makeTempDir()
        let sessionDir = join(outputDir, "recordings", "s2_session")
        writeTestWav(join(sessionDir, "system.wav"), seconds: 1, loudAt: { _ in true })
        writeTestWav(join(sessionDir, "mic.wav"), seconds: 1, loudAt: { _ in true })
        JSONFile.write(["sessionId": "s2", "custom": "kept", "tracks": ["system": ["file": "system.wav"], "mic": ["file": "mic.wav", "label": "Jordan"]]],
                       to: join(sessionDir, "manifest.json"))
        let fake: TranscribeFn = { wav, _, progress, prefix, _ in
            progress?(50)
            let text = wav.hasSuffix("system.wav") ? "0,1000,\"Remote line\"" : "1000,2000,\"My line\""
            FS.writeText(text + "\n", to: "\(prefix!).csv")
            FS.writeText("x\n", to: "\(prefix!).txt")
            return "\(prefix!).txt"
        }
        let progress = ProgressLog()
        let result = try await Transcriber(home: makeTempDir()).transcribeSession(
            sessionDir: sessionDir, outputDir: outputDir, progress: { progress.add($0) }, useSharedTranscript: false, transcribeImpl: fake)
        XCTAssertEqual(FS.readText(result.mergedTranscript), "[00:00 - 00:01] Remote: Remote line\n[00:01 - 00:02] Jordan: My line\n")
        let manifest = try XCTUnwrap(JSONFile.read(join(sessionDir, "manifest.json")))
        XCTAssertEqual(manifest["custom"].stringValue, "kept")
        XCTAssertEqual(manifest["processing"]["transcription"]["merged"].stringValue, result.mergedTranscript)
        XCTAssertTrue(manifest["processing"]["transcription"]["source"].isNull, "no companion → no source")
        XCTAssertEqual(progress.values.last, 100)
        XCTAssertTrue(progress.values.contains(45), "a track's 50% reports as 45% (× 0.9)")
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Int] = []
    func add(_ v: Int) { lock.lock(); log.append(v); lock.unlock() }
    var values: [Int] { lock.lock(); defer { lock.unlock() }; return log }
}
