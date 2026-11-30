import XCTest
import CXNotesKit
@testable import CXNotesFiling

/// The invented vault profile + rules from `services/vaultProfile.fixture.js`:
/// a consultant with four clients (ACM, QRS, IBX, NXT), two ventures and a
/// music area. Nothing here is a real person or client.
enum Fixture {
    static let profile = VaultProfile.normalise([
        "selfNames": ["chris", "christopher", "cxuser", "chrisx", "chris x"],
        "filingStopwords": ["chris"],
        "discoveryGroups": [
            ["parent": "Projects/CXVentures/Clients", "subdirs": ["Meetings", "Calls"]],
            ["parent": "Projects/CXVentures/Ventures", "subdirs": ["Calls", "Meetings"]],
        ],
    ])

    static let rules: [JSONValue] = [
        ["id": "qrs", "destination": "Projects/CXVentures/Clients/QRS/Meetings", "keywords": ["qrs", "quantum robotics", "lsa"], "people": []],
        ["id": "acm", "destination": "Projects/CXVentures/Clients/ACM/Meetings", "keywords": ["acm", "acme consulting", "partner network"], "people": ["dominic"]],
        ["id": "ibx", "destination": "Projects/CXVentures/Clients/IBX/Meetings", "keywords": ["ibx", "ibexco strategy", "ibx06"], "people": []],
        ["id": "nxt", "destination": "Projects/CXVentures/Clients/NXT/Meetings", "keywords": ["nxt", "northbay", "synergy", "training academy"], "people": ["tony"]],
        ["id": "artist-advisory", "destination": "Projects/CXVentures/Ventures/Artist Advisory/Calls", "keywords": ["artist advisory", "artisttracker", "aa"], "people": []],
        ["id": "buildersbuddy", "destination": "Projects/CXVentures/Ventures/BuildersBuddy/Calls", "keywords": ["buildersbuddy", "builders buddy", "bb"], "people": []],
        ["id": "cxv-internal", "destination": "Meetings", "keywords": ["cx ventures", "cxventures", "cxv"], "people": []],
        ["id": "music-production", "destination": "Areas/Music/Production Calls", "keywords": ["production call", "muzik", "mixdown", "mastering", "studio session"], "people": []],
    ]

    static func tempDir(_ prefix: String) -> String {
        let d = join(NSTemporaryDirectory(), "\(prefix)\(UUID().uuidString)")
        FS.mkdirp(d)
        return d
    }

    /// A throwaway vault mirroring the fixture layout.
    static func makeVault() -> String {
        let v = tempDir("n4c-vault-")
        for d in ["Inbox", "Meetings", "Projects/CXVentures/Clients/QRS/Meetings", "Projects/CXVentures/Clients/ACM/Meetings",
                  "Projects/CXVentures/Clients/IBX/Meetings", "Projects/CXVentures/Clients/NXT/Meetings",
                  "Projects/CXVentures/Ventures/Artist Advisory/Calls", "Projects/CXVentures/Ventures/BuildersBuddy/Calls",
                  "Areas/Music/Production Calls"] {
            FS.mkdirp(join(v, d))
        }
        return v
    }
}

final class NoteFilerTests: XCTestCase {
    let profile = Fixture.profile

    func destinations(_ vault: String, _ overrides: [JSONValue] = []) -> [NoteFiler.Destination] {
        NoteFiler.discoverDestinations(vaultDir: vault, rules: NoteFiler.mergeFilingRules(Fixture.rules, overrides),
                                       profile: profile)
    }

    /// As a configured install would run: the fixture rules stand in for the stored ones.
    func classify(_ s: NoteFiler.Signals, vault: String?, rules: [JSONValue] = [], runLLM: NoteFiler.RunLLM? = nil,
                  timeout: TimeInterval = 90) async -> NoteFiler.Decision? {
        let merged: [JSONValue] = NoteFiler.mergeFilingRules(Fixture.rules, rules).map {
            ["id": .string($0.id), "destination": .string($0.destination), "keywords": .array($0.keywords.map(JSONValue.string)),
             "people": .array($0.people.map(JSONValue.string))]
        }
        return await NoteFiler.classifyNote(s, vaultDir: vault, rules: merged, runLLM: runLLM, timeout: timeout, profile: profile)
    }

