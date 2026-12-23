import Foundation
import CXNotesKit
import CXNotesRecording
import CXNotesFiling

extension Coordinator {
    // MARK: Level monitor

    /// Start polling WAV files for audio levels, feeding the tray, the panel,
    /// the silence watcher and the signal watcher.
    func startLevelMonitor(isDual: Bool) {
        stopLevelMonitor()

        // The prolonged-silence watcher owns no timers; the poll drives it.
        if store.bool("silenceAutoStopEnabled") {
            armSilenceWatcher(isDual: isDual, minutes: SettingsSchema.clampSilenceMinutes(store.get("silenceAutoStopMinutes")))
        }

        // Per-track growth state, reset per session (and per TRACK whenever a
        // track is repointed — see `retargetSystemTrack`).
        trackGrowth = [:]
        speechGate = SpeechGate()
        longRecordingAskAtMs = Self.longRecordingMs

        // Is the audio actually audio? Every other check measures growth, and a
        // zero-filled WAV grows exactly like speech (gotcha #16). Only dual-track
        // has a second track to corroborate with (see SignalWatcher).
        systemSignalDead = false
        deadSignalVerdicts = 0
        captureVerification = nil
        levelHistory = [:]
        signalWatcher = SignalWatcher(mode: isDual ? .dual : .system, onDead: { [weak self] verdict in
            Task { @MainActor in self?.handleDeadSystemSignal(reason: verdict.reason, elapsedMs: verdict.elapsedMs) }
        })

        let monitor = env.makeLevelMonitor { [weak self] levels, peaks in
            DispatchQueue.main.async { self?.handleLevels(levels, peaks) }
        }
        levelMonitor = monitor
        if isDual, let dual = dualRecorder {
            if let f = dual.systemCaptureFile { monitor.addTrack("system", f) }
            if let f = dual.micFile { monitor.addTrack("mic", f) }
        } else if let single = recorder, let f = single.systemCaptureFile {
            monitor.addTrack("system", f)
        }
        monitor.start()
    }

    func armSilenceWatcher(isDual: Bool, minutes: Int) {
        silenceWatcher = SilenceWatcher(
            requiredSilenceMs: Double(minutes) * 60000, mode: isDual ? .dual : .system,
            resumeGuardMs: Self.promptChimeMs,
            onTrigger: { [weak self] in
                // The watcher fires from inside `handleLevels`, already on main.
                MainActor.assumeIsolated { self?.showSilencePrompt() }
            },
            onResume: { [weak self] in
                MainActor.assumeIsolated { self?.speechResumed() }
            },
            now: { [scheduler] in MainActor.assumeIsolated { scheduler.nowMs() } })
    }

    /// One level-monitor poll (the JS LevelMonitor callback body).
    public func handleLevels(_ levels: [String: Double], _ peaks: [String: Int?]) {
        guard levelMonitor != nil else { return }
        latestLevels = levels
        for (track, level) in levels {
            var h = levelHistory[track] ?? []
            h.append(level)
            if h.count > Self.levelHistoryLength { h.removeFirst(h.count - Self.levelHistoryLength) }
            levelHistory[track] = h
        }

        signalWatcher?.update(system: peaks["system"] ?? nil, mic: peaks["mic"] ?? nil)
        emit("recording:levels", .object(levels.mapValues { .number($0) }))

        if let active = liveRecorder, isRecordingActive() { updateTrayTitle(durationMs: active.durationMs()) }

        // Per-track health is computed every poll for the silence watcher, and
        // the panel reads the same map so a stalled capture is visible WHILE it
        // happens (gotchas #5/#6). Computed even with the watcher disabled.
        if let monitor = levelMonitor {
            latestTrackHealth = computeTrackHealth(tracks: monitor.trackPaths, trackGrowth: &trackGrowth,
                                                   now: scheduler.nowMs(), stallMs: SilenceDefaults.stallTimeoutMs,
                                                   readSize: { FS.size($0) })
            // A single stalled track no longer poisons the decision — silence
            // is judged over the live tracks only (invariant #10).
            if let watcher = silenceWatcher {
                checkForSpeech(levels, paths: monitor.trackPaths)
                watcher.update(levels: speechGate.levels(levels), trackHealth: latestTrackHealth)
            }
            if let active = liveRecorder, isRecordingActive() { checkLongRecording(durationMs: active.durationMs()) }
        }
        pushPanelState(throttle: true)
    }

