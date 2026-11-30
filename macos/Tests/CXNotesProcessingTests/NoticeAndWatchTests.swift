import CXNotesKit
import Foundation
import XCTest
@testable import CXNotesProcessing

/// Ports of `silentTrackNotice.test.js` and `watchProcessor.test.js`, plus
/// `watchDiagnostics` and the re-summarise entry point.
final class SilentTrackNoticeTests: XCTestCase {
    func manifest(systemSilent: Bool = false, micSilent: Bool = false, micLabel: String = "Me") -> JSONValue {
        ["tracks": ["system": ["file": "system.wav", "label": "Remote", "silent": .bool(systemSilent)],
                    "mic": ["file": "mic.wav", "label": .string(micLabel), "silent": .bool(micSilent)]]]
    }

    final class FakeFS {
        var store: [String: String]
        var failWrites = false
        init(_ files: [String: String] = [:]) { store = files }
        var ops: NoteFileOps {
            NoteFileOps(exists: { self.store[$0] != nil },
                        read: { self.store[$0] ?? "" },
                        write: { p, v in
                            if self.failWrites { throw CXNotesError("read-only volume") }
                            self.store[p] = v
                        })
        }
    }

    func testHealthyCaptureGetsNoWarning() {
        XCTAssertNil(SilentTrackNotice.buildSilentTrackWarning(manifest()))
    }

    func testSilentSystemTrackNamesWhatIsMissing() {
        let w = SilentTrackNotice.buildSilentTrackWarning(manifest(systemSilent: true))
        XCTAssertMatches(w, "System audio was not captured")
        XCTAssertMatches(w, "Only Me's side of this meeting")
        XCTAssertMatches(w, "one half of the conversation")
        XCTAssertTrue(w?.hasPrefix(SilentTrackNotice.silentTrackMarker) == true)
    }

    func testUsesTheConfiguredMicLabel() {
        XCTAssertMatches(SilentTrackNotice.buildSilentTrackWarning(manifest(systemSilent: true, micLabel: "Chris")), "Only Chris's side")
    }

    func testTwoSilentTracksDoNotClaimYourSideSurvived() {
        let w = SilentTrackNotice.buildSilentTrackWarning(manifest(systemSilent: true, micSilent: true))
        XCTAssertMatches(w, "No audio was captured")
        XCTAssertMatches(w, "should be\n> discarded")
        XCTAssertNotMatches(w, "side of this meeting")
    }

    func testASilentMicAloneIsNotThisWarning() {
        XCTAssertNil(SilentTrackNotice.buildSilentTrackWarning(manifest(micSilent: true)))
    }

    func testSurvivesAManifestWithNoTracks() {
        XCTAssertNil(SilentTrackNotice.buildSilentTrackWarning([:]))
        XCTAssertNil(SilentTrackNotice.buildSilentTrackWarning(.null))
    }

    func testPrependPutsTheWarningAboveTheNote() {
        let fs = FakeFS(["/notes.md": "# Meeting\n\nSome summary.\n"])
        XCTAssertTrue(SilentTrackNotice.prependSilentTrackWarning(notesPath: "/notes.md", manifest: manifest(systemSilent: true), fs: fs.ops))
        XCTAssertTrue(fs.store["/notes.md"]!.hasPrefix(SilentTrackNotice.silentTrackMarker))
        XCTAssertMatches(fs.store["/notes.md"], "# Meeting")
    }

    func testPrependIsIdempotent() {
        let fs = FakeFS(["/notes.md": "# Meeting\n"])
        let m = manifest(systemSilent: true)
        XCTAssertTrue(SilentTrackNotice.prependSilentTrackWarning(notesPath: "/notes.md", manifest: m, fs: fs.ops))
        XCTAssertFalse(SilentTrackNotice.prependSilentTrackWarning(notesPath: "/notes.md", manifest: m, fs: fs.ops))
        XCTAssertFalse(SilentTrackNotice.prependSilentTrackWarning(notesPath: "/notes.md", manifest: m, fs: fs.ops))
        XCTAssertEqual(fs.store["/notes.md"]!.components(separatedBy: SilentTrackNotice.silentTrackMarker).count - 1, 1)
    }

    func testPrependLeavesAHealthyNoteAndAMissingNoteAlone() {
        let fs = FakeFS(["/notes.md": "# Meeting\n"])
        XCTAssertFalse(SilentTrackNotice.prependSilentTrackWarning(notesPath: "/notes.md", manifest: manifest(), fs: fs.ops))
        XCTAssertEqual(fs.store["/notes.md"], "# Meeting\n")
        XCTAssertFalse(SilentTrackNotice.prependSilentTrackWarning(notesPath: "/gone.md", manifest: manifest(systemSilent: true), fs: FakeFS().ops))
    }

