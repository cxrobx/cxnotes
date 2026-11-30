import CXNotesKit
import Foundation

// Ports of `services/watchProcessor.js` and `services/watchDiagnostics.js`
// (gotcha #25). The HTTP receiver (`watchReceiver.js`) stays in Node for now;
// this is the processing job it runs per upload.
//
// One mono room recording: never invent speaker identities or dual-track
// labels. ffmpeg → 16 kHz mono WAV → transcribe → single-track summary →
// export to the vault's `Inbox` (deliberately conservative: no client routing
// from unverified voices), with `export.json` so a retry reuses the same note.
//
// Public surface:
//   WatchRecord, WatchProcessingResult, WatchDependencies
//   WatchProcessor.processWatchRecording(directory:record:deps:) async throws -> WatchProcessingResult
//   WatchProcessor.convertWithFfmpeg(source:output:) async throws
//   WatchDiagnostics.readTransferDiagnostics(_ header: String?) -> JSONValue?
//   WatchDiagnostics.stages

public struct WatchRecord: Sendable {
    /// ISO recording start.
    public var startedAt: String
    public init(startedAt: String) { self.startedAt = startedAt }
}

public struct WatchProcessingResult: Sendable {
    public let transcript: String
    public let summary: String
    public let exported: String?
}

public struct WatchDependencies {
    /// `(stage, "started" | "complete" | "failed")`.
    public var onStage: ((String, String) -> Void)?
    public var convert: (String, String) async throws -> Void
    /// `(wav, directory, prefix)` → transcript path.
    public var transcribe: (String, String, String) async throws -> String
    /// Read fresh per job: respect the desktop's strict-local preference (invariant #19).
    public var readOptions: () -> LLMOptions
    public var readProfile: () -> VaultProfile
    /// `(transcript, options)` → notes path.
    public var generateNotes: (String, LLMOptions) async throws -> String
    public var resolveVault: () -> String?
    public var exportNotes: (String, String?, ExportOptions, VaultProfile) throws -> String?

    public init(onStage: ((String, String) -> Void)? = nil,
                convert: @escaping (String, String) async throws -> Void = WatchProcessor.convertWithFfmpeg,
                transcribe: @escaping (String, String, String) async throws -> String = { wav, dir, prefix in
                    try await Transcriber().transcribe(wav, outputDir: dir, outputPrefix: prefix)
                },
                readOptions: @escaping () -> LLMOptions = { LLMOptions.readStored() },
                readProfile: @escaping () -> VaultProfile = { VaultProfile.readStored().profile },
                generateNotes: @escaping (String, LLMOptions) async throws -> String = { transcript, options in
                    try await Summariser().generateNotes(transcriptPath: transcript, options: options)
                },
                resolveVault: @escaping () -> String? = {
                    VaultLocator.resolveForScript(preferPaths: [AppPaths.default.legacyVaultDirectory])
                },
                exportNotes: @escaping (String, String?, ExportOptions, VaultProfile) throws -> String? = { notes, vault, options, profile in
                    try NoteNaming.exportNotesToObsidian(notesPath: notes, vaultDir: vault, options: options, profile: profile)
                }) {
        self.onStage = onStage; self.convert = convert; self.transcribe = transcribe
        self.readOptions = readOptions; self.readProfile = readProfile; self.generateNotes = generateNotes
        self.resolveVault = resolveVault; self.exportNotes = exportNotes
    }
}

public enum WatchProcessor {
    /// ffmpeg → 16 kHz mono PCM16, five-minute limit, as the JS did.
    public static func convertWithFfmpeg(source: String, output: String) async throws {
        guard let ffmpeg = BinaryResolver.resolveCached("ffmpeg") else {
            throw CXNotesError("Install ffmpeg to process watch audio.")
        }
        let outcome = await CommandRunners.live(CommandInvocation(
            executable: ffmpeg,
            arguments: ["-nostdin", "-v", "error", "-y", "-i", source, "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", output],
            environment: BinaryResolver.childEnvironment(), timeout: 5 * 60))
        if outcome.launchError != nil || outcome.timedOut || outcome.exitCode != 0 {
            throw CXNotesError("Audio conversion failed.")
        }
    }

