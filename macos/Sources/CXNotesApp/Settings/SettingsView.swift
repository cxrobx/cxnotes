import SwiftUI
import CXNotesKit
import CXNotesFiling

/// The settings window's SwiftUI tree — the port of `renderer/index.html` and
/// the styling intent of `renderer/styles.css`. Thin over `SettingsViewModel`:
/// no logic here beyond layout.
///
/// Glass (invariant #18): the window's material is an `NSVisualEffectView`
/// (see `SettingsWindowPresenter`); the SIDEBAR paints the chrome tint and the
/// CONTENT column the pane tint, both from `Glass.transparencyToAlphas`, and
/// nothing else paints a pane tint on top of them. Sections are a faint white
/// wash (`--bg-surface`), not a second pane. Inputs stay opaque (`--bg-input`).
enum SettingsStyle {
    /// `--surface-pane: 28 26 23` (the settings sheet's slightly darker pane).
    static let pane = Color(red: 28 / 255, green: 26 / 255, blue: 23 / 255)
    static let chrome = Palette.surfaceChrome
    /// `--bg-input` — opaque on purpose, so a field never turns to glass.
    static let input = Color(red: 35 / 255, green: 32 / 255, blue: 28 / 255)
    static let surface = Color.white.opacity(0.045)
    static let border = Color.white.opacity(0.07)
    static let textPrimary = Color.white
    static let textSecondary = Color(red: 222 / 255, green: 220 / 255, blue: 217 / 255)
    static let textMuted = Color(red: 182 / 255, green: 179 / 255, blue: 175 / 255)
    static let textSubtle = Color(red: 150 / 255, green: 147 / 255, blue: 143 / 255)
}

public struct SettingsRootView: View {
    @ObservedObject var model: SettingsViewModel

    public init(model: SettingsViewModel) { self.model = model }

    public var body: some View {
        let alphas = model.glassAlphas
        HStack(spacing: 0) {
            SettingsSidebar(model: model)
                .frame(width: 208)
                .background(SettingsStyle.chrome.opacity(alphas.chrome))
            VStack(spacing: 0) {
                if model.isRecording { RecordingIndicator(model: model) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) { paneBody }
                        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(model.pane) // each pane scrolls from the top
                SettingsFooter(model: model)
            }
            .background(SettingsStyle.pane.opacity(alphas.pane))
        }
        .foregroundColor(SettingsStyle.textPrimary)
        .overlay { if let o = model.overlay { ProcessingOverlayView(overlay: o) } }
        .overlay(alignment: .topTrailing) { ToastStack(model: model) }
        .background(shortcuts)
        .preferredColorScheme(.dark)
        .frame(minWidth: 760, minHeight: 540)
    }

    @ViewBuilder private var paneBody: some View {
        switch model.pane {
        case .recording: RecordingPane(model: model)
        case .calendar: CalendarPane(model: model)
        case .notes: NotesPane(model: model)
        case .recordings: RecordingsPane(model: model)
        case .storage: StoragePane(model: model)
        case .appearance: AppearancePane(model: model)
        case .general: GeneralPane(model: model)
        }
    }

    /// Cmd-S save, Cmd-R refresh recordings, Cmd-D check dependencies.
    private var shortcuts: some View {
        ZStack {
            Button("") { Task { await model.save() } }.keyboardShortcut("s", modifiers: .command)
            Button("") { Task { await model.refreshRecordingsShortcut() } }.keyboardShortcut("r", modifiers: .command)
            Button("") { Task { await model.checkDependenciesShortcut() } }.keyboardShortcut("d", modifiers: .command)
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}

// MARK: - Chrome

struct SettingsSidebar: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Palette.accent).frame(width: 28, height: 28)
                    .overlay(Image(systemName: "waveform").font(.system(size: 13, weight: .semibold)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("CXNotes").font(.system(size: 13, weight: .semibold))
                    Text("Private meeting capture").font(.system(size: 11)).foregroundColor(SettingsStyle.textSubtle)
                }
            }
            .padding(.top, 36).padding(.bottom, 14).padding(.horizontal, 6)

