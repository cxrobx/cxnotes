import XCTest
import CXNotesKit
@testable import CXNotesFiling

final class SettingsSchemaTests: XCTestCase {
    let ids = ["codex", "claude", "ollama"]
    func coerce(_ patch: [String: JSONValue?]) -> SettingsSchema.Result { SettingsSchema.coerceSettings(patch, providerIds: ids) }

    func testGoverningRule() {
        let u = coerce(["somethingElse": 1])
        XCTAssertEqual(u.accepted, [:]); XCTAssertEqual(u.unknown, ["somethingElse"]); XCTAssertEqual(u.rejected, [])
        XCTAssertEqual(coerce(["retentionDays": JSONValue?.none, "autoProcess": true]).accepted, ["autoProcess": true], "a hole is skipped")
        let bad = coerce(["calendarSource": "carrier-pigeon"])
        XCTAssertEqual(bad.accepted, [:]); XCTAssertEqual(bad.rejected, ["calendarSource"])
        let mixed = coerce(["autoProcess": true, "calendarLeadTimeMinutes": 999, "micLabel": "Me"])
        XCTAssertEqual(mixed.accepted, ["autoProcess": true, "micLabel": "Me"])
        XCTAssertEqual(mixed.rejected, ["calendarLeadTimeMinutes"])
    }

    func testBooleansOnly() {
        for key in ["calendarAutoTemplateEnabled", "silenceAutoStopEnabled", "vaultAutoFilingEnabled", "llmProviderStrict",
                    "launchAtStartup", "slideCaptureEnabled", "callCaptureEnabled"] {
            XCTAssertEqual(coerce([key: true]).accepted, [key: true], key)
            XCTAssertEqual(coerce([key: false]).accepted, [key: false], key)
            XCTAssertEqual(coerce([key: "true"]).rejected, [key], key)
            XCTAssertEqual(coerce([key: 1]).rejected, [key], key)
        }
    }

    func testNumericRanges() {
        for good: JSONValue in [0, 5, 15, "10"] {
            XCTAssertEqual(coerce(["calendarLeadTimeMinutes": good]).accepted["calendarLeadTimeMinutes"], .number(jsNumber(good)))
        }
        for bad: JSONValue in [-1, 16, "soon", .number(.nan), .number(.infinity)] {
            XCTAssertEqual(coerce(["calendarLeadTimeMinutes": bad]).rejected, ["calendarLeadTimeMinutes"], "\(bad)")
        }
        XCTAssertEqual(coerce(["cxmailCalendarMinConfidence": 0.7]).accepted["cxmailCalendarMinConfidence"], 0.7)
        XCTAssertEqual(coerce(["cxmailCalendarMinConfidence": 0]).accepted["cxmailCalendarMinConfidence"], 0)
        XCTAssertEqual(coerce(["cxmailCalendarMinConfidence": 1]).accepted["cxmailCalendarMinConfidence"], 1)
        XCTAssertEqual(coerce(["cxmailCalendarMinConfidence": 1.5]).rejected, ["cxmailCalendarMinConfidence"])
    }

    func testSilenceMinutesClampRoundAndDefault() {
        XCTAssertEqual([0, 1, 30, 60, 999, -5].map { SettingsSchema.clampSilenceMinutes(.number($0)) }, [1, 1, 30, 60, 60, 1])
        XCTAssertEqual(SettingsSchema.clampSilenceMinutes(4.6), 5)
        XCTAssertEqual(SettingsSchema.clampSilenceMinutes("7.2"), 7)
        XCTAssertEqual(SettingsSchema.clampSilenceMinutes("nonsense"), SettingsSchema.silenceDefaultMinutes)
        XCTAssertEqual(SettingsSchema.clampSilenceMinutes(nil), SettingsSchema.silenceDefaultMinutes)
        let r = coerce(["silenceAutoStopMinutes": "nonsense"])
        XCTAssertEqual(r.rejected, [])
        XCTAssertEqual(r.accepted["silenceAutoStopMinutes"], .number(Double(SettingsSchema.silenceDefaultMinutes)))
    }

    func testEnumsAndArrays() {
        for s in SettingsSchema.calendarSources { XCTAssertEqual(coerce(["calendarSource": .string(s)]).accepted["calendarSource"], .string(s)) }
        XCTAssertEqual(coerce(["calendarDenylist": ["  Lunch ", "", "Gym", 42, nil, "   "]]).accepted["calendarDenylist"], ["Lunch", "Gym"])
        XCTAssertEqual(coerce(["calendarDenylist": "Lunch"]).rejected, ["calendarDenylist"])
        let rules: JSONValue = [["id": "qrs"], "nonsense"]
        XCTAssertEqual(coerce(["vaultFilingRules": rules]).accepted["vaultFilingRules"], rules)
        XCTAssertEqual(coerce(["vaultFilingRules": [:]]).rejected, ["vaultFilingRules"])
    }

    func testModelOverrides() {
        XCTAssertEqual(coerce(["llmModels": ["codex": "gpt-6.1-sol", "claude": "   ", "ollama": ""]]).accepted["llmModels"], ["codex": "gpt-6.1-sol"])
        XCTAssertEqual(coerce(["llmModels": ["codex": "gpt-6.1-sol", "notAProvider": "x"]]).accepted["llmModels"], ["codex": "gpt-6.1-sol"])
        XCTAssertEqual(coerce(["llmModels": "gpt-6.1-sol"]).rejected, ["llmModels"])
        XCTAssertEqual(coerce(["llmModels": .some(.null)]).rejected, ["llmModels"])
    }

