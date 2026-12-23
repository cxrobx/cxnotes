import CXNotesKit
import Foundation

// Port of the root `summarise-only.js` (`npm run summaryonly <transcript>`):
// re-summarise a transcript that already exists, skipping the expensive
// transcription step. Useful when a provider refusal poisoned a note
// (gotcha #12) or a prompt change is worth re-running over an old meeting.
//
// Deliberately shares the app's configuration: same provider (invariant #19),
// same vault (invariant #17), same summariser and vault profile. A
// re-summarise from the terminal must not produce something the app would not.
//
// Public surface:
//   SummariseOnly.isMergedTranscript(_:) -> Bool
//   SummariseOnly.generateSummary(transcriptPath:summariser:options:profile:vaultDir:) async throws -> SummariseOnly.Result

public enum SummariseOnly {
    /// `[MM:SS - MM:SS] Speaker: …` — the shape the merger writes.
    static let speakerLine = #"\[\d{2,}:\d{2}\s*-\s*\d{2,}:\d{2}\]\s+\S+:"#

    public struct Result: Sendable {
        public let notesPath: String
        public let obsidianPath: String?
        public let merged: Bool
    }

    /// Does this transcript carry speaker labels (and so deserve the
    /// speaker-aware prompt)?
    public static func isMergedTranscript(_ transcript: String) -> Bool { RX.test(speakerLine, transcript) }

    /// Labels a merged transcript implies when there is no manifest to read.
    static let minimalManifest: JSONValue = ["tracks": ["system": ["label": "Remote"], "mic": ["label": "Me"]]]

    /// - Parameters:
    ///   - options/profile/vaultDir: default to what the app has stored. Pass
    ///     `vaultDir: .some(nil)` to skip the export explicitly.
    public static func generateSummary(transcriptPath: String, summariser: Summariser = Summariser(),
                                       options: LLMOptions? = nil, profile: VaultProfile? = nil,
                                       vaultDir: String?? = nil) async throws -> Result {
        // Availability and the error text come from the registry, so this cannot
        // disagree with the app about which providers exist.
        let available = summariser.llm.providerAvailability()
        if !available.values.contains(true) {
            throw CXNotesError(LLMProviders.describeNoProviderAvailable(preference: "auto", available: available))
        }
        guard FS.exists(transcriptPath), let transcript = FS.readText(transcriptPath) else {
            throw CXNotesError("No transcript at \(transcriptPath)")
        }
        if transcript.jsTrim.isEmpty { throw CXNotesError("That transcript has no text in it.") }

        cxlog.info("Reading transcript: \(transcriptPath)")
        cxlog.info("Transcript length: \(transcript.jsLength) characters")

        let llmOptions = options ?? LLMOptions.readStored()
        // Name the exported note the way the app would (category codes, own names).
        let vaultProfile = profile ?? VaultProfile.readStored().profile
        let merged = isMergedTranscript(transcript)
        cxlog.info(merged
            ? "Detected merged dual-track transcript — using speaker-aware summarisation"
            : "Detected single-track transcript — using standard summarisation")

        let notesPath = merged
            ? try await summariser.generateSessionNotes(mergedTranscriptPath: transcriptPath, manifest: minimalManifest, options: llmOptions)
            : try await summariser.generateNotes(transcriptPath: transcriptPath, options: llmOptions)

        // Nil is a valid answer: the export is skipped and the notes still exist
        // beside the transcript, which is the point of re-summarising.
        let vault = vaultDir ?? VaultLocator.resolveForScript(preferPaths: [AppPaths.default.legacyVaultDirectory])
        let attrs = try? FileManager.default.attributesOfItem(atPath: transcriptPath)
        let birth = (attrs?[.creationDate] as? Date) ?? Date()
        let base = transcriptPath.lastPathComponent.deletingPathExtension
        let title = RX.replaceFirst(base, #"_transcript$"#, "", ci: true)
        let obsidianPath = try NoteNaming.exportNotesToObsidian(
            notesPath: notesPath, vaultDir: vault,
            options: ExportOptions(title: title, startTime: jsISOString(birth)), profile: vaultProfile)
        cxlog.info("Summary generated and saved to: \(notesPath)")
        cxlog.info(obsidianPath.map { "Obsidian export written to: \($0)" } ?? "No vault configured — skipped the Obsidian export.")
        return Result(notesPath: notesPath, obsidianPath: obsidianPath, merged: merged)
    }
}
