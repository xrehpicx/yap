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

    func testSpeedPresetsPartitionAllModelsAndMeasuredStatsComputeMedian() {
        let combined = ModelID.speedPresets + ModelID.otherModels
        XCTAssertEqual(Set(combined), Set(ModelID.allCases))
        XCTAssertEqual(combined.count, ModelID.allCases.count)
        XCTAssertEqual(ModelID.speedPresets, [.unifiedStreaming, .fluidMini, .fluidPro])

        for model in ModelID.allCases {
            let p = model.speedProfile
            XCTAssertFalse(p.title.isEmpty)
            XCTAssertFalse(p.keyUpLatency.isEmpty)
            XCTAssertFalse(p.accuracySummary.isEmpty)
            XCTAssertFalse(p.sizeTag.isEmpty)
            XCTAssertGreaterThan(p.speedScore, 0)
            XCTAssertLessThanOrEqual(p.speedScore, 1)
            XCTAssertGreaterThan(p.accuracyScore, 0)
            XCTAssertLessThanOrEqual(p.accuracyScore, 1)
        }

        let entries = [
            HistoryEntry(at: "2026-12-06T00:00:00Z", text: "a", raw: nil, audioSeconds: 2, transcribeMs: 80, delivery: "pasted", model: ModelID.unifiedStreaming.rawValue, keyUpMs: 12),
            HistoryEntry(at: "2026-12-06T00:01:00Z", text: "b", raw: nil, audioSeconds: 2, transcribeMs: 90, delivery: "pasted", model: ModelID.unifiedStreaming.rawValue, keyUpMs: 24),
            HistoryEntry(at: "2026-12-06T00:02:00Z", text: "c", raw: nil, audioSeconds: 2, transcribeMs: 70, delivery: "pasted", model: ModelID.unifiedStreaming.rawValue, keyUpMs: 6),
            HistoryEntry(at: "2026-12-06T00:03:00Z", text: "d", raw: nil, audioSeconds: 2, transcribeMs: 44, delivery: "pasted", model: ModelID.fluidPro.rawValue, keyUpMs: nil),
            HistoryEntry(at: "2026-12-06T00:04:00Z", text: "e", raw: nil, audioSeconds: 2, transcribeMs: 52, delivery: "pasted", model: ModelID.fluidPro.rawValue, keyUpMs: nil),
        ]
        let stats = ModelMeasuredStats.compute(from: entries)
        XCTAssertEqual(stats[ModelID.unifiedStreaming.rawValue]?.takeCount, 3)
        XCTAssertEqual(stats[ModelID.unifiedStreaming.rawValue]?.medianKeyUpMs ?? -1, 12.0, accuracy: 0.001)
        XCTAssertEqual(stats[ModelID.fluidPro.rawValue]?.takeCount, 2)
        XCTAssertEqual(stats[ModelID.fluidPro.rawValue]?.medianKeyUpMs ?? -1, 48.0, accuracy: 0.001)
    }

    func testSpeculationSampleClockInvariantRejectsLagSoftResumeAndEarlyRelease() {
        let spec = SpeculationBox.Result(
            take: 7, loudEndAtSpec: 2.00, coveredEndSeconds: 2.12,
            raw: "Hello world.", text: "Hello world.", ms: 18)

        // 1) Clean quiet hit: loudEnd + 0.10 <= coveredEnd (2.10 <= 2.12) and total - coveredEnd <= 0.10.
        let clean = Recorder.CaptureTimeline(totalSeconds: 2.18, loudEndSeconds: 2.00, heard: true, noiseFloorReady: true)
        XCTAssertTrue(SpeculationBox.canAccept(spec: spec, take: 7, timeline: clean, stopSilenceSeconds: 0.10, maxUncoveredSeconds: 0.10))

        // 2) Feed lag: recorder captured speech through 3.50s while speculation only covered 2.12s.
        let lagged = Recorder.CaptureTimeline(totalSeconds: 3.65, loudEndSeconds: 3.50, heard: true, noiseFloorReady: true)
        XCTAssertFalse(SpeculationBox.canAccept(spec: spec, take: 7, timeline: lagged, stopSilenceSeconds: 0.10, maxUncoveredSeconds: 0.10))

        // 3) Quiet post-pause resume: speaker paused at 2.00s, then resumed softly at 2.08s.
        let resumed = Recorder.CaptureTimeline(totalSeconds: 2.20, loudEndSeconds: 2.08, heard: true, noiseFloorReady: true)
        XCTAssertFalse(SpeculationBox.canAccept(spec: spec, take: 7, timeline: resumed, stopSilenceSeconds: 0.10, maxUncoveredSeconds: 0.10))

        // 4) Too much unexamined trailing audio (>100 ms past coveredEnd).
        let stale = Recorder.CaptureTimeline(totalSeconds: 2.35, loudEndSeconds: 2.00, heard: true, noiseFloorReady: true)
        XCTAssertFalse(SpeculationBox.canAccept(spec: spec, take: 7, timeline: stale, stopSilenceSeconds: 0.10, maxUncoveredSeconds: 0.10))

        // 5) Noise floor unknown -> fail closed.
        let noFloor = Recorder.CaptureTimeline(totalSeconds: 2.18, loudEndSeconds: 2.00, heard: true, noiseFloorReady: false)
        XCTAssertFalse(SpeculationBox.canAccept(spec: spec, take: 7, timeline: noFloor, stopSilenceSeconds: 0.10, maxUncoveredSeconds: 0.10))

        // 6) Acceptance threshold is anchored to noise floor, independent of loud peaks.
        XCTAssertEqual(Recorder.acceptanceThreshold(noiseFloor: 0.001), 0.004, accuracy: 0.0001)
        XCTAssertEqual(Recorder.acceptanceThreshold(noiseFloor: 0.004), 0.008, accuracy: 0.0001)

        // 7) Sealing stops post-key-up attempts, and `fail(take:)` always clears pending.
        let box = SpeculationBox()
        XCTAssertTrue(box.shouldAttempt(take: 9, loudEnd: 1.0, coveredEnd: 1.12, refreshInterval: 0.10))
        XCTAssertTrue(box.isPending(take: 9))
        box.fail(take: 9)
        XCTAssertFalse(box.isPending(take: 9))
        box.seal(take: 9)
        XCTAssertFalse(box.shouldAttempt(take: 9, loudEnd: 1.0, coveredEnd: 1.30, refreshInterval: 0.10))
    }

    func testSpeculationCoverageExtensionByASREqualityPreservesValidPolish() {
        let box = SpeculationBox()
        // Early speculation triggers at 40 ms silence (loudEnd = 2.00, covered = 2.05) while LLM starts.
        XCTAssertTrue(box.shouldAttempt(take: 12, loudEnd: 2.00, coveredEnd: 2.05, refreshInterval: 0.06))
        box.recordPendingASR(take: 12, loudEnd: 2.00, coveredEnd: 2.05, raw: "Ship it tomorrow.", screenVersion: 1)

        // While the LLM is still running, silence continues to 2.13s; ASR refresh sees the exact same `raw`
        // and extends `coveredEnd` in O(1) without re-launching the LLM.
        XCTAssertTrue(box.shouldAttempt(take: 12, loudEnd: 2.00, coveredEnd: 2.13, refreshInterval: 0.06))
        XCTAssertTrue(
            box.extendCoverageIfUnchanged(
                take: 12, loudEnd: 2.00, coveredEnd: 2.13, raw: "Ship it tomorrow.", screenVersion: 1))

        // Now the decoupled LLM finishes for the original 2.05s pass -> inherits the extended 2.13s coverage!
        box.storePolish(
            take: 12, loudEnd: 2.00, coveredEnd: 2.05, raw: "Ship it tomorrow.",
            text: "Ship it tomorrow.", ms: 42, screenVersion: 1)

        let keyUpTimeline = Recorder.CaptureTimeline(
            totalSeconds: 2.18, loudEndSeconds: 2.00, heard: true, noiseFloorReady: true)
        guard let res = box.result(take: 12) else { return XCTFail("Expected stored polish result") }
        XCTAssertEqual(res.coveredEndSeconds, 2.13, accuracy: 1e-6)
        XCTAssertTrue(
            SpeculationBox.canAccept(
                spec: res, take: 12, timeline: keyUpTimeline,
                stopSilenceSeconds: 0.10, maxUncoveredSeconds: 0.10))

        // Invariant I5: a newer raw hypothesis invalidates stale polish completions.
        box.recordPendingASR(take: 12, loudEnd: 2.25, coveredEnd: 2.30, raw: "Ship it tomorrow morning.", screenVersion: 1)
        XCTAssertNil(box.result(take: 12))
        box.storePolish(
            take: 12, loudEnd: 2.00, coveredEnd: 2.05, raw: "Ship it tomorrow.",
            text: "STALE", ms: 90, screenVersion: 1)
        XCTAssertNil(box.result(take: 12), "Stale polish for superseded ASR must never overwrite newer hypothesis")
    }

    func testSpeculativePolisherDeduplicatesAndReusesSyncMemo() async {
        let polisher = SpeculativePolisher()
        await polisher.beginTake(42)
        let ctx = TakePolishContext(
            take: 1, format: true, localPolish: false, enableITN: false,
            bundleIdentifier: nil, inlineCode: false, learned: .empty, voiceCommands: [])
        let key = PolishRequestKey(takeID: 42, raw: "um ship it tomorrow", context: ctx, screenVersion: 0)

        let exp = expectation(description: "speculative polish finishes")
        await polisher.submitSpeculative(key: key, context: ctx, screen: nil) { completedKey, entry in
            XCTAssertEqual(completedKey, key)
            XCTAssertEqual(entry.output.text, "Ship it tomorrow")
            exp.fulfill()
        }
        await fulfillment(of: [exp], timeout: 5.0)

        // Synchronous O(1) lookup on the key-up critical path returns immediately!
        XCTAssertEqual(polisher.cachedResult(for: key)?.output.text, "Ship it tomorrow")

        // Normal-path `resolveFinal` hits the exact same memoized entry with zero duplicate compute.
        let finalEntry = await polisher.resolveFinal(key: key, context: ctx, screen: nil)
        XCTAssertEqual(finalEntry.output.text, "Ship it tomorrow")
    }

    func testVoicedSpeechDetectorDistinguishesSpeechFromSilenceAndStationaryNoise() {
        // Pure silence -> false
        XCTAssertFalse(LabStream.hasVoicedSpeech([Float](repeating: 0, count: 16_000)))
        // Steady 60 Hz hum (constant RMS, no speech modulation) -> false
        let hum: [Float] = (0..<32_000).map { Float(0.03 * sin(2.0 * .pi * 60.0 * Double($0) / 16_000.0)) }
        XCTAssertFalse(LabStream.hasVoicedSpeech(hum))
        // Modulated speech-like bursts (alternating 400 ms loud / 200 ms quiet) -> true
        let speechLike: [Float] = (0..<32_000).map { i in
            let phase = (i / 3200) % 3
            let amp: Float = phase < 2 ? 0.08 : 0.002
            return amp * Float(sin(2.0 * .pi * 220.0 * Double(i) / 16_000.0))
        }
        XCTAssertTrue(LabStream.hasVoicedSpeech(speechLike))
    }
}
