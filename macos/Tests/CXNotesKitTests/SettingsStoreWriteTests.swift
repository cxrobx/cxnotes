import XCTest
@testable import CXNotesKit

/// #11/#12 from the adversarial review: the store shares config.json with
/// the user and the Node scripts, so a write must merge into the CURRENT
/// file, and a write that did not land must say so.
final class SettingsStoreWriteTests: XCTestCase {
    var dir: String!
    var path: String { join(dir, "config.json") }

    override func setUp() {
        dir = join(NSTemporaryDirectory(), "cxnotes-store-\(UUID().uuidString)")
        FS.mkdirp(dir)
    }

    override func tearDown() {
        chmod(dir, 0o755)
        try? FileManager.default.removeItem(atPath: dir)
    }

    func testAWriteKeepsKeysAnotherWriterAddedSinceLoad() {
        XCTAssertTrue(JSONFile.write(["retentionDays": 7], to: path))
        let store = SettingsStore(path: path, defaults: [:])
        // The user (or a Node script) turns strict mode on after the app loaded.
        XCTAssertTrue(JSONFile.write(["retentionDays": 7, "llmProviderStrict": true, "futureKey": "kept"], to: path))
        store.set("retentionDays", 30)
        let disk = JSONFile.read(path)!
        XCTAssertEqual(disk["llmProviderStrict"], true, "privacy: strict mode must survive (invariant #5)")
        XCTAssertEqual(disk["futureKey"], "kept", "unknown keys are preserved")
        XCTAssertEqual(disk["retentionDays"], 30)
        XCTAssertEqual(store.get("llmProviderStrict"), true, "the store sees the merged file")
    }

    func testADeleteKeepsKeysAnotherWriterAddedSinceLoad() {
        XCTAssertTrue(JSONFile.write(["micDevice": "Desk Mic"], to: path))
        let store = SettingsStore(path: path, defaults: [:])
        XCTAssertTrue(JSONFile.write(["micDevice": "Desk Mic", "llmProviderStrict": true], to: path))
        store.delete("micDevice")
        let disk = JSONFile.read(path)!
        XCTAssertEqual(disk["llmProviderStrict"], true)
        XCTAssertTrue(disk["micDevice"].isNull)
    }

    func testAFailedWriteIsReportedAndNotPretendedInMemory() {
        XCTAssertTrue(JSONFile.write(["retentionDays": 7], to: path))
        let store = SettingsStore(path: path, defaults: [:])
        chmod(dir, 0o500) // the atomic temp file cannot be created
        let ok = store.set("retentionDays", 30)
        XCTAssertFalse(ok, "the caller is told the save failed")
        XCTAssertEqual(store.get("retentionDays"), 7, "nothing claims a value that never reached the disk")
        XCTAssertFalse(store.clear())
        XCTAssertEqual(store.get("retentionDays"), 7)
    }
}
