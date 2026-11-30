import XCTest
import CXNotesKit
@testable import CXNotesRecording

/// Port of services/startupWatchdog.test.js (gotcha #26). The two
/// DualTrackRecorder cases live in RecorderTests.
final class StartupWatchdogTests: XCTestCase {
    typealias W = StartupWatchdog

    func testVerdicts() {
        XCTAssertEqual(W.audioStartupVerdict(systemUp: true, micUp: true, elapsedMs: 0, timeoutMs: 10), .up)
        XCTAssertEqual(W.audioStartupVerdict(systemUp: false, micUp: false, elapsedMs: 9, timeoutMs: 10), .wait)
        XCTAssertEqual(W.audioStartupVerdict(systemUp: false, micUp: false, elapsedMs: 10, timeoutMs: 10), .hung)
        XCTAssertEqual(W.audioStartupVerdict(systemUp: true, micUp: false, elapsedMs: 10, timeoutMs: 10), .up)
        XCTAssertEqual(W.audioStartupVerdict(systemUp: false, micUp: true, elapsedMs: 10, timeoutMs: 10), .up)
        XCTAssertEqual(W.audioStartupTimeoutMs, 10000)
    }

    func testHangFiresOnce() {
        let c = ManualClock()
        var hangs: [StartupUpInfo] = []
        _ = W.watchAudioStartup(isSystemUp: { false }, isMicUp: { false }, isRecording: { true },
                                onHang: { hangs.append($0) }, timeoutMs: 1000, clock: c)
        c.advance(byMs: 500); XCTAssertEqual(hangs.count, 0)
        c.advance(byMs: 500); XCTAssertEqual(hangs.count, 1)
        XCTAssertFalse(hangs[0].systemUp); XCTAssertFalse(hangs[0].micUp)
        XCTAssertEqual(c.pendingCount, 0, "disarmed")
        c.advance(byMs: 5000); XCTAssertEqual(hangs.count, 1)
    }

    func testComingUpCancels() {
        let c = ManualClock()
        var up = false
        var seen: [String] = []
        _ = W.watchAudioStartup(isSystemUp: { up }, isMicUp: { up }, isRecording: { true },
                                onUp: { _ in seen.append("up") }, onHang: { _ in seen.append("hang") }, timeoutMs: 1000, clock: c)
        up = true
        c.advance(byMs: 500)
        XCTAssertEqual(seen, ["up"]); XCTAssertEqual(c.pendingCount, 0)
    }

    func testStopBeforeDeadlineNeverHangs() {
        let c = ManualClock()
        var recording = true
        var hangs = 0
        _ = W.watchAudioStartup(isSystemUp: { false }, isMicUp: { false }, isRecording: { recording },
                                onHang: { _ in hangs += 1 }, timeoutMs: 1000, clock: c)
        recording = false
        c.advance(byMs: 2000)
        XCTAssertEqual(hangs, 0)
    }

    func testTraceAppendsAndNeverThrows() {
        let dir = makeTempDir("cxn-watchdog-")
        let t = StartupTrace(sessionDir: dir)
        t.mark("a"); t.mark("b")
        let lines = FS.readText(t.file)!.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2); XCTAssertTrue(lines[1].hasSuffix(" b"))
        StartupTrace(sessionDir: join(dir, "missing", "deeper")).mark("x")
    }

    func testEvidence() async {
        let dir = makeTempDir("cxn-watchdog-")
        let calls = CallLog()
        let run: W.Runner = { file, args, _ in
            calls.add([file] + args)
            switch (file, args.first) {
            case ("/usr/bin/pgrep", _): return CommandResult(ok: true, error: nil, stdout: args[1] == "coreaudiod" ? "441\n" : "", stderr: "")
            case ("/bin/ps", "-M"): return CommandResult(ok: true, error: nil, stdout: "USER PID TT\n" + String(repeating: "x\n", count: 474), stderr: "")
            case ("/bin/ps", _): return CommandResult(ok: true, error: nil, stdout: "441 Ss 32-00:00:00 0.0", stderr: "")
            case ("/usr/bin/sample", _): return CommandResult(ok: true, error: nil, stdout: "", stderr: "")
            default: return CommandResult(ok: false, error: "unexpected", stdout: "", stderr: "")
            }
        }
        let ev = await W.collectHangEvidence(sessionDir: dir, helperPids: ["sox": 12, "sck-audio-capture": 13, "none": nil], run: run)
        XCTAssertEqual(ev.coreaudiodThreads, 474)
        XCTAssertEqual(ev.json["daemons"]["replayd"]["running"], false)
        XCTAssertEqual(ev.json["samples"].objectValue?.keys.sorted(), ["sck-audio-capture", "sox"])
        XCTAssertTrue(calls.all.contains { $0[0] == "/usr/bin/sample" && $0[1] == "12" })
        XCTAssertTrue(FS.exists(join(ev.dir, "summary.json")))
        // Only our own pids are sampled: never coreaudiod, which would need root.
        XCTAssertFalse(calls.all.contains { $0[0] == "/usr/bin/sample" && $0[1] == "441" })
    }

    func testTimedOutCommandRecorded() async {
        let dir = makeTempDir("cxn-watchdog-")
        let ev = await W.collectHangEvidence(sessionDir: dir, helperPids: ["sox": 12], run: { _, _, ms in
            CommandResult(ok: false, error: "timed out after \(Int(ms))ms", stdout: "", stderr: "")
        })
        XCTAssertEqual(ev.json["daemons"]["coreaudiod"]["running"], false)
        XCTAssertTrue(ev.json["samples"]["sox"]["error"].stringValue!.contains("timed out"))
    }

    func testMessage() {
        let m = W.audioHangMessage(HangEvidence(json: ["daemons": ["coreaudiod": ["threads": 474]]], dir: ""))
        XCTAssertTrue(m.detail.contains("10 seconds")); XCTAssertTrue(m.detail.contains("474 threads"))
        XCTAssertFalse(W.audioHangMessage(nil).detail.contains("threads"))
    }
}

