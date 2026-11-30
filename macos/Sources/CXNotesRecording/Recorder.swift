import Foundation
import CXNotesKit

// Port of `services/recorder.js` — `Recorder` (single-track) and
// `DualTrackRecorder` (system + mic, the default).
//
// Native-port adaptations:
//  - System audio is started through an injected `CaptureHelpers`
//    (`.sckAudio`) with the SAME arguments, the SAME stderr parsing
//    (`STATUS: Capturing system audio` marks the track up) and the SAME exit
//    codes (2 permission denied, 4 stream died).
//  - The microphone stays a `sox -t coreaudio` child, by absolute path
//    (invariant #20), registered for the quit drain (invariant #3, gotcha #4).
//    `micSpawner` is the seam tests use.
//  - Every wait goes through a `RecordingClock`; `start`/`stop` are async.
//
// Public surface — DualTrackRecorder:
//   init(outputDir:micDevice:systemLabel:micLabel:meetingContext:helpers:slideCapture:slideOptions:callCapture:clock:registry:)
//   start(warningCallback:) async throws -> DualStartResult
//   stop() async throws -> DualStopResult
//   restartSystemCapture(_:warningCallback:) async -> RestartResult
//   canRestartSystemCapture(now:) -> (allowed, reason)
//   getStatus() -> DualStatus?    cleanup()
//   isRecording, sessionDir, systemFile, micFile, manifest (JSONValue)
//   Callbacks the app shell wires:
//     onSystemPartChange: (String) -> Void       — a restart moved the system
//        track to a new file: retarget the LevelMonitor, re-arm the
//        SignalWatcher, clear the growth entry (invariant #22, all three).
//     onAudioSystemHang: (AudioHangInfo) -> Void — neither track opened within
//        10 s (gotcha #26): stop via the ONE stop path and offer coreaudiod restart.
// Public surface — Recorder (single-track):
//   init(outputDir:helpers:clock:)  start(warningCallback:) async throws -> SingleStartResult
//   stop() async throws -> SingleStopResult   getStatus()   cleanup()

public struct MeetingContext: Equatable, Sendable {
    public var title: String
    public var participants: String
    public var agenda: String
    public init(title: String = "", participants: String = "", agenda: String = "") {
        self.title = title; self.participants = participants; self.agenda = agenda
    }
}

public struct DualStartResult: Sendable {
    public var sessionDir: String
    public var systemFile: String
    public var micFile: String
    public var startTime: Double
    public var captureMethod: String
}

public struct DualStopResult: Sendable {
    public var sessionDir: String
    public var systemFile: String
    public var micFile: String
    public var duration: Double
    public var systemSize: Int64
    public var micSize: Int64
    public var manifest: JSONValue
}

public struct DualStatus: Sendable {
    public var isRecording: Bool
    public var duration: Double
    public var sessionDir: String?
    public var systemStatus: String?
    public var micStatus: String?
}

public struct RestartResult: Equatable, Sendable {
    public var restarted: Bool
    public var reason: String?
    public var file: String?
}

public struct StitchResult: Equatable, Sendable {
    public var stitched: Bool
    public var reason: String?
}

public struct AudioHangInfo: Sendable {
    public var systemUp: Bool
    public var micUp: Bool
    public var waitedMs: Double
    public var evidence: HangEvidence?
}

/// Starts the sox microphone child. Returns a running, registered handle.
public typealias MicSpawner = (_ sox: String, _ arguments: [String], _ io: HelperIO) throws -> HelperHandle

public let defaultMicSpawner: MicSpawner = { sox, args, io in
    let p = ManagedProcess(executable: sox, arguments: args)
    p.onStdoutLine = io.onStdoutLine
    p.onStderrLine = io.onStderrLine
    p.onExit = { status, _ in io.onExit(status) }
    try p.launch(registry: .shared) // gotcha #4: registered for the quit drain
    return p
}

// MARK: - Single-track

/// Single-track recorder: system audio only, one WAV, no session directory.
///
/// Reached when `recordingMode` is `'system'`. It produces a flat file rather
/// than a session, which is why the skeleton and marker features skip it
/// (invariants #13 and #16). SCK only; if it starts but never delivers audio
/// (gotcha #5) the session warns and keeps recording. There is no restart path
/// here (invariant #22's limit): a stream death ends this recording, and the
/// recorder says so.
public final class Recorder: @unchecked Sendable {
    public let outputDir: String
    let helpers: CaptureHelpers
    let clock: RecordingClock
    let outputDeviceName: () -> String?
    let lock = NSRecursiveLock()

    var captureProcess: HelperHandle?
    public private(set) var captureMethod: String?
    public internal(set) var currentFile: String?
    public internal(set) var isRecording = false
    var starting = false
    public internal(set) var startTime: Double?
    var sizeInterval: Cancellable?
    var sckHealthInterval: Cancellable?
    public var maxRecordingSize = RecorderCore.maxRecordingBytes

    public init(outputDir: String, helpers: CaptureHelpers, clock: RecordingClock = DispatchClock.shared,
                outputDeviceName: @escaping () -> String? = { AudioDevices.findDefaultOutputDevice() }) {
        self.outputDir = outputDir
        self.helpers = helpers
        self.clock = clock
        self.outputDeviceName = outputDeviceName
    }

    func sync<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    public struct SingleStartResult: Sendable {
        public var filepath: String
        public var startTime: Double
        public var captureMethod: String
    }

    public struct SingleStopResult: Sendable {
        public var filepath: String
        public var duration: Double
        public var size: Int64
    }

