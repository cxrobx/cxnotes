import Foundation
import CXNotesKit

/// Meeting template builder — port of `services/meetingTemplate.js`.
///
/// - `buildMeetingContext(event)` — the backward-compatible superset: the flat
///   `{title, participants, agenda}` the recorder/summariser expect (invariant
///   #2) PLUS the rich fields the skeleton renders from.
/// - `renderSkeletonMarkdown(ctx)` — the note skeleton written to
///   `<sessionDir>/meeting-skeleton.md` (invariant #13). The human jots live
///   notes there; the AI summary still lands in `notes.md`.
///
/// Both the in-app apply path and the MCP read path build templates from this
/// logic so they can never drift.
public struct MeetingContext: Equatable, Sendable {
    // Flat, backward-compatible subset (recorder/summariser contract, invariant #2)
    public var title: String
    public var participants: String
    public var agenda: String
    // Rich superset
    public var occurrenceFingerprint: String?
    public var eventId: String?
    public var startTime: String?
    public var endTime: String?
    public var location: String
    public var joinUrl: String?
    public var organizer: CalendarOrganiser?
    public var attendees: [CalendarAttendee]

    public init(title: String = "", participants: String = "", agenda: String = "",
                occurrenceFingerprint: String? = nil, eventId: String? = nil, startTime: String? = nil,
                endTime: String? = nil, location: String = "", joinUrl: String? = nil,
                organizer: CalendarOrganiser? = nil, attendees: [CalendarAttendee] = []) {
        self.title = title; self.participants = participants; self.agenda = agenda
        self.occurrenceFingerprint = occurrenceFingerprint; self.eventId = eventId
        self.startTime = startTime; self.endTime = endTime; self.location = location
        self.joinUrl = joinUrl; self.organizer = organizer; self.attendees = attendees
    }

    /// Accepts the rich shape or a bare flat `{title, participants, agenda}`
    /// (a manual recording's `meetingContext` setting).
    public init(json: JSONValue) {
        var organiser: CalendarOrganiser?
        if json["organizer"].objectValue != nil {
            organiser = CalendarOrganiser(name: json["organizer"]["name"].stringValue ?? "",
                                          email: json["organizer"]["email"].stringValue ?? "")
        }
        self.init(title: json["title"].stringValue ?? "", participants: json["participants"].stringValue ?? "",
                  agenda: json["agenda"].stringValue ?? "",
                  occurrenceFingerprint: json["occurrenceFingerprint"].stringValue,
                  eventId: json["eventId"].stringValue, startTime: json["startTime"].stringValue,
                  endTime: json["endTime"].stringValue, location: json["location"].stringValue ?? "",
                  joinUrl: json["joinUrl"].stringValue, organizer: organiser,
                  attendees: (json["attendees"].arrayValue ?? []).compactMap(CalendarAttendee.init(json:)))
    }

    /// The JS object, null-valued rich keys included.
    public var json: JSONValue {
        [
            "title": .string(title), "participants": .string(participants), "agenda": .string(agenda),
            "occurrenceFingerprint": occurrenceFingerprint.map(JSONValue.string) ?? .null,
            "eventId": eventId.map(JSONValue.string) ?? .null,
            "startTime": startTime.map(JSONValue.string) ?? .null,
            "endTime": endTime.map(JSONValue.string) ?? .null,
            "location": .string(location),
            "joinUrl": joinUrl.map(JSONValue.string) ?? .null,
            "organizer": organizer?.json ?? .null,
            "attendees": .array(attendees.map(\.json)),
        ]
    }

    /// Only `{title, participants, agenda}` reaches `manifest.json` (invariant #13).
    public var flatJSON: JSONValue {
        ["title": .string(title), "participants": .string(participants), "agenda": .string(agenda)]
    }
}

public struct PreRecordSeed: Equatable, Sendable {
    public var title: String
    public var participants: String
    public var agenda: String
}

public enum MeetingTemplate {
    /// Known video-call hosts, for stripping join boilerplate AND extracting the join URL.
    public static let joinHosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com"]

