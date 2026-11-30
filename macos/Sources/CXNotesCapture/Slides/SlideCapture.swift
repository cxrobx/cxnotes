import Foundation
import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreImage
import CoreVideo
import CoreGraphics
import CXNotesKit

// Port of native/sck-slide-capture/Sources/SlideCapture.swift.
//
// Changes from the helper, all forced by running in-process:
// - events/status go through `SlideCaptureSink` instead of print/fputs;
// - stream death reports exit 4 through the sink instead of `exit()`, after
//   releasing the timers and files the dying process used to take with it;
// - a stop that lands while a stream is still starting stops that stream;
// - re-resolve ticks never overlap (a process exiting hid that race).

/// Exit code used when no capture source could be resolved.
///
/// Distinct from a crash on purpose: "we deliberately captured nothing, and
/// here is why" is a normal outcome that the parent records in the manifest,
/// not a failure it should retry or warn about.
let EXIT_UNRESOLVED: Int32 = CaptureHelperKind.exitUnresolved

struct SlideCaptureSettings: Equatable {
    var outputDirectory: String
    var maxWidth: Int = 1440
    /// Frames per second requested from ScreenCaptureKit. Only keyframes are
    /// ever written; this is the sampling rate of the stability test.
    var fps: Int = 2
    /// How long a picture must hold still before it counts as a slide.
    var stabilityMs: Int = 2000
    /// Hamming distance below which two frames are "the same picture".
    var stableTolerance: Int = 4
    /// Hamming distance a new keyframe must clear against the last kept one.
    var changeThreshold: Int = 12
    /// Mean luminance below which a frame is treated as blank.
    var blankLuminance: Double = 0.02
    /// Wall-clock epoch the recording started, so slide offsets share the
    /// transcript's clock rather than this process's.
    var startEpochMs: Double?
    var jpegQuality: Double = 0.72
    /// How often to OCR the live frame for on-screen names. 0 disables it.
    var speakerSampleMs: Int = 4000
}

struct SlideCaptureSink: Sendable {
    var stdout: @Sendable (String) -> Void
    var stderr: @Sendable (String) -> Void
    var streamDied: @Sendable () -> Void
}

/// One-line JSON, as the helper printed it (unsorted `[String: String]`).
func slideEventLine(_ payload: [String: String]) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: payload),
          let line = String(data: data, encoding: .utf8) else { return nil }
    return line
}