            ForEach(SettingsPane.allCases) { pane in
                Button { model.pane = pane } label: {
                    HStack(spacing: 9) {
                        Image(systemName: pane.symbol).frame(width: 16)
                        Text(pane.title)
                        Spacer()
                    }
                    .font(.system(size: 13))
                    .padding(.vertical, 6).padding(.horizontal, 8)
                    .foregroundColor(model.pane == pane ? Palette.accent : SettingsStyle.textSecondary)
                    .background(model.pane == pane ? Palette.accent.opacity(0.1) : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.pane == pane ? .isSelected : [])
            }
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                Label("Private by design", systemImage: "lock").font(.system(size: 11, weight: .semibold))
                Text("Recording and transcription never leave this Mac. Summaries use the AI provider you choose.")
                    .font(.system(size: 11)).foregroundColor(SettingsStyle.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(SettingsStyle.surface)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(.horizontal, 10).padding(.bottom, 12)
    }
}

struct SettingsFooter: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        HStack {
            Text(model.version).font(.system(size: 11)).foregroundColor(SettingsStyle.textSubtle)
            if model.isDirty {
                Text("Unsaved changes").font(.system(size: 11)).foregroundColor(SettingsStyle.textMuted)
            }
            Spacer()
            Button("Reset") { Task { await model.resetSettings() } }
            Button("Save Changes") { Task { await model.save() } }.buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(Color.white.opacity(0.05))
        .overlay(alignment: .top) { Rectangle().fill(SettingsStyle.border).frame(height: 1) }
    }
}

struct RecordingIndicator: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(Palette.record).frame(width: 8, height: 8)
                Text("Recording").font(.system(size: 12, weight: .semibold))
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(model.timerText(now: ctx.date)).font(.system(size: 12, design: .monospaced))
                }
                Spacer()
            }
            if let provider = model.companionProvider {
                Text("Using \(provider) transcript").font(.system(size: 11)).foregroundColor(SettingsStyle.textMuted)
            }
            LevelMeter(label: "System", level: model.systemLevel)
            if model.recordingIndicatorMode == "dual" { LevelMeter(label: "Mic", level: model.micLevel) }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(Palette.record.opacity(0.08))
    }
}

struct LevelMeter: View {
    let label: String
    let level: Double

    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 10)).foregroundColor(SettingsStyle.textSubtle).frame(width: 44, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule().fill(colour).frame(width: geo.size.width * CGFloat(min(1, max(0, level))))
                }
            }
            .frame(height: 5)
        }
        .accessibilityElement().accessibilityLabel("\(label) level")
        .accessibilityValue("\(Int((level * 100).rounded())) percent")
    }

    private var colour: Color {
        switch SettingsPresenters.meterLevel(level) {
        case .hot: return Palette.record
        case .medium: return Palette.warning
        case .normal: return Palette.ok
        }
    }
}

struct ProcessingOverlayView: View {
    let overlay: ProcessingOverlay

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
            VStack(spacing: 10) {
                ProgressView().controlSize(.large)
                Text(overlay.stage).font(.system(size: 15, weight: .semibold))
                Text(overlay.message).font(.system(size: 12)).foregroundColor(SettingsStyle.textMuted)
                ProgressView(value: min(100, max(0, overlay.progress)), total: 100).frame(width: 240)
                Text("\(SettingsPresenters.jsNumberText(overlay.progress))%").font(.system(size: 11, design: .monospaced))
            }
            .padding(24)
            .background(SettingsStyle.input)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        // Blocks the window beneath while a user-started job runs; Escape does
        // not dismiss it (app.js swallowed Escape while it showed).
        .contentShape(Rectangle())
        .onTapGesture {}
    }
}

