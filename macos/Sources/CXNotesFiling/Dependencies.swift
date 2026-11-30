import Foundation
import CXNotesKit

/// The judgement calls inside the dependency check — port of
/// `services/dependencies.js`. The probing (resolving binaries, asking SCK for
/// permission, enumerating mics) stays in the app; what the findings MEAN lives
/// here, pure and testable.
public enum Dependencies {
    /// Order the summary and the dialog both list dependencies in.
    public static let rows: [(key: String, label: String)] = [
        ("sox", "sox (audio recording)"),
        ("transcription", "Transcription (Parakeet / whisper.cpp)"),
        ("codex", "AI Summarisation (Codex/Claude)"),
        ("mic", "Microphone (dual-track)"),
    ]

    /// What the probes found. `codex` means "some summariser is installed"
    /// (`resolveSummariser(...).ok`), the legacy key name the rows keep.
    public struct Status: Equatable, Sendable {
        public var sox: Bool
        public var systemAudio: Bool
        public var parakeet: Bool
        public var whisper: Bool
        public var codex: Bool
        public var mic: Bool
        public init(sox: Bool = false, systemAudio: Bool = false, parakeet: Bool = false, whisper: Bool = false,
                    codex: Bool = false, mic: Bool = false) {
            self.sox = sox; self.systemAudio = systemAudio; self.parakeet = parakeet
            self.whisper = whisper; self.codex = codex; self.mic = mic
        }
    }

    public struct Transcription: Equatable, Sendable { public let ok: Bool; public let detail: String }

    /// Parakeet (via uv) is the default, whisper.cpp only the fallback; either
    /// present means transcription works (gotcha #18 — counting whisper alone
    /// nagged every Parakeet-only machine with "Setup Required").
    public static func resolveTranscription(parakeet: Bool, whisper: Bool) -> Transcription {
        let detail: String
        if parakeet && whisper { detail = "Parakeet, whisper.cpp fallback ready" }
        else if parakeet { detail = "Parakeet" }
        else if whisper { detail = "whisper.cpp only — uv missing, so no Parakeet" }
        else { detail = "no backend" }
        return Transcription(ok: parakeet || whisper, detail: detail)
    }

    public struct SystemAudio: Equatable, Sendable {
        public let ok: Bool
        public let method: String?
        public let reason: String
    }

    /// ScreenCaptureKit is the ONE route (invariant #1; the BlackHole fallback is
    /// gone, gotcha #2). The two negative cases have different fixes, so they
    /// are reported apart.
    public static func resolveSystemAudio(sckAvailable: Bool, sckPermitted: Bool?) -> SystemAudio {
        if sckAvailable && sckPermitted == true {
            return SystemAudio(ok: true, method: "sck", reason: "ScreenCaptureKit available and permitted")
        }
        if sckAvailable && sckPermitted == false {
            return SystemAudio(ok: false, method: nil, reason: "Screen Recording permission not granted")
        }
        return SystemAudio(ok: false, method: nil, reason: "ScreenCaptureKit unavailable (requires macOS 13+)")
    }

    public struct Microphone: Equatable, Sendable {
        public let ok: Bool
        public let required: Bool
        public let detail: String
    }

    /// System-only mode has no microphone to be missing.
    public static func resolveMicrophone(mode: String, configuredDevice: String?, deviceVerifies: Bool,
                                         defaultDeviceName: String?) -> Microphone {
        if mode != "dual" { return Microphone(ok: true, required: false, detail: "not needed in system-only mode") }
        if let configured = configuredDevice, !configured.isEmpty {
            return Microphone(ok: deviceVerifies, required: true,
                              detail: "Mic device \"\(configured)\": \(deviceVerifies ? "available" : "not found")")
        }
        return Microphone(ok: defaultDeviceName != nil, required: true,
                          detail: "Default mic: \(defaultDeviceName ?? "none found")")
    }

    public struct Summariser: Equatable, Sendable {
        public let ok: Bool
        public let provider: String?
        public let label: String?
    }

