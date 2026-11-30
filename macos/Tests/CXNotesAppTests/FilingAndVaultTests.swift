import XCTest
@testable import CXNotesApp
import CXNotesKit
import CXNotesFiling
import CXNotesProcessing

/// getVaultDirectory's states (invariant #17), fileAndExportNotes' "never lose
/// a note" fallback, filing:choose, and openArtefact's routing.
@MainActor
final class FilingAndVaultTests: XCTestCase {
    var h: Harness!
    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.cleanup() }

    var vault: String { join(h.root, "Vault") }

    func makeVault() { FS.mkdirp(join(vault, ".obsidian")) }

    func notes() -> String {
        let p = join(h.root, "notes.md")
        _ = FS.writeText("# Notes\n\nBody", to: p)
        return p
    }

    // MARK: getVaultDirectory

    func testNeverConfiguredAndNothingDetectedPersistsEmptyOnce() {
        XCTAssertFalse(h.store.has("vaultDirectory"))
        XCTAssertNil(h.coordinator.getVaultDirectory())
        XCTAssertEqual(h.store.get("vaultDirectory").stringValue, "", "'' records that detection ran")
        XCTAssertNil(h.coordinator.getVaultDirectory())
        XCTAssertEqual(h.detectCalls, 1, "never re-scanned")
    }

    func testDetectionPrefersTheLegacyPathAndPersistsIt() {
        h.detectResult = vault
        XCTAssertEqual(h.coordinator.getVaultDirectory(), vault)
        XCTAssertEqual(h.store.get("vaultDirectory").stringValue, vault)
    }

    func testClearedOnPurposeIsNeverReDetected() {
        h.store.set("vaultDirectory", "")
        h.detectResult = vault
        XCTAssertNil(h.coordinator.getVaultDirectory())
        XCTAssertEqual(h.detectCalls, 0)
    }

    func testAStoredPathIsNormalised() {
        h.store.set("vaultDirectory", "~/Vault/")
        XCTAssertEqual(h.coordinator.getVaultDirectory(), join(h.root, "Vault"))
    }

    // MARK: fileAndExportNotes

    func testNoVaultIsAPlainNoOpExport() async throws {
        h.store.set("vaultDirectory", "")
        let r = try await h.coordinator.fileAndExportNotes(notes(), FileOptions(title: "Atlas"))
        XCTAssertNil(r.obsidianPath)
        XCTAssertNil(r.filing)
        XCTAssertEqual(h.classifyCalls, 0)
    }

    func testReprocessWithARecordedPathSkipsClassification() async throws {
        makeVault(); h.store.set("vaultDirectory", .string(vault))
        _ = try await h.coordinator.fileAndExportNotes(notes(), FileOptions(title: "Atlas", existingPath: join(vault, "Old.md")))
        XCTAssertEqual(h.classifyCalls, 0)
        XCTAssertEqual(h.exports.last?.existing, join(vault, "Old.md"))
    }

    func testFilingToggleOffSkipsClassification() async throws {
        makeVault(); h.store.set("vaultDirectory", .string(vault))
        h.store.set("vaultAutoFilingEnabled", false)
        _ = try await h.coordinator.fileAndExportNotes(notes(), FileOptions(title: "Atlas"))
        XCTAssertEqual(h.classifyCalls, 0)
        XCTAssertNil(h.exports.last?.sub)
    }

    func testAClassifiedNoteLandsInItsFolder() async throws {
        makeVault(); h.store.set("vaultDirectory", .string(vault))
        h.classifyResult = FilingDecision(destinationRel: "Projects/Atlas/Meetings", method: "deterministic", confidence: 1, reason: "keyword")
        let r = try await h.coordinator.fileAndExportNotes(notes(), FileOptions(title: "Atlas"))
        XCTAssertEqual(h.exports.last?.sub, "Projects/Atlas/Meetings")
        XCTAssertEqual(r.filing?.method, "deterministic")
        XCTAssertTrue(h.ui.filingPrompts.isEmpty)
    }

    func testAFilingFailureFallsBackToTheFlatExport() async throws {
        makeVault(); h.store.set("vaultDirectory", .string(vault))
        h.classifyResult = FilingDecision(destinationRel: "Projects/Atlas", method: "llm", confidence: 0.9, reason: "llm")
        h.exportThrowsForSubdirectory = true
        let r = try await h.coordinator.fileAndExportNotes(notes(), FileOptions(title: "Atlas"))
        XCTAssertNotNil(r.obsidianPath, "notes are never lost to filing")
        XCTAssertNil(r.filing)
        XCTAssertEqual(h.exports.map(\.sub), ["Projects/Atlas", nil])
    }

    func testAnInboxPlacementPopsTheTriagePrompt() async throws {
        makeVault(); h.store.set("vaultDirectory", .string(vault))
        h.classifyResult = FilingDecision(destinationRel: "Inbox", method: "inbox", confidence: 0, reason: "ambiguous", candidates: [
            FilingCandidateInfo(id: "a", rel: "Projects/Atlas/Meetings", dir: nil, score: 3),
            FilingCandidateInfo(id: "b", rel: "Areas/Borealis/Meetings", dir: nil, score: 2),
        ])
        _ = try await h.coordinator.fileAndExportNotes(notes(), FileOptions(title: "Atlas sync"))
        XCTAssertEqual(h.ui.filingPrompts.last?.0, "Atlas sync")
        XCTAssertEqual(h.ui.filingPrompts.last?.1.map(\.label), ["Atlas / Meetings", "Borealis / Meetings"])
        // The prompt auto-hides; the note stays in Inbox.
        h.scheduler.advance(4 * 60 * 1000)
        XCTAssertFalse(h.ui.filingOpen)
        XCTAssertNil(h.coordinator.pendingFilingEscalation)
    }

    // MARK: filing:choose

    func testChooseMovesRestampsAndRecordsTheManualDecision() throws {
        makeVault(); h.store.set("vaultDirectory", .string(vault))
        FS.mkdirp(join(vault, "Inbox"))
        let inboxNote = join(vault, "Inbox", "Atlas 01.01.26.md")
        XCTAssertTrue(FS.writeText("note", to: inboxNote))
        let manifest = join(h.root, "manifest.json")
        JSONFile.write(["processing": ["obsidianExport": .string(inboxNote)]], to: manifest)
        h.coordinator.pendingFilingEscalation = FilingEscalation(
            exportedPath: inboxNote, candidates: [FilingCandidateInfo(id: "a", rel: "Projects/Atlas/Meetings", dir: nil)],
            manifestPath: manifest, noteTitle: "Atlas")

        XCTAssertEqual(h.coordinator.filingChoose("nope").error, "unknown destination: nope")
        let r = h.coordinator.filingChoose("a")
        XCTAssertTrue(r.success)
        let moved = try XCTUnwrap(r.newPath)
        XCTAssertTrue(moved.hasPrefix(join(vault, "Projects/Atlas/Meetings")))
        XCTAssertTrue(FS.exists(moved))
        XCTAssertFalse(FS.exists(inboxNote))
        let m = try XCTUnwrap(JSONFile.read(manifest))
        XCTAssertEqual(m["processing"]["obsidianExport"].stringValue, moved)
        XCTAssertEqual(m["processing"]["vaultFiling"]["method"].stringValue, "manual")
        XCTAssertNil(h.coordinator.pendingFilingEscalation)
    }

    func testChooseResolvesACollisionInsteadOfOverwriting() throws {
        makeVault(); h.store.set("vaultDirectory", .string(vault))
        let dest = join(vault, "Projects/Atlas")
        FS.mkdirp(dest); FS.mkdirp(join(vault, "Inbox"))
        let inboxNote = join(vault, "Inbox", "Atlas 01.01.26.md")
        _ = FS.writeText("new", to: inboxNote)
        h.coordinator.pendingFilingEscalation = FilingEscalation(
            exportedPath: inboxNote, candidates: [FilingCandidateInfo(id: "a", rel: "Projects/Atlas", dir: dest)],
            manifestPath: nil, noteTitle: "Atlas")
        let restamped = NoteNaming.restampCategoryForDestination("Atlas 01.01.26.md", subdirectory: "Projects/Atlas")
        _ = FS.writeText("existing", to: join(dest, restamped))
        let r = h.coordinator.filingChoose("a")
        XCTAssertTrue(r.success)
        XCTAssertNotEqual(r.newPath, join(dest, restamped))
        XCTAssertEqual(FS.readText(join(dest, restamped)), "existing")
    }

    func testLeaveInInboxJustCloses() {
        h.coordinator.pendingFilingEscalation = FilingEscalation(exportedPath: "/x.md", candidates: [], manifestPath: nil, noteTitle: "x")
        h.ui.filingOpen = true
        XCTAssertTrue(h.coordinator.filingChoose("inbox").success)
        XCTAssertFalse(h.ui.filingOpen)
        XCTAssertEqual(h.coordinator.filingChoose("a").error, "no pending escalation")
    }

    // MARK: openArtefact

    func testMarkdownInsideTheVaultOpensInObsidian() async {
        makeVault(); h.store.set("vaultDirectory", .string(vault))
        let note = join(vault, "A note.md")
        _ = FS.writeText("x", to: note)
        let r = await h.coordinator.openArtefact(note)
        XCTAssertEqual(r.via, "obsidian")
        XCTAssertEqual(h.ui.openedURLs.last, "obsidian://open?path=" + note.addingPercentEncoding(withAllowedCharacters: Coordinator.uriComponentAllowed)!)
    }

    func testLooseMarkdownGoesToThePlainEditorAndFallsBack() async {
        h.store.set("vaultDirectory", "")
        let loose = notes()
        var r = await h.coordinator.openArtefact(loose)
        XCTAssertEqual(r.via, "editor:TextEdit")
        h.ui.editorSucceeds = false
        r = await h.coordinator.openArtefact(loose)
        XCTAssertEqual(r.via, "system")
    }

    func testAudioUsesTheSystemDefault() async {
        let r = await h.coordinator.openArtefact(join(h.root, "a.wav"))
        XCTAssertEqual(r.via, "system")
        XCTAssertEqual(h.ui.openedPaths.last, join(h.root, "a.wav"))
        let none = await h.coordinator.openArtefact(nil)
        XCTAssertEqual(none.error, "No path given")
    }
}
