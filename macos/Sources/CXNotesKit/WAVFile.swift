import Foundation

/// Minimal PCM WAV reading and writing, shared by the in-process captures (which
/// write) and the level monitor / probe / peak scan (which read).
///
/// Writers keep the header's size fields honest as they go (`updateHeader`)
/// so a file cut off by a crash or a force-off is still readable up to the
/// last flush — the reason the old helpers finalised on SIGTERM.
public struct WAVFormat: Equatable, Sendable {
    public var sampleRate: Int
    public var channels: Int
    public var bitsPerSample: Int
    /// 1 = integer PCM, 3 = IEEE float.
    public var formatTag: Int

    public init(sampleRate: Int, channels: Int, bitsPerSample: Int, formatTag: Int = 1) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.formatTag = formatTag
    }

    public var bytesPerFrame: Int { channels * bitsPerSample / 8 }
    public var byteRate: Int { sampleRate * bytesPerFrame }
}

public struct WAVHeader: Equatable, Sendable {
    public var format: WAVFormat
    /// Byte offset of the first sample.
    public var dataOffset: Int
    /// Declared data length; may be 0/garbage for a file still being written.
    public var declaredDataBytes: Int

    public static let canonicalSize = 44

    /// Parse a RIFF/WAVE header by walking chunks (handles LIST/JUNK/fact).
    public static func parse(_ data: Data) -> WAVHeader? {
        guard data.count >= 12,
              String(decoding: data[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        var offset = 12
        var format: WAVFormat?
        while offset + 8 <= data.count {
            let id = String(decoding: data[offset..<offset + 4], as: UTF8.self)
            let size = Int(data.readUInt32LE(at: offset + 4))
            let body = offset + 8
            if id == "fmt ", body + 16 <= data.count {
                var tag = Int(data.readUInt16LE(at: body))
                let channels = Int(data.readUInt16LE(at: body + 2))
                let rate = Int(data.readUInt32LE(at: body + 4))
                let bits = Int(data.readUInt16LE(at: body + 14))
                if tag == 0xFFFE, size >= 40, body + 26 <= data.count {
                    tag = Int(data.readUInt16LE(at: body + 24)) // WAVE_FORMAT_EXTENSIBLE sub-format
                }
                format = WAVFormat(sampleRate: rate, channels: channels, bitsPerSample: bits, formatTag: tag)
            } else if id == "data", let format {
                return WAVHeader(format: format, dataOffset: body, declaredDataBytes: size)
            }
            offset = body + size + (size & 1)
        }
        return nil
    }

    public static func read(path: String) -> WAVHeader? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 4096)) ?? Data()
        return parse(head)
    }

    /// A canonical 44-byte header.
    public static func canonical(format: WAVFormat, dataBytes: Int) -> Data {
        var d = Data()
        d.append(contentsOf: Array("RIFF".utf8))
        d.appendUInt32LE(UInt32(clamping: 36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        d.appendUInt32LE(16)
        d.appendUInt16LE(UInt16(format.formatTag))
        d.appendUInt16LE(UInt16(format.channels))
        d.appendUInt32LE(UInt32(format.sampleRate))
        d.appendUInt32LE(UInt32(format.byteRate))
        d.appendUInt16LE(UInt16(format.bytesPerFrame))
        d.appendUInt16LE(UInt16(format.bitsPerSample))
        d.append(contentsOf: Array("data".utf8))
        d.appendUInt32LE(UInt32(clamping: dataBytes))
        return d
    }
}

/// Streaming WAV writer for in-process captures. Thread-confined: call from one
/// queue. Integer PCM only (16-bit by default, like the helper it replaces).
public final class WAVWriter: @unchecked Sendable {
    public let path: String
    public let format: WAVFormat
    private let handle: FileHandle
    public private(set) var dataBytes: Int = 0
    private var bytesSinceHeader = 0
    /// How often the header's sizes are rewritten, so a crash leaves a valid file.
    public var headerRefreshBytes: Int

    public init(path: String, format: WAVFormat, headerRefreshSeconds: Double = 1.0) throws {
        self.path = path
        self.format = format
        self.headerRefreshBytes = max(format.byteRate, Int(Double(format.byteRate) * headerRefreshSeconds))
        FS.mkdirp(path.deletingLastPathComponent)
        // Truncates whatever was there — callers pick a NEW path for a restart
        // (invariant #22: a restart must never overwrite earlier audio).
        guard FileManager.default.createFile(atPath: path, contents: WAVHeader.canonical(format: format, dataBytes: 0)) else {
            throw CXNotesError("Could not create \(path)")
        }
        handle = try FileHandle(forUpdating: URL(fileURLWithPath: path))
        try handle.seekToEnd()
    }

    public func append(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try handle.write(contentsOf: data)
        dataBytes += data.count
        bytesSinceHeader += data.count
        if bytesSinceHeader >= headerRefreshBytes {
            try updateHeader()
            bytesSinceHeader = 0
        }
    }

    /// Interleaved Float32 samples in [-1, 1] → the writer's integer format.
    public func appendFloat(_ samples: UnsafeBufferPointer<Float>) throws {
        try append(PCM.encode(samples, bitsPerSample: format.bitsPerSample))
    }

    public func updateHeader() throws {
        let header = WAVHeader.canonical(format: format, dataBytes: dataBytes)
        let end = try handle.offset()
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header)
        try handle.seek(toOffset: end)
    }

    public func finish() throws {
        try updateHeader()
        try handle.synchronize()
        try handle.close()
    }
}

