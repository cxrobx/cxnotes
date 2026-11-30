import CXNotesKit
import Foundation

// The provider half of `services/summariser.js`: availability, the per-provider
// spawn specs, `runProvider`, `runLLM`, and the exit-0 refusal detector.
//
// Public surface:
//   ProviderFailure.detect(_ output: String?, provider: String) -> String?   (gotcha #12)
//   ProviderSpec
//   LLMRunner(resolveBinary:run:home:environment:)
//     .providerAvailability() / .isProviderAvailable(_:) / .isCodexAvailable / .isClaudeAvailable
//     .spec(for:model:) throws -> ProviderSpec
//     .runProvider(_:prompt:model:) async throws -> String
//     .runLLM(_ prompt:, progress:, options: LLMOptions) async throws -> String   (invariant #19)

// MARK: - Exit-0 refusals (gotcha #12)

public enum ProviderFailure {
    /// Auth failures the CLIs print to STDOUT while exiting 0.
    static let authPattern = #"not logged in|please run \/login|invalid api key|authentication failed|credentials? (are )?(invalid|expired)"#

    /// Usage/quota refusals the CLIs also print to STDOUT while exiting 0 — a
    /// failure wearing a success costume. Without this guard the notice becomes
    /// the "summary": on 2026-07-31 a 1h25m meeting was transcribed, summarised,
    /// filed and marked complete as "You've hit your session limit · resets 3:20pm".
    static let limitPatterns = [
        #"hit your (session|usage|rate|weekly|monthly) limit"#,
        #"usage limit (reached|exceeded)"#,
        #"rate.?limit(ed|ing| exceeded| reached)"#,
        #"quota (exceeded|exhausted|reached)"#,
        #"too many requests"#,
        #"resets? (at )?\d{1,2}(:\d{2})?\s*(am|pm)"#,
        #"insufficient (credit|balance|quota)"#,
        #"upgrade (your plan|to continue)"#,
    ]

    /// Model-selection refusals, ALSO printed to stdout with exit 0. Verified
    /// 2026-08-05: `claude -p --model bogus` exits 0 printing "There's an issue
    /// with the selected model (bogus)…". Gated by the same length + no-heading
    /// rule as the limit patterns, so a meeting that discusses model access is
    /// safe. NEVER widen these without that gate.
    static let modelPatterns = [
        #"issue with the selected model"#,
        #"model .{0,40}(does not exist|doesn't exist|not found|is not available|may not exist)"#,
        #"(unknown|invalid|unsupported|unrecognized|unrecognised) model"#,
        #"you may not have access to it"#,
    ]

    /// A real note runs to thousands of characters of "## " sections, so a
    /// short, headingless output is the only shape a limit notice can take.
    public static let maxFailureOutputChars = 400

    /// Is a provider's exit-0 output actually a failure notice? Returns the
    /// failure message, or nil if the output looks real.
    public static func detect(_ output: String?, provider: String = "The AI provider") -> String? {
        let text = (output ?? "").jsTrim
        if text.isEmpty { return nil }

        // Auth failures are unconditional — the wording can appear inside a
        // longer help dump.
        if RX.test(authPattern, text, ci: true) {
            return "\(provider) CLI is not authenticated. Run \"\(provider.lowercased())\" in a terminal to log in."
        }

        // Requiring BOTH "short" and "no markdown headings" is what keeps a
        // meeting that genuinely DISCUSSES rate limits from being rejected.
        if text.jsLength > maxFailureOutputChars || text.contains("##") { return nil }

        let firstLine = (text.components(separatedBy: "\n").first ?? "").jsSlice(0, 200)
        for p in limitPatterns where RX.test(p, text, ci: true) {
            return "\(provider) hit a usage limit: \(firstLine)"
        }
        // Named separately because the fix differs: change a model, not wait.
        for p in modelPatterns where RX.test(p, text, ci: true) {
            return "\(provider) rejected the requested model: \(firstLine)"
        }
        return nil
    }
}

// MARK: - Provider specs

/// Everything one provider does differently: binary, flags, env, cwd, and how
/// to read its stdout.
public struct ProviderSpec {
    public var bin: String
    public var args: [String]
    public var env: [String: String]
    public var cwd: String
    public var postProcess: (String) throws -> String
}

public struct LLMRunner: Sendable {
    /// 5 minutes (large transcripts need more time).
    public static let timeoutSeconds: TimeInterval = 300
    /// Each CLI runs against an isolated/partial config, so the model (and for
    /// Codex the reasoning effort) is passed explicitly — otherwise summary
    /// quality would drift with a CLI upgrade.
    public static let codexReasoningEffort = "high"

