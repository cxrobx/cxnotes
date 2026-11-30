import Foundation
import CXNotesKit

// Port of `services/captureProbe.js` (invariant #23, gotcha #17).
//
// Public surface (enum CaptureProbe): constants below, goertzelPower,
// amplitudeFromPower, guardFrequencies, detectSignature, renderSignaturePcm,
// encodeWav, buildSignatureWav, signatureDurationMs.
//
// CaptureProbe — proving a capture is alive instead of inferring it
//
// `SignalWatcher` answers "is the audio actually audio" by watching for samples
// and corroborating with the microphone. That corroboration is the best a
// PASSIVE observer can do, and its own doc comment concedes the limit: digital
// silence on the system track is perfectly legitimate on its own, so a verdict
// is really a bet that a working capture "ought to have heard some of" whatever
// the mic heard. The bet is deliberately loose, and being wrong costs a restart.
//
// This module removes the bet. Instead of waiting to see whether audio turns up,
// it PLAYS a known signal through the machine's own output and then looks for
// exactly that signal in the captured samples. The two states that are
// indistinguishable passively —
//
//     "the capture is dead"   vs   "nothing is playing yet"
//
// — are trivially distinguishable once we are the thing that is playing. A
// missing signature is proof of failure. A present one is proof of capture.
//
// ## Why this works here, and the measurement that established it
//
// Measured on this machine 2026-08-17 against the installed signed helper, with
// ARK.driver loaded and an RME Babyface Pro as output:
//
//   | filter shape | tone played via afplay | captured peak |
//   |--------------|------------------------|---------------|
//   | `excluding`  | yes                    | 0.999542      |
//   | `excluding`  | no (control)           | 0.000000      |
//   | `including`  | yes                    | 0.000000      |
//
// Two things follow. First, `afplay` IS visible to the shipped `excluding`
// display-mix filter, so a CLI player is a usable probe source — which is NOT a
// safe assumption in general and is the reason this was measured before a line
// of it was written. Gotcha #5 warns that CLI players are invisible to the
// per-app `including` filter and read `0.000000` even when capture works fine,
// and the third row above reproduces that exactly. **If the filter shape ever
// changes back, re-run the A/B before trusting this module** — `--filter-shape`
// exists on the helper for precisely this.
//
// Second, and less obviously: the captured peak tracks the AMPLITUDE IN THE FILE
// and is essentially independent of the system output volume (0.0995 at volume
// 50, 0.0999 at 100, 0.0965 at 25, all for a file amplitude of 0.1). ScreenCapture-
// Kit taps ahead of the master volume control. So how loud the probe is *to the
// user* and how detectable it is *to us* are separate dials, and we own the one
// that matters. That is what makes a near-inaudible probe viable: the signature
// below sits ~34 dB down, where it is a faint blip in a quiet room, and still
// lands two orders of magnitude above the silence threshold.
//
// The strongest form of that result, measured the same day: the signature is
// recovered IDENTICALLY when the output is **muted** or the volume is **zero**
// (peak 647 muted, 646 at volume 0, against 647 at normal volume). Two things
// follow, and both matter more than they look:
//
//   - Someone working muted, or on a Mac whose volume is down, cannot be handed
//     a false "your capture is dead" verdict. That failure mode would have made
//     the whole feature untrustworthy for the exact careful user most likely to
//     be recording something important.
//   - Since audibility buys us NO detection margin, the amplitude can be chosen
//     purely on politeness grounds. It is set by how little we are willing to
//     intrude on a live meeting, not by what we need in order to hear it.
//
// ## What a failed probe does and does not prove
//
// A missing signature is only damning when the capture also contains NOTHING.
// If real audio is present and the probe was simply masked or attenuated by
// something in the output chain, the capture has already proven itself — audio
// demonstrably flowed. `verifyCapture` in `ProbeRunner.swift` is where
// those two readings are combined; this module deliberately reports only what it
// measured, and never the verdict.
//
// ## Why a two-tone signature and not a single beep
//
// A single tone can be imitated. Meeting audio contains whistles, alert sounds,
// feedback and hold tones; a detector that fires on "there was energy near 4.4 kHz"
// would confirm a healthy capture on the strength of someone's notification
// chime. The signature is therefore an ORDERED PAIR of non-harmonically-related
// tones, and detection requires both, in the right order, the right distance
// apart, each standing above its own neighbouring guard bands. That is a shape
// essentially nothing in a meeting produces by accident, and it is cheap.
//
// The frequencies are not arbitrary:
//   - Both sit below 6.5 kHz, comfortably inside the 8 kHz Nyquist limit of the
//     16 kHz capture, and clear of the top of the band where a resampler's
//     rolloff would eat them.
//   - Both sit above the bulk of speech energy (mostly under 4 kHz), so a
//     talking meeting is a quiet background rather than competition.
//   - 5900/4400 = 1.34 — deliberately not 1.5 or 2, so neither tone's harmonics
//     can masquerade as the other.
//   - At 16 kHz with a 120 ms window (1920 samples) the bin width is 8.333 Hz,
//     and both 4400 and 5900 are exact integer multiples of it. They land dead
//     on Goertzel bin centres, so there is no scalloping loss to budget for.
//
// Pure and Electron-free: it synthesises PCM and analyses PCM. Playing the sound
// and reading the capture file belong to the caller (`ProbeRunner.swift`),
// so everything here is testable under XCTest.
public struct ToneMeasurement: Equatable, Sendable {
    public var freq: Double
    public var index: Int
    public var offsetMs: Double
    public var ratio: Double
    public var amplitude: Double

