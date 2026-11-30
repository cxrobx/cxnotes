import CXNotesKit
import Foundation

// Ports of `services/meetingContextBlock.js`, `services/speakerNames.js` and
// `services/slideText.js` — the blocks spliced into the summary prompt.
//
// All three share the markers contract (invariant #16): nothing to say →
// empty string → a prompt byte-identical to one from before the feature.
//
// Public surface:
//   MeetingContextBlock.render(_ ctx: JSONValue, systemLabel:) -> String
//   SpeakerSegment, ScreenTextSample
//   SpeakerNames.parseScreenTextCsv / normaliseName / looksLikeName / parseRoster /
//     matchRoster / bestNameInSample / buildSpeakerTimeline / renderSpeakerBlock
//   Slide, SlideOCRResult
//   SlideText.runSlideOcr / condenseSlide / renderSlidesBlock / bindSlidesToTranscript / writeSlidesJson

// MARK: - Meeting context (gotcha #20, speaker names)

/// What was known about a meeting BEFORE anyone spoke — title, invite list,
/// agenda.
///
/// An invite list is a list of people who were ASKED, not a record of who
/// turned up. Rendering it as `- Participants:` next to a `## Participants`
/// section to fill in turned a guest list into an attendance list (2026-08-21).
/// The careful path (speaker names) went quiet and this one spoke in its
/// place, so the guard belongs here too: it is labelled "Invited (NOT an
/// attendance record)" and is a SPELLING reference only.
public enum MeetingContextBlock {
    public static func render(_ ctx: JSONValue, systemLabel: String? = nil) -> String {
        let label = (systemLabel?.isEmpty == false) ? systemLabel! : "Remote"
        let context: JSONValue = ctx.objectValue != nil ? ctx : .object([:])

        let title = str(context["title"])
        let participants = str(context["participants"])
        let agenda = str(context["agenda"])

        if title.isEmpty && participants.isEmpty && agenda.isEmpty { return "" }

        var block = "\n\nMeeting context, known before the meeting started:\n"
        if !title.isEmpty { block += "- Meeting title: \(title)\n" }
        // "Invited", never "Participants" — the section heading the model has to
        // fill in is called Participants, and an exact word match invites a copy.
        if !participants.isEmpty { block += "- Invited (from the invitation, NOT an attendance record): \(participants)\n" }
        if !agenda.isEmpty { block += "- Agenda/notes: \(agenda)\n" }

        block += "\nThis was all written before anyone spoke."
        if !agenda.isEmpty { block += " Reference the agenda topics where the transcript covers them." }

        if !participants.isEmpty {
            block += "\n\nThe invited list is a SPELLING REFERENCE for names that do appear in the "
                + "transcript, and nothing more. People are routinely invited and do not attend, and "
                + "people attend who were never invited. So:\n"
                + "- Build the Participants section from the TRANSCRIPT, not from the invited list.\n"
                + "- Do not list an invited person as present unless the transcript shows them speaking, "
                + "or shows someone addressing them by name.\n"
                + "- If someone clearly spoke but cannot be identified, keep \"\(label)\" rather than "
                + "assigning them one of the invited names. An unnamed speaker is honest; a wrong name "
                + "survives into the note, into the vault, and into whatever gets sent to the other person.\n"
                + "- If the transcript names someone who is not on the invited list, use that name. The "
                + "list is incomplete far more often than it is wrong.\n"
                + "- Transcripts mis-hear names constantly, and greetings and asides are the worst of it. "
                + "A name that appears exactly once, matches nobody on the invited list, and is never used "
                + "again is far more likely to be a mis-transcription than a person — leave it out rather "
                + "than listing it. Where a transcribed name is close to an invited one, prefer the invited "
                + "spelling.\n"
        }
        return block
    }

    static func str(_ v: JSONValue) -> String { v.stringValue?.jsTrim ?? "" }
}

// MARK: - Speaker names

/// One sample of the helper's `screen_text.csv`.
public struct ScreenTextSample: Equatable, Sendable {
    public var offsetMs: Double
    public var mode: String
    public var lines: [String]
    public init(offsetMs: Double, mode: String = "meeting-window", lines: [String]) {
        self.offsetMs = offsetMs; self.mode = mode; self.lines = lines
    }
}

/// A "who was on screen" range.
public struct SpeakerSegment: Equatable, Sendable {
    public var fromMs: Double
    public var toMs: Double
    public var name: String
    /// "roster" or "screen".
    public var source: String
    public init(fromMs: Double, toMs: Double, name: String, source: String) {
        self.fromMs = fromMs; self.toMs = toMs; self.name = name; self.source = source
    }