    func testNormalisedOnTheWayIn() {
        let p = coerce(["llmProvider": "not-a-provider"])
        XCTAssertEqual(p.rejected, []); XCTAssertEqual(p.accepted["llmProvider"], "auto")
        XCTAssertEqual(coerce(["llmProvider": "claude"]).accepted["llmProvider"], "claude")
        XCTAssertEqual(coerce(["windowTransparency": 0.5]).accepted["windowTransparency"], 0.5)
        XCTAssertEqual(coerce(["windowTransparency": 99]).accepted["windowTransparency"], 1)
        XCTAssertEqual(coerce(["windowTransparency": -3]).accepted["windowTransparency"], 0)
        XCTAssertEqual(coerce(["vaultDirectory": ""]).accepted["vaultDirectory"], "", "empty is 'no vault' (invariant #17)")
        let v = coerce(["vaultDirectory": "~/Documents/CX"]).accepted["vaultDirectory"]?.stringValue ?? ""
        XCTAssertTrue(v.hasPrefix("/")); XCTAssertFalse(v.contains("~"))
    }

    func testAcceptedKeySetHasNotDrifted() {
        let every: [String: JSONValue?] = [
            "outputDirectory": "/tmp", "retentionDays": 7, "autoProcess": true, "recordingMode": "dual", "launchAtStartup": true,
            "micDevice": "Mic", "systemLabel": "Remote", "micLabel": "Me", "meetingContext": [:],
            "meetingDetectionEnabled": true, "calendarSuggestionsEnabled": true, "calendarAutoTemplateEnabled": true,
            "silenceAutoStopEnabled": true, "vaultAutoFilingEnabled": true, "llmProviderStrict": false,
            "calendarLeadTimeMinutes": 5, "cxmailCalendarMinConfidence": 0.7, "calendarSource": "auto", "calendarDenylist": [],
            "vaultFilingRules": [], "llmModels": [:], "silenceAutoStopMinutes": 5, "llmProvider": "auto",
            "windowTransparency": 0.38, "vaultDirectory": "", "slideCaptureEnabled": false, "callCaptureEnabled": false,
        ]
        let r = coerce(every)
        XCTAssertEqual(r.rejected, []); XCTAssertEqual(r.unknown, [])
        XCTAssertEqual(r.accepted.count, 27)
    }
}

final class GlassTests: XCTestCase {
    let positions = [0, 0.1, 0.25, Glass.transparencyDefault, 0.5, 0.75, 0.9, 1]

    func testNormaliseTransparency() {
        XCTAssertEqual(Glass.normaliseTransparency(0), 0)
        XCTAssertEqual(Glass.normaliseTransparency(0.38), 0.38)
        XCTAssertEqual(Glass.normaliseTransparency(1), 1)
        XCTAssertEqual(Glass.normaliseTransparency(-2), 0)
        XCTAssertEqual(Glass.normaliseTransparency(4.5), 1)
        XCTAssertEqual(Glass.normaliseTransparency(.string("0.62")), 0.62)
        for bad: JSONValue? in [nil, .null, .number(.nan), "glass", "", [:], []] {
            XCTAssertEqual(Glass.normaliseTransparency(bad), Glass.transparencyDefault, "\(String(describing: bad))")
        }
    }

    func testEndsAndOrdering() {
        let solid = Glass.transparencyToAlphas(0)
        XCTAssertEqual(solid, GlassAlphas(pane: 1, chrome: 1, card: 1))
        let glass = Glass.transparencyToAlphas(1)
        XCTAssertEqual(glass.pane, Glass.paneFloor, accuracy: 1e-9)
        XCTAssertEqual(glass.chrome, Glass.chromeFloor, accuracy: 1e-9)
        XCTAssertEqual(glass.card, Glass.paneFloor + (1 - Glass.paneFloor) / 2, accuracy: 1e-9)
        for t in positions {
            let a = Glass.transparencyToAlphas(t)
            XCTAssertLessThanOrEqual(a.chrome, a.pane + 1e-9, "t=\(t)")
            XCTAssertLessThanOrEqual(a.pane, a.card + 1e-9, "t=\(t)")
        }
        for t: JSONValue in positions.map({ JSONValue.number($0) }) + [-1, 2, .number(.nan), "x", .null] {
            let a = Glass.transparencyToAlphas(t)
            for v in [a.pane, a.chrome, a.card] { XCTAssertTrue(v.isFinite && v >= 0 && v <= 1) }
        }
    }

    func testMonotonicAndChromeLeads() {
        var prev = Glass.transparencyToAlphas(0)
        var t = 0.05
        while t <= 1.0001 {
            let next = Glass.transparencyToAlphas(t)
            XCTAssertLessThanOrEqual(next.pane, prev.pane + 1e-9)
            XCTAssertLessThanOrEqual(next.chrome, prev.chrome + 1e-9)
            XCTAssertLessThanOrEqual(next.card, prev.card + 1e-9)
            prev = next; t += 0.05
        }
        let d = Glass.transparencyToAlphas(Glass.transparencyDefault)
        XCTAssertLessThan(d.chrome, d.pane - 0.2)
        XCTAssertEqual(Glass.transparencyToAlphas("not a number"), Glass.transparencyToAlphas(Glass.transparencyDefault))
    }

    func testStyleText() {
        let text = Glass.glassStyleText(.number(Glass.transparencyDefault))
        XCTAssertEqual(text.split(separator: ";").count, 3)
        XCTAssertTrue(text.hasPrefix("--alpha-pane:0."))
        let safe = JSRegex("^[-a-z:;.0-9]+$")
        for t: JSONValue in positions.map({ JSONValue.number($0) }) + ["0.5; background: red", "\"><script>", .number(.nan), .null] {
            let s = Glass.glassStyleText(t)
            XCTAssertTrue(safe.test(s), s)
            XCTAssertFalse(s.contains("nan") || s.contains("null"))
        }
    }
}

