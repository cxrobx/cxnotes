import Foundation
import ScreenCaptureKit
import CoreMedia
import CXNotesKit

// Port of native/sck-audio-capture/Sources/AudioCapture.swift + WAVWriter.swift.
// Internals are kept verbatim; the only changes are that output goes through a
// sink instead of `fputs(stderr)`, stream death calls back instead of
// `exit(EXIT_STREAM_DIED)`, and a stop that lands while `start()` is still
// awaiting ScreenCaptureKit tears the just-started stream down (a killed
// process took its stream with it; an in-process one would keep running).

/// Errors that can occur during audio capture
enum CaptureError: Error, LocalizedError {
    case permissionDenied
    case noDisplayFound
    case streamStartFailed(String)
    case fileCreationFailed(String)
    case bufferCopyFailed
    case alreadyRunning
    /// The stop deadline passed while a rejected start was still tearing its
    /// stream down; the WAV is finalised when that completes.
    case teardownPending

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission denied. Grant permission in System Settings > Privacy & Security > Screen Recording."
        case .noDisplayFound:
            return "No display found for audio capture."
        case .streamStartFailed(let reason):
            return "Failed to start audio stream: \(reason)"
        case .fileCreationFailed(let path):
            return "Failed to create output file: \(path)"
        case .bufferCopyFailed:
            return "Failed to copy audio buffer data."
        case .alreadyRunning:
            return "Audio capture is already running."
        case .teardownPending:
            return "The audio stream had not finished stopping by the deadline; the WAV is finalised when it does."
        }
    }
}

/// Which `SCContentFilter` shape to build.
///
/// The two produce different internal audio paths and have opposite failure
/// modes, so the choice is explicit rather than implied by whichever initialiser
/// happened to be typed. `--filter-shape` exists to A/B them in situ, because
/// which one works has now changed twice (gotcha #15). See `buildFilter`.
public enum FilterShape: String, Sendable {
    /// `display:including:apps:` — taps each listed application's audio.
    case including
    /// `display:excludingApplications:` — the display's audio mix. The default.
    case excluding
}

/// Exit code used when the capture dies mid-session.
///
/// This is the whole point of the code: the parent watches `exit` and can only
/// react to a *non-zero* status. A stream that self-terminates and then lets the
/// process idle to `exit 0` is indistinguishable from a healthy recording, which
/// is how a 29-minute meeting was captured as 114 seconds of audio followed by
/// nothing, and reported as complete.
let EXIT_STREAM_DIED: Int32 = CaptureHelperKind.exitStreamDied

/// How often to fold newly-launched applications into the live content filter.
///
/// Four seconds is chosen against what it is racing: a person clicks a meeting
/// link, the app launches, and they start talking. Missing the first few seconds
/// of pleasantries is survivable; missing the meeting is not. Each tick costs one
/// `SCShareableContent` enumeration, and only reinstalls the filter when the
/// application set actually changed.
let FILTER_REFRESH_INTERVAL: DispatchTimeInterval = .seconds(4)

/// Where a system-audio capture reports. `stderr` is a line (no newline).
struct AudioCaptureSink: Sendable {
    var stderr: @Sendable (String) -> Void
    /// The stream died on its own; the WAV has already been finalised.
    var streamDied: @Sendable () -> Void
}

/// What the SCK audio entry point drives. A protocol so the session plumbing
/// (terminate → finalise → exit 0, stream death → exit 4) is testable without
/// a real ScreenCaptureKit stream.
protocol SystemAudioCapturing: AnyObject, Sendable {
    func start() async throws
    func stop() async throws
    /// SIGKILL: tear down without waiting. Never blocks.
    func abandon()
}