    public var json: JSONValue {
        ["fromMs": .number(fromMs), "toMs": .number(toMs), "name": .string(name), "source": .string(source)]
    }

    /// From `manifest.speakerTimeline` entries; nil for anything malformed.
    public init?(json: JSONValue) {
        guard json.objectValue != nil else { return nil }
        self.init(fromMs: json["fromMs"].doubleValue ?? .nan, toMs: json["toMs"].doubleValue ?? .nan,
                  name: json["name"].stringValue ?? "", source: json["source"].stringValue ?? "")
    }
}

/// Real speaker names, read off the meeting window's own UI.
///
/// These names are never written INTO the transcript. A confidently wrong name
/// is worse than an honest "Remote": it survives into the note, the vault, and
/// whatever gets sent to the other person. They are offered to the summariser
/// as a timeline of who was ON SCREEN, with the caveat that the transcript wins.
public enum SpeakerNames {
    /// UI chrome that is shaped like a name and is not one.
    public static let uiStopwords: Set<String> = [
        "mute", "unmute", "muted", "start video", "stop video", "participants", "chat",
        "share screen", "stop share", "sharing", "record", "recording", "reactions",
        "apps", "whiteboards", "more", "leave", "leave meeting", "end", "end meeting",
        "view", "speaker", "gallery", "gallery view", "speaker view", "you", "host",
        "co-host", "cohost", "meeting", "zoom", "zoom meeting", "google meet", "teams",
        "microsoft teams", "present now", "presenting", "raise hand", "lower hand",
        "turn on captions", "turn off captions", "captions", "leave call", "details",
        "info", "people", "activities", "security", "invite", "settings", "more options",
        "screen sharing", "stop sharing", "audio settings", "video settings", "breakout rooms",
        "polls", "live transcript", "closed caption", "enter full screen", "exit full screen",
        "unmute me", "ask to unmute", "waiting room", "admit", "admit all", "copy link",
        "add people", "search", "home", "back", "next", "done", "cancel", "save", "open",
    ]

    /// Particles that may appear lowercase inside a real name.
    static let nameParticles: Set<String> = ["van", "von", "der", "de", "del", "della", "da", "di", "du", "la", "le", "bin", "al", "mc", "mac", "ter", "ten"]

    /// A sample must hold a name this long to become a timeline entry.
    public static let minSegmentMs: Double = 3000

