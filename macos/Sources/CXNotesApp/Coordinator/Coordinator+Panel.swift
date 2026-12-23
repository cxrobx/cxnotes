import Foundation
import CXNotesKit
import CXNotesRecording
import CXNotesFiling

extension Coordinator {
    // MARK: Tray

    /// Rebuild the tray menu (data from `TrayMenu`) and title for the current state.
    public func updateTrayMenu() {
        let isDualMode = recordingMode == "dual" && dualRecorder != nil
        let active = isDualMode ? dualRecorder : recorder
        let isRecording = (active?.isRecording ?? false) && isRecordingActive()
        let duration = isRecording ? (active?.durationMs() ?? 0) : 0
        ui.setTrayMenu(TrayMenu.build(TrayMenu.State(
            isRecording: isRecording, isDualMode: isDualMode, canRecord: dependenciesStatus.systemAudio,
            durationMs: duration, upcoming: cachedUpcomingMeetings, nowMs: scheduler.nowMs(),
            markerAccelerator: Self.markerShortcut)))
        updateTrayTitle(durationMs: isRecording ? duration : nil)
        pushPanelState(throttle: true)
    }

    /// Map a menu action onto its one guarded path (invariant #15).
    public func performTrayAction(_ action: TrayAction) async {
        switch action {
        case .startRecording: handleStartRecording()
        case .stopRecording: await handleStopRecording()
        case .dropMarker: dropMarker()
        case .startFromUpcoming(let event): await startFromUpcoming(event)
        case .showPanel: showMenubarPanel()
        case .openSettings: openSettingsWindow()
        case .openRecordingsFolder: openOutputSubdirectory("recordings")
        case .openProcessedFolder: openOutputSubdirectory("processed")
        case .refreshDependencies:
            _ = await checkDependencies()
            showNotification("Dependency check finished", "Details are in the log.")
        case .showDependencyStatus: await showDependencyStatus()
        case .runSetupScript: await runSetupScript()
        case .showStorageStats: showStorageStats()
        case .runCleanup: runCleanup()
        case .quit: env.quit()
        }
    }

    /// The menu-bar title beside the icon. Idle: empty. Recording: `⏺ 24:36`
    /// plus per-track level blocks, so a dead track (gotchas #5/#6) shows in place.
    func updateTrayTitle(durationMs: Double?) {
        ui.setTrayTitle(trayTitle(durationMs: durationMs))
    }

    public func trayTitle(durationMs: Double?) -> String {
        guard let durationMs else { return "" }
        let elapsed = TrayMenu.formatDuration(durationMs)
        // About to stop beats everything else the title could say.
        if let deadline = autoStopDeadline {
            return "🔇 Stopping in \(max(0, Int(((deadline - scheduler.nowMs()) / 1000).rounded(.up))))s"
        }
        // A dead capture REPLACES the title. The level blocks were already
        // there during all three lost meetings and nobody noticed — a bar at
        // zero looks like a quiet moment; text that says what is wrong cannot.
        if systemSignalDead { return "⚠️ NO SYSTEM AUDIO · \(elapsed)" }
        let sys = Self.levelToBar(latestLevels["system"] ?? 0)
        let bars = (dualRecorder?.isRecording ?? false) ? sys + Self.levelToBar(latestLevels["mic"] ?? 0) : sys
        return "⏺ \(elapsed) \(bars)"
    }

    static func levelToBar(_ level: Double) -> String {
        let idx = min(levelBlocks.count - 1, max(0, Int((level * Double(levelBlocks.count - 1)).rounded())))
        return levelBlocks[idx]
    }

    /// Reveal an output subdirectory, creating the structure first so Finder
    /// never opens on a path that does not exist yet.
    func openOutputSubdirectory(_ name: String) {
        RecordingFiles.ensureDirectoryStructure(outputDirectory)
        _ = ui.openPath(join(outputDirectory, name))
    }

    public func openSettingsWindow() { ui.openSettingsWindow() }

    // MARK: Panel

    /// Clicking the status item while the panel is open resigns it FIRST
    /// (closing it), so a naive toggle would re-open at once. A toggle landing
    /// right after a close is ignored, like every other status item.
    public func toggleMenubarPanel() {
        if ui.isPanelOpen {
            closeMenubarPanel()
            return
        }
        if scheduler.nowMs() - panelClosedAt < Self.panelReopenGuardMs { return }
        showMenubarPanel()
    }

    public func showMenubarPanel() { ui.showPanel(buildPanelState()) }

