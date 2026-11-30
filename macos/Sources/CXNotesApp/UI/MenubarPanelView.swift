import SwiftUI
import CXNotesKit
import CXNotesFiling

/// Actions the panel can ask for. Each maps onto one of the coordinator's
/// existing guarded paths (invariant #15) — the panel invents nothing.
public struct PanelActions {
    public var start: () -> Void = {}
    public var stop: () -> Void = {}
    public var recordUpcoming: (String) -> Void = { _ in }
    public var addMarker: (String) -> Void = { _ in }
    public var openPath: (String) -> Void = { _ in }
    public var noteMenu: (PanelState.RecentNote) -> Void = { _ in }
    public var resummarise: (String) -> Void = { _ in }
    public var openRecordings: () -> Void = {}
    public var openVault: () -> Void = {}
    public var openSettings: () -> Void = {}
    public var quit: () -> Void = {}
    public init() {}
}

/// Observable wrapper the coordinator pushes snapshots into.
public final class PanelModel: ObservableObject {
    @Published public var state = PanelState()
    public var actions = PanelActions()
    public init() {}
}

public struct MenubarPanelView: View {
    @ObservedObject var model: PanelModel
    @State private var markerText = ""

    public init(model: PanelModel) { self.model = model }

    private var s: PanelState { model.state }

