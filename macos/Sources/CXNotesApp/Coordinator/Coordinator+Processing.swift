import Foundation
import CXNotesKit
import CXNotesRecording
import CXNotesFiling
import CXNotesProcessing

extension Coordinator {
    // MARK: Progress broadcast

    /// Broadcast processing progress and remember it for `processing:status`.
    func broadcastProgress(_ path: String, _ stage: String, _ progress: Int, _ message: String) {
        processingState = ["path": .string(path), "stage": .string(stage), "progress": .number(Double(progress)),
                           "message": .string(message)]
        emit("processing:progress", processingState)
    }

    /// Mark processing complete; tell the settings window to refresh its list.
    func broadcastComplete(_ errorMessage: String? = nil) {
        let completed = processingState["path"]
        processingState = .null
        emit("processing:complete", errorMessage.map { ["error": .string($0)] } ?? .null)
        emit("recordings:changed", ["completedPath": completed])
        pushPanelState()
    }

    /// Progress callbacks from the services arrive on their own queues.
    nonisolated func onMain(_ work: @escaping @MainActor () -> Void) {
        Task { @MainActor in work() }
    }

    // MARK: Titles

    /// A readable note title for flat transcript/note files.
    static func buildSingleTrackNoteTitle(_ filepath: String) -> String {
        var base = filepath.lastPathComponent.deletingPathExtension
        for suffix in ["_transcript", "_notes"] where base.lowercased().hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
        }
        let trimmed = base.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "Meeting summary" : trimmed
    }

    static func buildSessionNoteTitle(_ manifest: JSONValue) -> String {
        let t = manifest["meetingContext"]["title"].stringValue ?? ""
        return t.isEmpty ? "Meeting summary" : t
    }

    /// Best-effort capture of when a single-track artefact was created.
    static func getFileStartTime(_ path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let created = attrs[.creationDate] as? Date else { return nil }
        return JSDate.isoString(created)
    }

    // MARK: Single-track pipeline

    /// Transcribe a single-track recording and generate meeting notes.
    public func processRecording(_ wavPath: String, duration: Double? = nil) async {
        let outputDir = outputDirectory
        do {
            setTrayToolTip("Trimming silence...")
            log("Trimming silence from: \(wavPath)")
            broadcastProgress(wavPath, "Trimming", 0, "Trimming silence from recording...")
            let trim = await services.trimSilence(wavPath)
            if trim.trimmed { log("Silence trimmed: saved \((trim.savedBytes ?? 0) / 1024) KB") }
            else if trim.allSilence == true { warn("Recording appears to be all silence") }

            setTrayToolTip("Transcribing audio...")
            log("Transcribing \(wavPath)")
            let transcriptPath = try await services.transcribe(wavPath, outputDir) { [weak self] p in
                self?.onMain {
                    self?.setTrayToolTip("Transcribing: \(p)%")
                    self?.broadcastProgress(wavPath, "Transcribing", p, "Processing audio: \(p)%")
                }
            }
            log("Transcription complete: \(transcriptPath)")

            setTrayToolTip("Generating notes...")
            broadcastProgress(wavPath, "Summarising", 0, "Generating notes...")
            let notesPath = try await services.generateNotes(transcriptPath, summaryProgress(wavPath), llmOptions())

            let filed = try await fileAndExportNotes(notesPath, FileOptions(title: Self.buildSingleTrackNoteTitle(transcriptPath),
                                                                        startTime: Self.getFileStartTime(wavPath)))
            log("Note generation complete: \(notesPath)")
            log("Obsidian note exported: \(filed.obsidianPath ?? "none")")
            setTrayToolTip("CXNotes")
            broadcastComplete()
            showNotification("Processing Complete", "Meeting notes generated successfully!")
        } catch {
            self.error("Processing failed: \(error.localizedDescription)")
            setTrayToolTip("CXNotes")
            broadcastComplete(error.localizedDescription)
            showNotification("Processing Error", "Failed: \(Self.firstLine(error))", isError: true)
        }
    }

    /// A throttled (2/s) summarisation progress callback.
    func summaryProgress(_ path: String) -> (Int) -> Void {
        let last = UncheckedBox(LastUpdate())
        return { [weak self] p in
            let now = Date().timeIntervalSince1970 * 1000
            if now - last.value.at < 500 { return }
            last.value.at = now
            self?.onMain {
                self?.setTrayToolTip("Generating notes... (\(p)%)")
                self?.broadcastProgress(path, "Summarising", min(95, p), "Generating notes... (\(p)%)")
            }
        }
    }

    // MARK: Dual-track pipeline

    /// Transcribe both tracks, merge, and generate speaker-aware notes.
    public func processSession(_ sessionDir: String, duration: Double? = nil) async {
        let outputDir = outputDirectory
        do {
            let manifestPath = join(sessionDir, "manifest.json")
            guard var manifest = JSONFile.read(manifestPath), manifest.objectValue != nil else {
                throw CXNotesError("Session manifest not found: \(manifestPath)")
            }

            setTrayToolTip("Trimming silence...")
            log("Trimming silence from session tracks: \(sessionDir)")
            broadcastProgress(sessionDir, "Trimming", 0, "Trimming silence from audio tracks...")

            let systemFile = join(sessionDir, manifest["tracks"]["system"]["file"].stringValue ?? "system.wav")
            let micFile = join(sessionDir, manifest["tracks"]["mic"]["file"].stringValue ?? "mic.wav")

            // A stitched session must NOT be trimmed — neither track. The usual
            // reason a capture is restarted is that part one recorded nothing,
            // so the stitched track opens with minutes of padded zeroes;
            // trimming either head would shear off exactly the offset invariant
            // #22's padding exists to keep. A few MB is not worth a scrambled
            // transcript. (`trimSilence` is trailing-only since gotcha #23; this
            // stays as belt and braces.)
            let wasStitched = (manifest["tracks"]["system"]["parts"].arrayValue?.count ?? 0) > 1
            if wasStitched {
                log("Session was stitched from capture parts — skipping silence trim to preserve cross-track alignment")
            }
            let skip = TrimResult(trimmed: false, reason: "stitched")
            async let sysTrimTask = wasStitched ? skip : services.trimSilence(systemFile)
            async let micTrimTask = wasStitched ? skip : services.trimSilence(micFile)
            let (systemTrim, micTrim) = await (sysTrimTask, micTrimTask)

            if systemTrim.trimmed {
                log("System track: trimmed \((systemTrim.savedBytes ?? 0) / 1024) KB silence")
                manifest["tracks"]["system"]["silenceTrimmed"] = Self.trimJSON(systemTrim)
            }
            if micTrim.trimmed {
                log("Mic track: trimmed \((micTrim.savedBytes ?? 0) / 1024) KB silence")
                manifest["tracks"]["mic"]["silenceTrimmed"] = Self.trimJSON(micTrim)
            }

            // The definitive silence check, over every sample (gotcha #16). The
            // trim's own all-silence inference reached nobody but the console,
            // which is a large part of why silent recordings were filed as
            // successes; here it lands in the manifest the badge, panel and
            // note header read from.
            // Full-file scans: off the main thread (second review, item 5).
            let measure = services.measureWavPeak
            let systemPeak = await offMain { measure(systemFile) }
            let micPeak = await offMain { measure(micFile) }
            manifest["tracks"]["system"]["silent"] = .bool(systemPeak?.silent ?? false)
            manifest["tracks"]["system"]["peak"] = systemPeak.map { .number(Double($0.peak)) } ?? .null
            manifest["tracks"]["mic"]["silent"] = .bool(micPeak?.silent ?? false)
            manifest["tracks"]["mic"]["peak"] = micPeak.map { .number(Double($0.peak)) } ?? .null
            if let p = systemPeak, p.silent { warn("System track is digitally silent (\(p.samples) samples, peak 0)") }
            if let p = micPeak, p.silent { warn("Mic track is digitally silent (\(p.samples) samples, peak 0)") }
            if systemTrim.allSilence == true { warn("System track appears to be all silence") }
            if micTrim.allSilence == true { warn("Mic track appears to be all silence") }
            JSONFile.write(manifest, to: manifestPath)

            setTrayToolTip("Transcribing dual tracks...")
            log("Starting session transcription for: \(sessionDir)")
            let transcripts = try await services.transcribeSession(sessionDir, outputDir, { [weak self] p in
                self?.onMain {
                    self?.setTrayToolTip("Transcribing: \(p)%")
                    self?.broadcastProgress(sessionDir, "Transcribing", p, "Processing dual tracks: \(p)%")
                }
            }, store.get("useSharedTranscript").boolValue != false)
            log("Transcription complete. Merged: \(transcripts.mergedTranscript)")

            let out = try await summariseAndFileSession(sessionDir, transcripts.mergedTranscript)
            log("Note generation complete: \(out.notesPath)")
            log("Obsidian note exported: \(out.obsidianPath ?? "none")")
            setTrayToolTip("CXNotes")
            broadcastComplete()
            showNotification("Processing Complete", "Speaker-aware meeting notes generated!")
        } catch {
            self.error("Session processing failed: \(error.localizedDescription)")
            setTrayToolTip("CXNotes")
            broadcastComplete(error.localizedDescription)
            showNotification("Processing Error", "Failed: \(Self.firstLine(error))", isError: true)
            recordProcessingFailure(sessionDir, error)
        }
    }

    static func trimJSON(_ t: TrimResult) -> JSONValue {
        var o: [String: JSONValue] = ["trimmed": .bool(t.trimmed)]
        if let v = t.originalSize { o["originalSize"] = .number(Double(v)) }
        if let v = t.trimmedSize { o["trimmedSize"] = .number(Double(v)) }
        if let v = t.savedBytes { o["savedBytes"] = .number(Double(v)) }
        if let v = t.edge { o["edge"] = .string(v) }
        if let v = t.leadingSec { o["leadingSec"] = .number(v) }
        if let v = t.allSilence { o["allSilence"] = .bool(v) }
        return .object(o)
    }

    // MARK: Slides and speaker names

    /// Slide text for a session: cached if read before, OCR'd if not. Empty
    /// for every session without slides, keeping the prompt byte-identical.
    func readOrRunSlideOcr(_ sessionDir: String) async -> [Slide] {
        let slidesDir = join(sessionDir, SlideCapture.slidesDirname)
        guard FS.exists(slidesDir) else { return [] }
        let cached = join(slidesDir, "slides.json")
        if FS.exists(cached), let parsed = JSONFile.read(cached),
           let arr = parsed["slides"].arrayValue, !arr.isEmpty {
            log("Session has \(arr.count) slide keyframe(s) already read")
            return arr.compactMap { Slide(json: $0) }
        }
        let ocr = await services.slideOcr(slidesDir)
        if let err = ocr.error {
            // Costs slide TEXT, not the slides and not the note.
            warn("Slide OCR failed: \(err)")
            return []
        }
        if !ocr.slides.isEmpty {
            SlideText.writeSlidesJson(slidesDir, ocr.slides)
            log("Read text off \(ocr.slides.count) slide keyframe(s)")
        }
        return ocr.slides
    }

    /// The on-screen speaker timeline for a session, if one was sampled. The
    /// roster is what turns a shaky OCR label into a name worth using.
    func readSpeakerTimeline(_ sessionDir: String, _ manifest: JSONValue) -> [SpeakerSegment] {
        let csv = join(sessionDir, SlideCapture.slidesDirname, "screen_text.csv")
        guard FS.exists(csv), let text = FS.readText(csv) else { return [] }
        let samples = SpeakerNames.parseScreenTextCsv(text)
        guard !samples.isEmpty else { return [] }
        let roster = SpeakerNames.parseRoster(manifest["meetingContext"]["participants"].stringValue)
        let timeline = SpeakerNames.buildSpeakerTimeline(samples, roster: roster, endMs: manifest["duration"].doubleValue)
        if !timeline.isEmpty { log("Session has \(timeline.count) on-screen speaker name change(s)") }
        return timeline
    }

    // MARK: Summarise + file — shared by every path

    /// Summarise a session's merged transcript and file the note. Shared by
    /// the full pipeline, re-summarise and `process:full`, so the three can
    /// never disagree about markers, manifest bookkeeping or filing — the same
    /// reason invariant #9 keeps a single stop path. The manifest is read fresh
    /// because `transcribeSession` updates it behind our back.
    public func summariseAndFileSession(_ sessionDir: String, _ mergedTranscriptPath: String) async throws
        -> (notesPath: String, obsidianPath: String?) {
        let manifestPath = join(sessionDir, "manifest.json")
        setTrayToolTip("Generating speaker-aware notes...")
        log("Starting note generation from merged transcript")
        broadcastProgress(sessionDir, "Summarising", 0, "Generating speaker-aware notes...")

        guard var manifest = JSONFile.read(manifestPath), manifest.objectValue != nil else {
            throw CXNotesError("Session manifest not found: \(manifestPath)")
        }

        // Fold markers in FROM DISK, so a reprocess of an older session picks
        // its markers up too (invariant #16).
        let markers = Markers.read(sessionDir)
        if !markers.isEmpty {
            manifest["markers"] = .array(markers.map(\.json))
            log("Session has \(markers.count) live marker(s)")
            appendMarkersToSkeleton(sessionDir, markers)
        }

        // Cached in slides.json, so re-summarise does not pay for OCR twice.
        manifest["slideText"] = .array(await readOrRunSlideOcr(sessionDir).map(\.raw))
        manifest["speakerTimeline"] = .array(readSpeakerTimeline(sessionDir, manifest).map(\.json))

        let notesPath = try await services.generateSessionNotes(mergedTranscriptPath, manifest,
                                                                summaryProgress(sessionDir), llmOptions())

        if manifest["processing"].objectValue == nil { manifest["processing"] = [:] }

        // Say ON THE NOTE that half the conversation is missing — the last line
        // of defence, and the one that survives everything else. Written
        // deterministically: a summariser handed a one-sided transcript cannot
        // know a second side was ever meant to exist.
        SilentTrackNotice.prependSilentTrackWarning(notesPath: notesPath, manifest: manifest)
        // And when the mic side was rebuilt from CXNotes' own recording (gotcha #23).
        SilentTrackNotice.prependOwnMicNotice(notesPath: notesPath, manifest: manifest)

        let filed = try await fileAndExportNotes(notesPath, FileOptions(
            title: Self.buildSessionNoteTitle(manifest),
            participants: manifest["meetingContext"]["participants"].stringValue,
            agenda: manifest["meetingContext"]["agenda"].stringValue,
            startTime: manifest["startTime"].stringValue,
            existingPath: manifest["processing"]["obsidianExport"].stringValue,
            manifestPath: manifestPath))

        manifest["processing"]["summarisation"] = .string(notesPath)
        manifest["processing"]["obsidianExport"] = filed.obsidianPath.map(JSONValue.string) ?? .null
        if let filing = filed.filing { manifest["processing"]["vaultFiling"] = buildVaultFilingRecord(filing) }
        // A successful run clears any prior failure so the session stops being
        // flagged in the recordings list.
        if var p = manifest["processing"].objectValue {
            p.removeValue(forKey: "error")
            p.removeValue(forKey: "failedAt")
            manifest["processing"] = .object(p)
        }
        JSONFile.write(manifest, to: manifestPath)
        return (notesPath, filed.obsidianPath)
    }

    /// Manifest-friendly summary of a filing decision.
    func buildVaultFilingRecord(_ f: FilingDecision) -> JSONValue {
        ["method": .string(f.method), "destination": .string(f.destinationRel), "confidence": .number(f.confidence),
         "reason": .string(f.reason), "decidedAt": .string(JSDate.isoString(Date(timeIntervalSince1970: scheduler.nowMs() / 1000)))]
    }

    // MARK: Transcripts and poisoned notes

    /// The merged transcript on disk, or nil. The manifest records an ABSOLUTE
    /// path, so an older session can name a file that no longer exists — the
    /// existence check is the whole point.
    public func mergedTranscriptFor(_ sessionDir: String) -> String? {
        let manifestPath = join(sessionDir, "manifest.json")
        guard FS.exists(manifestPath), let m = JSONFile.read(manifestPath),
              let merged = m["processing"]["transcription"]["merged"].stringValue, FS.exists(merged) else { return nil }
        return merged
    }

    /// Same file, one extra gate: re-summarising an EMPTY transcript would hand
    /// the provider nothing and call the result a summary.
    public func reusableTranscriptFor(_ sessionDir: String) -> String? {
        guard let merged = mergedTranscriptFor(sessionDir), let size = FS.size(merged), size > 0 else { return nil }
        return merged
    }

    /// Notes written before the provider-failure guard can hold a limit/auth
    /// notice instead of a summary, and look perfectly processed. Reading only
    /// a short file keeps this cheap enough for list render (gotcha #12).
    public func detectPoisonedNote(_ notesPath: String) -> String? {
        guard FS.exists(notesPath), let size = FS.size(notesPath), size <= Self.poisonedNoteMaxBytes,
              let text = FS.readText(notesPath) else { return nil }
        return ProviderFailure.detect(text, provider: "The AI provider")
    }

    /// Regenerate notes from a session's EXISTING transcript — the expensive
    /// part of processing is transcription, not the LLM.
    public func resummariseSession(_ sessionDir: String, _ mergedTranscriptPath: String) async {
        do {
            log("Re-summarising from existing transcript: \(mergedTranscriptPath)")
            let out = try await summariseAndFileSession(sessionDir, mergedTranscriptPath)
            log("Note regeneration complete: \(out.notesPath)")
            log("Obsidian note exported: \(out.obsidianPath ?? "none")")
            setTrayToolTip("CXNotes")
            broadcastComplete()
            showNotification("Notes Regenerated", "Meeting notes rebuilt from the existing transcript.")
        } catch {
            self.error("Re-summarisation failed: \(error.localizedDescription)")
            setTrayToolTip("CXNotes")
            broadcastComplete(error.localizedDescription)
            showNotification("Re-summarise Failed", "Failed: \(Self.firstLine(error))", isError: true)
            recordProcessingFailure(sessionDir, error)
        }
    }

    /// Log a processing error to the manifest so failed sessions are
    /// identifiable in the recordings list (and the reprocess buttons light up).
    func recordProcessingFailure(_ sessionDir: String, _ err: Error) {
        let manifestPath = join(sessionDir, "manifest.json")
        guard FS.exists(manifestPath), var m = JSONFile.read(manifestPath), m.objectValue != nil else { return }
        if m["processing"].objectValue == nil { m["processing"] = [:] }
        m["processing"]["error"] = .string(err.localizedDescription)
        m["processing"]["failedAt"] = .string(JSDate.isoString(Date()))
        if JSONFile.write(m, to: manifestPath) { log("Processing error logged to manifest") }
        else { error("Failed to write error to manifest") }
    }
}

final class LastUpdate { var at: Double = 0 }