    // mergeFilingRules

    func testMergeOverridesWinNewAppendMalformedDropped() {
        let merged = NoteFiler.mergeFilingRules(Fixture.rules, [
            ["id": "nxt", "destination": "Somewhere/Else", "keywords": ["nxt"], "people": []],
            ["id": "newco", "destination": "Projects/NewCo", "keywords": ["newco"]],
            ["id": "", "destination": "Bad"], ["destination": "No id"], "not-an-object", ["id": "no-dest"],
        ])
        XCTAssertEqual(merged.first { $0.id == "nxt" }?.destination, "Somewhere/Else")
        XCTAssertNotNil(merged.first { $0.id == "newco" })
        XCTAssertEqual(merged.count, Fixture.rules.count + 1)
        XCTAssertEqual(merged.firstIndex { $0.id == "nxt" }, 3, "an override keeps the default's position (Map.set)")
    }

    func testMergeLowercasesAndDropsNonStrings() {
        let merged = NoteFiler.mergeFilingRules([], [["id": "a", "destination": "A", "keywords": ["Foo ", 42, "  Bar"], "people": ["Tony", nil]]])
        XCTAssertEqual(merged[0].keywords, ["foo", "bar"])
        XCTAssertEqual(merged[0].people, ["tony"])
    }

    // discoverDestinations

    func testDiscoverRulesPlusAutoDedupedByRel() {
        let v = Fixture.makeVault()
        FS.mkdirp(join(v, "Projects/CXVentures/Clients/NewCo/Meetings"))
        let dests = destinations(v)
        let rels = dests.map(\.rel)
        XCTAssertTrue(rels.contains("Projects/CXVentures/Clients/NXT/Meetings"))
        XCTAssertTrue(rels.contains("Projects/CXVentures/Clients/NewCo/Meetings"), "new client auto-discovered")
        XCTAssertEqual(rels.filter { $0 == "Projects/CXVentures/Clients/NXT/Meetings" }.count, 1)
        let newco = dests.first { $0.rel.contains("NewCo") }!
        XCTAssertEqual(newco.source, "auto")
        XCTAssertEqual(newco.keywords, ["newco"])
        XCTAssertEqual(newco.id, "auto-newco")
    }

    func testDiscoverNeverThrowsOnMissingVault() {
        let dests = destinations("/nonexistent/vault/path")
        XCTAssertGreaterThanOrEqual(dests.count, Fixture.rules.count - 1, "rule destinations still listed")
    }

    func testDiscoveryFoldersComeFromTheProfileNoneByDefault() {
        let v = Fixture.makeVault()
        let auto = { (d: [NoteFiler.Destination]) in d.filter { $0.source == "auto" }.map(\.rel) }
        XCTAssertEqual(auto(NoteFiler.discoverDestinations(vaultDir: v, rules: [], groups: [], profile: profile)), [])
        XCTAssertEqual(auto(NoteFiler.discoverDestinations(vaultDir: v, rules: [], profile: VaultProfile())), [])
        XCTAssertTrue(auto(NoteFiler.discoverDestinations(vaultDir: v, rules: [], profile: profile))
            .contains("Projects/CXVentures/Clients/NXT/Meetings"))
    }

    // buildNameIndex + scoring

    func testNameIndexTokensAndMissingDir() {
        let v = Fixture.makeVault()
        FS.writeText("x", to: join(v, "Projects/CXVentures/Clients/NXT/Meetings/05.15.26 tony northbay catchup.md"))
        let dests = destinations(v)
        let index = NoteFiler.buildNameIndex(dests, profile: profile)
        XCTAssertTrue(index["nxt"]!.contains("tony"))
        XCTAssertTrue(index["nxt"]!.contains("catchup"))
        XCTAssertFalse(index["nxt"]!.contains("26"), "date fragments dropped")
        let missing = NoteFiler.buildNameIndex([.init(id: "gone", rel: "x", dir: join(v, "not/here"), keywords: [], people: [], source: "rule")])
        XCTAssertEqual(missing["gone"]?.count, 0)
    }