    public var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let rec = s.recording { recordingView(rec) } else { idleView }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 600)
            .background(Palette.surfacePane.opacity(s.alphas.chrome))
            footer
        }
        .frame(width: 340)
        .foregroundColor(Palette.textPrimary)
    }

    // MARK: Chrome

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.circle.fill").foregroundColor(Palette.record)
            Text("CXNotes").font(.system(size: 13, weight: .semibold))
            Spacer()
            HStack(spacing: 5) {
                Circle().fill(headDotColour).frame(width: 7, height: 7)
                Text(headText).font(.system(size: 11)).foregroundColor(Palette.textSecondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Palette.surfaceChrome.opacity(s.alphas.pane))
    }

    private var headText: String {
        if s.recording != nil { return "Recording" }
        if let p = s.processing { return p }
        return s.dependencyWarning == nil ? "Ready" : "Not ready"
    }

    private var headDotColour: Color {
        if s.recording != nil { return Palette.record }
        if s.processing != nil { return Palette.warning }
        return s.dependencyWarning == nil ? Palette.ok : Palette.record
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock").font(.system(size: 10))
            Text("Everything stays on this Mac").font(.system(size: 11))
            Spacer()
            iconButton("folder", "Open recordings folder", model.actions.openRecordings)
            iconButton("doc.text", "Open vault", model.actions.openVault)
            iconButton("gearshape", "Settings", model.actions.openSettings)
            iconButton("power", "Quit CXNotes", model.actions.quit)
        }
        .foregroundColor(Palette.textSecondary)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Palette.surfaceChrome.opacity(s.alphas.pane))
    }

    private func iconButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 12)) }
            .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    // MARK: Idle

    private var idleView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: model.actions.start) {
                HStack(spacing: 8) {
                    Circle().fill(Palette.record).frame(width: 10, height: 10)
                    Text("REC").font(.system(size: 12, weight: .bold, design: .monospaced))
                    Text("Start recording").font(.system(size: 13, weight: .medium))
                }
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(Palette.surfaceCard.opacity(s.alphas.card))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(s.dependencyWarning != nil && s.dependencyWarning!.contains("sox"))
            .keyboardShortcut(.defaultAction)

            if let warning = s.dependencyWarning {
                card {
                    HStack(spacing: 6) {
                        Circle().fill(Palette.record).frame(width: 7, height: 7)
                        Text("Not ready to record").font(.system(size: 12, weight: .semibold))
                    }
                    Text(warning).font(.system(size: 11)).foregroundColor(Palette.textSecondary)
                }
            }

            if let next = s.upcoming.first {
                card {
                    HStack {
                        Text(next.startTime, style: .time).font(.system(size: 12, weight: .semibold))
                        Text(next.startTime, style: .relative).font(.system(size: 11)).foregroundColor(Palette.textSecondary)
                    }
                    Text(next.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    if !next.who.isEmpty { WhoLine(text: next.who) }
                    if !next.sourceLabel.isEmpty || next.agendaCount > 0 {
                        Text([next.sourceLabel, next.agendaCount > 0 ? "\(next.agendaCount) agenda items" : ""]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 10)).foregroundColor(Palette.textSecondary)
                    }
                    Button("Record this meeting") { model.actions.recordUpcoming(next.fingerprint) }
                        .controlSize(.small)
                }
            }

            if s.upcoming.count > 1 {
                section("Later", chip: s.calendarSource == "auto" ? "calendar" : s.calendarSource)
                ForEach(s.upcoming.dropFirst()) { ev in
                    Button { model.actions.recordUpcoming(ev.fingerprint) } label: {
                        HStack {
                            Text(ev.startTime, style: .time).font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Palette.textSecondary)
                            Text(ev.title).font(.system(size: 12)).lineLimit(1)
                            Spacer()
                        }
                    }.buttonStyle(.plain)
                }
            }

            section("Recent notes", chip: "vault")
            if s.recentNotes.isEmpty {
                Text("Notes you record appear here.").font(.system(size: 11)).foregroundColor(Palette.textSecondary)
            }
            ForEach(s.recentNotes) { note in noteRow(note) }
        }
    }

    private func noteRow(_ note: PanelState.RecentNote) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(note.summaryFailed != nil ? Palette.record : (note.needsTriage ? Palette.warning : Palette.ok))
                .frame(width: 6, height: 6).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title).font(.system(size: 12)).lineLimit(1)
                Text(note.summaryFailed.map { "Summary failed — \($0)" }
                     ?? (note.needsTriage ? "needs a home · \(note.when)" : "\(note.destination) · \(note.when)"))
                    .font(.system(size: 10)).foregroundColor(Palette.textSecondary).lineLimit(1)
            }
            Spacer()
            if note.canResummarise {
                Button("Retry") { model.actions.resummarise(note.sessionDir) }.controlSize(.mini)
            }
            Button { model.actions.noteMenu(note) } label: { Image(systemName: "ellipsis") }
                .buttonStyle(.plain).accessibilityLabel("Note actions")
        }
        .contentShape(Rectangle())
        .onTapGesture { model.actions.openPath(note.path) }
    }

    // MARK: Recording

    private func recordingView(_ rec: PanelState.Recording) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            card {
                HStack {
                    HStack(spacing: 5) {
                        Circle().fill(Palette.record).frame(width: 7, height: 7)
                        Text("REC").font(.system(size: 11, weight: .bold, design: .monospaced))
                    }
                    Spacer()
                    Text(formatDuration(ms: rec.durationMs)).font(.system(size: 18, weight: .medium, design: .monospaced))
                }
                Text(rec.title.isEmpty ? "Recording" : rec.title).font(.system(size: 13, weight: .semibold))
                if !rec.participants.isEmpty { WhoLine(text: rec.participants) }
                if rec.systemSignalDead {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("⚠️ No system audio").font(.system(size: 12, weight: .semibold))
                        Text("Only your microphone is being recorded — the other side of this meeting is not. Check that audio is playing through your output device.")
                            .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.record.opacity(0.18))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                ForEach(rec.tracks) { TrackRow(track: $0) }
                if rec.mode != "dual" {
                    Text("system only").font(.system(size: 10)).foregroundColor(Palette.warning)
                }
                // A filled danger button, as the Electron panel's `button.danger`
                // was. `role: .destructive` on a default button draws grey on
                // macOS, and Stop could not be found mid-meeting.
                Button(role: .destructive, action: model.actions.stop) {
                    Text("Stop & process")
                }
                .buttonStyle(DangerButtonStyle())
                .accessibilityIdentifier("panel.stop")
                HStack(spacing: 4) {
                    Image(systemName: "clock").font(.system(size: 10))
                    Text(watchLine(rec)).font(.system(size: 10))
                }.foregroundColor(Palette.textSecondary)
            }

            section("Markers", chip: "⌘⇧M")
            HStack {
                TextField("Flag this moment…", text: $markerText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addMarker)
                Button("Add", action: addMarker).controlSize(.small)
            }
            ForEach(Array(s.markers.enumerated()), id: \.offset) { _, m in
                HStack {
                    Text(m.offset).font(.system(size: 11, design: .monospaced)).foregroundColor(Palette.textSecondary)
                    Text(m.label).font(.system(size: 12))
                }
            }
        }
    }

    private func watchLine(_ rec: PanelState.Recording) -> String {
        switch rec.captureVerdict {
        case "probing": return "Checking system audio…"
        case "alive": return "System audio verified · transcribes on-device after you stop"
        default:
            if rec.silencePrompting { return "Prolonged silence — waiting for your answer" }
            if rec.silenceEnabled { return "Auto-stops after \(rec.silenceMinutes) min of silence" }
            return "Transcribes on-device after you stop"
        }
    }

    private func addMarker() {
        let text = markerText
        markerText = ""
        model.actions.addMarker(text)
    }

    // MARK: Bits

    private func section(_ title: String, chip: String) -> some View {
        HStack {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundColor(Palette.textSecondary)
            Spacer()
            Text(chip).font(.system(size: 10)).padding(.horizontal, 6).padding(.vertical, 1)
                .background(Palette.surfaceCard.opacity(0.55)).clipShape(Capsule())
        }
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6, content: content)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surfaceCard.opacity(s.alphas.card))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// An attendee line that truncates a long list and expands on demand (the
/// panel truncates; main ships the full list — see `buildPanelUpcoming`).
struct WhoLine: View {
    let text: String
    @State private var expanded = false
    static let shown = 3

