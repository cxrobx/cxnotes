import Foundation
import CoreAudio
import CXNotesKit

// Port of native/call-audio-tap/Sources/main.swift.
//
// call-audio-tap — records the remote party of iPhone-handoff and FaceTime
// calls, which ScreenCaptureKit cannot hear (T206, gotcha #24, invariant #26).
//
//   call-audio-tap <session-dir> [--poll-ms 250]
//       Watch the call daemon for the life of a recording. While — and only
//       while — it plays audio, tap it into call.N.wav. Every finished segment
//       is recorded in call.json. terminate() finishes the open segment, emits
//       `stopped` and exits 0.
//
//   call-audio-tap <session-dir> --target-pid N
//       DIAGNOSTIC ONLY — never passed by the app. Watch process N instead of
//       the call daemon, so the recording path can be exercised with `afplay`.
//
//   call-audio-tap --request-access
//       Start and stop one tap so macOS asks for System Audio Recording now,
//       outside any meeting. The first-ever tap blocks ~1 minute on that prompt.
//
// Stdout carries one JSON event per line; stderr is for humans.
// Exit codes: 0 clean stop · 64 bad arguments · 69 macOS older than 14.2.
//
// In-process the watcher runs on its own serial queue (the binary used the
// main queue), so a slow Core Audio call can never stall the app's main thread
// or the system-audio capture.

/// One JSON event line, sorted keys — exactly the helper's `emit`.
func callEventLine(_ event: String, _ fields: [String: Any] = [:]) -> String? {
    var object = fields
    object["event"] = event
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let line = String(data: data, encoding: .utf8) else { return nil }
    return line
}

/// What the watcher needs from Core Audio. `live` is the real thing (14.2+);
/// tests substitute fakes.
struct CallTapBackend {
    var callDaemon: () -> AudioObjectID?
    var processObject: (pid_t) -> AudioObjectID?
    var isRunningOutput: (AudioObjectID) -> Bool?
    var makeTap: (AudioObjectID, Int, URL) throws -> CallTapSegment

    @available(macOS 14.2, *)
    static var live: CallTapBackend {
        CallTapBackend(
            callDaemon: { CoreAudioProcesses.callDaemon() },
            processObject: { CoreAudioProcesses.processObject(for: $0) },
            isRunningOutput: { CoreAudioProcesses.isRunningOutput($0) },
            makeTap: { try CallTap(target: $0, index: $1, directory: $2) }
        )
    }
}

/// Everything below runs on the watcher's queue.
final class CallWatcher {
    /// A tap that has delivered nothing but exact zeros for this long, during a
    /// call, is almost certainly a missing grant — it looks exactly like this
    /// (gotcha #24: no usage description → zeros, no error, no prompt).
    static let silentTapWarningFrames = 20

    let directory: URL
    let targetPid: pid_t?
    let backend: CallTapBackend
    let emit: (String, [String: Any]) -> Void
    let log: (String) -> Void
    let now: () -> Int64

    var target: AudioObjectID?
    var tap: CallTapSegment?
    var records: [CallSegmentRecord] = []
    var nextIndex = 1
    /// A tap that failed to start is not retried until the call ends: a
    /// failure every 250 ms would only fill the log.
    var failedThisCall = false
    var silentWarned = false
    var lastRateCheckMs: Int64 = 0
    var tapStartedMs: Int64 = 0

    init(directory: URL, targetPid: pid_t?, backend: CallTapBackend,
         emit: @escaping (String, [String: Any]) -> Void,
         log: @escaping (String) -> Void,
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.directory = directory
        self.targetPid = targetPid
        self.backend = backend
        self.emit = emit
        self.log = log
        self.now = now
    }

    func tick() {
        if target == nil {
            target = targetPid.flatMap(backend.processObject) ?? (targetPid == nil ? backend.callDaemon() : nil)
        }
        guard let current = target else { return }

        guard let playing = backend.isRunningOutput(current) else {
            // Stale object (the daemon restarted). Close out and re-resolve.
            if tap != nil { finishSegment(reason: "daemon-lost") }
            target = nil
            return
        }

        if playing {
            if tap == nil && !failedThisCall { startSegment(on: current) }
            if tap != nil { watchSegment(on: current) }
        } else {
            failedThisCall = false
            if tap != nil { finishSegment(reason: "call-ended") }
        }
    }

