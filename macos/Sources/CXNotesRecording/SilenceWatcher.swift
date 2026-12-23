import Foundation

// Port of `services/silenceWatcher.js` (invariant #10).
//
// Public surface:
//   TrackHealth (.live / .unknown / .ended), TrackGrowth
//   classifyTrackGrowth(_:size:now:stallMs:) -> TrackGrowth
//   computeTrackHealth(tracks:trackGrowth:now:stallMs:readSize:) -> [String: TrackHealth]
//   SilenceWatcher(requiredSilenceMs:mode:thresholdLevel:onTrigger:onResume:now:)
//     .update(levels:trackHealth:)  .reset()  .state
//
// A small, timer-free state machine that tracks a continuous silence streak
// across the per-poll levels from `LevelMonitor`. When silence has persisted
// for `requiredSilenceMs` it fires `onTrigger` once (the caller shows the
// "still recording?" prompt and owns the grace timer). If audio resumes while
// the prompt is up it fires `onResume` so the caller can cancel the auto-stop.
//
// Per-track health: `readLevel` returns 0 on a missing, empty or unreadable
// file — indistinguishable from genuine silence. So the caller classifies each
// track's growth per poll:
//   - live    — the file grew this poll, or within the last `flushGapMs`.
//               Counts toward the silence test. The allowance matters: sox
//               writes the mic in 8192-byte blocks (256 ms) and the poll is
//               150 ms, so about two polls in five see no growth in a healthy
//               track. Calling those `unknown` restarted the streak several
//               times a second and the prompt could never fire (a 27-hour
//               recording, 2026-12-23).
//   - unknown — not grown for longer than that, but less than `stallMs`; the whole
//               poll is treated as unknown so a momentary stall cannot
//               masquerade as a finished meeting.
//   - ended   — not grown for >= `stallMs` (the capture is dead). Excluded
//               from the silence test rather than allowed to mute it.
// Silence is judged over the LIVE tracks only (the 2h39m-for-a-25-min-meeting
// incident, session 2026-05-29_20-03-47). All-ended counts as silence. This
// only ever routes through the prompt + grace timer; it NEVER silently stops.
//
// Known limitation (gotcha #5): an SCK zero-fill still GROWS (live) but reads
// as silence; in dual mode that only reaches the trigger if the mic is also
// silent, and even then we prompt rather than stop. Never change this to a
// silent auto-stop.
//
// Threshold: `thresholdLevel` is the 0…1 normalised level (0 ≈ -60 dB). The
// default ~0.12 (≈ -53 dB) sits above room hiss but well below speech.

public enum TrackHealth: String, Sendable, Equatable {
    case live, unknown, ended
}

public struct TrackGrowth: Equatable, Sendable {
    public var status: TrackHealth
    public var lastSize: Int64
    public var lastGrowthAt: Double
    public init(status: TrackHealth, lastSize: Int64, lastGrowthAt: Double) {
        self.status = status; self.lastSize = lastSize; self.lastGrowthAt = lastGrowthAt
    }
}

public enum SilenceDefaults {
    public static let thresholdLevel = 0.12
    public static let stallTimeoutMs: Double = 120000
    /// The longest a healthy track goes between writes, with room for a busy Mac.
    public static let flushGapMs: Double = 3000
    public static let wavHeaderBytes: Int64 = 44
}

/// Classify one track's growth between polls. Pure: takes the size as a number
/// (nil = unreadable), never a path. Persist the result as the next `prev`.
public func classifyTrackGrowth(_ prev: TrackGrowth?, size: Int64?, now: Double, stallMs: Double,
                                flushGapMs: Double = SilenceDefaults.flushGapMs) -> TrackGrowth {
    let header = SilenceDefaults.wavHeaderBytes
    // First sight: seed the growth clock. Never 'ended' on the first poll.
    guard let prev else {
        return TrackGrowth(status: (size ?? 0) > header ? .live : .unknown, lastSize: size ?? 0, lastGrowthAt: now)
    }
    // Grew this poll → live; reset the growth clock.
    if let size, size > prev.lastSize, size > header {
        return TrackGrowth(status: .live, lastSize: size, lastGrowthAt: now)
    }
    // No growth (including unreadable or a shrink): keep the prior size/clock.
    let still = now - prev.lastGrowthAt
    // Between two writes of a healthy track. Only an unchanged size qualifies:
    // an unreadable or shrunken file is never a flush gap.
    let betweenWrites = prev.status == .live && size == prev.lastSize && still < min(flushGapMs, stallMs)
    let status: TrackHealth = still >= stallMs ? .ended : betweenWrites ? .live : .unknown
    return TrackGrowth(status: status, lastSize: prev.lastSize, lastGrowthAt: prev.lastGrowthAt)
}

