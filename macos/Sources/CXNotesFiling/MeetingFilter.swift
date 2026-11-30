import Foundation
import CXNotesKit

/// Meeting eligibility filter — port of `services/meetingFilter.js`.
///
/// The single predicate deciding whether a calendar event is worth surfacing /
/// preparing, shared by the suggester (banners) and the MCP server (the
/// `preparable` tag) so they can never drift. Rules, in order:
///   1. ≥ 2 attendees — UNLESS the event is flagged `meetingWorthy` (cxmail rows
///      carry no attendee list; their provenance establishes worthiness)
///   2. not isAllDay
///   3. not declined by the current user
///   4. title matches no denylist pattern (case-insensitive substring)
public enum MeetingFilter {
    /// The store default denylist (mirrors `SettingsStore.defaults`).
    public static let defaultDenylist = ["Lunch", "Gym", "Focus", "Block", "OOO", "Holiday"]

    public static func passes(_ event: CalendarEvent?, denylist: [String] = []) -> Bool {
        guard let event else { return false }
        if event.isAllDay { return false }
        if event.declinedByMe { return false }

        // Rule 1 — skipped for sources that establish meeting-worthiness without
        // an attendee list (cxmail). EventKit events have no flag, so this path
        // is unchanged for them.
        if !event.meetingWorthy, event.attendees.count < 2 { return false }

        if !denylist.isEmpty {
            let title = event.title.lowercased()
            for pattern in denylist {
                let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                if p.isEmpty { continue }
                if title.contains(p.lowercased()) { return false }
            }
        }
        return true
    }

    /// For a raw JSON event (non-objects fail, like the JS `typeof` guard).
    public static func passes(json: JSONValue, denylist: [String]) -> Bool {
        passes(CalendarEvent(json: json), denylist: denylist)
    }
}
