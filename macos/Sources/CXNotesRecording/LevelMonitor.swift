import Foundation
import CXNotesKit

// Port of `services/levelMonitor.js`.
//
// Public surface:
//   LevelMonitor(callback:intervalMs:clock:)
//   .addTrack(_:_:)  .retargetTrack(_:_:)  .start()  .stop()  .poll()
//   .tracks / .trackPaths
//   LevelMonitor.readPeak(_ track: inout MonitoredTrack) -> Int?   (tri-state)
//   LevelMonitor.readLevel(_ path:) -> Double
//
// Polls the WAV files being written and computes levels and peaks from them —
// no changes to the capture processes, it just reads their files.

public struct MonitoredTrack: Equatable, Sendable {
    public var path: String
    /// Where the next peak read starts; nil until first sight of the file.
    public var peakOffset: UInt64?
    public init(path: String, peakOffset: UInt64? = nil) { self.path = path; self.peakOffset = peakOffset }
}

public final class LevelMonitor: @unchecked Sendable {
    /// Called with `(levels 0…1, peaks)` per track. A nil peak = unreadable /
    /// nothing new — never silence (gotcha #16).
    public typealias Callback = (_ levels: [String: Double], _ peaks: [String: Int?]) -> Void

    static let wavHeader: UInt64 = 44
    static let maxScanBytes: UInt64 = 1024 * 1024

    let callback: Callback
    public let intervalMs: Double
    let clock: RecordingClock
    private let lock = NSLock()
    private var _tracks: [String: MonitoredTrack] = [:]
    private var interval: Cancellable?

    public init(callback: @escaping Callback, intervalMs: Double = 150, clock: RecordingClock = DispatchClock.shared) {
        self.callback = callback
        self.intervalMs = intervalMs
        self.clock = clock
    }

    public var tracks: [String: MonitoredTrack] { lock.lock(); defer { lock.unlock() }; return _tracks }
    /// `{ name: path }`, the shape `computeTrackHealth` takes.
    public var trackPaths: [String: String] { tracks.mapValues(\.path) }

    /// Register a WAV file to monitor.
    public func addTrack(_ name: String, _ filePath: String) {
        lock.lock(); _tracks[name] = MonitoredTrack(path: filePath); lock.unlock()
    }

    /// Point an existing track at a new file, preserving its identity.
    ///
    /// Used when system capture restarts onto a fresh part file (invariant
    /// #22): the track keeps its name (levels, health and the panel carry on
    /// referring to the same thing) but the peak scan begins again from the new
    /// file's header rather than an offset that belonged to the old one.
    public func retargetTrack(_ name: String, _ filePath: String) {
        lock.lock(); defer { lock.unlock() }
        guard _tracks[name] != nil else { return }
        _tracks[name] = MonitoredTrack(path: filePath)
    }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        if interval != nil { return }
        interval = clock.repeating(everyMs: intervalMs) { [weak self] in self?.poll() }
    }

    public func stop() {
        lock.lock()
        let i = interval
        interval = nil
        _tracks = [:]
        lock.unlock()
        i?.cancel()
    }

    /// One poll (the JS `_poll`). Public so the app shell and tests can drive it.
    public func poll() {
        var levels: [String: Double] = [:]
        var peaks: [String: Int?] = [:]
        lock.lock()
        var snapshot = _tracks
        lock.unlock()
        for name in snapshot.keys.sorted() {
            levels[name] = Self.readLevel(snapshot[name]!.path)
            peaks[name] = .some(Self.readPeak(&snapshot[name]!))
        }
        lock.lock()
        // Persist advanced offsets, unless the track was retargeted meanwhile.
        for (name, t) in snapshot where _tracks[name]?.path == t.path { _tracks[name] = t }
        lock.unlock()
        callback(levels, peaks)
    }

    /// Read the peak for a named track, advancing its offset (test seam for `_readPeak`).
    public func readPeak(track name: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard var t = _tracks[name] else { return nil }
        let p = Self.readPeak(&t)
        _tracks[name] = t
        return p
    }

    /// Raw integer peak of everything written since the last peak read.
    ///
    /// Separate from `readLevel` because only this can answer "is this track
    /// digitally silent": `readLevel` clamps anything at or below -60 dBFS to 0,
    /// which is also what a quiet room, a muted mic and a dead capture look
    /// like. This returns the largest absolute 16-bit sample, so 0 means every
    /// sample was exactly zero, and nothing else does.
    ///
    /// Tri-state on purpose: nil is "could not read", never "silent" — the trap
    /// invariant #10 documents; here it would report a healthy capture as dead
    /// and restart it.
    ///
    /// Reads from where the last read finished, so no samples are skipped
    /// between polls; capped so a long stall then a flush cannot read a hundred
    /// megabytes in one tick.
    public static func readPeak(_ track: inout MonitoredTrack) -> Int? {
        guard let h = FileHandle(forReadingAtPath: track.path) else { return nil }
        defer { try? h.close() }
        guard let fileSize = try? h.seekToEnd() else { return nil }
        // First sight: start at the end of the header. A track is never judged
        // on bytes written before the monitor was watching it.
        if track.peakOffset == nil { track.peakOffset = wavHeader }
        // Replaced or truncated under us — rewind rather than read past the end
        // and conclude silence from zero bytes.
        if track.peakOffset! > fileSize { track.peakOffset = wavHeader }
        let offset = track.peakOffset!
        guard fileSize > offset else { return nil } // nothing new — no evidence either way
        let readLength = Int(min(fileSize - offset, maxScanBytes)) & ~1 // whole samples
        if readLength <= 0 { return nil }
        guard (try? h.seek(toOffset: offset)) != nil, let buf = try? h.read(upToCount: readLength) else { return nil }
        track.peakOffset = offset + UInt64(readLength)
        var peak = 0
        buf.withUnsafeBytes { raw in
            var i = 0
            while i + 1 < raw.count {
                let s = abs(Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: Int16.self))))
                if s > peak { peak = s }
                i += 2
            }
        }
        return peak
    }

    /// RMS level of the last ~100 ms of a 16 kHz 16-bit mono WAV, mapped
    /// -60 dB…0 dB → 0…1. Returns 0 on any failure (which is why it can never
    /// be evidence of silence on its own — invariant #10).
    public static func readLevel(_ filePath: String) -> Double {
        guard let h = FileHandle(forReadingAtPath: filePath) else { return 0 }
        defer { try? h.close() }
        guard let fileSize = try? h.seekToEnd() else { return 0 }
        // 100 ms of 16 kHz 16-bit mono = 3200 bytes.
        let chunkSize: Int64 = 3200
        let dataSize = Int64(fileSize) - Int64(wavHeader)
        if dataSize <= 0 { return 0 }
        let readLength = min(chunkSize, dataSize)
        let readStart = Int64(wavHeader) + dataSize - readLength
        guard (try? h.seek(toOffset: UInt64(readStart))) != nil,
              let buf = try? h.read(upToCount: Int(readLength)) else { return 0 }
        let sampleCount = buf.count / 2
        if sampleCount == 0 { return 0 }
        var sumSquares = 0.0
        buf.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                let s = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                sumSquares += s * s
            }
        }
        let rms = (sumSquares / Double(sampleCount)).squareRoot()
        let db = 20 * log10(max(rms, 0.000001))
        return max(0, min(1, (db + 60) / 60))
    }
}