final class DependenciesTests: XCTestCase {
    let lines = "  Codex: npm install -g @openai/codex\n  Claude: npm install -g @anthropic-ai/claude-code"
    let all = Dependencies.Status(sox: true, systemAudio: true, parakeet: true, whisper: true, codex: true, mic: true)

    func testSystemAudio() {
        let ok = Dependencies.resolveSystemAudio(sckAvailable: true, sckPermitted: true)
        XCTAssertTrue(ok.ok); XCTAssertEqual(ok.method, "sck")
        let unpermitted = Dependencies.resolveSystemAudio(sckAvailable: true, sckPermitted: false)
        XCTAssertFalse(unpermitted.ok); XCTAssertNil(unpermitted.method)
        XCTAssertTrue(unpermitted.reason.lowercased().contains("permission")); XCTAssertFalse(unpermitted.reason.contains("macOS 13"))
        let unavailable = Dependencies.resolveSystemAudio(sckAvailable: false, sckPermitted: nil)
        XCTAssertTrue(unavailable.reason.contains("macOS 13")); XCTAssertFalse(unavailable.reason.lowercased().contains("permission"))
        XCTAssertNil(unavailable.method, "no fallback route (gotcha #2)")
    }

    func testMicrophone() {
        let sys = Dependencies.resolveMicrophone(mode: "system", configuredDevice: nil, deviceVerifies: false, defaultDeviceName: nil)
        XCTAssertTrue(sys.ok); XCTAssertFalse(sys.required)
        let ok = Dependencies.resolveMicrophone(mode: "dual", configuredDevice: "Babyface Pro", deviceVerifies: true, defaultDeviceName: nil)
        XCTAssertTrue(ok.ok); XCTAssertTrue(ok.detail.contains("Babyface Pro") && ok.detail.contains("available"))
        let gone = Dependencies.resolveMicrophone(mode: "dual", configuredDevice: "Babyface Pro", deviceVerifies: false, defaultDeviceName: nil)
        XCTAssertFalse(gone.ok); XCTAssertTrue(gone.detail.contains("not found"))
        let found = Dependencies.resolveMicrophone(mode: "dual", configuredDevice: nil, deviceVerifies: false, defaultDeviceName: "MacBook Pro Microphone")
        XCTAssertTrue(found.ok); XCTAssertTrue(found.detail.contains("MacBook Pro Microphone"))
        let none = Dependencies.resolveMicrophone(mode: "dual", configuredDevice: nil, deviceVerifies: false, defaultDeviceName: nil)
        XCTAssertFalse(none.ok); XCTAssertTrue(none.detail.contains("none found"))
    }

    func testTranscriptionEitherBackendGotcha18() {
        XCTAssertTrue(Dependencies.resolveTranscription(parakeet: true, whisper: false).ok)
        XCTAssertTrue(Dependencies.resolveTranscription(parakeet: false, whisper: true).ok)
        XCTAssertTrue(Dependencies.resolveTranscription(parakeet: true, whisper: true).ok)
        XCTAssertFalse(Dependencies.resolveTranscription(parakeet: false, whisper: false).ok)
        XCTAssertEqual(Dependencies.resolveTranscription(parakeet: true, whisper: false).detail, "Parakeet")
        XCTAssertTrue(Dependencies.resolveTranscription(parakeet: false, whisper: true).detail.hasPrefix("whisper.cpp only"))
        XCTAssertTrue(Dependencies.resolveTranscription(parakeet: true, whisper: true).detail.contains("fallback ready"))
    }

    func testConsoleSummary() {
        let out = Dependencies.summariseToConsole(all)
        for needle in ["sox:           OK", "system audio:  OK", "transcription: OK (Parakeet, whisper.cpp fallback ready)",
                       "ai summary:    OK", "mic:           OK"] { XCTAssertTrue(out.contains(needle), needle) }
        let missing = Dependencies.summariseToConsole(.init(sox: false, systemAudio: false, parakeet: false, whisper: true, codex: false, mic: true))
        XCTAssertTrue(missing.contains("sox:           MISSING"))
        XCTAssertTrue(missing.contains("transcription: OK (whisper.cpp only"))
        XCTAssertTrue(missing.contains("ai summary:    MISSING"))
        var p = all; p.whisper = false
        XCTAssertTrue(Dependencies.summariseToConsole(p).contains("transcription: OK (Parakeet)"))
    }

