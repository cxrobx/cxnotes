import CXNotesKit
import Foundation

// Port of `services/transcriber.js`.
//
// Parakeet (NVIDIA Parakeet-TDT via `parakeet-mlx`) is the DEFAULT backend —
// best local accuracy on meeting speech, fully on-device (invariant #5) — with
// whisper.cpp as the fallback. Force whisper with CXNOTES_TRANSCRIBER=whisper.
// Gotchas #3 (the whisper model), #14 (no Homebrew on a Dock PATH), #18 (Run
// Setup / Parakeet counts as transcription), #23 (companion coverage).
//
// Public surface:
//   TranscribeFn — (wav, outputDir, progress, outputPrefix, outputCsv) async throws -> transcript path
//   Transcriber(home:environment:paths:bundledResourcesDir:devRepoDir:exists:)
//     .transcribe(_:outputDir:progress:outputPrefix:outputCsv:) async throws -> String
//     .transcribeSession(sessionDir:outputDir:progress:useSharedTranscript:transcribeImpl:) async throws -> SessionTranscripts
//     .findUv() / .findParakeet() / .findWhisperBinary() / .findWhisperModel() / .verifyInstallation()
//     .assessCompanion(segments:provider:manifest:sessionDir:) -> CompanionDecision
//   Transcriber.parakeetCommand(installed:uvx:) / whisperTimeoutMs / whisperArgs / parseWhisperProgress
//   Transcriber.mergeCompanionWithOwnMic(...)

public typealias TranscribeFn = @Sendable (_ wavPath: String, _ outputDir: String, _ progress: (@Sendable (Int) -> Void)?,
                                           _ outputPrefix: String?, _ outputCsv: Bool) async throws -> String

public struct SessionTranscripts: Equatable, Sendable {
    public let systemTranscript: String?
    public let micTranscript: String?
    public let mergedTranscript: String
}

public struct WhisperInstallation: Equatable, Sendable {
    public var installed: Bool
    public var binaryPath: String?
    public var modelPath: String?
    public var error: String?
}

public struct ParakeetCommand: Equatable, Sendable {
    public let cmd: String
    public let prefix: [String]
}

public struct Transcriber: Sendable {
    public var home: String
    public var environment: [String: String]
    public var paths: AppPaths
    /// A packaged app's Resources, or nil in a dev run.
    public var bundledResourcesDir: String?
    /// The repo root in a dev run (the JS's `__dirname/..`), or nil.
    public var devRepoDir: String?
    public var exists: @Sendable (String) -> Bool
    /// Meeting Copilot's shared transcript (companion mode).
    public var companion: CompanionTranscript

    public init(home: String = NSHomeDirectory(),
                environment: [String: String] = ProcessInfo.processInfo.environment,
                paths: AppPaths? = nil,
                bundledResourcesDir: String? = Transcriber.defaultBundledResourcesDir(),
                devRepoDir: String? = Transcriber.defaultDevRepoDir(),
                exists: @escaping @Sendable (String) -> Bool = { FS.exists($0) },
                companion: CompanionTranscript? = nil) {
        self.home = home
        self.environment = environment
        self.paths = paths ?? AppPaths(home: home)
        self.bundledResourcesDir = bundledResourcesDir
        self.devRepoDir = devRepoDir
        self.exists = exists
        self.companion = companion ?? CompanionTranscript(home: home)
    }

    /// Resources of a packaged `.app`; nil for a dev/test run.
    public static func defaultBundledResourcesDir() -> String? {
        Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main.resourcePath : nil
    }

    /// The repo root derived from this source file, for dev-only candidates
    /// (last in every list). Debug builds only: a release build must not carry
    /// the path it was built in. That path would be in a public download, and
    /// the app would look for programs to run there, which is unsafe when the
    /// build folder was somewhere anyone can write, such as /private/tmp.
    public static func defaultDevRepoDir() -> String? {
        #if DEBUG
        var dir = #filePath
        for _ in 0..<4 { dir = dir.deletingLastPathComponent } // Sources/CXNotesProcessing/x.swift → macos → repo
        return dir.isEmpty ? nil : dir
        #else
        return nil
        #endif
    }

    // MARK: Locating binaries and models

