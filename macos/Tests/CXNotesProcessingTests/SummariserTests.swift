import CXNotesKit
import Foundation
import XCTest
@testable import CXNotesProcessing

/// Port of `services/summariser.test.js` — export paths, provider-failure
/// detection (gotcha #12) and the vault filename convention (invariant #25).
final class SummariserTests: XCTestCase {
    let profile = Fixtures.profile

    func makeFixture() -> (root: String, vaultDir: String, notesPath: String) {
        let root = makeTempDir("n4c-export-")
        let vaultDir = join(root, "vault")
        FS.mkdirp(vaultDir)
        let notesPath = join(root, "notes.md")
        FS.writeText("# Meeting Notes\nHello.", to: notesPath)
        return (root, vaultDir, notesPath)
    }

    /// A subfolder that resolves outside the vault is not a destination.
    func testSubfolderEscapingTheVaultFallsBackToTheRoot() throws {
        let f = makeFixture()
        let out = try XCTUnwrap(export(f.notesPath, f.vaultDir, ExportOptions(title: "Escape", subdirectory: "../outside")))
        XCTAssertEqual(out.deletingLastPathComponent, f.vaultDir)
        XCTAssertFalse(FS.exists(join(f.root, "outside")))
        let inside = try XCTUnwrap(export(f.notesPath, f.vaultDir, ExportOptions(title: "Inside", subdirectory: "Clients/../Inbox")))
        XCTAssertEqual(inside.deletingLastPathComponent, join(f.vaultDir, "Inbox"))
    }

    func export(_ notes: String, _ vault: String?, _ options: ExportOptions) throws -> String? {
        try NoteNaming.exportNotesToObsidian(notesPath: notes, vaultDir: vault, options: options, profile: profile)
    }

    func name(_ options: ExportOptions) -> String {
        NoteNaming.buildObsidianFilename(notesPath: "/tmp/notes.md", options: options, profile: profile)
    }

    // MARK: Export

    func testFlatLegacyExportStableNameAtRootOverwrites() throws {
        let f = makeFixture()
        let options = ExportOptions(title: "ZPR Sync", participants: "Chris, Tony", startTime: "2026-07-20T10:00:00")
        let first = try XCTUnwrap(try export(f.notesPath, f.vaultDir, options))
        XCTAssertEqual(first.deletingLastPathComponent, f.vaultDir.resolvedPath, "flat export lands at the root")
        XCTAssertEqual(first.lastPathComponent, "Tony 07.20.26.md")

        FS.writeText("updated", to: f.notesPath)
        let second = try export(f.notesPath, f.vaultDir, options)
        XCTAssertEqual(second, first, "no collision suffix without a subdirectory")
        XCTAssertEqual(FS.readText(first), "updated", "overwrote in place")
    }

    func testSubdirectoryExportCreatesFolder() throws {
        let f = makeFixture()
        let exported = try XCTUnwrap(try export(f.notesPath, f.vaultDir, ExportOptions(
            title: "ZPR Sync", startTime: "2026-07-20T10:00:00", subdirectory: "Projects/Brightlake/Clients/ZPR/Meetings")))
        XCTAssertEqual(exported.deletingLastPathComponent, join(f.vaultDir.resolvedPath, "Projects/Brightlake/Clients/ZPR/Meetings"))
        XCTAssertTrue(FS.exists(exported))
    }

    func testSubdirectoryCollisionGetsSuffix() throws {
        let f = makeFixture()
        let options = ExportOptions(title: "ZPR Sync", startTime: "2026-07-20T10:00:00", subdirectory: "Meetings")
        let first = try XCTUnwrap(try export(f.notesPath, f.vaultDir, options))
        let second = try XCTUnwrap(try export(f.notesPath, f.vaultDir, options))
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(second.lastPathComponent, "ZPR Sync 07.20.26 2.md")
        XCTAssertTrue(FS.exists(first) && FS.exists(second), "both notes kept")
    }

    func testExistingPathWinsEvenOverSubdirectory() throws {
        let f = makeFixture()
        let existing = join(f.root, "somewhere", "Existing Note.md")
        FS.writeText("old", to: existing)
        let exported = try export(f.notesPath, f.vaultDir, ExportOptions(
            title: "ZPR Sync", existingPath: existing, subdirectory: "Projects/Brightlake/Clients/ZPR/Meetings"))
        XCTAssertEqual(exported, existing.resolvedPath, "reprocess overwrites in place")
        XCTAssertEqual(FS.readText(existing), "# Meeting Notes\nHello.")
    }