    /// Begin capturing. `warningCallback` receives size and permission warnings.
    public func start(warningCallback: ((String) -> Void)? = nil) async throws -> SingleStartResult {
        try sync {
            if isRecording || starting { throw CXNotesError("A recording is already running — stop it before starting another.") }
            starting = true
        }
        defer { sync { starting = false } }

        let recordingsDir = join(outputDir, "recordings")
        // Fail loudly rather than start a capture with nowhere to write.
        do {
            try FileManager.default.createDirectory(atPath: recordingsDir, withIntermediateDirectories: true)
        } catch {
            throw CXNotesError("Could not create the recordings folder \(recordingsDir): \(error.localizedDescription)")
        }
        let file = join(recordingsDir, "\(RecorderCore.sessionTimestamp())_recording.wav")
        let method = try await RecorderCore.resolveSystemCaptureMethod(helpers: helpers)

        let io = HelperIO(
            onStderrLine: { cxlog.info("\(method) stderr: \($0)") },
            onExit: { [weak self] code in self?.captureExited(code, warningCallback) })
        let proc: HelperHandle
        do {
            proc = try helpers.start(.sckAudio, arguments: RecorderCore.sckArguments(file), io: io)
        } catch {
            throw CXNotesError("Could not start the recorder: \(error)")
        }
        cxlog.info("Using ScreenCaptureKit for system audio capture")

        return sync {
            currentFile = file
            captureMethod = method
            captureProcess = proc
            isRecording = !proc.hasExited
            startTime = clock.now()
            // SCK can start cleanly and still deliver only zeroed frames, so
            // health is judged by whether the file grows (gotcha #5). WARNS.
            sckHealthInterval = RecorderCore.watchSckStartup(
                getFilePath: { [weak self] in self?.currentFile },
                isRecording: { [weak self] in self?.sync { self?.isRecording ?? false } ?? false },
                onNoAudio: { [weak self] in
                    guard let self else { return }
                    warningCallback?(RecorderCore.sckSilentWarning(self.outputDeviceName()))
                }, clock: clock)
            if let warningCallback { startSizeMonitor(warningCallback) }
            return SingleStartResult(filepath: file, startTime: startTime!, captureMethod: method)
        }
    }

    private func captureExited(_ code: Int32, _ warningCallback: ((String) -> Void)?) {
        let live: Bool = sync {
            let was = isRecording
            isRecording = false
            return was
        }
        guard live else { return }
        cxlog.error("sck process exited unexpectedly: code=\(code)")
        // SCK exits 2 when Screen Recording has not been granted — something
        // the user can actually fix, so say so.
        if code == CaptureHelperKind.exitPermissionDenied {
            warningCallback?("Screen Recording permission denied. Please grant permission in System Settings.")
        } else {
            // Single-track has no second track and no restart path, so an
            // ending here ends the recording outright, and the app's stop then
            // skips it as "nothing to stop". The audio is on disk and listed
            // with a Process button — but only useful if the user is TOLD.
            warningCallback?(code == RecorderCore.exitStreamDied
                ? "System audio capture stopped unexpectedly — the recording has ended. What was captured is saved and can be processed from Recordings."
                : "System audio capture exited (code \(code)) — the recording has ended. What was captured is saved and can be processed from Recordings.")
        }
    }

    /// Drop both polling timers. Safe to call when neither is running.
    func clearTimers() {
        sync {
            sckHealthInterval?.cancel(); sckHealthInterval = nil
            sizeInterval?.cancel(); sizeInterval = nil
        }
    }

    /// Stop capturing and return once the file is on disk. Waits for the
    /// capture to exit (the last block is written on the way out); after a
    /// grace it is killed and the file taken as-is.
    public func stop() async throws -> SingleStopResult {
        let (proc, duration, file): (HelperHandle, Double, String?) = try sync {
            guard isRecording, let p = captureProcess else { throw CXNotesError("Nothing is being recorded right now") }
            // Drop the flag up front so the tray stops showing a live recording
            // the moment the user asks.
            isRecording = false
            return (p, clock.now() - (startTime ?? clock.now()), currentFile)
        }
        clearTimers()
        proc.terminate()
        if !(await clock.waitForExit(proc, timeoutMs: RecorderCore.stopGraceMs)) {
            cxlog.warn("Recorder process did not exit after \(Int(RecorderCore.stopGraceMs / 1000))s — sending SIGKILL")
            proc.forceKill()
            await clock.sleep(ms: RecorderCore.postKillSettleMs)
        }
        guard let file, FS.exists(file) else { throw CXNotesError("No recording file appeared on disk") }
        // SCK does not always finalise the header when killed.
        AudioProcessing.repairWavHeader(file)
        let size = FS.size(file) ?? 0
        if size == 0 { throw CXNotesError("The recording is 0 bytes — check that audio is routed to the capture device.") }
        return SingleStopResult(filepath: file, duration: duration, size: size)
    }

    public struct SingleStatus: Sendable {
        public var isRecording: Bool
        public var duration: Double
        public var filepath: String?
    }

    public func getStatus() -> SingleStatus? {
        sync {
            guard isRecording else { return nil }
            return SingleStatus(isRecording: true, duration: clock.now() - (startTime ?? clock.now()), filepath: currentFile)
        }
    }

    /// Warn (never stop) once the file passes the size ceiling.
    func startSizeMonitor(_ callback: @escaping (String) -> Void) {
        sizeInterval = clock.repeating(everyMs: RecorderCore.sizeCheckIntervalMs) { [weak self] in
            guard let self else { return }
            let (live, file, limit) = self.sync { (self.isRecording, self.currentFile, self.maxRecordingSize) }
            guard live, let file else { self.clearTimers(); return }
            guard let size = FS.size(file) else { return }
            if size > limit { callback(RecorderCore.oversizeWarning(size)) }
        }
    }

    /// Tear everything down without waiting — for app quit. Clears BOTH timers
    /// (the old version left the SCK health timer running).
    public func cleanup() {
        clearTimers()
        let p: HelperHandle? = sync {
            defer { isRecording = false }
            return isRecording ? captureProcess : nil
        }
        p?.forceKill()
    }
}

// MARK: - Dual-track

/// Records system audio (ScreenCaptureKit) and microphone audio (sox)
/// simultaneously as separate tracks in a session directory (invariant #2).
public final class DualTrackRecorder: @unchecked Sendable {
    public let outputDir: String
    public let micDevice: String
    public let systemLabel: String
    public let micLabel: String
    public let meetingContext: MeetingContext
    let helpers: CaptureHelpers
    var slideCapture: SlideCapturing?
    let slideOptions: SlideOptions
    var callCapture: CallCapturing?
    let clock: RecordingClock
    let lock = NSRecursiveLock()

    // Seams.
    var micSpawner: MicSpawner = defaultMicSpawner
    var soxPath: () throws -> String = { try BinaryResolver.require("sox", installHint: "brew install sox") }
    var runSox: CallCapture.SoxRunner = RecorderCore.runSox
    var outputDeviceName: () -> String? = { AudioDevices.findDefaultOutputDevice() }
    /// Matches the JS `_resolveCapture` seam.
    var resolveCapture: (() async throws -> String)?
    var replaceSystemFileOverride: ((String) throws -> Void)?

    /// A restart moved the system track to this new file. The app shell must
    /// retarget the LevelMonitor, re-arm the SignalWatcher and clear the track's
    /// growth entry — all three (invariant #22).
    public var onSystemPartChange: ((String) -> Void)?
    /// Called once if neither track opens at start (gotcha #26). The shell stops
    /// through its one stop path (invariant #9) — this class invents none.
    public var onAudioSystemHang: ((AudioHangInfo) -> Void)?