    /// Where whisper.cpp actually lives, in priority order.
    ///
    /// WHY THE BINARY IS NOT BUNDLED: `whisper-cli` links six @rpath dylibs;
    /// copying the executable without them yields a dyld crash on any machine
    /// without Homebrew's whisper (gotcha #14) — strictly worse than an honest
    /// "not found". The resources entry stays so a build that DOES bundle
    /// correctly is found first.
    public func whisperBinaryCandidates() -> [String] {
        var out: [String] = []
        if let r = bundledResourcesDir { out.append(join(r, "whisper-cli")) }
        out += ["/opt/homebrew/bin/whisper-cpp", "/opt/homebrew/bin/whisper-cli",
                "/usr/local/bin/whisper-cpp", "/usr/local/bin/whisper-cli",
                "/opt/homebrew/bin/whisper", "/usr/local/bin/whisper"]
        if !home.isEmpty { out.append(join(home, ".local/bin/whisper")) }
        // Dev-only, and last on purpose: these resolve against the cwd, which
        // is `/` for a Dock-launched app.
        out += ["./whisper.cpp/build/bin/whisper-cli", "./whisper.cpp/main"]
        if let repo = devRepoDir {
            out += [join(repo, "whisper.cpp/build/bin/whisper-cli"), join(repo, "whisper.cpp/main")]
        }
        return out
    }

    public static let whisperBinaryHelp = [
        "whisper.cpp not found.",
        "Easiest fix (installs the binary and its libraries):",
        "  brew install whisper-cpp",
        "Or build it from the CXNotes repo:",
        "  ./setup.sh",
    ].joined(separator: "\n")

    public static let baseModel = "ggml-base.en.bin"
    /// VoiceInk keeps a large-v3-turbo locally; reusing it beats our base.en.
    static let voiceInkModelsDir = "Library/Application Support/com.prakashjoshipax.VoiceInk/WhisperModels"

    /// Where a model is actually kept, best quality first (gotcha #3).
    public func whisperModelCandidates() -> [String] {
        var out: [String] = []
        if !home.isEmpty {
            out += [join(home, Self.voiceInkModelsDir, "ggml-large-v3-turbo.bin"),
                    join(home, Self.voiceInkModelsDir, "ggml-large-v3-turbo-q5_0.bin")]
        }
        // Where an install actually keeps it — the model is ~141 MB, far too
        // large to bundle, so setup downloads it here.
        out.append(join(paths.modelsDir, Self.baseModel))
        if let r = bundledResourcesDir { out.append(join(r, "models", Self.baseModel)) }
        out.append("/opt/homebrew/share/whisper-cpp/models/\(Self.baseModel)")
        if !home.isEmpty { out.append(join(home, ".whisper/models", Self.baseModel)) }
        out += ["./models/\(Self.baseModel)", "./whisper.cpp/models/\(Self.baseModel)"]
        if let repo = devRepoDir {
            out += [join(repo, "models", Self.baseModel), join(repo, "whisper.cpp", "models", Self.baseModel)]
        }
        return out
    }

    public func whisperModelHelp() -> String {
        let dir = paths.modelsDir
        return [
            "Whisper model not found.",
            "Run ./setup.sh in the CXNotes repo, which installs it to:",
            "  \(dir)/\(Self.baseModel)",
            "Or place it there yourself:",
            "  git clone https://github.com/ggerganov/whisper.cpp.git",
            "  cd whisper.cpp && bash ./models/download-ggml-model.sh base.en",
            "  mkdir -p \"\(dir)\"",
            "  cp models/\(Self.baseModel) \"\(dir)/\"",
        ].joined(separator: "\n")
    }

    /// First candidate that exists, resolved to an absolute path.
    func firstExisting(_ candidates: [String], label: String) -> String? {
        for candidate in candidates {
            let resolved = candidate.resolvedPath
            if !exists(resolved) { continue }
            cxlog.info("Found \(label) at: \(resolved)")
            return resolved
        }
        return nil
    }

    public func findWhisperBinary() throws -> String {
        if let found = firstExisting(whisperBinaryCandidates(), label: "whisper binary") { return found }
        throw CXNotesError(Self.whisperBinaryHelp)
    }

    public func findWhisperModel() throws -> String {
        if let found = firstExisting(whisperModelCandidates(), label: "whisper model") { return found }
        throw CXNotesError(whisperModelHelp())
    }

