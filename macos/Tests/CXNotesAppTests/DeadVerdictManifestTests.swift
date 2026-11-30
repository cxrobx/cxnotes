import XCTest
@testable import CXNotesApp
import CXNotesKit
@testable import CXNotesRecording

/// #10 from the adversarial review: a confirmed dead verdict must reach the
/// manifest through the REAL adapter, not just the coordinator's fake.
@MainActor
final class DeadVerdictManifestTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    final class NoHelpers: CaptureHelpers, @unchecked Sendable {
        func isAvailable(_ kind: CaptureHelperKind) -> Bool { true }
        func start(_ kind: CaptureHelperKind, arguments: [String], io: HelperIO) throws -> HelperHandle {
            throw CXNotesError("no captures in this test")
        }
        func run(_ kind: CaptureHelperKind, arguments: [String], timeout: TimeInterval?) async -> HelperRunResult {
            HelperRunResult(exitCode: 1, stdout: "", stderr: "", timedOut: false)
        }
    }

    func audible(_ path: String, seconds: Double = 2) {
        let n = Int(seconds * 16000)
        var data = WAVHeader.canonical(format: WAVFormat(sampleRate: 16000, channels: 1, bitsPerSample: 16), dataBytes: n * 2)
        data.append(Data(repeating: 0x40, count: n * 2))
        FileManager.default.createFile(atPath: path, contents: data)
    }

    func testMarkSystemSilentIsStickyThroughTheRealAdapter() async throws {
        let dir = join(h.root, "session")
        FS.mkdirp(dir)
        let rec = DualTrackRecorder(outputDir: h.root, micDevice: "Studio Mic", helpers: NoHelpers())
        rec.sessionDir = dir
        rec.systemFile = join(dir, "system.wav")
        rec.micFile = join(dir, "mic.wav")
        // Both files hold audible samples, so only the verdict can say "silent"
        // (the probe proved the OTHER side is not being captured).
        audible(rec.systemFile!); audible(rec.micFile!)
        rec.systemParts = [StitchPart(file: rec.systemFile!, bytes: 0, stoppedAt: nil)]
        rec.manifest = ["tracks": ["system": ["status": "recording"], "mic": ["status": "recording"]], "slides": [:]]
        rec.startTime = Date().timeIntervalSince1970 * 1000 - 2000
        rec.isRecording = true
        let adapter = DualRecorderAdapter(rec)

        adapter.markSystemSilent()
        XCTAssertEqual(adapter.trackStatuses()["system"], "silent", "visible while recording")
        _ = try await adapter.stop()
        let manifest = try XCTUnwrap(JSONFile.read(join(dir, "manifest.json")))
        XCTAssertEqual(manifest["tracks"]["system"]["status"], "silent", "sticky: never relabelled complete")
        XCTAssertEqual(manifest["tracks"]["mic"]["status"], "complete")
    }
}
