import XCTest
@testable import CXNotesKit

final class ThirdReviewFileLogTests: XCTestCase {
    /// 10: the background append held the lock the caller takes to read
    /// `echoToStderr` / `disabled`, so a slow open still blocked the NEXT
    /// caller — the main thread, at launch.
    func testAWriteNeverWaitsOnAnOpenAlreadyInProgress() throws {
        let dir = join(NSTemporaryDirectory(), "cxnotes-log-\(UUID().uuidString)")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let log = FileLog(dir: dir, opener: { path in
            entered.signal()
            _ = release.wait(timeout: .now() + 3)
            return try FileLog.openForAppend(path)
        })
        log.echoToStderr = false
        log.info("first")
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success, "the open is under way")
        let began = Date()
        log.info("second")
        log.echoToStderr = false
        let waited = Date().timeIntervalSince(began)
        release.signal()
        XCTAssertLessThan(waited, 0.5, "write() must not wait on the I/O in progress")
        log.flush()
        let text = try XCTUnwrap(FS.readText(log.file))
        XCTAssertTrue(text.contains("first") && text.contains("second"))
    }
}
