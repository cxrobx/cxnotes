import Foundation
import CXNotesKit

/// Dismissal registry — port of `services/dismissalRegistry.js` (invariant #8).
///
/// The ONE banner-dismiss state, consulted by both the meeting detector and the
/// calendar suggester. With separate sets a user could dismiss the pre-meeting
/// banner and have the detector re-fire it the moment Zoom opened.
///
/// Two kinds of fingerprint:
///   - `app`      (`zoom-1717512345678`) — in memory only; PIDs/timestamps never repeat.
///   - `calendar` (`cal:<id>:<startISO>`) — persisted under
///     `calendarDismissedFingerprints` with an expiry, so a dismissal survives a
///     restart within the meeting's window.
///
/// Only `isDismissed` / `dismiss` are exposed; callers must never keep their
/// own dismissal sets.
public final class DismissalRegistry: @unchecked Sendable {
    public static let storeKey = "calendarDismissedFingerprints"

    public enum Kind: String, Sendable { case app, calendar }

    let store: SettingsAccess
    let now: @Sendable () -> Date
    private let lock = NSLock()
    private var appFingerprints = Set<String>()
    /// Insertion-ordered (fingerprint, expiryISO), like the JS Map.
    private var calendarFingerprints: [(fingerprint: String, expiry: String)] = []

    public init(store: SettingsAccess, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
        loadCalendarFingerprints()
    }

    private func loadCalendarFingerprints() {
        guard let raw = store.get(Self.storeKey).arrayValue else { return }
        let now = self.now()
        for entry in raw {
            guard entry.objectValue != nil, let fp = entry["fingerprint"].stringValue,
                  let expiry = entry["expiry"].stringValue, let d = JSDate.parse(expiry) else { continue }
            // Prune anything already expired at boot.
            if d <= now { continue }
            set(fp, expiry)
        }
        persist()
    }

    /// Caller holds no lock; mutates under it.
    private func set(_ fp: String, _ expiry: String) {
        lock.lock()
        if let i = calendarFingerprints.firstIndex(where: { $0.fingerprint == fp }) {
            calendarFingerprints[i].expiry = expiry
        } else {
            calendarFingerprints.append((fp, expiry))
        }
        lock.unlock()
    }

    private func persist() {
        lock.lock()
        let arr: [JSONValue] = calendarFingerprints.map { ["fingerprint": .string($0.fingerprint), "expiry": .string($0.expiry)] }
        lock.unlock()
        store.set(Self.storeKey, .array(arr))
    }

    /// Drop calendar entries past expiry. The suggester calls this every poll
    /// so disk state stays bounded.
    public func pruneExpired() {
        let now = self.now()
        lock.lock()
        let before = calendarFingerprints.count
        calendarFingerprints.removeAll { e in
            guard let d = JSDate.parse(e.expiry) else { return true }
            return d <= now
        }
        let mutated = calendarFingerprints.count != before
        lock.unlock()
        if mutated { persist() }
    }

    /// Calendar fingerprints respect expiry: one past it reads as not dismissed
    /// and is removed lazily.
    public func isDismissed(_ fingerprint: String?) -> Bool {
        guard let fingerprint, !fingerprint.isEmpty else { return false }
        lock.lock()
        if appFingerprints.contains(fingerprint) { lock.unlock(); return true }
        guard let i = calendarFingerprints.firstIndex(where: { $0.fingerprint == fingerprint }) else {
            lock.unlock(); return false
        }
        let expiry = calendarFingerprints[i].expiry
        if let d = JSDate.parse(expiry), d > now() { lock.unlock(); return true }
        calendarFingerprints.remove(at: i)
        lock.unlock()
        persist()
        return false
    }

    /// Calendar dismissals carry an expiry (typically the event's end); without
    /// one they default to 24 h out rather than being dropped. A missing kind is
    /// treated as `app` (the JS backward-compat shim).
    public func dismiss(_ fingerprint: String?, kind: Kind? = nil, expiry: String? = nil) {
        guard let fingerprint, !fingerprint.isEmpty else { return }
        if kind == .calendar {
            let safe = (expiry?.isEmpty == false) ? expiry! : JSDate.isoString(now().addingTimeInterval(24 * 3600))
            set(fingerprint, safe)
            persist()
            return
        }
        lock.lock(); appFingerprints.insert(fingerprint); lock.unlock()
    }
}
