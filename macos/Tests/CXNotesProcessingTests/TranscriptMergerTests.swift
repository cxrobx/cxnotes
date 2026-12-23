import CXNotesKit
import Foundation
import XCTest
@testable import CXNotesProcessing

/// Port of `services/transcriptMerger.test.js`.
final class TranscriptMergerTests: XCTestCase {
    let SYSTEM = "Audience"
    let MIC = "Chris"

    func entry(_ start: Double, _ end: Double, _ text: String, _ speaker: String) -> TranscriptEntry {
        TranscriptEntry(start: start, end: end, text: text, speaker: speaker)
    }

    func sortByStart(_ e: [TranscriptEntry]) -> [TranscriptEntry] {
        e.enumerated().sorted { $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start }.map(\.element)
    }

    func suppress(_ e: [TranscriptEntry]) -> BleedResult {
        TranscriptMerger.suppressMicBleed(e, micLabel: MIC, systemLabel: SYSTEM)
    }

    // MARK: tokenise / similarity

    func testTokeniseLowercasesAndDropsPunctuation() {
        XCTAssertEqual(TranscriptMerger.tokeniseForBleed("Hey, what you MAY want to consider -- this."),
                       ["hey", "what", "you", "may", "want", "to", "consider", "this"])
    }

    func testTokeniseKeepsApostrophesAndSurvivesEmpty() {
        XCTAssertEqual(TranscriptMerger.tokeniseForBleed("don't stop"), ["don't", "stop"])
        XCTAssertEqual(TranscriptMerger.tokeniseForBleed(""), [])
        XCTAssertEqual(TranscriptMerger.tokeniseForBleed(nil), [])
    }

    func testTokenSimilarity() {
        XCTAssertEqual(TranscriptMerger.tokenSimilarity(["a", "b"], ["a", "b"]), 1)
        XCTAssertEqual(TranscriptMerger.tokenSimilarity(["a", "b"], ["c", "d"]), 0)
        XCTAssertEqual(TranscriptMerger.tokenSimilarity([], ["a"]), 0)
        XCTAssertGreaterThan(TranscriptMerger.tokenSimilarity(["a", "b", "c"], ["a", "b", "c", "d"]), 0.8)
    }

    // MARK: suppressMicBleed

    func testDropsTheMicCopyOfOverlappingIdenticalSpeech() {
        let r = suppress([entry(0, 2000, "Through what I am looking to accomplish.", SYSTEM),
                          entry(0, 3000, "Through what I am looking to accomplish.", MIC)])
        XCTAssertEqual(r.suppressed, 1)
        XCTAssertEqual(r.entries.count, 1)
        XCTAssertEqual(r.entries[0].speaker, SYSTEM)
    }

    func testToleratesDifferentTranscription() {
        let r = suppress([
            entry(3000, 8000, "And then they will give me their feedback and they will say you may want to consider this.", SYSTEM),
            entry(3200, 8400, "And then they will give me their feedback and they will say, hey, you may want to consider this.", MIC)])
        XCTAssertEqual(r.suppressed, 1)
    }

    func testKeepsGenuinelyDifferentSpeech() {
        let r = suppress([entry(0, 4000, "We rank number one in the country for doing business.", SYSTEM),
                          entry(500, 4200, "Sorry, could everyone please mute their microphones.", MIC)])
        XCTAssertEqual(r.suppressed, 0)
        XCTAssertEqual(r.entries.count, 2)
    }

    func testKeepsSameWordsAtADifferentTime() {
        let r = suppress([entry(0, 3000, "Call Doug Hood at Carver State Bank.", SYSTEM),
                          entry(600000, 603000, "Call Doug Hood at Carver State Bank.", MIC)])
        XCTAssertEqual(r.suppressed, 0)
    }

    func testShortUtterancesNeedExactEquality() {
        XCTAssertEqual(suppress([entry(0, 800, "Yes.", SYSTEM), entry(100, 900, "Yes!", MIC)]).suppressed, 1)
        XCTAssertEqual(suppress([entry(0, 800, "Yes.", SYSTEM), entry(100, 900, "Right, okay.", MIC)]).suppressed, 0)
    }

    func testNeverDropsASystemEntry() {
        let r = suppress([entry(0, 2000, "Same words on both tracks.", SYSTEM), entry(0, 2000, "Same words on both tracks.", MIC),
                          entry(2000, 4000, "Only the system heard this.", SYSTEM)])
        XCTAssertEqual(r.entries.filter { $0.speaker == SYSTEM }.count, 2)
    }