    public var json: JSONValue {
        ["freq": .number(freq), "index": .number(Double(index)), "offsetMs": .number(offsetMs),
         "ratio": .number(ratio), "amplitude": .number(amplitude)]
    }
}

public struct SignatureDetection: Equatable, Sendable {
    public var detected: Bool
    /// "ok", "too-short", "tone-<f>-below-ratio", "tone-<f>-below-amplitude",
    /// "tones-out-of-order", "tone-spacing-wrong".
    public var reason: String
    public var tones: [ToneMeasurement]
    public var gapMs: Double?

    public var json: JSONValue {
        ["detected": .bool(detected), "reason": .string(reason), "tones": .array(tones.map(\.json)),
         "gapMs": gapMs.map(JSONValue.number) ?? .null]
    }
}

public struct DetectOptions: Sendable {
    public var sampleRate: Double = CaptureProbe.captureSampleRate
    public var freqs: [Double] = CaptureProbe.probeFrequencies
    public var toneMs: Double = CaptureProbe.probeToneMs
    public var minRatio: Double = CaptureProbe.defaultMinRatio
    public var minAmplitude: Double = CaptureProbe.defaultMinAmplitude
    public var hopMs: Double = CaptureProbe.defaultHopMs
    public var gapToleranceMs: Double = CaptureProbe.defaultGapToleranceMs
    public init(sampleRate: Double = CaptureProbe.captureSampleRate) { self.sampleRate = sampleRate }
}

public struct SignatureOptions: Sendable {
    public var sampleRate: Double = CaptureProbe.playbackSampleRate
    public var freqs: [Double] = CaptureProbe.probeFrequencies
    public var toneMs: Double = CaptureProbe.probeToneMs
    public var amplitude: Double = CaptureProbe.probeAmplitude
    public var fadeMs: Double = CaptureProbe.probeFadeMs
    public init(sampleRate: Double = CaptureProbe.playbackSampleRate, amplitude: Double = CaptureProbe.probeAmplitude) {
        self.sampleRate = sampleRate
        self.amplitude = amplitude
    }
}

/// `Math.round`: half rounds toward +∞ (Swift's `.rounded()` rounds half away from zero).
@inline(__always) func jsRound(_ x: Double) -> Double { (x + 0.5).rounded(.down) }

public enum CaptureProbe {
    /// The ordered pair. See the header for why these two values.
    public static let probeFrequencies: [Double] = [4400, 5900]

    /// Duration of EACH tone. 120 ms at 16 kHz is 1920 samples — see header.
    public static let probeToneMs: Double = 120

    /// Peak amplitude of the signature at RECORDING START, as a fraction of full scale.
    ///
    /// 0.02 is about -34 dBFS. Because SCK taps ahead of the master volume (see
    /// header), this is what we RECEIVE regardless of how loud the user is
    /// playing things: measured at 615 in 16-bit terms, against a silence
    /// threshold of 4. Over two orders of magnitude of margin, while being quiet
    /// enough at the speaker to read as a soft interface blip rather than an alarm.
    ///
    /// Nobody is in a meeting yet when this one plays — it fires before the mic
    /// starts — so a faint audible confirmation is if anything a feature.
    public static let probeAmplitude = 0.02

    /// Peak amplitude for probes played DURING a live meeting.
    ///
    /// Quieter, for the obvious reason: this one plays while people are talking,
    /// and on speakers the far side of the call can hear whatever we emit.
    /// Politeness is the only thing setting this number — measured at 0.005 the
    /// signature still came back at amplitude 151 with a power ratio of
    /// 187,000:1, so even this is far above what detection requires.
    ///
    /// Deliberately NOT zero-and-clever: muting the user's output to hide the
    /// probe would work (capture is pre-volume) and is exactly the kind of silent
    /// side-effect on someone's live meeting that this codebase should never take.
    public static let probeAmplitudeLive = 0.008