    /// Every few seconds, ask whether the sound on a loud track is a voice
    /// (off the main thread). An answer about a file the track has since left,
    /// or about an earlier recording, is dropped.
    func checkForSpeech(_ levels: [String: Double], paths: [String: String]) {
        for track in speechGate.poll(levels: levels, now: scheduler.nowMs()) {
            guard let path = paths[track] else { speechGate.record(track, confidence: nil); continue }
            let generation = recordingGeneration
            let detect = env.speechConfidence
            Task { @MainActor [weak self] in
                let confidence = await detect(path)
                guard let self, self.recordingGeneration == generation, self.levelMonitor != nil else { return }
                let current = self.levelMonitor?.trackPaths[track] == path
                self.speechGate.record(track, confidence: current ? confidence : nil)
            }
        }
    }

    func stopLevelMonitor() {
        levelMonitor?.stop()
        levelMonitor = nil
        ui.setTrayTitle("")
        latestTrackHealth = [:]
        trackGrowth = [:]
        signalWatcher = nil
        systemSignalDead = false
        deadSignalVerdicts = 0
        captureVerification = nil
        // A stop from ANY trigger tears down an open silence prompt + timer.
        closeSilencePrompt(cancelTimer: true, resetWatcher: false)
        silenceWatcher = nil
    }

    /// Follow the system track onto the new file a restart just created
    /// (invariant #22). All three pieces of per-track state move together:
    ///   - the level monitor would still read the DEAD file;
    ///   - `trackGrowth` still holds the old size, and the replacement starts at
    ///     a 44-byte header — a healthy capture would read `unknown`, then
    ///     `ended` after 120 s;
    ///   - the signal watcher still carries the dead capture's silence and would
    ///     fire again within two polls, burning the restart budget.
    /// Shared by both restart triggers so the two cannot drift.
    public func retargetSystemTrack(_ file: String) {
        levelMonitor?.retargetTrack("system", file)
        trackGrowth.removeValue(forKey: "system")
        latestTrackHealth.removeValue(forKey: "system")
        speechGate.forget("system")
        signalWatcher?.rearm(requiredDeadMs: SignalWatcher.defaultEscalationMs)
        systemSignalDead = false
        pushPanelState()
    }

    // MARK: Capture verification (invariant #23)

    /// The file the system capture is writing RIGHT NOW.
    func activeSystemCaptureFile() -> String? {
        guard isRecordingActive() else { return nil }
        return liveRecorder?.systemCaptureFile
    }

    /// Wait until the capture is actually writing frames. Growth is the right
    /// signal here, even though growth is exactly what gotcha #16 condemns:
    /// "is this audio?" cannot be answered by growth, but "has the stream
    /// started?" can — and a zero-filled stream that HAS started is precisely
    /// what we want to probe.
    func waitForCaptureStream(_ filePath: String, timeoutMs: Double = Coordinator.captureStreamWaitMs,
                              pollMs: Double = Coordinator.captureStreamPollMs) async -> Bool {
        let deadline = scheduler.nowMs() + timeoutMs
        while true {
            guard isRecordingActive() else { return false }
            if (FS.size(filePath) ?? 0) > 44 { return true }
            if scheduler.nowMs() >= deadline { return false }
            await scheduler.sleep(ms: pollMs)
        }
    }

    /// What a probe is ABOUT: one recording, and the one part file that
    /// recording's system capture was writing when the probe began. A verdict
    /// acts only while both are still current — not on the next meeting, and
    /// not on the replacement part a restart moved the track onto
    /// (invariant #22; third review, items 6 and 7).
    struct ProbeTarget: Equatable {
        let generation: Int
        let file: String
    }

    func currentProbeTarget() -> ProbeTarget? {
        activeSystemCaptureFile().map { ProbeTarget(generation: recordingGeneration, file: $0) }
    }

    func isCurrent(_ target: ProbeTarget) -> Bool { currentProbeTarget() == target }