    /// Reports rather than throws (the settings dependency row). The first
    /// failure short-circuits so the message names what is actually missing.
    public func verifyInstallation() -> WhisperInstallation {
        var result = WhisperInstallation(installed: false, binaryPath: nil, modelPath: nil, error: nil)
        do { result.binaryPath = try findWhisperBinary() } catch { result.error = error.localizedDescription; return result }
        do { result.modelPath = try findWhisperModel() } catch { result.error = error.localizedDescription; return result }
        result.installed = true
        return result
    }

    /// The `uvx` runner (Parakeet runs via uv with PEP-723 inline deps).
    public func findUv() -> String? {
        [join(home, ".local/bin/uvx"), "/opt/homebrew/bin/uvx", "/usr/local/bin/uvx"].first { exists($0) }
    }

    /// An installed `parakeet-mlx` (`uv tool install parakeet-mlx`). It lives
    /// outside uv's cache, so clearing that cache can't turn the next recording
    /// into a fresh download of Parakeet's dependencies.
    public func findParakeet() -> String? {
        [join(home, ".local/bin/parakeet-mlx"), "/opt/homebrew/bin/parakeet-mlx", "/usr/local/bin/parakeet-mlx"].first { exists($0) }
    }

    /// The installed tool when there is one, else `uvx parakeet-mlx`.
    public static func parakeetCommand(installed: String?, uvx: String?) -> ParakeetCommand? {
        if let installed { return ParakeetCommand(cmd: installed, prefix: []) }
        if let uvx { return ParakeetCommand(cmd: uvx, prefix: ["parakeet-mlx"]) }
        return nil
    }

    public func parakeetCommand() -> ParakeetCommand? {
        Self.parakeetCommand(installed: findParakeet(), uvx: findUv())
    }

    /// Same model setup.sh / setup-packaged.sh pre-pull.
    public static let parakeetModel = "mlx-community/parakeet-tdt-0.6b-v3"

    // MARK: Whisper

    /// Minimum time whisper is given, however small the file.
    public static let whisperMinTimeoutMs: Double = 5 * 60 * 1000
    /// Extra time granted per this many megabytes of audio.
    public static let whisperMBPerStep: Double = 20
    /// Time granted per step.
    public static let whisperMsPerStep: Double = 10 * 60 * 1000

    /// Scaled by file size: transcription time tracks audio length almost
    /// linearly, and a fixed ceiling either kills long meetings or lets a wedged
    /// process hang for hours. Generous: the cost of being wrong is a lost recording.
    public static func whisperTimeoutMs(_ bytes: Double) -> Double {
        let megabytes = bytes / (1024 * 1024)
        let steps = (megabytes / whisperMBPerStep).rounded(.up)
        return max(whisperMinTimeoutMs, steps * whisperMsPerStep)
    }

    /// `-ocsv` is what makes dual-track merging possible — the merger needs
    /// per-line timings, which the plain text output does not carry.
    public static func whisperArgs(modelPath: String, wavPath: String, prefix: String, outputCsv: Bool) -> [String] {
        var args = ["-m", modelPath, "-f", wavPath, "-otxt", "-of", prefix, "--print-progress",
                    "--language", "en", "--threads", "4", "--processors", "2"]
        if outputCsv { args.append("-ocsv") }
        return args
    }

