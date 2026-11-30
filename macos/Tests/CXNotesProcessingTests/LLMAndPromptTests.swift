import CXNotesKit
import Foundation
import XCTest
@testable import CXNotesProcessing

/// Prompt parity (byte-for-byte against prompts captured from the JS) and the
/// provider runner: order, fallback, strict mode, exit-0 refusals, CLI specs.
/// No real CLI is ever spawned here.
final class PromptParityTests: XCTestCase {
    func capturePrompt(_ body: (Summariser) async throws -> Void) async throws -> String {
        let fake = FakeRunner { _ in CommandOutcome(exitCode: 0, stdout: "## Notes\nok") }
        let llm = LLMRunner(resolveBinary: { $0 == "claude" ? "/fake/claude" : nil }, run: fake.runner,
                            home: makeTempDir(), environment: ["PATH": "/usr/bin"])
        try await body(Summariser(llm: llm))
        return try XCTUnwrap(fake.invocations.last?.input)
    }

    func sessionDir() -> (dir: String, merged: String) {
        let root = makeTempDir()
        let dir = join(root, "processed", "2026-03-17_18-02-27_session")
        let merged = join(dir, "merged_transcript.txt")
        FS.writeText(Fixtures.text("transcript-merged.txt"), to: merged)
        return (dir, merged)
    }

    func testSessionPromptWithEveryBlockIsByteIdentical() async throws {
        let s = sessionDir()
        let manifest = try JSONValue.parse(Fixtures.text("session-full.manifest.json"))
        let prompt = try await capturePrompt { try await $0.generateSessionNotes(mergedTranscriptPath: s.merged, manifest: manifest, options: LLMOptions(provider: "claude")) }
        XCTAssertEqual(prompt, Fixtures.text("session-full.prompt.txt"))
        XCTAssertEqual(FS.readText(join(s.dir, "notes.md")), "## Notes\nok", "notes.md written beside the transcript")
    }

    func testMinimalSessionPromptIsByteIdentical() async throws {
        let s = sessionDir()
        let manifest: JSONValue = ["tracks": ["system": [:], "mic": [:]]]
        let prompt = try await capturePrompt { try await $0.generateSessionNotes(mergedTranscriptPath: s.merged, manifest: manifest, options: LLMOptions(provider: "claude")) }
        XCTAssertEqual(prompt, Fixtures.text("session-minimal.prompt.txt"))
    }

    func testSingleTrackPromptsAreByteIdentical() async throws {
        let root = makeTempDir()
        let stamped = join(root, "recordings", "2026-03-17_18-02-27_session_transcript.txt")
        FS.writeText("Hello there. Shall we start?\n", to: stamped)
        let p1 = try await capturePrompt { try await $0.generateNotes(transcriptPath: stamped, options: LLMOptions(provider: "claude")) }
        XCTAssertEqual(p1, Fixtures.text("notes-stamped.prompt.txt"))
        XCTAssertTrue(FS.exists(join(root, "recordings", "2026-03-17_18-02-27_session_notes.md")))

        let plain = join(root, "meeting_transcript.txt")
        FS.writeText("Just words.\n", to: plain)
        let p2 = try await capturePrompt { try await $0.generateNotes(transcriptPath: plain, options: LLMOptions(provider: "claude")) }
        XCTAssertEqual(p2, Fixtures.text("notes-plain.prompt.txt"))
    }

    /// A transcript not named `*_transcript.txt` must not be overwritten by
    /// its own notes (JS `.replace` left the path unchanged).
    func testNotesNeverOverwriteAnOddlyNamedTranscript() async throws {
        let root = makeTempDir()
        let path = join(root, "call-recording.txt")
        FS.writeText("Only copy of the meeting.\n", to: path)
        _ = try await capturePrompt { try await $0.generateNotes(transcriptPath: path, options: LLMOptions(provider: "claude")) }
        XCTAssertEqual(FS.readText(path), "Only copy of the meeting.\n", "the transcript survives")
        XCTAssertEqual(FS.readText(join(root, "call-recording_notes.md")), "## Notes\nok")
    }

    func testEmptyTranscriptsAreRefused() async {
        let root = makeTempDir()
        let path = join(root, "x_transcript.txt")
        FS.writeText("  \n", to: path)
        do {
            _ = try await Summariser(llm: LLMRunner(resolveBinary: { _ in nil })).generateNotes(transcriptPath: path)
            XCTFail("should throw")
        } catch {
            XCTAssertMatches(error.localizedDescription, "nothing to summarise")
        }
    }