    static let joinHostRe = JSRegex(#"(zoom\.us|meet\.google\.com|teams\.microsoft\.com|teams\.live\.com)"#, .caseInsensitive)
    static let urlRe = JSRegex(#"https?://[^\s<>"')\]]+"#, .caseInsensitive)

    public struct Section: Equatable, Sendable {
        public let heading: String
        public let hint: String
    }

    /// Mirrors the summariser's fixed dual-track sections, so the live-notes
    /// skeleton and the AI summary read as one document.
    public static let skeletonSections: [Section] = [
        Section(heading: "Meeting Purpose", hint: "Why are we meeting? What outcome do we want?"),
        Section(heading: "Key Takeaways", hint: "The most important outcomes or decisions."),
        Section(heading: "Topics Discussed", hint: "Points raised, organised by topic."),
        Section(heading: "Action Items", hint: "- [ ] [Owner] Action item"),
        Section(heading: "My Commitments", hint: "Things I agreed to do or follow up on."),
        Section(heading: "Their Commitments", hint: "Things the other side agreed to do."),
        Section(heading: "Problems / Blockers", hint: "Issues raised, and by whom."),
        Section(heading: "Solutions / Proposals", hint: "Solutions discussed, and who proposed them."),
        Section(heading: "Next Steps", hint: "Agreed next steps and timeline."),
    ]

    private static let agendaPasses: [(JSRegex, String)] = [
        (JSRegex(#"https?://\S+"#, .caseInsensitive), ""),
        (JSRegex(#"^.*(zoom\.us|meet\.google\.com|teams\.microsoft\.com|teams\.live\.com)\S*.*$"#,
                 [.caseInsensitive, .anchorsMatchLines]), ""),
        (JSRegex(#"^.*Join Zoom Meeting.*$"#, [.caseInsensitive, .anchorsMatchLines]), ""),
        (JSRegex(#"^.*Meeting ID:.*$"#, [.caseInsensitive, .anchorsMatchLines]), ""),
        (JSRegex(#"^.*Passcode:.*$"#, [.caseInsensitive, .anchorsMatchLines]), ""),
        (JSRegex(#"^.*Join Microsoft Teams.*$"#, [.caseInsensitive, .anchorsMatchLines]), ""),
        (JSRegex(#"\n{3,}"#), "\n\n"),
    ]

    /// Strip URLs and meeting-join boilerplate so the agenda doesn't fill with
    /// Zoom/Meet/Teams junk. Cheap regex pass; capped at 500 characters.
    public static func buildAgendaFromNotes(_ notes: String?) -> String {
        guard let notes, !notes.isEmpty else { return "" }
        var cleaned = notes
        for (re, replacement) in agendaPasses { cleaned = re.replaceAll(cleaned, with: replacement) }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(500))
    }

    /// Display name, falling back to the email local-part (Google often returns
    /// only emails). Nil when neither is usable.
    public static func attendeeDisplayName(_ attendee: CalendarAttendee?) -> String? {
        guard let attendee else { return nil }
        let name = attendee.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        if attendee.email.contains("@") { return String(attendee.email.split(separator: "@", omittingEmptySubsequences: false)[0]) }
        return nil
    }

    /// The pre-record popup's seed: title, other attendees (self excluded), agenda.
    public static func buildPreRecordSeed(from event: CalendarEvent?) -> PreRecordSeed? {
        guard let event else { return nil }
        let others = event.attendees.filter { !$0.isCurrentUser }.compactMap { attendeeDisplayName($0) }
        return PreRecordSeed(title: event.title, participants: others.joined(separator: ", "),
                             agenda: buildAgendaFromNotes(event.notes))
    }

    /// The canonical join URL: location first, then notes; first URL on a known host.
    public static func extractJoinUrl(_ event: CalendarEvent?) -> String? {
        guard let event else { return nil }
        var sources: [String] = []
        if let l = event.location, !l.isEmpty { sources.append(l) }
        if let n = event.notes, !n.isEmpty { sources.append(n) }
        let trailing = JSRegex(#"[.,;:)]+$"#)
        for text in sources {
            for raw in urlRe.matches(text) {
                let url = trailing.replaceAll(raw, with: "")
                if joinHostRe.test(url) { return url }
            }
        }
        return nil
    }

    static func normaliseOrganiser(_ organiser: CalendarOrganiser?) -> CalendarOrganiser? {
        guard let organiser else { return nil }
        let name = organiser.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = organiser.email.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty && email.isEmpty { return nil }
        return CalendarOrganiser(name: name, email: email)
    }

    static func normaliseAttendee(_ a: CalendarAttendee) -> CalendarAttendee {
        CalendarAttendee(name: a.name.trimmingCharacters(in: .whitespacesAndNewlines),
                         email: a.email.trimmingCharacters(in: .whitespacesAndNewlines),
                         role: a.role, status: a.status, isCurrentUser: a.isCurrentUser)
    }

    /// Nil for a nil event.
    public static func buildMeetingContext(_ event: CalendarEvent?) -> MeetingContext? {
        guard let event, let seed = buildPreRecordSeed(from: event) else { return nil }
        return MeetingContext(
            title: seed.title, participants: seed.participants, agenda: seed.agenda,
            occurrenceFingerprint: event.occurrenceFingerprint, eventId: event.id,
            startTime: event.startTime, endTime: event.endTime, location: event.location ?? "",
            joinUrl: extractJoinUrl(event), organizer: normaliseOrganiser(event.organizer),
            attendees: event.attendees.map(normaliseAttendee))
    }

    /// A single, always-valid double-quoted YAML scalar: untrusted titles can
    /// never open a new frontmatter key.
    static func yamlScalar(_ value: String) -> String {
        let s = JSRegex(#"[\r\n]+"#).replaceAll(
            value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""), with: " ")
        return "\"\(s)\""
    }

    static func attendeeLine(_ a: CalendarAttendee) -> String {
        let name = attendeeDisplayName(a) ?? (a.email.isEmpty ? "Unknown" : a.email)
        var tags: [String] = []
        if a.isCurrentUser { tags.append("you") }
        if a.role.lowercased() == "organizer" { tags.append("organiser") }
        if !a.status.isEmpty, a.status.lowercased() != "unknown" { tags.append(a.status.lowercased()) }
        let tagSuffix = tags.isEmpty ? "" : " (\(tags.joined(separator: ", ")))"
        let emailSuffix = !a.email.isEmpty && a.email != name ? " — \(a.email)" : ""
        return "- \(name)\(tagSuffix)\(emailSuffix)"
    }

    /// Render the skeleton. Deterministic for a fixed `generatedAt`.
    public static func renderSkeletonMarkdown(_ context: MeetingContext?, generatedAt: String? = nil) -> String {
        let ctx = context ?? MeetingContext()
        let stamp = generatedAt ?? JSDate.isoString(Date())
        let title = ctx.title.isEmpty ? "Meeting" : ctx.title

        var fm: [String] = ["title: \(yamlScalar(title))"]
        if let s = ctx.startTime, !s.isEmpty { fm.append("start: \(yamlScalar(s))") }
        if let e = ctx.endTime, !e.isEmpty { fm.append("end: \(yamlScalar(e))") }
        if !ctx.location.isEmpty { fm.append("location: \(yamlScalar(ctx.location))") }
        if let j = ctx.joinUrl, !j.isEmpty { fm.append("join_url: \(yamlScalar(j))") }
        if let org = ctx.organizer, !(org.name.isEmpty && org.email.isEmpty) {
            fm.append("organiser: \(yamlScalar([org.name, org.email].filter { !$0.isEmpty }.joined(separator: " ")))")
        }
        if let fp = ctx.occurrenceFingerprint, !fp.isEmpty { fm.append("fingerprint: \(yamlScalar(fp))") }
        fm.append("generated: \(yamlScalar(stamp))")
        fm.append("source: \(yamlScalar("cxnotes"))")

        var lines = ["---"] + fm + ["---", "", "# \(title)", ""]

        lines.append("## Agenda")
        let agenda = ctx.agenda.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append(agenda.isEmpty ? "_No agenda supplied._" : agenda)
        lines.append("")

        lines.append("## Attendees")
        let participants = ctx.participants.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ctx.attendees.isEmpty {
            lines.append(contentsOf: ctx.attendees.map(attendeeLine))
        } else if !participants.isEmpty {
            // Flat/manual context: only a comma-joined participants string.
            for name in ctx.participants.split(separator: ",", omittingEmptySubsequences: false)
                .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !name.isEmpty {
                lines.append("- \(name)")
            }
        } else {
            lines.append("_No attendees listed._")
        }
        lines.append("")

        for section in skeletonSections {
            lines.append("## \(section.heading)")
            lines.append("_\(section.hint)_")
            lines.append("")
        }

        var out = lines.joined(separator: "\n")
        while out.hasSuffix("\n") { out.removeLast() }
        return out + "\n"
    }
}
