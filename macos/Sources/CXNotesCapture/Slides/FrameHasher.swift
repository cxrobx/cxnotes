import Foundation
import CoreImage
import CoreGraphics
import CoreVideo

// Port of native/sck-slide-capture/Sources/FrameHasher.swift, plus the
// keyframe settle logic lifted out of SlideCapture so it can be tested
// (`FrameSettler`). Gotcha #20 (SCK frames) is the reason for both shapes.

/// Perceptual hashing and comparison for captured frames.
///
/// Frames arrive continuously; almost none of them are worth keeping. The job
/// here is to answer two questions cheaply: "is this the same picture as the one
/// before it" (stability) and "is this a different picture from the last one we
/// kept" (change). Both are answered on a 9x8 greyscale reduction, so the cost
/// does not scale with display resolution.
enum FrameHasher {
    /// Width of the reduction. One wider than the hash so each row yields 8
    /// adjacent-pixel comparisons.
    static let sampleWidth = 9

    /// Height of the reduction, and therefore the number of hash rows.
    static let sampleHeight = 8

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Reduce a frame to a detached image plus a 64-bit difference hash.
    ///
    /// The CGImage is rendered here and handed back deliberately: a
    /// `CVPixelBuffer` is only valid for the life of the ScreenCaptureKit
    /// callback, and the decision to KEEP a frame is made later, once the
    /// picture has held still. Rendering once and carrying the result costs one
    /// copy; going back for the buffer afterwards is a use-after-free.
    ///
    /// dHash rather than average-hash: it keys on local gradients, so it does
    /// not shift wholesale when a projector-bright slide is followed by a dark
    /// one, and it is stable under the compression artefacts of a video call.
    static func reduce(_ pixelBuffer: CVPixelBuffer) -> (image: CGImage, hash: UInt64, meanLuminance: Double)? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(image, from: image.extent) else {
            return nil
        }
        return reduce(cgImage)
    }

    /// The hash of an already-detached image.
    static func reduce(_ cgImage: CGImage) -> (image: CGImage, hash: UInt64, meanLuminance: Double)? {
        let width = sampleWidth
        let height = sampleHeight
        var pixels = [UInt8](repeating: 0, count: width * height)

        let drawn: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        var bits: UInt64 = 0
        var bit = 0
        for row in 0..<height {
            for column in 0..<(width - 1) {
                let left = pixels[row * width + column]
                let right = pixels[row * width + column + 1]
                if left > right {
                    bits |= (1 << UInt64(bit))
                }
                bit += 1
            }
        }

        let total = pixels.reduce(0) { $0 + Int($1) }
        let mean = Double(total) / Double(pixels.count) / 255.0

        return (cgImage, bits, mean)
    }

    /// Number of differing bits between two hashes, 0...64.
    static func distance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }
}

/// The keyframe decision: debounce, then de-duplicate.
///
/// ScreenCaptureKit delivers a frame when the window's content CHANGES, not on
/// a clock (gotcha #20). A slide on screen is therefore silence, not a stream of
/// identical frames, so "the same picture N times" can never settle and the
/// stability test has to be inverted: hold the most recent frame, and treat the
/// ABSENCE of a newer one for `stabilityMs` as the picture having settled.
/// Motion keeps resetting the timer; a slide lets it fire.
///
/// Queue-confined: every method must be called on `queue`, which is also where
/// the settle timer fires and `onKeep` runs.
final class FrameSettler<Frame> {
    private let queue: DispatchQueue
    private let stabilityMs: Int
    private let changeThreshold: Int
    private let onKeep: (Frame, Double) -> Void

    private var pending: Frame?
    private var pendingHash: UInt64?
    private var pendingAtMs: Double = 0
    private var settleTimer: DispatchSourceTimer?
    private(set) var lastKeptHash: UInt64?

    init(queue: DispatchQueue, stabilityMs: Int, changeThreshold: Int, onKeep: @escaping (Frame, Double) -> Void) {
        self.queue = queue
        self.stabilityMs = stabilityMs
        self.changeThreshold = changeThreshold
        self.onKeep = onKeep
    }

    var hasPending: Bool { pending != nil }

    /// A new frame arrived: it becomes the candidate and the timer restarts.
    func offer(_ frame: Frame, hash: UInt64, atMs: Double) {
        pending = frame
        pendingHash = hash
        pendingAtMs = atMs
        scheduleSettle()
    }

    /// (Re)arm the settle timer. Every new frame pushes it out, so it only ever
    /// fires once the window has stopped changing.
    private func scheduleSettle() {
        settleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(stabilityMs))
        timer.setEventHandler { [weak self] in
            self?.settle()
        }
        timer.resume()
        settleTimer = timer
    }

    /// The window has held still long enough to count as a slide. Also called
    /// at stop: a slide showing when the meeting ends is still a slide.
    func settle() {
        settleTimer?.cancel()
        settleTimer = nil

        guard let frame = pending, let hash = pendingHash else { return }
        pending = nil
        pendingHash = nil

        if let last = lastKeptHash, FrameHasher.distance(hash, last) < changeThreshold {
            return // the same slide we already have
        }

        onKeep(frame, pendingAtMs)
        lastKeptHash = hash
    }

    /// A new source is a new picture; do not diff across the switch.
    func reset() {
        pending = nil
        pendingHash = nil
        lastKeptHash = nil
    }

    func cancel() {
        settleTimer?.cancel()
        settleTimer = nil
    }
}
