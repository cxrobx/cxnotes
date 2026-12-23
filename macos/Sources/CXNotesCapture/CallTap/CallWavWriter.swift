import Foundation

// Port of native/call-audio-tap/Sources/WavWriter.swift, unchanged in
// behaviour. Deliberately NOT Kit's `WAVWriter`: that one keeps the header
// sizes current, and this one must not (see below).

/// 16-bit mono PCM WAV, written at whatever rate the tap delivers.
///
/// The header's two size fields stay ZERO until `close()`. That is deliberate:
/// `repairWavHeader` only repairs a header whose sizes are both zero, so a
/// capture killed without a clean stop leaves a file the app can still fix.
/// Patching the sizes periodically would leave stale non-zero values that the
/// repair then refuses to touch.
///
/// Every write goes through the THROWING `FileHandle` API. The legacy
/// `write(_:)` raises an Objective-C exception on ENOSPC/EFBIG, which used to
/// end only the helper process; in-process it would abort the whole app,
/// system audio included. A failed write is recorded in `writeError` and the
/// writer stops writing; the watcher closes the segment and reports it.
///
/// Resampling to 16 kHz happens later, in sox, at mix time. Keeping the native
/// rate here means a wrong rate can be corrected afterwards from the measured
/// frame count, which a file already resampled from the wrong rate cannot.
final class CallWavWriter {
    let url: URL
    let sampleRate: Int
    /// `var` so a test can swap in a handle whose writes fail.
    var handle: FileHandle
    private(set) var frames = 0
    private(set) var writeError: Error?
    private var closed = false

    init(url: URL, sampleRate: Int) throws {
        self.url = url
        self.sampleRate = sampleRate
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: url.path) else {
            throw NSError(domain: "WavWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot open \(url.path)"])
        }
        self.handle = handle
        do {
            try handle.write(contentsOf: Self.header(sampleRate: sampleRate, dataBytes: 0, placeholder: true))
        } catch {
            try? handle.close()
            throw error
        }
    }

    /// Append Float32 samples in [-1, 1] as Int16.
    func append(_ samples: UnsafePointer<Float>, count: Int) {
        guard !closed, writeError == nil, count > 0 else { return }
        var data = Data(count: count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let sample = samples[i].isNaN ? 0 : samples[i]
                let clamped = max(-1.0, min(1.0, sample))
                out[i] = Int16(clamped * 32767).littleEndian
            }
        }
        do {
            try handle.write(contentsOf: data)
            frames += count
        } catch {
            // Disk full or file too large: stop here. What reached the disk
            // stays valid — `close()` still writes a header for those frames.
            writeError = error
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        let dataBytes = frames * 2
        // A failure here leaves the zero-size header, which `repairWavHeader`
        // fixes from the file size — the same as a killed capture.
        do {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Self.header(sampleRate: sampleRate, dataBytes: dataBytes, placeholder: false))
        } catch {
            if writeError == nil { writeError = error }
        }
        try? handle.close()
    }

    static func header(sampleRate: Int, dataBytes: Int, placeholder: Bool) -> Data {
        var data = Data()
        func u32(_ v: UInt32) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 4)) }
        func u16(_ v: UInt16) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 2)) }
        data.append(contentsOf: Array("RIFF".utf8))
        u32(placeholder ? 0 : UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        u32(16)
        u16(1)                       // PCM
        u16(1)                       // mono
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))  // byte rate
        u16(2)                       // block align
        u16(16)                      // bits per sample
        data.append(contentsOf: Array("data".utf8))
        u32(placeholder ? 0 : UInt32(dataBytes))
        return data
    }
}
