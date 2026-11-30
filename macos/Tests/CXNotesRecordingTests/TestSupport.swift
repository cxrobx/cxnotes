import XCTest
import Foundation
import CXNotesKit
@testable import CXNotesRecording

/// Shared fixtures for the recording tests.
enum TestWAV {
    /// 16 kHz 16-bit mono WAV whose samples come from `sampleAt`.
    @discardableResult
    static func write(_ path: String, sampleCount: Int, sampleRate: Int = 16000, _ sampleAt: (Int) -> Int) -> String {
        var data = WAVHeader.canonical(format: WAVFormat(sampleRate: sampleRate, channels: 1, bitsPerSample: 16),
                                       dataBytes: sampleCount * 2)
        var body = Data(count: sampleCount * 2)
        body.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount { dst[i] = Int16(clamping: sampleAt(i)).littleEndian }
        }
        data.append(body)
        FS.mkdirp(path.deletingLastPathComponent)
        FileManager.default.createFile(atPath: path, contents: data)
        return path
    }

    static func samples(_ path: String) -> [Int16] {
        guard let d = FileManager.default.contents(atPath: path), d.count > 44 else { return [] }
        let body = d.subdata(in: 44..<d.count)
        return body.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
    }
}

func makeTempDir(_ prefix: String = "cxnotes-rec-") -> String {
    let dir = join(NSTemporaryDirectory(), prefix + UUID().uuidString)
    FS.mkdirp(dir)
    return dir
}

func soxOrSkip() throws -> String {
    guard let sox = BinaryResolver().resolve("sox") else { throw XCTSkip("sox not installed") }
    return sox
}
