import CXNotesKit
import Foundation

// The vault-naming and export half of `services/summariser.js` (invariant #25).
//
// Vault convention: `<CATEGORY> <Who|Topic> <MM.DD.YY>.md`, ≤ 40 chars so it
// reads untruncated in Obsidian's file explorer. The category tables and the
// user's own names come from the vault profile, never a literal; every function
// takes the profile explicitly (defaulting to `VaultProfile.active`).
//
// Public surface:
//   ExportOptions
//   NoteNaming.buildObsidianFilename(notesPath:options:profile:) -> String
//   NoteNaming.categoryForDestination / categoryForContent / resolveCategory
//   NoteNaming.restampCategoryForDestination(_:subdirectory:profile:)
//   NoteNaming.stripSelf / formatPeople / cleanCalendarTitle / dedupeTitleAgainstPeople
//   NoteNaming.truncateMiddle(_:room:) / normaliseExportTitle / formatTimestampForFilename
//   NoteNaming.exportNotesToObsidian(notesPath:vaultDir:options:profile:) throws -> String?

public struct ExportOptions: Equatable, Sendable {
    /// Preferred title for the exported note.
    public var title: String?
    public var participants: String?
    /// ISO timestamp used in the filename (local time when it has no zone).
    public var startTime: String?
    /// Existing export path to overwrite (reprocess).
    public var existingPath: String?
    /// Vault-relative folder to file into (auto-filing). Collision-suffixed so
    /// it never overwrites a neighbour; nil = legacy flat root export.
    public var subdirectory: String?

    public init(title: String? = nil, participants: String? = nil, startTime: String? = nil,
                existingPath: String? = nil, subdirectory: String? = nil) {
        self.title = title; self.participants = participants; self.startTime = startTime
        self.existingPath = existingPath; self.subdirectory = subdirectory
    }
}

public enum NoteNaming {
    /// Was 120, which let one name run to a title plus three attendees plus the date.
    public static let obsidianFilenameLimit = 40

    /// Roles the transcriber emits that are not people.
    static let nonPeople: Set<String> = [
        "audience", "audience speaker", "speaker", "unknown", "unknown speaker",
        "remote speaker", "local speaker", "participant", "participants",
        "everyone", "all", "team", "guest", "host", "others", "n/a", "none",
    ]

    static let honorifics: Set<String> = [
        "mr", "mrs", "ms", "miss", "dr", "prof", "professor", "sir", "rev",
        "mr.", "mrs.", "ms.", "dr.",
    ]

    static let titleStopwords: Set<String> = [
        "call", "calls", "meeting", "meetings", "notes", "note", "summary",
        "w", "with", "and", "the", "a", "an", "for", "on", "of", "to", "re",
        "talk", "chat", "session", "catch", "up", "recording", "transcript",
        "discussion", "convo", "conversation", "untitled",
    ]

    static let calendarCruft = #"^(accepted|declined|tentative|invitation|updated invitation|canceled|cancelled)\s*[:-]?\s*"#

    static let topicAliases: [String: String] = [
        "business development": "Biz Dev",
        "biz dev": "Biz Dev",
        "development": "Dev",
        "dev": "Dev",
        "e2e": "E2E",
        "kickoff": "Kickoff",
        "kick off": "Kickoff",
        "sync": "Sync",
        "demo": "Demo",
        "therapy": "Therapy",
    ]

    /// Titles that beat the counterpart's name in the middle slot.
    static let titleKeep: Set<String> = ["therapy", "dev", "kickoff", "sync", "demo", "e2e"]

    // MARK: Category

