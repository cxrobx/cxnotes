import Foundation
import CXNotesKit

/// A detected call, as handed to the banner.
public struct MeetingDetection: Equatable, Sendable {
    public let app: String
    public let displayName: String
    /// The calendar occurrence fingerprint when the enricher matched, else `appFingerprint`.
    public let fingerprint: String
    public let appFingerprint: String
    public let calendarEvent: CalendarEvent?
}

/// Meeting detector — port of `services/meetingDetector.js`.
///
/// Polls every 10 s for an active Zoom / FaceTime / browser meeting using
/// privacy-preserving signals only:
///   - `pgrep -x CptHost` (Zoom spawns that helper only during a meeting)
///   - `pmset -g assertions` lines naming the app AND an audio/mic assertion
/// No AppleScript, no URL reads, no window/tab enumeration, no TCC consent.
///
/// Hysteresis: an app counts as ended only after `missThreshold` consecutive
/// misses, so a transient probe failure can't re-trigger the banner mid-meeting.
///
/// Calendar enrichment: when the enricher (bounded at 500 ms) returns the
/// in-progress event, its `occurrenceFingerprint` becomes the canonical id —
/// so dismissing the pre-meeting banner also suppresses this one (invariant #8).
///
/// Probes are injectable (`runPmset`, `detectZoom`, …) so tests drive `poll()`
/// directly; production resolves `/usr/bin/pmset` and `/usr/bin/pgrep` by
/// absolute path (invariant #20).
public final class MeetingDetector: @unchecked Sendable {
    public static let pollInterval: TimeInterval = 10
    public static let missThreshold = 3
    public static let enricherTimeout: TimeInterval = 0.5
    /// Browser processes whose mic assertion means a browser call. `zen` is
    /// the Firefox-based Zen browser (its process is `zen`, so `firefox` never
    /// matched it); word-bounded so it cannot match inside another name.
    public static let browserProcessPattern = #"Google Chrome Helper|Safari|firefox|\bzen\b|Arc Helper|Brave Browser Helper"#

    public typealias Enricher = @Sendable () async -> CalendarEvent?
    public typealias Probe = @Sendable (_ assertions: String) async -> Bool

    let registry: DismissalChecking?
    let enricher: Enricher?
    let scheduler: RepeatingScheduler
    let nowMs: @Sendable () -> Double

    /// `pmset -g assertions` stdout; "" on failure.
    public var runPmset: @Sendable () async -> String
    public var detectZoom: Probe
    public var detectFaceTime: Probe
    public var detectMeet: Probe

    private let lock = NSLock()
    private var _running = false
    /// Bumped by start() and stop(); a poll that awaited re-checks it, so a
    /// detection in flight when the detector is paused (a recording started)
    /// cannot raise a banner afterwards.
    private var generation = 0
    /// One poll at a time PER RUN: a slow `pmset` must not let a second poll
    /// see the same app as new and fire a duplicate banner. Holds the
    /// generation of the poll in flight, so a previous run's poll still out
    /// across stop/start never drops the new run's immediate poll (third
    /// review, item 12) — the stale one discards its own result anyway.
    private var pollingGeneration: Int?
    private var timer: Cancellable?
    private var callback: (@Sendable (MeetingDetection) -> Void)?
    private struct ActiveApp { var firstDetectedAt: Double; var consecutiveMisses: Int; var fingerprint: String; var appFingerprint: String; var displayName: String }
    private var activeApps: [String: ActiveApp] = [:]
    private var activeOrder: [String] = []