    func testDialog() {
        let ready = Dependencies.describeDependencyStatus(all, providerInstallLines: lines)
        XCTAssertEqual(ready.type, "info"); XCTAssertTrue(ready.allReady); XCTAssertEqual(ready.buttons, ["OK"])
        XCTAssertTrue(ready.detail.contains("All dependencies installed!"))
        XCTAssertEqual(ready.detail.components(separatedBy: "\n").filter { $0.hasPrefix("OK ") || $0.hasPrefix("MISSING ") },
                       ["OK sox (audio recording)", "OK Transcription (Parakeet / whisper.cpp)", "OK AI Summarisation (Codex/Claude)",
                        "OK Microphone (dual-track)"])

        var noSox = all; noSox.sox = false
        let s = Dependencies.describeDependencyStatus(noSox, providerInstallLines: lines)
        XCTAssertEqual(s.type, "warning"); XCTAssertTrue(s.canRunSetup); XCTAssertEqual(s.buttons, ["Run Setup", "OK"])
        XCTAssertTrue(s.detail.contains("MISSING sox"))

        var noAI = all; noAI.codex = false
        let a = Dependencies.describeDependencyStatus(noAI, providerInstallLines: lines)
        XCTAssertFalse(a.canRunSetup, "setup cannot install a subscription CLI")
        XCTAssertTrue(a.detail.contains("AI summarisation needs one of these CLIs") && a.detail.contains("@openai/codex"))
        XCTAssertFalse(a.detail.contains("brew install sox"))

        let both = Dependencies.describeDependencyStatus(.init(sox: false, parakeet: false, whisper: false, codex: false, mic: true),
                                                         providerInstallLines: lines)
        XCTAssertTrue(both.canRunSetup)
        XCTAssertTrue(both.detail.contains("sox: brew install sox") && both.detail.contains("Transcription: brew install uv"))

        var parakeetOnly = all; parakeetOnly.whisper = false
        let po = Dependencies.describeDependencyStatus(parakeetOnly, providerInstallLines: lines)
        XCTAssertTrue(po.allReady); XCTAssertFalse(po.canRunSetup); XCTAssertTrue(po.detail.contains("OK Transcription"))
        var whisperOnly = all; whisperOnly.parakeet = false
        XCTAssertTrue(Dependencies.describeDependencyStatus(whisperOnly, providerInstallLines: lines).allReady)

        let each = Dependencies.describeDependencyStatus(.init(sox: false, parakeet: false, whisper: false, codex: true, mic: false),
                                                         providerInstallLines: lines)
        XCTAssertTrue(each.detail.contains("Transcription: brew install uv (Parakeet), or Run Setup"))
        XCTAssertTrue(each.detail.contains("Microphone: none found"))
        XCTAssertFalse(each.detail.contains("AI summarisation needs"))

        var noMic = all; noMic.mic = false
        let m = Dependencies.describeDependencyStatus(noMic, providerInstallLines: lines)
        XCTAssertFalse(m.allReady); XCTAssertFalse(m.canRunSetup); XCTAssertTrue(m.detail.contains("MISSING Microphone"))
    }

    func testSetupCommand() {
        XCTAssertEqual(Dependencies.resolveSetupCommand(isPackaged: false, repoDir: "/Users/tester/Projects/cxnotes-dev", resourcesPath: "/wrong"),
                       "cd \"/Users/tester/Projects/cxnotes-dev\" && chmod +x setup.sh && ./setup.sh")
        XCTAssertEqual(Dependencies.resolveSetupCommand(isPackaged: true, repoDir: "/Applications/CXNotes.app/Contents/Resources/app.asar",
                                                        resourcesPath: "/Applications/CXNotes.app/Contents/Resources"),
                       "bash \"/Applications/CXNotes.app/Contents/Resources/setup-packaged.sh\"")
        let s = Dependencies.buildSetupTerminalScript("cd \"/Users/tester/My Projects/cxnotes-dev\" && chmod +x setup.sh && ./setup.sh")
        XCTAssertTrue(s.contains("tell application \"Terminal\"") && s.contains("activate"))
        XCTAssertTrue(s.contains("cd \\\"/Users/tester/My Projects/cxnotes-dev\\\""))
        XCTAssertTrue(s.contains("chmod +x setup.sh && ./setup.sh"))
        let msg = Dependencies.setupFallbackMessage("bash \"/x/setup-packaged.sh\"")
        XCTAssertTrue(msg.contains("Failed to open Terminal") && msg.contains("bash \"/x/setup-packaged.sh\""))
    }

    func testSummariserCountsEveryProvider() {
        XCTAssertEqual(Dependencies.resolveSummariser(["codex": false, "claude": false, "ollama": true]),
                       .init(ok: true, provider: "ollama", label: "Ollama"))
        XCTAssertEqual(Dependencies.resolveSummariser(["codex": true, "claude": true, "ollama": true]).provider, "codex")
        XCTAssertEqual(Dependencies.resolveSummariser(["claude": true, "ollama": true]).provider, "claude")
        XCTAssertEqual(Dependencies.resolveSummariser([:]), .init(ok: false, provider: nil, label: nil))
    }
}

/// In-memory filesystem: directories are declared by listing them.
struct FakeFS: RecordingsList.FileSystem {
    var dirs: [String: [String]] = [:]
    var files: [String: (content: String, size: Int64, birth: Date)] = [:]
    var dirBirth: [String: Date] = [:]
    func exists(_ p: String) -> Bool { dirs[p] != nil || files[p] != nil }
    func list(_ p: String) -> [String] { dirs[p] ?? [] }
    func read(_ p: String) -> Data? { files[p].map { Data($0.content.utf8) } }
    func stat(_ p: String) -> RecordingsList.FileStat? {
        if dirs[p] != nil { return .init(isDirectory: true, size: 0, birthtime: dirBirth[p] ?? Date(timeIntervalSince1970: 0), mtime: Date(timeIntervalSince1970: 0)) }
        guard let f = files[p] else { return nil }
        return .init(isDirectory: false, size: f.size, birthtime: f.birth, mtime: Date(timeIntervalSince1970: 0))
    }
}

final class RecordingsListTests: XCTestCase {
    let REC = "/out/recordings", PROC = "/out/processed"
    let SESSION = "2026-08-01_10-00-00_session"
    var SDIR: String { join(REC, SESSION) }
    var ODIR: String { join(PROC, SESSION) }

