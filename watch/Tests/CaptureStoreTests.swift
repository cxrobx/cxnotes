import XCTest
@testable import CaptureCore

final class CaptureStoreTests: XCTestCase {
    private func temporaryStore() throws -> CaptureStore {
        try CaptureStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    func testSealedAudioSurvivesRelaunchAndDuplicateTransferPreservesUploadState() throws {
        let watch = try temporaryStore()
        let phone = try temporaryStore()
        defer {
            try? FileManager.default.removeItem(at: watch.root)
            try? FileManager.default.removeItem(at: phone.root)
        }
        let record = CaptureRecord()
        try watch.save(record)
        try Data("actual audio bytes".utf8).write(to: watch.audioURL(record.id))
        let sealed = try watch.seal(record, duration: 3600)
        XCTAssertEqual(try CaptureStore(root: watch.root).load(record.id).sha256, sealed.sha256)
        var received = try phone.receive(sealed, from: watch.audioURL(record.id))
        XCTAssertEqual(received.status, .onPhone)
        received.status = .uploaded
        try phone.save(received)
        let duplicate = try phone.receive(sealed, from: watch.audioURL(record.id))
        XCTAssertEqual(duplicate.status, .uploaded)
        XCTAssertEqual(try phone.all().count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: watch.audioURL(record.id).path))
    }

    func testCorruptTransferNeverAcknowledgesOrReplacesOriginal() throws {
        let watch = try temporaryStore()
        let phone = try temporaryStore()
        defer {
            try? FileManager.default.removeItem(at: watch.root)
            try? FileManager.default.removeItem(at: phone.root)
        }
        let record = CaptureRecord()
        try Data("first".utf8).write(to: watch.audioURL(record.id))
        let first = try watch.seal(record, duration: 20)
        _ = try phone.receive(first, from: watch.audioURL(record.id))
        try Data("other".utf8).write(to: watch.audioURL(record.id))
        XCTAssertThrowsError(try phone.receive(first, from: watch.audioURL(record.id)))
        let conflicting = try watch.seal(record, duration: 20)
        XCTAssertThrowsError(try phone.receive(conflicting, from: watch.audioURL(record.id)))
        XCTAssertEqual(try Data(contentsOf: phone.audioURL(record.id)), Data("first".utf8))
    }

    func testInterruptedAudioAndOtherRecordingsPersistIndependently() throws {
        let store = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let first = CaptureRecord()
        let second = CaptureRecord()
        try store.save(first)
        try store.save(second)
        try Data("recovered".utf8).write(to: store.audioURL(first.id))
        _ = try store.seal(first, duration: 42, interrupted: true)
        XCTAssertEqual(try store.load(first.id).status, .interrupted)
        XCTAssertEqual(try store.load(second.id).status, .recording)
    }

    func testOnlySecureTailnetEndpointIsAccepted() throws {
        XCTAssertNoThrow(try CaptureEndpoint.validated(CaptureEndpoint.defaultURL))
        for url in ["http://localhost:8931", "https://example.com", "https://mini.ts.net/?token=secret", "https://user:pass@mini.ts.net", "https://mini.ts.net/api"] {
            XCTAssertThrowsError(try CaptureEndpoint.validated(url), url)
        }
    }
}
