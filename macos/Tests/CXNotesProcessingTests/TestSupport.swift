import CXNotesKit
import Foundation
import XCTest
@testable import CXNotesProcessing

/// Fixtures live beside the tests and are read by path (Package.swift declares
/// no resources). The prompt fixtures were captured from the JS summariser
/// with its spawn stubbed out, so a byte comparison pins prompt parity.
enum Fixtures {
    static let dir = join((#filePath as String).deletingLastPathComponent, "Fixtures")

    static func text(_ name: String) -> String {
        FS.readText(join(dir, name)) ?? { XCTFail("missing fixture \(name)"); return "" }()
    }

    /// The invented vault profile from `services/vaultProfile.fixture.js`.
    static let profile: VaultProfile = {
        guard let raw = JSONFile.read(join(dir, "vault-profile.json")) else { return VaultProfile() }
        return VaultProfile.normalise(raw)
    }()
}

func makeTempDir(_ prefix: String = "cxnotes-proc-") -> String {
    let dir = join(NSTemporaryDirectory(), prefix + UUID().uuidString)
    FS.mkdirp(dir)
    return dir
}

/// A command runner that records invocations and replies from a script.
final class FakeRunner: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var invocations: [CommandInvocation] = []
    var reply: (CommandInvocation) -> CommandOutcome

    init(reply: @escaping (CommandInvocation) -> CommandOutcome) { self.reply = reply }

    var runner: CommandRunner {
        { [self] inv in
            lock.lock(); invocations.append(inv); lock.unlock()
            return reply(inv)
        }
    }

    var bins: [String] { lock.lock(); defer { lock.unlock() }; return invocations.map { $0.executable.lastPathComponent } }
}

/// A 16 kHz mono PCM16 WAV: a quiet room everywhere, a speech-level tone
/// inside the loud spans (the JS test's `writeWav`).
func writeTestWav(_ file: String, seconds: Double, loudAt: (Double) -> Bool) {
    let sr = 16000
    let n = Int(jsRound(seconds * Double(sr)))
    var data = Data(capacity: 44 + n * 2)
    data.append(WAVHeader.canonical(format: WAVFormat(sampleRate: sr, channels: 1, bitsPerSample: 16), dataBytes: n * 2))
    var samples = [Int16](repeating: 0, count: n)
    for i in 0..<n {
        let t = Double(i) / Double(sr)
        samples[i] = loudAt(t) ? Int16(jsRound(6000 * sin(Double(i) / 7))) : Int16((i * 7919) % 41 - 20)
    }
    samples.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: UInt8.self), count: n * 2)) }
    FS.mkdirp(file.deletingLastPathComponent)
    FileManager.default.createFile(atPath: file, contents: data)
}

func XCTAssertMatches(_ text: String?, _ pattern: String, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(RX.test(pattern, text ?? ""), "\(message) — /\(pattern)/ did not match: \(text ?? "nil")", file: file, line: line)
}

func XCTAssertNotMatches(_ text: String?, _ pattern: String, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(RX.test(pattern, text ?? ""), "\(message) — /\(pattern)/ matched: \(text ?? "nil")", file: file, line: line)
}
