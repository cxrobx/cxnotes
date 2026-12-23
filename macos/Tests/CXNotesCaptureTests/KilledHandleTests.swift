import Foundation
import XCTest
@testable import CXNotesCapture
import CXNotesKit

final class KilledBeforeHandlersTests: XCTestCase {
    /// invariant #3/#21: the registry can force-kill a handle the moment it is
    /// registered, before the helper body has installed its kill handler.
    func testAForceKillBeforeTheHandlersAreInstalledNeverStartsTheCapture() async throws {
        let path = (tempDir() as NSString).appendingPathComponent("system.wav")
        let audio = Box<FakeAudioCapture?>(nil)
        let reached = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        var hooks = CaptureHooks.test(audio: audio)
        let make = hooks.makeSystemAudioCapture
        hooks.makeSystemAudioCapture = { options, sink in
            reached.signal()
            release.wait()
            return make(options, sink)
        }
        let io = CapturedIO()
        let handle = try helpers(hooks).startInProcess(.sckAudio, arguments: [path], io: io.io)
        XCTAssertEqual(reached.wait(timeout: .now() + 5), .success)
        handle.forceKill() // lands in the gap: no kill handler yet
        release.signal()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(handle.exitStatus, SIGKILL)
        XCTAssertNil(audio.value?.writer, "a dead handle must never start a capture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testAKillHandlerInstalledAfterTheKillRunsAtOnce() {
        let handle = InProcessHelperHandle(kind: .sckAudio, io: HelperIO())
        handle.forceKill()
        var ran = false
        handle.onForceKill { ran = true }
        XCTAssertTrue(ran, "a kill that landed before the handler is not lost")
    }
}
