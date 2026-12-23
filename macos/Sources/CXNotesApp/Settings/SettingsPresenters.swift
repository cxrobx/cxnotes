import Foundation
import CXNotesKit

/// Pure presentation helpers for the settings window — the port of
/// `renderer/presenters.js` plus the string-building halves of `app.js`
/// (`renderVaultStatus`, `renderLlmProviderStatus`, `renderStartupLaunch`,
/// `applyCalendarPermissionState`, `updateStatusIcon`, `updateMeter`, the
/// preflight list, the mic-device filter).
///
/// Nothing in here touches AppKit, SwiftUI or the backend: everything a
/// presenter needs is passed in, so every rule here is an XCTest case.
///
/// Public surface: `SettingsPresenters` (static functions) and the small value
/// types it returns (`RecordingRow`, `RecordingBadge`, `RecordingAction`,
/// `ToastKind`, `FieldNote`, `PreflightCheck`, `LLMProviderInfo`,
/// `InputDevice`, `CalendarPermissionView`, `DependencyStatus`).
///
/// Not ported: `escapeHtml`, `badge()`, `renderRecordingItem` and
/// `renderToast` built HTML strings for `innerHTML`. SwiftUI `Text` never
/// interprets markup, so the escaping they existed for has nothing to guard;
/// the DATA they rendered (badges, actions, toast kinds) is ported in full.

// MARK: - Recording rows

/// One row of `files:list`, read loosely: the Electron row shape, with the
/// fields `presenters.js` read.
public struct RecordingRow: Equatable, Identifiable {
    public var filename: String
    public var filepath: String
    public var size: Double
    public var created: Date?
    public var isDualTrack: Bool
    public var transcribed: Bool
    public var summarised: Bool
    public var canResummarise: Bool
    /// The poison reason (gotcha #12). JS carried a string; a bare `true`
    /// still counts as failed, with no title to show.
    public var summaryFailed: String?
    public var summaryFailedFlag: Bool
    public var systemSilent: Bool
    public var processingError: String?

    public var id: String { filepath.isEmpty ? filename : filepath }

    public init(filename: String, filepath: String, size: Double = 0, created: Date? = nil,
                isDualTrack: Bool = false, transcribed: Bool = false, summarised: Bool = false,
                canResummarise: Bool = false, summaryFailed: String? = nil, summaryFailedFlag: Bool = false,
                systemSilent: Bool = false, processingError: String? = nil) {
        self.filename = filename; self.filepath = filepath; self.size = size; self.created = created
        self.isDualTrack = isDualTrack; self.transcribed = transcribed; self.summarised = summarised
        self.canResummarise = canResummarise; self.summaryFailed = summaryFailed
        self.summaryFailedFlag = summaryFailedFlag || (summaryFailed?.isEmpty == false)
        self.systemSilent = systemSilent; self.processingError = processingError
    }

    /// Parse one `files:list` element. JS-truthiness throughout, as the
    /// renderer read it. `created` may be an ISO-8601 string or epoch ms.
    public init(json: JSONValue) {
        let failed = json["summaryFailed"]
        self.init(filename: json["filename"].stringValue ?? "",
                  filepath: json["filepath"].stringValue ?? "",
                  size: json["size"].doubleValue ?? 0,
                  created: SettingsPresenters.parseDate(json["created"]),
                  isDualTrack: json["isDualTrack"].truthy,
                  transcribed: json["transcribed"].truthy,
                  summarised: json["summarised"].truthy,
                  canResummarise: json["canResummarise"].truthy,
                  summaryFailed: failed.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                  summaryFailedFlag: failed.truthy,
                  systemSilent: json["systemSilent"].truthy,
                  processingError: json["processingError"].stringValue.flatMap { $0.isEmpty ? nil : $0 })
    }
}

public enum BadgeStyle: String, Equatable { case success, warning, error, processing }

public struct RecordingBadge: Equatable {
    public var kind: String
    public var style: BadgeStyle
    public var text: String
    public var title: String?
}

public struct RecordingAction: Equatable {
    public var kind: String
    public var id: String
    public var title: String
    /// SF Symbol standing in for the renderer's emoji glyph.
    public var symbol: String
    public var danger: Bool
}

// MARK: - Toasts

public struct ToastKind: Equatable {
    public var icon: String
    public var title: String
    /// Milliseconds, as in `TOAST_KINDS`.
    public var duration: Int
}

// MARK: - Field notes and status