    var startupWatchdog: Cancellable?
    var trace: StartupTrace?
    var systemProcess: HelperHandle?
    /// The exit claim of the CURRENT system capture. An exit from any other
    /// capture is a retired one's: the in-process handle reports its exit
    /// status before its `onExit` callback runs, so a restart can see the old
    /// capture dead, publish the replacement, and only then receive the old
    /// exit — which used to mark the healthy replacement `failed` and restart
    /// it (fourth review, item 3). Nil until the first capture is published.
    var currentSystemDeath: ExitClaim?
    var systemCapturing = CaptureFlag()
    var micProcess: HelperHandle?
    public internal(set) var captureMethod: String?
    public internal(set) var sessionDir: String?
    public internal(set) var systemFile: String?
    public internal(set) var micFile: String?
    public internal(set) var isRecording = false
    var starting = false
    public internal(set) var startTime: Double?
    public internal(set) var manifest: JSONValue = .null

    /// Every system-capture file this session has written, in order. One entry
    /// unless the capture was restarted; stitched into `system.wav` at stop.
    var systemParts: [StitchPart] = []
    var systemRestartCount = 0
    var lastSystemRestartAt: Double = 0
    /// Set while we deliberately kill the system capture, so its exit handler
    /// can tell our restart apart from the capture dying on us.
    var restartingSystem = false
    /// Set only while a restart is actually killing the old capture. An exit
    /// before that — during the restart's preflight — is the capture really
    /// dying, not our kill, and must not be swallowed (fifth review, item 1).
    var restartKillingSystem = false
    var stopping = false
    /// An unexpected system-capture exit that arrived while `start()` was
    /// still running (the in-process helper can report exit 4 before
    /// `isRecording` is set). Handled the moment the recording goes live,
    /// rather than dropped as "not recording" — the JS start never yielded
    /// between spawn and going live, so it had no such window.
    var pendingSystemExit: Int32?
    var stopRequestedAt: Double = 0
    var sckHealthInterval: Cancellable?
    var warningCallback: ((String) -> Void)?

    public init(outputDir: String, micDevice: String, systemLabel: String = "Remote", micLabel: String = "Me",
                meetingContext: MeetingContext = MeetingContext(), helpers: CaptureHelpers,
                slideCapture: SlideCapturing? = nil, slideOptions: SlideOptions = SlideOptions(),
                callCapture: CallCapturing? = nil, clock: RecordingClock = DispatchClock.shared) {
        self.outputDir = outputDir
        self.micDevice = micDevice
        self.systemLabel = systemLabel
        self.micLabel = micLabel
        self.meetingContext = meetingContext
        self.helpers = helpers
        self.slideCapture = slideCapture
        self.slideOptions = slideOptions
        self.callCapture = callCapture
        self.clock = clock
    }

    @discardableResult
    func sync<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    func warn(_ message: String) { warningCallback?(message) }

    /// Path for the Nth system capture file (part 1 is plain `system.wav`).
    func systemPartPath(_ index: Int) -> String {
        index == 0 ? join(sessionDir!, "system.wav") : join(sessionDir!, "system.part\(index + 1).wav")
    }

    /// Start the system capture against a file and wire its handlers. Shared
    /// by the initial start and every restart so the two cannot drift.
    ///
    /// The returned `ExitClaim` makes the capture's death handled ONCE: by its
    /// exit handler, or — for a replacement that died while being spawned,
    /// whose exit the restart's claim suppressed — by the restart itself at
    /// publication (third review, item 2).
    func spawnSystemCapture(_ outputFile: String) throws -> (HelperHandle, CaptureFlag, ExitClaim) {
        let flag = CaptureFlag()
        let death = ExitClaim()
        let io = HelperIO(
            onStdoutLine: { cxlog.info("system capture stdout: \($0)") },
            onStderrLine: { line in
                cxlog.info("system capture stderr: \(line)")
                // Printed only once the stream has actually opened, i.e. once
                // coreaudiod and replayd answered. The startup watchdog treats
                // it as "the system track is up" (gotcha #26).
                if line.contains(RecorderCore.sckCapturingStatus) { flag.set() }
            },
            onExit: { [weak self] code in self?.systemExited(code, death: death) })
        let h = try helpers.start(.sckAudio, arguments: RecorderCore.sckArguments(outputFile), io: io)
        return (h, flag, death)
    }

    private func systemExited(_ code: Int32, death: ExitClaim) {
        let proceed: Bool = sync {
            // A stop kills in the ordinary way: not the capture failing.
            if stopping { return false }
            if restartingSystem {
                // Our own restart killing the old capture: expected.
                if restartKillingSystem { return false }
                // The CURRENT capture died during the restart's preflight. Record
                // it — if the preflight then fails, nothing else will, and Stop
                // would have filed a partial track as `complete`. The restart in
                // flight replaces the capture if it can, so start no second one.
                if let current = currentSystemDeath, current !== death { return false }
                if death.claim() {
                    manifest["tracks"]["system"]["status"] = "failed"
                    cxlog.error("System capture exited (code \(code)) while a restart was preparing")
                }
                return false
            }
            if !isRecording {
                // Still starting: queue it for the moment the recording is live.
                if starting && pendingSystemExit == nil {
                    manifest["tracks"]["system"]["status"] = "failed"
                    pendingSystemExit = code
                }
                return false
            }
            // A retired capture's late exit says nothing about the current one.
            if let current = currentSystemDeath, current !== death { return false }
            // Already handled by the restart that published this capture.
            guard death.claim() else { return false }
            manifest["tracks"]["system"]["status"] = "failed"
            return true
        }
        guard proceed else { return }
        handleUnexpectedSystemExit(code)
    }

    func handleUnexpectedSystemExit(_ code: Int32) {
        cxlog.error("System capture exited unexpectedly: code=\(code)")
        if captureMethod == "sck" && code == CaptureHelperKind.exitPermissionDenied {
            warn("Screen Recording permission denied during recording.")
        }
        // Exit 4 is the capture reporting its stream died (a display
        // reconfiguration, most often). Restart in place rather than leave it
        // dead for the rest of the meeting.
        onSystemDeath(code)
    }

    func onSystemDeath(_ code: Int32) {
        Task {
            let result = await self.restartSystemCapture("system capture exited (code \(code))", warningCallback: self.warningCallback)
            if !result.restarted {
                self.warn("System audio capture stopped and could not be restarted — only the microphone is being recorded from here on.")
            }
        }
    }