    func testNoVaultIsNilAndMissingNotesThrows() throws {
        let f = makeFixture()
        XCTAssertNil(try export(f.notesPath, nil, ExportOptions()))
        XCTAssertThrowsError(try export("/not/a/file.md", "/tmp", ExportOptions())) { error in
            XCTAssertMatches(error.localizedDescription, "Notes file not found")
        }
    }

    // MARK: detectProviderFailure (gotcha #12)

    func testCatchesTheExactIncidentOutput() {
        let failure = ProviderFailure.detect("You've hit your session limit · resets 3:20pm (America/New_York)", provider: "Claude")
        XCTAssertNotNil(failure, "the limit notice must be rejected, not treated as a summary")
        XCTAssertMatches(failure, "Claude")
        XCTAssertTrue(RX.test("usage limit", failure ?? "", ci: true))
    }

    func testCatchesOtherLimitPhrasings() {
        for notice in ["Usage limit reached. Try again later.", "You have hit your weekly limit", "Error: rate limit exceeded",
                       "quota exceeded for this organisation", "Too many requests, please slow down",
                       "Insufficient credit remaining on your account", "Upgrade your plan to continue",
                       "Limit reached · resets at 9pm"] {
            XCTAssertNotNil(ProviderFailure.detect(notice, provider: "Codex"), "should reject: \(notice)")
        }
    }

    func testCatchesAuthFailuresAtAnyLength() {
        let longAuthDump = String(repeating: "Welcome to Claude.\n", count: 50) + "\nYou are not logged in. Please run /login"
        let failure = ProviderFailure.detect(longAuthDump, provider: "Claude")
        XCTAssertNotNil(failure)
        XCTAssertTrue(RX.test("not authenticated", failure ?? "", ci: true))
    }

    func testPassesARealSummaryThrough() {
        let realNote = ["## Meeting Notes [31 July 2026]", "", "## Participants", "- Chris", "- Dominic", "",
                        "## Key Takeaways", "- The partner portal MVP is mostly built."].joined(separator: "\n")
        XCTAssertNil(ProviderFailure.detect(realNote, provider: "Codex"))
    }

    func testDoesNotRejectAMeetingAboutRateLimits() {
        let note = ["## Meeting Notes [31 July 2026]", "", "## Key Takeaways",
                    "- We hit our usage limit on the vendor API twice this week.",
                    "- Quota exceeded errors are spiking; too many requests during batch jobs.",
                    "- Action: raise the rate limit with the vendor before the next release."].joined(separator: "\n")
        XCTAssertNil(ProviderFailure.detect(note, provider: "Claude"), "markdown headings mark this as a real note")
    }

    func testIgnoresLongHeadinglessProseMentioningLimits() {
        let longProse = String(repeating: "We discussed the rate limit at length. ", count: 20)
        XCTAssertGreaterThan(longProse.jsLength, 400)
        XCTAssertNil(ProviderFailure.detect(longProse, provider: "Claude"))
    }

    func testHandlesEmptyAndNilOutput() {
        XCTAssertNil(ProviderFailure.detect("", provider: "Codex"))
        XCTAssertNil(ProviderFailure.detect("   \n  ", provider: "Codex"))
        XCTAssertNil(ProviderFailure.detect(nil, provider: "Codex"))
    }

    func testNamesTheProviderItWasGiven() {
        let notice = "You have hit your usage limit"
        XCTAssertMatches(ProviderFailure.detect(notice, provider: "Codex"), "^Codex")
        XCTAssertMatches(ProviderFailure.detect(notice, provider: "Claude"), "^Claude")
    }

    func testCatchesABadModelNameVerbatimCLIOutput() {
        let actual = "There's an issue with the selected model (bogus-model-y). It may not exist "
            + "or you may not have access to it. Run --model to pick a different model."
        let result = ProviderFailure.detect(actual, provider: "Claude")
        XCTAssertNotNil(result, "must be rejected, or it becomes the note")
        XCTAssertMatches(result, "rejected the requested model")
        XCTAssertMatches(result, "Claude")
    }

