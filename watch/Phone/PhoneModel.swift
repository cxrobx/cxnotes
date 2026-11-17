import SwiftUI
import WatchConnectivity
import Network

private final class ResponseBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data: [Int: Data] = [:]
    func append(_ chunk: Data, id: Int) {
        lock.lock(); defer { lock.unlock() }
        if (data[id]?.count ?? 0) + chunk.count <= 65_536 { data[id, default: Data()].append(chunk) }
    }
    func take(_ id: Int) -> Data {
        lock.lock(); defer { lock.unlock() }
        return data.removeValue(forKey: id) ?? Data()
    }
}

struct MacReceipt: Decodable {
    let id: String
    let sha256: String
    let bytes: Int64
    let status: String
}

struct ProcessingResult: Decodable {
    let status: String
    let transcript: String?
    let summary: String?
    let error: String?
}

@MainActor
final class PhoneModel: NSObject, ObservableObject, WCSessionDelegate, URLSessionDataDelegate {
    static let shared = PhoneModel()
    @Published var records: [CaptureRecord] = []
    @Published var issue: String?
    @Published var endpoint = UserDefaults.standard.string(forKey: "captureEndpoint") ?? CaptureEndpoint.defaultURL
    @Published var connectionStatus: String?
    @Published var results: [UUID: ProcessingResult] = [:]
    var backgroundCompletion: (() -> Void)?
    private var store: CaptureStore?
    private var reconciling = false
    private let monitor = NWPathMonitor()
    nonisolated private let buffers = ResponseBuffer()
    private let testing = ProcessInfo.processInfo.arguments.contains("--ui-testing")
    private lazy var uploads: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "io.cxventures.cxnoteswatch.uploads")
        config.waitsForConnectivity = true
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 1
        config.timeoutIntervalForResource = 86_400
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    override private init() {
        super.init()
        do {
            let root = testing ? FileManager.default.temporaryDirectory.appendingPathComponent("CXNotesUITest") : CaptureStore.applicationRoot()
            store = try CaptureStore(root: root)
            if testing {
                // A durable UI fixture, never a real recording or an upload.
                var record = CaptureRecord(id: UUID(uuidString: "A5E50140-049B-40AA-B020-C74ED35FD725")!, startedAt: Date(timeIntervalSince1970: 1_794_830_400))
                record.duration = 3720
                record.status = .onPhone
                record.issue = "Mac is offline. Audio is safe on this iPhone."
                try store?.save(record)
            }
            try reload()
        } catch { issue = "Could not open recordings: \(error.localizedDescription)" }
        guard !testing else { return }
        _ = uploads // Reattach to background transfers on cold launch.
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in await self?.resumeUploads() }
        }
        monitor.start(queue: DispatchQueue(label: "CXNotes.network"))
    }

    func audioURL(_ id: UUID) -> URL? { store?.audioURL(id) }
    func reload() throws { records = try store?.all() ?? [] }

    func saveEndpoint(_ value: String) throws {
        endpoint = try CaptureEndpoint.validated(value).absoluteString
        UserDefaults.standard.set(endpoint, forKey: "captureEndpoint")
        connectionStatus = nil
    }

    func checkConnection() async {
        connectionStatus = "Connecting…"
        do {
            let url = try CaptureEndpoint.validated(endpoint).appendingPathComponent("health")
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let health = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  health["service"] as? String == "cxnotes-watch" else { throw URLError(.badServerResponse) }
            connectionStatus = "Mac connected"
        } catch { connectionStatus = "Cannot reach the Mac. Check Tailscale and the receiver." }
    }

    func resumeUploads() async {
        guard !testing, !reconciling, let store else { return }
        reconciling = true
        defer { reconciling = false }
        do {
            let base = try CaptureEndpoint.validated(endpoint)
            let tasks = await uploads.allTasks
            let pending = Set(tasks.compactMap(\.taskDescription))
            for var record in try store.all() where record.status == .onPhone || record.status == .uploading {
                guard !pending.contains(record.id.uuidString) else { continue }
                guard FileManager.default.fileExists(atPath: store.audioURL(record.id).path) else {
                    record.issue = "Audio file is missing. Retry transfer from the watch."
                    record.status = .onPhone
                    try store.save(record)
                    continue
                }
                var diagnostics = record.diagnostics ?? CaptureDiagnostics()
                diagnostics.enqueueUpload()
                record.diagnostics = diagnostics
                var request = URLRequest(url: base.appendingPathComponent("v1/recordings/\(record.id.uuidString)"))
                request.httpMethod = "PUT"
                request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
                request.setValue(record.sha256, forHTTPHeaderField: "X-CXNotes-SHA256")
                request.setValue(ISO8601DateFormatter().string(from: record.startedAt), forHTTPHeaderField: "X-CXNotes-Started-At")
                request.setValue(String(record.duration), forHTTPHeaderField: "X-CXNotes-Duration")
                request.setValue(String(record.bytes), forHTTPHeaderField: "Content-Length")
                request.setValue(try diagnostics.uploadHeader(), forHTTPHeaderField: "X-CXNotes-Diagnostics")
                let task = uploads.uploadTask(with: request, fromFile: store.audioURL(record.id))
                task.taskDescription = record.id.uuidString
                record.status = .uploading
                record.issue = nil
                try store.save(record)
                task.resume()
            }
            try reload()
        } catch { issue = "Upload pending: \(error.localizedDescription)" }
    }

    func refreshResult(_ record: CaptureRecord) async {
        guard record.status == .uploaded else { return }
        do {
            let base = try CaptureEndpoint.validated(endpoint)
            let (data, response) = try await URLSession.shared.data(from: base.appendingPathComponent("v1/recordings/\(record.id.uuidString)"))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let result = try JSONDecoder().decode(ProcessingResult.self, from: data)
            results[record.id] = result
            var updated = try store?.load(record.id)
            updated?.processingStatus = result.status
            if let updated { try store?.save(updated) }
            try reload()
        } catch { issue = "Audio is saved on the Mac. Could not check processing yet." }
    }

    func retryProcessing(_ record: CaptureRecord) async {
        do {
            let base = try CaptureEndpoint.validated(endpoint)
            var request = URLRequest(url: base.appendingPathComponent("v1/recordings/\(record.id.uuidString)/retry"))
            request.httpMethod = "POST"
            let (_, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            await refreshResult(record)
        } catch { issue = "Could not retry processing. Your audio is still saved." }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // Copy this temporary WC URL synchronously, BEFORE returning to the OS.
        do {
            guard let metadata = file.metadata, let data = metadata["record"] as? Data else { throw CaptureError.invalidAudio }
            let record = try CaptureStore.decoder().decode(CaptureRecord.self, from: data)
            let store = try CaptureStore(root: CaptureStore.applicationRoot())
            let received = try store.receive(record, from: file.fileURL)
            session.transferUserInfo(["received": received.id.uuidString, "sha256": received.sha256])
            Task { @MainActor in
                do { try self.reload() } catch { self.issue = error.localizedDescription }
                await self.resumeUploads()
            }
        } catch {
            // No acknowledgement: watch retains the file and can retry it.
            Task { @MainActor in self.issue = "Watch transfer failed: \(error.localizedDescription)" }
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            if let error { self.issue = error.localizedDescription }
            await self.resumeUploads()
        }
    }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffers.append(data, id: dataTask.taskIdentifier)
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let data = buffers.take(task.taskIdentifier)
        guard let rawID = task.taskDescription, let id = UUID(uuidString: rawID) else { return }
        let code = (task.response as? HTTPURLResponse)?.statusCode
        let receipt = try? JSONDecoder().decode(MacReceipt.self, from: data)
        Task { @MainActor in
            do {
                guard let store = self.store else { return }
                var record = try store.load(id)
                var diagnostics = record.diagnostics ?? CaptureDiagnostics()
                diagnostics.lastUploadFinishedAt = Date()
                diagnostics.lastUploadHTTPStatus = code
                diagnostics.lastUploadErrorCode = error.map { ($0 as NSError).code }
                if error == nil, code == 200 || code == 201,
                   let receipt, UUID(uuidString: receipt.id) == id,
                   receipt.sha256 == record.sha256, receipt.bytes == record.bytes {
                    record.status = .uploaded
                    record.processingStatus = receipt.status
                    record.issue = nil
                    diagnostics.uploadAcknowledgedAt = Date()
                } else {
                    record.status = .onPhone
                    record.issue = "Audio is safe on this iPhone. Could not upload\(code.map { " (HTTP \($0))" } ?? ""). Retry when the Mac and Tailscale are connected."
                }
                record.diagnostics = diagnostics
                try store.save(record)
                try self.reload()
            } catch { self.issue = error.localizedDescription }
        }
    }

    nonisolated func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        guard let raw = task.taskDescription, let id = UUID(uuidString: raw) else { return }
        Task { @MainActor in
            do {
                guard let store = self.store else { return }
                var record = try store.load(id)
                var diagnostics = record.diagnostics ?? CaptureDiagnostics()
                diagnostics.lastConnectivityWaitAt = Date()
                record.diagnostics = diagnostics
                try store.save(record)
            } catch { self.issue = "Could not save transfer diagnostics. Original audio is retained." }
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

final class PhoneDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        PhoneModel.shared.backgroundCompletion = completionHandler
    }
}