    /// The current system capture has EXITED (its status is visible) — record
    /// it as failed now, whether or not its exit callback has arrived. The
    /// in-process handle publishes its status before running `onExit`, and a
    /// callback that lands after the restart gave up, or after Stop began,
    /// was being suppressed: the partial track was then filed `complete`
    /// (sixth review, item 1). Status beats callbacks.
    func markSystemFailedIfDead() {
        sync {
            guard let p = systemProcess, p.exitStatus != nil else { return }
            if manifest["tracks"]["system"]["status"].stringValue != "silent" {
                manifest["tracks"]["system"]["status"] = "failed"
            }
            _ = currentSystemDeath?.claim()
        }
    }

    /// The file the system capture is writing NOW — from the recorder's own
    /// parts, never from the order part-change callbacks happened to arrive in
    /// (sixth review, item 5).
    public var currentSystemPartFile: String? { sync { systemParts.last?.file ?? systemFile } }

    /// Still live enough to own a new capture? The one condition that can flip
    /// WHILE a restart is in flight.
    func canOwnNewCapture() -> Bool { sync { isRecording && !stopping } }

    /// Whether a restart is allowed right now, and why not if it isn't.
    public func canRestartSystemCapture(now: Double? = nil) -> (allowed: Bool, reason: String?) {
        sync {
            let t = now ?? clock.now()
            if !canOwnNewCapture() { return (false, "the recording is not running") }
            if restartingSystem { return (false, "a restart is already in progress") }
            if systemRestartCount >= RecorderCore.systemRestartMax { return (false, "already restarted \(RecorderCore.systemRestartMax) times") }
            if lastSystemRestartAt != 0 && t - lastSystemRestartAt < RecorderCore.systemRestartMinIntervalMs {
                return (false, "restarted too recently")
            }
            return (true, nil)
        }
    }

    /// Restart system capture in place, onto a fresh part file (invariant #22).
    ///
    /// **The microphone is not touched.** `micProcess` and `micFile` are not
    /// referenced here at all; `mic.wav` grows straight through a restart, so
    /// the worst case is a gap in one track, never a gap in both. This is not a
    /// fallback (invariant #1): the method does not change.
    public func restartSystemCapture(_ reason: String, warningCallback: ((String) -> Void)? = nil) async -> RestartResult {
        // Check AND claim under one lock, before any await. The JS resolved the
        // capture synchronously and claimed before yielding; here resolution is
        // awaited, so a claim taken after it let a stream exit and a dead
        // verdict both pass the check and start two captures (invariant #22).
        let verdict: (allowed: Bool, reason: String?) = sync {
            let v = canRestartSystemCapture()
            if v.allowed { restartingSystem = true }
            return v
        }
        guard verdict.allowed else {
            cxlog.warn("Not restarting system capture (\(verdict.reason ?? ""))")
            return RestartResult(restarted: false, reason: verdict.reason)
        }
        // Released at publication (below) or, on every other exit, here. A
        // blanket release at return could clear the claim of the NEXT restart
        // that a death found at publication has already started.
        var claimReleased = false
        defer { if !claimReleased { sync { restartingSystem = false; restartKillingSystem = false } } }
        // Resolved BEFORE anything is killed: if the capture has gone missing
        // there is no replacement, and a silent capture still running is worth
        // more than none at all.
        do {
            if let resolveCapture { _ = try await resolveCapture() } else { _ = try await RecorderCore.resolveSystemCaptureMethod(helpers: helpers) }
        } catch {
            cxlog.error("System capture restart refused: \(error)")
            markSystemFailedIfDead()
            return RestartResult(restarted: false, reason: "\(error)")
        }
        cxlog.warn("Restarting system capture: \(reason)")

        if let dying = sync({ () -> HelperHandle? in restartKillingSystem = true; return systemProcess }) {
            dying.terminate()
            if !(await clock.waitForExit(dying, timeoutMs: RecorderCore.restartStopGraceMs)) {
                dying.forceKill()
                await clock.sleep(ms: RecorderCore.postKillSettleMs)
            }
        }

        // Ask again, now that time has passed. A stop landing inside the drain
        // window has already taken `systemProcess` into its kill list; spawning
        // here would hand it a replacement it never sees — a capture recording
        // forever with no one to reap it, gotcha #4 exactly. The recheck, the
        // close-out and the part reservation are one critical section.
        let nextFile: String? = sync {
            guard canOwnNewCapture() else { return nil }
            // Close out the part that just ended: a force-killed capture leaves
            // a zeroed header that reads as empty.
            if var finished = systemParts.last {
                AudioProcessing.repairWavHeader(finished.file)
                finished.stoppedAt = clock.now()
                finished.bytes = FS.size(finished.file) ?? 0
                systemParts[systemParts.count - 1] = finished
            }
            // Only the restart holding the claim appends parts, so this index
            // is reserved for it.
            return systemPartPath(systemParts.count)
        }
        guard let nextFile else {
            cxlog.warn("Abandoning system capture restart — the recording has stopped")
            return RestartResult(restarted: false, reason: "the recording stopped mid-restart")
        }
        do {
            let (h, flag, death) = try spawnSystemCapture(nextFile)
            // Publication re-checks ownership in the SAME critical section a
            // stop takes its kill list in: either the stop sees this handle, or
            // this sees the stop and reaps the replacement itself (gotcha #4).
            //
            // It also asks whether the replacement is already dead. An exit
            // during the spawn arrived while `restartingSystem` was set, so its
            // handler took it for our own kill and dropped it; published as
            // healthy, Stop would then have written `complete` over a dead
            // capture (third review, item 2). The part is kept (invariant #22)
            // and its death goes through the ordinary path — `failed`, and a
            // restart only if the budget and the 30 s spacing allow.
            let outcome: (published: Bool, diedWith: Int32?) = sync {
                guard canOwnNewCapture() else { return (false, nil) }
                systemProcess = h
                systemCapturing = flag
                currentSystemDeath = death
                systemParts.append(StitchPart(file: nextFile, bytes: 0, stoppedAt: nil, spawnedAt: clock.now()))
                systemRestartCount += 1
                lastSystemRestartAt = clock.now()
                manifest["tracks"]["system"]["restarts"] = .number(Double(systemRestartCount))
                let diedWith = h.exitStatus.flatMap { death.claim() ? $0 : nil }
                manifest["tracks"]["system"]["status"] = diedWith == nil ? "recording" : "failed"
                // From here an exit is the capture failing, not our restart.
                restartingSystem = false
                restartKillingSystem = false
                claimReleased = true
                return (true, diedWith)
            }
            guard outcome.published else {
                cxlog.warn("Abandoning system capture restart — the recording stopped while the replacement started")
                await stopWithTimeout(h, "replacement system")
                return RestartResult(restarted: false, reason: "the recording stopped mid-restart")
            }
            if let code = outcome.diedWith {
                cxlog.error("The replacement system capture exited as it started (code \(code))")
                handleUnexpectedSystemExit(code)
                return RestartResult(restarted: false, reason: "the replacement capture exited as it started (code \(code))")
            }
            cxlog.info("System capture restarted onto \(nextFile.lastPathComponent)")
            onSystemPartChange?(nextFile)
            return RestartResult(restarted: true, reason: nil, file: nextFile)
        } catch {
            cxlog.error("System capture restart failed: \(error)")
            markSystemFailedIfDead()
            warningCallback?("System audio stopped and could not be restarted: \(error)")
            return RestartResult(restarted: false, reason: "\(error)")
        }
    }