    func testAWriteFailureNeverTakesThePipelineDown() {
        let fs = FakeFS(["/notes.md": "# Meeting\n"])
        fs.failWrites = true
        XCTAssertFalse(SilentTrackNotice.prependSilentTrackWarning(notesPath: "/notes.md", manifest: manifest(systemSilent: true), fs: fs.ops))
        XCTAssertEqual(fs.store["/notes.md"], "# Meeting\n")
    }

    func withCheck(_ check: JSONValue) -> JSONValue {
        var m = manifest(micLabel: "Chris")
        m["processing"] = ["transcription": ["companionCheck": check]]
        return m
    }

    func testOwnMicNoticeSaysTheMicSideWasRebuilt() {
        let n = SilentTrackNotice.buildOwnMicNotice(withCheck(["decision": "companion+own-mic", "reason": "companion has no mic lines; own mic.wav has speech", "offsetSec": 581.9]))
        XCTAssertTrue(n?.hasPrefix(SilentTrackNotice.ownMicMarker) == true)
        XCTAssertMatches(n, "Chris's side came from CXNotes' own microphone recording")
        XCTAssertMatches(n, "companion has no mic lines")
        XCTAssertMatches(n, #"581\.9s"#)
    }

    func testOwnMicNoticeNothingWhenTheCompanionWasUsed() {
        XCTAssertNil(SilentTrackNotice.buildOwnMicNotice(withCheck(["decision": "companion", "reason": "fine", "offsetSec": 1])))
        XCTAssertNil(SilentTrackNotice.buildOwnMicNotice(manifest()))
    }

    func testOwnMicNoticeWritesOnce() {
        let fs = FakeFS(["/n.md": "# Notes\n"])
        let m = withCheck(["decision": "own", "reason": "clock could not be matched", "offsetSec": nil])
        XCTAssertTrue(SilentTrackNotice.prependOwnMicNotice(notesPath: "/n.md", manifest: m, fs: fs.ops))
        XCTAssertFalse(SilentTrackNotice.prependOwnMicNotice(notesPath: "/n.md", manifest: m, fs: fs.ops))
        XCTAssertEqual(fs.store["/n.md"]!.components(separatedBy: SilentTrackNotice.ownMicMarker).count, 2)
        XCTAssertMatches(fs.store["/n.md"], "# Notes")
    }

    func testRealFileRoundTrip() {
        let path = join(makeTempDir(), "notes.md")
        FS.writeText("# Notes\n", to: path)
        XCTAssertTrue(SilentTrackNotice.prependSilentTrackWarning(notesPath: path, manifest: manifest(systemSilent: true)))
        XCTAssertTrue(FS.readText(path)!.hasSuffix("record of one half of the conversation.\n\n# Notes\n"))
    }
}

final class WatchProcessorTests: XCTestCase {
    final class Log: @unchecked Sendable {
        var calls: [String] = []
        var stages: [[String]] = []
    }

