import Foundation
import CXNotesKit
import CXNotesFiling

/// The menu-bar panel's entire data contract — the Swift twin of
/// `buildPanelState()` in main.js. The panel is a VIEW (invariant #15): it
/// renders this snapshot and every action goes back through the coordinator's
/// guarded paths. It never holds recording state of its own.
public struct PanelState: Equatable {
    public struct Track: Equatable, Identifiable {
        public var id: String
        public var label: String
        public var level: Double
        /// Recent levels, oldest first (≈ 40 bars ≈ 10 s of the real RMS data).
        public var history: [Double]
        /// `live` / `unknown` / `ended` — is the FILE growing.
        public var health: String
        /// `ok` / `silent` — is what it holds audio. Independent of health
        /// (gotcha #16: the losing pair is live + silent).
        public var signal: String
    }

    public struct Recording: Equatable {
        public var mode: String
        public var durationMs: Double
        public var title: String
        public var participants: String
        public var tracks: [Track]
        public var systemSignalDead: Bool
        /// The probe's verdict: nil, `probing`, `alive`, `dead`, `inconclusive`.
        public var captureVerdict: String?
        public var silenceEnabled: Bool
        public var silenceMinutes: Int
        public var silencePrompting: Bool
    }

    public struct Upcoming: Equatable, Identifiable {
        public var id: String { fingerprint.isEmpty ? title + startTime.description : fingerprint }
        public var fingerprint: String
        public var title: String
        public var startTime: Date
        public var who: String
        public var sourceLabel: String
        public var hasTemplate: Bool
        public var agendaCount: Int
    }

    public struct RecentNote: Equatable, Identifiable {
        public var id: String { path }
        public var title: String
        public var path: String
        public var sessionDir: String
        public var destination: String
        public var needsTriage: Bool
        public var summaryFailed: String?
        public var canResummarise: Bool
        public var when: String
    }

    public var mode: String = "dual"
    /// nil = all dependencies OK; otherwise the "not ready" line.
    public var dependencyWarning: String?
    public var calendarSource: String = "auto"
    public var recording: Recording?
    public var upcoming: [Upcoming] = []
    public var recentNotes: [RecentNote] = []
    public var markers: [Marker] = []
    public var processing: String?
    public var alphas: GlassAlphas = .from(transparency: nil)

    public init() {}
}

/// "2h ago" / "yesterday" / "Mon" — port of `formatRelativeDay`.
public func formatRelativeDay(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "" }
    let hours = Int(floor(now.timeIntervalSince(date) / 3600))
    if hours < 1 { return "just now" }
    if hours < 24 { return "\(hours)h ago" }
    let days = hours / 24
    if days == 1 { return "yesterday" }
    let f = DateFormatter()
    f.locale = Locale.current
    f.setLocalizedDateFormatFromTemplate(days < 7 ? "EEE" : "d MMM")
    return f.string(from: date)
}

/// `00:00` / `1:02:03` for the recording timer.
public func formatDuration(ms: Double) -> String {
    Markers.formatOffset(ms)
}
