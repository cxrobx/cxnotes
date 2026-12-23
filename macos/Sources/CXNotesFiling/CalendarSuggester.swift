import Foundation
import CXNotesKit

/// What the suggester / detector consult for dismissals (invariant #8). The
/// `DismissalRegistry` is the only production conformer; tests may stub it.
public protocol DismissalChecking: AnyObject, Sendable {
    func pruneExpired()
    func isDismissed(_ fingerprint: String?) -> Bool
}

extension DismissalRegistry: DismissalChecking {}

/// A pre-meeting banner request.
public struct CalendarSuggestion: Equatable, Sendable {
    public let source: String
    public let fingerprint: String
    public let event: CalendarEvent
}

/// Calendar suggester — port of `services/calendarSuggester.js`.
///
/// Polls the source every 60 s and fires a suggestion when an upcoming event
/// enters the lead-time window; caches the in-progress event for the detector's
/// enricher; and derives the tray's "Upcoming on your calendar" list (12 h
/// horizon, ≤ 5, soonest first) from the SAME poll, so the menu costs no extra
/// queries.
///
/// Permission is settled before the loop starts. Denied or not-determined
/// self-disables instead of looping the helper against a state only System
/// Settings can fix (invariant #7). Dismissals are owned by the registry
/// (invariant #8) — this keeps only an in-session "already fired" set.
public final class CalendarSuggester: @unchecked Sendable {
    public static let pollInterval: TimeInterval = 60
    public static let onDemandRefreshTimeout: TimeInterval = 0.5
    /// The cache is good for one poll cycle.
    public static let currentCacheFreshMs: Double = 60_000
    /// Tray-menu horizon (12 h) and cap.
    public static let menuWindowMinutes = 720
    public static let menuMax = 5

    let store: SettingsAccess
    public let source: CalendarSource
    let registry: DismissalChecking
    let now: @Sendable () -> Date
    let scheduler: RepeatingScheduler

    private let lock = NSLock()
    private var onSuggestionCb: (@Sendable (CalendarSuggestion) -> Void)?
    private var onUpcomingCb: (@Sendable ([CalendarEvent]) -> Void)?
    private var _running = false
    /// Bumped by every start() and stop(). Work that awaited (the permission
    /// gate, a poll's source queries) re-checks it afterwards, so a stop — or a
    /// stop followed by a fresh start — while it was suspended cannot leak a
    /// second timer or repopulate state after stop() cleared it.
    private var generation = 0
    private var timer: Cancellable?
    private var cachedUpcoming: [CalendarEvent] = []
    private var firedFingerprints = Set<String>()
    private var cachedCurrent: (event: CalendarEvent?, computedAt: Date?) = (nil, nil)
    private var permissionState: CalendarPermission = .notDetermined

    public init(store: SettingsAccess, source: CalendarSource, dismissalRegistry: DismissalChecking,
                onSuggestion: (@Sendable (CalendarSuggestion) -> Void)? = nil,
                onUpcoming: (@Sendable ([CalendarEvent]) -> Void)? = nil,
                now: @escaping @Sendable () -> Date = { Date() },
                scheduler: RepeatingScheduler = DispatchRepeatingScheduler()) {
        self.store = store
        self.source = source
        self.registry = dismissalRegistry
        self.onSuggestionCb = onSuggestion
        self.onUpcomingCb = onUpcoming
        self.now = now
        self.scheduler = scheduler
    }

