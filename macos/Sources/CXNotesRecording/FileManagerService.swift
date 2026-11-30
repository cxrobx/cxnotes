import Foundation
import CXNotesKit

// Port of `services/fileManager.js` — disk housekeeping for the output
// directory (the `recordings/{timestamp}_session/` layout is invariant #2).
//
// Public surface (enum RecordingFiles):
//   ensureDirectoryStructure(_:)
//   cleanupOldRecordings(_:retentionDays:now:) -> [String]   (relative to recordings/)
//   getStorageStats(_:) -> StorageStats
//   formatBytes(_:) -> String
//
// Three jobs, and only three: lay out the working directories, report what is
// using space, and expire old audio. Listing and deleting individual recordings
// is the app shell's business (from the session manifests).
//
// The retention rule is deliberately narrow. Audio is the only thing ever
// removed automatically, because it is the only thing both large and
// reproducible-into-something-smaller. Transcripts, notes, manifests and
// markers are small and are the actual product of a meeting, so nothing here
// may touch them — see the extension guard in `expiredAudioUnder`.

public struct StorageStats: Equatable, Sendable {
    public var totalSize: Int64 = 0
    public var audioSize: Int64 = 0
    public var generatedSize: Int64 = 0
    public var recordingCount = 0
    public var transcriptCount = 0
    public var notesCount = 0

    public var totalSizeFormatted: String { RecordingFiles.formatBytes(totalSize) }
    public var audioSizeFormatted: String { RecordingFiles.formatBytes(audioSize) }
    public var generatedSizeFormatted: String { RecordingFiles.formatBytes(generatedSize) }

    /// The JS object, key order as before (observable through JSON).
    public var json: JSONValue {
        ["totalSize": .number(Double(totalSize)), "totalSizeFormatted": .string(totalSizeFormatted),
         "audioSize": .number(Double(audioSize)), "audioSizeFormatted": .string(audioSizeFormatted),
         "generatedSize": .number(Double(generatedSize)), "generatedSizeFormatted": .string(generatedSizeFormatted),
         "recordingCount": .number(Double(recordingCount)), "transcriptCount": .number(Double(transcriptCount)),
         "notesCount": .number(Double(notesCount))]
    }
}

public enum RecordingFiles {
    /// Everything the app expects to exist under the output directory.
    public static let workingDirectories = ["recordings", "processed", "temp"]
    /// Days of audio kept when the caller does not say otherwise.
    public static let defaultRetentionDays: Double = 7
    static let msPerDay: Double = 24 * 60 * 60 * 1000
    /// The one extension retention is allowed to delete.
    static let audioExtension = ".wav"
    /// A recording session is a directory whose name carries this suffix.
    public static let sessionSuffix = "_session"
    static let byteUnits = ["Bytes", "KB", "MB", "GB", "TB"]

