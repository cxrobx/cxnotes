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

// MARK: Silence prompt

/// The countdown is DISPLAY-only: the coordinator owns the authoritative grace
/// timer and the stop, so there is no drift-induced double stop (invariant #9).
public struct SilencePromptView: View {
    let minutes: Int
    let graceSeconds: Int
    let alphas: GlassAlphas
    let keep: () -> Void
    let stopNow: () -> Void
    @State private var remaining: Int

    public init(minutes: Int, graceSeconds: Int, alphas: GlassAlphas, keep: @escaping () -> Void, stopNow: @escaping () -> Void) {
        self.minutes = minutes; self.graceSeconds = graceSeconds; self.alphas = alphas
        self.keep = keep; self.stopNow = stopNow
        _remaining = State(initialValue: graceSeconds)
    }

    public var body: some View {
        HStack(spacing: 10) {
            Text("🔇").font(.system(size: 20))
            VStack(alignment: .leading, spacing: 2) {
                Text("No audio detected").font(.system(size: 12, weight: .semibold))
                Text(remaining > 0 ? "Still recording? Auto-stops in \(remaining)s" : "Stopping…")
                    .font(.system(size: 11)).foregroundColor(Palette.textSecondary)
                Text("Silent for \(minutes) min").font(.system(size: 10)).foregroundColor(Palette.textSecondary)
            }
            Spacer()
            VStack(spacing: 4) {
                Button("Keep recording", action: keep).keyboardShortcut(.defaultAction).controlSize(.small)
                Button("Stop & save", action: stopNow).controlSize(.small)
            }
            // ✕ is explicitly "Keep recording" — never a no-op that leaves the timer armed.
            Button(action: keep) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Keep recording")
        }
        .padding(12)
        .frame(width: 380)
        .foregroundColor(Palette.textPrimary)
        .background(Palette.surfacePane.opacity(alphas.pane))
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if remaining > 0 { remaining -= 1 }
        }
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
