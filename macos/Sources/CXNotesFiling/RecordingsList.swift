import Foundation
import CXNotesKit

/// What the Recordings pane and the menu-bar panel are shown — port of
/// `services/recordingsList.js`.
///
/// A dual-track capture is a `*_session` directory with a manifest (invariant
/// #2); a single-track capture is a loose `.wav`. Each becomes one row that
/// answers: transcribed? summarised? is that summary real (`summaryFailed`,
/// gotcha #12)? one-sided (`systemSilent`, gotcha #16)? cheaply repairable?
public enum RecordingsList {
    public static let sessionSuffix = "_session"

    /// The minimal filesystem the listing reads, injectable for tests.
    public struct FileStat: Sendable {
        public var isDirectory: Bool
        public var size: Int64
        public var birthtime: Date
        public var mtime: Date
        public init(isDirectory: Bool, size: Int64, birthtime: Date, mtime: Date) {
            self.isDirectory = isDirectory; self.size = size; self.birthtime = birthtime; self.mtime = mtime
        }
    }

    public protocol FileSystem {
        func exists(_ path: String) -> Bool
        func list(_ path: String) -> [String]
        func read(_ path: String) -> Data?
        func stat(_ path: String) -> FileStat?
    }

    public struct RealFileSystem: FileSystem {
        public init() {}
        public func exists(_ path: String) -> Bool { FS.exists(path) }
        public func list(_ path: String) -> [String] { FS.list(path) }
        public func read(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }
        public func stat(_ path: String) -> FileStat? {
            guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
            return FileStat(isDirectory: (a[.type] as? FileAttributeType) == .typeDirectory,
                            size: (a[.size] as? NSNumber)?.int64Value ?? 0,
                            birthtime: a[.creationDate] as? Date ?? Date(timeIntervalSince1970: 0),
                            mtime: a[.modificationDate] as? Date ?? Date(timeIntervalSince1970: 0))
        }
    }

    public struct Row: Equatable, Sendable {
        public var filename: String
        public var filepath: String
        public var size: Int64
        public var created: Date
        public var modified: Date
        public var isDualTrack: Bool
        public var transcribed: Bool
        public var summarised: Bool
        // Dual-track only (nil on loose recordings, like the JS row shape).
        public var processingError: String?
        public var summaryFailed: Bool?
        public var systemSilent: Bool?
        public var canResummarise: Bool?
        public var manifest: JSONValue?
    }

    /// The storage figures fileManager produces (singular counts).
    public struct StorageStats: Equatable, Sendable {
        public var totalSize: Int64, totalSizeFormatted: String
        public var audioSize: Int64, audioSizeFormatted: String
        public var generatedSize: Int64, generatedSizeFormatted: String
        public var recordingCount: Int, transcriptCount: Int, notesCount: Int
        public init(totalSize: Int64, totalSizeFormatted: String, audioSize: Int64, audioSizeFormatted: String,
                    generatedSize: Int64, generatedSizeFormatted: String, recordingCount: Int, transcriptCount: Int,
                    notesCount: Int) {
            self.totalSize = totalSize; self.totalSizeFormatted = totalSizeFormatted
            self.audioSize = audioSize; self.audioSizeFormatted = audioSizeFormatted
            self.generatedSize = generatedSize; self.generatedSizeFormatted = generatedSizeFormatted
            self.recordingCount = recordingCount; self.transcriptCount = transcriptCount; self.notesCount = notesCount
        }
    }

    /// What the settings UI reads (plural counts). The rename is explicit so it
    /// cannot drift silently.
    public struct StorageSummary: Equatable, Sendable {
        public var totalSize: Int64, totalSizeFormatted: String
        public var audioSize: Int64, audioSizeFormatted: String
        public var generatedSize: Int64, generatedSizeFormatted: String
        public var recordingsCount: Int, transcriptsCount: Int, notesCount: Int

        public var json: JSONValue {
            ["totalSize": .number(Double(totalSize)), "totalSizeFormatted": .string(totalSizeFormatted),
             "audioSize": .number(Double(audioSize)), "audioSizeFormatted": .string(audioSizeFormatted),
             "generatedSize": .number(Double(generatedSize)), "generatedSizeFormatted": .string(generatedSizeFormatted),
             "recordingsCount": .number(Double(recordingsCount)), "transcriptsCount": .number(Double(transcriptsCount)),
             "notesCount": .number(Double(notesCount))]
        }
    }

    /// Zeroes, for when the storage scan itself fails.
    public static let emptyStorageSummary = StorageSummary(
        totalSize: 0, totalSizeFormatted: "0 B", audioSize: 0, audioSizeFormatted: "0 B", generatedSize: 0,
        generatedSizeFormatted: "0 B", recordingsCount: 0, transcriptsCount: 0, notesCount: 0)