struct ToastStack: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(model.toasts) { toast in
                HStack(alignment: .top, spacing: 8) {
                    Text(toast.kind.icon)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(toast.kind.title).font(.system(size: 12, weight: .semibold))
                        Text(toast.message).font(.system(size: 12)).foregroundColor(SettingsStyle.textSecondary)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button { model.dismissToast(toast.id) } label: { Image(systemName: "xmark").font(.system(size: 10)) }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss")
                }
                .padding(10)
                .frame(width: 300, alignment: .leading)
                .background(SettingsStyle.input)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(radius: 8)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(16)
        .animation(.easeOut(duration: Double(SettingsPresenters.toastExitMs) / 1000), value: model.toasts)
    }
}

// MARK: - Building blocks

struct PaneHead: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 22, weight: .semibold))
            Text(subtitle).font(.system(size: 13)).foregroundColor(SettingsStyle.textMuted)
        }
        .padding(.bottom, 4)
    }
}

struct SettingsSection<Trailing: View, Content: View>: View {
    let title: String
    let trailing: Trailing
    let content: Content

    init(_ title: String, @ViewBuilder trailing: () -> Trailing, @ViewBuilder content: () -> Content) {
        self.title = title; self.trailing = trailing(); self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).kerning(1.1)
                    .foregroundColor(SettingsStyle.textSubtle)
                Spacer()
                trailing
            }
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsStyle.surface)
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(SettingsStyle.border))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension SettingsSection where Trailing == EmptyView {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.init(title, trailing: { EmptyView() }, content: content)
    }
}