final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []
    func add(_ c: [String]) { lock.lock(); calls.append(c); lock.unlock() }
    var all: [[String]] { lock.lock(); defer { lock.unlock() }; return calls }
}

/// Port of services/fileManager.test.js — against a real temp directory, since
/// the promise (never delete a transcript or notes) is about real filesystem
/// behaviour.
final class RecordingFilesTests: XCTestCase {
    typealias F = RecordingFiles
    var base = ""
    override func setUp() { base = makeTempDir("cxnotes-filemanager-") }
    override func tearDown() { try? FileManager.default.removeItem(atPath: base) }

    @discardableResult
    func write(_ p: String, _ contents: String = "x", ageDays: Double = 0) -> String {
        FS.writeText(contents, to: p)
        if ageDays > 0 {
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ageDays * 86400)], ofItemAtPath: p)
        }
        return p
    }

    func testEnsureDirectoryStructure() {
        F.ensureDirectoryStructure(base)
        for n in ["recordings", "processed", "temp"] { XCTAssertTrue(FS.isDirectory(join(base, n))) }
        let keep = write(join(base, "recordings", "keep.wav"))
        F.ensureDirectoryStructure(base)
        XCTAssertTrue(FS.exists(keep))
        let nested = join(base, "a", "b", "c")
        F.ensureDirectoryStructure(nested)
        XCTAssertTrue(FS.isDirectory(join(nested, "recordings")))
    }

    func testDeletesExpiredWav() {
        let old = write(join(base, "recordings", "old.wav"), ageDays: 30)
        XCTAssertEqual(F.cleanupOldRecordings(base, retentionDays: 7), ["old.wav"])
        XCTAssertFalse(FS.exists(old))
    }

    func testRecursesIntoSessions() {
        let f = write(join(base, "recordings", "2026-01-01_10-00-00_session", "system.wav"), ageDays: 30)
        XCTAssertEqual(F.cleanupOldRecordings(base, retentionDays: 7), ["2026-01-01_10-00-00_session/system.wav"])
        XCTAssertFalse(FS.exists(f))
    }

    func testNeverDeletesTranscriptsNotesManifests() {
        let dir = join(base, "recordings", "2026-01-01_10-00-00_session")
        let survivors = [write(join(dir, "manifest.json"), "{}", ageDays: 400), write(join(dir, "notes.md"), "# notes", ageDays: 400),
                         write(join(dir, "merged_transcript.txt"), "talk", ageDays: 400), write(join(dir, "markers.json"), "[]", ageDays: 400),
                         write(join(dir, "meeting-skeleton.md"), "# skeleton", ageDays: 400)]
        write(join(dir, "system.wav"), ageDays: 400)
        XCTAssertEqual(F.cleanupOldRecordings(base, retentionDays: 7).count, 1)
        for f in survivors { XCTAssertTrue(FS.exists(f), f) }
    }

    func testKeepsFreshAndProcessedAndBoundary() {
        let fresh = write(join(base, "recordings", "fresh.wav"), ageDays: 2)
        XCTAssertEqual(F.cleanupOldRecordings(base, retentionDays: 7), [])
        XCTAssertTrue(FS.exists(fresh))
        let note = write(join(base, "processed", "x", "notes.md"), "# n", ageDays: 400)
        let stray = write(join(base, "processed", "x", "copy.wav"), ageDays: 400)
        F.cleanupOldRecordings(base, retentionDays: 7)
        XCTAssertTrue(FS.exists(note)); XCTAssertTrue(FS.exists(stray))
        write(join(base, "recordings", "just-inside.wav"), ageDays: 6)
        write(join(base, "recordings", "just-outside.wav"), ageDays: 8)
        XCTAssertEqual(F.cleanupOldRecordings(base, retentionDays: 7), ["just-outside.wav"])
    }

    func testDefaultsTo7Days() {
        write(join(base, "recordings", "day3.wav"), ageDays: 3)
        write(join(base, "recordings", "day10.wav"), ageDays: 10)
        XCTAssertEqual(F.cleanupOldRecordings(base), ["day10.wav"])
    }

    func testNoRecordingsDirAndDecoys() {
        XCTAssertEqual(F.cleanupOldRecordings(base, retentionDays: 7), [])
        let decoy = write(join(base, "recordings", "system.wav.bak"), ageDays: 400)
        let shouty = write(join(base, "recordings", "AUDIO.WAV"), ageDays: 400)
        XCTAssertEqual(F.cleanupOldRecordings(base, retentionDays: 7), [])
        XCTAssertTrue(FS.exists(decoy)); XCTAssertTrue(FS.exists(shouty))
    }

    func testStatsLooseWavs() {
        write(join(base, "recordings", "a.wav"), String(repeating: "a", count: 100))
        write(join(base, "recordings", "b.wav"), String(repeating: "b", count: 50))
        let s = F.getStorageStats(base)
        XCTAssertEqual(s.recordingCount, 2); XCTAssertEqual(s.audioSize, 150); XCTAssertEqual(s.totalSize, 150)
    }

    func testStatsSessionIsOneRecording() {
        let dir = join(base, "recordings", "2026-01-01_10-00-00_session")
        write(join(dir, "system.wav"), String(repeating: "x", count: 80))
        write(join(dir, "mic.wav"), String(repeating: "y", count: 20))
        write(join(dir, "manifest.json"), "{}")
        let s = F.getStorageStats(base)
        XCTAssertEqual(s.recordingCount, 1); XCTAssertEqual(s.audioSize, 100); XCTAssertEqual(s.totalSize, 102)
    }

    func testStatsNonSessionDirSizedNotCounted() {
        write(join(base, "recordings", "scratch", "thing.wav"), String(repeating: "z", count: 10))
        let s = F.getStorageStats(base)
        XCTAssertEqual(s.recordingCount, 0); XCTAssertEqual(s.audioSize, 10)
    }

    func testStatsGeneratedAndNaming() {
        write(join(base, "recordings", "a.wav"), String(repeating: "a", count: 64))
        write(join(base, "processed", "s", "notes.md"), String(repeating: "#", count: 8))
        var s = F.getStorageStats(base)
        XCTAssertEqual(s.audioSize, 64); XCTAssertEqual(s.generatedSize, 8); XCTAssertEqual(s.totalSize, 72)
        let dir = join(base, "processed", "session")
        for n in ["merged_transcript.txt", "system_transcript.txt", "notes.md", "meeting_notes.md", "unrelated.log"] { write(join(dir, n)) }
        s = F.getStorageStats(base)
        XCTAssertEqual(s.transcriptCount, 2); XCTAssertEqual(s.notesCount, 3)
    }

    func testStatsIgnoresLooseNonWavAndEmptyBase() {
        var s = F.getStorageStats(base)
        XCTAssertEqual(s.totalSize, 0); XCTAssertEqual(s.recordingCount, 0); XCTAssertEqual(s.totalSizeFormatted, "0 Bytes")
        write(join(base, "recordings", "stray.txt"), String(repeating: "x", count: 500))
        s = F.getStorageStats(base)
        XCTAssertEqual(s.totalSize, 0); XCTAssertEqual(s.recordingCount, 0)
    }

    func testFormatting() {
        write(join(base, "recordings", "a.wav"), String(repeating: "a", count: 2048))
        let s = F.getStorageStats(base)
        XCTAssertEqual(s.audioSizeFormatted, "2 KB"); XCTAssertEqual(s.totalSizeFormatted, "2 KB"); XCTAssertEqual(s.generatedSizeFormatted, "0 Bytes")
        XCTAssertEqual(F.formatBytes(1536), "1.5 KB")
    }
}
