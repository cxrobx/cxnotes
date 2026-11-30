import XCTest
import CXNotesKit
@testable import CXNotesRecording

/// Port of services/captureProbe.test.js.
final class CaptureProbeTests: XCTestCase {
    let FS = CaptureProbe.captureSampleRate
    typealias P = CaptureProbe

    func captureWith(_ signature: [Int16]?, totalSamples: Int? = nil, at: Int? = nil) -> [Int16] {
        let total = totalSamples ?? Int(FS * 2)
        let at = at ?? Int(FS / 2)
        var out = [Int16](repeating: 0, count: total)
        if let signature {
            for i in 0..<signature.count where at + i < total { out[at + i] = signature[i] }
        }
        return out
    }

    func tone(_ freq: Double, _ ms: Double, _ amplitude: Double = CaptureProbe.probeAmplitude) -> [Int16] {
        let n = Int(jsRound(FS * ms / 1000))
        return (0..<n).map { Int16(jsRound(sin(2 * .pi * freq * Double($0) / FS) * amplitude * 32767)) }
    }

    func sig16k(_ amplitude: Double = CaptureProbe.probeAmplitude) -> [Int16] {
        P.renderSignaturePcm(SignatureOptions(sampleRate: FS, amplitude: amplitude))
    }

    func detect(_ s: [Int16]) -> SignatureDetection { P.detectSignature(s, DetectOptions(sampleRate: FS)) }

    func testGoertzelPeaksAtPresentFrequency() {
        let s = tone(4400, 200)
        let on = P.goertzelPower(s, start: 0, length: s.count, freq: 4400, sampleRate: FS)
        let off = P.goertzelPower(s, start: 0, length: s.count, freq: 5900, sampleRate: FS)
        XCTAssertGreaterThan(on, off * 1000)
    }

    func testGoertzelZeroOnSilence() {
        let s = [Int16](repeating: 0, count: Int(FS))
        XCTAssertEqual(P.goertzelPower(s, start: 0, length: s.count, freq: 4400, sampleRate: FS), 0)
    }

    func testGoertzelRefusesOverrun() {
        let s = tone(4400, 50)
        XCTAssertEqual(P.goertzelPower(s, start: 0, length: s.count + 10, freq: 4400, sampleRate: FS), 0)
        XCTAssertEqual(P.goertzelPower(s, start: -5, length: 10, freq: 4400, sampleRate: FS), 0)
    }

    func testAmplitudeFromPowerRecovers() {
        let s = tone(4400, P.probeToneMs, 0.02)
        let power = P.goertzelPower(s, start: 0, length: s.count, freq: 4400, sampleRate: FS)
        let rec = P.amplitudeFromPower(power, length: s.count)
        let exp = 0.02 * 32767
        XCTAssertLessThan(abs(rec - exp) / exp, 0.05)
    }

    func testGuardBandsClear() {
        let g = P.guardFrequencies(4400)
        XCTAssertEqual(g.count, 4)
        for x in g { XCTAssertGreaterThanOrEqual(abs(x - 4400), 500) }
        XCTAssertTrue(g.contains { $0 < 4400 } && g.contains { $0 > 4400 })
    }

    func testFindsSignatureInSilence() {
        let r = detect(captureWith(sig16k()))
        XCTAssertTrue(r.detected); XCTAssertEqual(r.reason, "ok")
    }

    func testFindsSignatureAnywhere() {
        for at in [0, 1000, Int(FS), Int(FS * 1.5)] {
            XCTAssertTrue(detect(captureWith(sig16k(), totalSamples: Int(FS * 2.5), at: at)).detected, "offset \(at)")
        }
    }

    func testReportsGap() {
        let r = detect(captureWith(sig16k()))
        XCTAssertLessThan(abs(r.gapMs! - P.probeToneMs), 40)
    }

    func testFindsLiveSignature() {
        XCTAssertTrue(detect(captureWith(sig16k(P.probeAmplitudeLive))).detected)
    }

    func testRejectsSilence() {
        let r = detect([Int16](repeating: 0, count: Int(FS * 2)))
        XCTAssertFalse(r.detected); XCTAssertEqual(r.tones[0].amplitude, 0)
    }

    func testRejectsSingleTone() {
        for f in P.probeFrequencies { XCTAssertFalse(detect(captureWith(tone(f, P.probeToneMs))).detected, "\(f)") }
    }

    func testRejectsWrongOrder() {
        let reversed = tone(P.probeFrequencies[1], P.probeToneMs) + tone(P.probeFrequencies[0], P.probeToneMs)
        let r = detect(captureWith(reversed))
        XCTAssertFalse(r.detected); XCTAssertEqual(r.reason, "tones-out-of-order")
    }