    /// `YYYY-MM-DD_HH-MM-SS` in local time; the prefix preserves the recording
    /// date through the existing summariser's SESSION_STAMP.
    static func stamp(_ startedAt: String) -> String {
        guard let when = jsParseDate(startedAt) else { return "NaN-NaN-NaN_NaN-NaN-NaN" }
        let c = localComponents(when)
        return "\(c.year ?? 0)-\(pad2(c.month ?? 0))-\(pad2(c.day ?? 0))_\(pad2(c.hour ?? 0))-\(pad2(c.minute ?? 0))-\(pad2(c.second ?? 0))"
    }

    public static func processWatchRecording(directory: String, record: WatchRecord,
                                             deps: WatchDependencies = WatchDependencies()) async throws -> WatchProcessingResult {
        func stage<T>(_ name: String, _ operation: () async throws -> T) async throws -> T {
            deps.onStage?(name, "started")
            do {
                let result = try await operation()
                deps.onStage?(name, "complete")
                return result
            } catch {
                deps.onStage?(name, "failed")
                throw error
            }
        }

        let wav = join(directory, "audio.wav")
        let prefix = join(directory, "\(stamp(record.startedAt))_session_transcript")
        try await stage("conversion") { try await deps.convert(join(directory, "audio.m4a"), wav) }
        let transcript = try await stage("transcription") { try await deps.transcribe(wav, directory, prefix) }
        let options = deps.readOptions()
        // The profile is passed to the export explicitly rather than set globally.
        let profile = deps.readProfile()
        let summary = try await stage("summarisation") { try await deps.generateNotes(transcript, options) }
        let vault = deps.resolveVault()
        // Save the export path before marking the job complete so retries reuse it.
        let exportState = join(directory, "export.json")
        let previous = FS.exists(exportState) ? JSONFile.read(exportState)?["path"].stringValue : nil
        let exported = try await stage("export") {
            try deps.exportNotes(summary, vault, ExportOptions(title: "Watch conversation", startTime: record.startedAt,
                                                               existingPath: previous, subdirectory: "Inbox"), profile)
        }
        guard JSONFile.write(["path": exported.map(JSONValue.string) ?? .null], to: exportState, mode: 0o600) else {
            throw CXNotesError("Could not write \(exportState)")
        }
        return WatchProcessingResult(transcript: transcript, summary: summary, exported: exported)
    }
}

/// Best-effort transfer metadata from the `x-cxnotes-diagnostics` header.
/// Never copies arbitrary client fields, error messages, paths or transcript
/// content, and is never grounds for rejecting retained audio.
public enum WatchDiagnostics {
    static let dateFields = ["savedAt", "watchTransferQueuedAt", "watchTransferFinishedAt",
                             "phoneReceivedAt", "firstUploadEnqueuedAt", "lastUploadEnqueuedAt",
                             "lastConnectivityWaitAt", "lastUploadFinishedAt", "uploadAcknowledgedAt"]
    static let numberFields = ["watchTransferErrorCode", "uploadAttempts", "lastUploadHTTPStatus", "lastUploadErrorCode"]
    public static let stages: Set<String> = ["conversion", "transcription", "summarisation", "export"]

    public static func readTransferDiagnostics(_ header: String?) -> JSONValue? {
        guard let header, header.jsLength <= 4096, RX.test(#"^[A-Za-z0-9+/]+={0,2}$"#, header) else { return nil }
        // Node's base64 decoder tolerates missing padding; pad before decoding.
        let padded = header + String(repeating: "=", count: (4 - header.count % 4) % 4)
        guard let data = Data(base64Encoded: padded.replacingOccurrences(of: "===", with: "")) ?? Data(base64Encoded: padded),
              let value = try? JSONValue.parse(data), let object = value.objectValue else { return nil }
        var safe: [String: JSONValue] = [:]
        for key in dateFields {
            if let s = object[key]?.stringValue, s.jsLength <= 32, let d = jsParseDate(s) { safe[key] = .string(jsISOString(d)) }
        }
        for key in numberFields {
            if let n = object[key]?.doubleValue, n == n.rounded(), abs(n) <= 1_000_000 { safe[key] = .number(n) }
        }
        return safe.isEmpty ? nil : .object(safe)
    }
}
