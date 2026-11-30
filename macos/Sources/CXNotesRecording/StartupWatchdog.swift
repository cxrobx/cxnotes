import Foundation
import CXNotesKit

// Port of `services/startupWatchdog.js` — the startup watchdog for a
// dual-track recording (gotcha #26).
//
// 2026-11-20: pressing Record froze the whole Mac. coreaudiod stopped answering
// the instant the ScreenCaptureKit helper and sox started; neither ever wrote a
// byte, WindowServer stalled 53 s later, and the only way out was the power
// button. Nothing in CXNotes noticed, and nothing was left on disk to say what
// had hung.
//
// Three pieces, each independent of the others:
//
//  - `StartupTrace` — a breadcrumb file in the session dir, fsync'd per step,
//    so a force-off still leaves the last step that completed.
//  - `watchAudioStartup` — gives the two tracks a deadline to come up. A track
//    is "up" when its capture has opened its device: SCK prints its Capturing
//    line, sox has created its output file. Both block inside coreaudiod when
//    it hangs, so neither being up by the deadline is the hang signature.
//  - `collectHangEvidence` — samples our own processes (no root needed; it
//    shows the exact Core Audio call each is blocked in) and records
//    coreaudiod's and replayd's thread counts and state. Every command has its
//    own timeout and runs asynchronously, so collecting evidence can never add
//    to a hang.
//
// Native-port note: the SCK capture now runs IN-PROCESS, so its "helper pid"
// is the app's own pid — `sample` of it still names the blocked Core Audio call.
//
// Public surface (enum StartupWatchdog):
//   audioStartupTimeoutMs, traceFile, evidenceDir
//   StartupTrace(sessionDir:now:).mark(_:)
//   audioStartupVerdict(systemUp:micUp:elapsedMs:timeoutMs:) -> .wait/.up/.hung
//   watchAudioStartup(isSystemUp:isMicUp:isRecording:onUp:onHang:timeoutMs:pollMs:clock:) -> Cancellable
//   collectHangEvidence(sessionDir:helperPids:run:timeoutMs:) async -> HangEvidence
//   audioHangMessage(_:) -> (message, detail)

public final class StartupTrace: @unchecked Sendable {
    public let file: String
    let now: () -> Date
    private let lock = NSLock()