    public init(dismissalRegistry: DismissalChecking? = nil, enricher: Enricher? = nil,
                scheduler: RepeatingScheduler = DispatchRepeatingScheduler(),
                nowMs: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 },
                runPmset: (@Sendable () async -> String)? = nil,
                pgrepCptHost: (@Sendable () async -> Bool)? = nil) {
        self.registry = dismissalRegistry
        self.enricher = enricher
        self.scheduler = scheduler
        self.nowMs = nowMs
        self.runPmset = runPmset ?? {
            guard let r = try? await ProcessRunner.run("/usr/bin/pmset", ["-g", "assertions"], timeout: 5),
                  r.exitCode == 0 else { return "" }
            return r.stdout
        }
        let pgrep: @Sendable () async -> Bool = pgrepCptHost ?? {
            // pgrep exits non-zero when nothing matches — expected, not an error.
            guard let r = try? await ProcessRunner.run("/usr/bin/pgrep", ["-x", "CptHost"], timeout: 5) else { return false }
            return r.exitCode == 0 && !r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // Zoom: CptHost exists only during a meeting; fall back to a zoom.us mic assertion.
        self.detectZoom = { assertions in
            if await pgrep() { return true }
            return MeetingDetector.assertionMatches(assertions, process: JSRegex(#"zoom\.us"#, .caseInsensitive))
        }
        // FaceTime can run without a call (contact list), so require the assertion.
        self.detectFaceTime = { assertions in
            MeetingDetector.assertionMatches(assertions, process: JSRegex("FaceTime"))
        }
        // Browser meetings: a browser helper holding a mic assertion. Fires for any
        // browser call (Meet, Whereby, Discord web…), which is fine — the banner is
        // generic. A stale invite tab or pre-join lobby holds no mic assertion.
        self.detectMeet = { assertions in
            MeetingDetector.assertionMatches(
                assertions, process: JSRegex(Self.browserProcessPattern, .caseInsensitive))
        }
    }

    var running: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _running }
        set { lock.lock(); _running = newValue; lock.unlock() }
    }

    public var isRunning: Bool { running }

    @discardableResult
    public func start() -> Task<Void, Never> {
        lock.lock()
        if _running { lock.unlock(); return Task {} }
        _running = true
        generation += 1
        let gen = generation
        timer?.cancel()
        timer = scheduler.scheduleRepeating(every: Self.pollInterval) { [weak self] in
            guard let self else { return }
            Task { await self.poll(gen) }
        }
        lock.unlock()
        // Fire once immediately so the first meeting isn't delayed by the interval.
        return Task { await self.poll(gen) }
    }

    func isCurrent(_ gen: Int) -> Bool { lock.locked { _running && generation == gen } }

    public func stop() {
        lock.lock()
        _running = false
        generation += 1
        timer?.cancel(); timer = nil
        // A resume must not replay stale detections.
        activeApps.removeAll(); activeOrder.removeAll()
        lock.unlock()
    }

    public func onMeetingDetected(_ cb: @escaping @Sendable (MeetingDetection) -> Void) {
        lock.lock(); callback = cb; lock.unlock()
    }

    func tryEnrich() async -> CalendarEvent? {
        guard let enricher else { return nil }
        return await raceWithTimeout(seconds: Self.enricherTimeout) { await enricher() } ?? nil
    }

    /// A poll for the current run (tests).
    func poll() async { await poll(lock.locked { generation }) }

    func poll(_ gen: Int) async {
        let claimed: Bool = lock.locked {
            guard _running, generation == gen, pollingGeneration != gen else { return false }
            pollingGeneration = gen
            return true
        }
        guard claimed else { return }
        defer { lock.locked { if pollingGeneration == gen { pollingGeneration = nil } } }

        // One pmset call per poll, shared across every detector.
        let assertions = await runPmset()
        async let z = detectZoom(assertions)
        async let f = detectFaceTime(assertions)
        async let m = detectMeet(assertions)
        let (zoom, facetime, meet) = await (z, f, m)

        var current: [(app: String, displayName: String)] = []
        if zoom { current.append(("zoom", "Zoom")) }
        if facetime { current.append(("facetime", "FaceTime")) }
        if meet { current.append(("meet", "Google Meet")) }

        for (app, displayName) in current {
            guard isCurrent(gen) else { return }
            let known: Bool = lock.locked {
                guard activeApps[app] != nil else { return false }
                activeApps[app]!.consecutiveMisses = 0
                return true
            }
            if known { continue }

            let firstDetectedAt = nowMs()
            let appFingerprint = "\(app)-\(jsNumberString(firstDetectedAt.rounded(.down)))"
            // A calendar match makes ITS fingerprint canonical everywhere,
            // including the dismissal check (invariant #8).
            let calendarEvent = await tryEnrich()
            let fingerprint = calendarEvent?.occurrenceFingerprint ?? appFingerprint

            let claim = lock.locked { () -> (live: Bool, cb: (@Sendable (MeetingDetection) -> Void)?) in
                // Stopped while the enricher ran: record nothing, fire nothing.
                guard _running, generation == gen else { return (false, nil) }
                activeApps[app] = ActiveApp(firstDetectedAt: firstDetectedAt, consecutiveMisses: 0, fingerprint: fingerprint,
                                            appFingerprint: appFingerprint, displayName: displayName)
                activeOrder.append(app)
                return (true, callback)
            }

            guard claim.live else { return }
            if registry?.isDismissed(fingerprint) == true { continue }
            claim.cb?(MeetingDetection(app: app, displayName: displayName, fingerprint: fingerprint,
                                 appFingerprint: appFingerprint, calendarEvent: calendarEvent))
        }

        // Hysteresis: only drop after missThreshold consecutive misses.
        let seen = Set(current.map(\.app))
        lock.locked {
            guard _running, generation == gen else { return }
            for app in activeOrder where !seen.contains(app) {
                guard activeApps[app] != nil else { continue }
                activeApps[app]!.consecutiveMisses += 1
                if activeApps[app]!.consecutiveMisses >= Self.missThreshold { activeApps.removeValue(forKey: app) }
            }
            activeOrder.removeAll { activeApps[$0] == nil }
        }
    }

    /// Does any single `pmset -g assertions` line name the process AND an active
    /// audio/mic assertion?
    static func assertionMatches(_ assertions: String, process: JSRegex) -> Bool {
        if assertions.isEmpty { return false }
        let audio = JSRegex("(audio-capture|microphone|AudioIn)", .caseInsensitive)
        return assertions.components(separatedBy: "\n").contains { process.test($0) && audio.test($0) }
    }

    /// Test hook: is an app currently tracked as active?
    func isTracking(_ app: String) -> Bool { lock.lock(); defer { lock.unlock() }; return activeApps[app] != nil }
}
