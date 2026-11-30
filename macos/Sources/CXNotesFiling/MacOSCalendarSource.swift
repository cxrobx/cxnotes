import Foundation
import CXNotesKit

/// macOS (EventKit) calendar source — port of `services/calendarSources/macOSCalendarSource.js`.
///
/// Talks to EventKit through Kit's `CaptureHelpers` `.calendar` kind: the former
/// `calendar-helper` executable, same argument list, same stdout JSON, same exit
/// codes (0 ok / 2 denied / 3 not determined). The Calendar prompt is fired by
/// that helper's first `EKEventStore` access and keyed to the code signature
/// (invariant #7, gotchas #7/#8) — so every call goes through the one
/// `helpers` instance the app owns.
///
/// Errors (helper failure, permission, bad JSON) are typed results, never
/// thrown, so the suggester can self-disable instead of looping.
public final class MacOSCalendarSource: CalendarSource, @unchecked Sendable {
    public static let helperInvocationTimeout: TimeInterval = 5

    public struct HelperResult: Sendable {
        public let code: Int32
        public let stdout: String
        public let stderr: String
        public init(code: Int32, stdout: String, stderr: String) { self.code = code; self.stdout = stdout; self.stderr = stderr }
    }

    public typealias HelperRunner = @Sendable (_ arguments: [String]) async -> HelperResult

    let runHelper: HelperRunner
    let available: @Sendable () -> Bool

    /// Production: route through the app's capture helpers.
    public convenience init(helpers: CaptureHelpers, timeout: TimeInterval = MacOSCalendarSource.helperInvocationTimeout) {
        self.init(available: { helpers.isAvailable(.calendar) }) { args in
            let r = await helpers.run(.calendar, arguments: args, timeout: timeout)
            // A timed-out helper is an error, exactly like the JS `code: -1` path.
            return HelperResult(code: r.timedOut ? -1 : r.exitCode, stdout: r.stdout,
                                stderr: r.timedOut ? r.stderr + "\ntimeout" : r.stderr)
        }
    }

    /// Tests: inject the helper directly.
    public init(available: @escaping @Sendable () -> Bool = { true }, runHelper: @escaping HelperRunner) {
        self.available = available
        self.runHelper = runHelper
    }

    public func isAvailable() -> Bool { available() }

    /// Fires the Calendar prompt if needed and reports the resulting state.
    /// Anything unexpected is `denied`, so a caller can never loop on it.
    public func ensurePermission() async -> CalendarPermission {
        let r = await runHelper(["request-access"])
        switch r.code {
        case CaptureHelperKind.exitOK: return .granted
        case CaptureHelperKind.exitPermissionDenied: return .denied
        case CaptureHelperKind.exitNotDetermined: return .notDetermined
        default: return .denied
        }
    }

    public func getUpcomingEvents(windowMinutes: Int) async -> UpcomingEventsResult {
        let r = await runHelper(["upcoming", "--window-minutes", String(windowMinutes)])
        if r.code == CaptureHelperKind.exitPermissionDenied { return UpcomingEventsResult(events: [], error: "permission-denied") }
        if r.code == CaptureHelperKind.exitNotDetermined { return UpcomingEventsResult(events: [], error: "not-determined") }
        if r.code != CaptureHelperKind.exitOK { return UpcomingEventsResult(events: [], error: "helper-exit-\(r.code)") }
        do {
            let parsed = try JSONValue.parse(r.stdout)
            guard let arr = parsed.arrayValue else { return UpcomingEventsResult(events: [], error: "unexpected-shape") }
            return UpcomingEventsResult(events: arr.compactMap(CalendarEvent.init(json:)))
        } catch {
            return UpcomingEventsResult(events: [], error: "parse-failed: \(error.localizedDescription)")
        }
    }

    public func getCurrentEvent() async -> CurrentEventResult {
        let r = await runHelper(["current"])
        if r.code == CaptureHelperKind.exitPermissionDenied { return CurrentEventResult(event: nil, error: "permission-denied") }
        if r.code == CaptureHelperKind.exitNotDetermined { return CurrentEventResult(event: nil, error: "not-determined") }
        if r.code != CaptureHelperKind.exitOK { return CurrentEventResult(event: nil, error: "helper-exit-\(r.code)") }
        let out = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty || out == "null" { return CurrentEventResult(event: nil) }
        do {
            let parsed = try JSONValue.parse(out)
            return CurrentEventResult(event: CalendarEvent(json: parsed))
        } catch {
            return CurrentEventResult(event: nil, error: "parse-failed: \(error.localizedDescription)")
        }
    }
}

/// Fallback calendar source — port of `services/calendarSources/fallbackCalendarSource.js`.
///
/// Picks per the `calendarSource` setting: `auto` (cxmail when its DB is
/// present, else EventKit), `cxmail` (forced, no fallback), `macos` (forced).
/// The mode is re-read on each `ensurePermission()` (the suggester calls it on
/// every start). While cxmail is active, EventKit's roster completes cxmail's
/// (gotcha #21), cached for a minute so polling isn't a helper call per tick.
public final class FallbackCalendarSource: CalendarSource, @unchecked Sendable {
    public static let modeAuto = "auto"
    public static let modeCxmail = "cxmail"
    public static let modeMacos = "macos"
    /// Attendee lists change on the scale of days; a minute of staleness is free.
    public static let rosterCacheTtlMs: Double = 60 * 1000