struct FieldLabel: View {
    let title: String
    let detail: String?
    init(_ title: String, _ detail: String? = nil) { self.title = title; self.detail = detail }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 13, weight: .medium))
            if let detail {
                Text(detail).font(.system(size: 11)).foregroundColor(SettingsStyle.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ToggleRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var disabled = false

    var body: some View {
        // Label left, switch on one shared right edge (the old
        // `.checkbox-label` row, gotcha #11's layout).
        HStack(alignment: .top, spacing: 16) {
            FieldLabel(title, detail)
            Spacer(minLength: 0)
            Toggle(title, isOn: $isOn).toggleStyle(.switch).labelsHidden().disabled(disabled)
        }
    }
}

struct NoteText: View {
    let note: FieldNote?
    var body: some View {
        if let note {
            Text(note.text).font(.system(size: 11))
                .foregroundColor(note.isWarning ? Palette.warning : SettingsStyle.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct InfoNotice: View {
    let text: Text
    init(_ text: Text) { self.text = text }
    var body: some View {
        text.font(.system(size: 12)).foregroundColor(SettingsStyle.textSecondary)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.accent.opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// An opaque text field (`--bg-input`).
struct InputField: View {
    let placeholder: String
    @Binding var text: String
    var width: CGFloat?
    var readOnly = false

    var body: some View {
        Group {
            if readOnly {
                Text(text.isEmpty ? placeholder : text)
                    .foregroundColor(text.isEmpty ? SettingsStyle.textSubtle : SettingsStyle.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            } else {
                TextField("", text: $text, prompt: Text(placeholder).foregroundColor(SettingsStyle.textSubtle))
                    .textFieldStyle(.plain)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(width: width)
        .background(SettingsStyle.input)
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(SettingsStyle.border))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

func asyncButton(_ title: String, _ action: @escaping () async -> Void) -> some View {
    Button(title) { Task { await action() } }
}

// MARK: - Panes

struct RecordingPane: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        PaneHead(title: "Recording", subtitle: "Dual-track capture with on-device transcription and speaker-aware notes.")

        SettingsSection("System Status", trailing: { asyncButton("Refresh") { await model.loadDependencies() } }) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10)], alignment: .leading, spacing: 10) {
                ForEach(SettingsPresenters.dependencyRows, id: \.key) { row in
                    HStack(spacing: 10) {
                        StatusIcon(status: model.dependencyStatus(row.key))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.title).font(.system(size: 12, weight: .semibold))
                            Text(row.subtitle).font(.system(size: 11)).foregroundColor(SettingsStyle.textSubtle)
                        }
                    }
                }
            }
        }

        SettingsSection("Audio Configuration") {
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Recording Mode", "Choose single-track (system only) or dual-track (system + mic)")
                Picker("Recording Mode", selection: $model.recordingMode) {
                    Text("System Only").tag("system")
                    Text("Dual Track").tag("dual")
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 260)
            }

            if model.recordingMode == "dual" {
                VStack(alignment: .leading, spacing: 8) {
                    FieldLabel("Microphone Device", "Select which microphone to use for voice capture")
                    HStack {
                        Picker("Microphone Device", selection: $model.micDevice) {
                            ForEach(model.micOptions, id: \.value) { Text($0.label).tag($0.value) }
                        }
                        .labelsHidden()
                        asyncButton("Refresh") { await model.refreshMicDevices() }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    FieldLabel("Speaker Labels", "Labels used to identify speakers in transcripts and notes")
                    HStack(spacing: 12) {
                        Text("System:").font(.system(size: 12)).foregroundColor(SettingsStyle.textMuted)
                        InputField(placeholder: "Remote", text: $model.systemLabel, width: 140)
                        Text("Mic:").font(.system(size: 12)).foregroundColor(SettingsStyle.textMuted)
                        InputField(placeholder: "Me", text: $model.micLabel, width: 140)
                    }
                }
                InfoNotice(Text("**Tip:** Use headphones during dual-track recording to prevent system audio from bleeding into your microphone track."))
            }

            VStack(alignment: .leading, spacing: 8) {
                asyncButton("Run Preflight Check") { await model.runPreflight() }
                if let state = model.preflight { PreflightList(state: state) }
            }
            .padding(.top, 4)
        }

        SettingsSection("Capture Behaviour") {
            ToggleRow(title: "Detect meetings and offer to take notes",
                      detail: "Shows a banner when Zoom, FaceTime, or Google Meet starts a call",
                      isOn: $model.meetingDetectionEnabled)
            ToggleRow(title: "Auto-stop on prolonged silence",
                      detail: "Asks when no one has spoken for a while, or a recording reaches 3 hours, and stops a minute later unless you keep it going",
                      isOn: $model.silenceAutoStopEnabled)
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Silence before prompting (minutes)",
                           "How long both sides must go without speaking before CXNotes asks and then stops (1–60)")
                HStack {
                    InputField(placeholder: "5", text: $model.silenceAutoStopMinutes, width: 80)
                    Text("minutes").font(.system(size: 12)).foregroundColor(SettingsStyle.textMuted)
                }
            }
            InfoNotice(Text("**Markers:** press `⌘⇧M` during a recording — or use the menu bar panel — to flag a moment. Flagged moments get their own section in the generated notes."))
        }
    }
}

struct StatusIcon: View {
    let status: DependencyStatus
    var body: some View {
        Group {
            switch status {
            case .loading: ProgressView().controlSize(.small)
            case .ready: Image(systemName: "checkmark.circle.fill").foregroundColor(Palette.ok)
            case .error: Image(systemName: "xmark.circle.fill").foregroundColor(Palette.record)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityLabel(status.accessibilityLabel)
    }
}

struct PreflightList: View {
    let state: PreflightState
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch state {
            case .running:
                Text("Running preflight checks...").font(.system(size: 12)).foregroundColor(SettingsStyle.textMuted)
            case .failed(let message):
                item(pass: false, name: "Preflight failed", message: message)
            case .results(let checks):
                ForEach(checks) { item(pass: $0.pass, name: $0.name, message: $0.message) }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsStyle.input)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func item(pass: Bool, name: String, message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(pass ? "\u{2705}" : "\u{274C}")
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12, weight: .semibold))
                Text(message).font(.system(size: 11)).foregroundColor(SettingsStyle.textMuted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }
}

struct CalendarPane: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        PaneHead(title: "Calendar",
                 subtitle: "Surface meetings before they start, and record them with the details already filled in.")
        SettingsSection("Calendar Suggestions") {
            ToggleRow(title: "Suggest meetings from macOS Calendar",
                      detail: "Shows a banner before each meeting starts and enriches the in-meeting banner with title and attendees",
                      isOn: $model.calendarSuggestionsEnabled)
            ToggleRow(title: "Auto-template calendar meetings (1-click confirm)",
                      detail: "When a calendar meeting is detected, the banner offers a single “Record” button that starts recording with the title, attendees, and agenda already filled in — no typing. A structured note skeleton is written alongside the recording.",
                      isOn: $model.calendarAutoTemplateEnabled)
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Lead time before meeting (minutes)",
                           "How early to surface the banner before a calendar event starts (0–15)")
                HStack {
                    InputField(placeholder: "2", text: $model.calendarLeadTimeMinutes, width: 80)
                    Text("minutes").font(.system(size: 12)).foregroundColor(SettingsStyle.textMuted)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Title denylist",
                           "One pattern per line — events whose title contains any pattern (case-insensitive) are skipped")
                TextEditor(text: $model.calendarDenylist)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: 110)
                    .background(SettingsStyle.input)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(SettingsStyle.border))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Calendar Access", model.calendarPermission.label)
                HStack {
                    if model.calendarPermission.showRequest {
                        asyncButton("Request access") { await model.requestCalendarPermission() }
                    }
                    if model.calendarPermission.showPrivacy {
                        Button("Open Privacy & Security") { model.openCalendarPrivacySettings() }
                    }
                }
            }
            Button("Connect Gmail / Google Calendar (coming soon)") {}
                .disabled(true).help("Coming in a future release")
            InfoNotice(Text("Calendar data is queried locally via macOS EventKit and never leaves your machine."))
        }
    }
}