    func deps(_ fs: FakeFS, poisoned: @escaping (String) -> Bool = { _ in false },
              transcript: @escaping (String) -> Bool = { _ in true }) -> RecordingsList.Dependencies {
        .init(fs: fs, isPoisoned: poisoned, hasReusableTranscript: transcript)
    }
    func build(_ fs: FakeFS, poisoned: @escaping (String) -> Bool = { _ in false },
               transcript: @escaping (String) -> Bool = { _ in true }) -> [RecordingsList.Row] {
        RecordingsList.build(recordingsDir: REC, processedDir: PROC, deps: deps(fs, poisoned: poisoned, transcript: transcript))
    }
    func f(_ size: Int64 = 0, _ content: String = "", birth: String? = nil) -> (content: String, size: Int64, birth: Date) {
        (content, size, birth.flatMap { JSDate.parse($0) } ?? Date(timeIntervalSince1970: 0))
    }
    func sessionFS(_ extra: [String: (content: String, size: Int64, birth: Date)] = [:]) -> FakeFS {
        var fs = FakeFS(dirs: [REC: [SESSION], SDIR: []])
        fs.files = [join(SDIR, "manifest.json"): f(0, "{\"sessionId\": \"2026-08-01_10-00-00\"}"),
                    join(SDIR, "system.wav"): f(1000), join(SDIR, "mic.wav"): f(500)]
        fs.files.merge(extra) { _, b in b }
        return fs
    }

    func testStorageSummary() {
        let out = RecordingsList.toStorageSummary(.init(totalSize: 100, totalSizeFormatted: "100 Bytes", audioSize: 80, audioSizeFormatted: "80 Bytes",
                                                        generatedSize: 20, generatedSizeFormatted: "20 Bytes", recordingCount: 3,
                                                        transcriptCount: 2, notesCount: 1))
        XCTAssertEqual([out.recordingsCount, out.transcriptsCount, out.notesCount], [3, 2, 1])
        XCTAssertNil(out.json["recordingCount"].objectValue, "singular names must not leak")
        XCTAssertTrue(out.json["recordingCount"].isNull)
        XCTAssertEqual(Set(RecordingsList.emptyStorageSummary.json.objectValue!.keys), Set(out.json.objectValue!.keys))
    }

    func testNothingToList() {
        XCTAssertEqual(build(FakeFS()), [])
        XCTAssertEqual(build(FakeFS(dirs: [REC: []])), [])
    }

    func testLooseWav() {
        var fs = FakeFS(dirs: [REC: ["meeting.wav"]])
        fs.files = [join(REC, "meeting.wav"): f(4096, birth: "2026-08-01")]
        let row = build(fs)[0]
        XCTAssertEqual(row.filename, "meeting.wav")
        XCTAssertFalse(row.isDualTrack)
        XCTAssertEqual(row.size, 4096)
        XCTAssertFalse(row.transcribed); XCTAssertFalse(row.summarised)
        fs.files[join(PROC, "meeting_transcript.txt")] = f(1, "x")
        fs.files[join(PROC, "meeting_notes.md")] = f(1, "# n")
        let done = build(fs)[0]
        XCTAssertTrue(done.transcribed); XCTAssertTrue(done.summarised)
    }

    func testClutterIgnored() {
        var fs = FakeFS(dirs: [REC: ["notes.txt", ".DS_Store", "scratch"], join(REC, "scratch"): []])
        fs.files = [join(REC, "notes.txt"): f(1), join(REC, ".DS_Store"): f(1)]
        XCTAssertEqual(build(fs), [])
    }

    func testSessionSizingAndManifestHandling() {
        let row = build(sessionFS())[0]
        XCTAssertTrue(row.isDualTrack)
        XCTAssertEqual(row.size, 1500, "system.wav + mic.wav only")

        var sysOnly = FakeFS(dirs: [REC: [SESSION], SDIR: []])
        sysOnly.files = [join(SDIR, "manifest.json"): f(0, "{\"sessionId\": \"x\"}"), join(SDIR, "system.wav"): f(700)]
        XCTAssertEqual(build(sysOnly)[0].size, 700)

        XCTAssertEqual(build(FakeFS(dirs: [REC: [SESSION], SDIR: []])), [], "no manifest → skipped")

        var truncated = FakeFS(dirs: [REC: [SESSION, "other.wav"], SDIR: []])
        truncated.files = [join(SDIR, "manifest.json"): f(0, "{\"sessionId\": \"x\""), join(REC, "other.wav"): f(20)]
        XCTAssertEqual(build(truncated).map(\.filename), ["other.wav"], "a truncated manifest drops only its row")
    }

    func testSessionStateFlags() {
        let done = build(sessionFS([join(ODIR, "merged_transcript.txt"): f(1, "talk"), join(ODIR, "notes.md"): f(1, "# notes")]))[0]
        XCTAssertTrue(done.transcribed); XCTAssertTrue(done.summarised)

        var errFS = FakeFS(dirs: [REC: [SESSION], SDIR: []])
        errFS.files = [join(SDIR, "manifest.json"): f(0, "{\"sessionId\": \"x\", \"processing\": {\"error\": \"whisper died\"}, \"tracks\": {\"system\": {\"silent\": true}}}")]
        let e = build(errFS)[0]
        XCTAssertEqual(e.processingError, "whisper died")
        XCTAssertEqual(e.systemSilent, true)
    }