    func testScoreWeights() {
        let v = Fixture.makeVault()
        let scored = NoteFiler.scoreDestinations(.init(title: "NXT Northbay Sync", participants: "Chris, Tony, Sean"),
                                                 destinations(v), [:], profile: profile)
        // nxt +3 (title) + northbay +3 (title) + tony +2 (person) = 8
        XCTAssertEqual(scored.first { $0.id == "nxt" }?.score, 8)
        XCTAssertEqual(scored[0].id, "nxt")
    }

    func testShortAliasesMatchWholeTokenOnly() {
        let v = Fixture.makeVault()
        let scored = NoteFiler.scoreDestinations(.init(title: "AAA Insurance hubbub review"), destinations(v), [:], profile: profile)
        XCTAssertEqual(scored.first { $0.id == "artist-advisory" }?.score, 0)
        XCTAssertEqual(scored.first { $0.id == "buildersbuddy" }?.score, 0)
    }

    func testAttendeeOverlapCappedAndNeverRoutesAlone() {
        let v = Fixture.makeVault()
        let scored = NoteFiler.scoreDestinations(.init(title: "Untitled catch-up", participants: "Sean, Evan Lewis"),
                                                 destinations(v), ["nxt": ["sean", "evan", "lewis"]], profile: profile)
        XCTAssertEqual(scored.first { $0.id == "nxt" }?.score, 2, "three overlapping names capped at +2")
        XCTAssertNil(NoteFiler.decideDeterministic(scored), "overlap alone cannot route deterministically")
    }

    func testDecideDeterministicThresholds() {
        func s(_ score: Double, _ id: String = "x") -> NoteFiler.Scored {
            .init(destination: .init(id: id, rel: id, dir: id, keywords: [], people: [], source: "rule"), score: score, matched: [])
        }
        XCTAssertNil(NoteFiler.decideDeterministic([]))
        XCTAssertNil(NoteFiler.decideDeterministic([s(3.5)]), "below threshold")
        XCTAssertNil(NoteFiler.decideDeterministic([s(5), s(4)]), "margin too small")
        XCTAssertEqual(NoteFiler.decideDeterministic([s(6, "nxt"), s(2)])?.id, "nxt")
        XCTAssertEqual(NoteFiler.decideDeterministic([s(6, "nxt")])?.id, "nxt", "single candidate margin vs 0")
    }

    // prompt + parse

    func testPromptListsCandidatesAndDemandsJSON() {
        func s(_ id: String, _ rel: String) -> NoteFiler.Scored {
            .init(destination: .init(id: id, rel: rel, dir: rel, keywords: [], people: [], source: "rule"), score: 0, matched: [])
        }
        let prompt = NoteFiler.buildFilingPrompt(
            .init(title: "Weekly sync", participants: "Chris, Tony", agenda: "Roadmap", notesExcerpt: "We discussed things."),
            candidates: [s("nxt", "Projects/CXVentures/Clients/NXT/Meetings"), s("qrs", "Projects/CXVentures/Clients/QRS/Meetings")])
        for needle in ["id: nxt", "id: qrs", "\"none\"", "ONLY a single JSON object", "Weekly sync"] {
            XCTAssertTrue(prompt.contains(needle), needle)
        }
    }

