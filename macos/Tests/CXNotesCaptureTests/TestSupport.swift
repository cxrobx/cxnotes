import Foundation
import XCTest
@testable import CXNotesCapture
import CXNotesKit

/// Collects a helper's output the way a parent process would see it.
final class CapturedIO: @unchecked Sendable {
    private let lock = NSLock()
    private var _stdout: [String] = []
    private var _stderr: [String] = []
    private var _exit: Int32?
    let exited = XCTestExpectation(description: "helper exited")

    var stdout: [String] { lock.lock(); defer { lock.unlock() }; return _stdout }
    var stderr: [String] { lock.lock(); defer { lock.unlock() }; return _stderr }
    var exitCode: Int32? { lock.lock(); defer { lock.unlock() }; return _exit }

    var io: HelperIO {
        HelperIO(
            onStdoutLine: { [self] line in lock.lock(); _stdout.append(line); lock.unlock() },
            onStderrLine: { [self] line in lock.lock(); _stderr.append(line); lock.unlock() },
            onExit: { [self] code in lock.lock(); _exit = code; lock.unlock(); exited.fulfill() }
        )
    }

    /// Wait until a stderr/stdout line satisfying `match` shows up.
    func waitFor(_ timeout: TimeInterval = 5, _ match: (CapturedIO) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if match(self) { return true }
            usleep(10_000)
        }
        return match(self)
    }
}

func tempDir(_ name: String = "cxcapture") -> String {
    let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("\(name)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

struct NotPermitted: LocalizedError {
    var errorDescription: String? { "The user declined TCCs for application, window, display capture" }
}

/// A system-audio capture that writes a real WAV through the real writer but
/// never touches ScreenCaptureKit.
final class FakeAudioCapture: SystemAudioCapturing, @unchecked Sendable {
    let options: SCKAudioOptions
    let sink: AudioCaptureSink
    var startError: Error?
    private(set) var writer: SCKWAVWriter?
    private(set) var stopped = false
    private(set) var abandoned = false

    init(options: SCKAudioOptions, sink: AudioCaptureSink, startError: Error? = nil) {
        self.options = options
        self.sink = sink
        self.startError = startError
    }

    func start() async throws {
        if let startError { throw startError }
        let writer = try SCKWAVWriter(outputPath: options.outputPath, sampleRate: options.sampleRate,
                                      channels: options.channels, bitDepth: options.bitDepth)
        // 10 interleaved stereo frames of a half-scale ramp.
        var samples = [Float32]()
        for i in 0..<20 { samples.append(Float32(i) / 40) }
        try writer.writeFloat32(samples.withUnsafeBytes { Data($0) }, nonInterleaved: false, inputChannels: 2)
        self.writer = writer
        sink.stderr("STATUS: Recording started")
    }

    /// Thrown by `stop()` (e.g. a teardown still pending at the deadline).
    var stopError: Error?
    func stop() async throws {
        stopped = true
        if let stopError { throw stopError }
        try writer?.finalise()
        sink.stderr("STATUS: Recording stopped")
    }

    func abandon() {
        abandoned = true
        try? writer?.finalise()
    }

    /// What the delegate does on a dead stream.
    func killStream() {
        try? writer?.finalise()
        sink.streamDied()
    }
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

extension CaptureHooks {
    /// Hooks that never reach ScreenCaptureKit, Core Audio or EventKit.
    static func test(
        sckCheck: @escaping () async throws -> Void = {},
        audio: Box<FakeAudioCapture?> = Box(nil),
        audioStartError: Error? = nil,
        slideCheck: @escaping () async throws -> Void = {},
        callBackend: CallTapBackend? = nil,
        calendar: CalendarBackend = .fake()
    ) -> CaptureHooks {
        CaptureHooks(
            sckCheck: sckCheck,
            makeSystemAudioCapture: { options, sink in
                let fake = FakeAudioCapture(options: options, sink: sink, startError: audioStartError)
                audio.value = fake
                return fake
            },
            slideCheck: slideCheck,
            callBackend: { callBackend },
            calendar: calendar
        )
    }
}

extension CalendarBackend {
    static func fake(
        state: CalendarAccessState = .granted,
        requestResult: CalendarAccessState = .granted,
        upcoming: [CalendarEventRecord] = [],
        current: CalendarEventRecord? = nil,
        requested: Box<Int> = Box(0),
        windowSeen: Box<Int?> = Box(nil),
        requestDelay: TimeInterval = 0
    ) -> CalendarBackend {
        CalendarBackend(
            accessState: { state },
            requestAccess: {
                requested.value += 1
                if requestDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(requestDelay * 1e9)) }
                return requestResult
            },
            upcoming: { windowSeen.value = $0; return upcoming },
            current: { current }
        )
    }
}

func helpers(_ hooks: CaptureHooks, registry: ProcessRegistry = ProcessRegistry()) -> InProcessCaptureHelpers {
    InProcessCaptureHelpers(registry: registry, hooks: hooks)
}

func wavHeader(_ path: String) -> (riff: UInt32, data: UInt32, channels: UInt16, rate: UInt32, bits: UInt16)? {
    guard let d = FileManager.default.contents(atPath: path), d.count >= 44 else { return nil }
    return (d.readUInt32LE(at: 4), d.readUInt32LE(at: 40), d.readUInt16LE(at: 22), d.readUInt32LE(at: 24), d.readUInt16LE(at: 34))
}
