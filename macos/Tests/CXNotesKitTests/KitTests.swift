import XCTest
@testable import CXNotesKit

final class SettingsStoreTests: XCTestCase {
    var dir: String!
    override func setUp() {
        dir = NSTemporaryDirectory() + "cxnotes-kit-\(UUID().uuidString)"
        FS.mkdirp(dir)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    func testReadsElectronStoreConfigAndKeepsUnknownKeys() throws {
        let path = join(dir, "config.json")
        // electron-store writes tab-indented JSON with an __internal__ block.
        FS.writeText("{\n\t\"recordingMode\": \"single\",\n\t\"vaultProfile\": {\"selfNames\": [\"Alex\"]},\n\t\"__internal__\": {\"migrations\": {\"version\": \"1.0.0\"}}\n}", to: path)
        let store = SettingsStore(path: path)
        XCTAssertEqual(store.string("recordingMode"), "single")
        XCTAssertEqual(store.string("systemLabel"), "Remote", "defaults fill unset keys (invariant #6)")
        XCTAssertTrue(store.has("recordingMode"))
        XCTAssertFalse(store.has("systemLabel"), "has() reports stored keys only")
        XCTAssertFalse(store.has("vaultDirectory"))
        XCTAssertTrue(store.get("vaultDirectory").isNull, "vaultDirectory has no default (invariant #17)")
        store.set("micLabel", "Host")
        let reread = JSONFile.read(path)!
        XCTAssertEqual(reread["micLabel"].stringValue, "Host")
        XCTAssertEqual(reread["__internal__"]["migrations"]["version"].stringValue, "1.0.0")
        XCTAssertEqual(VaultProfile.normalise(reread["vaultProfile"]).selfNames, ["alex"])
    }

    func testIntegersStayIntegers() {
        let path = join(dir, "config.json")
        let store = SettingsStore(path: path)
        store.set("retentionDays", 14)
        XCTAssertTrue(FS.readText(path)!.contains("\"retentionDays\" : 14"))
    }

    func testDefaultsMatchMainJs() {
        let d = SettingsStore.defaults(paths: AppPaths(home: "/Users/x"))
        XCTAssertEqual(d["recordingMode"], "dual")
        XCTAssertEqual(d["micLabel"], "Me")
        XCTAssertEqual(d["llmProvider"], "auto")
        XCTAssertEqual(d["outputDirectory"], "/Users/x/Documents/CXNotesRecordings")
        XCTAssertNil(d["vaultDirectory"])
        XCTAssertEqual(d["callCaptureEnabled"], false)
    }
}

final class BinaryResolverTests: XCTestCase {
    func testFindsHomebrewUnderTheGuiPath() {
        let r = BinaryResolver(environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"], home: "/Users/x",
                               isExecutable: { $0 == "/opt/homebrew/bin/sox" }, listDirectory: { _ in [] })
        XCTAssertEqual(r.resolve("sox"), "/opt/homebrew/bin/sox")
    }

    func testPathWinsAndNvmNewestFirst() {
        let r = BinaryResolver(environment: ["PATH": "/custom"], home: "/h",
                               isExecutable: { $0 == "/custom/claude" || $0.hasPrefix("/h/.nvm") },
                               listDirectory: { $0 == "/h/.nvm/versions/node" ? ["v20.9.0", "v24.11.1", "junk"] : [] })
        XCTAssertEqual(r.resolve("claude"), "/custom/claude")
        let dirs = r.searchDirs()
        XCTAssertLessThan(dirs.firstIndex(of: "/h/.nvm/versions/node/v24.11.1/bin")!,
                          dirs.firstIndex(of: "/h/.nvm/versions/node/v20.9.0/bin")!)
        XCTAssertFalse(dirs.contains { $0.contains("junk") })
    }

    func testAbsolutePathMustExist() {
        let r = BinaryResolver(isExecutable: { _ in false })
        XCTAssertNil(r.resolve("/nope/sox"))
    }
}

final class ProcessRegistryTests: XCTestCase {
    /// The real-process test invariant #21 demands: a child that ignores
    /// SIGTERM must still be SIGKILLed after the grace period.
    func testEscalatesToSigkillForAChildThatIgnoresSigterm() async throws {
        let registry = ProcessRegistry(graceMs: 300)
        let child = ManagedProcess(executable: "/bin/sh", arguments: ["-c", "trap '' TERM; sleep 30"])
        try child.launch(registry: registry)
        try await Task.sleep(nanoseconds: 200_000_000)
        let result = await registry.shutdown()
        XCTAssertEqual(result.termed, 1)
        XCTAssertEqual(result.killed, 1)
        let gone = await child.waitForExit(timeout: 2)
        XCTAssertTrue(gone)
        XCTAssertEqual(registry.count, 0)
    }