    /// Play the signature into the live capture and return the verdict.
    /// Serialised per recording: a probe makes an audible sound in somebody's
    /// meeting, and two overlapping ones could mask each other into a false
    /// "dead". The previous meeting's probe does not count — its verdict is
    /// discarded anyway, and letting it block left the next meeting's
    /// one-shot startup probe unrun.
    func probeSystemCapture(_ target: ProbeTarget, amplitude: Double = CaptureProbe.probeAmplitude) async -> CaptureVerdict? {
        guard isCurrent(target), probeInFlightGeneration != target.generation else { return nil }
        probeInFlightGeneration = target.generation
        defer { if probeInFlightGeneration == target.generation { probeInFlightGeneration = nil } }
        // A probe that cannot run never takes a recording with it: nil means no
        // verdict, which leaves the passive watcher exactly as it was.
        return await env.verifyCapture(target.file, amplitude)
    }

    /// Verify the capture immediately after a recording starts — in BOTH
    /// modes. Every system-audio loss on record was dead from the first second
    /// and discoverable in about two seconds by playing a sound and listening
    /// for it. A probe needs no corroboration (we make the sound), which closes
    /// single-track's coverage gap for the one question that matters most.
    public func verifyCaptureAtStart() async {
        guard let target = currentProbeTarget() else { return }
        // Every await below can outlive this recording, or this part file;
        // act only on our own.
        // Not ours any more. If it is still this recording and only the part
        // changed (the capture restarted onto a new file), say so rather than
        // leave the panel on "probing" for the rest of the meeting (fourth
        // review, item 4); a later probe answers for the new part.
        func stillOurs() -> Bool {
            if isCurrent(target) { return true }
            if target.generation == recordingGeneration, isRecordingActive(), captureVerification?.verdict == "probing" {
                captureVerification = CaptureVerdict(verdict: "inconclusive", confidence: "capture-restarted")
                pushPanelState()
            }
            return false
        }
        captureVerification = CaptureVerdict(verdict: "probing")
        pushPanelState()

        let streaming = await waitForCaptureStream(target.file)
        guard stillOurs() else { return }
        if !streaming {
            // No frames at all is `watchSckStartup`'s failure, with its own
            // message; saying nothing here keeps one problem to one message.
            captureVerification = CaptureVerdict(verdict: "inconclusive", confidence: "stream-never-started")
            pushPanelState()
            return
        }

        let first = await probeSystemCapture(target)
        guard stillOurs() else { return }
        guard var result = first else {
            // No verdict (the probe could not run). Never leave the panel on
            // "probing" for the rest of the meeting.
            captureVerification = CaptureVerdict(verdict: "inconclusive", confidence: "probe-unavailable")
            pushPanelState()
            return
        }

        // One confirming probe before we are willing to say "dead": a wrong,
        // alarming dialog in the first seconds of a real meeting teaches the
        // user to distrust every later warning, including the true ones.
        if result.verdict == "dead" {
            warn("First probe found nothing — confirming before raising the alarm.")
            let confirmation = await probeSystemCapture(target)
            guard stillOurs() else { return }
            if let c = confirmation, c.verdict != "dead" {
                log("Confirming probe disagreed (\(c.verdict)) — treating the capture as healthy.")
                result = c
            }
        }

        captureVerification = result
        switch result.verdict {
        case "alive":
            log("Capture verified at start (\(result.confidence ?? ""), peak \(result.peak.map(String.init) ?? "?")).")
            pushPanelState()
            return
        case "inconclusive":
            warn("Capture verification inconclusive: \(result.reason ?? "")")
            pushPanelState()
            return
        default:
            break
        }

        // Proven dead, twice, seconds in, with the meeting still ahead.
        error("SYSTEM CAPTURE DEAD AT START: \(result.reason ?? "")")
        systemSignalDead = true
        deadSignalVerdicts += 1
        dualRecorder.map { if $0.isRecording { $0.markSystemSilent() } }
        if let active = liveRecorder { updateTrayTitle(durationMs: active.durationMs()) }
        pushPanelState()

        showNotification("System audio is NOT being recorded",
                         "A test tone was played and nothing was captured. Only your microphone is being recorded.",
                         isError: true)
        Task { @MainActor [weak self] in await self?.showDeadCaptureDialog(result) }
    }

