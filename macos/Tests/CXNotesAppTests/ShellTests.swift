import XCTest
import AppKit
@testable import CXNotesApp
import CXNotesKit
import CXNotesFiling

/// Banner mode + dismissals (#8), the panel (#15) and its anchor (gotcha #10),
/// the dependency check, and the startup-launch settings cases.
@MainActor
final class ShellTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    let event = CalendarEvent(id: "evt-1", occurrenceFingerprint: "evt-1|2099-01-01T10:00:00.000Z", title: "Atlas review",
                              startTime: "2099-01-01T10:00:00.000Z", endTime: "2099-01-01T11:00:00.000Z",
                              attendees: [CalendarAttendee(name: "Ada Example", email: "ada@example.com"),
                                          CalendarAttendee(name: "Me", email: "me@example.com", isCurrentUser: true)],
                              notes: "Budget\nTimeline")

    // MARK: Banner mode (ported from main.js decideBannerMode)

    func testBannerModeNeedsAnEventAndTheOptIn() {
        XCTAssertEqual(h.coordinator.decideBannerMode(nil), "suggest")
        XCTAssertEqual(h.coordinator.decideBannerMode(event), "suggest")
        h.store.set("calendarAutoTemplateEnabled", true)
        XCTAssertEqual(h.coordinator.decideBannerMode(event), "confirm")
        XCTAssertEqual(h.coordinator.decideBannerMode(nil), "suggest", "never auto-starts without an event")
    }

    func testDismissingABannerGoesThroughTheOneRegistry() {
        h.coordinator.initMeetingAndCalendar()
        h.coordinator.handleCalendarSuggestion(event, fingerprint: event.occurrenceFingerprint!)
        XCTAssertEqual(h.ui.banners.last?.mode, "suggest")
        h.coordinator.meetingDismiss()
        XCTAssertFalse(h.ui.bannerOpen)
        XCTAssertTrue(h.coordinator.dismissalRegistry!.isDismissed(event.occurrenceFingerprint))
    }

    func testBannerAutoHidesAndRecordsTheDismissal() {
        h.coordinator.initMeetingAndCalendar()
        h.coordinator.handleMeetingDetected(app: "zoom", displayName: "Zoom", fingerprint: "zoom|1", calendarEvent: nil)
        h.scheduler.advance(4 * 60 * 1000)
        XCTAssertFalse(h.ui.bannerOpen)
        XCTAssertTrue(h.coordinator.dismissalRegistry!.isDismissed("zoom|1"))
    }

    func testTakeNotesStagesTheCalendarSeed() {
        h.coordinator.initMeetingAndCalendar()
        h.coordinator.handleCalendarSuggestion(event, fingerprint: event.occurrenceFingerprint!)
        h.coordinator.meetingTakeNotes()
        XCTAssertEqual(h.ui.preRecordDrafts.last?.title, "Atlas review")
        XCTAssertEqual(h.ui.preRecordDrafts.last?.participants, "Ada Example", "self excluded")
        XCTAssertTrue(h.coordinator.dismissalRegistry!.isDismissed(event.occurrenceFingerprint))
    }

    func testConfirmWithoutAnEventFallsBackToThePrompt() async {
        h.coordinator.initMeetingAndCalendar()
        h.coordinator.handleMeetingDetected(app: "zoom", displayName: "Zoom", fingerprint: "zoom|2", calendarEvent: nil)
        let started = await h.coordinator.meetingConfirmRecord()
        XCTAssertFalse(started)
        XCTAssertTrue(h.ui.preRecordOpen)
        XCTAssertFalse(h.coordinator.isRecordingActive())
    }

    func testStartFromUpcomingClaimsThePreparedMeetingAndPrefills() async throws {
        h.coordinator.initMeetingAndCalendar()
        let prepared = PreparedMeetingStore(paths: AppPaths(home: h.root))
        XCTAssertTrue(prepared.prepare(["occurrenceFingerprint": .string(event.occurrenceFingerprint!), "title": "Atlas review",
                                        "expiresAt": "2099-01-01T00:00:00.000Z"]).ok)
        await h.coordinator.startFromUpcoming(event)
        XCTAssertTrue(h.coordinator.isRecordingActive())
        XCTAssertEqual(h.store.get("meetingContext")["title"].stringValue, "Atlas review")
        XCTAssertTrue(h.coordinator.dismissalRegistry!.isDismissed(event.occurrenceFingerprint))
        XCTAssertNil(prepared.getByFingerprint(event.occurrenceFingerprint), "claimed: .json → .applied (invariant #12)")
        let skeleton = FS.readText(join(h.dual!.sessionDir!, "meeting-skeleton.md")) ?? ""
        XCTAssertTrue(skeleton.contains("Ada Example"))
        // Mid-recording, a second upcoming click does nothing.
        await h.coordinator.startFromUpcoming(event)
        XCTAssertEqual(h.dual?.startCalls, 1)
    }

    // MARK: Panel

    func testPanelReopenGuardAfterABlurClose() {
        h.coordinator.toggleMenubarPanel()
        XCTAssertTrue(h.ui.panelOpen)
        // Clicking the icon resigns the panel FIRST, then the click toggles.
        h.coordinator.panelDidResign()
        h.coordinator.toggleMenubarPanel()
        XCTAssertFalse(h.ui.panelOpen, "the click right after a blur-close must not reopen")
        h.scheduler.advance(400)
        h.coordinator.toggleMenubarPanel()
        XCTAssertTrue(h.ui.panelOpen)
    }

    func testPanelStateWhileRecordingSeparatesHealthFromSignal() async {
        await h.startRecording(title: "Atlas")
        h.coordinator.systemSignalDead = true
        let s = h.coordinator.buildPanelState()
        XCTAssertEqual(s.recording?.title, "Atlas")
        XCTAssertEqual(s.recording?.tracks.map(\.id), ["system", "mic"])
        XCTAssertEqual(s.recording?.tracks.first?.health, "live")
        XCTAssertEqual(s.recording?.tracks.first?.signal, "silent")
        XCTAssertTrue(s.recentNotes.isEmpty)
    }

    func testIdlePanelListsRecentNotesWithFilingAndRetry() throws {
        let rec = join(h.root, "out", "recordings", "2026-01-02T09-00-00_session")
        FS.mkdirp(rec)
        let poisoned = join(rec, "notes.md")
        _ = FS.writeText("You've hit your usage limit. Try again later.", to: poisoned)
        let merged = join(rec, "merged_transcript.txt")
        _ = FS.writeText("[00:01] Remote: hello", to: merged)
        JSONFile.write(["startTime": "2026-01-02T09:00:00.000Z", "meetingContext": ["title": "Atlas"],
                        "processing": ["obsidianExport": "/vault/Inbox/Atlas.md", "summarisation": .string(poisoned),
                                       "vaultFiling": ["method": "inbox", "destination": "Inbox"],
                                       "transcription": ["merged": .string(merged)]]],
                       to: join(rec, "manifest.json"))
        let notes = h.coordinator.buildPanelState().recentNotes
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes[0].title, "Atlas")
        XCTAssertEqual(notes[0].destination, "Inbox")
        XCTAssertTrue(notes[0].needsTriage)
        XCTAssertNotNil(notes[0].summaryFailed)
        XCTAssertTrue(notes[0].canResummarise)
    }

    func testNoteMenuOnlyEnablesWhatIsOnDisk() {
        let items = h.coordinator.noteMenuItems(sessionDir: "/nope", notePath: "/nope.md")
        XCTAssertTrue(items.filter { !$0.isSeparator }.allSatisfy { !$0.enabled })
    }

    func testPanelAnchorFallsBackFromAnOffScreenStatusItem() {
        // Gotcha #10: an auto-hidden menu bar reported x = -9294.
        let screen = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let visible = NSRect(x: 0, y: 0, width: 1728, height: 1080)
        let o = PanelPlacement.origin(anchor: NSRect(x: -9294, y: 1090, width: 30, height: 24),
                                      panelSize: NSSize(width: 340, height: 460), screens: [screen],
                                      visibleFrames: [visible], cursor: NSPoint(x: 800, y: 500))
        XCTAssertEqual(o.x, 1728 - 340 - 8)
        XCTAssertGreaterThanOrEqual(o.y, 8)
        XCTAssertLessThanOrEqual(o.y + 460, 1080)
    }

    // MARK: Tray

    func testTrayMenuGatesStartOnSystemAudio() async {
        h.coordinator.updateTrayMenu()
        XCTAssertEqual(h.ui.trayMenu.first?.isEnabled, false)
        _ = await h.coordinator.checkDependencies(print: { _ in })
        h.coordinator.updateTrayMenu()
        XCTAssertEqual(h.ui.trayMenu.first?.isEnabled, true)
        XCTAssertEqual(h.coordinator.trayTitle(durationMs: nil), "")
    }

    // MARK: Dependencies (ported from dependencies.test.js's main.js case)

    func testSummarisationIsJudgedByEveryProviderNotCodexAndClaudeAlone() async {
        h.providers = ["codex": false, "claude": false, "ollama": true]
        let s = await h.coordinator.checkDependencies(print: { _ in })
        XCTAssertTrue(s.codex, "resolveSummariser(providerAvailability()) counts Ollama")
        h.providers = [:]
        let none = await h.coordinator.checkDependencies(print: { _ in })
        XCTAssertFalse(none.codex)
    }

    func testParakeetAloneCountsAsTranscription() async {
        let s = await h.coordinator.checkDependencies(print: { _ in })
        XCTAssertTrue(s.parakeet)
        XCTAssertFalse(s.whisper)
        XCTAssertTrue(s.transcription, "gotcha #18")
    }

    // MARK: Settings (ported from startupLaunch.test.js's IPC cases)

    func testSavingDuringARecordingUpdatesStartupWithoutReinitialising() async {
        await h.startRecording()
        let backend = AppBackend(coordinator: h.coordinator)
        let made = h.recordersMade.count
        let r = await backend.updateSettings(["launchAtStartup": true])
        XCTAssertEqual(r["success"].boolValue, true)
        XCTAssertEqual(r["launchAtStartupStatus"].stringValue, "enabled")
        XCTAssertEqual(h.loginItems.writes, [true])
        XCTAssertEqual(h.recordersMade.count, made)
    }

    func testAFailedRegistrationSavesNothing() async {
        h.isPackagedInstall = false
        let backend = AppBackend(coordinator: h.coordinator)
        let r = await backend.updateSettings(["launchAtStartup": true, "retentionDays": 30])
        XCTAssertEqual(r["success"].boolValue, false)
        XCTAssertEqual(h.store.get("retentionDays").intValue, 7)
    }

    func testASaveThatDoesNotReachTheDiskIsReportedAsAFailure() async {
        let backend = AppBackend(coordinator: h.coordinator)
        chmod(h.root, 0o500) // config.json's folder refuses the atomic write
        defer { chmod(h.root, 0o755) }
        let r = await backend.updateSettings(["retentionDays": 30])
        XCTAssertEqual(r["success"].boolValue, false, "settings:update must not claim a save that failed")
        XCTAssertNotNil(r["error"].stringValue)
        let reset = await backend.resetSettings()
        XCTAssertEqual(reset["success"].boolValue, false)
    }

    /// A reset applies the restored defaults to the running app, like a save.
    func testResetReappliesTheDefaultsToTheRunningApp() async {
        let backend = AppBackend(coordinator: h.coordinator)
        _ = await backend.updateSettings(["windowTransparency": 0.9])
        h.ui.glassApplied.removeAll()
        let r = await backend.resetSettings()
        XCTAssertEqual(r["success"].boolValue, true)
        XCTAssertEqual(h.ui.glassApplied.last ?? -1, SettingsStore.transparencyDefault, accuracy: 0.0001,
                       "the windows re-tint to the default dial without a relaunch")
    }

    func testRejectedValuesLeaveTheStoredOneAlone() async {
        let backend = AppBackend(coordinator: h.coordinator)
        _ = await backend.updateSettings(["calendarSource": "gmail", "slideCaptureEnabled": "yes", "retentionDays": 14])
        XCTAssertEqual(h.store.get("calendarSource").stringValue, "auto")
        XCTAssertEqual(h.store.get("slideCaptureEnabled").boolValue, false)
        XCTAssertEqual(h.store.get("retentionDays").intValue, 14)
    }

    func testSettingsGetReturnsEveryToggleTheWindowSaves() async {
        h.store.set("slideCaptureEnabled", true)
        let backend = AppBackend(coordinator: h.coordinator)
        let s = await backend.getSettings()
        // 2026-09-25: a missing key read as unchecked and was saved back false.
        XCTAssertEqual(s["slideCaptureEnabled"].boolValue, true)
        XCTAssertEqual(s["callCaptureEnabled"].boolValue, false)
        XCTAssertEqual(s["llmProvider"].stringValue, "auto")
        XCTAssertEqual(s["llmProviders"].arrayValue?.count, 3)
        XCTAssertNotNil(s["vaultStatus"].objectValue)
        XCTAssertNotNil(s["launchAtStartupAvailable"].boolValue)
    }

    func testResummariseWithoutATranscriptAsksForAFullReprocess() async {
        let dir = join(h.root, "out", "recordings", "2026-01-03T09-00-00_session")
        FS.mkdirp(dir)
        JSONFile.write(["processing": [:]], to: join(dir, "manifest.json"))
        let backend = AppBackend(coordinator: h.coordinator)
        let r = await backend.resummariseSession(dir)
        XCTAssertEqual(r["needsFullReprocess"].boolValue, true)
    }

    func testLLMOptionsAreReadFreshPerCall() {
        XCTAssertEqual(h.coordinator.llmOptions().provider, "auto")
        h.store.set("llmProvider", "ollama")
        h.store.set("llmProviderStrict", true)
        XCTAssertEqual(h.coordinator.llmOptions(), LLMOptions(provider: "ollama", strict: true))
    }

    func testSingleTrackNoteTitles() {
        XCTAssertEqual(Coordinator.buildSingleTrackNoteTitle("/x/2026-01-01_transcript.txt"), "2026-01-01")
        XCTAssertEqual(Coordinator.buildSingleTrackNoteTitle("/x/_notes.md"), "Meeting summary")
    }

    func testProcessingFailureIsRecordedOnTheManifest() async throws {
        let dir = join(h.root, "out", "recordings", "2026-01-04T09-00-00_session")
        FS.mkdirp(dir)
        JSONFile.write(["tracks": ["system": ["file": "system.wav"], "mic": ["file": "mic.wav"]]], to: join(dir, "manifest.json"))
        await h.coordinator.processSession(dir)
        let m = try XCTUnwrap(JSONFile.read(join(dir, "manifest.json")))
        XCTAssertEqual(m["processing"]["error"].stringValue, "no transcriber in tests")
        XCTAssertNotNil(m["processing"]["failedAt"].stringValue)
        XCTAssertEqual(h.ui.notifications.last?.title, "Processing Error")
    }
}