    func testNoOpWhenLabelsMatch() {
        let r = TranscriptMerger.suppressMicBleed([entry(0, 2000, "Identical text.", "Both"), entry(0, 2000, "Identical text.", "Both")],
                                                  micLabel: "Both", systemLabel: "Both")
        XCTAssertEqual(r.suppressed, 0)
        XCTAssertEqual(r.entries.count, 2)
    }

    func testNoOpWhenSystemTrackEmpty() {
        let r = suppress([entry(0, 2000, "Only me talking.", MIC)])
        XCTAssertEqual(r.suppressed, 0)
        XCTAssertEqual(r.entries.count, 1)
    }

    func testLongRunKeepsLaterMicOnlySpeech() {
        var e: [TranscriptEntry] = []
        for i in 0..<50 {
            let s = Double(i * 5000)
            e.append(entry(s, s + 4000, "Remote speaker line number \(i) about contracting.", SYSTEM))
            e.append(entry(s + 100, s + 4100, "Remote speaker line number \(i) about contracting.", MIC))
        }
        e.append(entry(300000, 304000, "This is a question that only I asked out loud.", MIC))
        let r = suppress(sortByStart(e))
        XCTAssertEqual(r.suppressed, 50)
        let kept = r.entries.filter { $0.speaker == MIC }
        XCTAssertEqual(kept.count, 1)
        XCTAssertMatches(kept.first?.text, "only I asked out loud")
    }

    // MARK: mergeTranscripts

