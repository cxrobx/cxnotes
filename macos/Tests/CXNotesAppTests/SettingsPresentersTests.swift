import XCTest
import CXNotesKit
@testable import CXNotesApp

/// Mirrors `renderer/presenters.test.js` (the HTML-escaping and markup cases
/// have no native counterpart: SwiftUI `Text` never interprets markup), plus
/// the string-building halves of app.js.
final class SettingsPresentersTests: XCTestCase {
    let rec = RecordingRow(filename: "2026-08-01_10-00-00_session",
                           filepath: "/out/recordings/2026-08-01_10-00-00_session",
                           size: 1_048_576, isDualTrack: true, transcribed: true, summarised: true,
                           canResummarise: true)

    func kinds(_ b: [RecordingBadge]) -> [String] { b.map(\.kind) }
    func kinds(_ a: [RecordingAction]) -> [String] { a.map(\.kind) }

    // MARK: file sizes

    func testFormatFileSizeScalesThroughTheUnits() {
        XCTAssertEqual(SettingsPresenters.formatFileSize(0), "0 B")
        XCTAssertEqual(SettingsPresenters.formatFileSize(512), "512 B")
        XCTAssertEqual(SettingsPresenters.formatFileSize(1024), "1 KB")
        XCTAssertEqual(SettingsPresenters.formatFileSize(1_048_576), "1 MB")
        XCTAssertEqual(SettingsPresenters.formatFileSize(1_073_741_824), "1 GB")
    }

    func testFormatFileSizeKeepsTwoDecimalPlaces() {
        XCTAssertEqual(SettingsPresenters.formatFileSize(1536), "1.5 KB")
        XCTAssertEqual(SettingsPresenters.formatFileSize(1_234_567), "1.18 MB")
    }

    func testFormatFileSizeClampsRatherThanPrintingAnUndefinedUnit() {
        XCTAssertTrue(SettingsPresenters.formatFileSize(pow(1024, 5)).hasSuffix(" GB"))
    }

    // MARK: which row is processing

    func testNothingIsProcessingWhenNoPathIsSet() {
        XCTAssertFalse(SettingsPresenters.isRowProcessing(rec, nil))
    }

    func testAnExactFilepathMatchMarksTheRow() {
        XCTAssertTrue(SettingsPresenters.isRowProcessing(rec, rec.filepath))
    }

    func testAPathInsideTheSessionAlsoMatchesViaTheFilename() {
        XCTAssertTrue(SettingsPresenters.isRowProcessing(rec, "/out/recordings/2026-08-01_10-00-00_session/system.wav"))
    }

    func testAnUnrelatedPathDoesNotMarkTheRow() {
        XCTAssertFalse(SettingsPresenters.isRowProcessing(rec, "/out/recordings/2026-07-04_09-00-00_session"))
    }

    // MARK: badges

    func testAHealthySessionShowsTranscribedAndSummarised() {
        XCTAssertEqual(kinds(SettingsPresenters.recordingBadges(rec, isProcessing: false)), ["transcribed", "summarised"])
    }

    func testDualTrackIsNeverAnnouncedAsABadge() {
        for dual in [true, false] {
            var r = rec; r.isDualTrack = dual
            XCTAssertFalse(kinds(SettingsPresenters.recordingBadges(r, isProcessing: false)).contains("dual"))
        }
    }

    func testAnUntranscribedRecordingIsBadgedAsSuch() {
        var r = rec; r.transcribed = false; r.summarised = false
        XCTAssertEqual(kinds(SettingsPresenters.recordingBadges(r, isProcessing: false)), ["untranscribed"])
    }

    func testProcessingReplacesTheTranscriptionBadge() {
        let k = kinds(SettingsPresenters.recordingBadges(rec, isProcessing: true))
        XCTAssertTrue(k.contains("processing"))
        XCTAssertFalse(k.contains("transcribed"), "one status badge at a time")
    }

    func testAPoisonedSummaryIsNotShownAsSummarised() {
        // gotcha #12: a provider limit notice written as the summary reads as
        // finished work everywhere else.
        var r = rec; r.summaryFailed = "You've hit your session limit"; r.summaryFailedFlag = true
        let b = SettingsPresenters.recordingBadges(r, isProcessing: false)
        XCTAssertTrue(kinds(b).contains("summary-failed"))
        XCTAssertFalse(kinds(b).contains("summarised"))
        XCTAssertEqual(b.first { $0.kind == "summary-failed" }?.title, "You've hit your session limit")
    }