struct NotesPane: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        PaneHead(title: "Notes & filing",
                 subtitle: "What happens after you stop: transcription, summarisation, and where the note lands.")

        SettingsSection("AI provider") {
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Summarisation provider",
                           "Which AI writes the summary and chooses the vault folder. Recording and transcription are always local — this is the only step that can leave your machine.")
                Picker("Summarisation provider", selection: $model.llmProvider) {
                    ForEach(model.providerOptions, id: \.value) { Text($0.label).tag($0.value) }
                }
                .labelsHidden().fixedSize()
                NoteText(note: model.providerNote)
            }
            ToggleRow(title: "Only use the selected provider",
                      detail: "Off by default, so a provider that fails or runs out of quota falls back to the others and you still get a summary. Turn on to guarantee the transcript never reaches a provider you didn't choose.",
                      isOn: $model.llmProviderStrict)
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Models", "Leave blank to use each provider's default. Set one if your plan doesn't include the default model.")
                ForEach(model.providers) { p in
                    HStack {
                        Text(p.label).font(.system(size: 11)).foregroundColor(SettingsStyle.textMuted)
                            .frame(minWidth: 64, alignment: .leading)
                        InputField(placeholder: p.defaultModel, text: Binding(
                            get: { model.llmModels[p.id] ?? "" },
                            set: { model.llmModels[p.id] = $0 }))
                    }
                }
            }
        }

        SettingsSection("Processing") {
            ToggleRow(title: "Auto-process recordings",
                      detail: "Automatically transcribe and generate notes after recording", isOn: $model.autoProcess)
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Obsidian Vault",
                           "Where finished notes are exported. Detected from Obsidian on first launch — leave empty to keep notes in the recordings folder only.")
                HStack {
                    InputField(placeholder: "No vault set — notes stay local", text: .constant(model.vaultDirectory),
                               readOnly: true)
                    asyncButton("Change") { await model.chooseVaultDirectory() }
                    asyncButton("Detect") { await model.detectVaultDirectory() }
                        .help("Look for a vault Obsidian already knows about")
                    Button("Clear") { model.clearVaultDirectory() }.help("Stop exporting notes to a vault")
                }
                NoteText(note: model.vaultNote)
            }
            ToggleRow(title: "Capture slides shown during meetings",
                      detail: "Keeps a still image each time the shared screen settles, reads the text off it, and picks up the names the meeting app displays. Captures only the single window the meeting audio is coming from — never your whole screen — and captures nothing at all if it cannot identify that window.",
                      isOn: $model.slideCaptureEnabled)
            ToggleRow(title: "Record the other side of phone and FaceTime calls",
                      detail: "iPhone calls answered on this Mac and FaceTime calls are played by macOS itself, which the normal system-audio capture cannot hear. This listens to the call process only while a call is playing — Zoom, Meet and other meetings are never touched. Turning it on asks macOS for System Audio Recording once, now rather than mid-call.",
                      isOn: $model.callCaptureEnabled)
            ToggleRow(title: "Auto-file notes into matching vault folders",
                      detail: "Routes each exported note into the right client/project folder. Notes that can't be placed go to Inbox with a quick prompt; turning this off exports flat to the vault root as before.",
                      isOn: $model.vaultAutoFilingEnabled)
            InfoNotice(Text("Meeting summaries are also exported to the Obsidian vault above and filed into the matching project folder (e.g. client meetings, venture calls). Unplaceable notes land in `Inbox/` with a triage prompt."))
        }

        SettingsSection("Files") {
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Output Directory", "Where recordings and internal processing files are saved")
                HStack {
                    InputField(placeholder: "", text: .constant(model.outputDirectory), readOnly: true)
                    asyncButton("Change") { await model.chooseOutputDirectory() }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Retention Period", "WAV files older than this will be deleted automatically")
                HStack {
                    Slider(value: $model.retentionDays, in: 1...30, step: 1).frame(maxWidth: 260)
                    Text(model.retentionLabel).font(.system(size: 12, design: .monospaced))
                }
            }
        }
    }
}