    public var resolveBinary: @Sendable (String) -> String?
    public var run: CommandRunner
    public var home: String
    /// The env children start from: the app's own, with PATH widened the way
    /// main.js widened `process.env.PATH` at startup.
    public var environment: [String: String]

    public init(resolveBinary: @escaping @Sendable (String) -> String? = { BinaryResolver.resolveCached($0) },
                run: @escaping CommandRunner = CommandRunners.live,
                home: String = NSHomeDirectory(),
                environment: [String: String] = BinaryResolver.childEnvironment()) {
        self.resolveBinary = resolveBinary
        self.run = run
        self.home = home
        self.environment = environment
    }

    // MARK: Availability

    /// Is a provider's CLI installed? Presence only — auth and quota surface
    /// later as an exit-0 refusal, which `ProviderFailure.detect` converts into
    /// a real failure so the next provider gets a turn. Never `which`: these are
    /// npm-global binaries a Dock-launched app's PATH does not reach (gotcha #14).
    public func isProviderAvailable(_ id: String) -> Bool {
        guard let p = LLMProviders.all[id] else { return false }
        return resolveBinary(p.bin) != nil
    }

    public func providerAvailability() -> [String: Bool] {
        var out: [String: Bool] = [:]
        for id in LLMProviders.ids { out[id] = isProviderAvailable(id) }
        return out
    }

    public var isCodexAvailable: Bool { isProviderAvailable("codex") }
    public var isClaudeAvailable: Bool { isProviderAvailable("claude") }

    // MARK: Specs

    public func spec(for id: String, model: String) throws -> ProviderSpec {
        switch id {
        case "codex":
            // Codex CLI — `codex exec` against an isolated HOME, so a slow or
            // failing MCP server in the user's own `~/.codex/config.toml` cannot
            // hang a meeting summary. A stable dir under the real home — Codex
            // refuses to run with HOME in /tmp.
            let isolatedHome = join(home, ".cache", "cxnotes-codex")
            let codexDir = join(isolatedHome, ".codex")
            try FileManager.default.createDirectory(atPath: codexDir, withIntermediateDirectories: true)
            // Minimal config (no MCP servers, to avoid startup latency).
            try Data("[mcp_servers]\n".utf8).write(to: URL(fileURLWithPath: join(codexDir, "config.toml")))
            // Carry the real auth across into the isolated home.
            let realAuth = join(home, ".codex", "auth.json")
            if FS.exists(realAuth) {
                let target = join(codexDir, "auth.json")
                try FileManager.default.contents(atPath: realAuth).map { try $0.write(to: URL(fileURLWithPath: target)) }
            }
            // Deliberately narrow: PATH and the isolated HOME, plus the two auth keys.
            var env = ["PATH": environment["PATH"] ?? "", "HOME": isolatedHome]
            for key in ["CODEX_TOKEN", "OPENAI_API_KEY"] {
                if let v = environment[key], !v.isEmpty { env[key] = v }
            }
            return ProviderSpec(
                bin: "codex",
                args: ["exec", "-m", model, "-c", "model_reasoning_effort=\"\(Self.codexReasoningEffort)\"",
                       // Read-only sandbox: summarising needs no tools at all.
                       // `--full-auto` was removed from Codex CLI (rejected with
                       // exit 2 by 0.167+), which made every summary pay for a
                       // failed Codex attempt before falling back.
                       "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral"],
                env: env, cwd: isolatedHome,
                // Codex decorates stdout; strip colour then pull the assistant turn out.
                postProcess: { Self.extractContent(Self.stripAnsi($0).jsTrim) })
        case "claude":
            // Full env so the CLI finds its auth in ~/.claude/, minus the
            // nested-session blockers that stop it launching inside Claude Code.
            var env = environment
            env.removeValue(forKey: "CLAUDECODE")
            env.removeValue(forKey: "CLAUDE_CODE_ENTRYPOINT")
            return ProviderSpec(bin: "claude",
                                args: ["-p", "--model", model, "--output-format", "text", "--no-session-persistence"],
                                env: env, cwd: home, postProcess: { $0.jsTrim })
        case "ollama":
            // Fully local: the only option where the transcript never leaves the
            // machine (invariant #5). `--think=false` keeps qwen3.5's reasoning
            // out of stdout; `--nowordwrap` stops hard-wrapping into a pipe.
            return ProviderSpec(bin: "ollama", args: ["run", model, "--think=false", "--nowordwrap"],
                                env: environment, cwd: home, postProcess: { Self.stripAnsi($0).jsTrim })
        default:
            throw CXNotesError("Unknown summarisation provider \"\(id)\"")
        }
    }

    // MARK: Running