    func testCatchesOtherModelRefusalPhrasings() {
        for s in ["Error: model \"gpt-9\" does not exist", "Unknown model: llama9",
                  "The model gpt-42 is not available on your plan.", "invalid model specified"] {
            XCTAssertNotNil(ProviderFailure.detect(s, provider: "Codex"), "should reject: \(s)")
        }
    }

    func testDoesNotRejectARealSummaryDiscussingModels() {
        let note = ["## Summary", "We debated which model to standardise on. Ali noted that an unknown model",
                    "string had been failing in staging, and that the model does not exist in", "the eu-west region yet.",
                    "", "## Action Items", "- Ali to confirm model availability by Friday"].joined(separator: "\n")
        XCTAssertNil(ProviderFailure.detect(note, provider: "Claude"))
    }

    // MARK: Category

    func testCategoryForDestinationDerivedFromFolder() {
        XCTAssertEqual(NoteNaming.categoryForDestination("Projects/Brightlake/Clients/ACM/Meetings", profile: profile), "ACM")
        XCTAssertEqual(NoteNaming.categoryForDestination("Projects/Brightlake/Ventures/Artist Advisory/Calls", profile: profile), "AA")
        XCTAssertEqual(NoteNaming.categoryForDestination("Areas/Music/Sync", profile: profile), "SYNC", "longest prefix wins")
        XCTAssertEqual(NoteNaming.categoryForDestination("Areas/Music/Production Calls", profile: profile), "MUS")
        XCTAssertEqual(NoteNaming.categoryForDestination("Meetings", profile: profile), "", "the catch-all has no code")
        XCTAssertEqual(NoteNaming.categoryForDestination(nil, profile: profile), "", "flat root export")
    }

    func testCategoryForContentEarnsACodeOrNone() {
        func c(_ t: String, _ p: String) -> String { NoteNaming.categoryForContent(t, p, profile: profile) }
        XCTAssertEqual(c("Quince IQ sync", "Dominic"), "OIQ")
        XCTAssertEqual(c("TeacherHero curriculum review", "Alexis"), "TH")
        XCTAssertEqual(c("Acme Consulting portal", ""), "ACM")
        XCTAssertEqual(c("business-development pipeline", ""), "BD")
        XCTAssertEqual(c("CX Ventures planning", ""), "BRL")
        XCTAssertEqual(c("CX Ventures Quince IQ sync", ""), "OIQ", "the specific code beats BRL")
        XCTAssertEqual(c("Interview with Northwind", ""), "", "no evidence, no prefix")
        XCTAssertEqual(c("Fulton County Seminar", "Bruce, Amy"), "")
        XCTAssertEqual(c("Withdrawal", ""), "", "whole-token")
    }

    func testResolveCategoryFolderThenContentThenNothing() {
        XCTAssertEqual(NoteNaming.resolveCategory(subdirectory: "Projects/Brightlake/Clients/ACM/Meetings", title: "Quince IQ sync", profile: profile), "ACM")
        XCTAssertEqual(NoteNaming.resolveCategory(subdirectory: "Meetings", title: "Quince IQ sync", profile: profile), "OIQ")
        XCTAssertEqual(NoteNaming.resolveCategory(subdirectory: "Meetings", title: "Interview with Northwind", profile: profile), "")
        XCTAssertEqual(NoteNaming.resolveCategory(profile: profile), "")
    }

    // MARK: People

    func testStripSelfNeverNamesTheUser() {
        XCTAssertEqual(NoteNaming.stripSelf("Chris, Dominic", profile: profile), ["Dominic"])
        XCTAssertEqual(NoteNaming.stripSelf("cxuser, Remi", profile: profile), ["Remi"])
        XCTAssertEqual(NoteNaming.stripSelf("Chris", profile: profile), [], "self-only yields nothing")
        XCTAssertEqual(NoteNaming.stripSelf("", profile: profile), [])
    }

    func testStripSelfFirstNamesHonorificsNonPeople() {
        XCTAssertEqual(NoteNaming.stripSelf("Chris, Phillip Archer", profile: profile), ["Phillip"])
        XCTAssertEqual(NoteNaming.stripSelf("Chris, Mr Lewis", profile: profile), ["Lewis"])
        XCTAssertEqual(NoteNaming.stripSelf("Chris, Audience, Unknown speaker", profile: profile), [])
        XCTAssertEqual(NoteNaming.stripSelf("Dominic, dominic, Chris", profile: profile), ["Dominic"], "deduplicated")
    }

