import CXNotesKit
import Foundation

// The prompt half of `services/summariser.js`: date framing, the single-track
// and speaker-aware prompts (byte-identical to the JS — the prompt text is
// product behaviour), and the generate-and-write entry points.
//
// Public surface:
//   Summariser(llm: LLMRunner)
//     .generateNotes(transcriptPath:progress:options:) async throws -> String        (path to *_notes.md)
//     .generateSessionNotes(mergedTranscriptPath:manifest:progress:options:) async throws -> String  (notes.md)
//   Summariser.buildNotesPrompt(transcript:transcriptPath:) -> String
//   Summariser.buildSessionPrompt(transcript:manifest:) -> String
//   Summariser.formatDateForPrompt(_:) / dateFraming(_:)

public struct Summariser: Sendable {
    public var llm: LLMRunner

    public init(llm: LLMRunner = LLMRunner()) { self.llm = llm }

    // MARK: Dates

    /// "Monday 17 March 2026 at 18:02" (UK style) from an ISO string or a
    /// directory-name timestamp like "2026-03-17_18-02-27"; nil on failure.
    public static func formatDateForPrompt(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let normalised = RX.replaceFirst(value, #"^(\d{4}-\d{2}-\d{2})_(\d{2})-(\d{2})-(\d{2})$"#, "$1T$2:$3:$4")
        guard let date = jsParseDate(normalised) else { return nil }
        return formatDateForPrompt(date)
    }

    public static func formatDateForPrompt(_ date: Date) -> String {
        let dayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let monthNames = ["January", "February", "March", "April", "May", "June",
                          "July", "August", "September", "October", "November", "December"]
        let c = localComponents(date)
        let dayName = dayNames[((c.weekday ?? 1) - 1) % 7]
        return "\(dayName) \(c.day ?? 0) \(monthNames[((c.month ?? 1) - 1) % 12]) \(c.year ?? 0) at \(pad2(c.hour ?? 0)):\(pad2(c.minute ?? 0))"
    }

    /// How the prompt talks about when the meeting happened. Both prompt
    /// builders share this pair so they cannot drift into dating notes differently.
    public static func dateFraming(_ when: String?) -> (dateInstruction: String, dateTitle: String) {
        guard let formatted = formatDateForPrompt(when) else {
            return ("Infer the meeting date if it's mentioned or implied.", "Meeting Notes [Include inferred date]")
        }
        // The title wants the date alone — drop the weekday and the time.
        let bare = RX.replaceFirst(RX.replaceFirst(formatted, #"^\w+ "#, ""), #" at .*$"#, "")
        return ("This meeting was recorded on \(formatted). Use this date in the title.", "Meeting Notes [\(bare)]")
    }

    /// Session directories are named `YYYY-MM-DD_HH-MM-SS_session`.
    static let sessionStamp = #"(\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2})_session"#

    // MARK: Prompts

    /// The single-track prompt: one unlabelled stream, so topic-shaped notes.
    public static func buildNotesPrompt(transcript: String, transcriptPath: String) -> String {
        let stamp = RX.match(sessionStamp, transcriptPath)?[1] ?? nil
        let (dateInstruction, dateTitle) = dateFraming(stamp)
        return """
        You write clear, structured notes from a meeting transcript. Read it and produce well-organised notes with accurate detail and concise wording. \(dateInstruction)

        Use these sections where the transcript supports them, and leave out any that it does not:

        ## \(dateTitle)

        ## Meeting Purpose
        What the meeting was for.

        ## Key Takeaways
        The decisions and outcomes that matter.

        ## Topics Discussed
        Organised by topic.

        ## Problems / Blockers
        Issues raised.

        ## Solutions / Proposals
        What was suggested in response.

        ## Action Items
        - [ ] One line per commitment, naming the owner where the transcript identifies one.

        ## Next Steps
        What happens after this meeting.

        Write in plain UK English. Use the real names, figures and technical detail the transcript contains, and add nothing it does not support — an absent section is better than an invented one.

        ---

        TRANSCRIPT:
        \(transcript)

        ---

        Write the notes now, following the structure above.
        """
    }

    /// `manifest.markers` as Kit markers, in stored order (the JS renders them
    /// unsorted; they were sorted when written).
    static func manifestMarkers(_ json: JSONValue) -> [Marker] {
        (json.arrayValue ?? []).map { m in
            let a = m["atMs"].doubleValue ?? 0
            return Marker(atMs: a.isFinite ? a : 0, at: m["at"].stringValue, offset: m["offset"].stringValue ?? "",
                          label: Markers.normaliseLabel(m["label"].stringValue))
        }
    }

    static func label(_ v: JSONValue, _ fallback: String) -> String {
        if let s = v.stringValue, !s.isEmpty { return s }
        return fallback
    }

    /// The speaker-aware prompt for a merged dual-track transcript.
    public static func buildSessionPrompt(transcript: String, manifest: JSONValue) -> String {
        let systemLabel = label(manifest["tracks"]["system"]["label"], "Remote")
        let micLabel = label(manifest["tracks"]["mic"]["label"], "Me")
        let ctx = manifest["meetingContext"]

        // Title, invite list and agenda — everything known BEFORE anyone spoke,
        // rendered as "Invited", never "Participants" (gotcha #20).
        let contextBlock = MeetingContextBlock.render(ctx, systemLabel: systemLabel)
        // Live markers (invariant #16). Empty list → empty string → a prompt
        // byte-identical to before the feature.
        let markersBlock = manifest["markers"].arrayValue.map { $0.isEmpty ? "" : Markers.renderBlock(manifestMarkers(.array($0)), speakerLabel: micLabel) } ?? ""
        // Text read off captured slides. Same contract.
        let slidesBlock = SlideText.renderSlidesBlock(json: manifest["slideText"])
        // Names the meeting app was showing. Same contract.
        let speakerBlock = SpeakerNames.renderSpeakerBlock(json: manifest["speakerTimeline"], systemLabel: systemLabel)

        let (dateInstruction, dateTitle) = dateFraming(manifest["startTime"].stringValue)

        return """
        You create clear and structured meeting notes from a dual-track transcript. The transcript has two speakers:
        - "\(systemLabel)" — the remote participant(s) heard through system audio
        - "\(micLabel)" — the local user speaking into their microphone
        \(contextBlock)\(markersBlock)\(slidesBlock)\(speakerBlock)
        Read the transcript and produce well-organised, speaker-aware notes with accurate detail and concise wording. \(dateInstruction)

        Use the following sections when they apply:

        ## \(dateTitle)

        ## Participants
        List only the speakers the transcript itself supports — someone who speaks, or whom a speaker addresses by name. This is a record of who was in the meeting, so do not pad it from an invite list, and mark anyone you could not identify as unidentified rather than guessing at a name.

        ## Meeting Purpose
        Brief summary of what this meeting was about.

        ## Key Takeaways
        The most important outcomes or decisions.

        ## Topics Discussed
        Organised by topic, noting who raised each point.

        ## Action Items
        All action items with owner attribution:
        - [ ] [Owner] Action item description

        ## My Commitments
        Things "\(micLabel)" agreed to do or follow up on.

        ## Their Commitments
        Things "\(systemLabel)" agreed to do or follow up on.

        ## Problems / Blockers
        Any issues raised, noting who raised them.

        ## Solutions / Proposals
        Solutions discussed, noting who proposed them.

        ## Next Steps
        Agreed next steps and timeline.

        Write in plain UK English. Keep each section brief but complete. Do not invent details that aren't supported by the transcript. Attribute statements and commitments to the correct speaker.

        ---

        TRANSCRIPT:
        \(transcript)

        ---

        Generate comprehensive speaker-aware meeting notes following the format above. Be concise but thorough.
        """
    }

    // MARK: Generate

    /// Notes from a single-track transcript, written beside it as `*_notes.md`.
    @discardableResult
    public func generateNotes(transcriptPath: String, progress: ((Int) -> Void)? = nil,
                              options: LLMOptions = LLMOptions()) async throws -> String {
        guard FS.exists(transcriptPath), let transcript = FS.readText(transcriptPath) else {
            throw CXNotesError("No transcript at \(transcriptPath)")
        }
        if transcript.jsTrim.isEmpty {
            throw CXNotesError("That transcript has no text in it, so there is nothing to summarise.")
        }
        // `String.replace` with a string pattern: the first occurrence only.
        let outputPath: String
        if let r = transcriptPath.range(of: "_transcript.txt") {
            outputPath = transcriptPath.replacingCharacters(in: r, with: "_notes.md")
        } else {
            // A transcript not named `*_transcript.txt` (a user-picked file)
            // used to get notes written OVER it — JS `.replace` left the path
            // unchanged. Write beside it instead; the transcript is the only
            // copy of the meeting's text.
            outputPath = transcriptPath.deletingPathExtension + "_notes.md"
        }
        cxlog.info("Summarising \(transcriptPath)")
        let prompt = Self.buildNotesPrompt(transcript: transcript, transcriptPath: transcriptPath)
        let notes = try await llm.runLLM(prompt, progress: progress, options: options)
        try Self.writeNotes(notes, to: outputPath, sparing: transcriptPath)
        cxlog.info("Notes generated successfully: \(outputPath)")
        return outputPath
    }

    /// Speaker-aware notes from a merged dual-track transcript → `notes.md`.
    @discardableResult
    public func generateSessionNotes(mergedTranscriptPath: String, manifest: JSONValue, progress: ((Int) -> Void)? = nil,
                                     options: LLMOptions = LLMOptions()) async throws -> String {
        guard FS.exists(mergedTranscriptPath), let transcript = FS.readText(mergedTranscriptPath) else {
            throw CXNotesError("Merged transcript not found: \(mergedTranscriptPath)")
        }
        if transcript.jsTrim.isEmpty {
            throw CXNotesError("Merged transcript is empty. Cannot generate notes.")
        }
        let outputPath = join(mergedTranscriptPath.deletingLastPathComponent, "notes.md")

        let systemLabel = Self.label(manifest["tracks"]["system"]["label"], "Remote")
        let micLabel = Self.label(manifest["tracks"]["mic"]["label"], "Me")
        cxlog.info("Generating speaker-aware notes from: \(mergedTranscriptPath)")
        cxlog.info("Speakers: \(systemLabel) (system), \(micLabel) (mic)")
        if let title = manifest["meetingContext"]["title"].stringValue, !title.isEmpty { cxlog.info("Meeting context: \(title)") }
        if let n = manifest["markers"].arrayValue?.count, n > 0 { cxlog.info("Including \(n) live marker(s) in the summary prompt") }
        if let n = manifest["slideText"].arrayValue?.count, n > 0 { cxlog.info("Including \(n) slide keyframe(s) in the summary prompt") }
        if let n = manifest["speakerTimeline"].arrayValue?.count, n > 0 { cxlog.info("Including \(n) on-screen speaker name(s) in the summary prompt") }

        let prompt = Self.buildSessionPrompt(transcript: transcript, manifest: manifest)
        let notes = try await llm.runLLM(prompt, progress: progress, options: options)
        try Self.writeNotes(notes, to: outputPath, sparing: mergedTranscriptPath)
        cxlog.info("Notes generated successfully: \(outputPath)")
        return outputPath
    }

    /// Write notes to a path DERIVED from the transcript's, never onto the
    /// transcript itself — it is the only copy of the meeting's text. A
    /// symlink at the notes path that resolves to the transcript is refused;
    /// any other symlink is replaced rather than followed, because the write
    /// is a temp file + rename (third review, item 4).
    static func writeNotes(_ notes: String, to outputPath: String, sparing inputPath: String) throws {
        let resolvedOutput = URL(fileURLWithPath: outputPath).resolvingSymlinksInPath().path
        let resolvedInput = URL(fileURLWithPath: inputPath).resolvingSymlinksInPath().path
        if resolvedOutput == resolvedInput || outputPath == inputPath {
            throw CXNotesError("Refusing to write notes to \(outputPath): it resolves to the transcript \(inputPath)")
        }
        guard AtomicFile.write(Data(notes.utf8), to: outputPath) else {
            throw CXNotesError("Could not write notes to \(outputPath)")
        }
    }
}