    var body: some View {
        let names = text.components(separatedBy: ", ")
        HStack(spacing: 4) {
            if expanded || names.count <= Self.shown {
                Text(text).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(names.prefix(Self.shown).joined(separator: ", "))
                Button("+\(names.count - Self.shown) more") { expanded = true }.buttonStyle(.link)
            }
        }
        .font(.system(size: 11)).foregroundColor(Palette.textSecondary)
    }
}

struct TrackRow: View {
    let track: PanelState.Track

    var body: some View {
        HStack(spacing: 8) {
            Text(track.label).font(.system(size: 11)).frame(width: 56, alignment: .leading)
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(Array(paddedHistory.enumerated()), id: \.offset) { _, v in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(barColour)
                        .frame(width: 3, height: max(2, CGFloat(v) * 18))
                }
            }
            .frame(height: 18)
            Spacer()
            Text(chipText).font(.system(size: 10)).padding(.horizontal, 5).padding(.vertical, 1)
                .background(chipColour.opacity(0.22)).foregroundColor(chipColour).clipShape(Capsule())
        }
    }

    private var paddedHistory: [Double] {
        let h = track.history.suffix(40)
        return Array(repeating: 0, count: max(0, 40 - h.count)) + h
    }

    private var stalled: Bool { track.health == "ended" }
    private var silent: Bool { track.signal == "silent" }
    private var barColour: Color { stalled || silent ? Palette.record : Palette.ok }
    private var chipText: String { stalled ? "stalled" : (silent ? "silent" : (track.health == "unknown" ? "waiting" : "live")) }
    private var chipColour: Color { stalled || silent ? Palette.record : (track.health == "unknown" ? Palette.warning : Palette.ok) }
}

/// The panel's one filled control: terracotta `--danger` with dark ink.
struct DangerButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(Palette.dangerInk)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background((hovering || configuration.isPressed) ? Palette.dangerHover : Palette.danger)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
