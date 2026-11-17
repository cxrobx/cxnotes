import SwiftUI

@main
struct CXNotesWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchDelegate.self) var delegate
    @StateObject private var recorder = WatchRecorder.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            WatchRecorderView(recorder: recorder)
                .onOpenURL { url in
                    guard url.scheme == "cxnoteswatch", url.host == "record" else { return }
                    Task { await recorder.start() }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { recorder.retryTransfers() }
        }
    }
}

struct WatchRecorderView: View {
    @ObservedObject var recorder: WatchRecorder

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if let active = recorder.active {
                        Label("Recording", systemImage: "mic.fill")
                            .foregroundStyle(.red)
                            .font(.headline)
                        Text(active.startedAt, style: .timer)
                            .font(.largeTitle).monospacedDigit()
                            .accessibilityIdentifier("recordingTimer")
                        Button(role: .destructive) { recorder.stop() } label: {
                            Label("Stop & save", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("stopRecording")
                        Text("Keep recording with your wrist down.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "mic.circle.fill")
                            .font(.largeTitle).foregroundStyle(.red)
                        Button { Task { await recorder.start() } } label: {
                            Label(recorder.starting ? "Starting…" : "Record", systemImage: "record.circle")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent).tint(.red)
                        .disabled(recorder.starting)
                        .accessibilityIdentifier("startRecording")
                        if let latest = recorder.records.first {
                            Text(latest.status == .onPhone ? "Saved on iPhone" : latest.status.label)
                                .font(.footnote).foregroundStyle(.secondary)
                            if let issue = latest.issue { Text(issue).font(.footnote) }
                        } else {
                            Text("Tap Record here or on your watch face.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if recorder.records.contains(where: { $0.status == .saved || $0.status == .interrupted }) {
                            Button("Retry transfer") { recorder.retryTransfers() }
                        }
                    }
                    if let issue = recorder.issue {
                        Text(issue).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
            }
            .navigationTitle("CXNotes")
        }
    }
}
