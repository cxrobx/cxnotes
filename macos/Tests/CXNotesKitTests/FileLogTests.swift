import XCTest
@testable import CXNotesKit

/// #13/#14: the log must never block its caller (the main thread, at launch)
/// on a slow or prompting volume, and tests must never write into the user's
/// real `~/Library/Logs/CXNotes/cxnotes.log`.
final class FileLogTests: XCTestCase {
    func tempLogDir() -> String { join(NSTemporaryDirectory(), "cxnotes-log-\(UUID().uuidString)") }

    func testTheFirstWriteNeverBlocksTheCallerOnASlowVolume() throws {
        let dir = tempLogDir()
        let release = DispatchSemaphore(value: 0)
        let log = FileLog(dir: dir, opener: { path in
            _ = release.wait(timeout: .now() + 2) // a volume that takes its time
            return try FileLog.openForAppend(path)
        })
        log.echoToStderr = false
        let began = Date()
        log.info("first")
        log.warn("second")
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5, "the caller must not wait for the open")
        release.signal()
        log.flush()
        let text = try XCTUnwrap(FS.readText(log.file))
        let first = try XCTUnwrap(text.range(of: "first")), second = try XCTUnwrap(text.range(of: "second"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound, "write order is kept")
    }

    func testTestsNeverWriteIntoTheUsersRealLog() {
        XCTAssertFalse(FileLog.shared.file.hasPrefix(AppPaths.default.logsDir),
                       "\(FileLog.shared.file) is the user's real log")
    }

    func testAnExplicitLogDirectoryIsHonoured() {
        XCTAssertEqual(FileLog.defaultDirectory(environment: ["CXNOTES_LOG_DIR": "/tmp/somewhere"], underTest: false),
                       "/tmp/somewhere")
        XCTAssertEqual(FileLog.defaultDirectory(environment: [:], underTest: false), AppPaths.default.logsDir,
                       "production is unchanged")
    }
}