    /// Latest percentage whisper has reported, from the ACCUMULATED stderr
    /// (a progress line can be split across reads).
    public static func parseWhisperProgress(_ stderr: String) -> Int? {
        guard let last = RX.matchAll(#"progress\s*=\s*(\d+)%"#, stderr).last, let v = last[1] else { return nil }
        return Int(v)
    }

    func transcribeWithWhisper(_ wavPath: String, prefix: String, outputCsv: Bool,
                               progress: (@Sendable (Int) -> Void)?) async throws -> String {
        let whisperBin = try findWhisperBinary()
        let modelPath = try findWhisperModel()
        let sizeBytes = Double(FS.size(wavPath) ?? 0)
        let timeoutMs = Self.whisperTimeoutMs(sizeBytes)
        let sizeMB = jsToFixed(sizeBytes / (1024 * 1024), 1)
        let minutes = jsNumber(jsRound(timeoutMs / 60000))
        cxlog.info("Whisper timeout: \(minutes) minutes for \(sizeMB) MB file")

        let state = ProgressState()
        let outcome = await CommandRunners.run(
            CommandInvocation(executable: whisperBin,
                              arguments: Self.whisperArgs(modelPath: modelPath, wavPath: wavPath, prefix: prefix, outputCsv: outputCsv),
                              environment: BinaryResolver.childEnvironment(), timeout: timeoutMs / 1000),
            registry: .shared,
            onStderrLine: { line in
                guard let progress else { return }
                if let p = state.append(line + "\n") { progress(p) }
            })
        if let e = outcome.launchError { throw CXNotesError("Failed to start whisper.cpp: \(e)") }
        if outcome.timedOut { throw CXNotesError("whisper.cpp timed out after \(minutes) minutes (file: \(sizeMB) MB)") }
        if outcome.exitCode != 0 {
            throw CXNotesError("whisper.cpp failed with exit code \(outcome.exitCode.map { String($0) } ?? "null")\n\(outcome.stderr)")
        }
        let transcriptPath = "\(prefix).txt"
        guard FS.exists(transcriptPath) else { throw CXNotesError("Transcript file not created: \(transcriptPath)") }
        if (FS.size(transcriptPath) ?? 0) == 0 { throw CXNotesError("Transcript file is empty. Audio may be silent or corrupted.") }
        cxlog.info("Transcription complete: \(transcriptPath)")
        return transcriptPath
    }

    /// Accumulated stderr + last reported percentage, shared with the line callback.
    final class ProgressState: @unchecked Sendable {
        private let lock = NSLock()
        private var stderr = ""
        private var last: Int?
        func append(_ chunk: String) -> Int? {
            lock.lock(); defer { lock.unlock() }
            stderr += chunk
            guard let p = Transcriber.parseWhisperProgress(stderr), p != last else { return nil }
            last = p
            return p
        }
    }

    // MARK: Parakeet

    /// Writes the whisper-compatible outputs CXNotes expects: `${prefix}.txt`
    /// and, when `outputCsv`, `${prefix}.csv` in whisper's `start_ms,end_ms,"text"`
    /// shape so the dual-track merger keeps working unchanged.
    func transcribeWithParakeet(_ wavPath: String, prefix: String, outputCsv: Bool,
                                progress: (@Sendable (Int) -> Void)?) async throws -> String {
        guard let runner = parakeetCommand() else { throw CXNotesError("parakeet-mlx and uv/uvx not found") }
        let outDir = prefix.deletingLastPathComponent
        FS.mkdirp(outDir)
        // parakeet-mlx writes <output-dir>/<wav-basename>.json
        let base = wavPath.lastPathComponent.hasSuffix(".wav") ? String(wavPath.lastPathComponent.dropLast(4)) : wavPath.lastPathComponent
        let jsonOut = join(outDir, "\(base).json")

        let fileSizeMB = Double(FS.size(wavPath) ?? 0) / (1024 * 1024)
        let timeoutMs = max(5 * 60 * 1000, (fileSizeMB / 20).rounded(.up) * 10 * 60 * 1000)

        cxlog.info("Parakeet transcription: \(wavPath) -> \(prefix).txt")
        // Pin the model: `uvx` resolves the newest parakeet-mlx, so relying on
        // the CLI's default would let an upstream release silently swap it.
        let model = (environment["PARAKEET_MODEL"]).flatMap { $0.isEmpty ? nil : $0 } ?? Self.parakeetModel
        let args = runner.prefix + [wavPath, "--model", model, "--output-format", "json", "--output-dir", outDir]
        progress?(10)
        let outcome = await CommandRunners.run(
            CommandInvocation(executable: runner.cmd, arguments: args, environment: BinaryResolver.childEnvironment(),
                              timeout: timeoutMs / 1000),
            registry: .shared)
        if let e = outcome.launchError { throw CXNotesError("Failed to start parakeet-mlx (\(runner.cmd)): \(e)") }
        if outcome.timedOut { throw CXNotesError("Parakeet timed out after \(jsNumber(jsRound(timeoutMs / 60000))) min") }
        if outcome.exitCode != 0 {
            throw CXNotesError("parakeet-mlx exited \(outcome.exitCode.map { String($0) } ?? "null")\n\(outcome.stderr.jsSlice(-500))")
        }

        guard FS.exists(jsonOut) else { throw CXNotesError("Parakeet JSON not created: \(jsonOut)") }
        guard let result = JSONFile.read(jsonOut) else { throw CXNotesError("Parakeet JSON unreadable: \(jsonOut)") }
        let sentences = result["sentences"].arrayValue ?? []

        // .txt — one sentence per line (mirrors whisper -otxt segmentation).
        let txtBody = !sentences.isEmpty
            ? sentences.map { ($0["text"].stringValue ?? "").jsTrim }.filter { !$0.isEmpty }.joined(separator: "\n")
            : (result["text"].stringValue ?? "").jsTrim
        // The size check below can never fire on a file holding at least "\n",
        // so an empty Parakeet result passed as a transcript and the whisper
        // fallback never ran (inherited from transcriber.js). Judge the text.
        if txtBody.isEmpty {
            try? FileManager.default.removeItem(atPath: jsonOut)
            throw CXNotesError("Parakeet produced an empty transcript. Audio may be silent or corrupted.")
        }
        try Data((txtBody + "\n").utf8).write(to: URL(fileURLWithPath: "\(prefix).txt"))

        if outputCsv {
            let rows = sentences.map { s -> String in
                let start = jsRound((s["start"].doubleValue ?? 0) * 1000)
                let end = jsRound((s["end"].doubleValue ?? 0) * 1000)
                // Collapse whitespace and wrap in ONE quote pair WITHOUT doubling
                // inner quotes — the merger strips exactly one outer pair and does
                // not un-escape, so inner quotes must pass through verbatim.
                let text = RX.replaceAll((s["text"].stringValue ?? "").jsTrim, #"\s+"#, " ")
                return "\(jsNumber(start)),\(jsNumber(end)),\"\(text)\""
            }
            try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: "\(prefix).csv"))
        }
        try? FileManager.default.removeItem(atPath: jsonOut)
        progress?(100)

        let txtPath = "\(prefix).txt"
        if (FS.size(txtPath) ?? 0) == 0 { throw CXNotesError("Transcript file is empty. Audio may be silent or corrupted.") }
        cxlog.info("Parakeet transcription complete: \(txtPath)")
        return txtPath
    }

