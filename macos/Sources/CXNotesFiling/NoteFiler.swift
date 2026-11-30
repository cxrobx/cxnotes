import Foundation
import CXNotesKit

/// Vault auto-filing — port of `services/noteFiler.js`.
///
/// Decides WHERE in the vault an exported note belongs, tiered:
///   1. deterministic keyword/people scoring — routes at score ≥ 4 AND a
///      margin ≥ 2 over the runner-up;
///   2. otherwise the injected `runLLM` picks from the top 5 + `none` (90 s
///      race, strict single-JSON contract, confidence ≥ 0.6);
///   3. otherwise `Inbox/` (some evidence — a human call) or the `Meetings/`
///      catch-all (none at all, so a new person/product doesn't spam prompts).
/// `classifyNote` never throws; nil tells the caller to fall back to the flat
/// export — notes are never lost to filing.
///
/// No built-in rules: which keywords and people point where is true of one
/// vault only, so rules come from the `vaultFilingRules` setting and discovery
/// folders from the vault profile (invariants #17, #25).
public enum NoteFiler {
    public static let catchAllRel = "Meetings"
    public static let inboxRel = "Inbox"
    public static let defaultLLMTimeout: TimeInterval = 90
    public static let deterministicMinScore = 4.0
    public static let deterministicMinMargin = 2.0
    public static let llmMinConfidence = 0.6
    public static let nameIndexMaxFiles = 200
    public static let nameOverlapCap = 2

    /// Built-in routing rules: none (see above).
    public static let defaultFilingRules: [JSONValue] = []

    /// Too generic to identify a destination. The profile's `filingStopwords`
    /// (typically the user's own first name) are added at call time.
    static let tokenStopwords: Set<String> = [
        "and", "the", "with", "for", "from", "call", "calls", "meeting", "meetings", "note", "notes", "sync",
        "weekly", "monthly", "kickoff", "debrief", "client", "summary", "follow", "check",
    ]

    public struct Rule: Equatable, Sendable {
        public let id: String
        public let destination: String
        public let keywords: [String]
        public let people: [String]
    }

    public struct Destination: Equatable, Sendable {
        public let id: String
        public let rel: String
        public let dir: String
        public let keywords: [String]
        public let people: [String]
        /// "rule" | "auto"
        public let source: String
    }

    public struct Scored: Equatable, Sendable {
        public let destination: Destination
        public let score: Double
        public let matched: [String]
        public var id: String { destination.id }
        public var rel: String { destination.rel }
    }

    public struct Signals: Equatable, Sendable {
        public var title: String
        public var participants: String
        public var agenda: String
        public var notesExcerpt: String
        public init(title: String = "", participants: String = "", agenda: String = "", notesExcerpt: String = "") {
            self.title = title; self.participants = participants; self.agenda = agenda; self.notesExcerpt = notesExcerpt
        }
    }

    public struct Candidate: Equatable, Sendable {
        public let id: String
        public let rel: String
        public let dir: String
        public let score: Double
    }

    public enum Method: String, Sendable { case deterministic, llm, catchAll = "catch-all", inbox }

    public struct Decision: Equatable, Sendable {
        public let destinationRel: String
        public let destinationDir: String
        public let method: Method
        public let confidence: Double
        public let reason: String
        /// The plausible (score > 0) top three, for the triage pop-up.
        public let candidates: [Candidate]

        /// The shape recorded in `manifest.processing.vaultFiling`.
        public var json: JSONValue {
            ["destinationRel": .string(destinationRel), "destinationDir": .string(destinationDir),
             "method": .string(method.rawValue), "confidence": .number(confidence), "reason": .string(reason),
             "candidates": .array(candidates.map { ["id": .string($0.id), "rel": .string($0.rel), "dir": .string($0.dir),
                                                    "score": .number($0.score)] })]
        }
    }

    public struct LLMPick: Equatable, Sendable {
        public let destinationId: String
        public let confidence: Double
        public let reason: String
    }

    // MARK: Matching

