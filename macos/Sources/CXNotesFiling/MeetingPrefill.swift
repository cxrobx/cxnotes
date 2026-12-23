import Foundation
import CXNotesKit

/// A meeting Meeting Copilot has prepared ahead of time (the
/// `meeting-copilot-prep` skill), read from its staged-prep folder. CXNotes
/// only READS these files: Meeting Copilot owns them and moves each into its
/// session when that session starts.
public struct CopilotPrep: Equatable, Sendable {
    public var id: String
    public var title: String
    /// cxmail's invite uid, when the prep is for a calendar invite.
    public var eventUid: String?
    public var startsAt: Date?
    public var endsAt: Date?
    public var attendees: [String]
    public var agenda: [String]

    public init(id: String, title: String, eventUid: String? = nil, startsAt: Date? = nil, endsAt: Date? = nil,
                attendees: [String] = [], agenda: [String] = []) {
        self.id = id; self.title = title; self.eventUid = eventUid; self.startsAt = startsAt; self.endsAt = endsAt
        self.attendees = attendees; self.agenda = agenda
    }
}

/// What the pre-record prompt opens with when Start is pressed by hand: the
/// meeting in progress or about to begin (cxmail's invites and Google
/// Calendar, or EventKit), with Meeting Copilot's staged prep for it when
/// there is one. Pure: the coordinator supplies the events, the preps and now.
public enum MeetingPrefill {
    /// How far ahead a meeting counts as "this one".
    public static let leadSeconds: TimeInterval = 15 * 60
    /// A prep with no end time is current this long after it starts
    /// (Meeting Copilot's own `NO_END_GRACE_MS`).
    public static let prepNoEndGrace: TimeInterval = 2 * 60 * 60

    /// `$COPILOT_STAGED_DIR`, else `~/.meeting-copilot/staged` (Meeting
    /// Copilot's `stagedDir()`).
    public static func copilotStagedDir(home: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let dir = environment["COPILOT_STAGED_DIR"], !dir.isEmpty { return dir }
        return join(home, ".meeting-copilot", "staged")
    }

    /// Every readable version-1 prep in `dir`. A missing folder, an unreadable
    /// or malformed file, or another version is skipped, never an error: the
    /// prompt must open whatever is on disk.
    public static func loadCopilotPreps(dir: String) -> [CopilotPrep] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        return names.filter { $0.hasSuffix(".json") }.sorted().compactMap { name in
            guard let v = JSONFile.read(join(dir, name)), v["version"].intValue == 1,
                  let title = v["title"].stringValue else { return nil }
            let uid = v["eventUid"].stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let attendees: [String] = (v["attendees"].arrayValue ?? []).compactMap { a in
                let name = (a["name"].stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { return name }
                let email = a["email"].stringValue ?? ""
                return email.isEmpty ? nil : email
            }
            return CopilotPrep(id: v["id"].stringValue ?? (name as NSString).deletingPathExtension, title: title,
                               eventUid: uid, startsAt: JSDate.parse(v["startsAt"].stringValue),
                               endsAt: JSDate.parse(v["endsAt"].stringValue), attendees: attendees,
                               agenda: v["agenda"].stringArray.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                   .filter { !$0.isEmpty })
        }
    }

    /// The meeting a manual Start most likely means: one in progress (the
    /// latest to have started), else the soonest to start within the lead
    /// window. Only events the banner itself would offer (`MeetingFilter`), so
    /// a flight or an all-day item never names the recording.
    public static func pickEvent(_ events: [CalendarEvent], now: Date, denylist: [String] = []) -> CalendarEvent? {
        let eligible = events.filter { MeetingFilter.passes($0, denylist: denylist) }
        let inProgress = eligible.filter { ev in
            guard let s = ev.startDate, let e = ev.endDate else { return false }
            return s <= now && now < e
        }
        if let current = inProgress.max(by: { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }) {
            return current
        }
        return eligible.filter { ev in
            guard let s = ev.startDate else { return false }
            return s > now && s.timeIntervalSince(now) <= leadSeconds
        }.min { ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture) }
    }

    /// cxmail's invite uid from a cxmail occurrence fingerprint
    /// (`cxmail:<uid>:<startISO>`); nil for EventKit and for an invite with no
    /// uid (whose key is `summary|minute`).
    public static func cxmailEventUid(_ event: CalendarEvent) -> String? {
        guard let fp = event.occurrenceFingerprint, fp.hasPrefix("cxmail:"), let start = event.startTime,
              fp.hasSuffix(":" + start) else { return nil }
        let uid = String(fp.dropFirst("cxmail:".count).dropLast(start.count + 1))
        return uid.isEmpty || uid.contains("|") ? nil : uid
    }

    /// The prep for `event` — by invite uid, else by the same title starting
    /// within the lead window of it. With no event, a prep whose own time is
    /// now or about to be.
    public static func matchPrep(_ preps: [CopilotPrep], event: CalendarEvent?, now: Date) -> CopilotPrep? {
        if let event {
            if let uid = cxmailEventUid(event), let byUid = preps.first(where: { $0.eventUid == uid }) { return byUid }
            let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !title.isEmpty, let start = event.startDate else { return nil }
            return preps.first { p in
                guard let ps = p.startsAt else { return false }
                return p.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == title
                    && abs(ps.timeIntervalSince(start)) <= leadSeconds
            }
        }
        return preps.filter { p in
            guard let s = p.startsAt else { return false }
            let end = p.endsAt ?? s.addingTimeInterval(prepNoEndGrace)
            return s.timeIntervalSince(now) <= leadSeconds && now < end
        }.min { ($0.startsAt ?? .distantFuture) < ($1.startsAt ?? .distantFuture) }
    }

    /// The prompt's fields. The calendar names the meeting and its people; a
    /// prep's agenda (curated for this meeting) is preferred over the invite's
    /// description, and fills in whatever the calendar left blank.
    public static func seed(event: CalendarEvent?, prep: CopilotPrep?) -> PreRecordSeed? {
        let fromEvent = MeetingTemplate.buildPreRecordSeed(from: event)
        if fromEvent == nil && prep == nil { return nil }
        let title = nonEmpty(fromEvent?.title) ?? prep?.title ?? ""
        let participants = nonEmpty(fromEvent?.participants) ?? prep.map { $0.attendees.joined(separator: ", ") } ?? ""
        let prepAgenda = prep.map { $0.agenda.map { "- \($0)" }.joined(separator: "\n") } ?? ""
        let agenda = nonEmpty(prepAgenda) ?? fromEvent?.agenda ?? ""
        return PreRecordSeed(title: title, participants: participants, agenda: agenda)
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s
    }
}