/// A one-line note under a field; `isWarning` maps to `.is-warning`.
public struct FieldNote: Equatable {
    public var text: String
    public var isWarning: Bool
    public init(_ text: String, isWarning: Bool = false) { self.text = text; self.isWarning = isWarning }
}

public struct PreflightCheck: Equatable, Identifiable {
    public var name: String
    public var pass: Bool
    public var message: String
    public var id: String { name + message }
}

/// One entry of `settings:get` → `llmProviders` (main's `describeProviders()`).
/// The renderer never names a provider itself (invariant #19).
public struct LLMProviderInfo: Equatable, Identifiable {
    public var id: String
    public var label: String
    public var kind: String
    public var defaultModel: String
    public var install: String
    public var available: Bool

    public init(id: String, label: String, kind: String = "", defaultModel: String = "",
                install: String = "", available: Bool = false) {
        self.id = id; self.label = label; self.kind = kind; self.defaultModel = defaultModel
        self.install = install; self.available = available
    }

    public init?(json: JSONValue) {
        guard let id = json["id"].stringValue else { return nil }
        self.init(id: id, label: json["label"].stringValue ?? id, kind: json["kind"].stringValue ?? "",
                  defaultModel: json["defaultModel"].stringValue ?? "", install: json["install"].stringValue ?? "",
                  available: json["available"].truthy)
    }
}

public struct InputDevice: Equatable, Identifiable {
    public var name: String
    public var channels: Int
    public var isDefault: Bool
    public var id: String { name }
}

public struct CalendarPermissionView: Equatable {
    public var label: String
    public var showRequest: Bool
    public var showPrivacy: Bool
}

/// `updateStatusIcon`'s three states: null/undefined → loading, true → ready,
/// anything else → error.
public enum DependencyStatus: Equatable {
    case loading, ready, error
    public var accessibilityLabel: String {
        switch self {
        case .loading: return "Checking"
        case .ready: return "Available"
        case .error: return "Unavailable"
        }
    }
}

public enum MeterLevel: Equatable { case normal, medium, hot }

// MARK: - Presenters

public enum SettingsPresenters {
    /// Byte units used in the settings window (shorter than the tray's).
    public static let fileSizeUnits = ["B", "KB", "MB", "GB"]

    /// Human-readable file size, to two decimal places. The unit index is
    /// clamped, so an implausible size reads as a large number of gigabytes
    /// rather than `1.2 undefined`.
    public static func formatFileSize(_ bytes: Double) -> String {
        if bytes == 0 || !bytes.isFinite { return "0 \(fileSizeUnits[0])" }
        let magnitude = Int(floor(log(bytes) / log(1024)))
        let unit = min(max(magnitude, 0), fileSizeUnits.count - 1)
        let value = (bytes / pow(1024, Double(unit)) * 100).rounded() / 100
        return "\(jsNumberText(value)) \(fileSizeUnits[unit])"
    }

    /// JS `String(number)` for the values this window prints.
    static func jsNumberText(_ n: Double) -> String {
        if n.rounded() == n, abs(n) < 1e15 { return String(Int(n)) }
        var s = String(format: "%.10g", n)
        if s.contains(".") { while s.hasSuffix("0") { s.removeLast() } }
        return s
    }

    /// Is this row the one currently being processed?
    ///
    /// The path match is deliberately loose in one direction: a session is
    /// identified by its directory, but progress events can carry a path to a
    /// file inside it, so a filename containment check backs up the exact match.
    public static func isRowProcessing(_ rec: RecordingRow, _ currentProcessingPath: String?) -> Bool {
        guard let current = currentProcessingPath, !current.isEmpty else { return false }
        if rec.filepath == current { return true }
        return !rec.filepath.isEmpty && !rec.filename.isEmpty && current.contains(rec.filename)
    }

