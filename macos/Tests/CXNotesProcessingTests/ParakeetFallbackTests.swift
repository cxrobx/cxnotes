import XCTest
@testable import CXNotesProcessing
import CXNotesKit

/// An empty Parakeet result must be a failure, so the whisper fallback runs —
/// a transcript file holding only "\n" used to pass the size check.
final class ParakeetFallbackTests: XCTestCase {
    private func makeHome(parakeetJSON: String) throws -> (home: String, wav: String) {
        let home = NSTemporaryDirectory() + "cxnotes-parakeet-\(UUID().uuidString)"
        let bin = join(home, ".local", "bin")
        FS.mkdirp(bin)
        // A stand-in `parakeet-mlx` that writes the JSON the real CLI would,
        // to <output-dir>/<wav basename>.json (the contract transcribeWithParakeet reads).
        let script = """
        #!/bin/sh
        wav="$1"; out=""
        while [ $# -gt 0 ]; do [ "$1" = "--output-dir" ] && out="$2"; shift; done
        base=$(basename "$wav" .wav)
        printf '%s' '\(parakeetJSON)' > "$out/$base.json"
        """
        FS.writeText(script, to: join(bin, "parakeet-mlx"))
        chmod(join(bin, "parakeet-mlx"), 0o755)
        let wav = join(home, "track.wav")
        FileManager.default.createFile(atPath: wav, contents: WAVHeader.canonical(
            format: WAVFormat(sampleRate: 16000, channels: 1, bitsPerSample: 16), dataBytes: 0))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: home) }
        return (home, wav)
    }

    func testEmptyParakeetOutputIsAFailureNotATranscript() async throws {
        let (home, wav) = try makeHome(parakeetJSON: #"{"sentences":[],"text":""}"#)
        let t = Transcriber(home: home, bundledResourcesDir: nil, devRepoDir: nil)
        do {
            _ = try await t.transcribeWithParakeet(wav, prefix: join(home, "processed", "track_transcript"),
                                                   outputCsv: false, progress: nil)
            XCTFail("an empty Parakeet result must throw so the whisper fallback can run")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("empty transcript"), "\(error)")
        }
    }

    func testNonEmptyParakeetOutputIsKept() async throws {
        let (home, wav) = try makeHome(parakeetJSON: #"{"sentences":[{"text":" Hello there. ","start":0,"end":1}]}"#)
        let t = Transcriber(home: home, bundledResourcesDir: nil, devRepoDir: nil)
        let path = try await t.transcribeWithParakeet(wav, prefix: join(home, "processed", "track_transcript"),
                                                      outputCsv: false, progress: nil)
        XCTAssertEqual(FS.readText(path), "Hello there.\n")
    }

    /// A standalone `parakeet-mlx` (no uv anywhere) must be used: the gate
    /// used to be `findUv()`, which skipped it.
    func testStandaloneParakeetIsUsedWithoutUv() async throws {
        let (home, wav) = try makeHome(parakeetJSON: #"{"sentences":[{"text":"From standalone.","start":0,"end":1}]}"#)
        let t = Transcriber(home: home, bundledResourcesDir: nil, devRepoDir: nil,
                            exists: { $0.hasPrefix(home) && FS.exists($0) })
        XCTAssertNil(t.findUv())
        let path = try await t.transcribe(wav, outputDir: home)
        XCTAssertEqual(FS.readText(path), "From standalone.\n")
    }
}
