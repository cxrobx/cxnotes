import Foundation
import CXNotesKit
import CXNotesFiling
import CXNotesProcessing

/// `exportNotesToVault` options plus the classification-only fields.
public struct FileOptions: Equatable, Sendable {
    public var title: String?
    public var participants: String?
    public var agenda: String?
    public var startTime: String?
    public var existingPath: String?
    public var manifestPath: String?
    public init(title: String? = nil, participants: String? = nil, agenda: String? = nil, startTime: String? = nil,
                existingPath: String? = nil, manifestPath: String? = nil) {
        self.title = title; self.participants = participants; self.agenda = agenda; self.startTime = startTime
        self.existingPath = existingPath; self.manifestPath = manifestPath
    }

    func export(subdirectory: String? = nil) -> ExportOptions {
        ExportOptions(title: title, participants: participants, startTime: startTime, existingPath: existingPath,
                      subdirectory: subdirectory)
    }
}

extension Coordinator {
    // MARK: Vault directory (invariant #17)

    /// The vault to export into, or nil when there isn't one. `vaultDirectory`
    /// is deliberately NOT in the store defaults: `has()` separates "never
    /// asked" from "cleared on purpose". The first read resolves and persists
    /// the answer once — the legacy `~/Documents/CX` if it still exists
    /// (upgrade continuity), else Obsidian's own registry, else `''`, a
    /// first-class "no vault" state. Persisting `''` records that detection
    /// already ran and found nothing, so it is never re-scanned.
    public func getVaultDirectory() -> String? {
        if !store.has("vaultDirectory") {
            let detected = env.detectVault([env.paths.legacyVaultDirectory])
            store.set("vaultDirectory", .string(detected ?? ""))
            log(detected.map { "Vault directory detected: \($0)" }
                ?? "No Obsidian vault found — notes stay in the recordings folder until one is set.")
            return detected
        }
        return VaultLocator.normalise(store.string("vaultDirectory"), home: env.paths.home)
    }

    /// Export to the configured vault; a no-op returning nil without one.
    func exportNotesToVault(_ notesPath: String, _ options: ExportOptions) throws -> String? {
        try services.exportNotes(notesPath, getVaultDirectory(), options)
    }

    /// First ~1500 chars of the notes — classification signal for the LLM tier.
    func readNotesExcerpt(_ notesPath: String) -> String {
        String((FS.readText(notesPath) ?? "").prefix(1500))
    }

    /// Classify a finished note into its vault destination, then export there.
    ///
    /// Tier flow lives in NoteFiler (deterministic → LLM → Inbox/catch-all).
    /// This wrapper owns the app-side policy: a reprocess with a recorded
    /// export path, or the toggle off → the plain export unchanged; an Inbox
    /// placement pops the triage prompt; ANY failure falls back to the flat
    /// export — notes are never lost to the filing feature.
    public func fileAndExportNotes(_ notesPath: String, _ options: FileOptions) async throws
        -> (obsidianPath: String?, filing: FilingDecision?) {
        let vaultDir = getVaultDirectory()
        // The plain export. Its own failure propagates, as in the JS — the
        // caller records it on the manifest, and notes.md is untouched.
        func flat() throws -> String? { try exportNotesToVault(notesPath, options.export()) }
        // No vault means nowhere to file TO. Short-circuit to the plain export,
        // itself a no-op without a vault.
        guard let vaultDir, !vaultDir.isEmpty, (options.existingPath ?? "").isEmpty,
              store.get("vaultAutoFilingEnabled").boolValue != false else {
            return (try flat(), nil)
        }

        let signals = NoteFiler.Signals(title: options.title ?? "", participants: options.participants ?? "",
                                        agenda: options.agenda ?? "", notesExcerpt: readNotesExcerpt(notesPath))
        guard let filing = await services.classifyNote(signals, vaultDir, store.get("vaultFilingRules").arrayValue ?? [],
                                                       filingRunLLM()) else {
            return (try flat(), nil)
        }

        let obsidianPath: String?
        do {
            obsidianPath = try exportNotesToVault(notesPath, options.export(subdirectory: filing.destinationRel))
        } catch {
            self.error("Vault auto-filing failed, falling back to flat export: \(error.localizedDescription)")
            return (try flat(), nil)
        }
        log("Vault filing: \(filing.method) → \(filing.destinationRel) (\(filing.reason))")

        if filing.method == "inbox", let exported = obsidianPath {
            // The note is already safe in Inbox/; a prompt failure must not
            // fall through and produce a SECOND flat-root copy.
            showFilingPrompt(FilingEscalation(
                exportedPath: exported, candidates: filing.candidates, manifestPath: options.manifestPath,
                noteTitle: options.title ?? exported.lastPathComponent.deletingPathExtension))
        }
        return (obsidianPath, filing)
    }

    // MARK: Filing prompt

    /// "Where should this note go?" after an ambiguous note was filed to
    /// Inbox/. A newer escalation replaces an open prompt — the earlier note is
    /// already safe in Inbox, so nothing is lost by re-targeting the window.
    func showFilingPrompt(_ escalation: FilingEscalation) {
        pendingFilingEscalation = escalation
        closeFilingPrompt(keepPending: true)
        ui.showFilingPrompt(noteTitle: escalation.noteTitle,
                            candidates: escalation.candidates.prefix(3).map {
                                FilingCandidate(id: $0.id, rel: $0.rel, label: FilingCandidate.label(for: $0.rel))
                            })
        // Auto-hide: dismissing changes nothing — the note stays in Inbox/.
        filingPromptTimer = scheduler.after(ms: Self.filingPromptAutoHideMs) { [weak self] in
            self?.filingPromptTimer = nil
            self?.closeFilingPrompt()
        }
    }

