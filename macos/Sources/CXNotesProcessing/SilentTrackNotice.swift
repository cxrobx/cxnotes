import CXNotesKit
import Foundation

// Port of `services/silentTrackNotice.js` (gotcha #16).
//
// Saying on the note itself that half the conversation is missing. This is the
// last line of defence and the only one that survives everything else: the
// menu-bar warning is gone, the notification dismissed, and what remains is a
// markdown file in a client folder that reads like a complete record. Written
// deterministically rather than asked of the summariser, because an LLM handed
// a one-sided transcript has no way to know a second side was meant to exist.
//
// Public surface:
//   SilentTrackNotice.silentTrackMarker / ownMicMarker
//   SilentTrackNotice.buildSilentTrackWarning(_ manifest: JSONValue) -> String?
//   SilentTrackNotice.prependSilentTrackWarning(notesPath:manifest:fs:) -> Bool
//   SilentTrackNotice.buildOwnMicNotice(_:) / prependOwnMicNotice(notesPath:manifest:fs:)

/// The file operations the notices need, injectable so tests never touch disk.
public struct NoteFileOps {
    public var exists: (String) -> Bool
    public var read: (String) throws -> String
    public var write: (String, String) throws -> Void

    public init(exists: @escaping (String) -> Bool, read: @escaping (String) throws -> String,
                write: @escaping (String, String) throws -> Void) {
        self.exists = exists; self.read = read; self.write = write
    }

    public static let live = NoteFileOps(
        exists: FS.exists,
        read: { path in
            guard let s = FS.readText(path) else { throw CXNotesError("could not read \(path)") }
            return s
        },
        write: { path, body in
            guard FileManager.default.createFile(atPath: path, contents: Data(body.utf8)) else {
                throw CXNotesError("could not write \(path)")
            }
        })
}

public enum SilentTrackNotice {
    /// Proves a warning has already been written: process, re-summarise and a
    /// full reprocess all run this path, and a note re-summarised three times
    /// must not carry three identical warnings.
    public static let silentTrackMarker = "<!-- cxnotes:silent-track -->"
    /// Proves the own-mic notice has already been written.
    public static let ownMicMarker = "<!-- cxnotes:own-mic -->"

    public static func buildSilentTrackWarning(_ manifest: JSONValue) -> String? {
        let tracks = manifest["tracks"]
        guard tracks["system"].objectValue != nil, tracks["system"]["silent"].truthy else { return nil }

        // Both tracks silent recorded nothing at all; there is no "only your
        // side" to claim, and saying so would be its own small lie.
        let micAlsoSilent = tracks["mic"]["silent"].truthy
        let micLabel = tracks["mic"]["label"].stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "your"

        let body = micAlsoSilent
            ? [
                "> [!warning] No audio was captured",
                "> Neither the system audio nor the microphone recorded anything. Any",
                "> summary below is derived from an empty transcript and should be",
                "> discarded.",
            ]
            : [
                "> [!warning] System audio was not captured",
                "> Only \(micLabel)'s side of this meeting is in this transcript. Everything",
                "> the other participants said is missing — treat any summary below as a",
                "> record of one half of the conversation.",
            ]
        return ([silentTrackMarker] + body + ["", ""]).joined(separator: "\n")
    }

    /// Prepend the warning to a note, once. Never throws: a note without its
    /// warning is far better than no note, so every failure leaves it as it was.
    @discardableResult
    public static func prependSilentTrackWarning(notesPath: String, manifest: JSONValue, fs: NoteFileOps = .live) -> Bool {
        prepend(notesPath, buildSilentTrackWarning(manifest), marker: silentTrackMarker, fs: fs,
                done: "Note flagged: system track was silent", failed: "Could not flag a silent-track note")
    }

    /// Say on the note when the mic side did NOT come from the companion
    /// transcript, so a reader can tell a transcript Meeting Copilot heard live
    /// from one CXNotes rebuilt afterwards (gotcha #23).
    public static func buildOwnMicNotice(_ manifest: JSONValue) -> String? {
        let check = manifest["processing"]["transcription"]["companionCheck"]
        guard check.objectValue != nil, check["decision"].stringValue != "companion" else { return nil }
        let micLabel = manifest["tracks"]["mic"]["label"].stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "your"
        let reason = jsString(check["reason"])
        let body = check["decision"].stringValue == "companion+own-mic"
            ? [
                "> [!info] \(micLabel)'s side came from CXNotes' own microphone recording",
                "> Meeting Copilot's live transcript was missing it (\(reason)), so",
                "> CXNotes transcribed its own mic track and lined it up with the other",
                "> side (offset \(jsString(check["offsetSec"]))s). Timing between speakers may be off by a",
                "> second or two.",
            ]
            : [
                "> [!info] Transcribed from CXNotes' own recording",
                "> Meeting Copilot's live transcript was not used (\(reason)).",
            ]
        return ([ownMicMarker] + body + ["", ""]).joined(separator: "\n")
    }

    @discardableResult
    public static func prependOwnMicNotice(notesPath: String, manifest: JSONValue, fs: NoteFileOps = .live) -> Bool {
        prepend(notesPath, buildOwnMicNotice(manifest), marker: ownMicMarker, fs: fs,
                done: "Note flagged: mic side rebuilt from CXNotes' own recording", failed: "Could not add the own-mic notice")
    }

    private static func prepend(_ notesPath: String, _ block: String?, marker: String, fs: NoteFileOps,
                                done: String, failed: String) -> Bool {
        do {
            guard let block else { return false }
            if !fs.exists(notesPath) { return false }
            let existing = try fs.read(notesPath)
            if existing.contains(marker) { return false }
            try fs.write(notesPath, block + existing)
            cxlog.info("\(done) (\(notesPath.lastPathComponent))")
            return true
        } catch {
            cxlog.warn("\(failed): \(error.localizedDescription)")
            return false
        }
    }

    /// Template-literal interpolation of a JSON value (`${x}`). A missing key
    /// and a JSON null both read as `.null` here and print "null".
    static func jsString(_ v: JSONValue) -> String { jsonDisplay(v) }
}