    /// Every badge a row should carry, in display order.
    ///
    /// The rule worth stating: a poisoned summary is NOT shown as "Summarised"
    /// — it would otherwise read as finished work, which is exactly how the
    /// original incident stayed invisible (gotcha #12).
    public static func recordingBadges(_ rec: RecordingRow, isProcessing: Bool) -> [RecordingBadge] {
        var badges: [RecordingBadge] = []

        // No "Dual Track" badge. Dual is the default, so effectively every row
        // had one and it distinguished nothing. `isDualTrack` still decides
        // which action buttons a row offers (see recordingActions).
        if isProcessing {
            badges.append(RecordingBadge(kind: "processing", style: .processing, text: "Processing…"))
        } else if rec.transcribed {
            badges.append(RecordingBadge(kind: "transcribed", style: .success, text: "Transcribed"))
        } else {
            badges.append(RecordingBadge(kind: "untranscribed", style: .warning, text: "Not transcribed"))
        }

        if rec.summarised && !rec.summaryFailedFlag {
            badges.append(RecordingBadge(kind: "summarised", style: .success, text: "Summarised"))
        }
        if rec.summaryFailedFlag {
            badges.append(RecordingBadge(kind: "summary-failed", style: .error, text: "Summary failed",
                                         title: rec.summaryFailed))
        }
        // A silent system track fails nothing: it transcribes, summarises and
        // files like any other recording, so without its own badge the row is
        // indistinguishable from a complete one (gotcha #16).
        if rec.systemSilent {
            badges.append(RecordingBadge(
                kind: "system-silent", style: .error, text: "No system audio",
                title: "The system track recorded digital silence — this note only has your side of the conversation."))
        }
        if let err = rec.processingError {
            badges.append(RecordingBadge(kind: "error", style: .error, text: "Failed", title: err))
        }
        return badges
    }

    /// Which action buttons a row offers.
    ///
    /// Reprocess is offered for ANY session, not only a failed one — the
    /// failure that prompted the feature left no error behind, so gating on one
    /// made the broken note unrecoverable from the UI. Re-summarise appears
    /// only when a transcript survives to summarise from.
    public static func recordingActions(_ rec: RecordingRow, index: Int) -> [RecordingAction] {
        var actions = [RecordingAction(kind: "open", id: "open-\(index)", title: "Open file",
                                       symbol: "folder", danger: false)]
        if !rec.transcribed {
            actions.append(RecordingAction(kind: "process", id: "process-\(index)", title: "Process recording",
                                           symbol: "gearshape", danger: false))
        }
        if rec.isDualTrack && rec.canResummarise {
            actions.append(RecordingAction(kind: "resummarise", id: "resummarise-\(index)",
                                           title: "Regenerate notes from the existing transcript (fast)",
                                           symbol: "sparkles", danger: false))
        }
        if rec.isDualTrack {
            actions.append(RecordingAction(kind: "reprocess", id: "reprocess-\(index)",
                                           title: "Full reprocess: re-transcribe and re-summarise (slow)",
                                           symbol: "arrow.triangle.2.circlepath", danger: false))
        }
        actions.append(RecordingAction(kind: "delete", id: "delete-\(index)", title: "Delete",
                                       symbol: "trash", danger: true))
        return actions
    }

    /// The row's date line: `toLocaleDateString() toLocaleTimeString()`.
    public static func recordingDateText(_ date: Date?) -> String {
        guard let date else { return "" }
        let d = DateFormatter(); d.dateStyle = .short; d.timeStyle = .medium
        return d.string(from: date)
    }

    /// Toast kinds: how each severity looks and how long it lingers. Errors stay
    /// longer than everything else because they are the one kind you may need
    /// to read twice, or copy out of.
    public static let toastKinds: [String: ToastKind] = [
        "success": ToastKind(icon: "\u{2705}", title: "Success", duration: 4000),
        "error": ToastKind(icon: "\u{274C}", title: "Error", duration: 6000),
        "warning": ToastKind(icon: "\u{26A0}\u{FE0F}", title: "Warning", duration: 4000),
        "info": ToastKind(icon: "\u{2139}\u{FE0F}", title: "Info", duration: 4000),
    ]

    /// Fall back to `info` rather than rendering nothing for an unknown kind.
    public static func toastKind(_ type: String) -> ToastKind { toastKinds[type] ?? toastKinds["info"]! }

    /// How long a toast waits after being asked to leave, matching the CSS.
    public static let toastExitMs = 300

    // MARK: app.js renderers

    /// `renderVaultStatus`: three states, because they need three different
    /// responses — no vault (fine), a folder that isn't an Obsidian vault
    /// (allowed, but Obsidian won't open the notes), and a healthy vault.
    /// Missing is only a warning: the export creates the directory.
    public static func vaultStatusNote(_ status: JSONValue?) -> FieldNote {
        guard let status, status["path"].truthy else {
            return FieldNote("No vault set — notes are saved in the recordings folder only.")
        }
        if !status["exists"].truthy {
            return FieldNote("That folder does not exist yet — it will be created on the first export.", isWarning: true)
        }
        if !status["isObsidianVault"].truthy {
            return FieldNote("No .obsidian folder here — notes will export, but Obsidian will not open them.",
                             isWarning: true)
        }
        return FieldNote("Obsidian vault detected.")
    }