    /// The code for a vault-relative destination folder: longest matching
    /// prefix wins. Derived from the FOLDER, never the content, so it is always
    /// re-derivable — which is what lets a refile re-stamp the name.
    public static func categoryForDestination(_ subdirectory: String?, profile: VaultProfile = .active) -> String {
        let dir = RX.replaceAll(subdirectory ?? "", #"^/+|/+$"#, "")
        var best: (folder: String, code: String)?
        for entry in profile.categoryByDestination where dir == entry.folder || dir.hasPrefix("\(entry.folder)/") {
            if best == nil || entry.folder.jsLength > best!.folder.jsLength { best = entry }
        }
        return best?.code ?? ""
    }

    /// The code the CONTENT earns, for folders that say nothing. Whole-token,
    /// case-insensitive over title + participants; first hit wins. '' when
    /// nothing matches — there is deliberately no default code: a fallback
    /// stamps itself on everything that matched nothing.
    public static func categoryForContent(_ title: String?, _ participants: String?, profile: VaultProfile = .active) -> String {
        let joined = [title, participants].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        let haystack = RX.replaceAll(" \(joined) ".lowercased(), #"[^a-z0-9]+"#, " ")
        for entry in profile.categoryByContent where entry.keywords.contains(where: { haystack.contains(" \($0) ") }) {
            return entry.code
        }
        return ""
    }

    /// The folder's code, else whatever the content earns, else nothing.
    public static func resolveCategory(subdirectory: String? = nil, title: String? = nil, participants: String? = nil,
                                       profile: VaultProfile = .active) -> String {
        let folder = categoryForDestination(subdirectory, profile: profile)
        return folder.isEmpty ? categoryForContent(title, participants, profile: profile) : folder
    }

    /// Re-stamp a filename's category for a new destination folder. A note that
    /// moves folders MUST be renamed too, or the convention stops being
    /// re-derivable. Moving INTO a folder with no code (the catch-all) keeps a
    /// CONTENT code (the content has not changed) and strips a folder code.
    public static func restampCategoryForDestination(_ filename: String, subdirectory: String?, profile: VaultProfile = .active) -> String {
        let folderCode = categoryForDestination(subdirectory, profile: profile)
        let ext = filename.pathExtensionWithDot
        let stem = filename.jsSlice(0, filename.jsLength - ext.jsLength)
        let lead = stem.components(separatedBy: " ").first ?? ""
        let contentCategories = Set(profile.categoryByContent.map(\.code))
        let known = Set(profile.categoryByDestination.map(\.code)).union(contentCategories)
        let hasLead = known.contains(lead)
        let rest = hasLead ? stem.jsSlice(lead.jsLength).jsTrim : stem
        let code = !folderCode.isEmpty ? folderCode : (hasLead && contentCategories.contains(lead) ? lead : "")
        return [code, rest].filter { !$0.isEmpty }.joined(separator: " ") + ext
    }

    // MARK: People

    /// Counterpart first names. The user is dropped (they attend everything);
    /// so is a list that is mostly raw usernames, which name nobody.
    public static func stripSelf(_ participants: String?, profile: VaultProfile = .active) -> [String] {
        let selfNames = profile.selfNameSet
        let named = RX.split(participants ?? "", #"[,;/\n]|\band\b"#, ci: true)
            .map { RX.replaceAll($0, #"\(.*?\)"#, "").jsTrim }
            .filter { !$0.isEmpty }
            .filter { RX.split($0, #"\s+"#).count <= 4 && $0.jsLength <= 40 }
            .filter { !selfNames.contains($0.lowercased()) && !nonPeople.contains($0.lowercased()) }
        if named.isEmpty { return [] }
        let isUsername = { (n: String) in RX.test(#"\d"#, n) || n.contains(".") || n.contains("@") }
        if named.filter(isUsername).count * 2 > named.count { return [] }

        var out: [String] = []
        var seen = Set<String>()
        for person in named where !isUsername(person) {
            let first = firstNameOf(person)
            if !first.isEmpty && !seen.contains(first.lowercased()) {
                seen.insert(first.lowercased())
                out.append(first)
            }
        }
        return out
    }

    static func firstNameOf(_ name: String) -> String {
        for raw in RX.split(name, #"\s+"#) {
            let token = RX.replaceAll(raw.jsTrim, #"^[^A-Za-z0-9]+|[^A-Za-z0-9'-]+$"#, "")
            if token.isEmpty || honorifics.contains(token.lowercased()) { continue }
            return token == token.uppercased() ? token : token.jsSlice(0, 1).uppercased() + token.jsSlice(1)
        }
        return ""
    }

    /// `First` · `First, First` · `First et al`
    public static func formatPeople(_ people: [String]) -> String {
        if people.count == 1 { return people[0] }
        if people.count == 2 { return "\(people[0]), \(people[1])" }
        return "\(people.first ?? "") et al"
    }

    /// Drop the calendar client's `Accepted: ` / `Invitation: ` prefix.
    public static func cleanCalendarTitle(_ title: String?) -> String {
        RX.replaceFirst(title ?? "", calendarCruft, "", ci: true).jsTrim
    }

    /// Title content words, minus anything the rest of the name already says.
    public static func dedupeTitleAgainstPeople(_ title: String?, _ people: [String], _ category: String,
                                                profile: VaultProfile = .active) -> String {
        var drop = titleStopwords.union(profile.selfNameSet)
        for p in people { drop.insert(p.lowercased()) }
        drop.insert(category.lowercased())

        // A content-earned code already says what earned it; those words must
        // not be repeated in the topic (`BD Biz Dev Planning`).
        var cleaned = cleanCalendarTitle(title)
        let earned = profile.categoryByContent.first { $0.code == category }
        for kw in earned?.keywords ?? [] {
            // Keywords are spliced in unescaped, exactly as the JS did; one that
            // is not a valid pattern is skipped rather than crashing.
            let pattern = "(^|[^a-z0-9])" + RX.replaceAll(kw, #"\s+"#, #"[\\s_-]+"#) + "(?![a-z0-9])"
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            cleaned = re.stringByReplacingMatches(in: cleaned, range: RX.range(cleaned), withTemplate: "$1")
        }

        let tokens = RX.split(RX.replaceAll(cleaned, #"[_-]+"#, " "), #"\s+"#)
            .map { RX.replaceAll($0, #"[^A-Za-z0-9:&'/]"#, "") }
            .filter { !$0.isEmpty && !drop.contains($0.lowercased()) && !RX.test(#"^\d+$"#, $0) }

        let phrase = tokens.joined(separator: " ").lowercased()
        if let alias = topicAliases[phrase] { return alias }
        return tokens.prefix(3).map { topicAliases[$0.lowercased()] ?? ($0.jsSlice(0, 1).uppercased() + $0.jsSlice(1)) }
            .joined(separator: " ")
    }

    // MARK: Filename

    /// `<CATEGORY> <Who|Topic> <MM.DD.YY>.md` — the date is last and never truncated.
    public static func buildObsidianFilename(notesPath: String, options: ExportOptions, profile: VaultProfile = .active) -> String {
        let fallback = notesPath.lastPathComponent.hasSuffix(".md") && notesPath.lastPathComponent != ".md"
            ? String(notesPath.lastPathComponent.dropLast(3)) : notesPath.lastPathComponent
        let rawTitle = normaliseExportTitle((options.title?.isEmpty == false) ? options.title! : fallback)
        let category = resolveCategory(subdirectory: options.subdirectory, title: rawTitle,
                                       participants: options.participants, profile: profile)
        let people = stripSelf(options.participants, profile: profile)
        let topic = dedupeTitleAgainstPeople(rawTitle, people, category, profile: profile)
        let timestamp = formatTimestampForFilename(options.startTime)

        // A named counterpart wins, except where the title says more than the
        // name does — a therapy session is a therapy session whoever ran it.
        let middle: String
        if !topic.isEmpty && titleKeep.contains(topic.lowercased()) { middle = topic }
        else if !people.isEmpty { middle = formatPeople(people) }
        else { middle = topic }

        func build(_ mid: String) -> String {
            [category, mid, timestamp ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        }

        // The compression ladder: `et al` → drop the second attendee → the
        // topic. The literal `Meeting` is NOT on it — when it sat ahead of
        // truncation, every over-budget topic became the word "Meeting". It is
        // only for a middle that is genuinely empty.
        var candidates = [middle]
        if people.count == 2 { candidates += ["\(people[0]) et al", people[0]] }
        candidates.append(topic)
        for mid in candidates where !mid.isEmpty && "\(build(mid)).md".jsLength <= obsidianFilenameLimit {
            return "\(build(mid)).md"
        }
        let room = obsidianFilenameLimit - ".md".jsLength - (build("x").jsLength - 1)
        return "\(build(truncateMiddle(middle.isEmpty ? "Meeting" : middle, room: room))).md"
    }

    /// A title in filesystem-safe form.
    public static func normaliseExportTitle(_ value: String?) -> String {
        var s = value ?? ""
        s = RX.replaceFirst(s, #"\.[^/.]+$"#, "")
        s = RX.replaceFirst(s, #"[_-]+notes?$"#, "", ci: true)
        s = RX.replaceFirst(s, #"[_-]+transcript$"#, "", ci: true)
        s = RX.replaceFirst(s, #"[_-]+session$"#, "", ci: true)
        s = RX.replaceAll(s, #"[<>:"/\\|?*\x{0000}-\x{001F}]"#, " ")
        s = RX.replaceAll(s, #"[_-]+"#, " ")
        s = RX.replaceAll(s, #"\s+"#, " ")
        return s.jsTrim
    }

    /// `MM.DD.YY` in local time; nil for a missing or unparseable value.
    public static func formatTimestampForFilename(_ value: String?) -> String? {
        guard let value, !value.isEmpty, let date = jsParseDate(value) else { return nil }
        return formatTimestampForFilename(date)
    }

    public static func formatTimestampForFilename(_ date: Date) -> String {
        let c = localComponents(date)
        let year = String(c.year ?? 0)
        return "\(pad2(c.month ?? 0)).\(pad2(c.day ?? 0)).\(year.jsSlice(-2))"
    }

    /// Fit the middle slot into `room` characters. Only the middle is ever cut;
    /// whole words first, and a single word wider than the room is sliced,
    /// because the alternative is a name with no middle at all.
    public static func truncateMiddle(_ middle: String, room: Int) -> String {
        let words = RX.split(middle.jsTrim, #"\s+"#).filter { !$0.isEmpty }
        var kept: [String] = []
        for word in words {
            if (kept + [word]).joined(separator: " ").jsLength > room { break }
            kept.append(word)
        }
        if !kept.isEmpty { return kept.joined(separator: " ") }
        return (words.first ?? "Meeting").jsSlice(0, max(room, 3))
    }

    // MARK: Export

    /// Copy the generated notes into the vault. The app's own notes copy is
    /// untouched. Nil when no vault is configured (invariant #17: null is valid).
    @discardableResult
    public static func exportNotesToObsidian(notesPath: String, vaultDir: String?, options: ExportOptions = ExportOptions(),
                                             profile: VaultProfile = .active) throws -> String? {
        guard let vaultDir, !vaultDir.isEmpty else { return nil }
        guard FS.exists(notesPath) else { throw CXNotesError("Notes file not found: \(notesPath)") }

        let resolvedVault = vaultDir.resolvedPath
        FS.mkdirp(resolvedVault)
        let exportPath = resolveObsidianExportPath(vaultDir: resolvedVault, notesPath: notesPath, options: options, profile: profile)
        FS.mkdirp(exportPath.deletingLastPathComponent)
        guard let data = FileManager.default.contents(atPath: notesPath) else {
            throw CXNotesError("Notes file not found: \(notesPath)")
        }
        try data.write(to: URL(fileURLWithPath: exportPath))
        cxlog.info("Obsidian export complete: \(exportPath)")
        return exportPath
    }

    static func resolveObsidianExportPath(vaultDir: String, notesPath: String, options: ExportOptions, profile: VaultProfile) -> String {
        if let existing = options.existingPath, !existing.isEmpty { return existing.resolvedPath }
        let filename = buildObsidianFilename(notesPath: notesPath, options: options, profile: profile)
        if let sub = options.subdirectory, !sub.isEmpty {
            // Filed exports get a collision suffix — an auto-filed note must never
            // clobber a neighbour. The flat export keeps its stable-name overwrite.
            // `path.join` semantics: a leading slash on the subfolder does not
            // re-root it (Kit's `join` would).
            let targetDir = (join(vaultDir, String(sub.drop(while: { $0 == "/" }))) as NSString).standardizingPath
            // A subfolder from settings may carry `..`; one that resolves
            // outside the vault is not a filing destination. Fall back to the
            // flat export rather than writing elsewhere on disk.
            let root = (vaultDir as NSString).standardizingPath
            guard targetDir == root || targetDir.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
                cxlog.warn("Export subfolder \(sub) resolves outside the vault — exporting to the vault root")
                return join(vaultDir, filename)
            }
            return join(targetDir, resolveCollision(dir: targetDir, filename: filename))
        }
        return join(vaultDir, filename)
    }
}