/// A manual Start opens the prompt with the meeting it most likely is.
@MainActor
final class ManualStartPrefillTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    func iso(_ offsetMinutes: Double) -> String {
        JSDate.isoString(Date(timeIntervalSince1970: (h.scheduler.now + offsetMinutes * 60_000) / 1000))
    }

    func testStartOpensWithTheMeetingAboutToBeginAndItsCopilotPrep() async {
        let start = iso(5)
        let event = CalendarEvent(id: "g", occurrenceFingerprint: "cxmail:uid-9:\(start)", title: "Pricing call",
                                  startTime: start, endTime: iso(35),
                                  attendees: [CalendarAttendee(name: "Ty Example", email: "ty@example.com"),
                                              CalendarAttendee(name: "me", email: "me@example.com", isCurrentUser: true)])
        h.coordinator.handleUpcoming([event])
        let staged = join(h.root, ".meeting-copilot", "staged")
        JSONFile.write(["version": 1, "id": "p", "title": "Ty pricing", "eventUid": "uid-9", "agenda": ["Tiers"]],
                       to: join(staged, "p.json"))
        await h.coordinator.handleStartRecording().value
        XCTAssertEqual(h.ui.preRecordDrafts.last, MeetingContextDraft(title: "Pricing call", participants: "Ty Example",
                                                                      agenda: "- Tiers"))
        // Cancelling clears it, so the next Start looks again rather than reusing it.
        h.coordinator.preRecordCancel()
        XCTAssertNil(h.coordinator.pendingPreRecordContext)
    }

    func testWithNoMeetingItFallsBackToTheLastSessionsContext() async {
        h.store.set("meetingContext", ["title": "Last time", "participants": "Ada", "agenda": ""])
        await h.coordinator.handleStartRecording().value
        XCTAssertEqual(h.ui.preRecordDrafts.last?.title, "Last time")
    }

    func testASecondPressWhileLookingUpOpensOnePrompt() async {
        let first = h.coordinator.handleStartRecording()
        let second = h.coordinator.handleStartRecording()
        await first.value; await second.value
        XCTAssertEqual(h.ui.preRecordDrafts.count, 1)
    }
}