    /// Run a prompt through one provider. Throws on anything that is not a
    /// usable summary, INCLUDING an exit-0 refusal (gotcha #12) — throwing is
    /// what lets `runLLM` try the next provider instead of writing the notice
    /// into the note.
    public func runProvider(_ id: String, prompt: String, model: String) async throws -> String {
        guard let provider = LLMProviders.all[id], ["codex", "claude", "ollama"].contains(id) else {
            throw CXNotesError("Unknown summarisation provider \"\(id)\"")
        }
        let label = provider.label
        let spec: ProviderSpec
        do {
            spec = try self.spec(for: id, model: model)
        } catch {
            throw CXNotesError("Failed to prepare \(label): \(error.localizedDescription)")
        }

        let binPath = resolveBinary(spec.bin) ?? spec.bin
        let outcome = await run(CommandInvocation(executable: binPath, arguments: spec.args, environment: spec.env,
                                                  currentDirectory: spec.cwd, input: prompt, timeout: Self.timeoutSeconds))
        if let launchError = outcome.launchError {
            throw CXNotesError("Failed to start \(label): \(launchError)")
        }
        if outcome.timedOut {
            throw CXNotesError("\(label) timed out after \(jsNumber(Self.timeoutSeconds))s")
        }

        let content: String
        do {
            content = try spec.postProcess(outcome.stdout)
        } catch {
            throw CXNotesError("\(label) produced unreadable output: \(error.localizedDescription)")
        }
        if outcome.exitCode != 0 && content.isEmpty {
            let code = outcome.exitCode.map { String($0) } ?? "null"
            throw CXNotesError("\(label) failed (exit \(code)): \(Self.truncateError(outcome.stderr.jsTrim))")
        }
        if content.isEmpty { throw CXNotesError("\(label) returned empty output") }

        // Auth/limit notices arrive on stdout with exit 0.
        if let failure = ProviderFailure.detect(content, provider: label) { throw CXNotesError(failure) }
        return content
    }

    /// Run a prompt through the user's chosen provider, falling back in order.
    ///
    /// `auto` is Codex → Claude → Ollama filtered to what is installed; a named
    /// preference goes first with the rest behind it, unless `strict`. Every
    /// provider is tried before giving up, and the full trail is reported.
    public func runLLM(_ prompt: String, progress: ((Int) -> Void)? = nil, options: LLMOptions = LLMOptions()) async throws -> String {
        let preference = LLMProviders.normalisePreference(options.provider)
        let available = providerAvailability()
        let order = LLMProviders.resolveOrder(preference: preference, available: available, strict: options.strict)
        if order.isEmpty {
            throw CXNotesError(LLMProviders.describeNoProviderAvailable(preference: preference, available: available, strict: options.strict))
        }
        progress?(10)

        var failures: [String] = []
        for id in order {
            let label = LLMProviders.all[id]!.label
            let model = LLMProviders.resolveModel(id, overrides: options.models) ?? ""
            do {
                cxlog.info("Using \(label) for summarisation (model: \(model))...")
                let result = try await runProvider(id, prompt: prompt, model: model)
                progress?(100)
                return result
            } catch {
                failures.append("\(label): \(error.localizedDescription)")
                if order.count - failures.count > 0 {
                    cxlog.warn("\(label) failed, falling back: \(error.localizedDescription)")
                }
            }
        }
        throw CXNotesError("Summarisation failed. \(failures.joined(separator: " | "))")
    }

    // MARK: Output helpers

    /// Every CSI sequence, not just colours: Ollama's spinner writes cursor codes.
    public static func stripAnsi(_ text: String) -> String {
        RX.replaceAll(text, #"\x1b\[[0-9;?]*[A-Za-z]"#, "")
    }

    /// The meaningful part of a CLI's stderr.
    public static func truncateError(_ err: String) -> String {
        var errorLines: [String] = []
        for line in err.components(separatedBy: "\n") {
            if line.hasPrefix("--------") || line.hasPrefix("session id:") || line.hasPrefix("user") { break }
            let stripped = line.jsTrim
            if !stripped.isEmpty && !stripped.hasPrefix("Reading prompt from stdin") { errorLines.append(stripped) }
        }
        if !errorLines.isEmpty { return errorLines.joined(separator: " ").jsSlice(0, 300) }
        return err.jsSlice(0, 300)
    }

    /// The assistant's turn out of Codex CLI output.
    public static func extractContent(_ input: String) -> String {
        var text = input
        if let r = RX.firstRange(#"\bassistant\s*\n"#, text) {
            text = text.jsSlice(r.location + r.length)
        }
        if let m = RX.match(#"```(?:markdown|md)?\s*\n([\s\S]*?)\n```"#, text), let body = m[1] {
            return body.jsTrim
        }
        return text.jsTrim
    }
}