    func testRunCapturesOutputAndTimesOut() async throws {
        let ok = try await ProcessRunner.run("/bin/sh", ["-c", "echo hi; echo err >&2"])
        XCTAssertEqual(ok.stdout, "hi\n")
        XCTAssertEqual(ok.stderr, "err\n")
        XCTAssertTrue(ok.succeeded)
        let slow = try await ProcessRunner.run("/bin/sleep", ["10"], timeout: 0.3)
        XCTAssertTrue(slow.timedOut)
    }
}

final class VaultTests: XCTestCase {
    func testIsInsideVaultRespectsSegmentBoundary() {
        XCTAssertTrue(VaultLocator.isInsideVault("/v/CX", "/v/CX/a.md"))
        XCTAssertFalse(VaultLocator.isInsideVault("/v/CX", "/v/CX-archive/a.md"))
    }

    func testProfileAcceptsBothShapesAndDropsJunk() {
        let raw: JSONValue = [
            "categoryByDestination": [["Clients/A/", "ACM"], ["folder": "Work", "code": "WRK"], "junk", ["", "X"]],
            "categoryByContent": [["code": "PRD", "keywords": ["Roadmap", " "]]],
            "discoveryGroups": [["parent": "/Clients/", "subdirs": ["Meetings"]]],
            "selfNames": ["Alex ", ""],
        ]
        let p = VaultProfile.normalise(raw)
        XCTAssertEqual(p.categoryByDestination.map(\.folder), ["Clients/A", "Work"])
        XCTAssertEqual(p.categoryByContent.first?.keywords, ["roadmap"])
        XCTAssertEqual(p.discoveryGroups, [.init(parent: "Clients", subdirs: ["Meetings"])])
        XCTAssertTrue(p.selfNameSet.contains("alex") && p.selfNameSet.contains("me"))
        XCTAssertEqual(VaultProfile.normalise(.null), VaultProfile())
    }
}

final class LLMProviderTests: XCTestCase {
    func testAutoKeepsTheOldOrder() {
        XCTAssertEqual(LLMProviders.resolveOrder(preference: "auto", available: ["codex": true, "claude": true, "ollama": true]),
                       ["codex", "claude", "ollama"])
        XCTAssertEqual(Set(LLMProviders.autoOrder), Set(LLMProviders.ids), "every provider is reachable from auto")
    }

    func testNamedFirstAndStrict() {
        let all = ["codex": true, "claude": true, "ollama": true]
        XCTAssertEqual(LLMProviders.resolveOrder(preference: "ollama", available: all), ["ollama", "codex", "claude"])
        XCTAssertEqual(LLMProviders.resolveOrder(preference: "ollama", available: ["codex": true], strict: true), [])
        XCTAssertEqual(LLMProviders.normalisePreference("Bogus"), "auto")
    }

    func testClaudeModelsResolveToTheirTier() {
        XCTAssertEqual(LLMProviders.resolveModel("claude"), "opus")
        for (saved, expected) in [
            ("claude-opus-5", "opus"), ("claude-opus-5-5", "opus"), ("sonnet", "sonnet"),
            ("claude-haiku-4-5-20251001", "haiku"), // model-pin-ok: migration input
            ("claude-sonnet-4-20250514", "sonnet"), // model-pin-ok: migration input
            ("claude-opus-5-6", "claude-opus-5-6"), ("claude-opus-5-10", "claude-opus-5-10"),
            ("claude-fable-5-2", "claude-fable-5-2"), ("my-custom-model", "my-custom-model"),
        ] {
            XCTAssertEqual(LLMProviders.resolveModel("claude", overrides: ["claude": saved]), expected)
        }
        XCTAssertEqual(LLMProviders.resolveModel("codex", overrides: ["claude": "sonnet"]), "gpt-6.2-sol")
        for (saved, current) in [("gpt-5.5", "gpt-6.2-sol"), ("gpt-5.4-mini", "gpt-6-luna"), // model-pin-ok: migration input
                                 ("gpt-5.6-terra", "gpt-6.1-terra"), ("gpt-6.1-sol", "gpt-6.1-sol")] { // model-pin-ok: migration input
            XCTAssertEqual(LLMProviders.resolveModel("codex", overrides: ["codex": saved]), current)
        }
    }
}

final class MarkersTests: XCTestCase {
    func testOffsetsAndEmptyBlock() {
        XCTAssertEqual(Markers.formatOffset(65_000), "01:05")
        XCTAssertEqual(Markers.formatOffset(3_725_000), "1:02:05")
        XCTAssertEqual(Markers.renderBlock([]), "")
        let m = Markers.create("  key   point ", startTime: 1000, now: 61_000)
        XCTAssertEqual(m.offset, "01:00")
        XCTAssertEqual(m.label, "key point")
    }