    func testStripSelfUsernameRosterNamesNobody() {
        XCTAssertEqual(NoteNaming.stripSelf("zorro4, marlowe321, Phillip Archer, cxuser, jules.s", profile: profile), [])
        XCTAssertEqual(NoteNaming.stripSelf("Chris, Dominic, zorro4", profile: profile), ["Dominic"], "a minority of usernames is filtered")
    }

    func testFormatPeople() {
        XCTAssertEqual(NoteNaming.formatPeople(["Dominic"]), "Dominic")
        XCTAssertEqual(NoteNaming.formatPeople(["Dominic", "Michael"]), "Dominic, Michael")
        XCTAssertEqual(NoteNaming.formatPeople(["Michael", "Dominic", "Amy"]), "Michael et al")
    }

    func testCleanCalendarTitle() {
        XCTAssertEqual(NoteNaming.cleanCalendarTitle("Accepted: ACM Portal Sync"), "ACM Portal Sync")
        XCTAssertEqual(NoteNaming.cleanCalendarTitle("Invitation: Kickoff"), "Kickoff")
        XCTAssertEqual(NoteNaming.cleanCalendarTitle("ACM Portal Sync"), "ACM Portal Sync")
    }

    func testDedupeTitleAgainstPeople() {
        XCTAssertEqual(NoteNaming.dedupeTitleAgainstPeople("Call w Dominic", ["Dominic"], "ACM", profile: profile), "")
        XCTAssertEqual(NoteNaming.dedupeTitleAgainstPeople("ACM", [], "ACM", profile: profile), "", "category not repeated")
        XCTAssertEqual(NoteNaming.dedupeTitleAgainstPeople("ACM Development", [], "ACM", profile: profile), "Dev", "topic alias")
        XCTAssertEqual(NoteNaming.dedupeTitleAgainstPeople("business-development", [], "BRL", profile: profile), "Biz Dev")
    }

    // MARK: buildObsidianFilename

    func testCategoryWhoDate() {
        XCTAssertEqual(name(ExportOptions(title: "Call w Dominic", participants: "Chris, Dominic", startTime: "2026-06-17T14:00:00",
                                          subdirectory: "Projects/Brightlake/Clients/ACM/Meetings")), "ACM Dominic 06.17.26.md")
    }

    func testTwoCounterpartsNamedThreeBecomeEtAl() {
        var base = ExportOptions(title: "ACM AI Portal Sync", startTime: "2026-07-31T14:00:00", subdirectory: "Projects/Brightlake/Clients/ACM/Meetings")
        base.participants = "Chris, Dominic, Michael"
        XCTAssertEqual(name(base), "ACM Dominic, Michael 07.31.26.md")
        base.participants = "Chris, Dominic, Michael, Amy"
        XCTAssertEqual(name(base), "ACM Dominic et al 07.31.26.md")
    }

    func testAllowlistedTitleBeatsCounterpart() {
        XCTAssertEqual(name(ExportOptions(title: "Therapy", participants: "Chris, Aaron", startTime: "2026-05-01T14:00:00",
                                          subdirectory: "Areas/Personal")), "PER Therapy 05.01.26.md")
    }

    func testFallsBackToTopicWhenNobodyIsNamed() {
        XCTAssertEqual(name(ExportOptions(title: "AI Skill Sharing", participants: "zorro4, marlowe321, cxuser, jules.s",
                                          startTime: "2026-07-22T14:00:00", subdirectory: "Meetings")), "AI Skill Sharing 07.22.26.md")
    }

    func testFortyCharBudgetDateNeverTruncated() {
        let n = name(ExportOptions(title: "Quarterly Partner Portal Architecture Review And Roadmap Planning", participants: "Chris",
                                   startTime: "2026-07-31T14:00:00", subdirectory: "Projects/Brightlake/Clients/ACM/Meetings"))
        XCTAssertLessThanOrEqual(n.jsLength, 40)
        XCTAssertTrue(n.hasSuffix(" 07.31.26.md"), "date must survive: \(n)")
        XCTAssertEqual(n, "ACM Quarterly Partner Portal 07.31.26.md", "the topic is truncated, not erased")
    }

    func testOverLongTopicIsCutNeverReplacedByMeeting() {
        XCTAssertEqual(name(ExportOptions(title: "Interview with Northwind | Christopher Robinson", participants: "",
                                          startTime: "2026-09-08T14:00:00", subdirectory: "Meetings")), "Interview Northwind 09.08.26.md")
    }

