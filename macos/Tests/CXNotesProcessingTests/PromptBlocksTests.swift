import CXNotesKit
import Foundation
import XCTest
@testable import CXNotesProcessing

/// Ports of `meetingContextBlock.test.js`, `speakerNames.test.js` and `slideText.test.js`.
final class MeetingContextBlockTests: XCTestCase {
    func render(_ ctx: JSONValue, _ label: String? = nil) -> String { MeetingContextBlock.render(ctx, systemLabel: label) }

    func testEmptyWithNoContextAtAll() {
        XCTAssertEqual(render(.null), "")
        XCTAssertEqual(render([:]), "")
        XCTAssertEqual(render(["title": "", "participants": "", "agenda": ""]), "")
        XCTAssertEqual(render(["title": "   "]), "")
    }

    func testSurvivesANonObjectContext() {
        XCTAssertEqual(render("nonsense"), "")
        XCTAssertEqual(render(42), "")
    }

    func testInviteListIsLabelledInvitedNeverParticipants() {
        let block = render(["participants": "Evan Lewis, Dominic Sawyer"])
        XCTAssertMatches(block, #"- Invited \(from the invitation, NOT an attendance record\): Evan Lewis, Dominic Sawyer"#)
        XCTAssertNotMatches(block, "(?m)^- Participants:")
    }

    func testTellsTheModelToBuildParticipantsFromTheTranscript() {
        let block = render(["participants": "Tony, Evan"])
        XCTAssertMatches(block, "SPELLING REFERENCE")
        XCTAssertMatches(block, "from the TRANSCRIPT, not from the invited list")
        XCTAssertMatches(block, "Do not list an invited person as present")
    }

    func testNamesTheRealTrackLabel() {
        XCTAssertMatches(render(["participants": "Tony, Evan"], "Audience"), "keep \"Audience\" rather than")
        XCTAssertMatches(render(["participants": "Tony"]), "keep \"Remote\" rather than")
    }

    func testInviteListMoreOftenIncompleteThanWrong() {
        XCTAssertMatches(render(["participants": "Evan Lewis, Dominic Sawyer"]),
                         "If the transcript names someone who is not on the invited list, use that name")
    }

    func testTitleAndAgendaWithoutParticipantGuidance() {
        let block = render(["title": "NXT Sync", "agenda": "Publishing and access"])
        XCTAssertMatches(block, "- Meeting title: NXT Sync")
        XCTAssertMatches(block, "- Agenda/notes: Publishing and access")
        XCTAssertMatches(block, "Reference the agenda topics")
        XCTAssertNotMatches(block, "SPELLING REFERENCE")
        XCTAssertNotMatches(block, "Invited")
    }

    func testNoAgendaMeansNoAgendaInstruction() {
        let block = render(["title": "NXT Sync"])
        XCTAssertMatches(block, "- Meeting title: NXT Sync")
        XCTAssertNotMatches(block, "Reference the agenda topics")
    }

    func testEveryFieldTogether() {
        let block = render(["title": "NXT Sync", "participants": "Evan Lewis", "agenda": "Access and next steps"], "Audience")
        XCTAssertMatches(block, "- Meeting title: NXT Sync")
        XCTAssertMatches(block, "- Invited .*: Evan Lewis")
        XCTAssertMatches(block, "- Agenda/notes: Access and next steps")
        XCTAssertMatches(block, "known before the meeting started")
    }

    func testWhitespaceOnlyFieldsAreDropped() {
        let block = render(["title": "NXT Sync", "participants": "   ", "agenda": ""])
        XCTAssertNotMatches(block, "Invited")
        XCTAssertNotMatches(block, "Agenda/notes")
    }

    func testWarnsThatAOneOffUnmatchedNameIsAMisTranscription() {
        let block = render(["participants": "Evan Lewis, Dominic Sawyer"])
        XCTAssertMatches(block, "appears exactly once, matches nobody on the invited list")
        XCTAssertMatches(block, "prefer the invited spelling")
    }
}

final class SpeakerNamesTests: XCTestCase {
    func testNormaliseNameStripsDecoration() {
        XCTAssertEqual(SpeakerNames.normaliseName("Chris Robinson (Host)"), "Chris Robinson")
        XCTAssertEqual(SpeakerNames.normaliseName("Mary McCarthy (she/her)"), "Mary McCarthy")
        XCTAssertEqual(SpeakerNames.normaliseName("Cassius F. Butts, Author"), "Cassius F. Butts")
        XCTAssertEqual(SpeakerNames.normaliseName("  Bruce   Bell  "), "Bruce Bell")
    }

