import Foundation
import CXNotesKit

// MARK: - Tray menu (port of services/trayMenu.js)

/// What a tray item does. Data, not closures: the AppKit shell maps each case
/// to the single guarded path in the coordinator (invariant #15) — this module
/// cannot start a recording or open a window by itself.
public enum TrayAction: Equatable, Sendable {
    case startRecording, stopRecording, dropMarker
    case startFromUpcoming(CalendarEvent)
    case showPanel, openSettings, openRecordingsFolder, openProcessedFolder
    case refreshDependencies, showDependencyStatus, runSetupScript
    case showStorageStats, runCleanup, quit
}

public enum MenuEntry<Action: Equatable & Sendable>: Equatable, Sendable {
    case separator
    case item(label: String, enabled: Bool, action: Action?, accelerator: String?)

    public var label: String? { if case .item(let l, _, _, _) = self { return l }; return nil }
    public var isEnabled: Bool { if case .item(_, let e, _, _) = self { return e }; return false }
    public var action: Action? { if case .item(_, _, let a, _) = self { return a }; return nil }
    public var accelerator: String? { if case .item(_, _, _, let k) = self { return k }; return nil }
    public var isSeparator: Bool { if case .separator = self { return true }; return false }
}

public typealias TrayMenuEntry = MenuEntry<TrayAction>

public enum TrayMenu {
    /// How close a meeting must be to be flagged as imminent.
    public static let upcomingSoonMs: Double = 10 * 60 * 1000
    /// Longest meeting title shown before an ellipsis.
    public static let upcomingTitleMax = 32
    public static let upcomingLimit = 5