    func testABareTrueSummaryFailedStillCountsAsFailed() {
        let r = RecordingRow(json: ["filename": "x_session", "filepath": "/x_session", "transcribed": true,
                                    "summarised": true, "summaryFailed": true])
        let b = SettingsPresenters.recordingBadges(r, isProcessing: false)
        XCTAssertEqual(kinds(b), ["transcribed", "summary-failed"])
        XCTAssertNil(b[1].title)
    }

    func testAProcessingErrorBadgeCarriesTheMessageAsItsTitle() {
        var r = rec; r.processingError = "whisper exited 1"
        XCTAssertEqual(SettingsPresenters.recordingBadges(r, isProcessing: false).first { $0.kind == "error" }?.title,
                       "whisper exited 1")
    }

    func testASilentSystemTrackGetsItsOwnBadge() {
        var r = rec; r.systemSilent = true
        let b = SettingsPresenters.recordingBadges(r, isProcessing: false)
        XCTAssertEqual(kinds(b), ["transcribed", "summarised", "system-silent"])
        let silent = b.first { $0.kind == "system-silent" }!
        XCTAssertEqual(silent.style, .error, "it is an error, not a warning")
        XCTAssertTrue(silent.title!.lowercased().contains("only has your side"))
    }

    func testAHealthyRecordingCarriesNoSilentBadge() {
        XCTAssertFalse(kinds(SettingsPresenters.recordingBadges(rec, isProcessing: false)).contains("system-silent"))
    }

    func testASilentTrackAndAPoisonedSummaryAreReportedIndependently() {
        var r = rec; r.systemSilent = true; r.summaryFailed = "session limit reached"; r.summaryFailedFlag = true
        let k = kinds(SettingsPresenters.recordingBadges(r, isProcessing: false))
        XCTAssertTrue(k.contains("system-silent"))
        XCTAssertTrue(k.contains("summary-failed"))
        XCTAssertFalse(k.contains("summarised"))
    }

    // MARK: actions

    func testATranscribedSessionOffersOpenResummariseReprocessDelete() {
        XCTAssertEqual(kinds(SettingsPresenters.recordingActions(rec, index: 0)),
                       ["open", "resummarise", "reprocess", "delete"])
    }

    func testAnUntranscribedRecordingGainsTheProcessButton() {
        var r = rec; r.transcribed = false
        XCTAssertTrue(kinds(SettingsPresenters.recordingActions(r, index: 0)).contains("process"))
    }

    func testReprocessIsOfferedForAnySession() {
        XCTAssertTrue(kinds(SettingsPresenters.recordingActions(rec, index: 0)).contains("reprocess"))
    }

    func testResummariseAppearsOnlyWhenATranscriptSurvives() {
        var r = rec; r.canResummarise = false
        let k = kinds(SettingsPresenters.recordingActions(r, index: 0))
        XCTAssertFalse(k.contains("resummarise"))
        XCTAssertTrue(k.contains("reprocess"), "the full reprocess is still available")
    }

    func testASingleTrackRecordingGetsNeitherSessionOnlyAction() {
        var r = rec; r.isDualTrack = false
        let k = kinds(SettingsPresenters.recordingActions(r, index: 0))
        XCTAssertFalse(k.contains("reprocess"))
        XCTAssertFalse(k.contains("resummarise"))
    }

    func testActionIdsAreIndexed() {
        XCTAssertEqual(SettingsPresenters.recordingActions(rec, index: 7).map(\.id),
                       ["open-7", "resummarise-7", "reprocess-7", "delete-7"])
    }

    func testDeleteIsTheOnlyDestructiveAction() {
        XCTAssertEqual(SettingsPresenters.recordingActions(rec, index: 0).filter(\.danger).map(\.kind), ["delete"])
    }

    // MARK: row parsing

    func testRowParsesTheFilesListShape() {
        let r = RecordingRow(json: ["filename": "a_session", "filepath": "/r/a_session", "size": 2048,
                                    "created": "2026-08-01T10:00:00.000Z", "isDualTrack": true,
                                    "transcribed": false, "summarised": false, "summaryFailed": .null,
                                    "processingError": .null, "systemSilent": false, "canResummarise": false])
        XCTAssertEqual(r.size, 2048)
        XCTAssertEqual(r.created, Date(timeIntervalSince1970: 1_785_578_400))
        XCTAssertFalse(r.summaryFailedFlag)
        XCTAssertNil(r.processingError)
        XCTAssertEqual(RecordingRow(json: ["created": 1_000]).created, Date(timeIntervalSince1970: 1))
    }

    // MARK: toasts