    // MARK: One track

    /// Turn one audio track into text; returns the transcript path.
    public func transcribe(_ wavPath: String, outputDir: String, progress: (@Sendable (Int) -> Void)? = nil,
                           outputPrefix: String? = nil, outputCsv: Bool = false) async throws -> String {
        guard FS.exists(wavPath) else { throw CXNotesError("No audio at \(wavPath)") }
        let processedDir = join(outputDir, "processed")
        FS.mkdirp(processedDir)
        let base = wavPath.lastPathComponent.hasSuffix(".wav") ? String(wavPath.lastPathComponent.dropLast(4)) : wavPath.lastPathComponent
        let prefix = (outputPrefix?.isEmpty == false) ? outputPrefix! : join(processedDir, "\(base)_transcript")

        cxlog.info("Starting transcription: \(wavPath)")
        cxlog.info("Output prefix: \(prefix)")

        let forceWhisper = (environment["CXNOTES_TRANSCRIBER"] ?? "").lowercased() == "whisper"
        // Either runner counts: a standalone `parakeet-mlx` works without uv
        // (`parakeetCommand()` prefers it), so gating on uv alone skipped it.
        if !forceWhisper && parakeetCommand() != nil {
            do {
                return try await transcribeWithParakeet(wavPath, prefix: prefix, outputCsv: outputCsv, progress: progress)
            } catch {
                cxlog.warn("[transcriber] Parakeet failed (\(error.localizedDescription)) — falling back to whisper.cpp")
            }
        }
        return try await transcribeWithWhisper(wavPath, prefix: prefix, outputCsv: outputCsv, progress: progress)
    }

    /// `transcribe` as a `TranscribeFn`.
    public var transcribeFn: TranscribeFn {
        let me = self
        return { wav, out, progress, prefix, csv in
            try await me.transcribe(wav, outputDir: out, progress: progress, outputPrefix: prefix, outputCsv: csv)
        }
    }

    // MARK: Companion (gotcha #23)