    func testSingleWordWiderThanRoomIsSliced() {
        let n = name(ExportOptions(title: "Supercalifragilisticexpialidociousnessimoquantification", participants: "",
                                   startTime: "2026-07-31T14:00:00", subdirectory: "Projects/Brightlake/Clients/ACM/Meetings"))
        XCTAssertEqual(n, "ACM Supercalifragilisticexpi 07.31.26.md")
        XCTAssertEqual(n.jsLength, 40)
    }

    func testNoPrefixWhenNothingEarnsOne() {
        XCTAssertEqual(name(ExportOptions(title: "Fulton County Seminar", participants: "", startTime: "2026-08-20T14:00:00",
                                          subdirectory: "Meetings")), "Fulton County Seminar 08.20.26.md")
        XCTAssertEqual(name(ExportOptions(title: "CX Ventures planning", participants: "", startTime: "2026-07-07T14:00:00",
                                          subdirectory: "Meetings")), "BRL Planning 07.07.26.md",
                       "the words that earned the code are not repeated")
    }

    func testNeverEmitsAnEmptyMiddle() {
        XCTAssertEqual(name(ExportOptions(title: "Meeting", participants: "Chris", startTime: "2026-07-31T14:00:00",
                                          subdirectory: "Meetings")), "Meeting 07.31.26.md")
    }

    // MARK: restamp

    func testRestampReDerivesTheCode() {
        func r(_ f: String, _ s: String) -> String { NoteNaming.restampCategoryForDestination(f, subdirectory: s, profile: profile) }
        XCTAssertEqual(r("BRL Dominic 06.17.26.md", "Projects/Brightlake/Clients/ACM/Meetings"), "ACM Dominic 06.17.26.md")
        XCTAssertEqual(r("ACM Dominic 06.17.26 - transcript.md", "Projects/Brightlake/Clients/QRS/Meetings"), "QRS Dominic 06.17.26 - transcript.md")
        XCTAssertEqual(r("Legacy Note 06.17.26.md", "Areas/Music/Production Calls"), "MUS Legacy Note 06.17.26.md", "prepended, not mangled")
        XCTAssertEqual(r("ACM Dominic 06.17.26.md", "Projects/Brightlake/Clients/ACM/Meetings"), "ACM Dominic 06.17.26.md", "idempotent")
    }

    func testRestampIntoCatchAllKeepsContentCodeDropsFolderCode() {
        func r(_ f: String, _ s: String) -> String { NoteNaming.restampCategoryForDestination(f, subdirectory: s, profile: profile) }
        XCTAssertEqual(r("OIQ Dominic 07.07.26.md", "Meetings"), "OIQ Dominic 07.07.26.md")
        XCTAssertEqual(r("MUS Jam 07.07.26.md", "Meetings"), "Jam 07.07.26.md")
        XCTAssertEqual(r("Interview Northwind 09.08.26.md", "Inbox"), "Interview Northwind 09.08.26.md")
    }

    // MARK: Extra parity pins

    func testTruncateMiddleAndNormaliseTitle() {
        XCTAssertEqual(NoteNaming.truncateMiddle("Alpha Beta Gamma", room: 10), "Alpha Beta")
        XCTAssertEqual(NoteNaming.truncateMiddle("Supercalifragilistic", room: 2), "Sup")
        XCTAssertEqual(NoteNaming.normaliseExportTitle("2026-03-17_18-02-27_session_notes.md"), "2026 03 17 18 02 27")
        XCTAssertEqual(NoteNaming.normaliseExportTitle("A: B/C"), "A B C")
    }

    func testDateParsingMatchesV8() {
        // A date-time without a zone is LOCAL; a bare date is UTC.
        XCTAssertEqual(NoteNaming.formatTimestampForFilename("2026-07-20T10:00:00"), "07.20.26")
        XCTAssertNil(NoteNaming.formatTimestampForFilename("not a date"))
        XCTAssertNil(NoteNaming.formatTimestampForFilename(nil))
        let utc = jsParseDate("2026-09-25T14:01:16.555Z")!
        XCTAssertEqual(jsISOString(utc), "2026-09-25T14:01:16.555Z")
        XCTAssertEqual(jsParseDate("2026-07-20")!.timeIntervalSince1970, 1784505600)
    }
}