/// Captures system audio using ScreenCaptureKit and writes it to a WAV file.
///
/// Uses SCStream with audio-only configuration (no display capture).
/// Implements SCStreamOutput to receive CMSampleBuffer audio frames.
@available(macOS 13.0, *)
final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, SystemAudioCapturing, @unchecked Sendable {
    private let outputPath: String
    private let sampleRate: Int
    private let channels: Int
    private let bitDepth: Int
    private let filterShape: FilterShape
    private let sink: AudioCaptureSink

    private var wavWriter: SCKWAVWriter?

    /// Stream, running flag and stop request, under ONE lock, so a `stop()`
    /// can never fall between `start()`'s "was a stop requested?" check and
    /// its publication of the stream (second review, item 3).
    private let life = StreamLifecycle<SCStream>()
    private var isRunning: Bool { life.isRunning }
    private var stream: SCStream? { life.currentStream }

    /// Audio buffers arrive here IN ORDER. A concurrent global queue let two
    /// consecutive buffers race for the writer lock and land out of order in
    /// the WAV (second review, item 7).
    private let audioQueue = DispatchQueue(label: "io.cxnotes.sck.audio", qos: .userInitiated)

    /// Guards `wavWriter`. Audio arrives on the sample-handler queue while
    /// `stop()` and the stream-death path finalise from other queues; the
    /// writer rewrites the header in place, so an interleaved write would
    /// land audio in the middle of the header.
    private let writerLock = NSLock()

    /// The application set the live filter was built from, as PIDs.
    ///
    /// Kept so each refresh can ask "has anything actually changed?" — rebuilding
    /// and reinstalling an identical filter every few seconds is churn on a live
    /// audio path for no benefit.
    private var capturedPIDs: Set<pid_t> = []
    private var refreshTimer: DispatchSourceTimer?
    private let refreshQueue = DispatchQueue(label: "io.cxnotes.sck.filter-refresh")
    /// Set while a refresh is in flight, so a slow `SCShareableContent` fetch
    /// cannot stack up overlapping updates behind it. Guarded by `refreshLock`
    /// because it is set on the timer queue and cleared from a Task.
    private var isRefreshing = false
    private let refreshLock = NSLock()

    init(outputPath: String, sampleRate: Int = 48000, channels: Int = 2, bitDepth: Int = 16,
         filterShape: FilterShape = .excluding, sink: AudioCaptureSink) {
        self.outputPath = outputPath
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitDepth = bitDepth
        self.filterShape = filterShape
        self.sink = sink
        super.init()
    }

    private func installWriter(_ writer: SCKWAVWriter) {
        writerLock.lock(); wavWriter = writer; writerLock.unlock()
    }

    /// Start capturing system audio
    func start() async throws {
        guard life.beginStart() else {
            // Stopped before it began: nothing to start, nothing to report.
            if life.wasStopRequested { return }
            throw CaptureError.alreadyRunning
        }
        var settled = false
        defer { if !settled { life.abortStart() } }

        sink.stderr("DEBUG: Getting shareable content...")

        // Get shareable content (triggers permission prompt if needed)
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            let nsError = error as NSError
            if nsError.domain == "com.apple.screencapturekit" || nsError.code == -3801 {
                throw CaptureError.permissionDenied
            }
            throw CaptureError.streamStartFailed(error.localizedDescription)
        }

        sink.stderr("DEBUG: Got \(content.displays.count) displays, \(content.windows.count) windows")

        guard let display = content.displays.first else {
            throw CaptureError.noDisplayFound
        }

        let capturedApps = try capturableApplications(from: content)
        let filter = buildFilter(display: display, apps: capturedApps)
        capturedPIDs = Set(capturedApps.map { $0.processID })
        sink.stderr("DEBUG: Using \(filterShape.rawValue) filter, apps=\(capturedApps.count)")

        // Configure stream for audio-only capture
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = sampleRate
        config.channelCount = channels

        // Minimise display capture overhead (we only want audio)
        // Note: SCK requires reasonable display config even for audio-only capture
        config.width = 16
        config.height = 16
        config.minimumFrameInterval = CMTime(value: 1, timescale: 2) // 2 fps minimum

        sink.stderr("DEBUG: Creating WAV writer...")

        // Create WAV writer
        let writer = try SCKWAVWriter(outputPath: outputPath, sampleRate: sampleRate, channels: channels,
                                      bitDepth: bitDepth, log: sink.stderr)
        installWriter(writer)

        sink.stderr("DEBUG: Starting SCStream...")

        // Create and start stream
        // Both audio and screen outputs must be registered for SCK to deliver audio
        let captureStream = SCStream(filter: filter, configuration: config, delegate: self)
        try captureStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .global(qos: .background))
        try captureStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)

        // Use completion handler instead of async version to avoid Swift concurrency deadlocks
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            captureStream.startCapture { error in
                if let error = error {
                    continuation.resume(throwing: CaptureError.streamStartFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }

        // In-process only: a stop arrived while ScreenCaptureKit was starting.
        // The binary had already exited by now; here the stream would run on.
        guard life.publish(captureStream) else {
            // Still "starting" until the teardown below is done, so a stop()
            // waiting on the start cannot return over a live stream (third
            // review, item 8). The deferred abortStart() ends the start.
            try? await captureStream.stopCapture()
            try? finaliseWriter()
            return
        }
        settled = true

        startFilterRefresh()

        sink.stderr("STATUS: Recording started")
    }

    // MARK: - Content filter

    /// Everything running that is not us.
    ///
    /// `excludesCurrentProcessAudio` already covers our own output; dropping our
    /// PID from the list keeps the two consistent and the filter honest about
    /// what it is asking for. In-process, "us" is the app itself — which is
    /// what the helper's `excludesCurrentProcessAudio` was never able to say
    /// (the helper was a separate process from the app's own sounds).
    private func capturableApplications(from content: SCShareableContent) throws -> [SCRunningApplication] {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let apps = content.applications.filter { $0.processID != ownPid }

        guard !apps.isEmpty else {
            throw CaptureError.streamStartFailed("No capturable applications found")
        }
        return apps
    }

    /// Build the content filter.
    ///
    /// `.excluding` — the display's audio mix — is the default, and it is the
    /// default because it is the only one measured to work. Head-to-head on this
    /// machine (2026-08-14, ARK.driver loaded throughout, RME Babyface Pro as
    /// output), peak amplitude over a 440 Hz tone:
    ///
    ///     source running before capture   including 0.000000   excluding 0.014282
    ///     source launched after capture   including 0.000000   excluding 0.014282
    ///     audio starting after capture    including 0.000000   excluding 0.014282
    ///
    /// This reverses the earlier choice, which took `.including` to be the
    /// defence against the Rogue Amoeba ARK/ACE hijack (gotcha #5). ARK is
    /// loaded during the measurements above and `.excluding` is unaffected by
    /// it, which fits gotcha #5's own caveat that ARK being *loaded* looked
    /// necessary but was never sufficient.
    ///
    /// `.including` is kept reachable via `--filter-shape` because which shape
    /// works has now changed twice, and being able to A/B it against a live
    /// machine in thirty seconds is worth more than the lines it costs. It is
    /// never selected automatically — invariant #1 forbids a silent alternate
    /// path, and this is a diagnostic, not a fallback (gotcha #15).
    ///
    /// The cost of `.including` is also structural: its app list is a *snapshot*,
    /// so an application launched after the filter is built is never captured
    /// unless `refreshFilter()` folds it in.
    private func buildFilter(display: SCDisplay, apps: [SCRunningApplication]) -> SCContentFilter {
        switch filterShape {
        case .including:
            return SCContentFilter(display: display, including: apps, exceptingWindows: [])
        case .excluding:
            // Nothing to exclude by name — `excludesCurrentProcessAudio` on the
            // stream configuration already keeps our own output out of the mix.
            return SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        }
    }

    /// Poll for newly-launched applications and fold them into the live filter.
    ///
    /// Only the `.including` shape needs this, so on the shipped `.excluding`
    /// default this never runs — see `buildFilter`. It is kept because the
    /// snapshot defect it fixes would bite immediately if that default is ever
    /// flipped back, and flipping it is a one-flag change.
    private func startFilterRefresh() {
        guard filterShape == .including else { return }

        let timer = DispatchSource.makeTimerSource(queue: refreshQueue)
        timer.schedule(deadline: .now() + FILTER_REFRESH_INTERVAL, repeating: FILTER_REFRESH_INTERVAL)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.isRunning else { return }
            // Claimed under a lock rather than a bare Bool: the flag is set on
            // this timer's queue and cleared from the Task's context.
            guard self.beginRefreshIfIdle() else { return }
            Task { [weak self] in
                await self?.refreshFilter()
                self?.endRefresh()
            }
        }
        timer.resume()
        refreshTimer = timer
    }

    private func beginRefreshIfIdle() -> Bool {
        refreshLock.lock()
        defer { refreshLock.unlock() }

        if isRefreshing { return false }
        isRefreshing = true
        return true
    }

    private func endRefresh() {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        isRefreshing = false
    }

    private func stopFilterRefresh() {
        refreshTimer?.cancel()
        refreshTimer = nil
    }

    /// Re-enumerate applications and reinstall the filter if the set changed.
    ///
    /// Every failure here is a WARNING, never fatal: the running stream already
    /// has a working filter, and losing the apps that launched in the last few
    /// seconds is enormously better than tearing down a live capture. A failed
    /// update deliberately leaves `capturedPIDs` alone so the next tick retries.
    private func refreshFilter() async {
        guard isRunning, let stream = stream else { return }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            sink.stderr("WARNING: Filter refresh could not read shareable content: \(error.localizedDescription)")
            return
        }

        guard let display = content.displays.first else {
            sink.stderr("WARNING: Filter refresh found no display")
            return
        }

        let apps: [SCRunningApplication]
        do {
            apps = try capturableApplications(from: content)
        } catch {
            return  // Nothing capturable this tick; the existing filter stands.
        }

        let pids = Set(apps.map { $0.processID })
        guard pids != capturedPIDs else { return }

        let added = pids.subtracting(capturedPIDs).count
        let removed = capturedPIDs.subtracting(pids).count

        do {
            try await stream.updateContentFilter(buildFilter(display: display, apps: apps))
            capturedPIDs = pids
            sink.stderr("STATUS: Filter refreshed (+\(added) -\(removed), now \(apps.count) apps)")
        } catch {
            sink.stderr("WARNING: Filter update failed, keeping the previous filter: \(error.localizedDescription)")
        }
    }

    /// Stop capturing and finalise the WAV file
    func stop() async throws {
        guard let stream = life.requestStop() else {
            // No published stream. If a start is in flight it sees the request
            // when ScreenCaptureKit answers and stops + finalises itself; wait
            // for that, so "stopped" is never reported over a live stream.
            stopFilterRefresh()
            if await life.waitForStartToSettle() {
                try? finaliseWriter()
                return
            }
            // The starter still owns its stream and finalises the WAV when
            // ScreenCaptureKit lets it go; finalising here would race it. Not
            // a clean stop, so not a clean exit (fifth review, item 5).
            throw CaptureError.teardownPending
        }
        stopFilterRefresh()

        do {
            try await stream.stopCapture()
        } catch {
            sink.stderr("WARNING: Error stopping stream: \(error.localizedDescription)")
        }

        try finaliseWriter()

        sink.stderr("STATUS: Recording stopped")
    }

    /// SIGKILL. The binary died with whatever header its last periodic patch
    /// left; here the stream has to be stopped explicitly, and finalising the
    /// header on the way out costs nothing.
    func abandon() {
        let dying = life.requestStop()
        stopFilterRefresh()
        dying?.stopCapture { _ in }
        try? finaliseWriter()
    }

    /// Close out the WAV file exactly once, under the lock.
    ///
    /// Both the ordinary stop and the stream-death path land here, from
    /// different queues, while audio may still be arriving on a third.
    private func finaliseWriter() throws {
        writerLock.lock()
        defer { writerLock.unlock() }

        try wavWriter?.finalise()
        wavWriter = nil
    }

    // MARK: - SCStreamDelegate

    /// The stream died on its own — exit LOUDLY.
    ///
    /// SCStream self-terminates on things that have nothing to do with us, most
    /// notably a display reconfiguration. The old handler logged, set
    /// `isRunning = false`, and let the process sit there until the parent
    /// stopped it — at which point it exited 0 and the recording was filed as
    /// complete, having captured only the audio from before the stream died.
    ///
    /// So: finalise the file first (the audio up to this moment is real and
    /// worth keeping, and an unfinalised header reads as zero-length), then
    /// report exit 4. The parent watches the exit code and restarts the capture
    /// from there (invariant #22).
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        sink.stderr("ERROR: SCStream stopped with error: \(error.localizedDescription)")

        _ = life.markDead()
        stopFilterRefresh()

        do {
            try finaliseWriter()
        } catch {
            sink.stderr("ERROR: Failed to finalise WAV after stream death: \(error.localizedDescription)")
        }

        sink.streamDied()
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if !isRunning {
            return
        }

        if type != .audio {
            return
        }

        writerLock.lock()
        defer { writerLock.unlock() }

        // `isRunning` was read before the lock, so a stop may have completed
        // while we waited for it — in which case the writer is gone.
        guard let writer = wavWriter else { return }

        do {
            try writer.write(buffer: sampleBuffer)
        } catch {
            sink.stderr("ERROR: Failed to write audio buffer: \(error.localizedDescription)")
        }
    }
}

