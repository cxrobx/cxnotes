import SwiftUI
import CXNotesKit
import CXNotesFiling

// The four floating prompts. Each is a pure view over a small context value
// plus action closures; the coordinator owns timers, state and every effect.

// MARK: Meeting banner

public struct MeetingBannerContext: Equatable {
    public var app: String
    public var title: String
    public var subtitle: String
    /// `confirm`: one click records with the templated calendar context.
    /// `suggest`: "Take notes" → the pre-record prompt.
    public var mode: String
    public init(app: String, title: String, subtitle: String, mode: String) {
        self.app = app; self.title = title; self.subtitle = subtitle; self.mode = mode
    }
}

public struct MeetingBannerView: View {
    let ctx: MeetingBannerContext
    let alphas: GlassAlphas
    let primary: () -> Void
    let dismiss: () -> Void

    public init(ctx: MeetingBannerContext, alphas: GlassAlphas, primary: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.ctx = ctx; self.alphas = alphas; self.primary = primary; self.dismiss = dismiss
    }

    static let glyphs = ["zoom": "Z", "facetime": "📞", "meet": "M", "calendar": "📅"]

    public var body: some View {
        HStack(spacing: 10) {
            Text(Self.glyphs[ctx.app] ?? "📹").font(.system(size: 18)).frame(width: 30, height: 30)
                .background(Palette.surfaceCard.opacity(alphas.card)).clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(ctx.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(ctx.subtitle).font(.system(size: 11)).foregroundColor(Palette.textSecondary).lineLimit(1)
            }
            Spacer()
            Button(ctx.mode == "confirm" ? "Record" : "Take notes", action: primary)
                .keyboardShortcut(.defaultAction).controlSize(.small)
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain)
                .keyboardShortcut(.cancelAction).accessibilityLabel("Dismiss")
        }
        .padding(12)
        .frame(width: 360)
        .foregroundColor(Palette.textPrimary)
        .background(Palette.surfacePane.opacity(alphas.pane))
    }
}

// MARK: Pre-record

public struct MeetingContextDraft: Equatable {
    public var title: String
    public var participants: String
    public var agenda: String
    public init(title: String = "", participants: String = "", agenda: String = "") {
        self.title = title; self.participants = participants; self.agenda = agenda
    }
}

public struct PreRecordView: View {
    @State var draft: MeetingContextDraft
    let alphas: GlassAlphas
    let start: (MeetingContextDraft) -> Void
    let cancel: () -> Void

    public init(draft: MeetingContextDraft, alphas: GlassAlphas, start: @escaping (MeetingContextDraft) -> Void,
                cancel: @escaping () -> Void) {
        _draft = State(initialValue: draft)
        self.alphas = alphas; self.start = start; self.cancel = cancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Meeting Context").font(.system(size: 14, weight: .semibold))
            labelled("Title") { TextField("", text: $draft.title).textFieldStyle(.roundedBorder) }
            labelled("Participants") { TextField("", text: $draft.participants).textFieldStyle(.roundedBorder) }
            labelled("Agenda / Notes") {
                TextEditor(text: $draft.agenda).font(.system(size: 12)).frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.gray.opacity(0.4)))
            }
            HStack {
                Spacer()
                // A visible way out: the prompt is borderless, so Esc alone
                // was the only cancel and nothing on screen said so.
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Skip") { start(MeetingContextDraft()) }
                Button("Start Recording") { start(draft) }
                    .keyboardShortcut(.return, modifiers: .command)
            }
            Text("⌘ + Enter to start · Esc to cancel").font(.system(size: 10)).foregroundColor(Palette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(16)
        .frame(width: 380)
        .foregroundColor(Palette.textPrimary)
        .background(Palette.surfacePane.opacity(alphas.pane))
    }

    private func labelled<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundColor(Palette.textSecondary)
            content()
        }
    }
}

// MARK: Auto-stop prompt

/// Why CXNotes is about to stop a recording by itself.
public enum AutoStopReason: Equatable {
    case silence(minutes: Int)
    case longRecording(hours: Int)

    static func plural(_ n: Int, _ unit: String) -> String { "\(n) \(unit)\(n == 1 ? "" : "s")" }

    var headline: String {
        switch self {
        case .silence(let m): return "Nobody has spoken for \(Self.plural(m, "minute"))"
        case .longRecording(let h): return "Still recording after \(Self.plural(h, "hour"))"
        }
    }
    var stoppedBecause: String {
        switch self {
        case .silence(let m): return "Nobody spoke for \(Self.plural(m, "minute")) and the prompt was not answered."
        case .longRecording(let h): return "It had run for \(Self.plural(h, "hour")) and the prompt was not answered."
        }
    }
    var logLine: String {
        switch self {
        case .silence(let m): return "no speech on either side for \(m) min"
        case .longRecording(let h): return "recording has run for \(h) h"
        }
    }
    /// The `stopRecording(reason)` name in the log.
    var stopReason: String {
        switch self {
        case .silence: return "silence-auto-stop"
        case .longRecording: return "long-recording-auto-stop"
        }
    }
}