struct RecordingsPane: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        PaneHead(title: "Recordings", subtitle: "Everything captured on this Mac, with its transcript and generated notes.")
        SettingsSection("Sessions", trailing: { asyncButton("Refresh") { await model.loadRecordings() } }) {
            switch model.recordingsState {
            case .loading where model.recordings.isEmpty:
                Text("Loading recordings...").font(.system(size: 12)).foregroundColor(SettingsStyle.textMuted)
            case .failed:
                VStack(spacing: 8) {
                    Text("Failed to load recordings").font(.system(size: 12)).foregroundColor(SettingsStyle.textMuted)
                    asyncButton("Retry") { await model.loadRecordings() }
                }
                .frame(maxWidth: .infinity)
            default:
                if model.recordings.isEmpty {
                    Text("Nothing recorded yet.\nStart one from the menu-bar icon.")
                        .multilineTextAlignment(.center).font(.system(size: 12))
                        .foregroundColor(SettingsStyle.textMuted).frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: 8) {
                        ForEach(Array(model.recordings.enumerated()), id: \.element.id) { index, rec in
                            RecordingRowView(model: model, rec: rec, index: index)
                        }
                    }
                }
            }
        }
    }
}

struct RecordingRowView: View {
    @ObservedObject var model: SettingsViewModel
    let rec: RecordingRow
    let index: Int

    var body: some View {
        let processing = model.isProcessing(rec)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(rec.filename).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 10) {
                    Text(SettingsPresenters.recordingDateText(rec.created))
                    Text(SettingsPresenters.formatFileSize(rec.size))
                }
                .font(.system(size: 11)).foregroundColor(SettingsStyle.textSubtle)
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                ForEach(SettingsPresenters.recordingBadges(rec, isProcessing: processing), id: \.kind) { BadgeView(badge: $0) }
            }
            HStack(spacing: 2) {
                ForEach(SettingsPresenters.recordingActions(rec, index: index), id: \.id) { action in
                    Button { perform(action) } label: {
                        Image(systemName: action.symbol).font(.system(size: 12)).frame(width: 24, height: 22)
                            .foregroundColor(action.danger ? Palette.record : SettingsStyle.textSecondary)
                    }
                    .buttonStyle(.plain).help(action.title).accessibilityLabel(action.title)
                }
            }
        }
        .padding(10)
        .background(processing ? Palette.accent.opacity(0.08) : Color.white.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func perform(_ action: RecordingAction) {
        Task {
            switch action.kind {
            case "open": await model.openRecording(rec)
            case "process": await model.processRecording(rec)
            case "resummarise": await model.resummariseSession(rec)
            case "reprocess": await model.reprocessSession(rec)
            case "delete": await model.deleteRecording(rec)
            default: break
            }
        }
    }
}