    func testEveryToastKindHasAnIconATitleAndADuration() {
        for (name, kind) in SettingsPresenters.toastKinds {
            XCTAssertFalse(kind.icon.isEmpty, name)
            XCTAssertFalse(kind.title.isEmpty, name)
            XCTAssertGreaterThan(kind.duration, 0, name)
        }
    }

    func testErrorsLingerLongerThanEveryOtherKind() {
        let error = SettingsPresenters.toastKinds["error"]!.duration
        for (name, kind) in SettingsPresenters.toastKinds where name != "error" {
            XCTAssertGreaterThan(error, kind.duration, name)
        }
    }

    func testAnUnknownToastKindFallsBackToInfo() {
        XCTAssertEqual(SettingsPresenters.toastKind("banana"), SettingsPresenters.toastKinds["info"])
    }

    // MARK: app.js renderers

    func testVaultStatusHasThreeStates() {
        XCTAssertFalse(SettingsPresenters.vaultStatusNote(nil).isWarning)
        XCTAssertTrue(SettingsPresenters.vaultStatusNote(["path": .null]).text.hasPrefix("No vault set"))
        let missing = SettingsPresenters.vaultStatusNote(["path": "/v", "exists": false])
        XCTAssertTrue(missing.isWarning); XCTAssertTrue(missing.text.contains("does not exist yet"))
        let plain = SettingsPresenters.vaultStatusNote(["path": "/v", "exists": true, "isObsidianVault": false])
        XCTAssertTrue(plain.isWarning); XCTAssertTrue(plain.text.contains("No .obsidian"))
        XCTAssertEqual(SettingsPresenters.vaultStatusNote(["path": "/v", "exists": true, "isObsidianVault": true]),
                       FieldNote("Obsidian vault detected."))
    }

    let providers = [
        LLMProviderInfo(id: "alpha", label: "Alpha", kind: "cloud", defaultModel: "a-1", install: "Install Alpha.", available: true),
        LLMProviderInfo(id: "beta", label: "Beta", kind: "cloud", defaultModel: "b-1", install: "Install Beta.", available: false),
        LLMProviderInfo(id: "gamma", label: "Gamma", kind: "local", defaultModel: "g-1", install: "Install Gamma.", available: true),
    ]

    func testProviderOptionsComeFromTheShippedList() {
        let opts = SettingsPresenters.providerOptions(providers)
        XCTAssertEqual(opts.map(\.value), ["auto", "alpha", "beta", "gamma"])
        XCTAssertEqual(opts[0].label, "Automatic (Alpha → Gamma)")
        XCTAssertEqual(opts[2].label, "Beta — not installed")
        XCTAssertEqual(SettingsPresenters.providerOptions([]).map(\.label), ["Automatic (none installed)"])
    }

    func testProviderStatusExplainsTheChoice() {
        func note(_ c: String, _ s: Bool = false, _ p: [LLMProviderInfo]? = nil) -> FieldNote? {
            SettingsPresenters.llmProviderStatus(choice: c, strict: s, providers: p ?? providers)
        }
        XCTAssertEqual(note("auto"), FieldNote("Tries Alpha, then Gamma."))
        XCTAssertEqual(note("auto", false, [])?.isWarning, true)
        XCTAssertEqual(note("beta"), FieldNote("Beta is not installed. Install Beta.", isWarning: true))
        XCTAssertEqual(note("alpha"), FieldNote("Sends the transcript to your own account. Falls back to Gamma if it fails."))
        XCTAssertEqual(note("gamma", true),
                       FieldNote("Runs on this machine — the transcript never leaves it. No fallback: if Gamma fails, no summary is written."))
        XCTAssertEqual(note("alpha", false, [providers[0]]),
                       FieldNote("Sends the transcript to your own account. No other provider installed, so there is no fallback."))
        XCTAssertNil(note("unknown"))
    }

    func testStartupStatusText() {
        XCTAssertEqual(SettingsPresenters.startupStatusText(["launchAtStartupError": "Boom"]), "Boom")
        XCTAssertTrue(SettingsPresenters.startupStatusText(["launchAtStartupStatus": "requires-approval"]).hasPrefix("Approval needed"))
        XCTAssertTrue(SettingsPresenters.startupStatusText(["launchAtStartupStatus": "not-found"]).hasPrefix("macOS could not find"))
        XCTAssertEqual(SettingsPresenters.startupStatusText(["launchAtStartup": true, "launchAtStartupError": ""]),
                       "CXNotes will be ready in the menu bar when you sign in.")
        XCTAssertEqual(SettingsPresenters.startupStatusText(["launchAtStartup": false]),
                       "CXNotes will start when you open it yourself.")
    }