    /// Judged across EVERY registered provider (an Ollama-only machine summarises fine).
    public static func resolveSummariser(_ available: [String: Bool]) -> Summariser {
        let id = LLMProviders.autoOrder.first { available[$0] == true }
        return Summariser(ok: id != nil, provider: id, label: id.flatMap { LLMProviders.all[$0]?.label })
    }

    /// The OK / MISSING block logged after every check.
    public static func summariseToConsole(_ status: Status) -> String {
        let t = resolveTranscription(parakeet: status.parakeet, whisper: status.whisper)
        return [
            "=== Dependency Check Summary ===",
            "sox:           \(status.sox ? "OK" : "MISSING")",
            "system audio:  \(status.systemAudio ? "OK" : "MISSING")",
            "transcription: \(t.ok ? "OK (\(t.detail))" : "MISSING")",
            "ai summary:    \(status.codex ? "OK" : "MISSING")",
            "mic:           \(status.mic ? "OK" : "MISSING")",
            "================================",
        ].joined(separator: "\n")
    }

    public struct Dialog: Equatable, Sendable {
        public let type: String
        public let title: String
        public let message: String
        public let detail: String
        public let buttons: [String]
        public let canRunSetup: Bool
        public let allReady: Bool
    }

    /// The "Check Dependencies" dialog, as a descriptor. Setup installs sox and a
    /// transcriber but CANNOT install an AI CLI (separate subscriptions), so a
    /// summariser-only gap never offers "Run Setup".
    public static func describeDependencyStatus(_ status: Status, providerInstallLines: String) -> Dialog {
        let t = resolveTranscription(parakeet: status.parakeet, whisper: status.whisper)
        let rowStatus: [String: Bool] = ["sox": status.sox, "transcription": t.ok, "codex": status.codex, "mic": status.mic]
        let rowText = rows.map { "\(rowStatus[$0.key] == true ? "OK" : "MISSING") \($0.label)" }.joined(separator: "\n")
        let allReady = rows.allSatisfy { rowStatus[$0.key] == true }
        let canRunSetup = !status.sox || !t.ok

        let advice: String
        if allReady {
            advice = "All dependencies installed!"
        } else {
            // One line per missing item, each naming ITS fix.
            var fixes: [String] = []
            if !status.sox { fixes.append("sox: brew install sox") }
            if !t.ok { fixes.append("Transcription: brew install uv (Parakeet), or Run Setup for the whisper.cpp fallback") }
            if !status.codex { fixes.append("AI summarisation needs one of these CLIs:\n\(providerInstallLines)") }
            if !status.mic { fixes.append("Microphone: none found — plug one in or pick a device in Settings > Recording") }
            advice = fixes.joined(separator: "\n\n")
        }
        return Dialog(type: allReady ? "info" : "warning", title: "Dependency Status", message: "CXNotes Dependencies",
                      detail: "Dependencies Status:\n\n\(rowText)\n\n\(advice)",
                      buttons: canRunSetup ? ["Run Setup", "OK"] : ["OK"], canRunSetup: canRunSetup, allReady: allReady)
    }

    /// The shell command that runs setup on THIS install (gotcha #18). A packaged
    /// app runs the bundled `setup-packaged.sh` via `bash` (no execute bit, so
    /// nothing writes into the signed bundle); a dev checkout runs the repo's
    /// `setup.sh` exactly as before.
    public static func resolveSetupCommand(isPackaged: Bool, repoDir: String, resourcesPath: String) -> String {
        if isPackaged { return "bash \"\(join(resourcesPath, "setup-packaged.sh"))\"" }
        return "cd \"\(repoDir)\" && chmod +x setup.sh && ./setup.sh"
    }

    /// The AppleScript that opens Terminal on the setup command (interactive:
    /// the user should watch long installs). Known limitation preserved: a path
    /// containing a single quote breaks the interpolation.
    public static func buildSetupTerminalScript(_ shellCommand: String) -> String {
        let quoted = shellCommand.replacingOccurrences(of: "\"", with: "\\\"")
        return "\n      tell application \"Terminal\"\n        activate\n        do script \"\(quoted)\"\n      end tell\n    "
    }

    public static func setupFallbackMessage(_ shellCommand: String) -> String {
        "Failed to open Terminal.\n\nPlease run manually:\n\(shellCommand)"
    }
}
