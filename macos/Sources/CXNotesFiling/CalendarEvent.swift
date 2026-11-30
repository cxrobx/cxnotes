import Foundation
import CXNotesKit

// The calendar event shape every source emits — the calendar-helper JSON
// (EventKit), the cxmail mapping, and what the MCP server stages. JSON keys are
// unchanged (`organizer` is EventKit's key and is deliberately American — the
// British-English gate excludes it), so events round-trip through the helper's
// stdout and the handoff directory byte-compatibly. Keys this struct does not
// model are kept in `extras` and written back out.
//
// Public surface: `CalendarEvent`, `CalendarAttendee`, `CalendarOrganiser`,
// each with `init(json:)` and `json`.

public struct CalendarAttendee: Equatable, Sendable {
    public var name: String
    public var email: String
    public var role: String
    public var status: String
    public var isCurrentUser: Bool

    public init(name: String = "", email: String = "", role: String = "", status: String = "", isCurrentUser: Bool = false) {
        self.name = name; self.email = email; self.role = role; self.status = status; self.isCurrentUser = isCurrentUser
    }

    /// Lenient: non-string fields read as empty, `isCurrentUser` only when literally `true`.
    public init?(json: JSONValue) {
        guard json.objectValue != nil else { return nil }
        self.init(name: json["name"].stringValue ?? "", email: json["email"].stringValue ?? "",
                  role: json["role"].stringValue ?? "", status: json["status"].stringValue ?? "",
                  isCurrentUser: json["isCurrentUser"].boolValue == true)
    }

    public var json: JSONValue {
        ["name": .string(name), "email": .string(email), "role": .string(role), "status": .string(status),
         "isCurrentUser": .bool(isCurrentUser)]
    }
}

public struct CalendarOrganiser: Equatable, Sendable {
    public var name: String
    public var email: String
    public init(name: String = "", email: String = "") { self.name = name; self.email = email }
    public var json: JSONValue { ["name": .string(name), "email": .string(email)] }
}

public struct CalendarEvent: Equatable, Sendable {
    public var id: String?
    public var occurrenceFingerprint: String?
    public var title: String
    public var startTime: String?
    public var endTime: String?
    public var isAllDay: Bool
    public var calendarTitle: String?
    public var organizer: CalendarOrganiser?
    /// Nil when the source sent no attendee list at all (distinct from `[]`).
    public var attendeeList: [CalendarAttendee]?
    public var notes: String?
    public var location: String?
    public var declinedByMe: Bool
    /// Provenance flag: lets `passesMeetingFilter` skip the ≥2-attendee gate (cxmail).
    public var meetingWorthy: Bool
    public var cxmailSource: JSONValue?
    public var confidence: JSONValue?
    /// Set by attendee completion (gotcha #21).
    public var attendeesCompletedFrom: String?
    /// Keys this struct does not model, preserved on the way back out.
    public var extras: [String: JSONValue]

    public var attendees: [CalendarAttendee] {
        get { attendeeList ?? [] }
        set { attendeeList = newValue }
    }

    public init(id: String? = nil, occurrenceFingerprint: String? = nil, title: String = "", startTime: String? = nil,
                endTime: String? = nil, isAllDay: Bool = false, calendarTitle: String? = nil,
                organizer: CalendarOrganiser? = nil, attendees: [CalendarAttendee]? = nil, notes: String? = nil,
                location: String? = nil, declinedByMe: Bool = false, meetingWorthy: Bool = false,
                cxmailSource: JSONValue? = nil, confidence: JSONValue? = nil, attendeesCompletedFrom: String? = nil,
                extras: [String: JSONValue] = [:]) {
        self.id = id; self.occurrenceFingerprint = occurrenceFingerprint; self.title = title
        self.startTime = startTime; self.endTime = endTime; self.isAllDay = isAllDay
        self.calendarTitle = calendarTitle; self.organizer = organizer; self.attendeeList = attendees
        self.notes = notes; self.location = location; self.declinedByMe = declinedByMe
        self.meetingWorthy = meetingWorthy; self.cxmailSource = cxmailSource; self.confidence = confidence
        self.attendeesCompletedFrom = attendeesCompletedFrom; self.extras = extras
    }

