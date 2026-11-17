import XCTest
@testable import CaptureCore

final class CaptureStoreTests: XCTestCase {
    func testLegacySidecarDoesNotInventTransferTimes() throws {
        let old = Data("""
        {"id":"A5E50140-049B-40AA-B020-C74ED35FD725","startedAt":"2026-11-16T12:00:00Z",
         "duration":28,"bytes":20,"sha256":"abc","status":"uploaded"}
        """.utf8)
        let record = try CaptureStore.decoder().decode(CaptureRecord.self, from: old)
        XCTAssertNil(record.diagnostics)
        XCTAssertEqual(record.status, .uploaded)
    }

    func testHandoffMilestonesSurviveRelaunchAndDuplicateReceipt() throws {
        let watch = try temporaryStore()
        let phone = try temporaryStore()
        defer {
            try? FileManager.default.removeItem(at: watch.root)
            try? FileManager.default.removeItem(at: phone.root)
        }
        let record = CaptureRecord()
        try Data("retained audio".utf8).write(to: watch.audioURL(record.id))
        var sealed = try watch.seal(record, duration: 28)
        let savedAt = try XCTUnwrap(sealed.diagnostics?.savedAt)
        sealed.diagnostics?.watchTransferQueuedAt = savedAt.addingTimeInterval(1)
        var received = try phone.receive(sealed, from: watch.audioURL(record.id))
        let phoneReceivedAt = try XCTUnwrap(received.diagnostics?.phoneReceivedAt)
        XCTAssertGreaterThanOrEqual(phoneReceivedAt, savedAt)
        received.diagnostics?.enqueueUpload(at: phoneReceivedAt.addingTimeInterval(5))
        received.diagnostics?.lastUploadErrorCode = -1009
        received.diagnostics?.enqueueUpload(at: phoneReceivedAt.addingTimeInterval(60))
        received.status = .uploading
        try phone.save(received)
        let reloaded = try CaptureStore(root: phone.root).load(record.id)
        XCTAssertEqual(reloaded.diagnostics?.uploadAttempts, 2)
        // The established sidecar ISO-8601 format retains whole seconds.
        XCTAssertEqual(try XCTUnwrap(reloaded.diagnostics?.phoneReceivedAt).timeIntervalSince1970,
                       floor(phoneReceivedAt.timeIntervalSince1970))
        XCTAssertEqual(try XCTUnwrap(reloaded.diagnostics?.firstUploadEnqueuedAt).timeIntervalSince1970,
                       floor(phoneReceivedAt.timeIntervalSince1970) + 5)
        let duplicate = try phone.receive(sealed, from: watch.audioURL(record.id))
        XCTAssertEqual(duplicate, reloaded)
        let header = try XCTUnwrap(duplicate.diagnostics).uploadHeader()
        let data = try XCTUnwrap(Data(base64Encoded: header))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["uploadAttempts"] as? Int, 2)
        XCTAssertEqual(json["lastUploadErrorCode"] as? Int, -1009)
        XCTAssertLessThan(header.count, 4096)
    }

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
