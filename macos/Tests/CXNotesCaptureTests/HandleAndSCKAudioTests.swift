import Foundation
import XCTest
@testable import CXNotesCapture
import CXNotesKit

final class InProcessHelperHandleTests: XCTestCase {
    func testFinishIsIdempotentAndSilencesLaterOutput() async {
        let io = CapturedIO()
        let handle = InProcessHelperHandle(kind: .sckAudio, io: io.io)
        handle.err("STATUS: one")
        handle.finish(4)
        handle.finish(0)
        handle.err("after exit")
        XCTAssertEqual(handle.exitStatus, 4)
        XCTAssertTrue(handle.hasExited)
        XCTAssertEqual(io.stderr, ["STATUS: one"])
        let code = await handle.waitForExit()
        XCTAssertEqual(code, 4)
    }

    func testMultiLineOutputBecomesLinesWithoutATrailingEmptyOne() {
        XCTAssertEqual(InProcessHelperHandle.lines("a\nb\n"), ["a", "b"])
        XCTAssertEqual(InProcessHelperHandle.lines("[\n]"), ["[", "]"])
        XCTAssertEqual(InProcessHelperHandle.lines("null"), ["null"])
    }

    func testTerminateWithoutAHandlerDiesOfTheSignal() {
        let handle = InProcessHelperHandle(kind: .calendar, io: HelperIO())
        handle.terminate()
        XCTAssertEqual(handle.exitStatus, SIGTERM)
        XCTAssertEqual(handle.unhandledSignal, SIGTERM)
    }

    func testTerminateCallsTheHandlerOnceAndAnEarlyTerminateIsNotLost() {
        let handle = InProcessHelperHandle(kind: .slides, io: HelperIO())
        let calls = Box(0)
        handle.onTerminate { calls.value += 1 }
        handle.terminate()
        handle.terminate()
        XCTAssertEqual(calls.value, 1)
        XCTAssertFalse(handle.hasExited, "the handler decides when it has finished")

    }

    func testForceKillReportsNineAndTearsDown() {
        let handle = InProcessHelperHandle(kind: .callTap, io: HelperIO())
        let torn = Box(false)
        handle.onForceKill { torn.value = true }
        handle.forceKill()
        XCTAssertEqual(handle.exitStatus, SIGKILL)
        XCTAssertTrue(torn.value)
    }
}

final class SCKAudioArgumentTests: XCTestCase {
    func testCheckWinsAnywhere() {
        XCTAssertEqual(SCKAudioHelper.parse(["/x.wav", "--check"]).command, .check)
        XCTAssertEqual(SCKAudioHelper.parse(["--check"]).command, .check)
    }

    func testNoArgumentsIsUsageExitOne() {
        let p = SCKAudioHelper.parse([])
        XCTAssertEqual(p.exitCode, 1)
        XCTAssertEqual(p.stderr, [SCKAudioHelper.usage])
    }

    func testDefaultsAreTheShippedOnes() {
        // `.excluding` is the default and `including` is never auto-selected (gotcha #15).
        XCTAssertEqual(SCKAudioHelper.parse(["/x.wav"]).command,
                       .capture(SCKAudioOptions(outputPath: "/x.wav", sampleRate: 48000, channels: 2, bitDepth: 16, filterShape: .excluding)))
    }

    func testFlagsParse() {
        let p = SCKAudioHelper.parse(["/x.wav", "--sample-rate", "44100", "--channels", "1", "--bit-depth", "24", "--filter-shape", "including"])
        XCTAssertEqual(p.command, .capture(SCKAudioOptions(outputPath: "/x.wav", sampleRate: 44100, channels: 1, bitDepth: 24, filterShape: .including)))
        XCTAssertEqual(p.stderr, [])
    }

    func testBadValuesExitOneWithTheBinarysError() {
        XCTAssertEqual(SCKAudioHelper.parse(["/x.wav", "--sample-rate", "fast"]).stderr, ["ERROR: Invalid --sample-rate value"])
        XCTAssertEqual(SCKAudioHelper.parse(["/x.wav", "--channels"]).stderr, ["ERROR: Invalid --channels value"])
        XCTAssertEqual(SCKAudioHelper.parse(["/x.wav", "--bit-depth", "x"]).exitCode, 1)
        let shape = SCKAudioHelper.parse(["/x.wav", "--filter-shape", "display"])
        XCTAssertEqual(shape.exitCode, 1)
        XCTAssertEqual(shape.stderr, ["ERROR: --filter-shape must be 'including' or 'excluding'"])
    }

