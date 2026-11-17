import SwiftUI
import AVFoundation
import WatchKit
import WatchConnectivity

@MainActor
final class WatchRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate, WCSessionDelegate {
    static let shared = WatchRecorder()
    @Published var active: CaptureRecord?
    @Published var records: [CaptureRecord] = []
    @Published var issue: String?
    @Published var starting = false
    private var recorder: AVAudioRecorder?
    private var store: CaptureStore?
    private var interruptions: NSObjectProtocol?
    private var resets: NSObjectProtocol?

    override private init() {
        super.init()
        do {
            store = try CaptureStore(root: CaptureStore.applicationRoot())
            try recover()
            try reload()
        } catch { issue = error.localizedDescription }
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
        interruptions = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  type == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in self?.stop(interrupted: true) }
        }
        resets = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.stop(interrupted: true) } }
    }

    func start() async {
        guard active == nil, !starting else { return }
        starting = true
        defer { starting = false }
        issue = nil
        do {
            guard let store else { throw CocoaError(.fileWriteUnknown) }
            let session = AVAudioSession.sharedInstance()
            let allowed = await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
            }
            guard allowed else {
                issue = "Allow microphone access in Settings to record."
                return
            }
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let record = CaptureRecord()
            // Persist identity BEFORE starting audio, so relaunch can recover it.
            try store.save(record)
            let audio = try AVAudioRecorder(url: store.audioURL(record.id), settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 24_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48_000
            ])
            audio.delegate = self
            guard audio.prepareToRecord(), audio.record() else { throw CaptureError.invalidAudio }
            recorder = audio
            active = record
            WKInterfaceDevice.current().play(.start)
            try reload()
        } catch {
            issue = "Could not start recording: \(error.localizedDescription)"
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func stop(interrupted: Bool = false) {
        guard let current = active else { return }
        let elapsed = recorder?.currentTime ?? 0
        // Clear before stop(): the delegate and interruption converge on this path.
        active = nil
        let audio = recorder
        recorder = nil
        audio?.stop()
        do {
            guard let store else { throw CocoaError(.fileWriteUnknown) }
            let file = try AVAudioFile(forReading: store.audioURL(current.id))
            let duration = max(elapsed, Double(file.length) / file.fileFormat.sampleRate)
            _ = try store.seal(current, duration: duration, interrupted: interrupted)
            try reload()
            issue = interrupted ? "Recording interrupted. The captured audio is saved." : nil
            WKInterfaceDevice.current().play(interrupted ? .failure : .stop)
            retryTransfers()
        } catch { issue = "Audio kept on watch; could not finalise: \(error.localizedDescription)" }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func retryTransfers() {
        guard let store, WCSession.default.activationState == .activated else { return }
        do {
            let outstanding = Set(WCSession.default.outstandingFileTransfers.compactMap {
                $0.file.metadata?["id"] as? String
            })
            for var record in try store.all() where record.status == .saved || record.status == .interrupted {
                guard !outstanding.contains(record.id.uuidString), !record.sha256.isEmpty else { continue }
                var diagnostics = record.diagnostics ?? CaptureDiagnostics()
                diagnostics.watchTransferQueuedAt = diagnostics.watchTransferQueuedAt ?? Date()
                record.diagnostics = diagnostics
                try store.save(record)
                let metadata: [String: Any] = ["id": record.id.uuidString,
                                             "record": try CaptureStore.encoder().encode(record)]
                WCSession.default.transferFile(store.audioURL(record.id), metadata: metadata)
            }
        } catch { issue = "Transfer pending: \(error.localizedDescription)" }
    }

    private func reload() throws { records = try store?.all() ?? [] }

    private func recover() throws {
        guard let store else { return }
        for record in try store.all() where record.status == .recording {
            do {
                let file = try AVAudioFile(forReading: store.audioURL(record.id))
                _ = try store.seal(record, duration: Double(file.length) / file.fileFormat.sampleRate, interrupted: true)
            } catch {
                var failed = record
                failed.status = .needsRecovery
                failed.issue = "The recording ended unexpectedly. Audio remains on the watch; this file may need recovery."
                try store.save(failed)
            }
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in if self.recorder === recorder { self.stop(interrupted: !flag) } }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in if self.recorder === recorder { self.stop(interrupted: true) } }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            if let error { self.issue = error.localizedDescription }
            self.retryTransfers()
            WatchDelegate.finishConnectivityTasksIfReady()
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        Task { @MainActor in
            if let raw = fileTransfer.file.metadata?["id"] as? String, let id = UUID(uuidString: raw),
               let store = self.store {
                do {
                    var record = try store.load(id)
                    var diagnostics = record.diagnostics ?? CaptureDiagnostics()
                    diagnostics.watchTransferFinishedAt = Date()
                    diagnostics.watchTransferErrorCode = error.map { ($0 as NSError).code }
                    record.diagnostics = diagnostics
                    try store.save(record)
                } catch { self.issue = "Could not save transfer diagnostics. Original audio is retained." }
            }
            if let error { self.issue = "Audio kept on watch. Transfer will retry: \(error.localizedDescription)" }
            WatchDelegate.finishConnectivityTasksIfReady()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let raw = userInfo["received"] as? String, let id = UUID(uuidString: raw),
              let hash = userInfo["sha256"] as? String else { return }
        Task { @MainActor in
            do {
                guard let store = self.store else { return }
                var record = try store.load(id)
                guard record.sha256 == hash else { return }
                record.status = .onPhone
                record.issue = nil
                try store.save(record)
                try self.reload()
            } catch { self.issue = error.localizedDescription }
            WatchDelegate.finishConnectivityTasksIfReady()
        }
    }
}

final class WatchDelegate: NSObject, WKApplicationDelegate {
    private static var connectivityTasks: [WKWatchConnectivityRefreshBackgroundTask] = []
    private var pendingObservation: NSKeyValueObservation?

    override init() {
        super.init()
        pendingObservation = WCSession.default.observe(\.hasContentPending, options: [.new]) { _, _ in
            Task { @MainActor in Self.finishConnectivityTasksIfReady() }
        }
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            if let connectivity = task as? WKWatchConnectivityRefreshBackgroundTask {
                Self.connectivityTasks.append(connectivity)
                _ = WatchRecorder.shared
            } else { task.setTaskCompletedWithSnapshot(false) }
        }
        Self.finishConnectivityTasksIfReady()
    }

    static func finishConnectivityTasksIfReady() {
        guard WCSession.default.activationState == .activated,
              !WCSession.default.hasContentPending else { return }
        connectivityTasks.forEach { $0.setTaskCompletedWithSnapshot(false) }
        connectivityTasks.removeAll()
    }
}