    /// The one interruption this feature is allowed to make. Deliberately NOT
    /// a retry prompt: the causes ever observed are system-level and survive
    /// restarting our own capture, and the one incident ever resolved was
    /// resolved by restarting Core Audio (gotcha #5, Cause B). It does not stop
    /// the recording either — half a conversation recorded knowingly beats none
    /// recorded helpfully.
    func showDeadCaptureDialog(_ result: CaptureVerdict) async {
        let detail = "CXNotes played a test tone through your speakers and ScreenCaptureKit recorded "
            + "digital silence, so the other side of this meeting is not being captured.\n\n"
            + "This is almost always Core Audio being wedged. The fix that has worked before, "
            + "in Terminal:\n\n    sudo killall coreaudiod\n\n"
            + "Audio will glitch for a second and every app carries on. Then stop and restart "
            + "this recording.\n\n"
            + "If that does not help, check System Settings > Privacy & Security > Screen "
            + "Recording, and that your output device is working.\n\n(\(result.reason ?? ""))"
        let response = await ui.alert(AlertSpec(style: .error, title: "System audio is not being captured",
                                                message: "Only your microphone is being recorded.", detail: detail,
                                                buttons: ["Keep Recording Anyway", "Stop Recording"]))
        if response == 1 { _ = await stopRecording("capture-check-dialog") }
    }

    /// A SignalWatcher verdict is a SUSPICION reached by inference. Before
    /// spending a restart or the user's attention on it, ask the capture.
    public func handleDeadSystemSignal(reason: String, elapsedMs: Double) {
        warn("Suspected dead system capture: \(reason) (after \(Int((elapsedMs / 1000).rounded()))s) — probing to confirm.")
        Task { @MainActor [weak self] in await self?.confirmDeadSystemSignal() }
    }

    /// Turn a suspicion into a fact, then act on it:
    ///   - the probe comes back → healthy; the silence was innocent. Dismissed.
    ///   - it does not, into a silent capture → proof; warn loudly on the FIRST
    ///     verdict rather than waiting out a second window.
    ///   - no usable verdict → the old behaviour: quiet first, loud on the
    ///     second. Losing the probe must never leave us worse off.
    public func confirmDeadSystemSignal() async {
        // The probe takes seconds; the recording it is about may have stopped
        // and another started, or a restart may have moved the track onto a
        // new part, by the time it answers. Act only on the part we probed.
        guard let target = currentProbeTarget() else { return }
        let generation = target.generation
        let result = await probeSystemCapture(target, amplitude: CaptureProbe.probeAmplitudeLive)
        guard isCurrent(target) else {
            warn("Discarding a capture probe verdict — the recording or part file it was about has been replaced.")
            return
        }
        captureVerification = result ?? captureVerification

        if let r = result, r.verdict == "alive" {
            log("Probe cleared the suspicion (\(r.confidence ?? "")) — capture is healthy.")
            systemSignalDead = false
            signalWatcher?.rearm(requiredDeadMs: SignalWatcher.defaultEscalationMs)
            pushPanelState()
            return
        }

        let proven = result?.verdict == "dead"
        systemSignalDead = true
        deadSignalVerdicts += 1
        warn(proven ? "Probe CONFIRMED the system capture is recording nothing."
                    : "Probe reached no verdict — falling back to the inferred one.")
        if let d = dualRecorder, d.isRecording { d.markSystemSilent() }

        // Proof earns an immediate interruption; inference still has to earn it.
        if proven || deadSignalVerdicts > 1 {
            showNotification("No system audio",
                             proven ? "A test tone was played and nothing was captured. Only your microphone is recording."
                                    : "The other side of this meeting is still not being recorded. Your microphone is fine.",
                             isError: true)
        }
        if let d = dualRecorder, d.isRecording { updateTrayTitle(durationMs: d.durationMs()) }
        pushPanelState()

        guard let dual = dualRecorder, dual.isRecording else { return }
        // The same capture method, in place — never a fallback (invariant #1).
        let restart = await dual.restartSystemCapture("no audio since the recording began", warning: { cxlog.warn($0) })
        // Only onto the recorder's CURRENT part: a newer restart may already
        // have moved on, and this (older) result must not point the monitor
        // back (fifth review, item 6).
        if restart.restarted, let file = restart.file, generation == recordingGeneration,
           dualRecorder?.systemCaptureFile == file {
            retargetSystemTrack(file)
        }
    }

