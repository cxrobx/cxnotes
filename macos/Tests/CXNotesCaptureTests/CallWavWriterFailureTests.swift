import Foundation
import XCTest
@testable import CXNotesCapture
import CXNotesKit

/// Regression from the adversarial review of the native port: a write that
/// fails must never abort the app (the call tap used to be its own process).
final class CallWavWriterFailureTests: XCTestCase {
    /// A handle on the same file opened READ-ONLY: every write fails (EBADF),
    /// the same failure path as ENOSPC/EFBIG without filling a disk.
    func readOnlyHandle(_ path: String) -> FileHandle {
        FileHandle(fileDescriptor: open(path, O_RDONLY), closeOnDealloc: true)
    }

    func testAFailedAppendNeverAbortsAndIsReported() throws {
        let url = URL(fileURLWithPath: (tempDir() as NSString).appendingPathComponent("call.1.wav"))
        let writer = try CallWavWriter(url: url, sampleRate: 48000)
        writer.handle = readOnlyHandle(url.path)
        let samples = [Float](repeating: 0.25, count: 480)
        // Before the fix: legacy `FileHandle.write(_:)` raised an ObjC
        // exception here and took the whole app down.
        samples.withUnsafeBufferPointer { writer.append($0.baseAddress!, count: $0.count) }
        XCTAssertNotNil(writer.writeError, "the failure is recorded, not thrown across the helper")
        XCTAssertEqual(writer.frames, 0, "frames count only what reached the disk")
        samples.withUnsafeBufferPointer { writer.append($0.baseAddress!, count: $0.count) }
        writer.close() // must not raise either
    }

    func testTheWatcherClosesAFailedSegmentAndEmitsAnError() {
        let audio = FakeCallAudio()
        var events: [(String, [String: Any])] = []
        let watcher = CallWatcher(directory: URL(fileURLWithPath: tempDir()), targetPid: nil, backend: audio.backend,
                                  emit: { events.append(($0, $1)) }, log: { _ in })
        audio.playing = true
        watcher.tick()
        XCTAssertEqual(audio.segments.count, 1)
        audio.segments[0].writeError = "No space left on device"
        watcher.tick()
        XCTAssertEqual(audio.segments[0].stoppedWith, "write-failed")
        XCTAssertNil(watcher.tap)
        XCTAssertEqual(watcher.records.count, 1, "the segment is closed out into call.json")
        XCTAssertTrue(events.contains { $0.0 == "error" && ($0.1["detail"] as? String)?.contains("No space left") == true })
        watcher.tick()
        XCTAssertEqual(audio.segments.count, 1, "no retry until the call ends")
    }
}
