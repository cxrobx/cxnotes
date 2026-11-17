import Foundation
import CryptoKit

enum CaptureStatus: String, Codable {
    case recording, saved, interrupted, needsRecovery, onPhone, uploading, uploaded

    var label: String {
        switch self {
        case .recording: return "Recording"
        case .saved: return "Waiting for iPhone"
        case .interrupted: return "Interrupted · audio saved"
        case .needsRecovery: return "Recording needs recovery"
        case .onPhone: return "Waiting for Mac"
        case .uploading: return "Sending to Mac"
        case .uploaded: return "Saved on Mac"
        }
    }
}

struct CaptureRecord: Codable, Identifiable, Equatable {
    var id: UUID
    var startedAt: Date
    var duration: TimeInterval = 0
    var bytes: Int64 = 0
    var sha256: String = ""
    var status: CaptureStatus = .recording
    var issue: String?
    var processingStatus: String?
    var diagnostics: CaptureDiagnostics?

    init(id: UUID = UUID(), startedAt: Date = Date()) {
        self.id = id
        self.startedAt = startedAt
    }
}

/// Fixed-size, content-free milestones. Enqueue time is not network delivery time.
/// Optional so old sidecars and transfers remain readable without inventing dates.
struct CaptureDiagnostics: Codable, Equatable {
    var savedAt: Date?
    var watchTransferQueuedAt: Date?
    var watchTransferFinishedAt: Date?
    var watchTransferErrorCode: Int?
    var phoneReceivedAt: Date?
    var firstUploadEnqueuedAt: Date?
    var lastUploadEnqueuedAt: Date?
    var uploadAttempts: Int?
    var lastConnectivityWaitAt: Date?
    var lastUploadFinishedAt: Date?
    var lastUploadHTTPStatus: Int?
    var lastUploadErrorCode: Int?
    var uploadAcknowledgedAt: Date?

    mutating func enqueueUpload(at date: Date = Date()) {
        firstUploadEnqueuedAt = firstUploadEnqueuedAt ?? date
        lastUploadEnqueuedAt = date
        uploadAttempts = (uploadAttempts ?? 0) + 1
    }

    func uploadHeader() throws -> String {
        try CaptureStore.encoder().encode(self).base64EncodedString()
    }
}

enum CaptureError: LocalizedError {
    case invalidAudio, conflictingID, invalidEndpoint
    var errorDescription: String? {
        switch self {
        case .invalidAudio: return "The recording is empty or its checksum does not match. The original is kept on the watch."
        case .conflictingID: return "A different recording already uses this identifier. Neither copy was replaced."
        case .invalidEndpoint: return "Use an HTTPS URL on your tailnet, without a path, password, or query."
        }
    }
}

/// One atomic sidecar per recording. Audio is never automatically deleted.
/// UI callers use the main actor; the incoming WC delegate copies before returning.
struct CaptureStore {
    let root: URL

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    static func applicationRoot() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CXNotesCaptures", isDirectory: true)
    }

    func audioURL(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".m4a") }
    func recordURL(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".json") }

    func load(_ id: UUID) throws -> CaptureRecord {
        try Self.decoder().decode(CaptureRecord.self, from: Data(contentsOf: recordURL(id)))
    }

    func all() throws -> [CaptureRecord] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { try Self.decoder().decode(CaptureRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func save(_ record: CaptureRecord) throws {
        try Self.encoder().encode(record).write(to: recordURL(record.id), options: .atomic)
    }

    func seal(_ record: CaptureRecord, duration: TimeInterval, interrupted: Bool = false) throws -> CaptureRecord {
        let audio = audioURL(record.id)
        let bytes = try audio.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0 else { throw CaptureError.invalidAudio }
        var sealed = record
        sealed.duration = duration
        sealed.bytes = Int64(bytes)
        sealed.sha256 = try Self.digest(audio)
        sealed.status = interrupted ? .interrupted : .saved
        var diagnostics = sealed.diagnostics ?? CaptureDiagnostics()
        diagnostics.savedAt = diagnostics.savedAt ?? Date()
        sealed.diagnostics = diagnostics
        try save(sealed)
        return sealed
    }

    /// Must run synchronously inside didReceive(file:): WC removes its URL on return.
    /// Retries preserve upload state and cannot overwrite another recording.
    func receive(_ incoming: CaptureRecord, from source: URL) throws -> CaptureRecord {
        let bytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard incoming.duration.isFinite, incoming.duration >= 0,
              bytes > 0, incoming.bytes == Int64(bytes),
              try Self.digest(source) == incoming.sha256 else { throw CaptureError.invalidAudio }
        if FileManager.default.fileExists(atPath: recordURL(incoming.id).path) {
            let existing = try load(incoming.id)
            guard existing.sha256 == incoming.sha256 else { throw CaptureError.conflictingID }
            // Heal an audio copy lost independently of its sidecar.
            if !FileManager.default.fileExists(atPath: audioURL(incoming.id).path) {
                try copyAtomically(source, to: audioURL(incoming.id))
            }
            return existing
        }
        try copyAtomically(source, to: audioURL(incoming.id))
        var received = incoming
        received.status = .onPhone
        received.issue = nil
        var diagnostics = received.diagnostics ?? CaptureDiagnostics()
        diagnostics.phoneReceivedAt = Date()
        received.diagnostics = diagnostics
        try save(received)
        return received
    }

    private func copyAtomically(_ source: URL, to destination: URL) throws {
        let temporary = root.appendingPathComponent(UUID().uuidString + ".partial")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: source, to: temporary)
        // A crash between the audio move and sidecar write is safe to retry.
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try Self.digest(destination) == Self.digest(source) else { throw CaptureError.conflictingID }
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

enum CaptureEndpoint {
    static let defaultURL = "https://cxs-mac-mini.tailbff47a.ts.net:8931"

    static func validated(_ text: String) throws -> URL {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", let host = parts.host, host.hasSuffix(".ts.net"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url else {
            throw CaptureError.invalidEndpoint
        }
        return url
    }
}