    public func closeMenubarPanel() {
        if ui.isPanelOpen {
            ui.closePanel()
            panelClosedAt = scheduler.nowMs()
        }
    }

    /// The panel resigned key (click-away dismissal, the popover convention).
    public func panelDidResign() {
        panelClosedAt = scheduler.nowMs()
        ui.closePanel()
    }

    /// Push a fresh snapshot into an open panel. Throttled — the level monitor
    /// polls every 150 ms and ~4 updates a second looks live.
    func pushPanelState(throttle: Bool = false) {
        guard ui.isPanelOpen else { return }
        if throttle {
            if panelPushTimer != nil { return }
            panelPushTimer = scheduler.after(ms: Self.panelPushIntervalMs) { [weak self] in
                guard let self else { return }
                self.panelPushTimer = nil
                if self.ui.isPanelOpen { self.ui.pushPanel(self.buildPanelState()) }
            }
            return
        }
        ui.pushPanel(buildPanelState())
    }

    /// The panel's entire data contract, from live state. Nothing placeholder.
    public func buildPanelState() -> PanelState {
        let useDual = recordingMode == "dual" && dualRecorder != nil
        var state = PanelState()
        state.mode = useDual ? "dual" : "system"
        state.calendarSource = store.string("calendarSource") ?? "auto"
        state.markers = activeMarkers
        state.alphas = .from(transparency: Glass.normaliseTransparency(store.get("windowTransparency")))
        state.dependencyWarning = dependencyWarning()
        state.processing = processingState["message"].stringValue

        if isRecordingActive(), let active = liveRecorder {
            let ctx = storedMeetingContext
            let isDual = active.isDual
            // `health` = is the FILE growing; `signal` = is it audio. The pair
            // that lost three meetings is live + silent (gotcha #16).
            func track(_ id: String, _ label: String, signal: String) -> PanelState.Track {
                PanelState.Track(id: id, label: label, level: latestLevels[id] ?? 0, history: levelHistory[id] ?? [],
                                 health: latestTrackHealth[id]?.rawValue ?? "live", signal: signal)
            }
            let sysSignal = systemSignalDead ? "silent" : "ok"
            var tracks = [track("system", store.string("systemLabel") ?? (isDual ? "Remote" : "System"), signal: sysSignal)]
            if isDual { tracks.append(track("mic", store.string("micLabel") ?? "Me", signal: "ok")) }
            state.recording = PanelState.Recording(
                mode: isDual ? "dual" : "system", durationMs: active.durationMs(), title: ctx.title,
                participants: ctx.participants, tracks: tracks, systemSignalDead: systemSignalDead,
                // What the probe KNOWS, kept apart from what the watcher inferred.
                captureVerdict: captureVerification?.verdict,
                silenceEnabled: store.bool("silenceAutoStopEnabled"),
                silenceMinutes: SettingsSchema.clampSilenceMinutes(store.get("silenceAutoStopMinutes")),
                silencePrompting: ui.isSilencePromptOpen)
        } else {
            state.upcoming = buildPanelUpcoming()
            state.recentNotes = buildPanelRecentNotes()
        }
        return state
    }

    func dependencyWarning() -> String? {
        guard dependenciesStatus.lastChecked != nil else { return nil }
        var missing: [String] = []
        if !dependenciesStatus.systemAudio { missing.append("system audio") }
        if !dependenciesStatus.sox { missing.append("sox") }
        if !dependenciesStatus.transcription { missing.append("transcription") }
        if !dependenciesStatus.codex { missing.append("AI summariser") }
        return missing.isEmpty ? nil : "Not ready: \(missing.joined(separator: ", ")) missing"
    }

    /// The suggester's cached events, in the panel's shape — the same list the
    /// tray menu renders, so the two can never disagree.
    func buildPanelUpcoming() -> [PanelState.Upcoming] {
        cachedUpcomingMeetings.prefix(4).map { ev in
            // The FULL list: truncation is the panel's decision.
            let names = ev.attendees.map { $0.name.isEmpty ? $0.email : $0.name }.filter { !$0.isEmpty }
            let who = names.isEmpty ? (ev.organizer?.name ?? "") : names.joined(separator: ", ")
            let agendaCount = (ev.notes ?? "").split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
            let source = ev.extras["source"]?.stringValue ?? ev.cxmailSource?.stringValue
            return PanelState.Upcoming(
                fingerprint: ev.occurrenceFingerprint ?? "", title: ev.title.isEmpty ? "Untitled meeting" : ev.title,
                startTime: ev.startDate ?? Date(), who: who,
                sourceLabel: source == "detected" ? "found in email" : (source == "ics" ? "invite" : ""),
                hasTemplate: store.bool("calendarAutoTemplateEnabled"), agendaCount: min(agendaCount, 9))
        }
    }