    func testDateFraming() {
        XCTAssertEqual(Summariser.dateFraming(nil).dateTitle, "Meeting Notes [Include inferred date]")
        let f = Summariser.dateFraming("2026-03-17_18-02-27")
        XCTAssertEqual(f.dateInstruction, "This meeting was recorded on Tuesday 17 March 2026 at 18:02. Use this date in the title.")
        XCTAssertEqual(f.dateTitle, "Meeting Notes [17 March 2026]")
    }
}

final class LLMRunnerTests: XCTestCase {
    func runner(available: Set<String>, reply: @escaping (CommandInvocation) -> CommandOutcome) -> (LLMRunner, FakeRunner, String) {
        let fake = FakeRunner(reply: reply)
        let home = makeTempDir("llm-home-")
        let llm = LLMRunner(resolveBinary: { available.contains($0) ? "/fake/\($0)" : nil }, run: fake.runner, home: home,
                            environment: ["PATH": "/opt/homebrew/bin:/usr/bin", "OPENAI_API_KEY": "k", "SECRET_OTHER": "x",
                                          "CLAUDECODE": "1", "CLAUDE_CODE_ENTRYPOINT": "cli"])
        return (llm, fake, home)
    }

    func testAutoOrderIsCodexThenClaudeThenOllama() async throws {
        let (llm, fake, _) = runner(available: ["codex", "claude", "ollama"]) { inv in
            inv.executable.hasSuffix("codex") ? CommandOutcome(exitCode: 1, stderr: "boom") : CommandOutcome(exitCode: 0, stdout: "## Notes")
        }
        var progress: [Int] = []
        let out = try await llm.runLLM("prompt", progress: { progress.append($0) })
        XCTAssertEqual(out, "## Notes")
        XCTAssertEqual(fake.bins, ["codex", "claude"])
        XCTAssertEqual(progress, [10, 100])
    }

    func testAnExitZeroRefusalFallsThroughToTheNextProvider() async throws {
        // Gotcha #12: the 2026-07-31 notice must never become the note.
        let (llm, fake, _) = runner(available: ["codex", "claude"]) { inv in
            inv.executable.hasSuffix("claude")
                ? CommandOutcome(exitCode: 0, stdout: "You've hit your session limit · resets 3:20pm (America/New_York)")
                : CommandOutcome(exitCode: 0, stdout: "## Real notes")
        }
        let out = try await llm.runLLM("p", options: LLMOptions(provider: "claude"))
        XCTAssertEqual(out, "## Real notes")
        XCTAssertEqual(fake.bins, ["claude", "codex"])
    }

    func testStrictNeverEscalatesPastThePreference() async {
        // Invariant #5: choosing the local provider can't send a transcript to a cloud CLI.
        let (llm, fake, _) = runner(available: ["codex", "claude", "ollama"]) { _ in CommandOutcome(exitCode: 1, stderr: "down") }
        do {
            _ = try await llm.runLLM("p", options: LLMOptions(provider: "ollama", strict: true))
            XCTFail("should throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Summarisation failed. Ollama: Ollama failed (exit 1): down")
        }
        XCTAssertEqual(fake.bins, ["ollama"])
    }

    func testNoProviderInstalledNamesTheInstallCommands() async {
        let (llm, _, _) = runner(available: []) { _ in CommandOutcome(exitCode: 0) }
        do { _ = try await llm.runLLM("p"); XCTFail() } catch {
            XCTAssertMatches(error.localizedDescription, "No AI summarisation provider found")
        }
    }

    func testFailureTrailListsEveryProvider() async {
        let (llm, _, _) = runner(available: ["codex", "claude"]) { inv in
            inv.executable.hasSuffix("codex") ? CommandOutcome(exitCode: nil, timedOut: true) : CommandOutcome(exitCode: 0, stdout: "  ")
        }
        do { _ = try await llm.runLLM("p"); XCTFail() } catch {
            XCTAssertEqual(error.localizedDescription,
                           "Summarisation failed. Codex: Codex timed out after 300s | Claude: Claude returned empty output")
        }
    }