    /// Fade applied to each end of each tone, to avoid a broadband click.
    public static let probeFadeMs: Double = 6

    /// Sample rate the app captures at, and therefore what detection assumes.
    public static let captureSampleRate: Double = 16000

    /// Rate the signature is synthesised at for playback.
    public static let playbackSampleRate: Double = 48000

    /// How far above its guard bands a tone must stand to count as present.
    ///
    /// A RATIO of Goertzel powers, so it is immune to overall level.
    ///
    /// Set from a 200-trial-per-level Monte Carlo over broadband noise rather
    /// than a couple of hardware runs, because `bestWindowFor` takes the MAXIMUM
    /// ratio across every window position — an extreme-value statistic that
    /// climbs as the search widens. Measured single-tone maxima ran to **71.7**,
    /// and an early value of 12 admitted a 1.5% false-positive rate at mid noise.
    ///
    /// 40 sits above the noise distribution in the regime where the probe is
    /// relied upon (quiet capture: zero false positives in 200 trials, true
    /// probes clearing 171 at the 5th percentile) and costs no true positives there.
    ///
    /// It does NOT rescue detection under loud audio — masking wins. That is
    /// deliberate and harmless: `verifyCapture` never lets a probe result decide
    /// anything unless the capture was quiet enough for it to mean something.
    /// Don't lower it against one sample (gotcha #17).
    public static let defaultMinRatio: Double = 40

    /// Minimum recovered amplitude, in 16-bit units, for a tone to count.
    ///
    /// In a digitally silent file every power is zero, and 0/0 must not look
    /// like a strong peak. Well above the silence threshold of 4 but far below
    /// what we transmit (~655).
    public static let defaultMinAmplitude: Double = 40

    /// Analysis hop. Finer costs CPU; coarser blurs the ordering test.
    public static let defaultHopMs: Double = 15

    /// Slack on the gap between the two tones, in ms. The tones are contiguous,
    /// so the second should begin one tone-length after the first; jitter,
    /// resampling and the hop smear that. It enforces ORDER and rough spacing,
    /// not a measurement.
    public static let defaultGapToleranceMs: Double = 70

    /// Goertzel power for one frequency over one window. O(N) per frequency
    /// with no allocation — cheaper than an FFT for a handful of known bins.
    public static func goertzelPower(_ samples: [Int16], start: Int, length: Int, freq: Double, sampleRate: Double) -> Double {
        if length <= 0 || start < 0 || start + length > samples.count { return 0 }
        let k = (freq * Double(length)) / sampleRate
        let omega = (2 * Double.pi * k) / Double(length)
        let coeff = 2 * cos(omega)
        var s1 = 0.0, s2 = 0.0
        samples.withUnsafeBufferPointer { buf in
            for i in 0..<length {
                let s0 = Double(buf[start + i]) + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }
        }
        return s1 * s1 + s2 * s2 - coeff * s1 * s2
    }

    /// Recover a sinusoid's amplitude from its Goertzel power: for amplitude A
    /// over N samples the magnitude settles at A*N/2.
    public static func amplitudeFromPower(_ power: Double, length: Int) -> Double {
        if length <= 0 || power <= 0 { return 0 }
        return (2 * power.squareRoot()) / Double(length)
    }

    /// Guard frequencies bracketing a target — far outside the ~17 Hz main lobe
    /// so they sample the broadband neighbourhood; four, two either side, so one
    /// competing tone on a guard cannot sink the ratio alone.
    public static func guardFrequencies(_ freq: Double) -> [Double] {
        [freq - 900, freq - 500, freq + 500, freq + 900]
    }

    /// Scan every window position for one tone and keep the best — by ratio to
    /// guards, not raw power (raw power is maximised by whatever is loudest).
    static func bestWindowFor(_ samples: [Int16], freq: Double, sampleRate: Double, windowLength: Int, hop: Int) -> ToneMeasurement {
        let guards = guardFrequencies(freq)
        var best = ToneMeasurement(freq: freq, index: -1, offsetMs: 0, ratio: 0, amplitude: 0)
        var start = 0
        while start + windowLength <= samples.count {
            let power = goertzelPower(samples, start: start, length: windowLength, freq: freq, sampleRate: sampleRate)
            var guardSum = 0.0
            for g in guards { guardSum += goertzelPower(samples, start: start, length: windowLength, freq: g, sampleRate: sampleRate) }
            let guardMean = guardSum / Double(guards.count)
            // A tiny epsilon keeps the division defined on a silent window. It
            // cannot manufacture a pass: silence gives power 0, ratio 0, and the
            // absolute amplitude test is the real backstop.
            let ratio = power / (guardMean + 1e-9)
            if ratio > best.ratio {
                best = ToneMeasurement(freq: freq, index: start, offsetMs: (Double(start) / sampleRate) * 1000,
                                       ratio: ratio, amplitude: amplitudeFromPower(power, length: windowLength))
            }
            start += hop
        }
        return best
    }

