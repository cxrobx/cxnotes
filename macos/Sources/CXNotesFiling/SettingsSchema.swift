import Foundation
import CXNotesKit

/// What `settings:update` may write, and what each value becomes on the way
/// in — port of `services/settingsSchema.js`.
///
/// The governing rule: a REJECTED value leaves the stored one alone. Silently
/// writing a bad value is worse than ignoring the update — a corrupt
/// `windowTransparency` paints every window invisible, and an unknown
/// `llmProvider` would show a choice the resolver ignores.
public enum SettingsSchema {
    public static let silenceMinMinutes = 1
    public static let silenceMaxMinutes = 60
    public static let silenceDefaultMinutes = 5
    /// Calendar banners can lead a meeting by at most this many minutes.
    public static let maxCalendarLeadMinutes = 15.0
    /// The sources `createCalendarSource` can build.
    public static let calendarSources = ["auto", "cxmail", "macos"]

    public enum Coerced: Equatable, Sendable {
        case accept(JSONValue)
        case reject
    }

    public typealias Coercer = @Sendable (JSONValue) -> Coerced

    static let anyValue: Coercer = { .accept($0) }
    static let booleanOnly: Coercer = { v in if case .bool = v { return .accept(v) }; return .reject }
    static func oneOf(_ allowed: [String]) -> Coercer {
        { v in if let s = v.stringValue, allowed.contains(s) { return .accept(v) }; return .reject }
    }
    static func numberInRange(_ lo: Double, _ hi: Double) -> Coercer {
        { v in
            let n = jsNumber(v)
            return n.isFinite && n >= lo && n <= hi ? .accept(.number(n)) : .reject
        }
    }
    /// Trimmed non-empty strings only; anything else in the array is dropped.
    static let stringArray: Coercer = { v in
        guard let a = v.arrayValue else { return .reject }
        return .accept(.array(a.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.map(JSONValue.string)))
    }
    static let arrayOnly: Coercer = { v in v.arrayValue != nil ? .accept(v) : .reject }

    /// Minutes of silence before the auto-stop prompt. Always accepts: a
    /// nonsensical value lands on the default rather than leaving a stale one.
    public static func clampSilenceMinutes(_ value: JSONValue?) -> Int {
        let raw = jsNumber(value)
        // Math.round: half rounds up (towards +∞).
        let n = (raw + 0.5).rounded(.down)
        if !n.isFinite { return silenceDefaultMinutes }
        return Int(max(Double(silenceMinMinutes), min(Double(silenceMaxMinutes), n)))
    }

    /// Per-provider model overrides. A blank override is stored as ABSENT, so
    /// "cleared" and "never set" are one state (invariant #19).
    static func modelOverrides(_ providerIds: [String]) -> Coercer {
        { v in
            guard v.objectValue != nil else { return .reject }
            var models: [String: JSONValue] = [:]
            for id in providerIds {
                let value = jsString(v[id]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { models[id] = .string(value) }
            }
            return .accept(.object(models))
        }
    }

    /// The key → coercer table. `providerIds` is a parameter so the table can be
    /// tested against a known provider set.
    public static func buildSettingCoercers(providerIds: [String] = LLMProviders.ids) -> [String: Coercer] {
        [
            // Free-form: the settings UI is the only writer and any value is legal.
            "outputDirectory": anyValue,
            "retentionDays": anyValue,
            "autoProcess": anyValue,
            "recordingMode": anyValue,
            "micDevice": anyValue,
            "systemLabel": anyValue,
            "micLabel": anyValue,
            "meetingContext": anyValue,
            "meetingDetectionEnabled": anyValue,
            "calendarSuggestionsEnabled": anyValue,

            // Validated: a bad value must leave the stored one untouched.
            "launchAtStartup": booleanOnly,
            "calendarAutoTemplateEnabled": booleanOnly,
            "silenceAutoStopEnabled": booleanOnly,
            "vaultAutoFilingEnabled": booleanOnly,
            // Off by default: a feature that records the screen is one the user
            // turns ON, never one they discover was already on (invariant #24).
            "slideCaptureEnabled": booleanOnly,
            // Off by default; switching it on asks macOS for System Audio
            // Recording (invariant #26).
            "callCaptureEnabled": booleanOnly,
            "llmProviderStrict": booleanOnly,
            "calendarLeadTimeMinutes": numberInRange(0, maxCalendarLeadMinutes),
            "cxmailCalendarMinConfidence": numberInRange(0, 1),
            "calendarSource": oneOf(calendarSources),
            "calendarDenylist": stringArray,
            // Entries are validated later by mergeFilingRules, where a malformed
            // rule is dropped rather than being fatal.
            "vaultFilingRules": arrayOnly,
            "llmModels": modelOverrides(providerIds),

            // Normalised: always accepted, never stored as given.
            "silenceAutoStopMinutes": { .accept(.number(Double(clampSilenceMinutes($0)))) },
            // Normalised on the way IN, so an unknown id is never persisted.
            "llmProvider": { .accept(.string(LLMProviders.normalisePreference($0.stringValue))) },
            // A corrupt entry must not survive a round trip and paint every window invisible.
            "windowTransparency": { .accept(.number(Glass.normaliseTransparency($0))) },
            // Stored expanded and resolved. Empty stays "" — the user saying "no
            // vault" — and must not re-trigger detection (invariant #17).
            "vaultDirectory": { .accept(.string(VaultLocator.normalise($0.stringValue) ?? "")) },
        ]
    }

    public struct Result: Equatable, Sendable {
        public var accepted: [String: JSONValue]
        public var rejected: [String]
        public var unknown: [String]
    }

    /// Decide what a settings patch writes. A `nil` value is a hole ("unchanged")
    /// and is skipped, like the JS `undefined`. Key lists are sorted for
    /// determinism (Swift dictionaries have no insertion order).
    public static func coerceSettings(_ patch: [String: JSONValue?],
                                      providerIds: [String] = LLMProviders.ids) -> Result {
        let coercers = buildSettingCoercers(providerIds: providerIds)
        var result = Result(accepted: [:], rejected: [], unknown: [])
        for key in patch.keys.sorted() {
            guard let raw = patch[key] ?? nil else { continue }
            guard let coerce = coercers[key] else { result.unknown.append(key); continue }
            switch coerce(raw) {
            case .accept(let v): result.accepted[key] = v
            case .reject: result.rejected.append(key)
            }
        }
        return result
    }

    public static func coerceSettings(_ patch: JSONValue, providerIds: [String] = LLMProviders.ids) -> Result {
        coerceSettings((patch.objectValue ?? [:]).mapValues { Optional($0) }, providerIds: providerIds)
    }
}
