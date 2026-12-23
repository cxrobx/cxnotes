import Foundation

// Port of `services/signalWatcher.js` (gotcha #16, invariant #1).
//
// Public surface:
//   SignalWatcher(mode:requiredDeadMs:signalThreshold:onDead:now:)
//   .update(system:mic:)  .isDead()  .rearm(requiredDeadMs:)
//   SignalWatcher.defaultSignalThreshold / defaultRequiredDeadMs / defaultEscalationMs
//
// Answers the one question nothing in this app had ever asked: is the audio
// actually audio? Every earlier health check measured file GROWTH, and a
// zero-filled WAV grows at exactly the byte rate of speech. This measures the
// samples instead.
//
// Like `SilenceWatcher` it owns NO timers: it is driven by the LevelMonitor
// poll and measures elapsed time from an injectable clock.
//
// It is fed PEAKS, not levels: a level of 0 cannot distinguish a quiet room
// from a dead capture; `readPeak` returns the largest raw sample, where 0 means
// every sample was exactly zero and nil means unreadable. nil is never
// evidence of silence.
//
// Reaching a verdict: digital silence on the system track is legitimate on its
// own (nothing playing yet, call not connected). It only becomes evidence when
// the mic corroborates that something is happening, for `requiredDeadMs`. That
// corroboration is deliberately weak: a MacBook Pro's built-in mic measures a
// peak of 2084 in an EMPTY room, while real speech from a couple of feet ran
// 146-441, so any loudness gate is a guess about gain and distance. It reports
// early and the caller manages the cost (restart + an ambient warning that
// clears itself; only a verdict surviving a restart and a much longer second
// window interrupts anyone — `handleDeadSystemSignal` in the app shell).
//
// Evidence accrues more slowly than wall-clock: ~42% of polls find no new bytes
// and yield nil, so a 45 s window is nearer 75 s in practice.
//
// In system-only mode there is no mic to corroborate with, so this NEVER fires
// (covered after the fact by the processing-time scan). It never stops a
// recording.

public struct SignalDeadVerdict: Equatable, Sendable {
    public var track: String
    public var elapsedMs: Double
    public var reason: String
}

public final class SignalWatcher: @unchecked Sendable {
    /// Peak below which a track counts as having produced nothing. Not 0, so a
    /// stray least-significant bit cannot mark a broken capture healthy; at
    /// 16-bit, 4 is about -78 dBFS. The failures this catches measured exactly
    /// zero across every sample (0 non-zero samples in 32,042,880 frames).
    public static let defaultSignalThreshold = 4
    /// Evidence needed before the first, quiet verdict.
    public static let defaultRequiredDeadMs: Double = 45000
    /// Evidence needed before a verdict is worth interrupting someone over —
    /// used by the caller when re-arming after a restart.
    public static let defaultEscalationMs: Double = 300000

    public let mode: RecordingMode
    public private(set) var requiredDeadMs: Double
    public let signalThreshold: Int
    let onDead: (SignalDeadVerdict) -> Void
    let now: () -> Double

    private(set) var lastPollAt: Double?
    public private(set) var evidenceMs: Double = 0
    private(set) var fired = false
    public private(set) var systemHasSignal = false
    public private(set) var micHasSignal = false

    public init(mode: RecordingMode = .dual, requiredDeadMs: Double = SignalWatcher.defaultRequiredDeadMs,
                signalThreshold: Int = SignalWatcher.defaultSignalThreshold,
                onDead: @escaping (SignalDeadVerdict) -> Void = { _ in },
                now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.mode = mode
        self.requiredDeadMs = requiredDeadMs
        self.signalThreshold = signalThreshold
        self.onDead = onDead
        self.now = now
    }

    /// Feed one poll's peaks. nil = unreadable, ignored entirely.
    public func update(system: Int?, mic: Int?) {
        let t = now()
        // Measured rather than assumed: a stalled poll loop must not shorten the window.
        let sincePoll = lastPollAt == nil ? 0 : max(0, t - lastPollAt!)
        lastPollAt = t

        if hasSignal(system) { systemHasSignal = true }
        if hasSignal(mic) { micHasSignal = true }

        if fired { return }
        if mode != .dual { return }
        // Any signal on the system track clears the suspicion for this arming.
        if systemHasSignal { return }

        // Time counts only when BOTH hold: the system track was READABLE and
        // held nothing (unreadable proves nothing — invariant #10's trap), and
        // the mic had already proven signal. Accumulating rather than measuring
        // from a start point keeps both conditions honest.
        guard system != nil, micHasSignal else { return }

        evidenceMs += sincePoll
        if evidenceMs < requiredDeadMs { return }

        fired = true
        onDead(SignalDeadVerdict(track: "system", elapsedMs: evidenceMs,
                                 reason: "System capture has produced no audio since the recording began, while the microphone has."))
    }

    func hasSignal(_ peak: Int?) -> Bool {
        guard let peak else { return false }
        return peak > signalThreshold
    }

    public func isDead() -> Bool { fired }

    /// Re-arm after the system capture was restarted onto a new file. The clock
    /// and the system track's history go (judging the replacement on the dead
    /// one's silence would burn the restart budget in two polls); the mic's
    /// proven signal is KEPT — the mic was never restarted.
    public func rearm(requiredDeadMs: Double? = nil) {
        lastPollAt = nil
        evidenceMs = 0
        fired = false
        systemHasSignal = false
        if let requiredDeadMs { self.requiredDeadMs = requiredDeadMs }
    }
}

/// Recording mode: dual-track (system + mic) or system-only.
public enum RecordingMode: String, Sendable, Equatable {
    case dual
    case system
}