    func testUnknownArgumentWarnsAndContinues() {
        let p = SCKAudioHelper.parse(["/x.wav", "--loud", "--channels", "1"])
        XCTAssertEqual(p.stderr, ["WARNING: Unknown argument: --loud"])
        XCTAssertEqual(p.command, .capture(SCKAudioOptions(outputPath: "/x.wav", channels: 1)))
    }
}

final class SCKAudioSessionTests: XCTestCase {
    func testCheckReportsPermittedOrDenied() async {
        let ok = await helpers(.test()).run(.sckAudio, arguments: ["--check"], timeout: 5)
        XCTAssertEqual(ok.exitCode, 0)
        XCTAssertEqual(ok.stderr, "STATUS: ScreenCaptureKit available and permitted\n")

        let denied = await helpers(.test(sckCheck: { throw NotPermitted() })).run(.sckAudio, arguments: ["--check"], timeout: 5)
        XCTAssertEqual(denied.exitCode, 2)
        XCTAssertTrue(denied.stderr.hasPrefix("ERROR: The user declined"))
    }

    func testBadArgumentsExitOneBeforeAnyCapture() async {
        let audio = Box<FakeAudioCapture?>(nil)
        let r = await helpers(.test(audio: audio)).run(.sckAudio, arguments: ["/x.wav", "--channels", "two"], timeout: 5)
        XCTAssertEqual(r.exitCode, 1)
        XCTAssertEqual(r.stderr, "ERROR: Invalid --channels value\n")
        XCTAssertNil(audio.value)
    }

    func testPermissionDeniedAtStartIsExitTwo() async {
        let r = await helpers(.test(audioStartError: CaptureError.permissionDenied)).run(.sckAudio, arguments: ["/x.wav"], timeout: 5)
        XCTAssertEqual(r.exitCode, 2)
        XCTAssertTrue(r.stderr.contains("ERROR: Screen Recording permission denied."))
    }

    func testOtherStartErrorsAreExitOne() async {
        let r = await helpers(.test(audioStartError: CaptureError.noDisplayFound)).run(.sckAudio, arguments: ["/x.wav"], timeout: 5)
        XCTAssertEqual(r.exitCode, 1)
        XCTAssertTrue(r.stderr.contains("ERROR: No display found for audio capture."))
    }

    /// The JS waits for this exact line (`proc.cxCapturing`), and SIGTERM must
    /// finalise the WAV header before exiting 0 (invariant #21).
    func testTerminateFinalisesTheWavAndExitsZero() throws {
        let dir = tempDir()
        let path = (dir as NSString).appendingPathComponent("system.wav")
        let audio = Box<FakeAudioCapture?>(nil)
        let io = CapturedIO()
        let handle = try helpers(.test(audio: audio)).startInProcess(.sckAudio, arguments: [path], io: io.io)

        XCTAssertTrue(io.waitFor { $0.stderr.contains { $0.contains("STATUS: Capturing system audio") } })
        XCTAssertEqual(io.stderr.first, "STATUS: Initialising capture (sample rate: 48000, channels: 2, bit depth: 16)")
        XCTAssertEqual(io.stderr[1], "STATUS: Output: \(path)")

        handle.terminate()
        wait(for: [io.exited], timeout: 5)
        XCTAssertEqual(io.exitCode, 0)
        XCTAssertTrue(io.stderr.contains("STATUS: Signal received, stopping capture..."))
        XCTAssertEqual(audio.value?.stopped, true)

        let header = try XCTUnwrap(wavHeader(path))
        XCTAssertEqual(header.data, 40, "10 stereo 16-bit frames")
        XCTAssertEqual(header.riff, 76)
        XCTAssertEqual(header.channels, 2)
        XCTAssertEqual(header.rate, 48000)
    }

    func testStreamDeathIsExitFour() throws {
        let path = (tempDir() as NSString).appendingPathComponent("system.wav")
        let audio = Box<FakeAudioCapture?>(nil)
        let io = CapturedIO()
        _ = try helpers(.test(audio: audio)).startInProcess(.sckAudio, arguments: [path], io: io.io)
        XCTAssertTrue(io.waitFor { $0.stderr.contains { $0.contains("STATUS: Capturing system audio") } })
        audio.value?.killStream()
        wait(for: [io.exited], timeout: 5)
        XCTAssertEqual(io.exitCode, CaptureHelperKind.exitStreamDied)
        XCTAssertEqual(try XCTUnwrap(wavHeader(path)).data, 40)
    }