    /// Look for the signature in captured samples. Searches rather than checks
    /// a fixed offset (playback latency is unknown). Every failure names WHICH
    /// test failed and reports the measurements, because a miss is about to be
    /// used as proof a capture is broken, and that has to be auditable.
    public static func detectSignature(_ samples: [Int16], _ opts: DetectOptions = DetectOptions()) -> SignatureDetection {
        let windowLength = Int(jsRound((opts.sampleRate * opts.toneMs) / 1000))
        let hop = max(1, Int(jsRound((opts.sampleRate * opts.hopMs) / 1000)))
        if samples.count < windowLength {
            return SignatureDetection(detected: false, reason: "too-short", tones: [], gapMs: nil)
        }
        let tones = opts.freqs.map {
            bestWindowFor(samples, freq: $0, sampleRate: opts.sampleRate, windowLength: windowLength, hop: hop)
        }
        if let weak = tones.first(where: { $0.ratio < opts.minRatio }) {
            return SignatureDetection(detected: false, reason: "tone-\(AudioProcessing.jsNumber(weak.freq))-below-ratio", tones: tones, gapMs: nil)
        }
        if let quiet = tones.first(where: { $0.amplitude < opts.minAmplitude }) {
            return SignatureDetection(detected: false, reason: "tone-\(AudioProcessing.jsNumber(quiet.freq))-below-amplitude", tones: tones, gapMs: nil)
        }
        // Ordering and spacing: what stops two unrelated sounds at the right two
        // frequencies from passing — they would also have to be adjacent and in order.
        let gapMs = tones[1].offsetMs - tones[0].offsetMs
        if abs(gapMs - opts.toneMs) > opts.gapToleranceMs {
            return SignatureDetection(detected: false, reason: gapMs <= 0 ? "tones-out-of-order" : "tone-spacing-wrong",
                                      tones: tones, gapMs: gapMs)
        }
        return SignatureDetection(detected: true, reason: "ok", tones: tones, gapMs: gapMs)
    }

    /// Synthesise the signature as 16-bit mono PCM.
    public static func renderSignaturePcm(_ o: SignatureOptions = SignatureOptions()) -> [Int16] {
        let toneSamples = Int(jsRound((o.sampleRate * o.toneMs) / 1000))
        let fadeSamples = max(1, Int(jsRound((o.sampleRate * o.fadeMs) / 1000)))
        var out = [Int16](repeating: 0, count: toneSamples * o.freqs.count)
        for (toneIndex, freq) in o.freqs.enumerated() {
            let base = toneIndex * toneSamples
            for i in 0..<toneSamples {
                // Raised-cosine ends. A hard start or stop is a step
                // discontinuity — broadband, audible as a click, and energy
                // smeared across the guard bands we measure against.
                var envelope = 1.0
                if i < fadeSamples {
                    envelope = 0.5 * (1 - cos((Double.pi * Double(i)) / Double(fadeSamples)))
                } else if i >= toneSamples - fadeSamples {
                    let j = toneSamples - 1 - i
                    envelope = 0.5 * (1 - cos((Double.pi * Double(j)) / Double(fadeSamples)))
                }
                let value = sin((2 * Double.pi * freq * Double(i)) / o.sampleRate) * o.amplitude * envelope
                out[base + i] = Int16(max(-32768, min(32767, jsRound(value * 32767))))
            }
        }
        return out
    }

    /// Wrap PCM in a 44-byte canonical WAV header. Written by hand rather than
    /// shelled out to sox: this has to work where sox is missing (invariant
    /// #20), and a probe that cannot run silently stops verifying.
    public static func encodeWav(_ pcm: [Int16], sampleRate: Int = Int(playbackSampleRate), channels: Int = 1) -> Data {
        var d = WAVHeader.canonical(format: WAVFormat(sampleRate: sampleRate, channels: channels, bitsPerSample: 16),
                                    dataBytes: pcm.count * 2)
        var body = Data(count: pcm.count * 2)
        body.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for (i, s) in pcm.enumerated() { dst[i] = s.littleEndian }
        }
        d.append(body)
        return d
    }

    /// The playable signature as a ready-to-write WAV.
    public static func buildSignatureWav(_ o: SignatureOptions = SignatureOptions()) -> Data {
        encodeWav(renderSignaturePcm(o), sampleRate: Int(o.sampleRate))
    }

    /// Total wall-clock length of the signature, ms.
    public static func signatureDurationMs(freqs: [Double] = probeFrequencies, toneMs: Double = probeToneMs) -> Double {
        Double(freqs.count) * toneMs
    }
}
