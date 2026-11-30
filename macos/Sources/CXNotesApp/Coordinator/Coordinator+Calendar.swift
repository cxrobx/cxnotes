import Foundation
import CXNotesKit
import CXNotesFiling

extension Coordinator {
    // MARK: Banner mode

    /// Which banner UX a (possibly enriched) detection gets:
    ///   `confirm` — a calendar event AND the auto-template opt-in: one click
    ///               records with the templated context, zero typing;
    ///   `suggest` — "Take notes" opens the pre-record prompt to confirm/edit.
    /// Never auto-starts without an event or without the opt-in.
    public func decideBannerMode(_ calendarEvent: CalendarEvent?) -> String {
        (calendarEvent != nil && store.bool("calendarAutoTemplateEnabled")) ? "confirm" : "suggest"
    }

    // MARK: Detector + suggester

    /// Start the meeting detector if enabled and nothing is recording.
    func startMeetingDetectorIfEnabled() {
        guard store.bool("meetingDetectionEnabled"), !isRecordingActive(), let d = meetingDetector else { return }
        d.start()
    }

    /// Start the calendar suggester if enabled and nothing is recording.
    func startCalendarSuggesterIfEnabled() {
        guard store.bool("calendarSuggestionsEnabled"), !isRecordingActive(), let s = calendarSuggester else { return }
        s.start()
    }

    /// Build the detector and suggester. Called once at launch.
    public func initMeetingAndCalendar() {
        let registry = DismissalRegistry(store: store)
        dismissalRegistry = registry

        // The read/claim side of the handoff (invariant #12). The MCP server
        // stages into the same directory; the app only reads + claims.
        preparedMeetingStore = PreparedMeetingStore(paths: env.paths)

        // Always constructed, so settings:update can start it later even if the
        // feature was off at launch. Permission is not checked until first use.
        let suggester = CalendarSuggester(store: store, source: env.makeCalendarSource(store), dismissalRegistry: registry)
        suggester.onSuggestion { [weak self] suggestion in
            Task { @MainActor in self?.handleCalendarSuggestion(suggestion.event, fingerprint: suggestion.fingerprint) }
        }
        // The tray "Upcoming" section and the panel are fed by the same poll.
        suggester.onUpcoming { [weak self] list in
            Task { @MainActor in self?.handleUpcoming(list) }
        }
        calendarSuggester = suggester

        // Enricher: cache-first read with an on-demand fallback.
        let detector = MeetingDetector(dismissalRegistry: registry, enricher: { [weak suggester] in
            guard let suggester else { return nil }
            if let cached = suggester.getCurrentMeetingEventSync() { return cached }
            return await suggester.refreshCurrentEvent()
        })
        detector.onMeetingDetected { [weak self] detection in
            Task { @MainActor in
                self?.handleMeetingDetected(app: detection.app, displayName: detection.displayName,
                                            fingerprint: detection.fingerprint, calendarEvent: detection.calendarEvent)
            }
        }
        meetingDetector = detector

        if store.bool("meetingDetectionEnabled") { detector.start() }
        startCalendarSuggesterIfEnabled()
    }

    public func handleCalendarSuggestion(_ event: CalendarEvent, fingerprint: String) {
        guard !isRecordingActive() else { return }
        log("Calendar suggestion: \(event.title) (\(fingerprint))")
        createMeetingBanner(Detection(app: "calendar", displayName: event.title.isEmpty ? "Upcoming meeting" : event.title,
                                      fingerprint: fingerprint, calendarEvent: event, bannerMode: decideBannerMode(event)))
    }

    public func handleUpcoming(_ list: [CalendarEvent]) {
        // Ignore updates mid-recording (the section is hidden then anyway).
        guard !isRecordingActive() else { return }
        cachedUpcomingMeetings = list
        updateTrayMenu()
        pushPanelState(throttle: true)
    }

    public func handleMeetingDetected(app: String, displayName: String, fingerprint: String, calendarEvent: CalendarEvent?) {
        // Defensive: a recording may have started between polls.
        guard !isRecordingActive() else { return }
        log("Meeting detected: \(displayName) (\(fingerprint))")
        createMeetingBanner(Detection(app: app, displayName: displayName, fingerprint: fingerprint,
                                      calendarEvent: calendarEvent, bannerMode: decideBannerMode(calendarEvent)))
    }

    // MARK: Banner

    /// Show the banner. Auto-dismisses after 4 min — long enough to catch the
    /// pre-meeting prompt; the tray Upcoming list keeps the meeting one click
    /// away after that.
    func createMeetingBanner(_ detection: Detection) {
        if meetingBannerOpen { ui.closeMeetingBanner() }
        meetingBannerTimer?.cancel()
        currentDetection = detection
        let subtitle: String
        if detection.bannerMode == "confirm" {
            subtitle = "Record with the calendar details?"
        } else if detection.calendarEvent != nil {
            subtitle = "Take notes for this meeting?"
        } else {
            subtitle = "Meeting detected — take notes?"
        }
        ui.showMeetingBanner(MeetingBannerContext(app: detection.app, title: detection.displayName,
                                                  subtitle: subtitle, mode: detection.bannerMode))
        meetingBannerOpen = true
        meetingBannerTimer = scheduler.after(ms: Self.meetingBannerAutoHideMs) { [weak self] in
            guard let self else { return }
            self.meetingBannerTimer = nil
            guard self.meetingBannerOpen else { return }
            // Auto-dismissed: mark it seen so we don't re-prompt for it.
            self.recordDismissal(self.currentDetection)
            self.ui.closeMeetingBanner()
            self.meetingBannerOpen = false
        }
    }