    let cxmail: CalendarSource
    let macos: CalendarSource
    let getMode: @Sendable () -> String?
    let onPick: (@Sendable (_ label: String, _ mode: String) -> Void)?
    let now: @Sendable () -> Double
    let ttlMs: Double

    private let lock = NSLock()
    private var active: CalendarSource?
    private var macosPermission: CalendarPermission?
    private var rosterCache: [String: (events: [CalendarEvent], atMs: Double)] = [:]

    public init(cxmail: CalendarSource, macos: CalendarSource,
                getMode: @escaping @Sendable () -> String? = { FallbackCalendarSource.modeAuto },
                onPick: (@Sendable (String, String) -> Void)? = nil,
                now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 },
                rosterCacheTtlMs: Double = FallbackCalendarSource.rosterCacheTtlMs) {
        self.cxmail = cxmail
        self.macos = macos
        self.getMode = getMode
        self.onPick = onPick
        self.now = now
        self.ttlMs = rosterCacheTtlMs.isFinite ? rosterCacheTtlMs : Self.rosterCacheTtlMs
    }

    public func isAvailable() -> Bool { cxmail.isAvailable() || macos.isAvailable() }

    @discardableResult
    func pick() -> CalendarSource {
        let raw = getMode() ?? ""
        let mode = raw.isEmpty ? Self.modeAuto : raw
        let chosen: CalendarSource
        let label: String
        if mode == Self.modeMacos {
            chosen = macos; label = "macos"
        } else if mode == Self.modeCxmail {
            chosen = cxmail; label = "cxmail"
        } else {
            let ready = cxmail.isAvailable()
            chosen = ready ? cxmail : macos
            label = ready ? "cxmail" : "macos"
        }
        lock.lock()
        let changed = active !== chosen
        active = chosen
        lock.unlock()
        if changed { onPick?(label, mode) }
        return chosen
    }

    func activeOrPick() -> CalendarSource {
        lock.lock(); let a = active; lock.unlock()
        return a ?? pick()
    }

    public func ensurePermission() async -> CalendarPermission {
        let chosen = pick()
        let result = await chosen.ensurePermission()
        // While cxmail is active, ALSO settle EventKit's permission — it can see
        // the non-responders cxmail cannot. Asking now puts the one-time dialog at
        // app start, not in front of the user when they press Record. Strictly
        // best-effort: its answer never becomes cxmail's.
        if chosen === cxmail {
            let p = await macos.ensurePermission()
            lock.locked { macosPermission = p }
        }
        return result
    }

    public func getUpcomingEvents(windowMinutes: Int) async -> UpcomingEventsResult {
        let chosen = activeOrPick()
        let result = await chosen.getUpcomingEvents(windowMinutes: windowMinutes)
        guard chosen === cxmail, !result.events.isEmpty else { return result }
        let roster = await macosRoster("upcoming:\(windowMinutes)") { [macos] in
            await macos.getUpcomingEvents(windowMinutes: windowMinutes).events
        }
        if roster.isEmpty { return result }
        var out = result
        out.events = AttendeeMerge.enrichEvents(result.events, roster)
        return out
    }

    public func getCurrentEvent() async -> CurrentEventResult {
        let chosen = activeOrPick()
        let result = await chosen.getCurrentEvent()
        guard chosen === cxmail, let event = result.event else { return result }
        let roster = await macosRoster("current") { [macos] in
            await macos.getCurrentEvent().event.map { [$0] } ?? []
        }
        if roster.isEmpty { return result }
        var out = result
        out.event = AttendeeMerge.enrichEvent(event, roster)
        return out
    }

    /// EventKit events for `key`, from cache when fresh; `[]` whenever completion
    /// is unavailable (no permission, a helper failure) so callers degrade to the
    /// un-enriched roster, never to an error.
    func macosRoster(_ key: String, fetch: @Sendable () async -> [CalendarEvent]) async -> [CalendarEvent] {
        let (permitted, cached) = lock.locked { (macosPermission == .granted, rosterCache[key]) }
        guard permitted else { return [] }
        let nowMs = now()
        if let cached, nowMs - cached.atMs < ttlMs { return cached.events }
        let events = await fetch()
        lock.locked { rosterCache[key] = (events, nowMs) }
        return events
    }

    /// Which concrete source is active ("cxmail" | "macos" | nil) — diagnostics.
    public func getActiveLabel() -> String? {
        lock.lock(); defer { lock.unlock() }
        if active === cxmail { return "cxmail" }
        if active === macos { return "macos" }
        return nil
    }
}

/// `createCalendarSource` — port of `services/calendarSources/index.js`: cxmail
/// (primary) with EventKit as the automatic fallback, chosen live by the
/// `calendarSource` setting. Always returns a source; the suggester decides
/// whether to poll (`calendarSuggestionsEnabled`). The gmail stub is not ported.
public func createCalendarSource(store: SettingsAccess, helpers: CaptureHelpers,
                                 paths: AppPaths = .default) -> FallbackCalendarSource {
    let macos = MacOSCalendarSource(helpers: helpers)
    let cxmail = CxmailCalendarSource(dbPath: paths.cxmailDatabase,
                                      getMinConfidence: { store.get("cxmailCalendarMinConfidence") })
    return FallbackCalendarSource(cxmail: cxmail, macos: macos,
                                  getMode: { store.get("calendarSource").stringValue },
                                  onPick: { label, mode in cxlog.info("[calendar] source → \(label) (mode=\(mode))") })
}