    func testLooksLikeNameAcceptsRealDisplayNames() {
        for n in ["Bruce Bell", "Cassius F. Butts", "Mary McCarthy", "Loleta O'Parrish", "Aleesha Carter"] {
            XCTAssertTrue(SpeakerNames.looksLikeName(n), n)
        }
    }

    func testLooksLikeNameRejectsChrome() {
        for c in ["Mute", "Unmute", "Participants", "Share Screen", "Stop Video", "Recording", "Gallery View"] {
            XCTAssertFalse(SpeakerNames.looksLikeName(c), c)
        }
    }

    func testLooksLikeNameRejectsHeadingsAndProse() {
        XCTAssertFalse(SpeakerNames.looksLikeName("ACCESS TO CAPITAL"))
        XCTAssertFalse(SpeakerNames.looksLikeName("Call Doug Hood at the bank today."))
        XCTAssertFalse(SpeakerNames.looksLikeName("Room 4"))
        XCTAssertFalse(SpeakerNames.looksLikeName("chris@example.org"))
    }

    func testLooksLikeNameRejectsABareSingleWord() {
        XCTAssertFalse(SpeakerNames.looksLikeName("Marketing"))
        XCTAssertFalse(SpeakerNames.looksLikeName("Cassius"))
    }

    func testLooksLikeNameAllowsParticles() {
        XCTAssertTrue(SpeakerNames.looksLikeName("Ludwig van Beethoven"))
        XCTAssertTrue(SpeakerNames.looksLikeName("Ada de Souza"))
    }

    func testParseRoster() {
        XCTAssertEqual(SpeakerNames.parseRoster("Bruce Bell, Cassius Butts; Mary McCarthy\nAleesha Carter"),
                       ["Bruce Bell", "Cassius Butts", "Mary McCarthy", "Aleesha Carter"])
        XCTAssertEqual(SpeakerNames.parseRoster(""), [])
        XCTAssertEqual(SpeakerNames.parseRoster(nil), [])
    }

    func testMatchRosterPrefersTheRosterSpelling() {
        let roster = ["Cassius Butts", "Breanna Holmes"]
        XCTAssertEqual(SpeakerNames.matchRoster("Cassius F. Butts", roster), "Cassius Butts")
        XCTAssertEqual(SpeakerNames.matchRoster("Brianna Holmes", roster), "Breanna Holmes")
    }

    func testMatchRosterRefusesTheWrongInitial() {
        XCTAssertNil(SpeakerNames.matchRoster("Michael Holmes", ["Breanna Holmes"]))
    }

    func testMatchRosterIgnoresShortSurnames() {
        XCTAssertNil(SpeakerNames.matchRoster("Adam Fox", ["Alan Fox"]))
    }

    func testBestNameInSample() {
        let a = SpeakerNames.bestNameInSample(["Mute", "Participants", "Bruce Bell", "Chat"])
        XCTAssertEqual(a?.name, "Bruce Bell"); XCTAssertEqual(a?.source, "screen")
        let b = SpeakerNames.bestNameInSample(["Random Person", "Cassius F. Butts"], roster: ["Cassius Butts"])
        XCTAssertEqual(b?.name, "Cassius Butts"); XCTAssertEqual(b?.source, "roster")
        XCTAssertNil(SpeakerNames.bestNameInSample(["Mute", "ACCESS TO CAPITAL", ""]))
        XCTAssertNil(SpeakerNames.bestNameInSample([]))
    }

    func sample(_ offsetMs: Double, _ lines: String...) -> ScreenTextSample { ScreenTextSample(offsetMs: offsetMs, lines: lines) }

    func testTimelineMergesARun() {
        let t = SpeakerNames.buildSpeakerTimeline([sample(0, "Bruce Bell"), sample(4000, "Bruce Bell"), sample(8000, "Bruce Bell"),
                                                   sample(12000, "Cassius F. Butts"), sample(16000, "Cassius F. Butts")])
        XCTAssertEqual(t.map { [$0.name, jsNumber($0.fromMs), jsNumber($0.toMs)] },
                       [["Bruce Bell", "0", "12000"], ["Cassius F. Butts", "12000", "16000"]])
    }

    func testTimelineDropsAFlicker() {
        let t = SpeakerNames.buildSpeakerTimeline([sample(0, "Bruce Bell"), sample(4000, "Bruce Bell"), sample(8000, "Noise Name"),
                                                   sample(8500, "Bruce Bell"), sample(12000, "Bruce Bell")])
        XCTAssertFalse(t.contains { $0.name == "Noise Name" })
    }

