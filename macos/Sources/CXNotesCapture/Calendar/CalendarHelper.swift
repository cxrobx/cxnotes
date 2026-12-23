import Foundation
import EventKit
import CXNotesKit

// Port of native/calendar-helper/Sources/CalendarHelper/main.swift.
//
// calendar-helper — macOS EventKit calendar query, in-process.
//
// Subcommands:
//   request-access              — prompt for Calendar access. Exit 0 = granted, 2 = denied,
//                                 3 = not-determined (prompt deferred), 1 = error.
//   upcoming --window-minutes N — JSON array of events starting within the next N minutes.
//   current                     — JSON object of the event whose [start, end] contains now, or `null`.
//
// JSON output goes to stdout (pretty-printed, sorted keys). Status messages go
// to stderr. Exit codes: 0 = success, 1 = error, 2 = permission denied,
// 3 = not determined.
//
// In-process the Calendar prompt is keyed to the APP's signature, and the app
// bundle carries both usage-description keys (gotcha #7). The MCP server gets
// the same grant by running the signed app binary as `CXNotes --calendar-helper
// …` (gotcha #8) — see `CaptureCLI`.

/// Permission state we care about, normalised across macOS versions.
public enum CalendarAccessState: String, Sendable {
    case granted
    case denied
    case notDetermined = "not-determined"

    /// The helper's mapping, verbatim. Write-only access cannot read events,
    /// so it counts as denied.
    public init(_ status: EKAuthorizationStatus) {
        switch status {
        case .notDetermined:
            self = .notDetermined
        case .denied, .restricted:
            self = .denied
        case .fullAccess:
            // Same raw value (3) as the deprecated pre-14 `.authorized`, so
            // this one case covers both.
            self = .granted
        case .writeOnly:
            // Write-only access does not let us read events.
            self = .denied
        @unknown default:
            self = .denied
        }
    }

    public static var current: CalendarAccessState {
        CalendarAccessState(EKEventStore.authorizationStatus(for: .event))
    }
}

/// A participant, as values (built from `EKParticipant`).
public struct CalendarParticipantRecord: Equatable, Sendable {
    public var name: String?
    public var url: URL?
    public var role: String
    public var status: String
    public var isCurrentUser: Bool

    public init(name: String?, url: URL?, role: String, status: String, isCurrentUser: Bool) {
        self.name = name
        self.url = url
        self.role = role
        self.status = status
        self.isCurrentUser = isCurrentUser
    }
}

/// An event, as values (built from `EKEvent`), so the JSON shape is testable.
public struct CalendarEventRecord: Equatable, Sendable {
    public var eventIdentifier: String?
    public var calendarItemIdentifier: String
    public var title: String?
    public var startDate: Date
    public var endDate: Date
    public var isAllDay: Bool
    public var calendarTitle: String?
    public var organiser: CalendarParticipantRecord?
    public var attendees: [CalendarParticipantRecord]?
    public var notes: String?
    public var location: String?

    public init(eventIdentifier: String?, calendarItemIdentifier: String, title: String?, startDate: Date,
                endDate: Date, isAllDay: Bool, calendarTitle: String?, organiser: CalendarParticipantRecord?,
                attendees: [CalendarParticipantRecord]?, notes: String?, location: String?) {
        self.eventIdentifier = eventIdentifier
        self.calendarItemIdentifier = calendarItemIdentifier
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.isAllDay = isAllDay
        self.calendarTitle = calendarTitle
        self.organiser = organiser
        self.attendees = attendees
        self.notes = notes
        self.location = location
    }
}

/// Where the calendar entry point gets its answers. `live` is EventKit; tests
/// substitute values so nothing prompts.
struct CalendarBackend: @unchecked Sendable {
    var accessState: () -> CalendarAccessState
    var requestAccess: () async -> CalendarAccessState
    var upcoming: (_ windowMinutes: Int) -> [CalendarEventRecord]
    var current: () -> CalendarEventRecord?

    static var live: CalendarBackend {
        // One store per backend, created lazily: creating it does not prompt,
        // but there is no reason to touch EventKit for a usage error.
        final class StoreBox: @unchecked Sendable {
            lazy var store = EKEventStore()
        }
        let box = StoreBox()
        return CalendarBackend(
            accessState: { CalendarAccessState.current },
            requestAccess: { await CalendarHelper.requestAccess(store: box.store) },
            upcoming: { CalendarHelper.fetchUpcoming(store: box.store, windowMinutes: $0).map(CalendarEventRecord.init) },
            current: { CalendarHelper.fetchCurrent(store: box.store).map(CalendarEventRecord.init) }
        )
    }
}