/// One poll's per-track health map, for `SilenceWatcher.update`. The exact
/// per-poll body the app shell runs (`startLevelMonitor()`), kept here and
/// shared so production and tests cannot drift. Mutates `trackGrowth`.
public func computeTrackHealth(tracks: [String: String], trackGrowth: inout [String: TrackGrowth], now: Double,
                               stallMs: Double, flushGapMs: Double = SilenceDefaults.flushGapMs,
                               readSize: (String) -> Int64?) -> [String: TrackHealth] {
    var health: [String: TrackHealth] = [:]
    for (name, path) in tracks {
        let state = classifyTrackGrowth(trackGrowth[name], size: readSize(path), now: now, stallMs: stallMs,
                                        flushGapMs: flushGapMs)
        trackGrowth[name] = state
        health[name] = state.status
    }
    return health
}

public final class SilenceWatcher: @unchecked Sendable {
    public enum State: String, Sendable { case active, prompted }

    public let requiredSilenceMs: Double
    public let mode: RecordingMode
    public let thresholdLevel: Double
    /// Sound this soon after the prompt is the prompt's own chime, not a voice.
    public let resumeGuardMs: Double
    let onTrigger: () -> Void
    let onResume: () -> Void
    let now: () -> Double

    /// active — counting toward (or idle below) the threshold.
    /// prompted — onTrigger fired, prompt up, grace timer running.
    public private(set) var state: State = .active
    private(set) var streakStart: Double?
    private var promptedAt: Double = 0

    public init(requiredSilenceMs: Double, mode: RecordingMode = .dual,
                thresholdLevel: Double = SilenceDefaults.thresholdLevel, resumeGuardMs: Double = 0,
                onTrigger: @escaping () -> Void = {}, onResume: @escaping () -> Void = {},
                now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.requiredSilenceMs = requiredSilenceMs
        self.mode = mode
        self.thresholdLevel = thresholdLevel
        self.resumeGuardMs = resumeGuardMs
        self.onTrigger = onTrigger
        self.onResume = onResume
        self.now = now
    }

    /// Feed one poll. A missing status for a relevant track is 'unknown' (the
    /// only safe default), so a bare `update(levels:)` never triggers.
    public func update(levels: [String: Double], trackHealth: [String: TrackHealth]? = nil) {
        let t = now()
        let relevant = mode == .dual ? ["system", "mic"] : ["system"]
        let statuses = relevant.map { trackHealth?[$0] ?? .unknown }

        // Step 1: any relevant track unknown → pause accumulation, never
        // trigger, and don't touch 'prompted' (a stalled read isn't resumed audio).
        if statuses.contains(where: { $0 == .unknown }) {
            if state == .active { streakStart = nil }
            return
        }

        // Step 2: judge over live tracks only; all-ended = fully dead = silence.
        let live = zip(relevant, statuses).filter { $0.1 == .live }.map(\.0)
        let silent = live.isEmpty ? true : live.allSatisfy { (levels[$0] ?? 0) < thresholdLevel }

        if state == .prompted {
            if !silent && t - promptedAt >= resumeGuardMs {
                onResume()
                reset()
            }
            return
        }
        if !silent { streakStart = nil; return }
        guard let start = streakStart else { streakStart = t; return }
        if t - start >= requiredSilenceMs {
            state = .prompted
            promptedAt = t
            onTrigger()
        }
    }

    /// Re-arm for the next silent window.
    public func reset() {
        state = .active
        streakStart = nil
    }
}
