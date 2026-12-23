import Foundation
import CXNotesKit

// Port of `utils/audioProcessing.js`.
//
// Public surface:
//   AudioProcessing.silencePeakThreshold            (== SignalWatcher.defaultSignalThreshold)
//   AudioProcessing.trimSilence(_:threshold:minDuration:minOutputBytes:) async -> TrimResult
//   AudioProcessing.trimSilenceArgs(_:_:threshold:minDuration:) -> [String]
//   AudioProcessing.repairWavHeader(_:) -> Bool
//   AudioProcessing.measureWavPeak(_:threshold:) -> WavPeak?   (nil = unreadable, NOT silent)

public struct WavPeak: Equatable, Sendable {
    public var peak: Int
    public var samples: Int
    public var silent: Bool
}

public struct TrimResult: Equatable, Sendable {
    public var trimmed: Bool
    public var allSilence: Bool?
    public var originalSize: Int64?
    public var trimmedSize: Int64?
    public var savedBytes: Int64?
    /// Always "trailing" when trimmed: sample 0 is still the recording start.
    public var edge: String?
    public var leadingSec: Double?
    public var reason: String?

    public init(trimmed: Bool, allSilence: Bool? = nil, originalSize: Int64? = nil, trimmedSize: Int64? = nil,
                savedBytes: Int64? = nil, edge: String? = nil, leadingSec: Double? = nil, reason: String? = nil) {
        self.trimmed = trimmed; self.allSilence = allSilence; self.originalSize = originalSize
        self.trimmedSize = trimmedSize; self.savedBytes = savedBytes; self.edge = edge
        self.leadingSec = leadingSec; self.reason = reason
    }
}

public enum AudioProcessing {
    /// Peak at or below which a track counts as having recorded nothing.
    ///
    /// Shared with the live watcher rather than redeclared: the live watcher and
    /// the processing-time scan must agree on what silence is, or a track can be
    /// judged dead while it is happening and fine afterwards (gotcha #16).
    public static let silencePeakThreshold = SignalWatcher.defaultSignalThreshold

    /// Trim TRAILING silence from a WAV file using sox.
    ///
    /// Trailing only, never leading (2026-09-25, gotcha #23). A leading trim
    /// moves sample 0 of the file away from the moment the recording started, so
    /// every offset in the file stops meaning "seconds since start". The two
    /// tracks were each trimmed by their own amount, and the result recorded only
    /// the TOTAL bytes removed, so nothing could put them back on one clock: the
    /// 09-25 mic track lost 43.4 s off its head and 59.5 s off its tail, reported
    /// as one 102.9 s figure. The tail can go freely; nothing after it has an
    /// offset to preserve.
    ///
    /// Degrades gracefully — never throws, so the pipeline continues with the
    /// untrimmed file on any error.
    public static func trimSilence(_ inputFile: String, threshold: Double = 0.1, minDuration: Double = 0.5,
                                   minOutputBytes: Int64 = 1024, registry: ProcessRegistry? = .shared,
                                   soxPath: String? = BinaryResolver.resolveCached("sox")) async -> TrimResult {
        guard FS.exists(inputFile), let originalSize = FS.size(inputFile) else {
            cxlog.warn("trimSilence: input file not found: \(inputFile)")
            return TrimResult(trimmed: false)
        }
        let dir = inputFile.deletingLastPathComponent
        let ext = inputFile.pathExtensionWithDot
        let base = inputFile.lastPathComponent.deletingPathExtension
        let tmpFile = join(dir, "\(base)_trimmed\(ext)")
        let args = trimSilenceArgs(inputFile, tmpFile, threshold: threshold, minDuration: minDuration)

        // Absolute path — a Dock-launched app has no Homebrew on its PATH
        // (invariant #20). This degrades gracefully, so the bug showed up not as
        // an error but as silence never being trimmed.
        guard let soxPath else {
            cxlog.warn("[audioProcessing] sox not found — skipping silence trim")
            return TrimResult(trimmed: false, reason: "sox-not-found")
        }
        let fm = FileManager.default
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(soxPath, args, registry: registry)
        } catch {
            cxlog.warn("trimSilence: sox spawn error: \(error)")
            try? fm.removeItem(atPath: tmpFile)
            return TrimResult(trimmed: false)
        }
        if result.exitCode != 0 || result.signalled {
            cxlog.warn("trimSilence: sox exited with code \(result.exitCode): \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            try? fm.removeItem(atPath: tmpFile)
            return TrimResult(trimmed: false)
        }
        guard let trimmedSize = FS.size(tmpFile) else {
            cxlog.warn("trimSilence: post-processing error: no output")
            try? fm.removeItem(atPath: tmpFile)
            return TrimResult(trimmed: false)
        }
        // All-silence guard: if output is too small, keep original.
        if trimmedSize < minOutputBytes {
            cxlog.info("trimSilence: output too small (\(trimmedSize) bytes) — likely all silence, keeping original")
            try? fm.removeItem(atPath: tmpFile)
            return TrimResult(trimmed: false, allSilence: true, originalSize: originalSize)
        }
        if rename(tmpFile, inputFile) != 0 {
            cxlog.warn("trimSilence: post-processing error: rename failed")
            try? fm.removeItem(atPath: tmpFile)
            return TrimResult(trimmed: false)
        }
        let savedBytes = originalSize - trimmedSize
        let pct = String(format: "%.1f", Double(savedBytes) / Double(max(1, originalSize)) * 100)
        cxlog.info("trimSilence: \(inputFile.lastPathComponent) — \(pct)% trimmed (\(savedBytes / 1024) KB saved)")
        // edge/leadingSec recorded so a reader never has to guess which end the
        // bytes came from: sample 0 is still the moment the recording started.
        return TrimResult(trimmed: true, originalSize: originalSize, trimmedSize: trimmedSize, savedBytes: savedBytes,
                          edge: "trailing", leadingSec: 0)
    }