    public static func providers(from settings: JSONValue) -> [LLMProviderInfo] {
        (settings["llmProviders"].arrayValue ?? []).compactMap(LLMProviderInfo.init(json:))
    }

    /// The select's options: Automatic first, labelled with the installed
    /// chain, then one per provider marked when not installed.
    public static func providerOptions(_ providers: [LLMProviderInfo]) -> [(value: String, label: String)] {
        let chain = providers.filter(\.available).map(\.label).joined(separator: " → ")
        var options = [(value: "auto", label: chain.isEmpty ? "Automatic (none installed)" : "Automatic (\(chain))")]
        for p in providers {
            options.append((value: p.id, label: "\(p.label)\(p.available ? "" : " — not installed")"))
        }
        return options
    }

    /// `renderLlmProviderStatus`: what the current choice actually means,
    /// including a provider that is not installed and a choice that sends the
    /// transcript to an account. `nil` = the field note stays as it was
    /// (an unknown id, exactly as the JS returned early).
    public static func llmProviderStatus(choice: String, strict: Bool, providers: [LLMProviderInfo]) -> FieldNote? {
        if choice == "auto" {
            let installed = providers.filter(\.available)
            if installed.isEmpty {
                return FieldNote("No provider installed — recordings still transcribe, but no summary is written.",
                                 isWarning: true)
            }
            return FieldNote("Tries \(installed.map(\.label).joined(separator: ", then ")).")
        }
        guard let provider = providers.first(where: { $0.id == choice }) else { return nil }
        if !provider.available {
            return FieldNote("\(provider.label) is not installed. \(provider.install)", isWarning: true)
        }
        let others = providers.filter { $0.id != choice && $0.available }.map(\.label)
        let privacy = provider.kind == "local"
            ? "Runs on this machine — the transcript never leaves it"
            : "Sends the transcript to your own account"
        if strict {
            return FieldNote("\(privacy). No fallback: if \(provider.label) fails, no summary is written.")
        }
        return FieldNote(others.isEmpty
            ? "\(privacy). No other provider installed, so there is no fallback."
            : "\(privacy). Falls back to \(others.joined(separator: ", then ")) if it fails.")
    }

    /// `renderStartupLaunch`'s status line.
    public static func startupStatusText(_ settings: JSONValue) -> String {
        if let err = settings["launchAtStartupError"].stringValue, !err.isEmpty { return err }
        switch settings["launchAtStartupStatus"].stringValue {
        case "requires-approval":
            return "Approval needed: allow CXNotes in System Settings > General > Login Items to finish enabling startup."
        case "not-found":
            return "macOS could not find CXNotes. Move the app to Applications, then enable launch on startup again."
        default:
            return settings["launchAtStartup"].truthy
                ? "CXNotes will be ready in the menu bar when you sign in."
                : "CXNotes will start when you open it yourself."
        }
    }

    /// `applyCalendarPermissionState`.
    public static func calendarPermission(_ state: String?) -> CalendarPermissionView {
        switch state {
        case "granted": return CalendarPermissionView(label: "Status: granted", showRequest: false, showPrivacy: false)
        case "denied":
            return CalendarPermissionView(label: "Status: denied — open System Settings to grant access",
                                          showRequest: false, showPrivacy: true)
        default:
            return CalendarPermissionView(label: "Status: not determined — click to request access",
                                          showRequest: true, showPrivacy: false)
        }
    }

    /// `updateStatusIcon`.
    public static func dependencyStatus(_ value: JSONValue?) -> DependencyStatus {
        guard let value, !value.isNull else { return .loading }
        return value == .bool(true) ? .ready : .error
    }

    /// The five System Status rows: (key in `system:dependencies`, title,
    /// subtitle). Transcription is OK when EITHER backend is present, so the
    /// row reads `transcription`, not `whisper`.
    public static let dependencyRows: [(key: String, title: String, subtitle: String)] = [
        ("sox", "sox", "Audio Recording"),
        ("transcription", "Transcription", "Parakeet / whisper.cpp"),
        ("codex", "AI Summarisation", "Codex / Claude CLI"),
        ("systemAudio", "System Audio", "ScreenCaptureKit"),
        ("mic", "Microphone", "Voice Input"),
    ]

    /// The focus re-check: only while something is reported missing (the
    /// check is expensive, so it must not run on every focus).
    ///
    /// Only the DISPLAYED keys count. The result also carries `parakeet` and
    /// `whisper` separately, and a Mac with only one transcriber (the normal
    /// case) always has one of them false — counting those made every focus
    /// re-run the blocking check. (Inherited from app.js, which did the same.)
    public static func shouldRecheckDependencies(_ deps: JSONValue?) -> Bool {
        guard let obj = deps?.objectValue else { return false }
        return dependencyRows.contains { obj[$0.key] != nil && obj[$0.key]?.truthy == false }
    }

