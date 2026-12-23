import XCTest
import Foundation
@testable import CXNotesKit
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

/// A helper handle the test drives: emit lines, exit with a code, and see
/// which signals the code under test sent.
final class FakeHelperHandle: HelperHandle, ProcessIdentified, @unchecked Sendable {
    var pid: Int32 = 0
    let kind: CaptureHelperKind
    let arguments: [String]
    let io: HelperIO
    private let lock = NSLock()
    private var _signals: [String] = []
    private var _exit: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    /// Exit code to report when terminated (nil = ignore SIGTERM, like a hung helper).
    var exitOnTerminate: Int32? = 0
    var exitOnKill: Int32? = 9
    /// Runs on terminate, before the exit — e.g. finalise the WAV file.
    var onTerminate: (() -> Void)?

    init(kind: CaptureHelperKind = .sckAudio, arguments: [String] = [], io: HelperIO = HelperIO(), pid: Int32 = 0) {
        self.kind = kind; self.arguments = arguments; self.io = io; self.pid = pid
    }

    var signals: [String] { lock.lock(); defer { lock.unlock() }; return _signals }
    var exitStatus: Int32? { lock.lock(); defer { lock.unlock() }; return _exit }
    var hasExited: Bool { exitStatus != nil }

    func stdout(_ line: String) { io.onStdoutLine(line) }
    func stderr(_ line: String) { io.onStderrLine(line) }

    func exit(_ code: Int32) {
        lock.lock()
        if _exit != nil { lock.unlock(); return }
        _exit = code
        let w = waiters; waiters = []
        lock.unlock()
        io.onExit(code)
        w.forEach { $0.resume(returning: code) }
    }

    /// Report the exit status NOW but deliver `onExit` only on
    /// `deliverDeferredExit()` — the in-process handle's real ordering (status
    /// first, callback after), which lets a reader see the capture dead before
    /// its exit is handled.
    private var deferredExit: Int32?
    func exitDeferringCallback(_ code: Int32) {
        lock.lock()
        if _exit != nil { lock.unlock(); return }
        _exit = code; deferredExit = code
        let w = waiters; waiters = []
        lock.unlock()
        w.forEach { $0.resume(returning: code) }
    }
    func deliverDeferredExit() {
        lock.lock(); let c = deferredExit; deferredExit = nil; lock.unlock()
        if let c { io.onExit(c) }
    }

    func terminate() {
        lock.lock(); _signals.append("SIGTERM"); lock.unlock()
        guard !hasExited else { return }
        onTerminate?()
        if let c = exitOnTerminate { exit(c) }
    }

    func forceKill() {
        lock.lock(); _signals.append("SIGKILL"); lock.unlock()
        if let c = exitOnKill { exit(c) }
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { c in
            lock.lock()
            if let e = _exit { lock.unlock(); c.resume(returning: e); return }
            waiters.append(c)
            lock.unlock()
        }
    }
}

/// A scriptable `CaptureHelpers`.
final class FakeCaptureHelpers: CaptureHelpers, @unchecked Sendable {
    private let lock = NSLock()
    var available: Set<CaptureHelperKind> = Set(CaptureHelperKind.allCases)
    var startError: Error?
    /// Called synchronously inside `start`, after the handle exists.
    var onStart: ((FakeHelperHandle) -> Void)?
    var runResult: (CaptureHelperKind, [String]) -> HelperRunResult = { _, _ in
        HelperRunResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    }
    private var _started: [FakeHelperHandle] = []
    private var _runs: [(CaptureHelperKind, [String])] = []

    var started: [FakeHelperHandle] { lock.lock(); defer { lock.unlock() }; return _started }
    var runs: [(CaptureHelperKind, [String])] { lock.lock(); defer { lock.unlock() }; return _runs }
    func started(_ kind: CaptureHelperKind) -> [FakeHelperHandle] { started.filter { $0.kind == kind } }

    func isAvailable(_ kind: CaptureHelperKind) -> Bool { available.contains(kind) }

    func start(_ kind: CaptureHelperKind, arguments: [String], io: HelperIO) throws -> HelperHandle {
        if let startError { throw startError }
        let h = FakeHelperHandle(kind: kind, arguments: arguments, io: io)
        lock.lock(); _started.append(h); lock.unlock()
        onStart?(h)
        return h
    }

    func run(_ kind: CaptureHelperKind, arguments: [String], timeout: TimeInterval?) async -> HelperRunResult {
        lock.lock(); _runs.append((kind, arguments)); lock.unlock()
        return runResult(kind, arguments)
    }
}

/// A gate an async fake waits on until the test opens it — how the races
/// below hold one side of a window open without sleeps or live capture.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var _arrivals = 0

    var arrivals: Int { lock.withLock { _arrivals } }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                _arrivals += 1
                if isOpen { return true }
                waiters.append(c)
                return false
            }
            if resumeNow { c.resume() }
        }
    }

    func open() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

/// Poll until `condition` holds (or ~2 s pass).
func until(_ condition: () -> Bool) async {
    for _ in 0..<1000 where !condition() { try? await Task.sleep(nanoseconds: 2_000_000) }
}