    public static func toStorageSummary(_ s: StorageStats) -> StorageSummary {
        StorageSummary(totalSize: s.totalSize, totalSizeFormatted: s.totalSizeFormatted, audioSize: s.audioSize,
                       audioSizeFormatted: s.audioSizeFormatted, generatedSize: s.generatedSize,
                       generatedSizeFormatted: s.generatedSizeFormatted, recordingsCount: s.recordingCount,
                       transcriptsCount: s.transcriptCount, notesCount: s.notesCount)
    }

    /// Bytes of whichever audio tracks the session actually produced.
    static func sessionAudioBytes(_ dir: String, _ fs: FileSystem) -> Int64 {
        var total: Int64 = 0
        for track in ["system.wav", "mic.wav"] {
            let file = join(dir, track)
            guard fs.exists(file) else { continue }
            // A track that vanished mid-scan contributes nothing.
            total += fs.stat(file)?.size ?? 0
        }
        return total
    }

    public struct Dependencies {
        public var fs: FileSystem
        /// Is this notes file a provider refusal written as a summary (gotcha #12)?
        public var isPoisoned: (String) -> Bool
        /// Does a transcript survive, so a cheap re-summarise is possible?
        public var hasReusableTranscript: (String) -> Bool
        public init(fs: FileSystem = RealFileSystem(), isPoisoned: @escaping (String) -> Bool,
                    hasReusableTranscript: @escaping (String) -> Bool) {
            self.fs = fs; self.isPoisoned = isPoisoned; self.hasReusableTranscript = hasReusableTranscript
        }
    }

    static func describeSession(_ entry: String, _ dir: String, _ stats: FileStat, processedDir: String,
                                _ deps: Dependencies) -> Row? {
        let manifestPath = join(dir, "manifest.json")
        guard deps.fs.exists(manifestPath), let data = deps.fs.read(manifestPath),
              // A truncated manifest (killed mid-write) drops only this row.
              let manifest = try? JSONValue.parse(data) else { return nil }
        let sessionId: String = {
            if case .number(let n) = manifest["sessionId"] { return jsNumberString(n) }
            return manifest["sessionId"].stringValue ?? "undefined"
        }()
        let outDir = join(processedDir, "\(sessionId)\(sessionSuffix)")
        let notesPath = join(outDir, "notes.md")
        return Row(filename: entry, filepath: dir, size: sessionAudioBytes(dir, deps.fs), created: stats.birthtime,
                   modified: stats.mtime, isDualTrack: true,
                   transcribed: deps.fs.exists(join(outDir, "merged_transcript.txt")),
                   summarised: deps.fs.exists(notesPath),
                   processingError: manifest["processing"]["error"].truthy ? manifest["processing"]["error"].stringValue : nil,
                   // Looks summarised, isn't — surfaced so the row offers a re-summarise.
                   summaryFailed: deps.isPoisoned(notesPath),
                   // One side of the conversation only; nothing failed, so no other flag catches it.
                   systemSilent: manifest["tracks"]["system"]["silent"].truthy,
                   canResummarise: deps.hasReusableTranscript(dir),
                   manifest: manifest)
    }

    static func describeLoose(_ entry: String, _ path: String, _ stats: FileStat, processedDir: String,
                              _ deps: Dependencies) -> Row {
        let base = entry.hasSuffix(".wav") ? String(entry.dropLast(4)) : entry
        return Row(filename: entry, filepath: path, size: stats.size, created: stats.birthtime, modified: stats.mtime,
                   isDualTrack: false,
                   transcribed: deps.fs.exists(join(processedDir, "\(base)_transcript.txt")),
                   summarised: deps.fs.exists(join(processedDir, "\(base)_notes.md")))
    }

    /// The list, newest first; empty when there is no recordings directory yet.
    public static func build(recordingsDir: String, processedDir: String, deps: Dependencies) -> [Row] {
        guard deps.fs.exists(recordingsDir) else { return [] }
        var rows: [Row] = []
        for entry in deps.fs.list(recordingsDir) {
            let full = join(recordingsDir, entry)
            guard let stats = deps.fs.stat(full) else { continue } // deleted between list and stat
            if stats.isDirectory {
                guard entry.hasSuffix(sessionSuffix) else { continue }
                if let row = describeSession(entry, full, stats, processedDir: processedDir, deps) { rows.append(row) }
                continue
            }
            if entry.hasSuffix(".wav") {
                rows.append(describeLoose(entry, full, stats, processedDir: processedDir, deps))
            }
        }
        return stableSorted(rows) { $0.created > $1.created }
    }
}
