import XCTest
@testable import CXNotesApp
import CXNotesKit

/// End-to-end processing with REAL dependencies: two synthetic voices from
/// `say` as the system and mic tracks, then the coordinator's own
/// `processSession` — real sox trim and peak scan, real Parakeet (or whisper),
/// a real summariser CLI, real vault filing into a scratch vault.
///
/// Opt-in, because it spends a real LLM call and can take a minute:
///   CXNOTES_E2E=1 swift test --filter E2EPipelineTests
/// Optional: CXNOTES_E2E_PROVIDER=claude|codex|ollama (default auto).
///
/// The fakes in the other suites encode what the code believes its
/// dependencies do; this is the one place those beliefs meet the real tools.
@MainActor
final class E2EPipelineTests: XCTestCase {
    private func shell(_ exe: String, _ args: [String]) async throws -> ProcessResult {
        try await ProcessRunner.run(exe, args, timeout: 120)
    }

    /// Render a phrase to 16 kHz mono 16-bit PCM, padded so the two tracks
    /// alternate like a conversation on one clock.
    private func voice(_ text: String, voice: String, padStart: Double, padEnd: Double, to wav: String) async throws {
        let aiff = wav + ".aiff"
        let say = try await shell("/usr/bin/say", ["-v", voice, "-o", aiff, text])
        XCTAssertTrue(say.succeeded, say.stderr)
        let sox = try XCTUnwrap(BinaryResolver().resolve("sox"))
        let conv = try await shell(sox, [aiff, "-r", "16000", "-c", "1", "-b", "16", wav, "pad", "\(padStart)", "\(padEnd)"])
        XCTAssertTrue(conv.succeeded, conv.stderr)
        try? FileManager.default.removeItem(atPath: aiff)
    }