    func testPoisonedNoteGotcha12() {
        let fs = sessionFS([join(ODIR, "notes.md"): f(1, "You've hit your session limit")])
        let row = build(fs, poisoned: { $0.hasSuffix("notes.md") })[0]
        XCTAssertTrue(row.summarised); XCTAssertEqual(row.summaryFailed, true)
        let asked = ListBox<String>()
        _ = build(sessionFS([join(ODIR, "notes.md"): f(1, "# real")]), poisoned: { asked.append($0); return false })
        XCTAssertEqual(asked.all, [join(ODIR, "notes.md")])
        XCTAssertEqual(build(sessionFS(), transcript: { _ in true })[0].canResummarise, true)
        XCTAssertEqual(build(sessionFS(), transcript: { _ in false })[0].canResummarise, false)
    }

    func testNewestFirstAcrossKinds() {
        var fs = FakeFS(dirs: [REC: ["old.wav", "new.wav", "mid.wav"]])
        fs.files = [join(REC, "old.wav"): f(1, birth: "2026-01-01"), join(REC, "new.wav"): f(1, birth: "2026-08-01"),
                    join(REC, "mid.wav"): f(1, birth: "2026-04-01")]
        XCTAssertEqual(build(fs).map(\.filename), ["new.wav", "mid.wav", "old.wav"])

        var mixed = FakeFS(dirs: [REC: [SESSION, "later.wav"], SDIR: []], dirBirth: [SDIR: JSDate.parse("2026-01-01")!])
        mixed.files = [join(SDIR, "manifest.json"): f(0, "{\"sessionId\": \"x\"}"), join(REC, "later.wav"): f(1, birth: "2026-08-01")]
        XCTAssertEqual(build(mixed).map(\.filename), ["later.wav", SESSION])
    }
}

final class TrayMenuTests: XCTestCase {
    let idle = TrayMenu.State(isRecording: false, isDualMode: true, canRecord: true)
    let utc = TimeZone(identifier: "UTC")!
    let NOW = JSDate.parseMs("2026-08-07T15:00:00Z")!

    func build(_ s: TrayMenu.State) -> [TrayMenuEntry] { TrayMenu.build(s, locale: Locale(identifier: "en_US"), timeZone: utc) }
    func find(_ t: [TrayMenuEntry], _ needle: String) -> TrayMenuEntry? { t.first { $0.label?.contains(needle) == true } }
    func meeting(_ offsetMin: Double, _ title: String = "Standup") -> CalendarEvent {
        CalendarEvent(title: title, startTime: JSDate.isoString(ms: NOW + offsetMin * 60000))
    }
    func with(_ f: (inout TrayMenu.State) -> Void) -> TrayMenu.State { var s = idle; f(&s); return s }

    func testFormatDuration() {
        XCTAssertEqual([0, 9000, 65000, 1476000].map(TrayMenu.formatDuration), ["0:00", "0:09", "1:05", "24:36"])
        XCTAssertEqual([3600000, 3661000, 45296000].map(TrayMenu.formatDuration), ["1:00:00", "1:01:01", "12:34:56"])
        XCTAssertEqual(TrayMenu.formatDuration(-5000), "0:00")
    }

    func testStartStopControl() {
        XCTAssertEqual(build(idle)[0].label, "⏺  Start Recording")
        XCTAssertEqual(build(idle)[0].action, .startRecording)
        let live = build(with { $0.isRecording = true })
        XCTAssertEqual(live[0].label, "⏹  Stop Recording")
        XCTAssertEqual(live[0].action, .stopRecording)
        XCTAssertFalse(build(with { $0.canRecord = false })[0].isEnabled)
        XCTAssertTrue(build(with { $0.isRecording = true; $0.canRecord = false })[0].isEnabled, "Stop is never gated")
    }

    func testMarkerItem() {
        XCTAssertNil(find(build(idle), "Drop Marker"))
        let m = find(build(with { $0.isRecording = true; $0.markerAccelerator = "Command+Shift+M" }), "Drop Marker")
        XCTAssertEqual(m?.accelerator, "Command+Shift+M")
        XCTAssertEqual(m?.action, .dropMarker)
    }

    func testStatusReadout() {
        let s = find(build(with { $0.isRecording = true; $0.durationMs = 1476000 }), "Recording (")
        XCTAssertEqual(s?.label, "Recording (Dual Track): 24:36")
        XCTAssertEqual(s?.isEnabled, false)
        XCTAssertEqual(find(build(idle), "Ready")?.label, "Ready (Dual Track)")
        XCTAssertEqual(find(build(with { $0.isDualMode = false }), "Ready")?.label, "Ready (System Only)")
        XCTAssertNotNil(find(build(with { $0.canRecord = false }), "Dependencies missing"))
    }