    func initialManifest(sessionId: String, startedAt: Double) -> JSONValue {
        func track(_ file: String, _ device: String, _ label: String) -> JSONValue {
            ["file": .string(file), "device": .string(device), "sampleRate": 16000, "channels": 1, "bitDepth": 16,
             "status": "recording", "size": 0, "label": .string(label)]
        }
        return [
            "version": 1,
            "sessionId": .string(sessionId),
            "mode": "dual",
            "captureMethod": .string(captureMethod ?? "sck"),
            "startTime": .string(Markers.isoString(Date(timeIntervalSince1970: startedAt / 1000))),
            "endTime": .null,
            "duration": 0,
            "tracks": ["system": track("system.wav", "ScreenCaptureKit", systemLabel), "mic": track("mic.wav", micDevice, micLabel)],
            "meetingContext": ["title": .string(meetingContext.title), "participants": .string(meetingContext.participants),
                               "agenda": .string(meetingContext.agenda)],
            "slides": ["enabled": .bool(slideCapture != nil), "status": .string(slideCapture != nil ? "starting" : "disabled"),
                       "reason": .null, "keyframes": 0],
            "callAudio": ["enabled": .bool(callCapture != nil), "status": .string(callCapture != nil ? "starting" : "disabled")],
            "processing": ["transcription": ["system": .null, "mic": .null, "merged": .null], "summarisation": .null, "obsidianExport": .null],
        ]
    }

    /// False if the manifest could not be written. At start that refuses the
    /// recording (invariant #2: the manifest drives everything downstream).
    @discardableResult
    func writeManifest() -> Bool {
        let (dir, m) = sync { (sessionDir, manifest) }
        guard let dir else { return false }
        let ok = JSONFile.write(m, to: join(dir, "manifest.json"))
        if !ok { cxlog.error("Could not write \(join(dir, "manifest.json"))") }
        return ok
    }

    /// Start dual-track recording.
    public func start(warningCallback: ((String) -> Void)? = nil) async throws -> DualStartResult {
        try sync {
            if isRecording || starting { throw CXNotesError("A recording is already running — stop it before starting another.") }
            starting = true
        }
        defer { sync { starting = false } }

        // Resolve system audio capture method (throws, invariant #1).
        let method = try await RecorderCore.resolveSystemCaptureMethod(helpers: helpers)
        // Resolved before anything is started (behaviour change from the JS,
        // which resolved sox after starting SCK): a missing sox can no longer
        // leave a capture running with nobody to stop it.
        let sox = try soxPath()
        cxlog.info("Microphone device: \(micDevice)")

        let recordingsDir = join(outputDir, "recordings")
        let timestamp = RecorderCore.sessionTimestamp(Date(timeIntervalSince1970: clock.now() / 1000))
        let dir = join(recordingsDir, "\(timestamp)_session")
        // The session directory and its manifest must exist before any capture
        // is spawned (as recorder.js did with mkdirSync + writeFileSync, which
        // throw): a recording that "starts" with nowhere to write records
        // nothing, and Stop would then report success (invariant #2).
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            throw CXNotesError("Could not create the session folder \(dir): \(error.localizedDescription)")
        }

        sync {
            self.warningCallback = warningCallback
            captureMethod = method
            sessionDir = dir
            systemFile = join(dir, "system.wav")
            micFile = join(dir, "mic.wav")
            manifest = initialManifest(sessionId: timestamp, startedAt: clock.now())
            stopping = false
            restartingSystem = false
            restartKillingSystem = false
            pendingSystemExit = nil
            systemRestartCount = 0
            lastSystemRestartAt = 0
            systemParts = [StitchPart(file: systemFile!, bytes: 0, stoppedAt: nil, spawnedAt: clock.now())]
        }
        guard writeManifest() else {
            sync { sessionDir = nil; manifest = .null }
            throw CXNotesError("Could not write the session manifest in \(dir) — check that the recordings folder is writable and the disk is not full.")
        }

        // Breadcrumbs that survive a force-off (gotcha #26).
        let trace = StartupTrace(sessionDir: dir)
        sync { self.trace = trace }
        trace.mark("manifest written")

        // System audio (16 kHz mono — whisper.cpp's native format).
        do {
            let (h, flag, death) = try spawnSystemCapture(systemFile!)
            sync { systemProcess = h; systemCapturing = flag; currentSystemDeath = death }
        } catch {
            cxlog.error("System capture process error: \(error)")
            sync { manifest["tracks"]["system"]["status"] = "error" }
            warningCallback?("System audio error: \(error)")
        }
        cxlog.info("System audio: ScreenCaptureKit")
        trace.mark("sck spawned pid=\(pidString(sync { systemProcess }))")

        // Poll until SCK produces audio. If it never does, WARN and keep going.
        let health = RecorderCore.watchSckStartup(
            getFilePath: { [weak self] in self?.sync { self?.systemFile } },
            isRecording: { [weak self] in self?.sync { self?.isRecording ?? false } ?? false },
            onNoAudio: { [weak self] in
                guard let self else { return }
                self.sync { self.manifest["tracks"]["system"]["status"] = "silent" }
                self.warn(RecorderCore.sckSilentWarning(self.outputDeviceName()))
            }, clock: clock)
        sync { sckHealthInterval = health }

        // Mic: always sox.
        let micIO = HelperIO(
            onStderrLine: { cxlog.info("mic sox stderr: \($0)") },
            onExit: { [weak self] code in
                guard let self else { return }
                self.sync {
                    // An exit while still starting counts too (see pendingSystemExit).
                    if self.isRecording || (self.starting && !self.stopping) {
                        cxlog.error("Mic sox exited unexpectedly: code=\(code)")
                        self.manifest["tracks"]["mic"]["status"] = "failed"
                    }
                }
            })
        do {
            let m = try micSpawner(sox, RecorderCore.micArguments(device: micDevice, micFile: micFile!), micIO)
            sync { micProcess = m }
        } catch {
            cxlog.error("Mic sox process error: \(error)")
            sync { manifest["tracks"]["mic"]["status"] = "error" }
            warningCallback?("Microphone error: \(error)")
        }
        trace.mark("sox spawned pid=\(pidString(sync { micProcess })) device=\(micDevice)")