    func testRealPipelineFromTwoTracksToAFiledNote() async throws {
        guard ProcessInfo.processInfo.environment["CXNOTES_E2E"] == "1" else {
            throw XCTSkip("Set CXNOTES_E2E=1 to run the real-dependency pipeline")
        }
        guard BinaryResolver().resolve("sox") != nil else { throw XCTSkip("sox not installed") }

        let root = NSTemporaryDirectory() + "cxnotes-e2e-\(UUID().uuidString)"
        let out = join(root, "out"), vault = join(root, "vault")
        let sessionName = "2026-11-30_10-00-00_session"
        let session = join(out, "recordings", sessionName)
        FS.mkdirp(session)
        FS.mkdirp(join(vault, ".obsidian"))
        FS.mkdirp(join(vault, "Projects", "Clients", "Brightlake", "Meetings"))
        defer { if ProcessInfo.processInfo.environment["CXNOTES_E2E_KEEP"] != "1" { try? FileManager.default.removeItem(atPath: root) } }

        // Remote speaks first, then me, then remote — on one shared clock.
        let remoteLine = "Thanks for joining. The Brightlake rollout is slipping by two weeks because the data migration failed its dry run."
        let meLine = "Understood. I will rerun the migration on Thursday and send the revised timeline to the team by Friday."
        try await voice(remoteLine, voice: "Daniel", padStart: 0.5, padEnd: 9, to: join(session, "system.wav"))
        try await voice(meLine, voice: "Samantha", padStart: 9, padEnd: 1, to: join(session, "mic.wav"))

        let store = SettingsStore(path: join(root, "config.json"))
        store.set([
            "outputDirectory": .string(out),
            "vaultDirectory": .string(vault),
            "llmProvider": .string(ProcessInfo.processInfo.environment["CXNOTES_E2E_PROVIDER"] ?? "auto"),
            // Strict when a provider is named, so a fallback cannot hide that
            // provider failing (how the Codex `--full-auto` break went unseen).
            "llmProviderStrict": .bool(ProcessInfo.processInfo.environment["CXNOTES_E2E_PROVIDER"] != nil),
            "vaultFilingRules": [["id": "brightlake", "destination": "Projects/Clients/Brightlake/Meetings",
                                  "keywords": ["brightlake"], "people": ["jordan vale"]]],
            "useSharedTranscript": false,
        ])
        let manifest: JSONValue = [
            "version": 1, "sessionId": "2026-11-30_10-00-00", "mode": "dual", "captureMethod": "sck",
            "startTime": "2026-11-30T15:00:00.000Z", "endTime": "2026-11-30T15:00:22.000Z", "duration": 22,
            "tracks": [
                "system": ["file": "system.wav", "device": "ScreenCaptureKit", "sampleRate": 16000, "channels": 1,
                           "bitDepth": 16, "status": "complete", "label": "Remote"],
                "mic": ["file": "mic.wav", "device": "Test Mic", "sampleRate": 16000, "channels": 1,
                        "bitDepth": 16, "status": "complete", "label": "Me"],
            ],
            "meetingContext": ["title": "Brightlake rollout check-in", "participants": "Jordan Vale", "agenda": "Migration status"],
            "processing": ["transcription": ["system": .null, "mic": .null, "merged": .null],
                           "summarisation": .null, "obsidianExport": .null],
        ]
        JSONFile.write(manifest, to: join(session, "manifest.json"))

        let coordinator = Coordinator(environment: .live(ui: HeadlessUI(), store: store))
        let started = Date()
        await coordinator.processSession(session, duration: 22)
        print("[e2e] processSession took \(Int(Date().timeIntervalSince(started))) s")

        let final = try XCTUnwrap(JSONFile.read(join(session, "manifest.json")))
        print("[e2e] processing = \(final["processing"].serializedString())")
        XCTAssertTrue(final["processing"]["error"].isNull, "processing recorded an error: \(final["processing"]["error"])")
        XCTAssertEqual(final["tracks"]["system"]["silent"], false, "a voiced track must measure as audio (gotcha #16)")
        XCTAssertEqual(final["tracks"]["mic"]["silent"], false)

        // The merged transcript keeps both speakers, in clock order.
        let merged = try XCTUnwrap(final["processing"]["transcription"]["merged"].stringValue
            ?? coordinator.mergedTranscriptFor(session), "no merged transcript recorded")
        let mergedText = try XCTUnwrap(FS.readText(merged))
        print("[e2e] merged transcript:\n\(mergedText)")
        XCTAssertTrue(mergedText.contains("Remote"), "remote speaker label missing")
        XCTAssertTrue(mergedText.contains("Me"), "mic speaker label missing")
        let lower = mergedText.lowercased()
        XCTAssertTrue(lower.contains("migration"), "remote content missing from transcript")
        XCTAssertTrue(lower.contains("thursday"), "mic content missing from transcript")
        if let r = lower.range(of: "dry run"), let m = lower.range(of: "thursday") {
            XCTAssertLessThan(r.lowerBound, m.lowerBound, "remote turn (t≈0 s) must precede the mic turn (t≈9 s)")
        }

        // A real note: not a provider refusal (gotcha #12), and filed.
        let notesPath = try XCTUnwrap(final["processing"]["summarisation"].stringValue ?? final["processing"]["summarisation"]["notesPath"].stringValue,
                                      "no notes path in manifest")
        let notes = try XCTUnwrap(FS.readText(notesPath))
        print("[e2e] notes (\(notes.count) chars):\n\(notes.prefix(1500))")
        XCTAssertGreaterThan(notes.count, 400, "a real summary is longer than a refusal notice")
        XCTAssertTrue(notes.contains("##"), "the summary should have headed sections")
        XCTAssertNil(coordinator.detectPoisonedNote(notesPath), "note reads as a provider failure")

        let exported = try XCTUnwrap(final["processing"]["obsidianExport"].stringValue, "note was not exported to the vault")
        print("[e2e] exported to \(exported); filing = \(final["processing"]["vaultFiling"].serializedString(pretty: false))")
        XCTAssertTrue(FS.exists(exported))
        XCTAssertTrue(VaultLocator.isInsideVault(vault, exported))
        XCTAssertTrue(exported.contains("Brightlake/Meetings"), "the keyword + person rule should file it here")
        XCTAssertTrue(notesPath.contains("/processed/2026-11-30_10-00-00_session/"), "processed dir follows the JS naming")
        XCTAssertLessThanOrEqual(exported.lastPathComponent.count, 40 + 3, "vault filename ≤ 40 chars + .md (invariant #25)")
        // Title keyword (+3) + rule person in participants (+2) = 5 ≥ 4 with no
        // runner-up, so this files without the LLM (noteFiler tier 1).
        XCTAssertEqual(final["processing"]["vaultFiling"]["method"].stringValue, "deterministic")
    }
}