    /// sox arguments for a trailing-only trim: reverse, cut the (now leading)
    /// silence, reverse back. There is deliberately NO `silence` effect before
    /// the first `reverse` — that would trim the head (gotcha #23).
    public static func trimSilenceArgs(_ inputFile: String, _ outputFile: String,
                                       threshold: Double = 0.1, minDuration: Double = 0.5) -> [String] {
        [inputFile, "-r", "16000", "-b", "16", "-c", "1", outputFile,
         "reverse", "silence", "1", jsNumber(minDuration), "\(jsNumber(threshold))%", "reverse"]
    }

    /// Format a number the way JS template strings do (`0.5`, `1`, not `1.0`).
    static func jsNumber(_ v: Double) -> String {
        if v.rounded() == v, abs(v) < 1e15 { return String(Int(v)) }
        return String(v)
    }

    /// Repair a WAV whose RIFF/data size headers are both zero (e.g. from an
    /// unclean SCK shutdown): compute the sizes from the actual file length and
    /// patch the header in place. True if repaired.
    @discardableResult
    public static func repairWavHeader(_ wavPath: String) -> Bool {
        guard FS.exists(wavPath), let h = FileHandle(forUpdatingAtPath: wavPath) else { return false }
        defer { try? h.close() }
        guard let header = try? h.read(upToCount: 44), header.count >= 44 else { return false }
        guard String(decoding: header[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: header[8..<12], as: UTF8.self) == "WAVE" else { return false }
        let riffSize = header.readUInt32LE(at: 4)
        let dataSize = header.readUInt32LE(at: 40)
        // Only repair a placeholder header.
        if riffSize != 0 || dataSize != 0 { return false }
        guard let fileSize = try? h.seekToEnd() else { return false }
        let actualDataSize = Int64(fileSize) - 44
        if actualDataSize <= 0 { return false }
        var b = Data(); b.appendUInt32LE(UInt32(clamping: Int64(fileSize) - 8))
        var d = Data(); d.appendUInt32LE(UInt32(clamping: actualDataSize))
        do {
            try h.seek(toOffset: 4); try h.write(contentsOf: b)
            try h.seek(toOffset: 40); try h.write(contentsOf: d)
        } catch { return false }
        cxlog.info("WAV header repaired: \(wavPath.lastPathComponent) (data size: \(String(format: "%.2f", Double(actualDataSize) / 1_048_576)) MB)")
        return true
    }

    /// Scan a whole WAV and report the largest absolute sample in it.
    ///
    /// The definitive answer to "did this track record anything", asked once at
    /// processing time over every sample (gotcha #16). Reads in chunks so a
    /// two-hour meeting (~230 MB) does not land in memory, and stops at the FIRST
    /// real sample — a healthy track exits after a few kilobytes, so the full
    /// scan only runs on tracks that are genuinely silent.
    ///
    /// The threshold is NOT zero: a dead capture produced a whole track whose
    /// peak was exactly 1 (≈ -90 dBFS), and with a zero threshold that single
    /// sample disarmed the last line of defence.
    ///
    /// `peak` is exact only when `silent` is true; on a track holding audio it is
    /// merely the first proof found, not a level measurement. nil = unreadable,
    /// which is NEVER silence.
    public static func measureWavPeak(_ wavPath: String, threshold: Int = silencePeakThreshold) -> WavPeak? {
        let headerBytes: UInt64 = 44
        let chunkBytes = 1024 * 1024
        guard let h = FileHandle(forReadingAtPath: wavPath) else {
            cxlog.warn("measureWavPeak: could not read \(wavPath)")
            return nil
        }
        defer { try? h.close() }
        guard let fileSize = try? h.seekToEnd() else { return nil }
        if fileSize <= headerBytes { return WavPeak(peak: 0, samples: 0, silent: true) }
        var offset = headerBytes
        var peak = 0
        var samples = 0
        while offset < fileSize {
            let want = Int(min(UInt64(chunkBytes), fileSize - offset)) & ~1
            if want <= 0 { break }
            guard (try? h.seek(toOffset: offset)) != nil,
                  let buf = try? h.read(upToCount: want), !buf.isEmpty else { break }
            offset += UInt64(buf.count)
            var i = 0
            buf.withUnsafeBytes { raw in
                while i + 1 < raw.count {
                    let v = Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: Int16.self)))
                    let sample = abs(v)
                    if sample > peak { peak = sample }
                    // Stop at the FIRST audible sample, not the end of the chunk.
                    if peak > threshold { break }
                    i += 2
                }
            }
            samples += i / 2
            if peak > threshold { break }
        }
        return WavPeak(peak: peak, samples: samples, silent: peak <= threshold)
    }
}