    public static func parseScreenTextCsv(_ csvText: String?) -> [ScreenTextSample] {
        var rows: [ScreenTextSample] = []
        for raw in (csvText ?? "").components(separatedBy: "\n") {
            let line = raw.jsTrim
            if line.isEmpty || line.hasPrefix("offset_ms,") { continue }
            guard let m = RX.match(#"^(\d+),([^,]*),"(.*)"$"#, line), let off = Double(m[1] ?? "") else { continue }
            rows.append(ScreenTextSample(offsetMs: off, mode: m[2] ?? "",
                                         lines: (m[3] ?? "").components(separatedBy: "|").map { $0.jsTrim }.filter { !$0.isEmpty }))
        }
        return rows
    }

    /// Strip the decoration meeting UIs hang off a display name.
    public static func normaliseName(_ text: String?) -> String {
        var s = text ?? ""
        // "Name (Host)", "Name (she/her)"
        s = RX.replaceFirst(s, #"\s*\([^)]*\)\s*$"#, "")
        // "Name, Author" — the role after a comma is not the name
        s = RX.replaceFirst(s, #",\s*[^,]{2,40}$"#, "")
        return RX.replaceAll(s, #"\s+"#, " ").jsTrim
    }

    /// Deliberately strict: a false positive is a wrong name in a meeting note.
    public static func looksLikeName(_ text: String) -> Bool {
        let name = normaliseName(text)
        if name.isEmpty || name.jsLength < 3 || name.jsLength > 40 { return false }
        if uiStopwords.contains(name.lowercased()) { return false }
        if RX.test(#"\d"#, name) { return false }
        if RX.test(#"[@/\\<>|#*_=+{}\[\]]"#, name) { return false }
        if RX.test(#"[.!?]$"#, name) { return false }

        let words = name.components(separatedBy: " ")
        if words.count < 1 || words.count > 4 { return false }
        // A single word is only weakly a name — "Recording" passes every other test.
        if words.count == 1 { return false }

        return words.allSatisfy { word in
            let bare = RX.replaceAll(word, #"[.'’-]"#, "")
            if bare.isEmpty { return false }
            if nameParticles.contains(word.lowercased()) { return true }
            if !RX.test(#"^[A-Z]"#, word) { return false }
            // Reject SHOUTED words — slide headings, not names.
            return !(bare.jsLength > 2 && bare == bare.uppercased())
        }
    }

    public static func parseRoster(_ participants: String?) -> [String] {
        RX.split(participants ?? "", #"[,;\n]"#)
            .map { normaliseName($0) }
            .filter { $0.jsLength >= 3 && $0.components(separatedBy: " ").count <= 5 }
    }

    /// OCR drops and mangles characters, so match on the surname plus a
    /// first-initial agreement. Returns the roster's (trusted) spelling.
    public static func matchRoster(_ candidate: String, _ roster: [String]) -> String? {
        let name = normaliseName(candidate).lowercased()
        if name.isEmpty { return nil }
        for entry in roster {
            let known = entry.lowercased()
            if known == name { return entry }
            let knownWords = known.components(separatedBy: " ").filter { !$0.isEmpty }
            let nameWords = name.components(separatedBy: " ").filter { !$0.isEmpty }
            if knownWords.isEmpty || nameWords.isEmpty { continue }
            let knownSurname = knownWords.last!, nameSurname = nameWords.last!
            let shorter = knownSurname.jsLength <= nameSurname.jsLength ? knownSurname : nameSurname
            let longer = shorter == knownSurname ? nameSurname : knownSurname
            // A truncated surname is the ordinary OCR failure, so a prefix counts —
            // from four characters, and only when the first initials agree.
            if shorter.jsLength >= 4 && longer.hasPrefix(shorter) {
                if knownWords[0].jsSlice(0, 1) == nameWords[0].jsSlice(0, 1) { return entry }
            }
        }
        return nil
    }

    public static func bestNameInSample(_ lines: [String], roster: [String] = []) -> (name: String, source: String)? {
        let candidates = lines.map { normaliseName($0) }.filter { looksLikeName($0) }
        if candidates.isEmpty { return nil }
        for c in candidates {
            if let matched = matchRoster(c, roster) { return (matched, "roster") }
        }
        // Otherwise the first name-shaped label — a guess, labelled as one.
        return (candidates[0], "screen")
    }

    public static func buildSpeakerTimeline(_ samples: [ScreenTextSample]?, roster: [String] = [],
                                            minSegmentMs: Double? = nil, endMs: Double? = nil) -> [SpeakerSegment] {
        let minSegment = minSegmentMs ?? Self.minSegmentMs
        let ordered = (samples ?? []).filter { $0.offsetMs.isFinite }.enumerated().sorted { a, b in
            a.element.offsetMs == b.element.offsetMs ? a.offset < b.offset : a.element.offsetMs < b.element.offsetMs
        }.map(\.element)

        var segments: [SpeakerSegment] = []
        for sample in ordered {
            guard let best = bestNameInSample(sample.lines, roster: roster) else { continue }
            if var last = segments.last, last.name == best.name {
                last.toMs = sample.offsetMs
                // A roster confirmation anywhere in the run upgrades the whole run.
                if best.source == "roster" { last.source = "roster" }
                segments[segments.count - 1] = last
                continue
            }
            if !segments.isEmpty { segments[segments.count - 1].toMs = max(segments[segments.count - 1].toMs, sample.offsetMs) }
            segments.append(SpeakerSegment(fromMs: sample.offsetMs, toMs: sample.offsetMs, name: best.name, source: best.source))
        }
        if !segments.isEmpty, let endMs, endMs.isFinite {
            segments[segments.count - 1].toMs = max(segments[segments.count - 1].toMs, endMs)
        }
        // A name that flickered for one sample is OCR noise, not a speaker turn.
        return segments.filter { $0.toMs - $0.fromMs >= minSegment }
    }

    /// The timeline for the summariser prompt; empty string when there is none.
    public static func renderSpeakerBlock(_ timeline: [SpeakerSegment], systemLabel: String? = nil, maxSegments: Int? = nil) -> String {
        if timeline.isEmpty { return "" }
        let label = (systemLabel?.isEmpty == false) ? systemLabel! : "Remote"
        let cap = (maxSegments ?? 0) > 0 ? maxSegments! : 60
        let shown = Array(timeline.prefix(cap))

        var block = "\n\nNames shown on screen by the meeting app while \"\(label)\" was speaking, "
            + "timestamped on the same clock as the transcript:\n\n"
        block += shown.map { seg in
            "[\(TranscriptMerger.formatTimestamp(seg.fromMs)) - \(TranscriptMerger.formatTimestamp(seg.toMs))] \(seg.name)"
                + (seg.source == "roster" ? "" : " (read from screen, unconfirmed)")
        }.joined(separator: "\n")
        if timeline.count > shown.count {
            block += "\n(+\(timeline.count - shown.count) further name changes not listed)"
        }
        block += "\n\nThese are the meeting app's own participant labels, read by OCR. They indicate who was being "
            + "SHOWN as the active speaker, which is usually but not always who was talking. Use them to replace "
            + "\"\(label)\" with real names where the timing and the content agree. Where they conflict with the "
            + "transcript, or where you are unsure, keep \"\(label)\" rather than guess a name — a wrongly "
            + "attributed quote is worse than an unattributed one.\n"
        return block
    }

    /// From `manifest.speakerTimeline` (non-arrays read as empty).
    public static func renderSpeakerBlock(json: JSONValue, systemLabel: String? = nil) -> String {
        renderSpeakerBlock((json.arrayValue ?? []).compactMap { SpeakerSegment(json: $0) }, systemLabel: systemLabel)
    }
}

// MARK: - Slide text

/// One OCR'd keyframe.
public struct Slide: Equatable, Sendable {
    public var file: String
    public var offsetMs: Double?
    public var text: String
    public var lines: [String]
    /// The helper's full record, so `slides.json` round-trips unknown keys.
    public var raw: JSONValue

    public init(file: String, offsetMs: Double?, text: String = "", lines: [String] = []) {
        self.file = file; self.offsetMs = offsetMs; self.text = text; self.lines = lines
        self.raw = ["file": .string(file), "offsetMs": offsetMs.map(JSONValue.number) ?? .null,
                    "text": .string(text), "lines": .array(lines.map(JSONValue.string))]
    }

    public init?(json: JSONValue) {
        guard json.objectValue != nil else { return nil }
        file = json["file"].stringValue ?? ""
        offsetMs = json["offsetMs"].doubleValue
        text = json["text"].stringValue ?? ""
        lines = (json["lines"].arrayValue ?? []).map { $0.stringValue ?? jsonDisplay($0) }
        raw = json
    }
}

/// `String(v)` for a non-string array element.
func jsonDisplay(_ v: JSONValue) -> String {
    switch v {
    case .null: return "null"
    case .bool(let b): return b ? "true" : "false"
    case .number(let n): return jsNumber(n)
    case .string(let s): return s
    default: return v.serializedString(pretty: false)
    }
}

public struct SlideOCRResult: Sendable {
    public let slides: [Slide]
    public let error: String?
}

/// Text read off captured slides. The governing rule: slide text is CONTEXT,
/// never quotation — OCR on a compressed screen capture mangles surnames,
/// numbers and figures, so the prompt says so explicitly.
public enum SlideText {
    /// Slides beyond this many are summarised as a count rather than listed.
    public static let maxSlidesInPrompt = 40
    /// Characters of OCR text carried per slide.
    public static let maxCharsPerSlide = 600

    /// OCR every keyframe in a slides directory via the slide helper's `--ocr`
    /// mode. OCR failing costs slide TEXT, not slides and not the note, so this
    /// never throws.
    /// - Parameter exec: runs the helper and returns stdout (injectable for tests).
    public static func runSlideOcr(binaryPath: String?, slidesDir: String?,
                                   exists: (String) -> Bool = FS.exists,
                                   exec: (String, [String]) throws -> String = defaultExec) -> SlideOCRResult {
        guard let binaryPath, !binaryPath.isEmpty, exists(binaryPath) else {
            return SlideOCRResult(slides: [], error: "the sck-slide-capture helper was not found")
        }
        guard let slidesDir, !slidesDir.isEmpty, exists(slidesDir) else { return SlideOCRResult(slides: [], error: nil) }
        do {
            let stdout = try exec(binaryPath, ["--ocr", slidesDir])
            let parsed = try JSONValue.parse(stdout)
            let slides = (parsed["slides"].arrayValue ?? []).compactMap { Slide(json: $0) }
            return SlideOCRResult(slides: slides, error: nil)
        } catch {
            return SlideOCRResult(slides: [], error: error.localizedDescription)
        }
    }

    /// Synchronous run-to-completion of the helper (the JS used `execFileSync`).
    public static func defaultExec(_ binary: String, _ args: [String]) throws -> String {
        guard let result = ProcessRunner.runSync(binary, args) else { throw CXNotesError("Failed to start \(binary)") }
        guard result.succeeded else {
            throw CXNotesError("Command failed: \(binary) \(args.joined(separator: " "))\n\(result.stderr)")
        }
        return result.stdout
    }

    /// Collapse OCR lines into a compact single-line summary of a slide.
    public static func condenseSlide(_ slide: Slide, limit: Int = maxCharsPerSlide) -> String {
        let lines = !slide.lines.isEmpty ? slide.lines : slide.text.components(separatedBy: "\n")
        let cleaned = lines.map { $0.jsTrim }.filter { !$0.isEmpty }
            // Single stray characters are OCR noise from window chrome, not content.
            .filter { $0.jsLength > 1 }
        let joined = cleaned.joined(separator: " · ")
        if joined.jsLength <= limit { return joined }
        return "\(joined.jsSlice(0, limit - 1).jsTrimEnd)…"
    }

    /// Slide text for the summariser prompt; empty string when there is none.
    public static func renderSlidesBlock(_ slides: [Slide], maxSlides: Int? = nil, maxCharsPerSlide: Int? = nil) -> String {
        let list = slides.filter { $0.offsetMs?.isFinite == true }
        if list.isEmpty { return "" }
        let cap = (maxSlides ?? 0) > 0 ? maxSlides! : maxSlidesInPrompt
        let limit = (maxCharsPerSlide ?? 0) > 0 ? maxCharsPerSlide! : Self.maxCharsPerSlide

        let ordered = stableSortedByOffset(list)
        let shown = Array(ordered.prefix(cap))
        let rows = shown.compactMap { slide -> String? in
            let body = condenseSlide(slide, limit: limit)
            return body.isEmpty ? nil : "[\(TranscriptMerger.formatTimestamp(slide.offsetMs!))] \(body)"
        }
        if rows.isEmpty { return "" }

        var block = "\n\nSlides shown on screen during the meeting, timestamped on the same clock as the transcript:\n\n"
        block += rows.joined(separator: "\n")
        if ordered.count > shown.count {
            block += "\n(+\(ordered.count - shown.count) further slides not listed)"
        }
        block += "\n\nThis text was read off screenshots by OCR, so treat it as context rather than quotation — "
            + "names, figures and punctuation may be misread. Use it to know WHAT was on screen and WHEN, and to "
            + "align the discussion to the slide being shown. Where a slide and the transcript disagree, the "
            + "transcript is the better source. Never present OCR text as a verbatim quote.\n"
        return block
    }

    /// From `manifest.slideText` (non-arrays read as empty).
    public static func renderSlidesBlock(json: JSONValue) -> String {
        renderSlidesBlock((json.arrayValue ?? []).compactMap { Slide(json: $0) })
    }

    static func stableSortedByOffset(_ slides: [Slide]) -> [Slide] {
        slides.enumerated().sorted { a, b in
            let x = a.element.offsetMs ?? 0, y = b.element.offsetMs ?? 0
            return x == y ? a.offset < b.offset : x < y
        }.map(\.element)
    }

    /// Attach to each transcript entry the slide on screen at the time. A slide
    /// stays "in effect" from when it appears until the next one does.
    public static func bindSlidesToTranscript(_ entries: [TranscriptEntry], _ slides: [Slide]) -> [(entry: TranscriptEntry, slide: Slide?)] {
        let list = stableSortedByOffset(slides.filter { $0.offsetMs?.isFinite == true })
        if list.isEmpty { return entries.map { ($0, nil) } }
        var cursor = -1
        return entries.map { entry in
            while cursor + 1 < list.count && list[cursor + 1].offsetMs! <= entry.start { cursor += 1 }
            return (entry, cursor >= 0 ? list[cursor] : nil)
        }
    }

    /// Write the OCR results beside the keyframes, as the durable record.
    @discardableResult
    public static func writeSlidesJson(_ slidesDir: String?, _ slides: [Slide],
                                       write: (String, String) throws -> Void = { path, body in
                                           guard FS.writeText(body, to: path) else { throw CXNotesError("write failed") }
                                       }) -> String? {
        guard let slidesDir, !slidesDir.isEmpty, !slides.isEmpty else { return nil }
        let target = join(slidesDir, "slides.json")
        let body = JSONValue.object(["slides": .array(slides.map(\.raw))]).serializedString(pretty: true)
        do { try write(target, body); return target } catch { return nil }
    }
}