    /// `audio:preflight` result → rows. A non-array result is a failed run.
    public static func preflightChecks(_ result: JSONValue) -> [PreflightCheck]? {
        guard let arr = result.arrayValue else { return nil }
        return arr.map { PreflightCheck(name: $0["name"].stringValue ?? "", pass: $0["pass"].truthy,
                                        message: $0["message"].stringValue ?? "") }
    }

    /// Virtual/clutter devices the mic dropdown hides.
    public static let hiddenDevices = [
        "muse audio share", "muse daw bridge", "muse recording",
        "pro tools aggregate", "pro tools audio bridge",
        "microsoft teams audio", "zoomaudiodevice",
        "loopback audio",
    ]

    public static func visibleDevices(_ result: JSONValue) -> [InputDevice] {
        (result.arrayValue ?? []).compactMap { d -> InputDevice? in
            guard let name = d["name"].stringValue else { return nil }
            let lower = name.lowercased()
            if hiddenDevices.contains(where: { lower.contains($0) }) { return nil }
            return InputDevice(name: name, channels: d["channels"].intValue ?? 0, isDefault: d["isDefault"].truthy)
        }
    }

    public static func deviceLabel(_ d: InputDevice) -> String {
        "\(d.name) (\(d.channels)ch\(d.isDefault ? ", default" : ""))"
    }

    public static func retentionLabel(_ days: Int) -> String { "\(days) day\(days != 1 ? "s" : "")" }

    /// Colour thresholds: green < 65%, yellow 65–85%, red > 85%.
    public static func meterLevel(_ level: Double) -> MeterLevel {
        let percent = Int((level * 100).rounded())
        if percent > 85 { return .hot }
        if percent > 65 { return .medium }
        return .normal
    }

    public static func timerText(elapsedSeconds: Int) -> String {
        let e = max(0, elapsedSeconds)
        return String(format: "%02d:%02d", e / 60, e % 60)
    }

    /// `meeting-copilot` → `Meeting Copilot`.
    public static func companionProviderName(_ provider: String) -> String {
        provider.replacingOccurrences(of: "-", with: " ")
            .split(separator: " ", omittingEmptySubsequences: false)
            .map { w in w.isEmpty ? "" : w.prefix(1).uppercased() + w.dropFirst() }
            .joined(separator: " ")
    }

    // MARK: JS coercions

    /// `parseInt(s, 10)`: optional whitespace, sign, then leading digits.
    public static func jsParseInt(_ s: String) -> Int? {
        var chars = Substring(s.trimmingCharacters(in: .whitespacesAndNewlines))
        var sign = 1
        if chars.first == "-" { sign = -1; chars = chars.dropFirst() } else if chars.first == "+" { chars = chars.dropFirst() }
        let digits = chars.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, let n = Int(digits) else { return nil }
        return sign * n
    }

    /// `Math.max(lo, Math.min(hi, parseInt(v, 10) || fallback))`. Note `|| `:
    /// a parsed 0 also takes the fallback, as in app.js.
    public static func clampedInt(_ s: String, lo: Int, hi: Int, fallback: Int) -> Int {
        let parsed = jsParseInt(s) ?? 0
        return max(lo, min(hi, parsed == 0 ? fallback : parsed))
    }

    /// The denylist textarea: one pattern per line, trimmed, blanks dropped.
    public static func denylist(from text: String) -> [String] {
        text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// A number for an input: `Number(x)` if finite, else the fallback.
    public static func finiteNumber(_ value: JSONValue, fallback: Double) -> Double {
        switch value {
        case .number(let n) where n.isFinite: return n
        case .string(let s):
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return 0 }
            return Double(t).flatMap { $0.isFinite ? $0 : nil } ?? fallback
        case .bool(let b): return b ? 1 : 0
        // `.null` is also how a MISSING key reads here, and Number(undefined)
        // is NaN → the fallback; that is the case that matters in practice.
        default: return fallback
        }
    }

    static func parseDate(_ value: JSONValue) -> Date? {
        switch value {
        case .number(let ms): return Date(timeIntervalSince1970: ms / 1000)
        case .string(let s):
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            f.formatOptions = [.withInternetDateTime]
            return f.date(from: s)
        default: return nil
        }
    }
}