    /// Whole-token, case-insensitive; multi-word keywords tolerate any whitespace.
    static func keywordRegex(_ keyword: String) -> JSRegex {
        let words = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace }).map { JSRegex.escape(String($0)) }
        return JSRegex("\\b\(words.joined(separator: "\\s+"))\\b", .caseInsensitive)
    }

    /// Lowercase identifying tokens (≥ 3 chars, non-numeric, stopwords removed).
    static func tokenise(_ value: String, profile: VaultProfile) -> [String] {
        let extra = Set(profile.filingStopwords)
        return JSRegex("[^a-z0-9]+").split(value.lowercased()).filter { t in
            t.count >= 3 && !tokenStopwords.contains(t) && !extra.contains(t) && !t.allSatisfy(\.isNumber)
        }
    }

    static func normaliseRule(_ rule: JSONValue) -> Rule? {
        guard rule.objectValue != nil,
              let id = rule["id"].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
              let dest = rule["destination"].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !dest.isEmpty
        else { return nil }
        func clean(_ v: JSONValue) -> [String] {
            (v.arrayValue ?? []).compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.map { $0.lowercased() }
        }
        return Rule(id: id, destination: dest, keywords: clean(rule["keywords"]), people: clean(rule["people"]))
    }

    /// Overrides (the `vaultFilingRules` setting) win by `id` — in the default's
    /// position, like a JS Map — unknown ids append, malformed entries drop.
    public static func mergeFilingRules(_ defaults: [JSONValue], _ overrides: [JSONValue]?) -> [Rule] {
        var order: [String] = []
        var byId: [String: Rule] = [:]
        for raw in defaults + (overrides ?? []) {
            guard let rule = normaliseRule(raw) else { continue }
            if byId[rule.id] == nil { order.append(rule.id) }
            byId[rule.id] = rule
        }
        return order.map { byId[$0]! }
    }

    /// Directory entries that are real directories (lstat semantics, matching
    /// Node's `Dirent.isDirectory()`: a symlink is not followed), sorted.
    static func subdirectories(_ dir: String) -> [String]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        return names.sorted().filter { name in
            let attrs = try? FileManager.default.attributesOfItem(atPath: join(dir, name))
            return (attrs?[.type] as? FileAttributeType) == .typeDirectory
        }
    }

    /// Every rule destination plus any auto-discovered `<parent>/<name>/<subdir>`
    /// for the profile's `discoveryGroups` (first existing subdir wins) — so a new
    /// client is just "make the folder". Deduped by vault-relative path
    /// (case-insensitive). A missing vault yields only the rule destinations.
    public static func discoverDestinations(vaultDir: String, rules: [Rule],
                                            groups: [VaultProfile.DiscoveryGroup]? = nil,
                                            profile: VaultProfile = .active) -> [Destination] {
        var out: [Destination] = []
        var seen = Set<String>()
        func add(_ id: String, _ rel: String, _ keywords: [String], _ people: [String], _ source: String) {
            var norm = rel.replacingOccurrences(of: "\\", with: "/")
            while norm.hasPrefix("/") { norm.removeFirst() }
            while norm.hasSuffix("/") { norm.removeLast() }
            if norm.isEmpty || seen.contains(norm.lowercased()) { return }
            seen.insert(norm.lowercased())
            out.append(Destination(id: id, rel: norm, dir: join(vaultDir, norm), keywords: keywords, people: people,
                                   source: source))
        }
        for rule in rules { add(rule.id, rule.destination, rule.keywords, rule.people, "rule") }
        for group in groups ?? profile.discoveryGroups {
            guard let entries = subdirectories(join(vaultDir, group.parent)) else { continue }
            for name in entries {
                for sub in group.subdirs {
                    let rel = "\(group.parent)/\(name)/\(sub)"
                    guard FS.exists(join(vaultDir, rel)) else { continue }
                    let slug = JSRegex("^-+|-+$").replaceAll(JSRegex("[^a-z0-9]+").replaceAll(name.lowercased(), with: "-"),
                                                            with: "")
                    add("auto-\(slug)", rel, [name.lowercased()], [], "auto")
                    break
                }
            }
        }
        return out
    }

    /// Tokens of existing `.md` filenames per destination (≤ 200 files): the
    /// attendee-overlap signal. A missing destination has an empty index.
    public static func buildNameIndex(_ destinations: [Destination], profile: VaultProfile = .active) -> [String: Set<String>] {
        var index: [String: Set<String>] = [:]
        for dest in destinations {
            var tokens = Set<String>()
            let names = FS.list(dest.dir).sorted().filter { $0.lowercased().hasSuffix(".md") }.prefix(nameIndexMaxFiles)
            for name in names {
                tokens.formUnion(tokenise(String(name.dropLast(3)), profile: profile))
            }
            index[dest.id] = tokens
        }
        return index
    }

    /// Weights: keyword in title +3 · in participants/agenda +1.5 · rule person in
    /// participants +2 · participant tokens in the destination's filename index
    /// +1 each, capped at +2 (a scored signal, never a router alone — names recur
    /// across folders). Descending, stable.
    public static func scoreDestinations(_ signals: Signals, _ destinations: [Destination],
                                         _ nameIndex: [String: Set<String>], profile: VaultProfile = .active) -> [Scored] {
        let title = signals.title
        let secondary = [signals.participants, signals.agenda].filter { !$0.isEmpty }.joined(separator: "\n")
        let participants = signals.participants
        let participantTokens = tokenise(participants, profile: profile)

        let scored = destinations.map { dest -> Scored in
            var score = 0.0
            var matched: [String] = []
            for keyword in dest.keywords {
                let re = keywordRegex(keyword)
                if re.test(title) {
                    score += 3; matched.append("\"\(keyword)\" in title")
                } else if !secondary.isEmpty, re.test(secondary) {
                    score += 1.5; matched.append("\"\(keyword)\" in participants/agenda")
                }
            }
            for person in dest.people where !participants.isEmpty && keywordRegex(person).test(participants) {
                score += 2; matched.append("person \"\(person)\"")
            }
            if let index = nameIndex[dest.id], !index.isEmpty, !participantTokens.isEmpty {
                let overlap = participantTokens.filter { index.contains($0) }.count
                if overlap > 0 {
                    score += Double(min(nameOverlapCap, overlap))
                    matched.append("\(overlap) attendee name(s) in existing filenames")
                }
            }
            return Scored(destination: dest, score: score, matched: matched)
        }
        return stableSorted(scored) { $0.score > $1.score }
    }

    /// Route without the LLM only when the top score is strong AND clearly ahead.
    public static func decideDeterministic(_ scored: [Scored]) -> Scored? {
        guard let top = scored.first, top.score >= deterministicMinScore else { return nil }
        let runnerUp = scored.count > 1 ? scored[1].score : 0
        return top.score - runnerUp >= deterministicMinMargin ? top : nil
    }

    // MARK: LLM tier

    public static func buildFilingPrompt(_ signals: Signals, candidates: [Scored]) -> String {
        var lines = [
            "You are filing a finished meeting note into an Obsidian vault, organised by client/project.",
            "Choose the single best destination folder for this note from the candidates below,",
            "or \"none\" if it genuinely belongs to none of them (e.g. a brand-new person or product).",
            "",
            "Candidate destinations:",
        ]
        for c in candidates {
            // Ground the model in each destination's domain.
            var hints: [String] = []
            if !c.destination.keywords.isEmpty { hints.append("topics: \(c.destination.keywords.joined(separator: ", "))") }
            if !c.matched.isEmpty { hints.append("matched this note: \(c.matched.joined(separator: "; "))") }
            lines.append("- id: \(c.id) → \(c.rel)\(hints.isEmpty ? "" : " (\(hints.joined(separator: " | ")))")")
        }
        lines += ["", "Meeting note:"]
        if !signals.title.isEmpty { lines.append("Title: \(signals.title)") }
        if !signals.participants.isEmpty { lines.append("Participants: \(signals.participants)") }
        if !signals.agenda.isEmpty { lines.append("Agenda: \(signals.agenda)") }
        if !signals.notesExcerpt.isEmpty { lines += ["Excerpt:", "\"\"\"", signals.notesExcerpt, "\"\"\""] }
        lines += [
            "",
            "Respond with ONLY a single JSON object — no code fences, no commentary:",
            "{\"destination\": \"<candidate id or none>\", \"confidence\": <number 0 to 1>, \"reason\": \"<one short sentence>\"}",
        ]
        return lines.joined(separator: "\n")
    }

    /// The first balanced top-level `{…}` (brace- and string-aware): LLMs love
    /// wrapping JSON in prose and fences.
    static func extractFirstJsonObject(_ text: String) -> String? {
        let chars = Array(text)
        guard let start = chars.firstIndex(of: "{") else { return nil }
        var depth = 0, inString = false, escaped = false
        for i in start..<chars.count {
            let ch = chars[i]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
                continue
            }
            if ch == "\"" { inString = true }
            else if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 { return String(chars[start...i]) }
            }
        }
        return nil
    }

    /// Defensive parse; nil on anything off-contract.
    public static func parseFilingResponse(_ text: String?, candidateIds: [String]) -> LLMPick? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let withoutFences = JSRegex("```[a-z]*\\n?", .caseInsensitive).replaceAll(text, with: "")
        guard let jsonText = extractFirstJsonObject(withoutFences),
              let parsed = try? JSONValue.parse(jsonText), let obj = parsed.objectValue,
              let dest = obj["destination"]?.stringValue else { return nil }
        let destinationId = dest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let valid = Set(candidateIds.map { $0.lowercased() })
        if destinationId != "none" && !valid.contains(destinationId) { return nil }
        // `Number(parsed.confidence)`: an absent key is NaN.
        let confidence = obj["confidence"].map { jsNumber($0) } ?? .nan
        guard confidence.isFinite else { return nil }
        let reason = obj["reason"]?.stringValue.map { String($0.prefix(300)) } ?? ""
        return LLMPick(destinationId: destinationId, confidence: max(0, min(1, confidence)), reason: reason)
    }

    // MARK: The tier flow

    public typealias RunLLM = @Sendable (String) async throws -> String

    /// - Parameters:
    ///   - rules: the raw `vaultFilingRules` setting (merged over the empty defaults).
    ///   - runLLM: the summariser's `runLLM` with the user's provider options
    ///     (invariant #19); nil behaves as LLM-unavailable.
    public static func classifyNote(_ signals: Signals, vaultDir: String?, rules: [JSONValue]? = nil,
                                    runLLM: RunLLM? = nil, timeout: TimeInterval = defaultLLMTimeout,
                                    profile: VaultProfile = .active) async -> Decision? {
        guard let vaultDir, !vaultDir.isEmpty, FS.exists(vaultDir) else { return nil }

        let merged = mergeFilingRules(defaultFilingRules, rules)
        let destinations = discoverDestinations(vaultDir: vaultDir, rules: merged, profile: profile)
        let nameIndex = buildNameIndex(destinations, profile: profile)
        let scored = scoreDestinations(signals, destinations, nameIndex, profile: profile)

        let candidates = scored.filter { $0.score > 0 }.prefix(3)
            .map { Candidate(id: $0.id, rel: $0.rel, dir: $0.destination.dir, score: $0.score) }
        func finish(_ rel: String, _ method: Method, _ confidence: Double, _ reason: String) -> Decision {
            Decision(destinationRel: rel, destinationDir: join(vaultDir, rel), method: method, confidence: confidence,
                     reason: reason, candidates: Array(candidates))
        }

        if let d = decideDeterministic(scored) {
            return finish(d.rel, .deterministic, 1, "matched \(d.matched.joined(separator: ", "))")
        }

        // LLM tier: the top five scored candidates plus "none".
        let llmCandidates = Array(scored.prefix(5))
        var parsed: LLMPick?
        if let runLLM, !llmCandidates.isEmpty {
            let prompt = buildFilingPrompt(signals, candidates: llmCandidates)
            // A hung or failed call resolves to nil, never into the caller.
            let raw: String? = await raceWithTimeout(seconds: timeout) { try? await runLLM(prompt) }
            if let raw { parsed = parseFilingResponse(raw, candidateIds: llmCandidates.map(\.id)) }
        }

        if let p = parsed, p.confidence >= llmMinConfidence {
            if p.destinationId == "none" {
                return finish(catchAllRel, .catchAll, p.confidence, p.reason.isEmpty ? "no plausible destination" : p.reason)
            }
            if let chosen = llmCandidates.first(where: { $0.id.lowercased() == p.destinationId }) {
                return finish(chosen.rel, .llm, p.confidence, p.reason.isEmpty ? "LLM pick" : p.reason)
            }
        }

        // LLM unavailable / timed out / off-contract / unsure. Escalate only with
        // SOME evidence; otherwise a new person or product goes quietly to the
        // catch-all instead of spamming prompts.
        if let top = scored.first, top.score > 0 {
            return finish(inboxRel, .inbox, 0, "ambiguous — needs a human call")
        }
        return finish(catchAllRel, .catchAll, 0, "no matching destination")
    }

    /// Kit's collision-safe naming (`Name.md` → `Name 2.md` …), re-exported for
    /// the filing call sites.
    public static func resolveCollision(dir: String, filename: String) -> String {
        CXNotesKit.resolveCollision(dir: dir, filename: filename)
    }
}