    func testRejectsTooFarApart() {
        let spread = tone(P.probeFrequencies[0], P.probeToneMs) + [Int16](repeating: 0, count: Int(FS)) + tone(P.probeFrequencies[1], P.probeToneMs)
        let r = detect(captureWith(spread, totalSamples: Int(FS * 3)))
        XCTAssertFalse(r.detected); XCTAssertEqual(r.reason, "tone-spacing-wrong")
    }

    func testRejectsTooFaint() {
        let r = detect(captureWith(sig16k(0.0002)))
        XCTAssertFalse(r.detected)
        XCTAssertTrue(r.reason.hasSuffix("below-amplitude") || r.reason.hasSuffix("below-ratio"), r.reason)
    }

    func testRejectsTooShort() {
        let r = detect([Int16](repeating: 0, count: 100))
        XCTAssertFalse(r.detected); XCTAssertEqual(r.reason, "too-short")
    }

    func testSurvivesNothing() { XCTAssertFalse(detect([]).detected) }

    func testNoFireOnBroadbandNoise() {
        var seed: UInt32 = 99
        func rnd() -> Double { seed = seed &* 1664525 &+ 1013904223; return Double(seed) / 4294967296 - 0.5 }
        let noise = (0..<Int(FS * 2)).map { _ in Int16(jsRound(rnd() * 6000)) }
        XCTAssertFalse(detect(noise).detected)
    }

    func testThresholds() {
        XCTAssertGreaterThan(P.defaultMinAmplitude, Double(SignalWatcher.defaultSignalThreshold * 5))
        XCTAssertLessThan(P.probeAmplitudeLive, P.probeAmplitude)
        XCTAssertGreaterThanOrEqual(P.defaultMinRatio, 40)
        XCTAssertEqual(P.probeFrequencies, [4400, 5900])
        XCTAssertEqual(P.probeToneMs, 120); XCTAssertEqual(P.probeAmplitude, 0.02); XCTAssertEqual(P.probeAmplitudeLive, 0.008)
        XCTAssertEqual(P.defaultHopMs, 15); XCTAssertEqual(P.defaultGapToleranceMs, 70); XCTAssertEqual(P.probeFadeMs, 6)
    }

    func testFrequenciesOnBinCentres() {
        let w = jsRound(FS * P.probeToneMs / 1000)
        for f in P.probeFrequencies {
            let k = f * w / FS
            XCTAssertLessThan(abs(k - k.rounded()), 1e-9)
            XCTAssertLessThan(f, FS / 2)
        }
        let ratio = P.probeFrequencies[1] / P.probeFrequencies[0]
        XCTAssertGreaterThan(abs(ratio - ratio.rounded()), 0.2)
    }

    func testRenderLengthAmplitudeFade() {
        let pcm = P.renderSignaturePcm(SignatureOptions(sampleRate: FS))
        XCTAssertEqual(pcm.count, Int(jsRound(FS * P.probeToneMs / 1000)) * P.probeFrequencies.count)
        let peak = pcm.map { abs(Int($0)) }.max()!
        let exp = 0.02 * 32767
        XCTAssertLessThan(abs(Double(peak) - exp) / exp, 0.05)
        XCTAssertEqual(pcm.first, 0); XCTAssertEqual(pcm.last, 0)
    }

    func testEncodeWavHeader() {
        let w = P.encodeWav([0, 1, -1, 32767], sampleRate: 48000)
        XCTAssertEqual(String(decoding: w[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: w[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: w[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(String(decoding: w[36..<40], as: UTF8.self), "data")
        XCTAssertEqual(w.readUInt16LE(at: 20), 1); XCTAssertEqual(w.readUInt16LE(at: 22), 1)
        XCTAssertEqual(w.readUInt32LE(at: 24), 48000); XCTAssertEqual(w.readUInt16LE(at: 34), 16)
        XCTAssertEqual(w.readUInt32LE(at: 40), 8); XCTAssertEqual(w.count, 52)
    }

    func testBuildSignatureWavRoundTrips() {
        let w = P.buildSignatureWav(SignatureOptions(sampleRate: FS))
        let n = Int(w.readUInt32LE(at: 40)) / 2
        let pcm: [Int16] = (0..<n).map { Int16(bitPattern: w.readUInt16LE(at: 44 + $0 * 2)) }
        XCTAssertTrue(detect(captureWith(pcm)).detected)
        XCTAssertEqual(P.signatureDurationMs(), P.probeToneMs * 2)
    }
}
