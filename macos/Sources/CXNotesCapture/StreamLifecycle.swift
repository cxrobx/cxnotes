import Foundation

/// The start/stop handshake for an in-process capture stream, under one lock.
///
/// As separate processes, the helpers never needed this: a SIGTERM that landed
/// while `startCapture` was in flight simply killed the process, and with it
/// the stream. In-process, `start()` awaits ScreenCaptureKit and then
/// PUBLISHES the stream, while `stop()` can arrive from another queue at any
/// point. Checking "was a stop requested?" and publishing as two steps left a
/// window: a stop landing between them saw no stream, returned, and the stream
/// ran on — still writing `system.wav` after the recorder had stopped
/// (second review, item 3). Here the check and the publication are one
/// critical section, and `stop()` can wait for a start still in flight.
///
/// Generic over the stream type so the handshake is testable without
/// ScreenCaptureKit.
final class StreamLifecycle<Stream: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: Stream?
    private var running = false
    private var stopRequested = false
    private var starting = false

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    var wasStopRequested: Bool { lock.lock(); defer { lock.unlock() }; return stopRequested }
    var currentStream: Stream? { lock.lock(); defer { lock.unlock() }; return stream }

    /// Claim the start. False if one is already running or starting, or a stop
    /// has already been requested.
    func beginStart() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !running, !starting, !stopRequested else { return false }
        starting = true
        return true
    }

    /// Publish a started stream — unless a stop arrived meanwhile, in which
    /// case the caller owns the stream and must stop it. One critical section
    /// with `requestStop()`, so the two can never interleave.
    ///
    /// A rejected publication leaves the start IN FLIGHT: the starter still
    /// has to stop and finalise its stream, and `stop()` waits on
    /// `waitForStartToSettle()` precisely so it never returns while that
    /// teardown is pending (third review, item 8). The starter ends it with
    /// `abortStart()` once its own teardown is done.
    func publish(_ s: Stream) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopRequested else { return false }
        starting = false
        stream = s
        running = true
        return true
    }

    /// The start is over without a published stream: it failed before
    /// publishing, or its publication was rejected and the starter has
    /// finished tearing its stream down.
    func abortStart() {
        lock.lock(); starting = false; lock.unlock()
    }

    /// The published stream went away by itself (slides: the source was lost)
    /// — unless it has already been replaced or taken by a stop.
    func detach(_ s: Stream) {
        lock.lock(); defer { lock.unlock() }
        guard stream === s else { return }
        stream = nil
        running = false
    }

    /// Request a stop and take the published stream (nil when there is none).
    /// Idempotent: a second call takes nothing.
    func requestStop() -> Stream? {
        lock.lock(); defer { lock.unlock() }
        stopRequested = true
        running = false
        let s = stream
        stream = nil
        return s
    }

    /// The stream died on its own: it is no longer running, but no stop was
    /// requested.
    func markDead() -> Stream? {
        lock.lock(); defer { lock.unlock() }
        running = false
        let s = stream
        stream = nil
        return s
    }

    /// Replace the published stream (slides re-attach to a new window).
    /// False, and nothing changes, when a stop was requested.
    func replace(_ s: Stream?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopRequested else { return false }
        stream = s
        running = s != nil
        return true
    }

    /// Wait until no start is in flight (a stop that arrived mid-start lets the
    /// start finish its own teardown before reporting the capture stopped).
    ///
    /// Bounded — a stop must never hang on ScreenCaptureKit — but it REPORTS
    /// the timeout: false means the rejected start's teardown is still
    /// pending, and the caller must not present that as a clean stop (fourth
    /// review, item 5).
    @discardableResult
    func waitForStartToSettle(timeout: TimeInterval = 15) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let busy: Bool = { lock.lock(); defer { lock.unlock() }; return starting }()
            if !busy { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