/// Writes ScreenCaptureKit's Float32 audio to a 16-bit PCM WAV.
///
/// Handles both interleaved and non-interleaved (planar) Float32 audio,
/// converting to interleaved Int16 PCM. The conversion (clamp, then
/// truncate `sample * Int16.max`) is the helper's, kept byte-for-byte; the file
/// handling is Kit's `WAVWriter`, which keeps the header sizes honest as it goes
/// so a file cut off by a crash or a force-off is still readable.
final class SCKWAVWriter {
    private let writer: CXNotesKit.WAVWriter
    private let channels: Int
    private var isFinalised = false
    private var formatLogged = false
    private let log: (String) -> Void

    init(outputPath: String, sampleRate: Int, channels: Int, bitDepth: Int, log: @escaping (String) -> Void = { _ in }) throws {
        self.channels = channels
        self.log = log
        do {
            writer = try CXNotesKit.WAVWriter(
                path: outputPath,
                format: WAVFormat(sampleRate: sampleRate, channels: channels, bitsPerSample: bitDepth)
            )
        } catch {
            throw CaptureError.fileCreationFailed(outputPath)
        }
    }

    var dataBytes: Int { writer.dataBytes }

    /// Append raw PCM data from a CMSampleBuffer
    func write(buffer: CMSampleBuffer) throws {
        guard !isFinalised else { return }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(buffer) else {
            return
        }

        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return }