    /// The ONE dismiss state (invariant #8): a calendar dismissal lives until
    /// the event ends; an app dismissal until the app's meeting ends.
    func recordDismissal(_ detection: Detection?) {
        guard let detection, let registry = dismissalRegistry, !detection.fingerprint.isEmpty else { return }
        if let end = detection.calendarEvent?.endTime, !end.isEmpty {
            registry.dismiss(detection.fingerprint, kind: .calendar, expiry: end)
        } else {
            registry.dismiss(detection.fingerprint, kind: .app)
        }
    }

    func closeMeetingBanner(dismiss: Bool) {
        meetingBannerTimer?.cancel()
        meetingBannerTimer = nil
        if dismiss { recordDismissal(currentDetection) }
        if meetingBannerOpen {
            ui.closeMeetingBanner()
            meetingBannerOpen = false
        }
    }

    // MARK: Banner actions

    /// `meeting:takeNotes` — stage the calendar seed BEFORE opening the
    /// pre-record prompt, so its first read is the enriched values.
    public func meetingTakeNotes() {
        if let event = currentDetection?.calendarEvent, let seed = MeetingTemplate.buildPreRecordSeed(from: event) {
            pendingPreRecordContext = MeetingContextDraft(title: seed.title, participants: seed.participants, agenda: seed.agenda)
        } else {
            pendingPreRecordContext = nil
        }
        // Dismissed, so it does not re-fire once the pre-record prompt closes.
        recordDismissal(currentDetection)
        closeMeetingBanner(dismiss: false)
        showPreRecordPopup()
    }

    /// `meeting:confirmRecord` — 1-click start with the fully-templated context.
    /// Only reachable from a `confirm` banner.
    @discardableResult
    public func meetingConfirmRecord() async -> Bool {
        guard let detection = currentDetection, let event = detection.calendarEvent,
              let rich = MeetingTemplate.buildMeetingContext(event) else {
            // Never a context-less recording: fall back to the take-notes prompt.
            closeMeetingBanner(dismiss: false)
            showPreRecordPopup()
            return false
        }
        recordDismissal(detection)
        claimPreparedMeeting(rich.occurrenceFingerprint)
        closeMeetingBanner(dismiss: false)
        await startRecordingWithContext(rich, trigger: "meeting-banner-confirm")
        return true
    }

    /// `meeting:dismiss`.
    public func meetingDismiss() { closeMeetingBanner(dismiss: true) }

    /// Claim any meeting the MCP server pre-staged for this occurrence: a
    /// best-effort atomic `.json → .applied`. Absence is fine.
    func claimPreparedMeeting(_ fingerprint: String?) {
        guard let store = preparedMeetingStore, let fp = fingerprint, !fp.isEmpty else { return }
        if store.claim(fp).ok { log("Claimed prepared meeting: \(fp)") }
    }

    /// Start from a tray / panel "Upcoming" click — mirrors the confirm banner
    /// exactly: rich context, the SAME dismissal registry (#8), the prepared
    /// claim (#12), then a prefilled start.
    public func startFromUpcoming(_ event: CalendarEvent) async {
        guard !isRecordingActive(), let rich = MeetingTemplate.buildMeetingContext(event) else { return }
        recordDismissal(Detection(app: "calendar", displayName: event.title, fingerprint: event.occurrenceFingerprint ?? "",
                                  calendarEvent: event, bannerMode: "confirm"))
        claimPreparedMeeting(rich.occurrenceFingerprint)
        // No stale items mid-record; repopulated on the next poll after stop.
        cachedUpcomingMeetings = []
        closeMeetingBanner(dismiss: false)
        await startRecordingWithContext(rich, trigger: "calendar-upcoming")
    }

    // MARK: Pre-record prompt

    /// Begin a recording from the tray: the pre-record prompt collects context.
    public func handleStartRecording() { showPreRecordPopup() }

    func showPreRecordPopup() {
        if ui.isPreRecordOpen { return }
        // Prefer the calendar seed staged by "Take notes".
        ui.showPreRecord(pendingPreRecordContext ?? storedMeetingContext)
    }

    /// `prerecord:start`.
    public func preRecordStart(_ draft: MeetingContextDraft) async {
        ui.closePreRecord()
        // Clear the staged seed so the next manual recording does not inherit it.
        pendingPreRecordContext = nil
        await startRecordingWithContext(CXNotesFiling.MeetingContext(title: draft.title, participants: draft.participants,
                                                                     agenda: draft.agenda), trigger: "manual")
    }

    /// `prerecord:cancel`.
    public func preRecordCancel() {
        ui.closePreRecord()
        pendingPreRecordContext = nil
    }
}