    func startSegment(on target: AudioObjectID) {
        do {
            let started = try backend.makeTap(target, nextIndex, directory)
            tap = started
            tapStartedMs = now()
            lastRateCheckMs = tapStartedMs
            silentWarned = false
            emit("segment-start", ["index": nextIndex, "file": "call.\(nextIndex).wav", "rate": started.reportedRate])
            log("call audio started → call.\(nextIndex).wav at \(started.reportedRate) Hz")
            nextIndex += 1
        } catch {
            failedThisCall = true
            emit("error", ["detail": error.localizedDescription])
            log("could not start the call tap: \(error.localizedDescription)")
        }
    }

    func watchSegment(on target: AudioObjectID) {
        guard let tap else { return }
        // A segment whose file can no longer be written is closed out cleanly
        // and reported; it is not retried until the call ends, because a full
        // disk will refuse the next file too.
        if let failure = tap.writeError {
            finishSegment(reason: "write-failed")
            failedThisCall = true
            emit("error", ["detail": "could not write call audio: \(failure)"])
            log("call audio segment \(tap.index) could not be written: \(failure)")
            return
        }
        let now = self.now()
        guard now - lastRateCheckMs >= 1000 else { return }
        lastRateCheckMs = now

        // A rate change mid-call closes the file and opens a new one, so every
        // segment is a single rate.
        if let rate = tap.currentNominalRate, rate != tap.reportedRate {
            log("call audio rate changed \(tap.reportedRate) → \(rate) Hz — new segment")
            finishSegment(reason: "rate-changed")
            startSegment(on: target)
            return
        }

        if !silentWarned, now - tapStartedMs >= Int64(Self.silentTapWarningFrames) * 1000 {
            let progress = tap.progress
            if progress.frames > 0 && progress.peak == 0 {
                silentWarned = true
                emit("silent-tap", ["index": tap.index])
                log("the call tap has delivered only silence for \(Self.silentTapWarningFrames)s — System Audio Recording is probably not granted")
            }
        }
    }

    func finishSegment(reason: String) {
        guard let current = tap else { return }
        tap = nil
        let record = current.stop(reason: reason)
        records.append(record)
        writeManifest()
        emit("segment-end", [
            "index": record.index, "file": record.file, "frames": record.frames,
            "peak": record.peak, "rate": record.sampleRate, "reason": reason
        ])
        log("call audio segment \(record.index) ended (\(reason)): \(record.frames) frames, peak \(record.peak)")
    }

    /// The `call.json` body: pretty-printed, sorted keys, `version: 1`.
    static func manifestData(_ records: [CallSegmentRecord]) -> Data? {
        let segments: [[String: Any]] = records.map {
            [
                "index": $0.index, "file": $0.file, "sampleRate": $0.sampleRate,
                "startEpochMs": $0.startEpochMs, "endEpochMs": $0.endEpochMs,
                "frames": $0.frames, "peak": $0.peak, "endReason": $0.endReason
            ]
        }
        let object: [String: Any] = ["version": 1, "segments": segments]
        return try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    /// `call.json` is the record of truth the app reads at stop — events
    /// describe intent, this describes what landed on disk.
    func writeManifest() {
        guard let data = Self.manifestData(records) else { return }
        let url = directory.appendingPathComponent("call.json")
        let temporary = directory.appendingPathComponent("call.json.tmp")
        do {
            try data.write(to: temporary)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            try? data.write(to: url)
        }
    }

    func shutdown() {
        finishSegment(reason: "recording-stopped")
    }
}

struct CallOptions: Equatable {
    var directory: String
    var pollMs = 250
    var targetPid: pid_t?
}

enum CallCommand: Equatable {
    case requestAccess
    case watch(CallOptions)
}

enum CallHelper {
    static let usage = "[call-audio-tap] usage: call-audio-tap <session-dir> [--poll-ms N] | --request-access"