    /// The quit drain reaches an in-process capture and the grace lets it
    /// finalise (invariant #21).
    func testRegistryShutdownDrainsTheCapture() async throws {
        let registry = ProcessRegistry(graceMs: 2000)
        let path = (tempDir() as NSString).appendingPathComponent("system.wav")
        let audio = Box<FakeAudioCapture?>(nil)
        let io = CapturedIO()
        _ = try helpers(.test(audio: audio), registry: registry).startInProcess(.sckAudio, arguments: [path], io: io.io)
        XCTAssertTrue(io.waitFor { $0.stderr.contains { $0.contains("STATUS: Capturing system audio") } })
        XCTAssertEqual(registry.count, 1)

        let result = await registry.shutdown()
        XCTAssertEqual(result.termed, 1)
        XCTAssertEqual(result.killed, 0)
        XCTAssertEqual(io.exitCode, 0)
        XCTAssertEqual(try XCTUnwrap(wavHeader(path)).data, 40)
        XCTAssertEqual(registry.count, 0)
    }

    func testForceKillAbandons() throws {
        let path = (tempDir() as NSString).appendingPathComponent("system.wav")
        let audio = Box<FakeAudioCapture?>(nil)
        let io = CapturedIO()
        let handle = try helpers(.test(audio: audio)).startInProcess(.sckAudio, arguments: [path], io: io.io)
        XCTAssertTrue(io.waitFor { $0.stderr.contains { $0.contains("STATUS: Capturing system audio") } })
        handle.forceKill()
        XCTAssertEqual(handle.exitStatus, SIGKILL)
        XCTAssertEqual(audio.value?.abandoned, true)
    }
}

final class SCKWAVWriterTests: XCTestCase {
    private func floats(_ values: [Float32]) -> Data { values.withUnsafeBytes { Data($0) } }

    private func int16s(_ data: Data) -> [Int16] {
        stride(from: 0, to: data.count, by: 2).map { Int16(bitPattern: data.readUInt16LE(at: $0)) }
    }

    func testInterleavedConversionClampsAndTruncates() {
        let out = SCKWAVWriter.convert(floats([0, 0.5, -0.5, 1, -1, 2, -2, .nan]), nonInterleaved: false, inputChannels: 2, channels: 2)
        // Int16(0.5 * 32767) truncates to 16383; ±2 clamps; NaN reads as silence.
        XCTAssertEqual(int16s(out), [0, 16383, -16383, 32767, -32767, 32767, -32767, 0])
    }

    func testPlanarInputIsInterleaved() {
        // [L0 L1 L2][R0 R1 R2]
        let out = SCKWAVWriter.convert(floats([0.1, 0.2, 0.3, -0.1, -0.2, -0.3]), nonInterleaved: true, inputChannels: 2, channels: 2)
        XCTAssertEqual(int16s(out), [3276, -3276, 6553, -6553, 9830, -9830])
    }

    func testFinaliseWritesSizesAndIsIdempotent() throws {
        let path = (tempDir() as NSString).appendingPathComponent("a.wav")
        let writer = try SCKWAVWriter(outputPath: path, sampleRate: 16000, channels: 1, bitDepth: 16)
        try writer.writeFloat32(floats([0.1, 0.2, 0.3]), nonInterleaved: false, inputChannels: 1)
        try writer.finalise()
        try writer.finalise()
        let h = try XCTUnwrap(wavHeader(path))
        XCTAssertEqual(h.data, 6)
        XCTAssertEqual(h.riff, 42)
        XCTAssertEqual(h.rate, 16000)
        XCTAssertEqual(h.channels, 1)
        XCTAssertEqual(h.bits, 16)
    }

    func testUnwritablePathIsFileCreationFailed() {
        XCTAssertThrowsError(try SCKWAVWriter(outputPath: "/dev/null/nope/a.wav", sampleRate: 48000, channels: 2, bitDepth: 16)) { error in
            XCTAssertEqual((error as? CaptureError)?.localizedDescription, "Failed to create output file: /dev/null/nope/a.wav")
        }
    }
}