    func testRoundTripsThroughDisk() {
        let dir = NSTemporaryDirectory() + "cxnotes-markers-\(UUID().uuidString)"
        FS.mkdirp(dir)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let ms = [Markers.create("b", startTime: 0, now: 5000), Markers.create("a", startTime: 0, now: 1000)]
        XCTAssertTrue(Markers.write(dir, ms))
        XCTAssertEqual(Markers.read(dir).map(\.label), ["a", "b"])
    }
}

final class WAVTests: XCTestCase {
    func testWriterProducesAValidHeaderAndPeak() throws {
        let path = NSTemporaryDirectory() + "cxnotes-\(UUID().uuidString).wav"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let w = try WAVWriter(path: path, format: WAVFormat(sampleRate: 16000, channels: 1, bitsPerSample: 16))
        let samples: [Float] = [0, 0.5, -0.25, 1.0]
        try samples.withUnsafeBufferPointer { try w.appendFloat($0) }
        try w.finish()
        let header = try XCTUnwrap(WAVHeader.read(path: path))
        XCTAssertEqual(header.format.sampleRate, 16000)
        XCTAssertEqual(header.declaredDataBytes, 8)
        let data = try Data(contentsOf: URL(fileURLWithPath: path)).dropFirst(header.dataOffset)
        XCTAssertEqual(PCM.peak(Data(data), bitsPerSample: 16), 32767)
    }
}

final class StdinTests: XCTestCase {
    /// A child that exits without reading its stdin must not crash us (EPIPE).
    func testChildThatIgnoresStdinDoesNotCrash() async throws {
        let big = Data(repeating: 0x41, count: 1_000_000)
        let r = try await ProcessRunner.run("/usr/bin/true", [], input: big, timeout: 5)
        XCTAssertEqual(r.exitCode, 0)
        let echoed = try await ProcessRunner.run("/bin/cat", [], input: Data("hello".utf8), timeout: 5)
        XCTAssertEqual(echoed.stdout, "hello")
    }
}

final class AtomicFileModeTests: XCTestCase {
    /// Fourth review, item 7: an atomic rewrite keeps a private file private.
    func testARewriteKeepsAnExistingFilesMode() throws {
        let dir = NSTemporaryDirectory() + "cxnotes-mode-\(UUID().uuidString)"
        FS.mkdirp(dir)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = join(dir, "notes.md")
        FS.writeText("old", to: path)
        chmod(path, 0o600)
        XCTAssertTrue(AtomicFile.write(Data("new".utf8), to: path))
        XCTAssertEqual(FS.readText(path), "new")
        let mode = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o600, "a private note must not become world-readable on rewrite")
    }

    func testANewFileGetsTheDefaultOrTheExplicitMode() throws {
        let dir = NSTemporaryDirectory() + "cxnotes-mode-\(UUID().uuidString)"
        FS.mkdirp(dir)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let a = join(dir, "a"), b = join(dir, "b")
        XCTAssertTrue(AtomicFile.write(Data("x".utf8), to: a))
        XCTAssertTrue(AtomicFile.write(Data("x".utf8), to: b, mode: 0o600))
        let perm = { (p: String) in (try? FileManager.default.attributesOfItem(atPath: p)[.posixPermissions] as? NSNumber)?.intValue }
        XCTAssertEqual(perm(a), 0o644)
        XCTAssertEqual(perm(b), 0o600)
    }
}