    /// The binary's entry. `supported` is the macOS 14.2 check, which the
    /// binary made FIRST — even `--request-access` reports `unavailable`.
    static func parse(_ arguments: [String], supported: Bool) -> HelperParse<CallCommand> {
        let args = ["call-audio-tap"] + arguments
        guard supported else {
            return HelperParse(
                stdout: [callEventLine("unavailable", ["detail": "Core Audio process taps need macOS 14.2 or later"]) ?? ""],
                outcome: .exit(CaptureHelperKind.exitUnavailable)
            )
        }
        if args.contains("--request-access") { return HelperParse(outcome: .run(.requestAccess)) }

        guard args.count >= 2, !args[1].hasPrefix("--") else {
            return HelperParse(stderr: [usage], outcome: .exit(CaptureHelperKind.exitUsage))
        }

        var options = CallOptions(directory: args[1])
        if let i = args.firstIndex(of: "--poll-ms"), i + 1 < args.count,
           let value = Int(args[i + 1]), value >= 50 {
            options.pollMs = value
        }
        if let i = args.firstIndex(of: "--target-pid"), i + 1 < args.count {
            options.targetPid = pid_t(args[i + 1])
        }
        return HelperParse(outcome: .run(.watch(options)))
    }

    static func run(_ handle: InProcessHelperHandle, arguments: [String], hooks: CaptureHooks) {
        let backend = hooks.callBackend()
        let parsed = parse(arguments, supported: backend != nil)
        parsed.stdout.forEach(handle.out)
        parsed.stderr.forEach(handle.err)
        guard let command = parsed.command, let backend else {
            handle.finish(parsed.exitCode ?? CaptureHelperKind.exitUnavailable)
            return
        }

        let emit: (String, [String: Any]) -> Void = { event, fields in
            if let line = callEventLine(event, fields) { handle.out(line) }
        }
        let log: (String) -> Void = { handle.err("[call-audio-tap] \($0)") }

        switch command {
        case .requestAccess:
            DispatchQueue(label: "io.cxnotes.call-audio-tap.access").async {
                requestAccess(handle, backend: backend, emit: emit)
            }
        case .watch(let options):
            watch(handle, options: options, backend: backend, emit: emit, log: log)
        }
    }

    // MARK: - --request-access

    static func requestAccess(_ handle: InProcessHelperHandle, backend: CallTapBackend,
                              emit: (String, [String: Any]) -> Void) {
        // The daemon is listed even when idle, so a tap on it can be built with no
        // call running. It captures silence, which is all we need: the prompt fires
        // when the aggregate starts, and AudioDeviceStart blocks until it is answered.
        guard let target = backend.callDaemon() else {
            emit("access-unknown", ["detail": "avconferenced is not listed by Core Audio"])
            handle.finish(0)
            return
        }
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cxnotes-call-access-\(getpid())-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let tap = try backend.makeTap(target, 0, directory)
            Thread.sleep(forTimeInterval: 0.5)
            let record = tap.stop(reason: "access-check")
            emit("access-requested", ["frames": record.frames])
        } catch {
            emit("error", ["detail": error.localizedDescription])
        }
        try? FileManager.default.removeItem(at: directory)
        handle.finish(0)
    }

    // MARK: - watch mode

    static func watch(_ handle: InProcessHelperHandle, options: CallOptions, backend: CallTapBackend,
                      emit: @escaping (String, [String: Any]) -> Void, log: @escaping (String) -> Void) {
        // Never start watching on a handle that has already been killed.
        guard !handle.hasExited else { return }
        let queue = DispatchQueue(label: "io.cxnotes.call-audio-tap.watch")
        let watcher = CallWatcher(directory: URL(fileURLWithPath: options.directory), targetPid: options.targetPid,
                                  backend: backend, emit: emit, log: log)
        let timer = DispatchSource.makeTimerSource(queue: queue)

        // The binary's SIGTERM/SIGINT source: finish the open segment, say so, exit 0.
        handle.onTerminate {
            queue.async {
                timer.cancel()
                watcher.shutdown()
                emit("stopped", ["segments": watcher.records.count])
                handle.finish(0)
            }
        }
        // SIGKILL: the binary left a zero-size header for the repair to fix.
        // In-process the tap must still be torn down, so close it out (call.json
        // gets the segment too); nothing is emitted after the handle has gone.
        handle.onForceKill {
            queue.async {
                timer.cancel()
                watcher.shutdown()
            }
        }

        queue.async {
            // Always activated, so every later `cancel()` acts on a live source.
            timer.schedule(deadline: .now(), repeating: .milliseconds(options.pollMs))
            timer.setEventHandler { watcher.tick() }
            timer.resume()
            if handle.hasExited {
                timer.cancel()
                return
            }
            emit("ready", ["pollMs": options.pollMs, "daemonListed": backend.callDaemon() != nil])
        }
    }
}