    func testMergeWritesABledSessionOnce() throws {
        let dir = makeTempDir("cxnotes-merger-")
        let sys = join(dir, "system_transcript.csv"), mic = join(dir, "mic_transcript.csv"), out = join(dir, "merged_transcript.txt")
        FS.writeText(["0,2000,\"Through what I am looking to accomplish.\"", "3000,8000,\"And then they will give me their feedback.\"",
                      "8000,16000,\"But I would definitely say my credit union is that institution.\""].joined(separator: "\n"), to: sys)
        FS.writeText(["0,3000,\"Through what I am looking to accomplish.\"", "3000,8000,\"And then they will give me their feedback.\"",
                      "8000,16000,\"But I would definitely say my credit union is that institution.\""].joined(separator: "\n"), to: mic)
        try TranscriptMerger.mergeTranscripts(systemCsvPath: sys, micCsvPath: mic, outputPath: out, systemLabel: SYSTEM, micLabel: MIC)
        let lines = (FS.readText(out) ?? "").jsTrim.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines.allSatisfy { $0.contains("] \(SYSTEM):") })
        XCTAssertFalse(lines.contains { $0.contains("] \(MIC):") })
    }

    func testMergeKeepsBothSpeakersInACleanSession() throws {
        let dir = makeTempDir("cxnotes-merger-")
        let sys = join(dir, "s.csv"), mic = join(dir, "m.csv"), out = join(dir, "o.txt")
        FS.writeText("0,4000,\"What does your company do?\"\n", to: sys)
        FS.writeText("4500,9000,\"We build AI tooling for small businesses.\"\n", to: mic)
        try TranscriptMerger.mergeTranscripts(systemCsvPath: sys, micCsvPath: mic, outputPath: out, systemLabel: SYSTEM, micLabel: MIC)
        let text = FS.readText(out) ?? ""
        XCTAssertEqual(text, "[00:00 - 00:04] Audience: What does your company do?\n[00:04 - 00:09] Chris: We build AI tooling for small businesses.\n")
    }

    func testMergeCanLeaveTheBleedAlone() throws {
        let dir = makeTempDir("cxnotes-merger-")
        let sys = join(dir, "s.csv"), mic = join(dir, "m.csv"), out = join(dir, "o.txt")
        FS.writeText("0,2000,\"Identical line of speech here.\"\n", to: sys)
        FS.writeText("0,2000,\"Identical line of speech here.\"\n", to: mic)
        try TranscriptMerger.mergeTranscripts(systemCsvPath: sys, micCsvPath: mic, outputPath: out, systemLabel: SYSTEM, micLabel: MIC, suppressBleed: false)
        XCTAssertEqual((FS.readText(out) ?? "").jsTrim.components(separatedBy: "\n").count, 2)
    }

    func testParseCsvSkipsHeaderAndBlankLines() throws {
        let dir = makeTempDir("cxnotes-merger-")
        let csv = join(dir, "t.csv")
        FS.writeText("start,end,text\n0,1000,\"Hello\"\n\n1000,2000,\"World\"\n", to: csv)
        XCTAssertEqual(try TranscriptMerger.parseCsvTranscript(csv),
                       [TranscriptEntry(start: 0, end: 1000, text: "Hello"), TranscriptEntry(start: 1000, end: 2000, text: "World")])
        XCTAssertThrowsError(try TranscriptMerger.parseCsvTranscript(join(dir, "missing.csv")))
    }

    func testMergeThrowsWhenBothTracksEmpty() {
        XCTAssertThrowsError(try TranscriptMerger.mergeTranscripts(systemCsvPath: nil, micCsvPath: nil, outputPath: join(makeTempDir(), "m.txt"))) {
            XCTAssertMatches($0.localizedDescription, "no entries")
        }
    }

    func testFormatTimestampGrowsAnHoursField() {
        XCTAssertEqual(TranscriptMerger.formatTimestamp(0), "00:00")
        XCTAssertEqual(TranscriptMerger.formatTimestamp(65_000), "01:05")
        XCTAssertEqual(TranscriptMerger.formatTimestamp(3_600_000), "01:00:00")
    }

    // MARK: two-pass behaviour

    func bledSession(_ count: Int, startAt: Double = 0) -> [TranscriptEntry] {
        var e: [TranscriptEntry] = []
        for i in 0..<count {
            let s = startAt + Double(i * 5000)
            let line = "Remote speaker line number \(i) about government contracting."
            e.append(entry(s, s + 4000, line, SYSTEM))
            e.append(entry(s + 120, s + 4120, line, MIC))
        }
        return e
    }

    func testRelaxedPassCatchesDifferentlySegmentedFragments() {
        var e = bledSession(20)
        e.append(entry(200000, 208000, "Yeah, you may be better at it, but do not underestimate the power of teamwork.", SYSTEM))
        e.append(entry(200100, 203000, "Yeah, you may be better at it.", MIC))
        e.append(entry(203100, 208100, "But do not underestimate the power of teamwork.", MIC))
        let r = suppress(sortByStart(e))
        XCTAssertTrue(r.relaxed, "the track is compromised, so pass 2 runs")
        XCTAssertEqual(r.entries.filter { $0.speaker == MIC }.count, 0)
    }

    func testGenuineSecondConversationSurvivesInsideABledSession() {
        var e = bledSession(20)
        let aside = ["All right, we will wait a couple more minutes and then we can get started.",
                     "Hope everyone is having a good week so far, let us see here.",
                     "Was there anything else on your point, or was that pretty much everything?",
                     "Well, hope you have a good weekend and I will see you next week."]
        for (i, text) in aside.enumerated() {
            e.append(entry(500000 + Double(i * 6000), 500000 + Double(i * 6000) + 5000, text, MIC))
        }
        let r = suppress(sortByStart(e))
        XCTAssertEqual(r.entries.filter { $0.speaker == MIC }.count, aside.count, "the aside is kept in full")
        XCTAssertEqual(r.suppressed, 20)
    }

    func testShortFragmentsDroppedOnlyWhereBleedIsDense() {
        var dense = bledSession(20)
        dense.append(entry(100000, 104000, "All right, Jamie, good to see you.", SYSTEM))
        dense.append(entry(100100, 100900, "Alright, Jamie.", MIC))
        XCTAssertEqual(suppress(sortByStart(dense)).entries.filter { $0.speaker == MIC }.count, 0)

        var sparse = bledSession(20)
        sparse.append(entry(900000, 904000, "All right, Jamie, good to see you.", SYSTEM))
        sparse.append(entry(900100, 900900, "Alright, Jamie.", MIC))
        XCTAssertEqual(suppress(sortByStart(sparse)).entries.filter { $0.speaker == MIC }.count, 1)
    }

    func cleanSession() -> [TranscriptEntry] {
        var e: [TranscriptEntry] = []
        for i in 0..<20 {
            e.append(entry(Double(i * 10000), Double(i * 10000 + 4000), "The remote side says something number \(i).", SYSTEM))
            e.append(entry(Double(i * 10000 + 5000), Double(i * 10000 + 9000), "And I reply with a different thought number \(i).", MIC))
        }
        return e
    }

    func testCleanSessionNeverReachesTheRelaxedPass() {
        let r = suppress(sortByStart(cleanSession()))
        XCTAssertFalse(r.relaxed)
        XCTAssertEqual(r.suppressed, 0)
        XCTAssertEqual(r.entries.count, 40)
    }

    func testOneAccidentalMatchDoesNotCondemnTheTrack() {
        var e = cleanSession()
        e.append(entry(300000, 304000, "So the deadline is the first of September.", SYSTEM))
        e.append(entry(300200, 304200, "So the deadline is the first of September.", MIC))
        let r = suppress(sortByStart(e))
        XCTAssertEqual(r.strictMatches, 1)
        XCTAssertLessThan(r.bleedRatio, 0.3)
        XCTAssertFalse(r.relaxed)
        XCTAssertEqual(r.suppressed, 1, "the echo itself is still dropped")
    }
}