        let (started, queuedExit): (Double, Int32?) = sync {
            isRecording = true
            startTime = clock.now()
            defer { pendingSystemExit = nil }
            return (startTime!, pendingSystemExit)
        }
        armStartupWatchdog(trace)
        // The capture died before the recording was live: handle it now, as it
        // would have been handled a moment later (restart per invariant #22).
        if let queuedExit { handleUnexpectedSystemExit(queuedExit) }

        // Slides start LAST and cannot fail the recording.
        if let slideCapture {
            var opts = slideOptions
            opts.startEpochMs = started
            let r = slideCapture.start(dir, options: opts, warningCallback: warningCallback)
            sync {
                manifest["slides"]["status"] = .string(r.status)
                manifest["slides"]["reason"] = r.reason.map(JSONValue.string) ?? .null
            }
        }
        // Call audio after everything else (invariant #26): it only reports,
        // so the worst case is the session exactly as it would have been.
        if let callCapture {
            let r = callCapture.start(dir, warningCallback: warningCallback)
            sync {
                manifest["callAudio"]["status"] = .string(r.status)
                manifest["callAudio"]["reason"] = r.reason.map(JSONValue.string) ?? .null
            }
        }

        trace.mark("start() returned")
        cxlog.info("Dual-track recording started in: \(dir)")
        return DualStartResult(sessionDir: dir, systemFile: systemFile!, micFile: micFile!, startTime: started, captureMethod: method)
    }

    func pid(of h: HelperHandle?) -> Int32? {
        guard let h else { return nil }
        if let p = h as? ProcessIdentified { return p.pid }
        // In-process capture: its "process" is ours. `sample` of the app still
        // names the blocked Core Audio call.
        return getpid()
    }

    func pidString(_ h: HelperHandle?) -> String { pid(of: h).map(String.init) ?? "undefined" }

    /// Give both tracks a deadline to open their devices (gotcha #26). Neither
    /// up by the deadline is the coreaudiod-hang signature: evidence is
    /// collected (every command time-boxed) and `onAudioSystemHang` is told.
    /// One track down alone is left to the existing per-track handling.
    func armStartupWatchdog(_ trace: StartupTrace,
                            collect: (@Sendable (String, [String: Int32?]) async -> HangEvidence?)? = nil,
                            timeoutMs: Double = StartupWatchdog.audioStartupTimeoutMs,
                            clock watchClock: RecordingClock? = nil) {
        let (sys, mic, flag) = sync { () -> (HelperHandle?, HelperHandle?, CaptureFlag) in
            startupWatchdog?.cancel()
            return (systemProcess, micProcess, systemCapturing)
        }
        let collector = collect ?? { dir, pids in await StartupWatchdog.collectHangEvidence(sessionDir: dir, helperPids: pids) }
        let w = StartupWatchdog.watchAudioStartup(
            isSystemUp: { sys != nil && flag.isSet },
            isMicUp: { [weak self] in self?.sync { self?.micFile }.map(FS.exists) ?? false },
            isRecording: { [weak self] in self?.sync { (self?.isRecording ?? false) && !(self?.stopping ?? true) } ?? false },
            onUp: { info in trace.mark("tracks up system=\(info.systemUp) mic=\(info.micUp)") },
            onHang: { [weak self] info in
                guard let self else { return }
                trace.mark("HANG: neither track opened after \(Int(info.waitedMs))ms")
                cxlog.error("[startup] audio system hang: neither track opened after \(Int(info.waitedMs))ms")
                let dir: String? = self.sync {
                    if !self.manifest.isNull {
                        self.manifest["startupHang"] = ["detectedAt": .string(Markers.isoString(Date())), "waitedMs": .number(info.waitedMs)]
                    }
                    return self.sessionDir
                }
                let pids: [String: Int32?] = ["sck-audio-capture": self.pid(of: sys), "sox": self.pid(of: mic)]
                Task {
                    let evidence = await collector(dir ?? NSTemporaryDirectory(), pids)
                    if let evidence {
                        trace.mark("evidence collected in \(evidence.dir)")
                        self.sync { if !self.manifest["startupHang"].isNull { self.manifest["startupHang"]["evidence"] = evidence.json } }
                    } else {
                        trace.mark("evidence failed")
                    }
                    self.onAudioSystemHang?(AudioHangInfo(systemUp: info.systemUp, micUp: info.micUp, waitedMs: info.waitedMs, evidence: evidence))
                }
            },
            timeoutMs: timeoutMs, clock: watchClock ?? clock)
        sync { startupWatchdog = w }
    }

    /// Stop dual-track recording.
    public func stop() async throws -> DualStopResult {
        let state = try sync { () -> (Double, HelperHandle?, HelperHandle?, CallCapturing?) in
            startupWatchdog?.cancel()
            trace?.mark("stop requested")
            guard isRecording else { throw CXNotesError("Nothing is being recorded right now") }
            let duration = clock.now() - (startTime ?? clock.now())
            // A system capture already dead when Stop arrives died on its own,
            // however late its callback is (sixth review, item 1).
            if let p = systemProcess, p.exitStatus != nil, !restartingSystem,
               manifest["tracks"]["system"]["status"].stringValue != "silent" {
                manifest["tracks"]["system"]["status"] = "failed"
            }
            isRecording = false
            // BEFORE the kills, so the system capture's exit reads as an
            // ordinary stop rather than a death that triggers a restart.
            stopping = true
            sckHealthInterval?.cancel(); sckHealthInterval = nil
            // The moment both tracks were told to stop — what the mic's first
            // sample is derived backwards from when placing call audio.
            stopRequestedAt = clock.now()
            return (duration, systemProcess, micProcess, callCapture)
        }
        let (duration, sys, mic, call) = state

        // The call tap is signalled alongside the tracks so its open segment
        // ends when they do. `stop()` always returns within a few seconds.
        let callStopping: Task<CallSummary, Never>? = call.map { c in Task { await c.stop() } }

        async let s: Void = stopWithTimeout(sys, "system")
        async let m: Void = stopWithTimeout(mic, "mic")
        _ = await (s, m)
        // Exit 1 from the system capture's stop: its teardown had not finished
        // (`teardownPending`). The audio may still be good, so the measured
        // status stands — but the manifest says the stop was not clean, and
        // the log says why (sixth review, item 4).
        if sys?.exitStatus == CaptureHelperKind.exitError {
            cxlog.warn("System capture did not stop cleanly (exit 1) — the WAV header was repaired from disk")
            sync { manifest["tracks"]["system"]["stopIncomplete"] = true }
        }
        // Small delay to let files flush.
        await clock.sleep(ms: RecorderCore.stopFlushMs)

        // Close out the final capture part before anything reads its size.
        sync {
            if var last = systemParts.last, last.stoppedAt == nil {
                last.stoppedAt = clock.now()
                AudioProcessing.repairWavHeader(last.file)
                last.bytes = FS.size(last.file) ?? 0
                systemParts[systemParts.count - 1] = last
            }
        }

        // Reassemble a restarted capture into one track. Failure is survivable
        // by construction: `system.wav` IS part one.
        if sync({ systemParts.count }) > 1 {
            let result = await stitchSystemParts()
            sync {
                manifest["tracks"]["system"]["parts"] = .array(systemParts.map {
                    ["file": .string($0.file.lastPathComponent), "bytes": .number(Double($0.bytes))]
                })
                manifest["tracks"]["system"]["stitched"] = .bool(result.stitched)
                if !result.stitched {
                    cxlog.warn("System part stitching failed (\(result.reason ?? "")) — keeping part 1 only")
                    manifest["tracks"]["system"]["stitchError"] = .string(result.reason ?? "")
                }
            }
        }

        // Mix in call audio (T206). Only a session whose tap heard sound has
        // anything to do; every other session leaves system.wav exactly as
        // ScreenCaptureKit wrote it. Before the system file is measured, so the
        // silence verdict sees the call.
        if let callStopping {
            let record = await finishCallAudio(await callStopping.value)
            sync { manifest["callAudio"] = record }
        }

        let (systemFile, micFile, dir) = sync { (self.systemFile!, self.micFile!, self.sessionDir!) }
        let systemSize = finaliseTrack("system", systemFile)
        let micSize = finaliseTrack("mic", micFile)

        // Stop slides and record what they caught. Never fatal.
        if let slideCapture = sync({ self.slideCapture }) {
            let summary = await slideCapture.stop(flushTimeout: SlideCaptureSession.stopFlushTimeout)
            sync {
                manifest["slides"] = ["enabled": true, "status": .string(summary.status),
                                      "reason": summary.reason.map(JSONValue.string) ?? .null,
                                      "keyframes": .number(Double(summary.keyframes)),
                                      "directory": summary.directory.map { .string($0.lastPathComponent) } ?? .null,
                                      "slides": .array(summary.slides.map(\.json)), "events": .array(summary.events)]
            }
            cxlog.info("  Slides: \(summary.keyframes) keyframes (\(summary.status))")
        }

        let finalManifest: JSONValue = sync {
            manifest["endTime"] = .string(Markers.isoString(Date(timeIntervalSince1970: clock.now() / 1000)))
            manifest["duration"] = .number(duration)
            return manifest
        }
        writeManifest()
        cxlog.info("Dual-track recording stopped. Duration: \(Int(jsRound(duration / 1000)))s")
        cxlog.info("  System: \(String(format: "%.2f", Double(systemSize) / 1_048_576)) MB (\(finalManifest["tracks"]["system"]["status"].stringValue ?? ""))")
        cxlog.info("  Mic: \(String(format: "%.2f", Double(micSize) / 1_048_576)) MB (\(finalManifest["tracks"]["mic"]["status"].stringValue ?? ""))")
        return DualStopResult(sessionDir: dir, systemFile: systemFile, micFile: micFile, duration: duration,
                              systemSize: systemSize, micSize: micSize, manifest: finalManifest)
    }

    /// Repair, size and measure a track; read the FILE rather than trust the
    /// bookkeeping (`resolveFinalTrackStatus`, gotcha #16). The scan stops at
    /// the first audible sample, so only a genuinely silent track is read through.
    func finaliseTrack(_ name: String, _ file: String) -> Int64 {
        guard FS.exists(file) else {
            sync { manifest["tracks"][name]["status"] = "missing" }
            return 0
        }
        AudioProcessing.repairWavHeader(file)
        let size = FS.size(file) ?? 0
        let peak = AudioProcessing.measureWavPeak(file)
        sync {
            manifest["tracks"][name]["size"] = .number(Double(size))
            manifest["tracks"][name]["status"] = .string(RecorderCore.resolveFinalTrackStatus(
                manifest["tracks"][name]["status"].stringValue, sizeBytes: size, measuredSilent: peak?.silent ?? false))
        }
        return size
    }

    /// Stop a capture with a 10 s grace before force-kill.
    func stopWithTimeout(_ proc: HelperHandle?, _ label: String) async {
        guard let proc else { return }
        proc.terminate()
        if await clock.waitForExit(proc, timeoutMs: RecorderCore.stopGraceMs) { return }
        cxlog.warn("\(label) process did not exit after 10s — sending SIGKILL")
        proc.forceKill()
        _ = await clock.waitForExit(proc, timeoutMs: RecorderCore.postKillSettleMs)
    }

    /// Move `replacement` into place as `system.wav`, preserving what was there.
    ///
    /// `system.wav` is part one, so it is stepped aside rather than overwritten
    /// — the parts are the only copy of the audio. The two renames are a pair:
    /// if the second fails the first is undone, because a session with the
    /// pre-restart audio at `system.wav` is the documented failure mode,
    /// whereas one with NO `system.wav` is a track reported as missing.
    func replaceSystemFileWith(_ replacement: String) throws {
        if let replaceSystemFileOverride { try replaceSystemFileOverride(replacement); return }
        let (dir, systemFile) = sync { (sessionDir!, self.systemFile!) }
        let partOne = join(dir, "system.part1.wav")
        let movedPartOne = FS.exists(systemFile)
        if movedPartOne {
            try renameFile(systemFile, partOne)
            sync { systemParts[0].file = partOne }
        }
        do {
            try renameFile(replacement, systemFile)
        } catch {
            if movedPartOne, (try? renameFile(partOne, systemFile)) != nil {
                sync { systemParts[0].file = systemFile }
            }
            throw error
        }
    }

    /// Reassemble the capture parts into one continuous `system.wav`, with a
    /// sox-generated silence pad for each gap (see `planStitch`). Parts are never
    /// deleted, whether this succeeds or fails — they are the only copy.
    func stitchSystemParts() async -> StitchResult {
        var scratch: [String] = []
        defer { for f in scratch { try? FileManager.default.removeItem(atPath: f) } }
        do {
            // Re-read every size at the last moment — part one's was recorded
            // before it was repaired, and a stale size skews every gap after it.
            let (parts, systemFile, dir): ([StitchPart], String, String) = sync {
                for i in systemParts.indices { systemParts[i].bytes = FS.size(systemParts[i].file) ?? 0 }
                return (systemParts, self.systemFile!, sessionDir!)
            }
            let usableIdx = parts.indices.filter { parts[$0].bytes > RecorderCore.wavHeaderBytes }
            if usableIdx.isEmpty { return StitchResult(stitched: false, reason: "no part holds any audio") }

            if usableIdx.count == 1 {
                // Only one part holds audio. If it is a LATER part, part one
                // never produced a byte and `system.wav` is an empty husk where
                // the pipeline will look; leaving it would discard the audio in
                // the very case the restart worked. Promote the survivor.
                let i = usableIdx[0]
                let survivor = parts[i]
                if survivor.file == systemFile { return StitchResult(stitched: false, reason: "only one part holds audio") }
                try replaceSystemFileWith(survivor.file)
                sync { systemParts[i].file = systemFile }
                cxlog.info("Only \(survivor.file.lastPathComponent) held audio — promoted to system.wav")
                return StitchResult(stitched: true, reason: "promoted the only part holding audio")
            }

            let usable = usableIdx.map { parts[$0] }
            let segments = RecorderCore.planStitch(usable)
            var inputs: [String] = []
            for (i, seg) in segments.enumerated() {
                switch seg {
                case .part(let file): inputs.append(file)
                case .pad(let ms):
                    let padFile = join(dir, "system.pad\(i).wav")
                    scratch.append(padFile)
                    try await runSox(RecorderCore.silenceArgs(padFile, ms: ms))
                    inputs.append(padFile)
                }
            }
            let stitchedFile = join(dir, "system.stitched.wav")
            try await runSox(inputs + [stitchedFile])
            // Replace only once sox has actually produced something.
            if (FS.size(stitchedFile) ?? 0) <= RecorderCore.wavHeaderBytes {
                return StitchResult(stitched: false, reason: "stitched file holds no audio")
            }
            try replaceSystemFileWith(stitchedFile)
            let pads = segments.compactMap { if case .pad(let ms) = $0 { return ms } else { return nil } }
            cxlog.info("Stitched \(usable.count) system parts into system.wav (\(pads.count) gap(s), \(String(format: "%.1f", pads.reduce(0, +) / 1000))s padded)")
            return StitchResult(stitched: true, reason: nil)
        } catch {
            return StitchResult(stitched: false, reason: (error as? CXNotesError)?.message ?? "\(error)")
        }
    }

    /// Record what the call tap caught and, if it caught a call, mix it into
    /// `system.wav` (invariant #26). Returns the manifest's `callAudio` record.
    func finishCallAudio(_ summary: CallSummary) async -> JSONValue {
        var record: JSONValue = [
            "enabled": true, "status": .string(summary.status), "reason": summary.reason.map(JSONValue.string) ?? .null,
            // Per session, so a Meet or Zoom recording that ever trips the tap
            // is visible here rather than assumed impossible.
            "segments": .array(summary.segments.map {
                ["file": .string($0.file), "startEpochMs": .number($0.startEpochMs), "endEpochMs": .number($0.endEpochMs),
                 "sampleRate": .number($0.sampleRate), "frames": .number($0.frames), "peak": .number($0.peak),
                 "endReason": .string($0.endReason)]
            }),
            "mixed": false,
        ]
        let (micFile, dir, systemFile, stopAt, start) = sync { (self.micFile!, sessionDir!, self.systemFile!, stopRequestedAt, startTime ?? 0) }
        let micBytes = FS.size(micFile) ?? 0
        let micAudioStartMs = micBytes > RecorderCore.wavHeaderBytes ? stopAt - RecorderCore.wavDurationMs(micBytes) : start

        let plan = CallCapture.planCallMix(segments: summary.segments, micAudioStartMs: micAudioStartMs)
        if plan.isEmpty { return record }

        for seg in plan { AudioProcessing.repairWavHeader(join(dir, seg.file)) }
        let result = await CallCapture.mixCallAudio(sessionDir: dir, systemFile: systemFile, plan: plan, runSox: runSox)
        record["mixed"] = .bool(result.mixed)
        record["mixedSegments"] = .array(plan.map {
            ["file": .string($0.file), "offsetMs": .number($0.offsetMs), "trimHeadMs": .number($0.trimHeadMs), "sampleRate": .number($0.sampleRate)]
        })
        if result.mixed {
            cxlog.info("  Call audio: mixed \(plan.count) segment(s) into system.wav (original kept as system.sck.wav)")
        } else {
            record["mixError"] = .string(result.reason ?? "")
            cxlog.warn("  Call audio: not mixed (\(result.reason ?? "")) — system.wav left as captured")
        }
        return record
    }

    /// A confirmed dead-signal verdict (the probe, or the inferred one): the
    /// system track is marked `silent`. Sticky (`STICKY_TRACK_STATUSES`): stop
    /// never relabels it `complete`, and only a successful restart — whose
    /// replacement may well be healthy — resets it to `recording` (main.js
    /// `confirmDeadSystemSignal`, gotcha #16).
    public func markSystemSilent() {
        sync {
            guard isRecording, !manifest.isNull else { return }
            manifest["tracks"]["system"]["status"] = "silent"
        }
    }

    public func getStatus() -> DualStatus? {
        sync {
            guard isRecording else { return nil }
            return DualStatus(isRecording: true, duration: clock.now() - (startTime ?? clock.now()), sessionDir: sessionDir,
                              systemStatus: manifest["tracks"]["system"]["status"].stringValue,
                              micStatus: manifest["tracks"]["mic"]["status"].stringValue)
        }
    }

    /// Force cleanup (emergency shutdown).
    public func cleanup() {
        let (sys, mic, call, slides): (HelperHandle?, HelperHandle?, CallCapturing?, SlideCapturing?) = sync {
            defer { isRecording = false }
            // Timers too: a startup watchdog or health check left armed would
            // fire into a recorder that no longer exists (second review, item 9).
            startupWatchdog?.cancel(); startupWatchdog = nil
            sckHealthInterval?.cancel(); sckHealthInterval = nil
            return isRecording ? (systemProcess, micProcess, callCapture, slideCapture) : (nil, nil, nil, nil)
        }
        sys?.forceKill()
        mic?.forceKill()
        call?.kill()
        slides?.kill()
    }
}