    func testTimelineUpgradesOnRosterConfirmation() {
        let t = SpeakerNames.buildSpeakerTimeline([sample(0, "Cassius Butt"), sample(4000, "Cassius Butt"), sample(8000, "Cassius Butt")],
                                                  roster: ["Cassius Butts"])
        XCTAssertEqual(t.first?.name, "Cassius Butts")
        XCTAssertEqual(t.first?.source, "roster")
    }

    func testTimelineExtendsToTheEnd() {
        let t = SpeakerNames.buildSpeakerTimeline([sample(0, "Bruce Bell"), sample(4000, "Bruce Bell")], endMs: 3_600_000)
        XCTAssertEqual(t.first?.toMs, 3_600_000)
    }

    func testTimelineCopesWithNoSamples() {
        XCTAssertEqual(SpeakerNames.buildSpeakerTimeline([]), [])
        XCTAssertEqual(SpeakerNames.buildSpeakerTimeline(nil), [])
    }

    func testParseScreenTextCsv() {
        let rows = SpeakerNames.parseScreenTextCsv(["offset_ms,mode,text", "4000,meeting-window,\"Mute|Bruce Bell|Participants\"",
                                                    "8000,shared-window,\"Keynote|Slide 4\""].joined(separator: "\n"))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].lines, ["Mute", "Bruce Bell", "Participants"])
        XCTAssertEqual(rows[1].mode, "shared-window")
        XCTAssertEqual(SpeakerNames.parseScreenTextCsv("offset_ms,mode,text\nbroken\n4000,m,\"Bruce Bell\"").count, 1)
    }

    func testRenderSpeakerBlock() {
        XCTAssertEqual(SpeakerNames.renderSpeakerBlock([]), "")
        XCTAssertEqual(SpeakerNames.renderSpeakerBlock(json: .null), "")
        let block = SpeakerNames.renderSpeakerBlock([SpeakerSegment(fromMs: 0, toMs: 60000, name: "Bruce Bell", source: "screen"),
                                                     SpeakerSegment(fromMs: 60000, toMs: 120000, name: "Cassius Butts", source: "roster")],
                                                    systemLabel: "Audience")
        XCTAssertMatches(block, #"\[00:00 - 01:00\] Bruce Bell \(read from screen, unconfirmed\)"#)
        XCTAssertMatches(block, #"(?m)\[01:00 - 02:00\] Cassius Butts$"#)
        XCTAssertMatches(block, "keep \"Audience\" rather than guess a name")
        XCTAssertMatches(block, "wrongly attributed quote is worse")
    }

    func testRenderSpeakerBlockCaps() {
        let many = (0..<80).map { SpeakerSegment(fromMs: Double($0 * 1000), toMs: Double($0 * 1000 + 900), name: "Person Number\($0)", source: "screen") }
        XCTAssertMatches(SpeakerNames.renderSpeakerBlock(many, maxSegments: 5), #"\(\+75 further name changes not listed\)"#)
    }
}

final class SlideTextTests: XCTestCase {
    func slide(_ offsetMs: Double, _ lines: [String]) -> Slide {
        Slide(file: "s-\(jsNumber(offsetMs)).jpg", offsetMs: offsetMs, text: lines.joined(separator: "\n"), lines: lines)
    }

    func testCondenseJoinsAndDropsNoise() {
        XCTAssertEqual(SlideText.condenseSlide(Slide(file: "", offsetMs: 0, lines: ["ACCESS TO CAPITAL", "x", "Carver State Bank"])),
                       "ACCESS TO CAPITAL · Carver State Bank")
    }

    func testCondenseFallsBackToText() {
        XCTAssertEqual(SlideText.condenseSlide(Slide(file: "", offsetMs: 0, text: "One\nTwo")), "One · Two")
    }

    func testCondenseTruncates() {
        let long = SlideText.condenseSlide(Slide(file: "", offsetMs: 0, lines: [String(repeating: "word ", count: 400)]), limit: 50)
        XCTAssertLessThanOrEqual(long.jsLength, 50)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    func testRenderEmptyWithNoSlides() {
        XCTAssertEqual(SlideText.renderSlidesBlock([]), "")
        XCTAssertEqual(SlideText.renderSlidesBlock(json: .null), "")
    }

    func testRenderTimesSlidesOnTheTranscriptClock() {
        let block = SlideText.renderSlidesBlock([slide(842000, ["E-Verify required"]), slide(1000, ["ACCESS TO CAPITAL"])])
        XCTAssertMatches(block, #"\[00:01\] ACCESS TO CAPITAL"#)
        XCTAssertMatches(block, #"\[14:02\] E-Verify required"#)
        XCTAssertLessThan((block as NSString).range(of: "00:01").location, (block as NSString).range(of: "14:02").location)
    }

    func testRenderWarnsNotToQuoteOcr() {
        let block = SlideText.renderSlidesBlock([slide(0, ["Carver State Bank"])])
        XCTAssertMatches(block, "context rather than quotation")
        XCTAssertMatches(block, "transcript is the better source")
        XCTAssertMatches(block, "Never present OCR text as a verbatim quote")
    }

    func testRenderCaps() {
        let block = SlideText.renderSlidesBlock((0..<50).map { slide(Double($0 * 1000), ["Slide number \($0)"]) }, maxSlides: 10)
        XCTAssertMatches(block, #"\(\+40 further slides not listed\)"#)
        XCTAssertEqual(RX.matchAll("Slide number", block).count, 10)
    }

    func testRenderIgnoresUnreadableAndUntimedSlides() {
        XCTAssertEqual(SlideText.renderSlidesBlock([slide(1000, ["", " ", "x"])]), "")
        XCTAssertEqual(SlideText.renderSlidesBlock([Slide(file: "a.jpg", offsetMs: nil, lines: ["Something"])]), "")
    }

    func testBindKeepsASlideInEffect() {
        let entries = [0.0, 5000, 20000, 90000].map { TranscriptEntry(start: $0, end: $0, text: "") }
        let bound = SlideText.bindSlidesToTranscript(entries, [slide(4000, ["A"]), slide(60000, ["B"])])
        XCTAssertNil(bound[0].slide)
        XCTAssertEqual(bound[1].slide?.offsetMs, 4000)
        XCTAssertEqual(bound[2].slide?.offsetMs, 4000)
        XCTAssertEqual(bound[3].slide?.offsetMs, 60000)
    }

    func testBindHandlesNothingAndUnsortedInput() {
        XCTAssertNil(SlideText.bindSlidesToTranscript([TranscriptEntry(start: 0, end: 0, text: "")], [])[0].slide)
        XCTAssertTrue(SlideText.bindSlidesToTranscript([], [slide(0, ["A"])]).isEmpty)
        XCTAssertEqual(SlideText.bindSlidesToTranscript([TranscriptEntry(start: 10000, end: 0, text: "")], [slide(60000, ["B"]), slide(4000, ["A"])])[0].slide?.offsetMs, 4000)
    }

    func testRunSlideOcr() {
        let ok = SlideText.runSlideOcr(binaryPath: "/fake/bin", slidesDir: "/session/slides", exists: { _ in true },
                                       exec: { _, _ in "{\"slides\":[{\"file\":\"a.jpg\",\"offsetMs\":5,\"text\":\"Hi\",\"lines\":[\"Hi\"]}]}" })
        XCTAssertNil(ok.error); XCTAssertEqual(ok.slides.count, 1)

        let missing = SlideText.runSlideOcr(binaryPath: "/fake/bin", slidesDir: "/session/slides", exists: { _ in false })
        XCTAssertTrue(missing.slides.isEmpty); XCTAssertMatches(missing.error, "helper was not found")

        let noDir = SlideText.runSlideOcr(binaryPath: "/fake/bin", slidesDir: "/session/slides", exists: { $0 == "/fake/bin" })
        XCTAssertTrue(noDir.slides.isEmpty); XCTAssertNil(noDir.error, "no slides is normal")

        let crash = SlideText.runSlideOcr(binaryPath: "/fake/bin", slidesDir: "/s", exists: { _ in true },
                                          exec: { _, _ in throw CXNotesError("exit 1") })
        XCTAssertTrue(crash.slides.isEmpty); XCTAssertMatches(crash.error, "exit 1")

        let junk = SlideText.runSlideOcr(binaryPath: "/fake/bin", slidesDir: "/s", exists: { _ in true }, exec: { _, _ in "not json" })
        XCTAssertTrue(junk.slides.isEmpty); XCTAssertNotNil(junk.error)
    }

    func testWriteSlidesJson() {
        var written: (String, String)?
        let target = SlideText.writeSlidesJson("/session/slides", [slide(0, ["A"])], write: { written = ($0, $1) })
        XCTAssertEqual(target, "/session/slides/slides.json")
        XCTAssertMatches(written?.1, "\"slides\"")
        XCTAssertNil(SlideText.writeSlidesJson("/session/slides", [], write: { _, _ in }))
        XCTAssertNil(SlideText.writeSlidesJson("/session/slides", [slide(0, ["A"])], write: { _, _ in throw CXNotesError("EACCES") }))
    }
}