/// Captures slide keyframes from ONE window (invariant #24).
///
/// `@unchecked Sendable`: keyframe state is touched only on `frameQueue`;
/// source state is touched from the start/stop/re-resolve path, which
/// `resolveLock`'s in-flight flag keeps to one at a time.
@available(macOS 13.0, *)
final class SlideCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let settings: SlideCaptureSettings
    private let resolver: SourceResolver
    private let sink: SlideCaptureSink

    /// The live stream and the start/stop handshake — the same
    /// `StreamLifecycle` the system-audio capture publishes through, so the
    /// two cannot drift: publishing a freshly started stream and `stop()`
    /// taking it are one critical section (second review, item 3), and a
    /// rejected publication stays in flight until its stream is torn down, so
    /// `stop()` never returns over a stream still stopping (third review, 8).
    private let life = StreamLifecycle<SCStream>()
    private var stream: SCStream? { life.currentStream }
    private let frameQueue = DispatchQueue(label: "io.cxnotes.slide-capture.frames")
    /// OCR runs here, never on `frameQueue`. Vision on a 1440px frame takes a
    /// couple of hundred milliseconds; spending that on the queue delivering
    /// frames would drop the frames the sample is meant to describe.
    private let ocrQueue = DispatchQueue(label: "io.cxnotes.slide-capture.ocr", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var currentResolution: Resolution?
    private var lockedShareWindowID: CGWindowID?
    private var reresolveTimer: DispatchSourceTimer?
    private let resolveLock = NSLock()
    private var resolveInFlight = false

    // Keyframe state — only touched on frameQueue (gotcha #20, SCK frames).
    private lazy var settler = FrameSettler<CGImage>(
        queue: frameQueue,
        stabilityMs: settings.stabilityMs,
        changeThreshold: settings.changeThreshold
    ) { [weak self] image, atMs in
        self?.persist(image: image, atMs: atMs)
    }
    private var slideIndex = 0

    private var startEpochMs: Double
    private var csvHandle: FileHandle?
    private var stopped: Bool { life.wasStopRequested }
    private var lastUnresolvedReason: String?

    /// The most recent frame, kept separately from the keyframe candidate.
    ///
    /// Keyframing deliberately throws away everything that MOVES, which is
    /// exactly where the on-screen speaker name lives — a name label sits in a
    /// tile that is changing constantly. So the two purposes cannot share a
    /// frame: the settler's candidate might become a slide, and this is simply
    /// the latest picture, whatever it is.
    private var latestImage: CGImage?
    private var speakerTimer: DispatchSourceTimer?
    private var speakerHandle: FileHandle?
    private var lastSpeakerLine: String?

    init(settings: SlideCaptureSettings, resolver: SourceResolver, sink: SlideCaptureSink) {
        self.settings = settings
        self.resolver = resolver
        self.sink = sink
        self.startEpochMs = settings.startEpochMs ?? (Date().timeIntervalSince1970 * 1000)
        super.init()
    }

    /// Begin. Resolution is retried on the timer rather than demanded up front:
    /// the capture is started when RECORDING starts, which is routinely before
    /// the meeting window exists. Exiting on the first miss would mean the
    /// sessions most worth capturing are the ones that capture nothing.
    func start() async throws {
        // A kill that won the race with the helper's last check: create no
        // output after the exit has been reported (sixth review, item 3).
        guard !stopped else { return }
        let prepared: Bool = try abandonLock.withLock {
            if _abandoned { return false }
            try prepareOutputDirectory()
            return true
        }
        guard prepared else { return }
        if claimResolve() {
            await attachIfPossible()
            releaseResolve()
        }
        guard !stopped else { return }
        startReresolveTimer()
        startSpeakerSampler()
    }

    private func claimResolve() -> Bool {
        resolveLock.lock(); defer { resolveLock.unlock() }
        if resolveInFlight { return false }
        resolveInFlight = true
        return true
    }

    private func releaseResolve() {
        resolveLock.lock(); resolveInFlight = false; resolveLock.unlock()
    }

    private static func frontmostPID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// Try to resolve a source and attach a stream to it. Silent no-op while
    /// nothing is resolvable; the reason is reported once, not every tick.
    private func attachIfPossible() async {
        guard stream == nil, !stopped else { return }
        guard let content = try? await Self.shareableContent() else { return }

        let resolution: Resolution
        let shareWindow: CGWindowID?
        do {
            (resolution, shareWindow) = try resolver.resolve(
                content: ShareableSnapshot(content),
                lockedShareWindowID: lockedShareWindowID,
                frontmostPID: Self.frontmostPID()
            )
        } catch let failure as ResolutionFailure {
            if lastUnresolvedReason != failure.reason {
                lastUnresolvedReason = failure.reason
                sink.stderr("STATUS: waiting for a slide source (\(failure.reason))")
                emitEvent(["event": "unresolved", "detail": failure.reason])
            }
            return
        } catch {
            return
        }

        lastUnresolvedReason = nil
        lockedShareWindowID = shareWindow

        guard let window = content.windows.first(where: { $0.windowID == resolution.windowID }) else {
            sink.stderr("WARNING: could not attach to \(resolution.describedTitle): window vanished")
            return
        }

        // Claimed atomically against a stop: one that already landed wins.
        guard life.beginStart() else { return }
        do {
            let stream = SCStream(filter: Self.buildFilter(for: window), configuration: buildConfiguration(for: resolution), delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: frameQueue)
            try await stream.startCapture()
            guard life.publish(stream) else {
                // Stopped while the stream was starting: it must not outlive
                // us, and the start stays in flight until it is down.
                try? await stream.stopCapture()
                life.abortStart()
                return
            }
            currentResolution = resolution
            sink.stderr("STATUS: capturing \(resolution.mode) — \(resolution.detail)")
            emitEvent(["event": "resolved", "mode": resolution.mode, "detail": resolution.detail, "title": resolution.describedTitle])
        } catch {
            life.abortStart()
            sink.stderr("WARNING: could not attach to \(resolution.describedTitle): \(error.localizedDescription)")
        }
    }

    func stop() async {
        let live = life.requestStop()
        reresolveTimer?.cancel()
        reresolveTimer = nil
        speakerTimer?.cancel()
        speakerTimer = nil
        if let live {
            try? await live.stopCapture()
        }
        // An attach still starting sees the stop and tears its own stream
        // down; wait for that, so "stopped" is never said over a live stream.
        if !(await life.waitForStartToSettle()) {
            sink.stderr("WARNING: a starting slide stream had not finished tearing down by the stop deadline")
        }
        frameQueue.sync {
            // A slide showing when the meeting ends is still a slide — let the
            // pending frame land before the handle closes. Not after a kill:
            // a killed capture writes nothing more.
            if abandoned { settler.cancel() } else { settler.settle() }
            try? csvHandle?.close()
            csvHandle = nil
            try? speakerHandle?.close()
            speakerHandle = nil
        }
        sink.stderr("STATUS: slide capture stopped after \(slideIndex) keyframes")
    }

    /// Set by `abandon()` before anything else; every write path checks it.
    ///
    /// The same lock is held for each WRITE (a slide file, its CSV row, a
    /// speaker row) — only the write, never the JPEG encoding — so a check
    /// and the write it guards are one step. A kill therefore waits for at
    /// most one small file write, and nothing lands after the kill's exit
    /// (sixth review, item 2).
    private let abandonLock = NSLock()
    private var _abandoned = false
    private var abandoned: Bool { abandonLock.withLock { _abandoned } }

    /// Run `write` only if not abandoned, atomically with that check.
    @discardableResult
    private func writeUnlessAbandoned(_ write: () -> Void) -> Bool {
        abandonLock.lock(); defer { abandonLock.unlock() }
        if _abandoned { return false }
        write()
        return true
    }

    /// SIGKILL: stop everything without waiting and without flushing.
    ///
    /// The flag is set FIRST and synchronously, so once this returns no new
    /// frame, settle, JPEG or CSV row is written — the exit reported after it
    /// means the inventory on disk is final. The cleanup itself stays async:
    /// a `frameQueue.sync` here made a kill wait behind JPEG encoding (and
    /// could re-enter the queue from a stream-death callback), which blocked
    /// the recording's stop (fifth review, items 2 and 4).
    func abandon() {
        abandonLock.withLock { _abandoned = true }
        let dying = life.requestStop()
        reresolveTimer?.cancel()
        reresolveTimer = nil
        speakerTimer?.cancel()
        speakerTimer = nil
        dying?.stopCapture { _ in }
        frameQueue.async { [self] in
            settler.cancel()
            try? csvHandle?.close()
            csvHandle = nil
            try? speakerHandle?.close()
            speakerHandle = nil
        }
    }

    /// Periodically read whatever text is on screen, for the names in it.
    ///
    /// This does NOT try to decide which string is a person's name. It samples
    /// and writes; interpretation happens later, where the meeting roster is
    /// known and where the heuristics can be tested. Keeping the guessing out
    /// of the capture is what stops a wrong name being baked into the only
    /// copy of the evidence.
    private func startSpeakerSampler() {
        guard settings.speakerSampleMs > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: frameQueue)
        let interval = DispatchTimeInterval.milliseconds(settings.speakerSampleMs)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.sampleScreenText()
        }
        timer.resume()
        speakerTimer = timer
    }

    private func sampleScreenText() {
        guard !abandoned, let image = latestImage, speakerHandle != nil else { return }
        let offsetMs = max(0, Int(Date().timeIntervalSince1970 * 1000 - startEpochMs))
        let mode = currentResolution?.mode ?? "unknown"

        ocrQueue.async { [weak self] in
            // `.accurate`, not `.fast`: a participant nameplate is small text on
            // a compressed video tile, and `.fast` reduced clean 12pt text to
            // "Untitl<?> 2 | He vetica" in situ. A name read wrongly is worse
            // than no name, and this runs once every few seconds.
            guard let lines = SlideOCR.recogniseText(in: image, level: .accurate), !lines.isEmpty else { return }

            // Names sit in short labels; long lines are slide body text and only
            // make the file bigger and the JS side's job harder.
            let candidates = lines
                .filter { (2...48).contains($0.count) }
                .prefix(40)
            guard !candidates.isEmpty else { return }

            let joined = candidates
                .map { $0.replacingOccurrences(of: "|", with: "/") }
                .joined(separator: "|")

            self?.frameQueue.async {
                guard let self, !self.abandoned, let handle = self.speakerHandle else { return }
                // A static screen produces the same sample every tick; one row
                // per CHANGE is all the timeline needs.
                guard joined != self.lastSpeakerLine else { return }
                self.lastSpeakerLine = joined
                // Throwing API: the legacy `write(_:)` raises on a full disk,
                // which in-process would abort the app. A lost row is not.
                let line = Data("\(offsetMs),\(mode),\"\(joined.replacingOccurrences(of: "\"", with: "'"))\"\n".utf8)
                self.writeUnlessAbandoned { try? handle.write(contentsOf: line) }
            }
        }
    }

    // MARK: - Source tracking

    /// Re-check the source periodically. Two things can change under us: the
    /// user starts or stops sharing (which moves the slides into a different
    /// application), and a browser window navigates away from the meeting
    /// (which must stop capture, not keep filming whatever replaced it).
    private func startReresolveTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self, self.claimResolve() else { return }
            Task {
                await self.reresolve()
                self.releaseResolve()
            }
        }
        timer.resume()
        reresolveTimer = timer
    }

    private func reresolve() async {
        guard !stopped else { return }
        guard let stream else {
            // Detached — either we have not attached yet, or the source was
            // lost and we are waiting for it to come back.
            await attachIfPossible()
            return
        }
        guard let content = try? await Self.shareableContent() else { return }

        do {
            let (resolution, shareWindow) = try resolver.resolve(
                content: ShareableSnapshot(content),
                lockedShareWindowID: lockedShareWindowID,
                frontmostPID: Self.frontmostPID()
            )
            lockedShareWindowID = shareWindow

            let changed = resolution.windowID != currentResolution?.windowID
                || resolution.mode != currentResolution?.mode
            guard changed else { return }

            guard let window = content.windows.first(where: { $0.windowID == resolution.windowID }) else { return }
            try await stream.updateContentFilter(Self.buildFilter(for: window))
            currentResolution = resolution
            frameQueue.async { [weak self] in
                // A new source is a new picture; do not diff across the switch.
                self?.settler.reset()
            }
            sink.stderr("STATUS: source changed → \(resolution.mode): \(resolution.detail)")
            emitEvent(["event": "source-changed", "mode": resolution.mode, "detail": resolution.detail, "title": resolution.describedTitle])
        } catch let failure as ResolutionFailure {
            // The source stopped being identifiable — a browser window
            // navigated away, or the meeting window closed. Detach rather than
            // keep filming whatever is there now. The timer keeps running, so
            // capture resumes by itself if the meeting comes back.
            sink.stderr("STATUS: source lost (\(failure.reason)); detaching")
            emitEvent(["event": "source-lost", "detail": failure.reason])
            try? await stream.stopCapture()
            life.detach(stream)
            currentResolution = nil
            lastUnresolvedReason = failure.reason
        } catch {
            sink.stderr("WARNING: re-resolve failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Stream plumbing

    static func shareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            let nsError = error as NSError
            if nsError.domain == "com.apple.screencapturekit" || nsError.code == -3801 {
                throw ResolutionFailure(reason: "Screen Recording permission denied")
            }
            throw error
        }
    }

    /// Build the content filter.
    ///
    /// One line, one shape, no branches — `desktopIndependentWindow` is the
    /// whole privacy story (invariant #24). It captures that window's own
    /// content wherever it is in the stacking order, so anything in front of it
    /// is not merely cropped out, it was never in the frame.
    static func buildFilter(for window: SCWindow) -> SCContentFilter {
        SCContentFilter(desktopIndependentWindow: window)
    }

    private func buildConfiguration(for resolution: Resolution) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.showsCursor = false
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, settings.fps)))
        config.scalesToFit = true
        let size = Self.captureSize(windowFrame: resolution.window.frame, maxWidth: settings.maxWidth)
        config.width = size.width
        config.height = size.height
        return config
    }

    /// Stream dimensions for a window: at most `maxWidth`, the window's
    /// aspect, at least 240 high, even (ScreenCaptureKit wants even sizes).
    static func captureSize(windowFrame: CGRect, maxWidth: Int) -> (width: Int, height: Int) {
        var width = maxWidth
        var height = Int(Double(maxWidth) * 9.0 / 16.0)
        if windowFrame.width > 0 {
            let aspect = windowFrame.height / windowFrame.width
            width = min(maxWidth, Int(windowFrame.width))
            height = max(240, Int(Double(width) * aspect))
        }
        return (width - (width % 2), height - (height % 2))
    }

    // MARK: - Frame handling

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, !abandoned else { return }

        // ScreenCaptureKit sends idle/blank/suppressed frames alongside real
        // ones. Encoding those is how a "slide" turns out to be a grey
        // rectangle, so only `.complete` frames are considered (gotcha #20).
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachment = attachments.first,
              let rawStatus = attachment[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete else { return }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Detached inside the callback: the pixel buffer dies with it.
        guard let reduced = FrameHasher.reduce(pixelBuffer) else { return }

        // A black frame is a window minimised or mid-redraw, not a slide.
        guard reduced.meanLuminance > settings.blankLuminance else { return }

        latestImage = reduced.image
        settler.offer(reduced.image, hash: reduced.hash, atMs: Date().timeIntervalSince1970 * 1000)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        sink.stderr("ERROR: slide stream stopped: \(error.localizedDescription)")
        emitEvent(["event": "stream-died", "detail": error.localizedDescription])
        // The helper exited here (no flush); release what that exit released.
        abandon()
        sink.streamDied()
    }

    // MARK: - Output

    private func prepareOutputDirectory() throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: settings.outputDirectory, withIntermediateDirectories: true)
        let csvPath = (settings.outputDirectory as NSString).appendingPathComponent("slides.csv")
        if !fm.fileExists(atPath: csvPath) {
            try "offset_ms,file,width,height,mode,source\n".write(toFile: csvPath, atomically: true, encoding: .utf8)
        }
        csvHandle = FileHandle(forWritingAtPath: csvPath)
        _ = try? csvHandle?.seekToEnd()

        if settings.speakerSampleMs > 0 {
            let textPath = (settings.outputDirectory as NSString).appendingPathComponent("screen_text.csv")
            if !fm.fileExists(atPath: textPath) {
                try "offset_ms,mode,text\n".write(toFile: textPath, atomically: true, encoding: .utf8)
            }
            speakerHandle = FileHandle(forWritingAtPath: textPath)
            _ = try? speakerHandle?.seekToEnd()
        }
    }

    private func persist(image cgImage: CGImage, atMs nowMs: Double) {
        guard !abandoned else { return }
        let offsetMs = max(0, Int(nowMs - startEpochMs))
        // The stream is already configured at or below maxWidth, so the frame
        // arrives at its final size and no second scale is needed.
        let scaled = CIImage(cgImage: cgImage)

        let name = String(format: "slide-%03d-%08d.jpg", slideIndex, offsetMs)
        let path = (settings.outputDirectory as NSString).appendingPathComponent(name)

        // Encode in memory first (the slow part, outside the lock)…
        guard let jpeg = ciContext.jpegRepresentation(
            of: scaled,
            colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: settings.jpegQuality]
        ) else {
            sink.stderr("WARNING: could not encode \(name)")
            return
        }

        let mode = currentResolution?.mode ?? "unknown"
        let source = (currentResolution?.describedTitle ?? "").replacingOccurrences(of: "\"", with: "'")
        let row = "\(offsetMs),\(name),\(Int(scaled.extent.width)),\(Int(scaled.extent.height)),\(mode),\"\(source)\"\n"
        // …then write the file AND its row as one step against a kill.
        var wrote = false
        let allowed = writeUnlessAbandoned {
            do {
                try jpeg.write(to: URL(fileURLWithPath: path))
                // Throwing API (see the speaker rows): a full disk loses the row, not the app.
                try? csvHandle?.write(contentsOf: Data(row.utf8))
                wrote = true
            } catch {
                sink.stderr("WARNING: could not write \(name): \(error.localizedDescription)")
            }
        }
        guard allowed, wrote else { return }

        slideIndex += 1
        sink.stderr("STATUS: kept \(name) (\(mode))")
        emitEvent(["event": "keyframe", "file": name, "offsetMs": String(offsetMs), "mode": mode])
    }

    /// One-line JSON on stdout, so the parent can record decisions without
    /// parsing prose out of stderr.
    private func emitEvent(_ payload: [String: String]) {
        guard let line = slideEventLine(payload) else { return }
        sink.stdout(line)
    }
}