extension CalendarParticipantRecord {
    init(_ p: EKParticipant) {
        self.init(name: p.name, url: p.url, role: CalendarHelper.attendeeRoleString(p.participantRole),
                  status: CalendarHelper.attendeeStatusString(p.participantStatus), isCurrentUser: p.isCurrentUser)
    }
}

extension CalendarEventRecord {
    init(_ event: EKEvent) {
        self.init(
            eventIdentifier: event.eventIdentifier,
            calendarItemIdentifier: event.calendarItemIdentifier,
            title: event.title,
            startDate: event.startDate,
            endDate: event.endDate,
            isAllDay: event.isAllDay,
            calendarTitle: event.calendar?.title,
            organiser: event.organizer.map(CalendarParticipantRecord.init),
            attendees: event.attendees?.map(CalendarParticipantRecord.init),
            notes: event.notes,
            location: event.location
        )
    }
}

enum CalendarHelper {
    static let usage = """
    Usage:
      calendar-helper request-access
      calendar-helper upcoming --window-minutes N
      calendar-helper current

    """

    static func requestAccess(store: EKEventStore) async -> CalendarAccessState {
        if #available(macOS 14.0, *) {
            do {
                let granted = try await store.requestFullAccessToEvents()
                return granted ? .granted : .denied
            } catch {
                return .denied
            }
        } else {
            return await withCheckedContinuation { continuation in
                store.requestAccess(to: .event) { granted, _ in
                    continuation.resume(returning: granted ? .granted : .denied)
                }
            }
        }
    }

    /// ISO-8601 with fractional seconds is overkill — minute precision is what callers need
    /// for occurrence fingerprinting. A stable ISO formatter (UTC, second precision).
    static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    static func iso(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }

    static func attendeeStatusString(_ status: EKParticipantStatus) -> String {
        switch status {
        case .unknown: return "unknown"
        case .pending: return "pending"
        case .accepted: return "accepted"
        case .declined: return "declined"
        case .tentative: return "tentative"
        case .delegated: return "delegated"
        case .completed: return "completed"
        case .inProcess: return "in-process"
        @unknown default: return "unknown"
        }
    }

    static func attendeeRoleString(_ role: EKParticipantRole) -> String {
        switch role {
        case .unknown: return "unknown"
        case .required: return "required"
        case .optional: return "optional"
        case .chair: return "chair"
        case .nonParticipant: return "non-participant"
        @unknown default: return "unknown"
        }
    }

    static func emailFromURL(_ url: URL?) -> String? {
        guard let url = url else { return nil }
        let s = url.absoluteString
        if s.lowercased().hasPrefix("mailto:") {
            return String(s.dropFirst("mailto:".count))
        }
        return nil
    }

    static func participantDict(_ p: CalendarParticipantRecord) -> [String: Any] {
        [
            "role": p.role,
            "status": p.status,
            "isCurrentUser": p.isCurrentUser,
            "name": p.name ?? "",
            "email": emailFromURL(p.url) ?? ""
        ]
    }

    /// The JSON-serialisable dictionary the helper printed per event.
    static func eventDict(_ event: CalendarEventRecord) -> [String: Any] {
        let attendees: [[String: Any]] = (event.attendees ?? []).map { participantDict($0) }
        let declinedByMe: Bool = (event.attendees ?? []).contains { p in
            p.isCurrentUser && p.status == "declined"
        }

        // Stable occurrence fingerprint: calendarItemIdentifier is stable across CalDAV resync,
        // and is the same across all occurrences of a recurring event — so we composite it with
        // the start time so each occurrence is uniquely addressable.
        let fingerprint = "cal:\(event.calendarItemIdentifier):\(iso(event.startDate))"

        var organiser: [String: Any] = [:]
        if let org = event.organiser {
            organiser["name"] = org.name ?? ""
            organiser["email"] = emailFromURL(org.url) ?? ""
        }

        return [
            "id": event.eventIdentifier ?? event.calendarItemIdentifier,
            "occurrenceFingerprint": fingerprint,
            "title": event.title ?? "",
            "startTime": iso(event.startDate),
            "endTime": iso(event.endDate),
            "isAllDay": event.isAllDay,
            "calendarTitle": event.calendarTitle ?? "",
            "organizer": organiser,
            "attendees": attendees,
            "notes": event.notes ?? "",
            "location": event.location ?? "",
            "declinedByMe": declinedByMe
        ]
    }

    static func fetchUpcoming(store: EKEventStore, windowMinutes: Int, now: Date = Date()) -> [EKEvent] {
        let end = now.addingTimeInterval(TimeInterval(windowMinutes * 60))
        let calendars = store.calendars(for: .event)
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: calendars)
        let events = store.events(matching: predicate)
        // EventKit returns events whose range overlaps the window. We want events that
        // *start* within the window (so we don't re-suggest meetings already underway).
        return events.filter { ev in
            ev.startDate >= now && ev.startDate <= end
        }.sorted { $0.startDate < $1.startDate }
    }

    static func fetchCurrent(store: EKEventStore, now: Date = Date()) -> EKEvent? {
        // 4-hour search window centred on "now" is plenty — the longest sane meeting is well within this.
        let start = now.addingTimeInterval(-2 * 3600)
        let end = now.addingTimeInterval(2 * 3600)
        let calendars = store.calendars(for: .event)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
        let events = store.events(matching: predicate)
        return events.first { ev in
            ev.startDate <= now && ev.endDate > now && !ev.isAllDay
        }
    }

    /// Pretty-printed, sorted keys, as the helper wrote it.
    static func json(_ obj: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// The binary's `run()`. Every path finishes the handle.
    static func run(_ handle: InProcessHelperHandle, arguments: [String], backend: CalendarBackend) async {
        // A handle killed before the body ran must not go on to touch EventKit
        // (an access request would raise the Calendar prompt for nobody).
        guard !handle.hasExited else { return }
        let args = ["calendar-helper"] + arguments
        guard args.count >= 2 else {
            handle.err(usage)
            handle.finish(1)
            return
        }

        func writeJSON(_ obj: Any) -> Bool {
            do {
                handle.out(try json(obj))
                return true
            } catch {
                handle.err("ERROR: Failed to serialise JSON: \(error.localizedDescription)")
                handle.finish(1)
                return false
            }
        }

        func ensureGranted() -> Bool {
            switch backend.accessState() {
            case .granted:
                return true
            case .denied:
                handle.err("ERROR: Calendar access denied")
                handle.finish(2)
                return false
            case .notDetermined:
                handle.err("ERROR: Calendar access not determined — run `calendar-helper request-access` first")
                handle.finish(3)
                return false
            }
        }

        switch args[1] {
        case "request-access":
            let state = backend.accessState()
            if state == .granted {
                if writeJSON(["status": "granted"]) { handle.finish(0) }
                return
            }
            if state == .denied {
                if writeJSON(["status": "denied"]) { handle.finish(2) }
                return
            }
            // Not determined — actually trigger the prompt
            let result = await backend.requestAccess()
            guard writeJSON(["status": result.rawValue]) else { return }
            switch result {
            case .granted: handle.finish(0)
            case .denied: handle.finish(2)
            case .notDetermined: handle.finish(3)
            }

        case "upcoming":
            guard ensureGranted() else { return }
            var windowMinutes = 15
            var i = 2
            while i < args.count {
                switch args[i] {
                case "--window-minutes":
                    if i + 1 < args.count, let v = Int(args[i + 1]) {
                        windowMinutes = v
                        i += 2
                    } else {
                        handle.err("ERROR: Invalid --window-minutes value")
                        handle.finish(1)
                        return
                    }
                default:
                    handle.err("WARNING: Unknown argument: \(args[i])")
                    i += 1
                }
            }
            let dicts = backend.upcoming(windowMinutes).map { eventDict($0) }
            if writeJSON(dicts) { handle.finish(0) }

        case "current":
            guard ensureGranted() else { return }
            if let ev = backend.current() {
                if writeJSON(eventDict(ev)) { handle.finish(0) }
            } else {
                // Print JSON null literal — easier than serialising NSNull
                handle.out("null")
                handle.finish(0)
            }

        default:
            handle.err(usage)
            handle.finish(1)
        }
    }
}