    func testUpcoming() {
        let t = build(with { $0.nowMs = NOW; $0.upcoming = [meeting(60, "Design review")] })
        XCTAssertEqual(find(t, "Upcoming on your calendar")?.isEnabled, false)
        let row = find(t, "Design review")!
        XCTAssertTrue(row.label!.contains("4:00"), row.label!)
        XCTAssertEqual(row.action, .startFromUpcoming(meeting(60, "Design review")), "clicking passes that meeting back")

        let soon = find(build(with { $0.nowMs = NOW; $0.upcoming = [meeting(5)] }), "Standup")!.label!
        XCTAssertTrue(soon.contains("🟢") && soon.contains("(soon)"))
        let later = find(build(with { $0.nowMs = NOW; $0.upcoming = [meeting(120)] }), "Standup")!.label!
        XCTAssertTrue(later.contains("⏱")); XCTAssertFalse(later.contains("(soon)"))

        let boundary = find(build(with { $0.nowMs = NOW; $0.upcoming = [CalendarEvent(title: "X", startTime: JSDate.isoString(ms: NOW + TrayMenu.upcomingSoonMs))] }), "X")!
        XCTAssertTrue(boundary.label!.contains("🟢"), "exactly at the boundary counts as soon")
        let past = find(build(with { $0.nowMs = NOW; $0.upcoming = [CalendarEvent(title: "X", startTime: JSDate.isoString(ms: NOW + TrayMenu.upcomingSoonMs + 1000))] }), "X")!
        XCTAssertTrue(past.label!.contains("⏱"))

        let long = "Quarterly planning and roadmap alignment across every team"
        let l = build(with { $0.nowMs = NOW; $0.upcoming = [meeting(60, long)] }).first { $0.label?.contains("…") == true }
        XCTAssertNotNil(l); XCTAssertLessThan(l!.label!.count, long.count + 20)

        let mystery = find(build(with { $0.nowMs = NOW; $0.upcoming = [CalendarEvent(title: "Mystery", startTime: "not-a-date")] }), "Mystery")
        XCTAssertEqual(mystery?.label, "⏱ Mystery", "no time shown, still listed")

        let many = (0..<12).map { meeting(60 + Double($0), "Meeting \($0)") }
        XCTAssertEqual(TrayMenu.buildUpcomingItems(many, nowMs: NOW).count, 2 + TrayMenu.upcomingLimit)
        XCTAssertNil(find(build(with { $0.isRecording = true; $0.nowMs = NOW; $0.upcoming = [meeting(5)] }), "Upcoming"),
                     "hidden while recording")
        XCTAssertNil(find(build(idle), "Upcoming"))
        XCTAssertEqual(TrayMenu.buildUpcomingItems([], nowMs: NOW), [])
    }

    func testRemainingEntriesInOrder() {
        let t = build(idle)
        XCTAssertEqual(t.compactMap(\.label), ["⏺  Start Recording", "Ready (Dual Track)", "Open Panel", "Settings...",
                                               "Open Recordings Folder", "View Processed Notes", "Refresh Dependencies",
                                               "Check Dependencies", "Run Setup Script", "Storage Stats", "Cleanup Old Recordings", "Quit"])
        XCTAssertEqual(t.compactMap(\.action), [.startRecording, .showPanel, .openSettings, .openRecordingsFolder, .openProcessedFolder,
                                                .refreshDependencies, .showDependencyStatus, .runSetupScript, .showStorageStats,
                                                .runCleanup, .quit])
        XCTAssertEqual(t.filter(\.isSeparator).count, 5)
    }
}

final class NoteMenuTests: XCTestCase {
    let ids = { (items: [NoteMenuItem]) in items.compactMap(\.id) }
    func byId(_ items: [NoteMenuItem], _ id: String) -> NoteMenuItem { items.first { $0.id == id }! }
    let all = NoteMenu.buildItems(notePath: "/vault/Meetings/Note.md", transcriptPath: "/rec/processed/s/merged_transcript.txt",
                                  sessionDir: "/rec/recordings/s")

    func testItemsPresentAndGatedOnTheirOwnPath() {
        XCTAssertEqual(ids(all), ids(NoteMenu.buildItems()))
        XCTAssertEqual(ids(all), ["open", "revealNote", "revealTranscript", "delete"])
        let t = NoteMenu.buildItems(transcriptPath: "/t")
        XCTAssertTrue(byId(t, "revealTranscript").enabled)
        XCTAssertFalse(byId(t, "open").enabled); XCTAssertFalse(byId(t, "revealNote").enabled); XCTAssertFalse(byId(t, "delete").enabled)
        let stale = NoteMenu.buildItems(notePath: "/n", transcriptPath: nil, sessionDir: "/s")
        XCTAssertTrue(byId(stale, "open").enabled); XCTAssertFalse(byId(stale, "revealTranscript").enabled); XCTAssertTrue(byId(stale, "delete").enabled)
        for item in NoteMenu.buildItems(notePath: "", transcriptPath: "", sessionDir: "") where !item.isSeparator {
            XCTAssertFalse(item.enabled, "an empty-string path is not a path")
        }
        XCTAssertEqual(NoteMenu.buildItems().count, 5)
    }

    func testDangerSeparatorAndLabels() {
        XCTAssertEqual(all.filter(\.danger).compactMap(\.id), ["delete"])
        let sep = all.firstIndex { $0.isSeparator }!
        XCTAssertTrue(sep > 0 && sep < all.count - 1)
        XCTAssertEqual(all[sep + 1].id, "delete")
        XCTAssertTrue(byId(all, "delete").label!.hasSuffix("…"))
        XCTAssertEqual(byId(all, "revealNote").label, "Reveal Note in Finder")
        XCTAssertEqual(byId(all, "revealTranscript").label, "Reveal Transcript in Finder")
    }

    func testOptionVariants() {
        XCTAssertEqual(byId(all, "revealNote").alt, .init(id: "copyNotePath", label: "Copy Note Path"))
        XCTAssertEqual(byId(all, "revealTranscript").alt, .init(id: "copyTranscriptPath", label: "Copy Transcript Path"))
        XCTAssertNil(byId(all, "open").alt); XCTAssertNil(byId(all, "delete").alt)
        XCTAssertEqual(Set(byId(all, "revealNote").json["alt"].objectValue!.keys), ["id", "label"], "alt has no enabled of its own")
        let emitted = all.flatMap { i -> [String] in i.id.map { [$0] + (i.alt.map { [$0.id] } ?? []) } ?? [] }
        XCTAssertEqual(NoteMenu.actions.sorted(), emitted.sorted())
    }
}