    /// Can the companion transcript stand in for this session's own? Checked
    /// against CXNotes' own mic.wav. Never throws: a check that cannot run keeps
    /// the old behaviour (trust the companion) and says why.
    public func assessCompanion(segments: [CompanionSegment], provider: CompanionProvider,
                                manifest: JSONValue, sessionDir: String) -> CompanionDecision {
        let mic = manifest["tracks"]["mic"]
        guard mic.objectValue != nil, let file = mic["file"].stringValue, !file.isEmpty else {
            return CompanionDecision(decision: "companion", reason: "no mic track in this session", offsetSec: nil)
        }
        let micWav = join(sessionDir, file)
        let ownRegions = FS.exists(micWav) ? CompanionCoverage.speechRegionsFromWav(micWav) : nil
        let window = CompanionCoverage.offsetWindow(companionStartedAt: provider.startedAt,
                                                    recordingStartTime: manifest["startTime"].stringValue,
                                                    micTrim: mic["silenceTrimmed"])
        return CompanionCoverage.decideCompanionPath(segments: segments, micSilent: mic["silent"].truthy,
                                                     ownRegions: ownRegions, window: window)
    }

    /// The companion's meeting side plus CXNotes' own mic transcription, on the
    /// companion's clock, merged through the normal merger (labels, bleed
    /// suppression). If the own transcription fails, the companion transcript is
    /// used alone — a one-sided note beats none — and the manifest says so.
    public static func mergeCompanionWithOwnMic(segments: [CompanionSegment], provider: CompanionProvider,
                                                manifest: inout JSONValue, manifestPath: String, sessionDir: String,
                                                processedDir: String, outputDir: String, offsetSec: Double,
                                                progress: (@Sendable (Int) -> Void)?,
                                                transcribeImpl: TranscribeFn) async -> SessionTranscripts {
        var t = manifest["processing"]["transcription"]
        let micWav = join(sessionDir, manifest["tracks"]["mic"]["file"].stringValue ?? "")
        let ownPrefix = join(processedDir, "mic_own_transcript")
        do {
            cxlog.info("[Transcriber] Transcribing own mic track to fill the companion's mic side...")
            _ = try await transcribeImpl(micWav, outputDir, { p in progress?(Int(jsRound(Double(p) * 0.9))) }, ownPrefix, true)
            let own = try TranscriptMerger.parseCsvTranscript("\(ownPrefix).csv")

            let systemCsvPath = join(processedDir, "system_transcript.csv")
            let micCsvPath = join(processedDir, "mic_transcript.csv")
            let mergedPath = join(processedDir, "merged_transcript.txt")
            guard FS.writeText(CompanionTranscript.convertToCSV(segments, sourceFilter: "meeting"), to: systemCsvPath),
                  FS.writeText(CompanionTranscript.entriesToCSV(CompanionTranscript.shiftEntries(own, offsetSec: offsetSec)), to: micCsvPath) else {
                throw CXNotesError("could not write the companion CSVs in \(processedDir)")
            }
            let systemLabel = Summariser.label(manifest["tracks"]["system"]["label"], "Remote")
            let micLabel = Summariser.label(manifest["tracks"]["mic"]["label"], "Me")
            try TranscriptMerger.mergeTranscripts(systemCsvPath: systemCsvPath, micCsvPath: micCsvPath, outputPath: mergedPath,
                                                  systemLabel: systemLabel, micLabel: micLabel)
            t["system"] = .string(systemCsvPath)
            t["mic"] = .string(micCsvPath)
            t["merged"] = .string(mergedPath)
            t["source"] = .string("companion:\(provider.app)+own-mic")
            t["ownMicLines"] = .number(Double(own.count))
            cxlog.info("[Transcriber] Merged \(own.count) own mic line(s) with the companion's meeting side (offset \(jsNumber(offsetSec))s)")
        } catch {
            cxlog.error("[Transcriber] Own mic transcription failed (\(error.localizedDescription)) — using the companion transcript alone")
            CompanionTranscript.writeCompanionOutputs(segments, outputDir: processedDir)
            t["system"] = .string(join(processedDir, "system_transcript.csv"))
            t["mic"] = .string(join(processedDir, "mic_transcript.csv"))
            t["merged"] = .string(join(processedDir, "merged_transcript.txt"))
            t["source"] = .string("companion:\(provider.app)")
            var check = t["companionCheck"]
            check["decision"] = "companion"
            check["reason"] = .string("\(jsonDisplay(t["companionCheck"]["reason"])); own mic transcription failed: \(error.localizedDescription)")
            t["companionCheck"] = check
        }
        var processing = manifest["processing"]
        processing["transcription"] = t
        manifest["processing"] = processing
        JSONFile.write(manifest, to: manifestPath)
        progress?(100)
        return SessionTranscripts(systemTranscript: t["system"].stringValue, micTranscript: t["mic"].stringValue,
                                  mergedTranscript: t["merged"].stringValue ?? "")
    }