    /// Every file beneath `dir`, depth first. Unreadable directories are skipped
    /// with a warning: housekeeping runs unattended, and one permission-denied
    /// folder must not abort the sweep.
    static func walkFiles(_ dir: String) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else {
            cxlog.error("Could not read \(dir)")
            return []
        }
        var out: [String] = []
        for name in entries.sorted() {
            let full = join(dir, name)
            var isDir: ObjCBool = false
            guard lstatExists(full, &isDir) else { continue }
            if isDir.boolValue { out += walkFiles(full) } else if isRegularFile(full) { out.append(full) }
        }
        return out
    }

    static func lstatExists(_ p: String, _ isDir: inout ObjCBool) -> Bool {
        var st = stat()
        guard lstat(p, &st) == 0 else { return false }
        isDir = ObjCBool((st.st_mode & S_IFMT) == S_IFDIR)
        return true
    }

    static func isRegularFile(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func isDirectoryEntry(_ p: String) -> Bool {
        var st = stat()
        return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Deliberately case-sensitive. The recorder only ever writes lowercase
    /// `.wav`; matching `.WAV` too would widen the set of files retention deletes
    /// without widening the set it created.
    static func isAudio(_ path: String) -> Bool { path.pathExtensionWithDot == audioExtension }

    /// Create the working directories under `baseDir`. Idempotent.
    public static func ensureDirectoryStructure(_ baseDir: String) {
        for name in workingDirectories {
            let dir = join(baseDir, name)
            if FS.exists(dir) { continue }
            FS.mkdirp(dir)
            cxlog.info("Created directory: \(dir)")
        }
    }

    /// Every audio file under `recordingsDir` older than the cutoff — one
    /// readable predicate: it is audio, and it is older than the cutoff.
    static func expiredAudioUnder(_ recordingsDir: String, cutoffMs: Double) -> [String] {
        walkFiles(recordingsDir).filter { f in
            guard isAudio(f) else { return false }
            guard let m = FS.modified(f) else {
                cxlog.error("Could not stat \(f)")
                return false
            }
            return m.timeIntervalSince1970 * 1000 < cutoffMs
        }
    }

    /// Delete audio older than the retention period. Only `.wav`, only beneath
    /// `recordings/`; `processed/` is never walked.
    @discardableResult
    public static func cleanupOldRecordings(_ baseDir: String, retentionDays: Double = defaultRetentionDays,
                                            now: Double = Date().timeIntervalSince1970 * 1000) -> [String] {
        let recordingsDir = join(baseDir, "recordings")
        guard FS.exists(recordingsDir) else { return [] }
        let cutoffMs = now - retentionDays * msPerDay
        var deleted: [String] = []
        for f in expiredAudioUnder(recordingsDir, cutoffMs: cutoffMs) {
            do {
                try FileManager.default.removeItem(atPath: f)
                deleted.append(String(f.dropFirst(recordingsDir.count + 1)))
                cxlog.info("Deleted old recording: \(f)")
            } catch {
                cxlog.error("Could not delete \(f): \(error)")
            }
        }
        return deleted
    }

    static func isTranscriptName(_ n: String) -> Bool { n.hasSuffix("_transcript.txt") || n == "merged_transcript.txt" }
    static func isNotesName(_ n: String) -> Bool { n.hasSuffix("_notes.md") || n == "notes.md" }

    /// Disk usage and counts for the settings window's storage pane.
    ///
    /// recordings/: a loose `.wav` is one recording (single-track); a
    /// `*_session` dir is one recording (dual-track); a loose non-wav at the top
    /// level is skipped entirely — not ours to report on. processed/: all
    /// generated output.
    public static func getStorageStats(_ baseDir: String) -> StorageStats {
        var t = StorageStats()
        let recordingsDir = join(baseDir, "recordings")
        if FS.exists(recordingsDir) {
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: recordingsDir) {
                for name in entries.sorted() {
                    let full = join(recordingsDir, name)
                    if isRegularFile(full) {
                        guard isAudio(name), let b = FS.size(full) else { continue }
                        t.totalSize += b; t.audioSize += b
                        t.recordingCount += 1
                        continue
                    }
                    guard isDirectoryEntry(full) else { continue }
                    if name.hasSuffix(sessionSuffix) { t.recordingCount += 1 }
                    for f in walkFiles(full) {
                        guard let b = FS.size(f) else { continue }
                        t.totalSize += b
                        if isAudio(f) { t.audioSize += b }
                    }
                }
            } else {
                cxlog.error("Could not read \(recordingsDir)")
            }
        }
        let processedDir = join(baseDir, "processed")
        if FS.exists(processedDir) {
            for f in walkFiles(processedDir) {
                guard let b = FS.size(f) else { continue }
                t.totalSize += b; t.generatedSize += b
                let n = f.lastPathComponent
                if isTranscriptName(n) { t.transcriptCount += 1 } else if isNotesName(n) { t.notesCount += 1 }
            }
        }
        return t
    }

    /// A byte count for display, two decimal places; the unit is clamped to TB.
    public static func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 \(byteUnits[0])" }
        let magnitude = Int(floor(log(Double(bytes)) / log(1024)))
        let unit = min(magnitude, byteUnits.count - 1)
        let scaled = Double(bytes) / pow(1024, Double(unit))
        return "\(AudioProcessing.jsNumber(jsRound(scaled * 100) / 100)) \(byteUnits[unit])"
    }
}
