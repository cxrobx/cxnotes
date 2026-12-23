import CXNotesKit
import Foundation
import XCTest
@testable import CXNotesProcessing

/// 4: notes are written to a path derived from the transcript's; a symlink
/// at that path used to be FOLLOWED, writing the notes over the transcript.
final class ThirdReviewSummariserTests: XCTestCase {
    func summariser() -> Summariser {
        let fake = FakeRunner { _ in CommandOutcome(exitCode: 0, stdout: "## Notes\nok") }
        return Summariser(llm: LLMRunner(resolveBinary: { $0 == "claude" ? "/fake/claude" : nil }, run: fake.runner,
                                         home: makeTempDir(), environment: ["PATH": "/usr/bin"]))
    }

    func testNotesNeverWriteThroughASymlinkOntoTheTranscript() async throws {
        let root = makeTempDir()
        let transcript = join(root, "call_transcript.txt")
        FS.writeText("Only copy of the meeting.\n", to: transcript)
        try FileManager.default.createSymbolicLink(atPath: join(root, "call_notes.md"), withDestinationPath: transcript)
        do {
            _ = try await summariser().generateNotes(transcriptPath: transcript, options: LLMOptions(provider: "claude"))
            XCTFail("a notes path that resolves to the transcript must be refused")
        } catch {}
        XCTAssertEqual(FS.readText(transcript), "Only copy of the meeting.\n", "the transcript survives")
    }

    func testSessionNotesNeverWriteThroughASymlinkOntoTheMergedTranscript() async throws {
        let root = makeTempDir()
        let merged = join(root, "merged_transcript.txt")
        FS.writeText("[00:00] Remote: hello\n", to: merged)
        try FileManager.default.createSymbolicLink(atPath: join(root, "notes.md"), withDestinationPath: merged)
        do {
            _ = try await summariser().generateSessionNotes(mergedTranscriptPath: merged, manifest: ["tracks": ["system": [:], "mic": [:]]],
                                                            options: LLMOptions(provider: "claude"))
            XCTFail("a notes path that resolves to the merged transcript must be refused")
        } catch {}
        XCTAssertEqual(FS.readText(merged), "[00:00] Remote: hello\n")
    }

    /// A symlink to anything else is replaced, not followed: the write is
    /// atomic (temp file + rename), so the link's target is never touched.
    func testASymlinkAtTheNotesPathIsReplacedNotFollowed() async throws {
        let root = makeTempDir()
        let transcript = join(root, "call_transcript.txt")
        FS.writeText("Words.\n", to: transcript)
        let elsewhere = join(root, "elsewhere.md")
        FS.writeText("Someone else's file.\n", to: elsewhere)
        let notes = join(root, "call_notes.md")
        try FileManager.default.createSymbolicLink(atPath: notes, withDestinationPath: elsewhere)
        let out = try await summariser().generateNotes(transcriptPath: transcript, options: LLMOptions(provider: "claude"))
        XCTAssertEqual(out, notes)
        XCTAssertEqual(FS.readText(elsewhere), "Someone else's file.\n", "the link target is untouched")
        XCTAssertEqual(FS.readText(notes), "## Notes\nok")
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: notes), "the link itself was replaced")
    }
}