    static let modelledKeys: Set<String> = [
        "id", "occurrenceFingerprint", "title", "startTime", "endTime", "isAllDay", "calendarTitle", "organizer",
        "attendees", "notes", "location", "declinedByMe", "meetingWorthy", "cxmailSource", "confidence",
        "attendeesCompletedFrom",
    ]

    /// Nil for anything that is not a JSON object (the JS `typeof event !== 'object'` guards).
    public init?(json: JSONValue) {
        guard let obj = json.objectValue else { return nil }
        var organiser: CalendarOrganiser?
        if obj["organizer"]?.objectValue != nil {
            organiser = CalendarOrganiser(name: json["organizer"]["name"].stringValue ?? "",
                                          email: json["organizer"]["email"].stringValue ?? "")
        }
        let id: String?
        switch json["id"] {
        case .string(let s): id = s
        case .number(let n): id = jsNumberString(n)
        default: id = nil
        }
        self.init(
            id: id,
            occurrenceFingerprint: json["occurrenceFingerprint"].stringValue,
            title: json["title"].stringValue ?? "",
            startTime: json["startTime"].stringValue,
            endTime: json["endTime"].stringValue,
            isAllDay: json["isAllDay"].truthy,
            calendarTitle: json["calendarTitle"].stringValue,
            organizer: organiser,
            attendees: json["attendees"].arrayValue.map { $0.compactMap(CalendarAttendee.init(json:)) },
            notes: json["notes"].stringValue,
            location: json["location"].stringValue,
            declinedByMe: json["declinedByMe"].truthy,
            meetingWorthy: json["meetingWorthy"].truthy,
            cxmailSource: obj["cxmailSource"],
            confidence: obj["confidence"],
            attendeesCompletedFrom: json["attendeesCompletedFrom"].stringValue,
            extras: obj.filter { !Self.modelledKeys.contains($0.key) })
    }

    public var json: JSONValue {
        var o = extras
        if let id { o["id"] = .string(id) }
        if let occurrenceFingerprint { o["occurrenceFingerprint"] = .string(occurrenceFingerprint) }
        o["title"] = .string(title)
        if let startTime { o["startTime"] = .string(startTime) }
        if let endTime { o["endTime"] = .string(endTime) }
        o["isAllDay"] = .bool(isAllDay)
        if let calendarTitle { o["calendarTitle"] = .string(calendarTitle) }
        if let organizer { o["organizer"] = organizer.json }
        if let attendeeList { o["attendees"] = .array(attendeeList.map(\.json)) }
        if let notes { o["notes"] = .string(notes) }
        if let location { o["location"] = .string(location) }
        o["declinedByMe"] = .bool(declinedByMe)
        if meetingWorthy { o["meetingWorthy"] = true }
        if let cxmailSource { o["cxmailSource"] = cxmailSource }
        if let confidence { o["confidence"] = confidence }
        if let attendeesCompletedFrom { o["attendeesCompletedFrom"] = .string(attendeesCompletedFrom) }
        return .object(o)
    }

    public var startDate: Date? { JSDate.parse(startTime) }
    public var endDate: Date? { JSDate.parse(endTime) }
}

// MARK: - Source protocol

public enum CalendarPermission: String, Sendable, Equatable {
    case granted
    case denied
    case notDetermined = "not-determined"
}

/// `{ events } | { events: [], error }` — errors are typed results, never thrown.
public struct UpcomingEventsResult: Equatable, Sendable {
    public var events: [CalendarEvent]
    public var error: String?
    public init(events: [CalendarEvent], error: String? = nil) { self.events = events; self.error = error }
}

/// `{ event } | { event: null, error }`.
public struct CurrentEventResult: Equatable, Sendable {
    public var event: CalendarEvent?
    public var error: String?
    public init(event: CalendarEvent?, error: String? = nil) { self.event = event; self.error = error }
}

/// The interface `CalendarSuggester` polls; cxmail, EventKit and the fallback
/// wrapper all implement it. No method throws.
public protocol CalendarSource: AnyObject, Sendable {
    /// Sync availability gate (the auto-fallback selector's question).
    func isAvailable() -> Bool
    func ensurePermission() async -> CalendarPermission
    func getUpcomingEvents(windowMinutes: Int) async -> UpcomingEventsResult
    func getCurrentEvent() async -> CurrentEventResult
}