    func testParseStrictContract() {
        let ids = ["nxt", "qrs"]
        XCTAssertEqual(NoteFiler.parseFilingResponse("```json\n{\"destination\": \"nxt\", \"confidence\": 0.9, \"reason\": \"client\"}\n```", candidateIds: ids),
                       .init(destinationId: "nxt", confidence: 0.9, reason: "client"))
        let prose = NoteFiler.parseFilingResponse("Sure! Here you go: {\"destination\": \"none\", \"confidence\": 1.7, \"reason\": \"new\"} hope that helps", candidateIds: ids)
        XCTAssertEqual(prose?.destinationId, "none")
        XCTAssertEqual(prose?.confidence, 1, "clamped to 1")
        XCTAssertNil(NoteFiler.parseFilingResponse("{\"destination\": \"unknown-id\", \"confidence\": 0.9}", candidateIds: ids))
        XCTAssertNil(NoteFiler.parseFilingResponse("{\"destination\": \"nxt\"}", candidateIds: ids), "missing confidence")
        XCTAssertNil(NoteFiler.parseFilingResponse("{\"destination\": \"nxt\", \"confidence\": \"high\"}", candidateIds: ids))
        XCTAssertNil(NoteFiler.parseFilingResponse("no json here at all", candidateIds: ids))
        XCTAssertNil(NoteFiler.parseFilingResponse("", candidateIds: ids))
        XCTAssertNil(NoteFiler.parseFilingResponse(nil, candidateIds: ids))
        XCTAssertNil(NoteFiler.parseFilingResponse("{\"broken\": ", candidateIds: ids))
    }

    func testParseBraceAwareInsideStrings() {
        let r = NoteFiler.parseFilingResponse("{\"destination\": \"nxt\", \"confidence\": 0.8, \"reason\": \"matches {client} folder\"}", candidateIds: ["nxt"])
        XCTAssertEqual(r?.reason, "matches {client} folder")
    }

    // classifyNote — the tier flow

    func testDeterministicPathSkipsTheLLM() async {
        let v = Fixture.makeVault()
        let calls = Counter()
        let r = await classify(.init(title: "NXT Northbay Sync", participants: "Chris, Tony, Sean"), vault: v,
                               runLLM: { _ in calls.bump(); return "{}" })
        XCTAssertEqual(r?.method, .deterministic)
        XCTAssertEqual(r?.destinationRel, "Projects/CXVentures/Clients/NXT/Meetings")
        XCTAssertEqual(r?.destinationDir, join(v, "Projects/CXVentures/Clients/NXT/Meetings"))
        XCTAssertEqual(r?.confidence, 1)
        XCTAssertEqual(calls.value, 0)
        XCTAssertGreaterThanOrEqual(r?.candidates.count ?? 0, 1)
    }

    func testAmbiguousNoteLLMPicksAValidCandidate() async {
        let v = Fixture.makeVault()
        let seen = Box<String>()
        let r = await classify(.init(title: "Catch-up on the audit", participants: "Chris, Tony", agenda: "audit follow-ups"), vault: v,
                               runLLM: { p in seen.set(p); return "{\"destination\": \"nxt\", \"confidence\": 0.85, \"reason\": \"Tony is the NXT counterpart\"}" })
        XCTAssertEqual(r?.method, .llm)
        XCTAssertEqual(r?.destinationRel, "Projects/CXVentures/Clients/NXT/Meetings")
        XCTAssertEqual(r?.confidence, 0.85)
        XCTAssertTrue(seen.get()?.contains("id: nxt") == true, "LLM saw the scored candidates")
    }

    func testLLMSaysNoneConfidently() async {
        let v = Fixture.makeVault()
        let r = await classify(.init(title: "Chat with Tony about nothing in particular", participants: "Chris, Tony"), vault: v,
                               runLLM: { _ in "{\"destination\": \"none\", \"confidence\": 0.9, \"reason\": \"new topic\"}" })
        XCTAssertEqual(r?.method, .catchAll)
        XCTAssertEqual(r?.destinationRel, NoteFiler.catchAllRel)
    }

    func testLLMGarbageWithEvidenceEscalatesToInbox() async {
        let v = Fixture.makeVault()
        let r = await classify(.init(title: "Quick chat", participants: "Chris, Tony"), vault: v, runLLM: { _ in "I am not JSON, sorry!" })
        XCTAssertEqual(r?.method, .inbox)
        XCTAssertEqual(r?.destinationRel, NoteFiler.inboxRel)
        XCTAssertGreaterThanOrEqual(r?.candidates.count ?? 0, 1, "pop-up has candidates to offer")
    }

