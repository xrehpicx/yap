import Foundation
import XCTest
@testable import yap_helper

final class StreamingTests: XCTestCase {
    func testStreamingResamplerPreservesExactLengthAndContinuityAt48kHz() {
        let resampler = StreamingResampler(targetSampleRate: 16_000)
        let inputRate = 48_000.0
        let freq = 440.0
        let chunkSize = 1024
        let chunkCount = 100
        let totalInput = chunkSize * chunkCount

        var output: [Float] = []
        for chunkIdx in 0..<chunkCount {
            var chunk = [Float](repeating: 0, count: chunkSize)
            let base = chunkIdx * chunkSize
            for i in 0..<chunkSize {
                let t = Double(base + i) / inputRate
                chunk[i] = Float(sin(2.0 * .pi * freq * t)) * 0.5
            }
            output.append(contentsOf: resampler.process(chunk, sampleRate: inputRate))
        }
        output.append(contentsOf: resampler.flush())

        let expected = Double(totalInput) / 3.0
        XCTAssertEqual(Double(output.count), expected, accuracy: 20.0)

        // Verify steady-state region (skipping initial/final filter ramp) has smooth sine continuity
        // and no click/discontinuity spikes at chunk boundaries.
        let maxStepExpected = Float(2.0 * .pi * freq / 16_000.0 * 0.5) * 1.35
        var maxObservedStep: Float = 0
        for i in 200..<(output.count - 200) {
            let diff = abs(output[i] - output[i - 1])
            if diff > maxObservedStep { maxObservedStep = diff }
        }
        XCTAssertLessThan(maxObservedStep, maxStepExpected, "Unexpected discontinuity across chunk boundary")
    }

    func testStreamingResamplerPassesThrough16kHzUnchanged() {
        let resampler = StreamingResampler(targetSampleRate: 16_000)
        let input: [Float] = (0..<512).map { Float($0) / 512.0 }
        let out = resampler.process(input, sampleRate: 16_000)
        XCTAssertEqual(out, input)
        XCTAssertTrue(resampler.flush().isEmpty)
    }

    func testStreamingResamplerHandlesSampleRateChangeMidTake() {
        let resampler = StreamingResampler(targetSampleRate: 16_000)
        let chunk48 = [Float](repeating: 0.1, count: 4800)  // 0.1 s @ 48 kHz
        let chunk44 = [Float](repeating: 0.1, count: 4410)  // 0.1 s @ 44.1 kHz
        let chunk16 = [Float](repeating: 0.1, count: 1600)  // 0.1 s @ 16 kHz

        var out: [Float] = []
        out.append(contentsOf: resampler.process(chunk48, sampleRate: 48_000))
        out.append(contentsOf: resampler.process(chunk44, sampleRate: 44_100))
        out.append(contentsOf: resampler.process(chunk16, sampleRate: 16_000))
        out.append(contentsOf: resampler.flush())

        // 0.3 s at 16 kHz = 4800 samples.
        XCTAssertEqual(Double(out.count), 4800.0, accuracy: 40.0)
    }

    func testSpeechThresholdAdaptsToMicGainAndNoiseFloor() {
        // Quiet/far mic: stays at safe 0.004 floor so soft endings aren't clipped.
        let quiet = Recorder.speechThreshold(noiseFloor: 0.001, peakRMS: 0.015)
        XCTAssertEqual(quiet, 0.004, accuracy: 0.0001)

        // Normal mic: scales gently with peak (~0.0096 for 0.08 peak).
        let normal = Recorder.speechThreshold(noiseFloor: 0.003, peakRMS: 0.08)
        XCTAssertEqual(normal, 0.0096, accuracy: 0.0002)

        // Noisy room: capped at 0.015 ceiling so voice still registers.
        let noisy = Recorder.speechThreshold(noiseFloor: 0.010, peakRMS: 0.20)
        XCTAssertEqual(noisy, 0.015, accuracy: 0.0001)

        // Initial non-finite noise floor falls back gracefully.
        let initial = Recorder.speechThreshold(noiseFloor: .infinity, peakRMS: 0)
        XCTAssertEqual(initial, 0.0075, accuracy: 0.0001)
    }

    func testModelIDOrderAndStreamingFlags() {
        XCTAssertEqual(ModelID.allCases.first, .fluidPro)
        XCTAssertTrue(ModelID.unifiedStreaming.isStreaming)
        XCTAssertFalse(ModelID.fluidPro.isStreaming)
        XCTAssertFalse(ModelID.fluidMini.isStreaming)
        XCTAssertFalse(ModelID.unified.isStreaming)
        XCTAssertEqual(ModelID(rawValue: "parakeet-unified-streaming"), .unifiedStreaming)
        XCTAssertEqual(ModelID(rawValue: "fluid-speech-mini"), .fluidMini)
    }
}