public enum PCM {
    public static func encode(_ samples: UnsafeBufferPointer<Float>, bitsPerSample: Int) -> Data {
        switch bitsPerSample {
        case 32:
            var out = Data(capacity: samples.count * 4)
            for s in samples { out.appendUInt32LE(UInt32(bitPattern: Int32(clampedScale(s, Double(Int32.max))))) }
            return out
        case 24:
            var out = Data(capacity: samples.count * 3)
            for s in samples {
                let v = Int32(clampedScale(s, 8_388_607))
                out.append(UInt8(truncatingIfNeeded: v))
                out.append(UInt8(truncatingIfNeeded: v >> 8))
                out.append(UInt8(truncatingIfNeeded: v >> 16))
            }
            return out
        default:
            var out = Data(count: samples.count * 2)
            out.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Int16.self)
                for (i, s) in samples.enumerated() { dst[i] = Int16(clampedScale(s, 32767)).littleEndian }
            }
            return out
        }
    }

    @inline(__always)
    static func clampedScale(_ s: Float, _ scale: Double) -> Double {
        let v = Double(s.isFinite ? s : 0) * scale
        return min(scale, max(-scale - 1, v.rounded()))
    }

    /// Largest absolute integer sample in a little-endian PCM buffer.
    public static func peak(_ data: Data, bitsPerSample: Int) -> Int {
        var peak = 0
        data.withUnsafeBytes { raw in
            switch bitsPerSample {
            case 16:
                let n = raw.count / 2
                for i in 0..<n {
                    let v = Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
                    let a = v == Int(Int16.min) ? 32768 : abs(v)
                    if a > peak { peak = a }
                }
            case 24:
                let n = raw.count / 3
                for i in 0..<n {
                    let b0 = Int32(raw[i * 3]), b1 = Int32(raw[i * 3 + 1]), b2 = Int32(Int8(bitPattern: raw[i * 3 + 2]))
                    let v = Int(b0 | (b1 << 8) | (b2 << 16))
                    if abs(v) > peak { peak = abs(v) }
                }
            case 32:
                let n = raw.count / 4
                for i in 0..<n {
                    let v = Int(Int32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int32.self)))
                    if abs(v) > peak { peak = abs(v) }
                }
            default:
                break
            }
        }
        return peak
    }

    /// Decode 16-bit little-endian PCM into Float samples in [-1, 1].
    public static func decodeInt16(_ data: Data) -> [Float] {
        let n = data.count / 2
        var out = [Float](repeating: 0, count: n)
        data.withUnsafeBytes { raw in
            for i in 0..<n {
                out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
            }
        }
        return out
    }
}

extension Data {
    public func readUInt16LE(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return UInt16(self[startIndex + offset]) | (UInt16(self[startIndex + offset + 1]) << 8)
    }

    public func readUInt32LE(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(self[startIndex + offset + i]) << (8 * UInt32(i)) }
        return v
    }

    public mutating func appendUInt16LE(_ v: UInt16) {
        append(UInt8(v & 0xFF)); append(UInt8(v >> 8))
    }

    public mutating func appendUInt32LE(_ v: UInt32) {
        for i in 0..<4 { append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) }
    }
}