    /// The last few exported notes, from session manifests. `vaultFiling` says
    /// where each landed and whether it still waits in Inbox.
    func buildPanelRecentNotes() -> [PanelState.RecentNote] {
        let recordingsDir = join(outputDirectory, "recordings")
        guard FS.exists(recordingsDir) else { return [] }
        let sessions = FS.list(recordingsDir).filter { $0.hasSuffix("_session") }.sorted().reversed().prefix(12)
        var notes: [PanelState.RecentNote] = []
        for entry in sessions {
            if notes.count >= Self.panelRecentNotesLimit { break }
            // A single unreadable manifest must not blank the whole list.
            let sessionDir = join(recordingsDir, entry)
            guard let m = JSONFile.read(join(sessionDir, "manifest.json")),
                  let exported = m["processing"]["obsidianExport"].stringValue, !exported.isEmpty else { continue }
            let filing = m["processing"]["vaultFiling"]
            let destination = filing["destination"].stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "vault root"
            let summaryFailed = m["processing"]["summarisation"].stringValue.flatMap { detectPoisonedNote($0) }
            let title = m["meetingContext"]["title"].stringValue.flatMap { $0.isEmpty ? nil : $0 }
                ?? exported.lastPathComponent.deletingPathExtension
            notes.append(PanelState.RecentNote(
                title: title, path: exported, sessionDir: sessionDir, destination: destination,
                needsTriage: filing["method"].stringValue == "inbox", summaryFailed: summaryFailed,
                // Only offer Retry when the cheap path can actually run.
                canResummarise: summaryFailed != nil && reusableTranscriptFor(sessionDir) != nil,
                when: formatRelativeDay(JSDate.parse(m["startTime"].stringValue),
                                        now: Date(timeIntervalSince1970: scheduler.nowMs() / 1000))))
        }
        return notes
    }

    // MARK: Panel actions (each delegates to an existing guarded path)

    public func panelStartRecording() {
        closeMenubarPanel()
        handleStartRecording()
    }

    @discardableResult
    public func panelStopRecording() async -> StopOutcome {
        let result = await stopRecording("menubar-panel")
        pushPanelState()
        return result
    }

    @discardableResult
    public func panelRecordUpcoming(_ fingerprint: String) async -> Bool {
        let meeting = cachedUpcomingMeetings.first { $0.occurrenceFingerprint == fingerprint }
            ?? (fingerprint.isEmpty ? cachedUpcomingMeetings.first : nil)
        guard let meeting else { return false }
        closeMenubarPanel()
        await startFromUpcoming(meeting)
        return true
    }

    public func panelOpenPath(_ target: String) async {
        if target == "recordings" {
            RecordingFiles.ensureDirectoryStructure(outputDirectory)
            _ = ui.openPath(join(outputDirectory, "recordings"))
        } else if target == "vault" {
            guard let vault = getVaultDirectory() else { return }
            _ = ui.openPath(vault)
        } else if FS.exists(target) {
            await openArtefact(target)
        } else {
            return
        }
        closeMenubarPanel()
    }

    /// Re-summarise from the panel, where a bad note is actually noticed.
    @discardableResult
    public func panelResummarise(_ sessionDir: String) -> String? {
        guard FS.exists(sessionDir) else { return "Session not found" }
        guard let merged = reusableTranscriptFor(sessionDir) else { return "No transcript — reprocess from Settings" }
        closeMenubarPanel()
        Task { @MainActor [weak self] in await self?.resummariseSession(sessionDir, merged) }
        return nil
    }

    /// The note row's menu: the MODEL is decided here, because only this side
    /// can see the disk — each path is existence-checked and passed on only
    /// if real (invariant #15).
    public func noteMenuItems(sessionDir: String?, notePath: String?) -> [NoteMenuItem] {
        let liveSession = sessionDir.flatMap { FS.exists($0) ? $0 : nil }
        return NoteMenu.buildItems(notePath: notePath.flatMap { FS.exists($0) ? $0 : nil },
                                   transcriptPath: liveSession.flatMap { mergedTranscriptFor($0) },
                                   sessionDir: liveSession)
    }

    public func showNoteMenu(_ note: PanelState.RecentNote) {
        ui.showNoteMenu(noteMenuItems(sessionDir: note.sessionDir, notePath: note.path), for: note)
    }