    // MARK: Auto-stop prompt (invariant #10)

    /// "Nobody has spoken — stopping soon." Fired by the SilenceWatcher.
    func showSilencePrompt() {
        showAutoStopPrompt(.silence(minutes: SettingsSchema.clampSilenceMinutes(store.get("silenceAutoStopMinutes"))))
    }

    /// The backstop: whatever the silence watcher made of the audio (music left
    /// on, a noisy room, a bug), a recording this long is asked about. Behind
    /// the same switch as the silence prompt, and asked again after each "Keep".
    func checkLongRecording(durationMs: Double) {
        guard silenceWatcher != nil, durationMs >= longRecordingAskAtMs, autoStopPrompt == nil else { return }
        showAutoStopPrompt(.longRecording(hours: max(1, Int((durationMs / 3_600_000).rounded(.down)))))
    }

    /// Show the prompt and start the AUTHORITATIVE grace timer; the prompt's own
    /// countdown is cosmetic. Never stacks: whichever reason came first holds.
    func showAutoStopPrompt(_ reason: AutoStopReason) {
        guard isRecordingActive() else { return }
        guard !ui.isSilencePromptOpen else { return }
        let grace = Int(Self.silenceGraceMs / 1000)
        warn("[Silence] \(reason.logLine) — prompt shown; auto-stop in \(grace)s unless answered")
        autoStopPrompt = reason
        autoStopDeadline = scheduler.nowMs() + Self.silenceGraceMs
        ui.showSilencePrompt(reason, graceSeconds: grace)
        silenceGraceTimer?.cancel()
        // The stopRecording() in-flight guard covers the race with a click.
        silenceGraceTimer = scheduler.after(ms: Self.silenceGraceMs) { [weak self] in
            guard let self else { return }
            self.silenceGraceTimer = nil
            self.warn("[Silence] no answer to the prompt in \(grace)s — auto-stopping")
            Task { @MainActor in
                let r = await self.stopRecording(reason.stopReason)
                // Nobody was there to see it stop, so say so afterwards.
                if r.success { self.showNotification("Recording stopped and saved", reason.stoppedBecause) }
            }
        }
        pushPanelState()
    }

    /// Someone spoke while the prompt was up. That answers "is anyone there?",
    /// but not "should a recording this long go on?", which only a click does.
    func speechResumed() {
        if case .longRecording = autoStopPrompt { return }
        closeSilencePrompt(cancelTimer: true, resetWatcher: true)
    }

    /// The single dismissal path for the prompt.
    func closeSilencePrompt(cancelTimer: Bool = false, resetWatcher: Bool = false) {
        if cancelTimer {
            silenceGraceTimer?.cancel()
            silenceGraceTimer = nil
        }
        if ui.isSilencePromptOpen {
            ui.closeSilencePrompt()
            // Closing the window clears the timer in the JS 'closed' handler.
            silenceGraceTimer?.cancel()
            silenceGraceTimer = nil
        }
        autoStopPrompt = nil
        autoStopDeadline = nil
        if resetWatcher { silenceWatcher?.reset() }
    }

    /// `silence:keepRecording` — the prompt's "Keep recording".
    public func silenceKeepRecording() {
        log("[Silence] user chose to keep recording")
        if case .longRecording = autoStopPrompt, let ms = liveRecorder?.durationMs() {
            longRecordingAskAtMs = ms + Self.longRecordingMs
        }
        closeSilencePrompt(cancelTimer: true, resetWatcher: true)
    }

    /// `silence:stopNow` — cancel the timer first so it cannot race the stop.
    public func silenceStopNow() async {
        closeSilencePrompt(cancelTimer: true)
        _ = await stopRecording("silence-prompt-stop-now")
    }
}