    public init(sessionDir: String, now: @escaping () -> Date = Date.init) {
        file = join(sessionDir, StartupWatchdog.traceFile)
        self.now = now
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Append one fsync'd line. Never throws: a trace that cannot be written
    /// must not take the recording with it.
    public func mark(_ step: String) {
        lock.lock(); defer { lock.unlock() }
        let fd = open(file, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else {
            cxlog.warn("[startup-trace] could not write \"\(step)\": \(String(cString: strerror(errno)))")
            return
        }
        defer { close(fd) }
        let line = Data("\(Self.iso.string(from: now())) \(step)\n".utf8)
        _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        fsync(fd)
    }
}

public struct StartupUpInfo: Equatable, Sendable {
    public var systemUp: Bool
    public var micUp: Bool
    public var waitedMs: Double
}

public struct CommandResult: Sendable {
    public var ok: Bool
    public var error: String?
    public var stdout: String
    public var stderr: String
    public init(ok: Bool, error: String?, stdout: String, stderr: String) {
        self.ok = ok; self.error = error; self.stdout = stdout; self.stderr = stderr
    }
}

/// What `collectHangEvidence` found. `json` is what lands in summary.json and
/// in `manifest.startupHang.evidence`.
public struct HangEvidence: Sendable {
    public var json: JSONValue
    public var dir: String
    public var coreaudiodThreads: Int? { json["daemons"]["coreaudiod"]["threads"].intValue }
}

public enum StartupWatchdog {
    public static let audioStartupTimeoutMs: Double = 10000
    public static let audioStartupPollMs: Double = 500
    public static let evidenceCommandTimeoutMs: Double = 6000
    public static let traceFile = "startup-trace.log"
    public static let evidenceDir = "hang-evidence"

    public enum Verdict: String, Sendable { case wait, up, hung }

    /// Pure verdict: which tracks are still down, and has the deadline passed?
    public static func audioStartupVerdict(systemUp: Bool, micUp: Bool, elapsedMs: Double, timeoutMs: Double) -> Verdict {
        if systemUp && micUp { return .up }
        if elapsedMs < timeoutMs { return .wait }
        // Only NEITHER coming up is the coreaudiod hang. One track down alone is
        // the existing per-track failure, which has its own handling
        // (watchSckStartup, the mic signal checks) and must not stop the recording.
        return (!systemUp && !micUp) ? .hung : .up
    }

    /// Poll until both tracks are up, or call `onHang` once at the deadline.
    @discardableResult
    public static func watchAudioStartup(isSystemUp: @escaping () -> Bool, isMicUp: @escaping () -> Bool,
                                         isRecording: @escaping () -> Bool,
                                         onUp: ((StartupUpInfo) -> Void)? = nil,
                                         onHang: @escaping (StartupUpInfo) -> Void,
                                         timeoutMs: Double = audioStartupTimeoutMs,
                                         pollMs: Double = audioStartupPollMs,
                                         clock: RecordingClock = DispatchClock.shared) -> Cancellable {
        let startedAt = clock.now()
        let state = WatchState()
        let handle = clock.repeating(everyMs: pollMs) {
            guard state.isLive else { return }
            if !isRecording() { state.settle(); return }
            let systemUp = isSystemUp(), micUp = isMicUp()
            let verdict = audioStartupVerdict(systemUp: systemUp, micUp: micUp, elapsedMs: clock.now() - startedAt, timeoutMs: timeoutMs)
            if verdict == .wait { return }
            state.settle()
            let info = StartupUpInfo(systemUp: systemUp, micUp: micUp, waitedMs: clock.now() - startedAt)
            if verdict == .up { onUp?(info); return }
            onHang(info)
        }
        state.handle = handle
        return state
    }

    final class WatchState: Cancellable, @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false
        var handle: Cancellable? {
            didSet { lock.lock(); let s = settled; lock.unlock(); if s { handle?.cancel() } }
        }
        var isLive: Bool { lock.lock(); defer { lock.unlock() }; return !settled }
        func settle() {
            lock.lock(); settled = true; lock.unlock()
            handle?.cancel()
        }
        func cancel() { settle() }
        var isArmed: Bool { isLive }
    }

    /// `execFile` with a timeout. Never throws.
    public typealias Runner = @Sendable (_ file: String, _ args: [String], _ timeoutMs: Double) async -> CommandResult

    public static let defaultRunner: Runner = { file, args, timeoutMs in
        do {
            let r = try await ProcessRunner.run(file, args, timeout: timeoutMs / 1000)
            let err: String? = r.timedOut ? "timed out after \(Int(timeoutMs))ms"
                : (r.succeeded ? nil : "Command failed: \(file) (exit \(r.exitCode))")
            return CommandResult(ok: r.succeeded, error: err, stdout: r.stdout, stderr: r.stderr)
        } catch {
            return CommandResult(ok: false, error: "\(error)", stdout: "", stderr: "")
        }
    }

    /// Snapshot what is stuck. Never throws.
    /// - Parameter helperPids: name → pid of our own captures (nil entries skipped).
    public static func collectHangEvidence(sessionDir: String, helperPids: [String: Int32?],
                                           run: @escaping Runner = defaultRunner,
                                           timeoutMs: Double = evidenceCommandTimeoutMs) async -> HangEvidence {
        let dir = join(sessionDir, evidenceDir)
        FS.mkdirp(dir)
        var summary: JSONValue = ["collectedAt": .string(Markers.isoString(Date())), "daemons": [:], "samples": [:]]

        // Daemon state first: cheap, and the single most telling number (a
        // healthy coreaudiod has ~15-40 threads; the 2026-09-25 deadlock had 474).
        for name in ["coreaudiod", "replayd"] {
            let pg = await run("/usr/bin/pgrep", ["-x", name], timeoutMs)
            let first = pg.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").first ?? ""
            guard let pid = AudioDevices.parseLeadingInt(first) else {
                summary["daemons"][name] = ["running": false]
                continue
            }
            let threads = await run("/bin/ps", ["-M", "-p", String(pid)], timeoutMs)
            let state = await run("/bin/ps", ["-o", "pid=,stat=,etime=,%cpu=", "-p", String(pid)], timeoutMs)
            let threadCount: JSONValue = threads.ok
                ? .number(Double(max(0, threads.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").count - 1)))
                : .null
            let err = threads.error ?? state.error
            summary["daemons"][name] = ["pid": .number(Double(pid)), "threads": threadCount,
                                        "ps": .string(state.stdout.trimmingCharacters(in: .whitespacesAndNewlines)),
                                        "error": err.map(JSONValue.string) ?? .null]
        }

        // Our captures: `sample` works on our own processes without root and
        // names the Core Audio call each is blocked in. In parallel, so the
        // whole collection takes one sampling window.
        let samples: [(String, JSONValue)] = await withTaskGroup(of: (String, JSONValue)?.self) { group in
            for (name, pidOpt) in helperPids {
                guard let pid = pidOpt, pid > 0 else { continue }
                group.addTask {
                    let out = join(dir, "sample-\(name).txt")
                    let r = await run("/usr/bin/sample", [String(pid), "2", "-file", out], timeoutMs)
                    return (name, ["pid": .number(Double(pid)), "file": r.ok ? .string(out) : .null,
                                   "error": r.error.map(JSONValue.string) ?? .null])
                }
            }
            var acc: [(String, JSONValue)] = []
            for await item in group { if let item { acc.append(item) } }
            return acc
        }
        for (name, v) in samples { summary["samples"][name] = v }

        if !JSONFile.write(summary, to: join(dir, "summary.json")) {
            summary["writeError"] = "could not write summary.json"
        }
        summary["dir"] = .string(dir)
        return HangEvidence(json: summary, dir: dir)
    }

    /// The user-facing text for a detected hang. Kept here so it is tested.
    public static func audioHangMessage(_ evidence: HangEvidence?) -> (message: String, detail: String) {
        let threads = evidence?.coreaudiodThreads.map { " (coreaudiod has \($0) threads)" } ?? ""
        return (
            "macOS's audio system stopped responding when recording started",
            "Neither the system audio nor the microphone could open within \(Int(audioStartupTimeoutMs / 1000)) seconds\(threads). "
                + "CXNotes has stopped its recorders so it does not add to the hang. "
                + "Restarting the audio system usually clears this without a reboot; it drops audio in every app for a second, including your call."
        )
    }
}