final class FakeLoginItems: LoginItemService {
    var native: (openAtLogin: Bool, status: String) = (false, "not-registered")
    var writes: [Bool] = []
    var reads = 0
    var fail = false
    var readError: Error?
    var onSet: ((Bool) -> Void)?
    func read() throws -> (openAtLogin: Bool, status: String) {
        reads += 1
        if let readError { throw readError }
        return native
    }
    func setOpenAtLogin(_ enabled: Bool) throws {
        writes.append(enabled)
        if let onSet { onSet(enabled); return }
        if !fail { native = (enabled, enabled ? "enabled" : "not-registered") }
    }
}

final class StartupLaunchTests: XCTestCase {
    func fixture(saved: [String: JSONValue] = [:], native: (Bool, String)? = nil, packaged: Bool = true, fail: Bool = false)
        -> (StartupLaunch, FakeLoginItems, InMemorySettings) {
        let store = InMemorySettings(["launchAtStartup": true].merging(saved) { _, b in b })
        let svc = FakeLoginItems()
        if let native { svc.native = native }
        svc.fail = fail
        return (StartupLaunch(service: svc, store: store, isPackagedApp: packaged), svc, store)
    }

    func testFirstLaunchRegistersOnce() throws {
        let (s, svc, store) = fixture()
        XCTAssertTrue(try s.initialise().launchAtStartup)
        XCTAssertEqual(svc.writes, [true])
        XCTAssertEqual(store.get("launchAtStartupInitialised"), true)
        try s.initialise()
        XCTAssertEqual(svc.writes.count, 1)
    }

    func testExistingFalsePreferenceHonoured() throws {
        let (s, svc, store) = fixture(saved: ["launchAtStartup": false])
        XCTAssertFalse(try s.initialise().launchAtStartup)
        XCTAssertEqual(svc.writes, [])
        XCTAssertEqual(store.get("launchAtStartupInitialised"), true)
    }

    func testExistingNativeItemAdopted() throws {
        let (s, svc, _) = fixture(native: (true, "enabled"))
        XCTAssertTrue(try s.initialise().launchAtStartup)
        XCTAssertEqual(svc.writes, [])
    }

    func testDisabledInSystemSettingsSurvivesRelaunch() throws {
        let (s, svc, _) = fixture()
        try s.initialise()
        svc.native = (false, "not-registered")
        XCTAssertFalse(try s.initialise().launchAtStartup)
        XCTAssertFalse(s.getSettings().launchAtStartup)
        XCTAssertEqual(svc.writes.count, 1)
    }

    func testTurningOffUnregistersAndPersists() throws {
        let (s, svc, store) = fixture()
        try s.initialise()
        XCTAssertFalse(try s.setEnabled(false).launchAtStartup)
        XCTAssertEqual(svc.writes, [true, false])
        XCTAssertEqual(store.get("launchAtStartup"), false)
        try s.initialise()
        XCTAssertEqual(svc.writes.count, 2)
    }

    func testPendingApprovalVisibleAndNotRetried() throws {
        let (s, svc, store) = fixture()
        svc.onSet = { _ in svc.native = (false, "requires-approval") }
        let state = try s.initialise()
        XCTAssertTrue(state.launchAtStartup)
        XCTAssertEqual(state.launchAtStartupStatus, "requires-approval")
        XCTAssertEqual(store.get("launchAtStartupInitialised"), true)
        try s.initialise()
        XCTAssertEqual(svc.writes.count, 1)
        let (p, psvc, _) = fixture(native: (false, "requires-approval"))
        XCTAssertFalse(try p.setEnabled(false).launchAtStartup, "a pending registration can be removed")
        XCTAssertEqual(psvc.writes, [false])
    }

    func testDevBuildsNeverTouchTheService() {
        let (s, svc, store) = fixture(packaged: false)
        XCTAssertFalse((try? s.initialise())?.launchAtStartupAvailable ?? true)
        XCTAssertThrowsError(try s.setEnabled(true)) { XCTAssertTrue("\($0.localizedDescription)".contains("installed macOS app")) }
        XCTAssertEqual(svc.reads, 0); XCTAssertEqual(svc.writes, [])
        XCTAssertFalse(store.has("launchAtStartupInitialised"))
    }

    func testSilentFailureDoesNotPersistAndCanRetry() throws {
        let (s, svc, store) = fixture(fail: true)
        XCTAssertThrowsError(try s.initialise()) { XCTAssertTrue($0.localizedDescription.contains("macOS did not update")) }
        XCTAssertFalse(store.has("launchAtStartupInitialised"))
        svc.onSet = { _ in svc.native = (true, "enabled") }
        XCTAssertTrue(try s.initialise().launchAtStartup)
    }

    func testFailedUnregisterKeepsPreference() {
        let (s, _, store) = fixture(native: (true, "enabled"), fail: true)
        XCTAssertThrowsError(try s.setEnabled(false))
        XCTAssertEqual(store.get("launchAtStartup"), true)
    }

    func testNativeReadErrorsAreVisible() {
        struct Unavailable: LocalizedError { var errorDescription: String? { "service unavailable" } }
        let (s, svc, store) = fixture()
        svc.readError = Unavailable()
        XCTAssertTrue(s.getSettings().launchAtStartupError.contains("service unavailable"))
        XCTAssertFalse(s.getSettings().launchAtStartupAvailable)
        XCTAssertThrowsError(try s.initialise())
        XCTAssertFalse(store.has("launchAtStartupInitialised"))
    }

    func testInvalidToggleNeverReachesTheService() {
        let (s, svc, _) = fixture()
        for v: JSONValue in ["true", 1, .null] { XCTAssertThrowsError(try s.setEnabled(json: v)) }
        XCTAssertEqual(svc.reads, 0); XCTAssertEqual(svc.writes, [])
    }
}