struct BadgeView: View {
    let badge: RecordingBadge
    var body: some View {
        HStack(spacing: 4) {
            if badge.style == .processing { ProgressView().controlSize(.mini) }
            Text(badge.text)
        }
        .font(.system(size: 10, weight: .semibold))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .foregroundColor(colour)
        .background(colour.opacity(0.15))
        .clipShape(Capsule())
        .help(badge.title ?? "")
    }

    private var colour: Color {
        switch badge.style {
        case .success: return Palette.ok
        case .warning: return Palette.warning
        case .error: return Palette.record
        case .processing: return Palette.accent
        }
    }
}

struct StoragePane: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        PaneHead(title: "Storage", subtitle: "Disk used by audio and generated output, and the cleanup controls.")
        SettingsSection("Usage", trailing: { asyncButton("Cleanup") { await model.cleanup() } }) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                stat("Total", "totalSizeFormatted")
                stat("Audio", "audioSizeFormatted")
                stat("AI Output", "generatedSizeFormatted")
                stat("Recordings", "recordingsCount")
                stat("Transcripts", "transcriptsCount")
                stat("Notes", "notesCount")
            }
            Button("Open Output Folder") { model.openOutputDirectory() }
        }
    }

    private func stat(_ label: String, _ key: String) -> some View {
        let v = model.storage[key]
        let text = v.stringValue ?? v.doubleValue.map(SettingsPresenters.jsNumberText) ?? "-"
        return VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundColor(SettingsStyle.textSubtle)
            Text(text).font(.system(size: 16, weight: .semibold))
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct AppearancePane: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        PaneHead(title: "Appearance", subtitle: "How much of the desktop shows through CXNotes' windows.")
        SettingsSection("Window transparency") {
            FieldLabel("Glass",
                       "Every window sits on a real macOS blur, so this is a dial rather than a fixed choice — how much looks right depends on the wallpaper behind it. Drag to preview live; letting go keeps it.")
            HStack {
                Text("Solid").font(.system(size: 11)).foregroundColor(SettingsStyle.textSubtle)
                Slider(value: Binding(get: { model.windowTransparency },
                                      set: { model.previewTransparency($0) }),
                       in: 0...1, step: 0.01,
                       onEditingChanged: { editing in
                           if !editing { Task { await model.commitTransparency() } }
                       })
                    .accessibilityLabel("Window transparency")
                Text("Glass").font(.system(size: 11)).foregroundColor(SettingsStyle.textSubtle)
            }
            Text("Panels stay readable at any setting; the sidebar and the panel's header run thinner than the content on purpose.")
                .font(.system(size: 11)).foregroundColor(SettingsStyle.textMuted)
        }
    }
}

struct GeneralPane: View {
    @ObservedObject var model: SettingsViewModel

    var body: some View {
        PaneHead(title: "General", subtitle: "How CXNotes starts on your Mac.")
        SettingsSection("Startup") {
            ToggleRow(title: "Launch on startup",
                      detail: "Automatically open CXNotes in the menu bar when you sign in after restarting your Mac. Enabled by default; Save Changes keeps your choice.",
                      isOn: $model.launchAtStartup, disabled: !model.launchAtStartupAvailable)
            Text(model.startupStatus).font(.system(size: 11)).foregroundColor(SettingsStyle.textMuted)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}