    /// `M:SS`, or `H:MM:SS` past the hour; never negative (a clock adjustment
    /// mid-recording must not render "-1:-3").
    public static func formatDuration(_ ms: Double) -> String {
        let total = max(0, Int((ms / 1000).rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        let pad = { (n: Int) in n < 10 ? "0\(n)" : "\(n)" }
        return h > 0 ? "\(h):\(pad(m)):\(pad(s))" : "\(m):\(pad(s))"
    }

    /// `toLocaleTimeString([], {hour: 'numeric', minute: '2-digit'})`.
    static func localTime(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = timeZone
        f.setLocalizedDateFormatFromTemplate("jmm")
        return f.string(from: date)
    }

    /// One row per upcoming meeting under a disabled header; empty when none.
    public static func buildUpcomingItems(_ meetings: [CalendarEvent], nowMs: Double,
                                          locale: Locale = .current, timeZone: TimeZone = .current) -> [TrayMenuEntry] {
        if meetings.isEmpty { return [] }
        var items: [TrayMenuEntry] = [
            .separator,
            .item(label: "Upcoming on your calendar", enabled: false, action: nil, accelerator: nil),
        ]
        for meeting in meetings.prefix(upcomingLimit) {
            let start = meeting.startDate
            let soon = start.map { $0.timeIntervalSince1970 * 1000 - nowMs <= upcomingSoonMs } ?? false
            let time = start.map { localTime($0, locale: locale, timeZone: timeZone) } ?? ""
            let dot = soon ? "🟢" : "⏱"
            let prefix = time.isEmpty ? "\(dot) " : "\(dot) \(time) · "
            var title = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if meeting.title.isEmpty { title = "Untitled meeting" }
            if title.count > upcomingTitleMax {
                var cut = String(title.prefix(upcomingTitleMax - 1))
                while cut.last?.isWhitespace == true { cut.removeLast() }
                title = cut + "…"
            }
            items.append(.item(label: "\(prefix)\(title)\(soon ? "  (soon)" : "")", enabled: true,
                               action: .startFromUpcoming(meeting), accelerator: nil))
        }
        return items
    }

    public struct State: Sendable {
        public var isRecording: Bool
        public var isDualMode: Bool
        /// System audio is available.
        public var canRecord: Bool
        public var durationMs: Double
        public var upcoming: [CalendarEvent]
        public var nowMs: Double
        public var markerAccelerator: String?
        public init(isRecording: Bool, isDualMode: Bool, canRecord: Bool, durationMs: Double = 0,
                    upcoming: [CalendarEvent] = [], nowMs: Double = 0, markerAccelerator: String? = nil) {
            self.isRecording = isRecording; self.isDualMode = isDualMode; self.canRecord = canRecord
            self.durationMs = durationMs; self.upcoming = upcoming; self.nowMs = nowMs
            self.markerAccelerator = markerAccelerator
        }
    }

    public static func build(_ state: State, locale: Locale = .current, timeZone: TimeZone = .current) -> [TrayMenuEntry] {
        let modeLabel = state.isDualMode ? "Dual Track" : "System Only"
        var items: [TrayMenuEntry] = [
            // Stopping is never gated on a dependency check — a recording in
            // progress must always be stoppable.
            .item(label: state.isRecording ? "⏹  Stop Recording" : "⏺  Start Recording",
                  enabled: state.isRecording || state.canRecord,
                  action: state.isRecording ? .stopRecording : .startRecording, accelerator: nil),
        ]
        if state.isRecording {
            items.append(.item(label: "⚑  Drop Marker", enabled: true, action: .dropMarker,
                               accelerator: state.markerAccelerator))
        }
        // The status readout — always disabled.
        let status = state.isRecording
            ? "Recording (\(modeLabel)): \(formatDuration(state.durationMs))"
            : (state.canRecord ? "Ready (\(modeLabel))" : "Dependencies missing")
        items.append(.item(label: status, enabled: false, action: nil, accelerator: nil))
        // Only when idle: starting a calendar meeting mid-recording would
        // silently abandon the one already running.
        if !state.isRecording {
            items += buildUpcomingItems(state.upcoming, nowMs: state.nowMs, locale: locale, timeZone: timeZone)
        }
        func item(_ label: String, _ action: TrayAction) -> TrayMenuEntry {
            .item(label: label, enabled: true, action: action, accelerator: nil)
        }
        items += [
            .separator, item("Open Panel", .showPanel), item("Settings...", .openSettings),
            .separator, item("Open Recordings Folder", .openRecordingsFolder),
            item("View Processed Notes", .openProcessedFolder),
            .separator, item("Refresh Dependencies", .refreshDependencies),
            item("Check Dependencies", .showDependencyStatus), item("Run Setup Script", .runSetupScript),
            .separator, item("Storage Stats", .showStorageStats), item("Cleanup Old Recordings", .runCleanup),
            .separator, item("Quit", .quit),
        ]
        return items
    }
}

// MARK: - Note context menu (port of services/noteMenu.js)

/// The note row's menu model. The panel draws it; the model stays on the main
/// side because "is this enabled" is a question about files (invariant #15).
/// An `alt` is the Option-key variant (Finder's Copy-as-Pathname gesture); it
/// inherits its parent's `enabled`, so the two can never disagree.
public struct NoteMenuItem: Equatable, Sendable {
    public struct Alt: Equatable, Sendable { public let id: String; public let label: String }
    public let id: String?
    public let label: String?
    public let enabled: Bool
    public let danger: Bool
    public let alt: Alt?
    public let isSeparator: Bool

    static let separator = NoteMenuItem(id: nil, label: nil, enabled: false, danger: false, alt: nil, isSeparator: true)

    public var json: JSONValue {
        if isSeparator { return ["type": "separator"] }
        var o: [String: JSONValue] = ["id": .string(id ?? ""), "label": .string(label ?? ""), "enabled": .bool(enabled)]
        if danger { o["danger"] = true }
        if let alt { o["alt"] = ["id": .string(alt.id), "label": .string(alt.label)] }
        return .object(o)
    }
}

public enum NoteMenu {
    /// Every id the builder can emit, Option variants included — for the dispatcher.
    public static let actions = ["open", "revealNote", "copyNotePath", "revealTranscript", "copyTranscriptPath", "delete"]

    /// Paths arrive already existence-checked (nil or "" = not on disk); this
    /// cannot touch the filesystem.
    public static func buildItems(notePath: String? = nil, transcriptPath: String? = nil,
                                  sessionDir: String? = nil) -> [NoteMenuItem] {
        let has = { (p: String?) in !(p ?? "").isEmpty }
        return [
            NoteMenuItem(id: "open", label: "Open Note", enabled: has(notePath), danger: false, alt: nil, isSeparator: false),
            // "Note" because a second Reveal sits under it.
            NoteMenuItem(id: "revealNote", label: "Reveal Note in Finder", enabled: has(notePath), danger: false,
                         alt: .init(id: "copyNotePath", label: "Copy Note Path"), isSeparator: false),
            // The transcript lives in processed/<session>/, and the manifest records
            // an ABSOLUTE path, so older sessions often name a file that is gone.
            NoteMenuItem(id: "revealTranscript", label: "Reveal Transcript in Finder", enabled: has(transcriptPath),
                         danger: false, alt: .init(id: "copyTranscriptPath", label: "Copy Transcript Path"),
                         isSeparator: false),
            .separator,
            // The ellipsis promises it asks first; Delete never gains an Option variant.
            NoteMenuItem(id: "delete", label: "Delete Recording and Note…", enabled: has(sessionDir), danger: true,
                         alt: nil, isSeparator: false),
        ]
    }
}