    // MARK: A dual-track session

    /// Transcribe both tracks and merge them into a speaker-labelled transcript
    /// (or use the companion's, when it really carries both sides).
    /// - Parameter transcribeImpl: the per-track transcriber; defaults to `transcribe`.
    public func transcribeSession(sessionDir: String, outputDir: String, progress: (@Sendable (Int) -> Void)? = nil,
                                  useSharedTranscript: Bool = true,
                                  transcribeImpl: TranscribeFn? = nil) async throws -> SessionTranscripts {
        let manifestPath = join(sessionDir, "manifest.json")
        guard FS.exists(manifestPath) else { throw CXNotesError("Session manifest not found: \(manifestPath)") }
        guard var manifest = JSONFile.read(manifestPath), manifest.objectValue != nil else {
            throw CXNotesError("Session manifest is not valid JSON: \(manifestPath)")
        }
        let sessionId = manifest["sessionId"].stringValue ?? jsonDisplayOrUndefined(manifest["sessionId"])
        let processedDir = join(outputDir, "processed", "\(sessionId)_session")
        FS.mkdirp(processedDir)
        let perTrack = transcribeImpl ?? transcribeFn

        func setTranscription(_ key: String, _ value: JSONValue) {
            var processing = manifest["processing"].objectValue != nil ? manifest["processing"] : .object([:])
            var t = processing["transcription"].objectValue != nil ? processing["transcription"] : .object([:])
            t[key] = value
            processing["transcription"] = t
            manifest["processing"] = processing
        }

        // Companion mode — use Meeting Copilot's shared transcript if it really
        // carries both sides, checked against CXNotes' own mic.wav first: on
        // 2026-09-25 the companion's mic had died and its transcript held only
        // the other side, while mic.wav held every word the user said.
        var companionCheck: CompanionDecision?
        if useSharedTranscript, let provider = companion.checkForProvider() {
            let segments = CompanionTranscript.readSharedTranscript(provider.transcriptFile)
            if !segments.isEmpty {
                let earliest = segments.map(\.timestamp).min() ?? 0
                let latest = segments.map(\.endSec).max() ?? 0
                cxlog.info("[Transcriber] Companion transcript from \(provider.app): \(segments.count) segments (\(jsNumber(jsRound(earliest)))s – \(jsNumber(jsRound(latest)))s)")

                let check = assessCompanion(segments: segments, provider: provider, manifest: manifest, sessionDir: sessionDir)
                companionCheck = check
                cxlog.info("[Transcriber] Companion check: \(check.decision) — \(check.reason)\(check.offsetSec.map { " (offset \(jsNumber($0))s)" } ?? "")")
                setTranscription("companionCheck", check.json)

                if check.decision == "companion" {
                    CompanionTranscript.writeCompanionOutputs(segments, outputDir: processedDir)
                    setTranscription("system", .string(join(processedDir, "system_transcript.csv")))
                    setTranscription("mic", .string(join(processedDir, "mic_transcript.csv")))
                    setTranscription("merged", .string(join(processedDir, "merged_transcript.txt")))
                    setTranscription("source", .string("companion:\(provider.app)"))
                    JSONFile.write(manifest, to: manifestPath)
                    progress?(100)
                    let t = manifest["processing"]["transcription"]
                    return SessionTranscripts(systemTranscript: t["system"].stringValue, micTranscript: t["mic"].stringValue,
                                              mergedTranscript: t["merged"].stringValue ?? "")
                }
                if check.decision == "companion+own-mic" {
                    return await Self.mergeCompanionWithOwnMic(
                        segments: segments, provider: provider, manifest: &manifest, manifestPath: manifestPath,
                        sessionDir: sessionDir, processedDir: processedDir, outputDir: outputDir,
                        offsetSec: check.offsetSec ?? 0, progress: progress, transcribeImpl: perTrack)
                }
                // 'own': fall through to CXNotes' own two-track transcription.
            } else {
                cxlog.info("[Transcriber] Companion transcript empty, falling back to whisper")
            }
        }

        // Trust actual file content over manifest status (it may be stale from
        // an unclean shutdown).
        let systemWav = join(sessionDir, manifest["tracks"]["system"]["file"].stringValue ?? "")
        let micWav = join(sessionDir, manifest["tracks"]["mic"]["file"].stringValue ?? "")
        let systemUsable = !(manifest["tracks"]["system"]["file"].stringValue ?? "").isEmpty && (FS.size(systemWav) ?? 0) > 44
        let micUsable = !(manifest["tracks"]["mic"]["file"].stringValue ?? "").isEmpty && (FS.size(micWav) ?? 0) > 44

        // Defensive: lazy-create processing.transcription so the assignments
        // below never reject an otherwise-successful transcription + merge.
        if manifest["processing"]["transcription"].objectValue == nil {
            var processing = manifest["processing"].objectValue != nil ? manifest["processing"] : .object([:])
            processing["transcription"] = .object([:])
            manifest["processing"] = processing
        }

        // Both tracks in parallel (0-90%): report max(system, mic) × 0.9.
        let combined = CombinedProgress(progress)
        async let systemResult: Result<String, Error>? = systemUsable ? Self.capture {
            cxlog.info("Transcribing system track...")
            return try await perTrack(systemWav, outputDir, { combined.update(system: $0) }, join(processedDir, "system_transcript"), true)
        } : nil
        async let micResult: Result<String, Error>? = micUsable ? Self.capture {
            cxlog.info("Transcribing mic track...")
            return try await perTrack(micWav, outputDir, { combined.update(mic: $0) }, join(processedDir, "mic_transcript"), true)
        } : nil
        let (sys, mic) = await (systemResult, micResult)

        var systemTranscript: String?, micTranscript: String?
        var systemCsvPath: String?, micCsvPath: String?
        switch sys {
        case .success(let path)?:
            systemTranscript = path
            systemCsvPath = "\(join(processedDir, "system_transcript")).csv"
            setTranscription("system", .string(path))
        case .failure(let e)?: cxlog.error("System track transcription failed: \(e.localizedDescription)")
        case nil: break
        }
        switch mic {
        case .success(let path)?:
            micTranscript = path
            micCsvPath = "\(join(processedDir, "mic_transcript")).csv"
            setTranscription("mic", .string(path))
        case .failure(let e)?: cxlog.error("Mic track transcription failed: \(e.localizedDescription)")
        case nil: break
        }

        progress?(90)
        cxlog.info("Merging transcripts...")
        let mergedPath = join(processedDir, "merged_transcript.txt")
        let systemLabel = Summariser.label(manifest["tracks"]["system"]["label"], "Remote")
        let micLabel = Summariser.label(manifest["tracks"]["mic"]["label"], "Me")
        do {
            try TranscriptMerger.mergeTranscripts(systemCsvPath: systemCsvPath, micCsvPath: micCsvPath, outputPath: mergedPath,
                                                  systemLabel: systemLabel, micLabel: micLabel)
        } catch {
            throw CXNotesError("Failed to merge transcripts: \(error.localizedDescription)")
        }
        setTranscription("merged", .string(mergedPath))
        if companionCheck != nil { setTranscription("source", "own") }

        JSONFile.write(manifest, to: manifestPath)
        progress?(100)
        return SessionTranscripts(systemTranscript: systemTranscript, micTranscript: micTranscript, mergedTranscript: mergedPath)
    }

    static func capture(_ body: () async throws -> String) async -> Result<String, Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    final class CombinedProgress: @unchecked Sendable {
        private let lock = NSLock()
        private var system = 0, mic = 0
        private let callback: (@Sendable (Int) -> Void)?
        init(_ callback: (@Sendable (Int) -> Void)?) { self.callback = callback }
        func update(system s: Int? = nil, mic m: Int? = nil) {
            lock.lock()
            if let s { system = s }
            if let m { mic = m }
            let value = Int(jsRound(Double(max(system, mic)) * 0.9))
            lock.unlock()
            callback?(value)
        }
    }
}

/// `${x}` for a JSON value where a missing key reads as JS `undefined`.
func jsonDisplayOrUndefined(_ v: JSONValue) -> String {
    v.isNull ? "undefined" : jsonDisplay(v)
}