        // Read raw bytes from block buffer
        var data = Data(count: length)
        let copyStatus = data.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let base = rawBuffer.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }

        guard copyStatus == kCMBlockBufferNoErr else {
            throw CaptureError.bufferCopyFailed
        }

        // Detect audio format from the sample buffer
        let isNonInterleaved: Bool
        let inputChannels: Int
        if let formatDesc = CMSampleBufferGetFormatDescription(buffer),
           let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) {
            let asbd = asbdPtr.pointee
            isNonInterleaved = (asbd.mFormatFlags & kLinearPCMFormatFlagIsNonInterleaved) != 0
            inputChannels = Int(asbd.mChannelsPerFrame)

            if !formatLogged {
                formatLogged = true
                let isFloat = (asbd.mFormatFlags & kLinearPCMFormatFlagIsFloat) != 0
                log("STATUS: Input audio format: \(asbd.mSampleRate) Hz, \(inputChannels) ch, \(asbd.mBitsPerChannel) bit, float=\(isFloat), nonInterleaved=\(isNonInterleaved)")
            }
        } else {
            isNonInterleaved = false
            inputChannels = channels
        }

        try writeFloat32(data, nonInterleaved: isNonInterleaved, inputChannels: inputChannels)
    }

    /// The conversion, separated from CoreMedia so it can be tested.
    func writeFloat32(_ data: Data, nonInterleaved isNonInterleaved: Bool, inputChannels: Int) throws {
        guard !isFinalised else { return }
        let int16Data = Self.convert(data, nonInterleaved: isNonInterleaved, inputChannels: inputChannels, channels: channels)
        try writer.append(int16Data)
    }

    static func convert(_ data: Data, nonInterleaved isNonInterleaved: Bool, inputChannels: Int, channels: Int) -> Data {
        let float32Count = data.count / MemoryLayout<Float32>.size
        if isNonInterleaved && inputChannels > 1 {
            // Non-interleaved (planar): block buffer has [ch0_all_samples][ch1_all_samples]...
            // We need to interleave for WAV: [ch0_s0, ch1_s0, ch0_s1, ch1_s1, ...]
            let framesPerChannel = float32Count / inputChannels
            return data.withUnsafeBytes { rawBuffer -> Data in
                let floatPtr = rawBuffer.bindMemory(to: Float32.self)
                var result = Data(capacity: framesPerChannel * channels * MemoryLayout<Int16>.size)
                for frame in 0..<framesPerChannel {
                    for ch in 0..<min(inputChannels, channels) {
                        let idx = ch * framesPerChannel + frame
                        let sample = idx < float32Count ? floatPtr[idx] : 0.0
                        let clamped = max(-1.0, min(1.0, sample.isNaN ? 0 : sample))
                        let int16Value = Int16(clamped * Float32(Int16.max))
                        withUnsafeBytes(of: int16Value.littleEndian) { result.append(contentsOf: $0) }
                    }
                }
                return result
            }
        }
        // Interleaved or mono — direct conversion
        return data.withUnsafeBytes { rawBuffer -> Data in
            let floatPtr = rawBuffer.bindMemory(to: Float32.self)
            var result = Data(capacity: float32Count * MemoryLayout<Int16>.size)
            for i in 0..<float32Count {
                let sample = floatPtr[i]
                let clamped = max(-1.0, min(1.0, sample.isNaN ? 0 : sample))
                let int16Value = Int16(clamped * Float32(Int16.max))
                withUnsafeBytes(of: int16Value.littleEndian) { result.append(contentsOf: $0) }
            }
            return result
        }
    }

    /// Finalise the WAV file by writing the header's size fields. Idempotent.
    func finalise() throws {
        guard !isFinalised else { return }
        isFinalised = true
        try writer.finish()
    }
}