    var running: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _running }
        set { lock.lock(); _running = newValue; lock.unlock() }
    }

    public var isRunning: Bool { running }

    /// Idempotent. The returned task finishes once the permission gate and the
    /// first poll have run (tests await it; the app can ignore it).
    @discardableResult
    public func start() -> Task<Void, Never> {
        lock.lock()
        if _running { lock.unlock(); return Task {} }
        _running = true
        generation += 1
        let gen = generation
        lock.unlock()
        return Task { await self.startAsync(gen) }
    }

    func isCurrent(_ gen: Int) -> Bool { lock.locked { _running && generation == gen } }

    func startAsync(_ gen: Int) async {
        // On EventKit this fires the TCC prompt the first time.
        let state = await source.ensurePermission()
        let proceed: Bool = lock.locked {
            // stop() (and perhaps a fresh start()) happened while we awaited.
            guard _running, generation == gen else { return false }
            permissionState = state
            if state != .granted { _running = false; return false }
            return true
        }
        if !proceed { return }
        let t = scheduler.scheduleRepeating(every: Self.pollInterval) { [weak self] in
            guard let self else { return }
            Task { await self.poll(gen) }
        }
        let kept: Bool = lock.locked {
            guard _running, generation == gen else { return false }
            timer?.cancel()
            timer = t
            return true
        }
        if !kept { t.cancel(); return }
        // Fire once immediately so the first suggestion isn't delayed by 60 s.
        await poll(gen)
    }

    public func stop() {
        lock.lock()
        _running = false
        generation += 1
        timer?.cancel(); timer = nil
        firedFingerprints.removeAll()
        cachedCurrent = (nil, nil)
        cachedUpcoming = []
        lock.unlock()
    }

    public func onSuggestion(_ cb: @escaping @Sendable (CalendarSuggestion) -> Void) {
        lock.lock(); onSuggestionCb = cb; lock.unlock()
    }

    public func onUpcoming(_ cb: @escaping @Sendable ([CalendarEvent]) -> Void) {
        lock.lock(); onUpcomingCb = cb; lock.unlock()
    }

    /// The tray-menu list from the last poll (a copy; value semantics).
    public func getUpcomingMeetings() -> [CalendarEvent] {
        lock.lock(); defer { lock.unlock() }; return cachedUpcoming
    }

    /// Exposed so `calendar:requestPermission` goes through the same source
    /// instance the suggester polls (the grant is keyed to one signature).
    public func getSource() -> CalendarSource { source }

    public func getPermissionState() -> CalendarPermission {
        lock.lock(); defer { lock.unlock() }; return permissionState
    }

    /// Cache-first read for the detector enricher: the in-progress event if we
    /// polled recently AND its window still contains now.
    public func getCurrentMeetingEventSync() -> CalendarEvent? {
        lock.lock(); let cached = cachedCurrent; lock.unlock()
        guard let event = cached.event, let at = cached.computedAt else { return nil }
        let now = self.now()
        if nowMs(now) - nowMs(at) > Self.currentCacheFreshMs { return nil }
        guard let start = event.startDate, let end = event.endDate else { return nil }
        if now < start || now >= end { return nil }
        return event
    }

    /// Bounded on-demand `current` query, so a slow helper never blocks banner
    /// creation. Nil on timeout or error.
    ///
    /// Scoped to the run it started in: one that outlives `stop()` must not
    /// refill the cache stop() just cleared (third review, item 12).
    public func refreshCurrentEvent() async -> CalendarEvent? {
        let gen: Int? = lock.locked { _running ? generation : nil }
        guard let gen else { return nil }
        let src = source
        let result = await raceWithTimeout(seconds: Self.onDemandRefreshTimeout) { await src.getCurrentEvent() }
        guard let result, result.error == nil, let event = result.event else { return nil }
        let current: Bool = lock.locked {
            guard _running, generation == gen else { return false }
            cachedCurrent = (event, now())
            return true
        }
        return current ? event : nil
    }

    func passesFilters(_ event: CalendarEvent) -> Bool {
        // The predicate lives in MeetingFilter so the MCP's `preparable` flag and
        // this suggester can never drift.
        MeetingFilter.passes(event, denylist: store.get("calendarDenylist").stringArray)
    }

    /// A poll for the current run (tests and the immediate first poll).
    func poll() async { await poll(lock.locked { generation }) }

    func poll(_ gen: Int) async {
        guard isCurrent(gen) else { return }

        // Pull the wider of "a little more than the lead time" and the 12 h menu
        // horizon: one poll feeds banner and menu. The fire loop re-gates on the
        // lead time, so widening cannot change WHICH meetings fire.
        let lead = jsNumber(store.get("calendarLeadTimeMinutes"))
        let safeLead = lead.isFinite && lead >= 0 && lead <= 120 ? lead : 2
        let windowMinutes = Int(max(safeLead + 1, Double(Self.menuWindowMinutes)).rounded(.up))

        registry.pruneExpired()

        async let upcomingTask = source.getUpcomingEvents(windowMinutes: windowMinutes)
        async let currentTask = source.getCurrentEvent()
        let (upcoming, current) = await (upcomingTask, currentTask)
        // stop() while the queries ran: drop the result rather than fire a
        // banner or refill the menu cache stop() just cleared.
        guard isCurrent(gen) else { return }

        lock.locked {
            switch upcoming.error {
            case "permission-denied": permissionState = .denied
            case "not-determined": permissionState = .notDetermined
            default: permissionState = .granted
            }
            if current.error == nil { cachedCurrent = (current.event, now()) }
        }

        if upcoming.error != nil { return }

        let now = self.now()
        let leadMs = safeLead * 60 * 1000

        for event in upcoming.events {
            guard let fp = event.occurrenceFingerprint, !fp.isEmpty else { continue }
            if lock.locked({ firedFingerprints.contains(fp) }) { continue }
            if registry.isDismissed(fp) { continue }
            if !passesFilters(event) { continue }
            guard let start = event.startDate else { continue }
            // Fire inside the lead window (or already overlapping the start)…
            if nowMs(start) - nowMs(now) > leadMs { continue }
            // …but never for a meeting that already ended.
            if let end = event.endDate, end <= now { continue }

            let cb = lock.locked { () -> (@Sendable (CalendarSuggestion) -> Void)? in
                guard _running, generation == gen else { return nil }
                firedFingerprints.insert(fp); return onSuggestionCb
            }
            cb?(CalendarSuggestion(source: "calendar", fingerprint: fp, event: event))
        }

        let horizon = nowMs(now) + Double(Self.menuWindowMinutes) * 60 * 1000
        let menu = Array(upcoming.events.filter { passesFilters($0) }.filter { ev in
            guard let start = ev.startDate else { return false }
            if nowMs(start) > horizon { return false }
            if let end = ev.endDate, end <= now { return false }
            return true
        }.prefix(Self.menuMax))

        let ucb = lock.locked { () -> (@Sendable ([CalendarEvent]) -> Void)? in
            guard _running, generation == gen else { return nil }
            cachedUpcoming = menu; return onUpcomingCb
        }
        ucb?(menu)
    }
}