/// The countdown is DISPLAY-only: the coordinator owns the authoritative grace
/// timer and the stop, so there is no drift-induced double stop (invariant #9).
/// Neither button takes Return: a stray key must not end a live meeting.
public struct SilencePromptView: View {
    let reason: AutoStopReason
    let graceSeconds: Int
    let alphas: GlassAlphas
    let keep: () -> Void
    let stopNow: () -> Void
    @State private var remaining: Int

    public init(reason: AutoStopReason, graceSeconds: Int, alphas: GlassAlphas, keep: @escaping () -> Void, stopNow: @escaping () -> Void) {
        self.reason = reason; self.graceSeconds = graceSeconds; self.alphas = alphas
        self.keep = keep; self.stopNow = stopNow
        _remaining = State(initialValue: graceSeconds)
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 18) {
            ZStack {
                Circle().stroke(Palette.surfaceChrome, lineWidth: 6)
                Circle().trim(from: 0, to: CGFloat(remaining) / CGFloat(max(1, graceSeconds)))
                    .stroke(Palette.record, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(remaining)").font(.system(size: 28, weight: .bold)).monospacedDigit()
            }
            .frame(width: 76, height: 76)
            .accessibilityLabel("Stops in \(remaining) seconds")
            VStack(alignment: .leading, spacing: 4) {
                Text(reason.headline).font(.system(size: 18, weight: .semibold))
                Text(remaining > 0 ? "CXNotes will stop and save this recording in \(remaining)s." : "Stopping…")
                    .font(.system(size: 13)).foregroundColor(Palette.textSecondary).monospacedDigit()
                HStack(spacing: 10) {
                    button("Stop & save now", fill: Palette.record, action: stopNow)
                    button("Keep recording", fill: Palette.surfaceChrome, action: keep)
                }
                .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 480)
        .foregroundColor(Palette.textPrimary)
        .background(Palette.surfacePane.opacity(max(alphas.pane, 0.9)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.record, lineWidth: 2))
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if remaining > 0 { remaining -= 1 }
        }
    }

    private func button(_ title: String, fill: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 7).fill(fill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: Filing prompt

public struct FilingCandidate: Equatable, Identifiable {
    public var id: String
    public var rel: String
    public var label: String
    public init(id: String, rel: String, label: String) { self.id = id; self.rel = rel; self.label = label }

    /// Compact label: the last two path segments, e.g. "Acme / Meetings".
    public static func label(for rel: String) -> String {
        rel.split(separator: "/").suffix(2).joined(separator: " / ")
    }
}

public struct FilingPromptView: View {
    let noteTitle: String
    let candidates: [FilingCandidate]
    let alphas: GlassAlphas
    /// Returns whether the move succeeded. On failure the prompt stays open
    /// for another pick, so the buttons must come back (review item 15).
    let choose: (String) -> Bool
    @State private var busy = false

    public init(noteTitle: String, candidates: [FilingCandidate], alphas: GlassAlphas, choose: @escaping (String) -> Bool) {
        self.noteTitle = noteTitle; self.candidates = candidates; self.alphas = alphas; self.choose = choose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("🗂").font(.system(size: 18))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Where should this note go?").font(.system(size: 12, weight: .semibold))
                    Text("Filed to Inbox for now — pick a folder to move it").font(.system(size: 11))
                        .foregroundColor(Palette.textSecondary)
                }
                Spacer()
                // ✕ and "Leave in Inbox" are the same non-destructive dismiss.
                Button { _ = choose("inbox") } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
            }
            Text(noteTitle).font(.system(size: 11, weight: .medium)).lineLimit(1)
            ForEach(candidates.prefix(3)) { c in
                Button { busy = true; if !choose(c.id) { busy = false } } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.label).font(.system(size: 12))
                        Text(c.rel).font(.system(size: 10)).foregroundColor(Palette.textSecondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
                    .background(Palette.surfaceCard.opacity(alphas.card)).clipShape(RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).disabled(busy)
            }
            Button("Leave in Inbox") { _ = choose("inbox") }.controlSize(.small)
        }
        .padding(12)
        .frame(width: 360)
        .foregroundColor(Palette.textPrimary)
        .background(Palette.surfacePane.opacity(alphas.pane))
    }
}
