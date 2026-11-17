import SwiftUI
import AVKit

@main
struct CXNotesPhoneApp: App {
    @UIApplicationDelegateAdaptor(PhoneDelegate.self) var delegate
    @StateObject private var model = PhoneModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup { RecordingInbox(model: model) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await model.resumeUploads() } }
            }
    }
}

struct RecordingInbox: View {
    @ObservedObject var model: PhoneModel
    @State private var settings = false
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Record from your wrist", systemImage: "applewatch")
                        .font(.headline)
                    Text("Add CXNotes → Record to your watch face. Tap it to start, then Stop & save on the watch. Recordings arrive here automatically.")
                        .foregroundStyle(.secondary)
                }
                Section("Recordings") {
                    if model.records.isEmpty {
                        ContentUnavailableView("No recordings yet", systemImage: "waveform",
                            description: Text("Your first watch recording will appear here, even when the Mac is offline."))
                    }
                    ForEach(model.records) { record in
                        NavigationLink {
                            RecordingDetail(model: model, id: record.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.startedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                    .font(.headline)
                                Text(Duration.seconds(record.duration), format: .time(pattern: .hourMinuteSecond))
                                    .monospacedDigit().foregroundStyle(.secondary)
                                Text(record.status.label).font(.subheadline).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                        .accessibilityIdentifier("recording-\(record.id.uuidString)")
                    }
                }
                if let issue = model.issue { Section { Text(issue).foregroundStyle(.secondary) } }
            }
            .navigationTitle("CXNotes")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { settings = true }
                        .accessibilityIdentifier("settings")
                }
            }
            .sheet(isPresented: $settings) { ReceiverSettings(model: model) }
            .refreshable { await model.resumeUploads() }
        }
        .tint(.red)
    }
}

struct RecordingDetail: View {
    @ObservedObject var model: PhoneModel
    let id: UUID
    @State private var player: AVPlayer?
    var body: some View {
        List {
            if let record = model.records.first(where: { $0.id == id }) {
                Section("Recording") {
                    LabeledContent("Started") { Text(record.startedAt, format: .dateTime).textSelection(.enabled) }
                    LabeledContent("Duration") {
                        Text(Duration.seconds(record.duration), format: .time(pattern: .hourMinuteSecond)).monospacedDigit()
                    }
                    LabeledContent("Status", value: record.status.label)
                    if let issue = record.issue { Text(issue).foregroundStyle(.secondary) }
                }
                if let url = model.audioURL(id), FileManager.default.fileExists(atPath: url.path) {
                    Section {
                        Button("Play recording", systemImage: "play.fill") {
                            if player == nil { player = AVPlayer(url: url) }
                            player?.play()
                        }
                        Button("Pause", systemImage: "pause.fill") { player?.pause() }
                        ShareLink(item: url) { Label("Share audio", systemImage: "square.and.arrow.up") }
                    }
                }
                Section {
                    if record.status != .uploaded {
                        Button("Retry upload", systemImage: "arrow.clockwise") { Task { await model.resumeUploads() } }
                            .accessibilityIdentifier("retryUpload")
                    } else {
                        Button("Check processing", systemImage: "arrow.clockwise") { Task { await model.refreshResult(record) } }
                        Text("Processing: \(model.results[id]?.status ?? record.processingStatus ?? "queued")")
                        if (model.results[id]?.status ?? record.processingStatus) == "failed" {
                            Button("Retry processing") { Task { await model.retryProcessing(record) } }
                        }
                    }
                } footer: {
                    Text("Original audio stays on your watch and iPhone. Transcription runs on your Mac; summaries use your CXNotes provider settings.")
                }
                if let result = model.results[id] {
                    if let error = result.error { Section("Processing issue") { Text(error) } }
                    if let summary = result.summary { Section("Summary") { Text(summary).textSelection(.enabled) } }
                    if let transcript = result.transcript { Section("Transcript") { Text(transcript).textSelection(.enabled) } }
                }
            }
        }
        .navigationTitle("Recording")
        .navigationBarTitleDisplayMode(.inline)
        .task { if let record = model.records.first(where: { $0.id == id }) { await model.refreshResult(record) } }
        .onDisappear { player?.pause() }
    }
}

struct ReceiverSettings: View {
    @ObservedObject var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var endpoint = ""
    @State private var issue: String?
    var body: some View {
        NavigationStack {
            Form {
                Section("Mac receiver") {
                    TextField("HTTPS tailnet URL", text: $endpoint, axis: .vertical)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("receiverURL")
                    Button("Save connection") {
                        do { try model.saveEndpoint(endpoint); issue = nil }
                        catch { issue = error.localizedDescription }
                    }
                    .accessibilityIdentifier("saveConnection")
                    Button("Test connection") { Task { await model.checkConnection() } }
                    if let issue { Text(issue).foregroundStyle(.secondary).accessibilityIdentifier("settingsError") }
                    if let status = model.connectionStatus { Text(status).foregroundStyle(.secondary) }
                }
                Section("How it works") {
                    Text("Keep Tailscale connected on your iPhone. Your watch transfers audio to this phone; this phone buffers uploads until the Mac is reachable.")
                    Text("No inference keys are stored on the watch or phone.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { endpoint = model.endpoint }
        }
        .tint(.red)
    }
}