    /// Perform one note-menu action. Every branch re-resolves its own path:
    /// the menu may have been open a while, and `delete` must never act on a
    /// path this side has not just checked.
    @discardableResult
    public func performNoteAction(_ action: String, sessionDir: String?, notePath: String?) async -> String? {
        guard NoteMenu.actions.contains(action) else { return "Unknown note action: \(action)" }
        // Close first: the delete confirm takes focus, and a popover closing
        // under it would yank the menu out from under the question.
        closeMenubarPanel()
        let liveSession = sessionDir.flatMap { FS.exists($0) ? $0 : nil }
        switch action {
        case "delete":
            guard let dir = liveSession else { return "Session not found" }
            await confirmAndDeleteSession(dir)
            return nil
        case "revealTranscript", "copyTranscriptPath":
            guard let transcript = liveSession.flatMap({ mergedTranscriptFor($0) }) else { return "Transcript not found" }
            // The Option variant: Finder's "Copy as Pathname".
            if action == "copyTranscriptPath" { ui.copyToClipboard(transcript) } else { ui.revealInFinder(transcript) }
            return nil
        default:
            guard let note = notePath, FS.exists(note) else { return "Note not found" }
            switch action {
            case "copyNotePath": ui.copyToClipboard(note)
            case "revealNote": ui.revealInFinder(note)
            default: await openArtefact(note)
            }
            return nil
        }
    }

    // MARK: Delete (to the Trash)

    /// Everything on disk for one session, resolved from the manifest (the
    /// processed dir is keyed on `sessionId`; the vault note may be anywhere).
    func collectSessionArtefacts(_ sessionDir: String) -> (sessionDir: String, processedDir: String?, vaultNote: String?, title: String)? {
        guard FS.exists(sessionDir) else { return nil }
        let m = JSONFile.read(join(sessionDir, "manifest.json")) ?? [:]
        var base = sessionDir.lastPathComponent
        if base.hasSuffix("_session") { base = String(base.dropLast("_session".count)) }
        let sessionId = m["sessionId"].stringValue ?? base
        let processed = join(outputDirectory, "processed", "\(sessionId)_session")
        let exported = m["processing"]["obsidianExport"].stringValue
        let title = m["meetingContext"]["title"].stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? sessionDir.lastPathComponent
        return (sessionDir, FS.exists(processed) ? processed : nil, exported.flatMap { FS.exists($0) ? $0 : nil }, title)
    }

    /// Confirm, then trash a session and its vault note. The dialog names the
    /// exact vault path — "delete" must never surprise anyone about which file
    /// leaves the vault. Everything goes to the Trash, so it can be undone.
    func confirmAndDeleteSession(_ sessionDir: String) async {
        guard let a = collectSessionArtefacts(sessionDir) else {
            _ = await ui.alert(AlertSpec(style: .error, message: "Session not found", detail: "It may already have been deleted."))
            return
        }
        let vault = getVaultDirectory()
        let vaultRelative = a.vaultNote.map { note -> String in
            guard let v = vault, note.hasPrefix(v + "/") else { return note }
            return String(note.dropFirst(v.count + 1))
        }
        var lines = ["• Session: \(a.sessionDir.lastPathComponent)", "   (audio, transcript, notes)"]
        if let rel = vaultRelative { lines.append("• Vault note: \(rel)") }
        lines += ["", "Both are moved to the Trash, so this can be undone."]
        let response = await ui.alert(AlertSpec(style: .warning, message: "Delete \"\(a.title)\"?",
                                                detail: lines.joined(separator: "\n"), buttons: ["Cancel", "Delete"]))
        guard response == 1 else { return }

        log("[Delete] user trashed a session from the menu-bar panel: \(a.sessionDir)")
        var trashed: [String] = []
        var failed: [String] = []
        // Each independently: one failure must not strand the rest.
        for target in [a.sessionDir, a.processedDir, a.vaultNote].compactMap({ $0 }) {
            do {
                try ui.moveToTrash(target)
                trashed.append(target)
                log("Moved to Trash: \(target)")
            } catch {
                failed.append(target)
                self.error("Failed to trash \(target): \(error.localizedDescription)")
            }
        }
        if failed.isEmpty {
            showNotification("Deleted", "\"\(a.title)\" moved to the Trash.")
        } else {
            showNotification("Delete Incomplete",
                             "Moved \(trashed.count) item(s) to Trash; \(failed.count) could not be deleted.", isError: true)
        }
        // Deliberately not broadcastComplete(): nothing finished processing.
        pushPanelState()
        emit("recordings:changed", ["completedPath": .null])
    }
}
