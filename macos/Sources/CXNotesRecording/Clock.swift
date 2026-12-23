import Foundation

// The timer seam for the whole recording layer.
//
// The JS used setTimeout/setInterval/Date.now and injected them in tests. Here
// every component that waits takes a `RecordingClock`: production uses
// `DispatchClock` (a DispatchQueue), tests use `ManualClock`, which only moves
// when the test advances it — so restart/stop timing and the watchdog deadline
// are deterministic. The watchers themselves stay timer-free: they take a
// `now` closure only.
//
// Public surface:
//   protocol RecordingClock { now() -> Double (epoch ms); schedule(afterMs:_:) -> Cancellable }
//   DispatchClock(queue:)       production
//   ManualClock(startMs:)       tests: advance(byMs:) fires due work in order

public protocol Cancellable: AnyObject {
    func cancel()
}

public protocol RecordingClock: AnyObject, Sendable {
    /// Wall-clock time in epoch milliseconds (`Date.now()`).
    func now() -> Double
    /// Run `work` once after `ms`. Cancelling before it fires prevents it.
    @discardableResult
    func schedule(afterMs ms: Double, _ work: @escaping @Sendable () -> Void) -> Cancellable
}

extension RecordingClock {
    /// `setInterval`: repeat every `ms` until cancelled.
    public func repeating(everyMs ms: Double, _ work: @escaping @Sendable () -> Void) -> Cancellable {
        let token = RepeatingToken(clock: self, everyMs: ms, work: work)
        token.arm()
        return token
    }
}

final class RepeatingToken: Cancellable, @unchecked Sendable {
    let clock: RecordingClock
    let everyMs: Double
    let work: @Sendable () -> Void
    init(clock: RecordingClock, everyMs: Double, work: @escaping @Sendable () -> Void) {
        self.clock = clock; self.everyMs = everyMs; self.work = work
    }
    func arm() {
        set(clock.schedule(afterMs: everyMs) { [weak self] in
            guard let self, !self.isCancelled else { return }
            self.work()
            if !self.isCancelled { self.arm() }
        })
    }
    private let lock = NSLock()
    private var current: Cancellable?
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func set(_ c: Cancellable) {
        lock.lock()
        if cancelled { lock.unlock(); c.cancel(); return }
        current = c
        lock.unlock()
    }
    func cancel() {
        lock.lock(); cancelled = true; let c = current; current = nil; lock.unlock()
        c?.cancel()
    }
}

/// Production clock backed by a DispatchQueue.
public final class DispatchClock: RecordingClock, @unchecked Sendable {
    public static let shared = DispatchClock()
    let queue: DispatchQueue

    public init(queue: DispatchQueue = DispatchQueue(label: "cxnotes.recording.clock")) {
        self.queue = queue
    }

    public func now() -> Double { Date().timeIntervalSince1970 * 1000 }

    @discardableResult
    public func schedule(afterMs ms: Double, _ work: @escaping @Sendable () -> Void) -> Cancellable {
        let item = DispatchWorkItem(block: work)
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(max(0, ms).rounded())), execute: item)
        return DispatchCancellable(item)
    }
}

final class DispatchCancellable: Cancellable {
    let item: DispatchWorkItem
    init(_ item: DispatchWorkItem) { self.item = item }
    func cancel() { item.cancel() }
}

/// A test clock: time only moves when `advance` is called, and due work runs
/// synchronously, in deadline order, on the caller's thread.
public final class ManualClock: RecordingClock, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var current: Double
    private var seq = 0
    private var pending: [Entry] = []

    final class Entry: Cancellable {
        let due: Double
        let seq: Int
        let work: () -> Void
        var cancelled = false
        init(due: Double, seq: Int, work: @escaping () -> Void) { self.due = due; self.seq = seq; self.work = work }
        func cancel() { cancelled = true }
    }

    public init(startMs: Double = 1_700_000_000_000) { current = startMs }

    public func now() -> Double { lock.lock(); defer { lock.unlock() }; return current }

    @discardableResult
    public func schedule(afterMs ms: Double, _ work: @escaping @Sendable () -> Void) -> Cancellable {
        lock.lock(); defer { lock.unlock() }
        seq += 1
        let e = Entry(due: current + max(0, ms), seq: seq, work: work)
        pending.append(e)
        return e
    }

    /// Number of scheduled, uncancelled entries.
    public var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return pending.filter { !$0.cancelled }.count }

    public func advance(byMs ms: Double) {
        lock.lock()
        let target = current + ms
        lock.unlock()
        while true {
            lock.lock()
            pending.removeAll { $0.cancelled }
            let next = pending.filter { $0.due <= target }.min { ($0.due, $0.seq) < ($1.due, $1.seq) }
            if let next {
                pending.removeAll { $0 === next }
                current = max(current, next.due)
                lock.unlock()
                next.work()
            } else {
                current = target
                lock.unlock()
                return
            }
        }
    }
}
