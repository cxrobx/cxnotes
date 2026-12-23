import Foundation

/// Attendee merge — port of `services/calendarSources/attendeeMerge.js` (gotcha #21).
///
/// A mail-derived roster for a meeting the user ORGANISED is exactly "the people
/// who RSVP'd": the server mails the REQUEST to invitees, and only `METHOD:REPLY`s
/// (one ATTENDEE line each, RFC 5546) come back. No parsing fixes that — the
/// message with the missing names doesn't exist. EventKit holds the canonical
/// list, so this joins the two.
///
/// Additive only: the OS calendar can ADD an attendee, never remove or override
/// one. An ambiguous match (two candidates at the same time with the same title)
/// enriches nothing — a wrong roster is confidently wrong, worse than a thin one.
/// Pure functions, no I/O.
public enum AttendeeMerge {
    /// Two occurrences are the same meeting if they start this close together.
    public static let defaultToleranceMs: Double = 2 * 60 * 1000

    static let titleCruft = JSRegex(
        #"^(?:accepted|declined|tentative|updated invitation|invitation|cancelled|canceled|re|fwd)\s*[:-]\s*"#,
        .caseInsensitive)
    static let dashes = JSRegex("[\u{2010}-\u{2015}\u{2212}]")
    static let nonAlnum = JSRegex("[^a-z0-9]+")

    /// Comparable across two calendar stacks: case, punctuation and dash flavour differ.
    public static func normaliseTitle(_ title: String?) -> String {
        var out = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Clients stack prefixes ("Updated invitation: Accepted: ..."), so strip to fixpoint.
        var previous: String
        repeat {
            previous = out
            out = titleCruft.replaceFirst(out, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        } while out != previous && !out.isEmpty
        out = dashes.replaceAll(out.lowercased(), with: "-")
        return nonAlnum.replaceAll(out, with: " ").trimmingCharacters(in: .whitespaces)
    }

    static func startMs(_ event: CalendarEvent?) -> Double? {
        guard let s = event?.startTime, !s.isEmpty else { return nil }
        return JSDate.parseMs(s)
    }

    /// The one candidate that is unambiguously the same occurrence, else nil —
    /// on no match AND on a tie.
    public static func findMatch(_ event: CalendarEvent?, _ candidates: [CalendarEvent]?,
                                 toleranceMs: Double? = nil) -> CalendarEvent? {
        let tolerance = (toleranceMs?.isFinite == true) ? toleranceMs! : defaultToleranceMs
        let title = normaliseTitle(event?.title)
        guard !title.isEmpty, let start = startMs(event) else { return nil }
        let matches = (candidates ?? []).filter { c in
            guard let cs = startMs(c) else { return false }
            if abs(cs - start) > tolerance { return false }
            return normaliseTitle(c.title) == title
        }
        return matches.count == 1 ? matches[0] : nil
    }

    static func attendeeKey(_ a: CalendarAttendee) -> String {
        let email = a.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !email.isEmpty { return email }
        let name = a.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.isEmpty ? "" : "name:\(name)"
    }

    static func pickStatus(_ existing: String, _ incoming: String) -> String {
        let a = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        if !a.isEmpty, a.lowercased() != "unknown" { return a }
        if !b.isEmpty, b.lowercased() != "unknown" { return b }
        if !a.isEmpty { return a }
        if !b.isEmpty { return b }
        return "unknown"
    }

    /// Best value wins per field. `isCurrentUser` matters most: an ICS-derived
    /// attendee can never know it is the user, and losing EventKit's `true` would
    /// list the user as their own guest.
    static func mergeEntry(_ existing: CalendarAttendee, _ incoming: CalendarAttendee) -> CalendarAttendee {
        func first(_ a: String, _ b: String) -> String {
            let x = a.trimmingCharacters(in: .whitespacesAndNewlines)
            return x.isEmpty ? b.trimmingCharacters(in: .whitespacesAndNewlines) : x
        }
        return CalendarAttendee(name: first(existing.name, incoming.name), email: first(existing.email, incoming.email),
                                role: first(existing.role, incoming.role),
                                status: pickStatus(existing.status, incoming.status),
                                isCurrentUser: existing.isCurrentUser || incoming.isCurrentUser)
    }

    /// Union, primary order preserved and first; secondary-only people appended.
    public static func mergeAttendees(_ primary: [CalendarAttendee]?, _ secondary: [CalendarAttendee]?) -> [CalendarAttendee] {
        var order: [String] = []
        var byKey: [String: CalendarAttendee] = [:]
        for list in [primary ?? [], secondary ?? []] {
            for a in list {
                let key = attendeeKey(a)
                if key.isEmpty { continue }
                if let existing = byKey[key] {
                    byKey[key] = mergeEntry(existing, a)
                } else {
                    byKey[key] = mergeEntry(a, CalendarAttendee())
                    order.append(key)
                }
            }
        }
        return order.map { byKey[$0]! }
    }

    /// `event` with its roster completed from `candidates`, or the same value
    /// unchanged when there is nothing to add (`changed` says which).
    public static func enrichEvent(_ event: CalendarEvent, _ candidates: [CalendarEvent],
                                   toleranceMs: Double? = nil, sourceLabel: String = "macos") -> CalendarEvent {
        guard let match = findMatch(event, candidates, toleranceMs: toleranceMs) else { return event }
        let merged = mergeAttendees(event.attendeeList, match.attendeeList)
        if merged.count == event.attendees.count { return event }
        var out = event
        out.attendees = merged
        out.attendeesCompletedFrom = sourceLabel
        return out
    }

    public static func enrichEvents(_ events: [CalendarEvent], _ candidates: [CalendarEvent],
                                    toleranceMs: Double? = nil, sourceLabel: String = "macos") -> [CalendarEvent] {
        if events.isEmpty { return events }
        return events.map { enrichEvent($0, candidates, toleranceMs: toleranceMs, sourceLabel: sourceLabel) }
    }
}