    func testCodexSpecIsolatedHomeAndNarrowEnv() async throws {
        let (llm, fake, home) = runner(available: ["codex"]) { _ in
            CommandOutcome(exitCode: 0, stdout: "\u{1b}[1mheader\u{1b}[0m\nassistant\n```markdown\n## Notes\nbody\n```\ntrailer")
        }
        FS.writeText("{\"token\":1}", to: join(home, ".codex", "auth.json"))
        let out = try await llm.runLLM("PROMPT")
        XCTAssertEqual(out, "## Notes\nbody")
        let inv = try XCTUnwrap(fake.invocations.first)
        let isolated = join(home, ".cache", "cxnotes-codex")
        XCTAssertEqual(inv.arguments, ["exec", "-m", "gpt-6.1-sol", "-c", "model_reasoning_effort=\"high\"", "--sandbox", "read-only",
                                       "--skip-git-repo-check", "--ephemeral"])
        XCTAssertEqual(inv.environment, ["PATH": "/opt/homebrew/bin:/usr/bin", "HOME": isolated, "OPENAI_API_KEY": "k"])
        XCTAssertEqual(inv.currentDirectory, isolated)
        XCTAssertEqual(inv.input, "PROMPT")
        XCTAssertEqual(inv.timeout, 300)
        XCTAssertEqual(FS.readText(join(isolated, ".codex", "config.toml")), "[mcp_servers]\n")
        XCTAssertEqual(FS.readText(join(isolated, ".codex", "auth.json")), "{\"token\":1}")
    }

    func testClaudeAndOllamaSpecs() throws {
        let (llm, _, home) = runner(available: []) { _ in CommandOutcome(exitCode: 0) }
        let claude = try llm.spec(for: "claude", model: "m1")
        XCTAssertEqual(claude.args, ["-p", "--model", "m1", "--output-format", "text", "--no-session-persistence"])
        XCTAssertNil(claude.env["CLAUDECODE"])
        XCTAssertNil(claude.env["CLAUDE_CODE_ENTRYPOINT"])
        XCTAssertEqual(claude.env["SECRET_OTHER"], "x", "claude inherits the full env")
        XCTAssertEqual(claude.cwd, home)
        let ollama = try llm.spec(for: "ollama", model: "qwen3.5:4b")
        XCTAssertEqual(ollama.args, ["run", "qwen3.5:4b", "--think=false", "--nowordwrap"])
        XCTAssertEqual(try ollama.postProcess("\u{1b}[?25l\u{1b}[2K## Hi \n"), "## Hi")
        XCTAssertThrowsError(try llm.spec(for: "bogus", model: "x"))
    }

    func testModelOverridesAndLaunchFailure() async {
        let (llm, fake, _) = runner(available: ["claude"]) { _ in CommandOutcome(exitCode: nil, launchError: "ENOENT") }
        do { _ = try await llm.runLLM("p", options: LLMOptions(provider: "claude", models: ["claude": "custom-model"])); XCTFail() } catch {
            XCTAssertEqual(error.localizedDescription, "Summarisation failed. Claude: Failed to start Claude: ENOENT")
        }
        XCTAssertEqual(fake.invocations.first?.arguments[2], "custom-model")
    }

    func testTruncateErrorAndExtractContent() {
        XCTAssertEqual(LLMRunner.truncateError("Reading prompt from stdin...\nerror: bad\n--------\nuser\nsecret prompt"), "error: bad")
        XCTAssertEqual(LLMRunner.extractContent("plain answer  "), "plain answer")
        XCTAssertEqual(LLMRunner.extractContent("x\nassistant\nthe reply"), "the reply")
    }

    func testAvailabilityCoversEveryRegisteredProvider() {
        let (llm, _, _) = runner(available: ["claude"]) { _ in CommandOutcome(exitCode: 0) }
        XCTAssertEqual(llm.providerAvailability(), ["codex": false, "claude": true, "ollama": false])
        XCTAssertTrue(llm.isClaudeAvailable)
        XCTAssertFalse(llm.isCodexAvailable)
    }

    /// The live runner against a real (harmless) process: stdin reaches the
    /// child, and a timeout SIGKILLs it.
    func testLiveRunnerPipesStdinAndKillsOnTimeout() async {
        let cat = await CommandRunners.live(CommandInvocation(executable: "/bin/cat", arguments: [], input: "hello", timeout: 10))
        XCTAssertEqual(cat.exitCode, 0)
        XCTAssertEqual(cat.stdout, "hello")
        let slow = await CommandRunners.live(CommandInvocation(executable: "/bin/sleep", arguments: ["5"], timeout: 0.2))
        XCTAssertTrue(slow.timedOut)
        XCTAssertNil(slow.exitCode, "killed by a signal")
        let missing = await CommandRunners.live(CommandInvocation(executable: "/nonexistent/bin", arguments: []))
        XCTAssertNotNil(missing.launchError)
        // A child that exits without reading its stdin must not take the app down (EPIPE).
        let big = String(repeating: "x", count: 4 * 1024 * 1024)
        let early = await CommandRunners.live(CommandInvocation(executable: "/usr/bin/true", arguments: [], input: big, timeout: 10))
        XCTAssertEqual(early.exitCode, 0)
    }
}