    func testCalendarPermissionStates() {
        XCTAssertEqual(SettingsPresenters.calendarPermission("granted"),
                       CalendarPermissionView(label: "Status: granted", showRequest: false, showPrivacy: false))
        let denied = SettingsPresenters.calendarPermission("denied")
        XCTAssertFalse(denied.showRequest); XCTAssertTrue(denied.showPrivacy)
        let unknown = SettingsPresenters.calendarPermission("not-determined")
        XCTAssertTrue(unknown.showRequest); XCTAssertFalse(unknown.showPrivacy)
    }

    func testDependencyStatusAndFocusRecheck() {
        XCTAssertEqual(SettingsPresenters.dependencyStatus(nil), .loading)
        XCTAssertEqual(SettingsPresenters.dependencyStatus(.null), .loading)
        XCTAssertEqual(SettingsPresenters.dependencyStatus(true), .ready)
        XCTAssertEqual(SettingsPresenters.dependencyStatus(false), .error)
        XCTAssertTrue(SettingsPresenters.shouldRecheckDependencies(["sox": true, "mic": false]))
        XCTAssertFalse(SettingsPresenters.shouldRecheckDependencies(["sox": true, "mic": true]))
        XCTAssertFalse(SettingsPresenters.shouldRecheckDependencies(nil))
    }

    func testPreflightMapping() {
        let checks = SettingsPresenters.preflightChecks([
            ["name": "sox", "pass": true, "message": "sox is installed and available"],
            ["name": "System Audio", "pass": false, "message": "Screen Recording permission required."],
        ])
        XCTAssertEqual(checks?.map(\.pass), [true, false])
        XCTAssertEqual(checks?[1].name, "System Audio")
        XCTAssertNil(SettingsPresenters.preflightChecks(["error": "boom"]))
    }

    func testMicDeviceFilterHidesVirtualDevices() {
        let d = SettingsPresenters.visibleDevices([
            ["name": "Studio Mic", "channels": 2, "isDefault": true],
            ["name": "ZoomAudioDevice", "channels": 2, "isDefault": false],
            ["name": "Loopback Audio 2", "channels": 2, "isDefault": false],
        ])
        XCTAssertEqual(d.map(\.name), ["Studio Mic"])
        XCTAssertEqual(SettingsPresenters.deviceLabel(d[0]), "Studio Mic (2ch, default)")
    }

    func testSmallFormatters() {
        XCTAssertEqual(SettingsPresenters.retentionLabel(1), "1 day")
        XCTAssertEqual(SettingsPresenters.retentionLabel(7), "7 days")
        XCTAssertEqual(SettingsPresenters.meterLevel(0.5), .normal)
        XCTAssertEqual(SettingsPresenters.meterLevel(0.7), .medium)
        XCTAssertEqual(SettingsPresenters.meterLevel(0.9), .hot)
        XCTAssertEqual(SettingsPresenters.timerText(elapsedSeconds: 125), "02:05")
        XCTAssertEqual(SettingsPresenters.companionProviderName("meeting-copilot"), "Meeting Copilot")
    }

    func testJSCoercions() {
        XCTAssertEqual(SettingsPresenters.jsParseInt(" 12abc"), 12)
        XCTAssertNil(SettingsPresenters.jsParseInt("abc"))
        XCTAssertEqual(SettingsPresenters.clampedInt("abc", lo: 1, hi: 60, fallback: 5), 5)
        XCTAssertEqual(SettingsPresenters.clampedInt("0", lo: 1, hi: 60, fallback: 5), 5, "`|| 5` treats 0 as missing")
        XCTAssertEqual(SettingsPresenters.clampedInt("99", lo: 1, hi: 60, fallback: 5), 60)
        XCTAssertEqual(SettingsPresenters.denylist(from: " Lunch \n\nGym\n  "), ["Lunch", "Gym"])
    }
}

final class DependencyRecheckTests: XCTestCase {
    /// A Parakeet-only Mac reports whisper:false; that must not trigger a
    /// blocking re-check on every focus — only the five displayed rows count.
    func testOneTranscriberMissingDoesNotTriggerARecheck() {
        let parakeetOnly: JSONValue = ["sox": true, "parakeet": true, "whisper": false, "transcription": true,
                                       "codex": true, "systemAudio": true, "mic": true]
        XCTAssertFalse(SettingsPresenters.shouldRecheckDependencies(parakeetOnly))
        var missingMic = parakeetOnly
        missingMic["mic"] = false
        XCTAssertTrue(SettingsPresenters.shouldRecheckDependencies(missingMic))
    }
}