    func testLowConfidenceWithEvidenceEscalatesToInbox() async {
        let v = Fixture.makeVault()
        let r = await classify(.init(title: "Quick chat", participants: "Chris, Tony"), vault: v,
                               runLLM: { _ in "{\"destination\": \"nxt\", \"confidence\": 0.3, \"reason\": \"maybe\"}" })
        XCTAssertEqual(r?.method, .inbox)
    }

    func testNeverResolvingLLMTimesOut() async {
        let v = Fixture.makeVault()
        let r = await classify(.init(title: "Quick chat", participants: "Chris, Tony"), vault: v,
                               runLLM: { _ in try await Task.sleep(nanoseconds: 60_000_000_000); return "" }, timeout: 0.01)
        XCTAssertEqual(r?.method, .inbox)
    }

    func testThrowingLLMWithNoEvidenceGoesToCatchAll() async {
        struct CLIMissing: Error {}
        let v = Fixture.makeVault()
        let r = await classify(.init(title: "Coffee with Priya from Vertex Labs", participants: "Chris, Priya"), vault: v,
                               runLLM: { _ in throw CLIMissing() })
        XCTAssertEqual(r?.method, .catchAll)
        XCTAssertEqual(r?.destinationRel, NoteFiler.catchAllRel)
    }

    func testNoRunLLMBehavesAsUnavailable() async {
        let v = Fixture.makeVault()
        let a = await classify(.init(title: "Quick chat", participants: "Chris, Tony"), vault: v)
        XCTAssertEqual(a?.method, .inbox)
        let b = await classify(.init(title: "Coffee with Priya", participants: "Chris, Priya"), vault: v)
        XCTAssertEqual(b?.method, .catchAll)
    }

    func testMissingVaultIsNil() async {
        let r = await classify(.init(title: "NXT sync"), vault: "/definitely/not/a/vault")
        XCTAssertNil(r)
    }

    func testStoreOverridesRerouteARule() async {
        let v = Fixture.makeVault()
        FS.mkdirp(join(v, "Custom/NXT Notes"))
        let r = await classify(.init(title: "NXT Northbay Sync", participants: "Chris, Tony"), vault: v,
                               rules: [["id": "nxt", "destination": "Custom/NXT Notes", "keywords": ["nxt", "northbay"], "people": ["tony"]]])
        XCTAssertEqual(r?.method, .deterministic)
        XCTAssertEqual(r?.destinationRel, "Custom/NXT Notes")
    }

    func testResolveCollision() {
        let dir = Fixture.tempDir("n4c-coll-")
        XCTAssertEqual(NoteFiler.resolveCollision(dir: dir, filename: "Note.md"), "Note.md")
        FS.writeText("x", to: join(dir, "Note.md"))
        XCTAssertEqual(NoteFiler.resolveCollision(dir: dir, filename: "Note.md"), "Note 2.md")
        FS.writeText("x", to: join(dir, "Note 2.md"))
        XCTAssertEqual(NoteFiler.resolveCollision(dir: dir, filename: "Note.md"), "Note 3.md")
    }

    func testNoBuiltInRulesUnconfiguredInstallRoutesNothing() async {
        XCTAssertEqual(NoteFiler.defaultFilingRules.count, 0)
        let v = Fixture.makeVault()
        let r = await NoteFiler.classifyNote(.init(title: "NXT Northbay Sync", participants: "Chris, Tony"), vaultDir: v,
                                             runLLM: { _ in "{}" }, profile: VaultProfile())
        XCTAssertEqual(r?.method, .catchAll)
        XCTAssertEqual(r?.destinationRel, NoteFiler.catchAllRel)
    }
}

// MARK: - Small concurrency-safe test helpers

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T?
    func set(_ x: T) { lock.lock(); v = x; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return v }
}

final class ListBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ x: T) { lock.lock(); items.append(x); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}
