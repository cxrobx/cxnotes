import Foundation

/// The single registry of summarisation providers (invariant #19) — the port of
/// `services/llmProviders.js`. Nothing else may name a provider.
///
/// `auto` is the default and must reproduce the pre-setting Codex → Claude
/// order exactly (Ollama after), so an existing install never switches
/// provider on upgrade. A named preference goes first with the rest behind it;
/// only `strict` removes the fallback (so choosing the local provider can never
/// escalate a transcript to a cloud CLI, invariant #5).
public struct LLMProvider: Equatable, Sendable {
    public let id: String
    public let label: String
    public let bin: String
    /// "subscription" or "local".
    public let kind: String
    public let defaultModel: String
    public let install: String
}

public enum LLMProviders {
    public static let all: [String: LLMProvider] = [
        "codex": LLMProvider(id: "codex", label: "Codex", bin: "codex", kind: "subscription",
                             defaultModel: "gpt-6.2-sol", install: "npm install -g @openai/codex"),
        "claude": LLMProvider(id: "claude", label: "Claude", bin: "claude", kind: "subscription",
                              defaultModel: "opus", install: "npm install -g @anthropic-ai/claude-code"),
        "ollama": LLMProvider(id: "ollama", label: "Ollama", bin: "ollama", kind: "local",
                              defaultModel: "qwen3.5:4b", install: "brew install ollama && ollama pull qwen3.5:4b"),
    ]

    public static let autoOrder = ["codex", "claude", "ollama"]
    /// Registry order (matches `Object.keys(PROVIDERS)`).
    public static let ids = ["codex", "claude", "ollama"]
    public static let preferenceValues = ["auto"] + ids

    public static func isKnown(_ id: String) -> Bool { all[id] != nil }

    /// Unknown → `auto`, on read and on write alike.
    public static func normalisePreference(_ value: String?) -> String {
        let id = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return preferenceValues.contains(id) ? id : "auto"
    }

    public static func resolveOrder(preference: String?, available: [String: Bool], strict: Bool = false) -> [String] {
        let pref = normalisePreference(preference)
        let can = { (id: String) in available[id] == true }
        if pref == "auto" { return autoOrder.filter(can) }
        if strict { return can(pref) ? [pref] : [] }
        return ([pref] + autoOrder.filter { $0 != pref }).filter(can)
    }

    public static func describeNoProviderAvailable(preference: String?, available: [String: Bool], strict: Bool = false) -> String {
        let pref = normalisePreference(preference)
        if strict, pref != "auto", available[pref] != true, let p = all[pref] {
            return "CXNotes is set to use \(p.label) only, but the \"\(p.bin)\" command was not found.\n"
                + "Install it (\(p.install)), pick a different provider in Settings, "
                + "or turn off \"Only use the selected provider\"."
        }
        let lines = ids.compactMap { all[$0] }.map { "  \($0.label.padding(toLength: 7, withPad: " ", startingAt: 0)) \($0.install)" }
        return "No AI summarisation provider found.\n"
            + "Recording and transcription still work — only the summary needs one of:\n"
            + lines.joined(separator: "\n")
    }

    /// Blank override = the default. Claude's default names a tier, which its
    /// CLI resolves to the newest release it knows.
    public static func resolveModel(_ id: String, overrides: [String: String] = [:]) -> String? {
        guard let p = all[id] else { return nil }
        let o = currentModelId((overrides[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        return o.isEmpty ? p.defaultModel : o
    }

    /// A saved id from a retired generation becomes the current model for its
    /// tier (Codex) or the tier's alias (Claude up to 5.5), so a choice saved
    /// before the models moved keeps answering. Newer and custom ids are kept.
    public static func currentModelId(_ model: String) -> String {
        if model.hasPrefix("gpt-5") { // model-pin-ok: migration map from the retired generation
            if ["mini", "nano", "luna"].contains(where: model.contains) { return "gpt-6-luna" }
            return model.contains("terra") ? "gpt-6.1-terra" : "gpt-6.2-sol"
        }
        let parts = model.split(separator: "-")
        guard parts.count >= 3, parts[0] == "claude", ["haiku", "sonnet", "opus"].contains(parts[1]),
              let major = Int(parts[2]) else { return model }
        // A longer number is a release date, not a minor version.
        let minor = parts.count > 3 && parts[3].count <= 2 ? Int(parts[3]) ?? 0 : 0
        return (major, minor) <= (5, 5) ? String(parts[1]) : model
    }
}

/// The options every LLM entry point threads through (invariant #19).
public struct LLMOptions: Equatable, Sendable {
    public var provider: String
    public var strict: Bool
    public var models: [String: String]

    public init(provider: String = "auto", strict: Bool = false, models: [String: String] = [:]) {
        self.provider = LLMProviders.normalisePreference(provider)
        self.strict = strict
        self.models = models
    }

    public static func from(provider: JSONValue, strict: JSONValue, models: JSONValue) -> LLMOptions {
        var m: [String: String] = [:]
        for (k, v) in models.objectValue ?? [:] { if let s = v.stringValue { m[k] = s } }
        return LLMOptions(provider: provider.stringValue ?? "auto", strict: strict.boolValue == true, models: m)
    }

    /// Read fresh from a settings store (per call, so a change applies to the next summary).
    public static func from(store: SettingsStore) -> LLMOptions {
        from(provider: store.get("llmProvider"), strict: store.get("llmProviderStrict"), models: store.get("llmModels"))
    }

    /// For non-app callers: read the stored config file directly.
    public static func readStored(home: String = AppPaths.currentHome) -> LLMOptions {
        for candidate in AppPaths(home: home).storeConfigCandidates {
            guard let parsed = JSONFile.read(candidate), let obj = parsed.objectValue, obj["llmProvider"] != nil else { continue }
            return from(provider: parsed["llmProvider"], strict: parsed["llmProviderStrict"], models: parsed["llmModels"])
        }
        return LLMOptions()
    }
}