    func testPreservesStrictProviderRecordingDateAndClearedVault() async throws {
        let directory = makeTempDir("watch-process-")
        let options = LLMOptions(provider: "ollama", strict: true, models: ["ollama": "local-model"])
        let log = Log()
        let result = try await WatchProcessor.processWatchRecording(
            directory: directory, record: WatchRecord(startedAt: "2026-11-16T12:00:00.000Z"),
            deps: WatchDependencies(
                onStage: { log.stages.append([$0, $1]) },
                convert: { source, _ in log.calls.append("convert"); XCTAssertTrue(source.hasSuffix("audio.m4a")) },
                transcribe: { _, _, prefix in
                    log.calls.append("transcribe")
                    XCTAssertMatches(prefix, #"2026-11-16_\d{2}-00-00_session_transcript$"#)
                    return "\(prefix).txt"
                },
                readOptions: { options },
                readProfile: { VaultProfile() },
                generateNotes: { _, actual in log.calls.append("summarise"); XCTAssertEqual(actual, options); return join(directory, "notes.md") },
                resolveVault: { nil },
                exportNotes: { _, vault, actual, _ in
                    log.calls.append("export")
                    XCTAssertNil(vault)
                    XCTAssertEqual(actual.startTime, "2026-11-16T12:00:00.000Z")
                    XCTAssertEqual(actual.subdirectory, "Inbox")
                    XCTAssertEqual(actual.title, "Watch conversation")
                    return nil
                }))
        XCTAssertEqual(log.calls, ["convert", "transcribe", "summarise", "export"])
        XCTAssertEqual(log.stages, ["conversion", "transcription", "summarisation", "export"].flatMap { [[$0, "started"], [$0, "complete"]] })
        XCTAssertNil(result.exported)
        XCTAssertTrue(result.transcript.hasSuffix("_transcript.txt"))
        XCTAssertEqual(JSONFile.read(join(directory, "export.json")), ["path": nil])
    }

    func testConversionFailureNeverReachesSummarisationOrFiling() async {
        let directory = makeTempDir("watch-process-")
        let log = Log()
        do {
            _ = try await WatchProcessor.processWatchRecording(
                directory: directory, record: WatchRecord(startedAt: "2026-11-16T12:00:00Z"),
                deps: WatchDependencies(onStage: { log.stages.append([$0, $1]) },
                                        convert: { _, _ in throw CXNotesError("bad audio") },
                                        transcribe: { _, _, _ in log.calls.append("transcribe"); return "" }))
            XCTFail("should throw")
        } catch {
            XCTAssertMatches(error.localizedDescription, "bad audio")
        }
        XCTAssertEqual(log.calls, [])
        XCTAssertEqual(log.stages, [["conversion", "started"], ["conversion", "failed"]])
    }

    func testARetryReusesThePreviousExportPath() async throws {
        let directory = makeTempDir("watch-process-")
        JSONFile.write(["path": "/vault/Inbox/Earlier.md"], to: join(directory, "export.json"))
        var seen: String?
        _ = try await WatchProcessor.processWatchRecording(
            directory: directory, record: WatchRecord(startedAt: "2026-11-16T12:00:00Z"),
            deps: WatchDependencies(convert: { _, _ in }, transcribe: { _, _, p in "\(p).txt" }, readOptions: { LLMOptions() },
                                    readProfile: { VaultProfile() }, generateNotes: { t, _ in t }, resolveVault: { "/vault" },
                                    exportNotes: { _, _, o, _ in seen = o.existingPath; return o.existingPath }))
        XCTAssertEqual(seen, "/vault/Inbox/Earlier.md")
    }

    func testTransferDiagnosticsKeepOnlySafeFields() {
        let raw = JSONValue.object(["savedAt": "2026-11-16T12:00:00Z", "uploadAttempts": 3, "transcript": "secret words",
                                    "lastUploadErrorCode": 2_000_000, "phoneReceivedAt": "garbage"])
        let header = raw.serialized(pretty: false).base64EncodedString()
        XCTAssertEqual(WatchDiagnostics.readTransferDiagnostics(header),
                       ["savedAt": "2026-11-16T12:00:00.000Z", "uploadAttempts": 3])
        XCTAssertNil(WatchDiagnostics.readTransferDiagnostics("not base64!"))
        XCTAssertNil(WatchDiagnostics.readTransferDiagnostics(nil))
        XCTAssertNil(WatchDiagnostics.readTransferDiagnostics(JSONValue.array([1]).serialized(pretty: false).base64EncodedString()))
        XCTAssertEqual(WatchDiagnostics.stages, ["conversion", "transcription", "summarisation", "export"])
    }
}

final class SummariseOnlyTests: XCTestCase {
    func testDetectsMergedTranscripts() {
        XCTAssertTrue(SummariseOnly.isMergedTranscript("[00:00 - 00:05] Avery: Hello"))
        XCTAssertFalse(SummariseOnly.isMergedTranscript("Hello there"))
    }

    func testResummarisesAMergedTranscriptWithTheSpeakerPrompt() async throws {
        let dir = makeTempDir()
        let transcript = join(dir, "merged_transcript.txt")
        FS.writeText("[00:00 - 00:05] Remote: Hello\n", to: transcript)
        let fake = FakeRunner { _ in CommandOutcome(exitCode: 0, stdout: "## Notes") }
        let summariser = Summariser(llm: LLMRunner(resolveBinary: { $0 == "claude" ? "/fake/claude" : nil }, run: fake.runner, home: dir))
        let vault = join(dir, "vault")
        let r = try await SummariseOnly.generateSummary(transcriptPath: transcript, summariser: summariser, options: LLMOptions(),
                                                        profile: VaultProfile(), vaultDir: .some(vault))
        XCTAssertTrue(r.merged)
        XCTAssertEqual(r.notesPath, join(dir, "notes.md"))
        XCTAssertMatches(fake.invocations.first?.input, "dual-track transcript")
        XCTAssertEqual(r.obsidianPath?.deletingLastPathComponent, vault.resolvedPath)
        XCTAssertMatches(r.obsidianPath?.lastPathComponent, #"^Merged \d{2}\.\d{2}\.\d{2}\.md$"#)
    }
}