    func closeFilingPrompt(keepPending: Bool = false) {
        filingPromptTimer?.cancel()
        filingPromptTimer = nil
        ui.closeFilingPrompt()
        if !keepPending { pendingFilingEscalation = nil }
    }

    /// `filing:choose` — move the Inbox note to the picked folder.
    @discardableResult
    public func filingChoose(_ destinationId: String) -> (success: Bool, newPath: String?, error: String?) {
        guard let escalation = pendingFilingEscalation else {
            closeFilingPrompt()
            return (false, nil, "no pending escalation")
        }
        // "Leave in Inbox" — the note is already there.
        if destinationId == "inbox" {
            closeFilingPrompt()
            return (true, nil, nil)
        }
        guard let candidate = escalation.candidates.first(where: { $0.id == destinationId }) else {
            return (false, nil, "unknown destination: \(destinationId)")
        }
        do {
            // `dir` is absolute for auto-discovered destinations; the join is the
            // fallback for rule-derived ones. A missing vault here means it was
            // cleared mid-prompt.
            let vaultDir = getVaultDirectory()
            guard let targetDir = (candidate.dir?.isEmpty == false ? candidate.dir : vaultDir.map { join($0, candidate.rel) })
            else { return (false, nil, "No vault directory is configured") }
            try FileManager.default.createDirectory(atPath: targetDir, withIntermediateDirectories: true)

            // The category code is a function of the FOLDER (invariant #25), so
            // a note that moves folders is re-stamped too.
            let restamped = NoteNaming.restampCategoryForDestination(escalation.exportedPath.lastPathComponent,
                                                                     subdirectory: candidate.rel)
            let filename = resolveCollision(dir: targetDir, filename: restamped)
            let newPath = join(targetDir, filename)
            try Self.moveFile(escalation.exportedPath, to: newPath)

            // Best-effort manifest update so a reprocess overwrites the moved note.
            if let mp = escalation.manifestPath, var m = JSONFile.read(mp), m.objectValue != nil {
                if m["processing"].objectValue == nil { m["processing"] = [:] }
                m["processing"]["obsidianExport"] = .string(newPath)
                var filing = m["processing"]["vaultFiling"].objectValue ?? [:]
                filing["method"] = "manual"
                filing["destination"] = .string(candidate.rel)
                filing["decidedAt"] = .string(JSDate.isoString(Date()))
                m["processing"]["vaultFiling"] = .object(filing)
                if !JSONFile.write(m, to: mp) { error("filing:choose — manifest update failed (note moved fine)") }
            }
            log("Vault filing: manual → \(candidate.rel) (\(newPath.lastPathComponent))")
            closeFilingPrompt()
            return (true, newPath, nil)
        } catch {
            // The note stays safely in Inbox/; keep the prompt open for another pick.
            self.error("IPC filing:choose failed: \(error.localizedDescription)")
            return (false, nil, error.localizedDescription)
        }
    }

    /// rename, falling back to copy + unlink across volumes (EXDEV).
    static func moveFile(_ from: String, to: String) throws {
        if rename(from, to) == 0 { return }
        let code = errno
        guard code == EXDEV else { throw CXNotesError(String(cString: strerror(code)), code: "E\(code)") }
        try FileManager.default.copyItem(atPath: from, toPath: to)
        try FileManager.default.removeItem(atPath: from)
    }

    // MARK: Opening notes

    static let markdownExtensions: Set<String> = [".md", ".markdown", ".mdown", ".mkd"]

    /// Is this file inside the configured vault (which may be nil, #17)?
    public func isInsideVault(_ filePath: String) -> Bool {
        VaultLocator.isInsideVault(getVaultDirectory(), filePath)
    }

    /// Open a file the way it deserves: markdown in the vault → Obsidian by
    /// `obsidian://open` (works whichever app owns `.md`); markdown outside it
    /// → a plain editor (Obsidian, handed a loose note, offers to make a vault
    /// in the recordings folder); anything else → the system default.
    @discardableResult
    public func openArtefact(_ filePath: String?) async -> (success: Bool, via: String?, error: String?) {
        guard let filePath, !filePath.isEmpty else { return (false, nil, "No path given") }
        let ext = filePath.pathExtensionWithDot.lowercased()
        if !Self.markdownExtensions.contains(ext) {
            if let err = ui.openPath(filePath) { return (false, nil, err) }
            return (true, "system", nil)
        }
        if isInsideVault(filePath) {
            let encoded = filePath.addingPercentEncoding(withAllowedCharacters: Self.uriComponentAllowed) ?? filePath
            if ui.openURL("obsidian://open?path=\(encoded)") { return (true, "obsidian", nil) }
            warn("Obsidian URI failed, falling back to the system handler")
            if let err = ui.openPath(filePath) { return (false, nil, err) }
            return (true, "system", nil)
        }
        return await openInPlainEditor(filePath)
    }

    /// `encodeURIComponent`'s unreserved set.
    static let uriComponentAllowed: CharacterSet = {
        var s = CharacterSet.alphanumerics
        s.insert(charactersIn: "-_.!~*'()")
        return s
    }()

    /// Open a loose markdown file in the configured plain editor, falling back
    /// to the system default so this can never be a dead end.
    func openInPlainEditor(_ filePath: String) async -> (success: Bool, via: String?, error: String?) {
        let editor = (store.string("plainTextEditor")?.isEmpty == false) ? store.string("plainTextEditor")! : "TextEdit"
        if await ui.openWithApplication(editor, path: filePath) { return (true, "editor:\(editor)", nil) }
        warn("\"\(editor)\" could not open \(filePath) — using the system handler")
        if let err = ui.openPath(filePath) { return (false, nil, err) }
        return (true, "system", nil)
    }
}
