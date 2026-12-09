import Foundation
import XCTest
@testable import yap_helper

final class LiveDiarizationAndAmbientPowerTests: XCTestCase {

    // MARK: - Track A: LiveASRCommitTracker

    func testASRCommitTrackerTwoPassAgreementAndNoDuplicates() {
        let tracker = LiveASRCommitTracker()

        // Pass 1 (window 0..2.0 s, ongoing speech, no trailing silence): nothing commits yet.
        let p1Words = [
            MeetingWord(text: "Hello", start: 0.10, end: 0.45),
            MeetingWord(text: "world", start: 0.50, end: 0.85),
            MeetingWord(text: "testing", start: 1.55, end: 1.95), // inside 0.5 s right holdback
        ]
        let r1 = tracker.ingestPass(words: p1Words, windowEndSeconds: 2.0, trailingSilenceSeconds: 0.05)
        XCTAssertTrue(r1.newlyCommitted.isEmpty)
        XCTAssertEqual(r1.tentative.count, 3)

        // Pass 2 (window 0..3.0 s): "Hello" and "world" agree within 150 ms midpoint jitter and end <= 2.5 s -> commit!
        let p2Words = [
            MeetingWord(text: "Hello", start: 0.14, end: 0.48),
            MeetingWord(text: "world", start: 0.52, end: 0.88),
            MeetingWord(text: "testing", start: 1.56, end: 1.96),
            MeetingWord(text: "live", start: 2.55, end: 2.95),
        ]
        let r2 = tracker.ingestPass(words: p2Words, windowEndSeconds: 3.0, trailingSilenceSeconds: 0.05)
        XCTAssertEqual(r2.newlyCommitted.map(\.text), ["Hello", "world", "testing"])
        XCTAssertEqual(r2.tentative.map(\.text), ["live"])

        // Pass 3 (pause >= 0.60 s): flushes "live" without duplicating "testing" even if shifted slightly forward.
        let p3Words = [
            MeetingWord(text: "testing", start: 1.90, end: 2.15), // slight drift across frontier -> must be deduped!
            MeetingWord(text: "live", start: 2.55, end: 2.95),
        ]
        let r3 = tracker.ingestPass(words: p3Words, windowEndSeconds: 4.0, trailingSilenceSeconds: 0.70)
        XCTAssertEqual(r3.newlyCommitted.map(\.text), ["live"])
        XCTAssertTrue(r3.tentative.isEmpty)
    }

    func testASRCommitTrackerSinglePassPauseCommit() {
        let tracker = LiveASRCommitTracker()
        let words = [
            MeetingWord(text: "Quick", start: 0.10, end: 0.40),
            MeetingWord(text: "reply", start: 0.45, end: 0.85),
        ]
        // Trailing silence >= 0.35 s commits everything before gap in a single pass!
        let r = tracker.ingestPass(words: words, windowEndSeconds: 1.35, trailingSilenceSeconds: 0.40)
        XCTAssertEqual(r.newlyCommitted.map(\.text), ["Quick", "reply"])
        XCTAssertTrue(r.tentative.isEmpty)
    }

    // MARK: - Track A: LiveSpeakerIdentityTracker (3-level slot -> cluster -> name + co-activity veto)

    private func unitBasis(_ index: Int, dim: Int = 256, noise: Float = 0) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[index % dim] = 1.0
        if noise > 0 { v[(index + 1) % dim] = noise }
        return SpeakerVoiceprintStore.normalize(v)
    }

    func testVoiceIDMonotonicTieredUpgrades() {
        let rajEmb = unitBasis(0)
        let bishalEmb = unitBasis(1)
        let profiles = [
            SpeakerVoiceprintStore.Entry(name: "Raj", centroid: rajEmb, sampleCount: 3),
            SpeakerVoiceprintStore.Entry(name: "Bishal", centroid: bishalEmb, sampleCount: 3),
        ]
        let tracker = LiveSpeakerIdentityTracker(enrolledProfiles: profiles, sensitivity: .balanced, channel: .mixed)

        // At 2.0 s: even a high-cosine match stays in unsure tier ("Raj ?") to prevent noisy early hard-labels.
        let u1 = tracker.ingestEmbedding(slot: 0, embedding: rajEmb, durationSeconds: 2.0, spanStartSeconds: 0.0)
        XCTAssertEqual(u1.labels["SPEAKER_00"], "Raj ?")

        // At 5.0 s (second consecutive confident check): upgrades monotonically to "Raj"!
        let u2 = tracker.ingestEmbedding(slot: 0, embedding: rajEmb, durationSeconds: 3.0, spanStartSeconds: 2.5)
        XCTAssertEqual(u2.labels["SPEAKER_00"], "Raj")

        // Noisy / weak later clip must NEVER downgrade an already-resolved confident name.
        let u3 = tracker.ingestEmbedding(slot: 0, embedding: unitBasis(0, noise: 0.4), durationSeconds: 2.0, spanStartSeconds: 6.0)
        XCTAssertEqual(u3.labels["SPEAKER_00"], "Raj")
    }

    func testClusterMergeRespectsCoActivityVeto() {
        let embA = unitBasis(5)
        let embNearA = unitBasis(5, noise: 0.15) // cosine ~ 0.989 (well above 0.72 merge threshold!)

        // Case 1: NO co-activity -> slots 0 and 1 with matching voices merge after both reach >= 5 s clean speech.
        let noOverlap = LiveSpeakerIdentityTracker(enrolledProfiles: [])
        _ = noOverlap.ingestEmbedding(slot: 0, embedding: embA, durationSeconds: 3.0, spanStartSeconds: 0)
        _ = noOverlap.ingestEmbedding(slot: 0, embedding: embA, durationSeconds: 2.5, spanStartSeconds: 3)
        _ = noOverlap.ingestEmbedding(slot: 1, embedding: embNearA, durationSeconds: 3.0, spanStartSeconds: 10)
        let merged = noOverlap.ingestEmbedding(slot: 1, embedding: embNearA, durationSeconds: 2.5, spanStartSeconds: 13)
        XCTAssertEqual(merged.aliases["SPEAKER_01"], "SPEAKER_00")

        // Case 2: Simultaneous overlap >= 0.50 s -> co-activity veto BLOCKS the merge!
        let withOverlap = LiveSpeakerIdentityTracker(enrolledProfiles: [])
        // Feed 60 frames (0.60 s) where BOTH slot 0 and slot 1 have P = 0.85.
        var probs = [Float](repeating: 0, count: 60 * 8)
        for f in 0..<60 {
            probs[f * 8 + 0] = 0.85
            probs[f * 8 + 1] = 0.85
        }
        _ = withOverlap.observeFrames(
            audio16k: [Float](repeating: 0, count: 16_000),
            audioStartSeconds: 0,
            probabilities: probs,
            frameCount: 60,
            numSpeakers: 8,
            probStartSeconds: 0
        )
        _ = withOverlap.ingestEmbedding(slot: 0, embedding: embA, durationSeconds: 5.5, spanStartSeconds: 1)
        let vetoed = withOverlap.ingestEmbedding(slot: 1, embedding: embNearA, durationSeconds: 5.5, spanStartSeconds: 10)
        XCTAssertNil(vetoed.aliases["SPEAKER_01"], "Co-activity veto must prevent merging simultaneously active speakers")
    }

    // MARK: - Track A: LiveSegmentStabilizer (Stable IDs + Zero Cross-Channel Label Ping-Pong)

    func testSegmentStabilizerStableIDsAndNoCrossChannelClobber() {
        let stab = LiveSegmentStabilizer(mutableWindowSeconds: 15.0)

        let micWords = [MeetingWord(text: "Hey", start: 0.5, end: 0.8, speakerId: "YOU", channel: .mic)]
        let d1 = stab.apply(
            committedWords: micWords, tentativeWords: [], channel: .mic,
            speakerLabels: ["YOU": "You"], aliases: [:], nowSeconds: 1.0)
        XCTAssertEqual(d1.upserted.count, 1)
        let youSegId = d1.upserted[0].id
        XCTAssertEqual(d1.upserted[0].speakerLabel, "You")

        // System channel update does NOT contain "YOU" in speakerLabels -> must NEVER clobber "You" -> "YOU"!
        let sysWords = [MeetingWord(text: "Hi", start: 1.2, end: 1.5, speakerId: "SPEAKER_00", channel: .system)]
        let d2 = stab.apply(
            committedWords: sysWords, tentativeWords: [], channel: .system,
            speakerLabels: ["SPEAKER_00": "Speaker 1"], aliases: [:], nowSeconds: 2.0)
        XCTAssertEqual(d2.upserted.count, 1) // Only the new system segment, NOT the mic segment!
        XCTAssertEqual(stab.segments.first(where: { $0.id == youSegId })?.speakerLabel, "You")

        // Voice ID upgrades SPEAKER_00 -> "Pooja" later (even beyond mutable window): updates label in-place with SAME ID!
        let sysSegId = d2.upserted[0].id
        let d3 = stab.apply(
            committedWords: [], tentativeWords: [], channel: .system,
            speakerLabels: ["SPEAKER_00": "Pooja"], aliases: [:], nowSeconds: 30.0)
        XCTAssertEqual(d3.upserted.count, 1)
        XCTAssertEqual(d3.upserted[0].id, sysSegId)
        XCTAssertEqual(d3.upserted[0].speakerLabel, "Pooja")
        XCTAssertEqual(d3.upserted[0].text, "Hi")
    }

    // MARK: - Track B: AudioBufferSizeArbiter

    func testBufferSizeArbiterSmallestRequestWins() {
        XCTAssertEqual(AudioBufferSizeArbiter.effectiveFrames(requests: [], fallback: 512), 512)
        XCTAssertEqual(AudioBufferSizeArbiter.effectiveFrames(requests: [4096], fallback: 512), 4096)
        // Dictation (128) ALWAYS beats Ambient (4096).
        XCTAssertEqual(AudioBufferSizeArbiter.effectiveFrames(requests: [4096, 128], fallback: 512), 128)
        XCTAssertEqual(AudioBufferSizeArbiter.effectiveFrames(requests: [4096, 1024], fallback: 512), 1024)
    }

    // MARK: - Track B: AmbientRawPreGate (Zero-Alloc Quiet Gate, Pre-Roll, Impulse, Muted Mic)

    func testRawPreGateQuietStaysClosedAndSpeechWakesWithPreRoll() {
        let gate = AmbientRawPreGate(sampleRate: 48_000)
        let block = 4096

        // 1. Feed 3 seconds of quiet room noise (~ -58 dBFS). Gate must stay CLOSED.
        var quiet = [Float](repeating: 0, count: block)
        for i in 0..<block { quiet[i] = Float(sin(Double(i) * 0.17)) * 0.0012 }
        for _ in 0..<35 {
            let ev = quiet.withUnsafeBufferPointer { gate.ingest(pointer: $0.baseAddress!, count: block, sampleRate: 48_000) }
            XCTAssertFalse(ev.gateOpen, "Quiet room must never open the pre-gate")
        }

        // 2. Feed moderate speech onset (+8 dB above floor -> below +12 dB impulse threshold,
        //    above +6 dB sustained speech threshold). Gate must open via `.speech` with >= 0.75 s pre-roll!
        var speech = [Float](repeating: 0, count: block)
        for i in 0..<block { speech[i] = Float(sin(Double(i) * 2.0 * .pi * 300.0 / 48_000.0)) * 0.0032 }
        let evWake = speech.withUnsafeBufferPointer { gate.ingest(pointer: $0.baseAddress!, count: block, sampleRate: 48_000) }
        XCTAssertTrue(evWake.gateOpen)
        XCTAssertTrue(evWake.justOpened)
        XCTAssertEqual(evWake.reason, .speech)

        var drained: [Float] = []
        let n = gate.drainUnread(into: &drained)
        // Expect >= 0.75 s pre-roll (36,000 samples) + current block (4,096 samples).
        XCTAssertGreaterThanOrEqual(n, 36_000 + block)
    }

    func testRawPreGateSharpImpulseWakesAndMutedStreamDetected() {
        let gate = AmbientRawPreGate(sampleRate: 48_000)
        let block = 4096
        var quiet = [Float](repeating: 0, count: block)
        for i in 0..<block { quiet[i] = Float(sin(Double(i) * 0.13)) * 0.0015 }
        for _ in 0..<15 {
            _ = quiet.withUnsafeBufferPointer { gate.ingest(pointer: $0.baseAddress!, count: block, sampleRate: 48_000) }
        }

        // Single sharp door-knock impulse (2 ms spike inside quiet block).
        var knock = quiet
        for i in 1000..<1096 { knock[i] = 0.28 * Float(sin(Double(i - 1000) * 0.3)) }
        let ev = knock.withUnsafeBufferPointer { gate.ingest(pointer: $0.baseAddress!, count: block, sampleRate: 48_000) }
        XCTAssertTrue(ev.gateOpen, "Sharp transient door knock must wake pre-gate immediately")
        XCTAssertEqual(ev.reason, .impulse)

        // Exact-zero stream (hardware mute) must be detected cleanly without driving floor to -inf.
        gate.reset(sampleRate: 48_000)
        let zeros = [Float](repeating: 0, count: block)
        var lastEv: AmbientRawPreGate.Evaluation?
        for _ in 0..<10 {
            lastEv = zeros.withUnsafeBufferPointer { gate.ingest(pointer: $0.baseAddress!, count: block, sampleRate: 48_000) }
        }
        XCTAssertEqual(lastEv?.isMutedZeroStream, true)
        XCTAssertTrue((lastEv?.noiseFloorDB ?? -999).isFinite)
    }

    // MARK: - Track B: AmbientRoomAwareness (Steady Fan Rejection + Idle Unload)

    func testRoomAwarenessEnvelopeModulationDistinguishesFanFromKnock() {
        let sr = 16_000
        let win = MeetingSoundEventDetector.windowSamples
        // Steady fan tone: flat envelope -> hasEnvelopeModulation must be false.
        var fan = [Float](repeating: 0, count: win)
        for i in 0..<win { fan[i] = 0.04 * sinf(Float(i) * 2.0 * .pi * 180.0 / Float(sr)) }
        XCTAssertFalse(AmbientRoomAwareness.hasEnvelopeModulation(fan, rmsFloor: 0.028))

        // Pulsing knock/alarm bursts -> hasEnvelopeModulation must be true.
        var pulse = [Float](repeating: 0, count: win)
        for i in 0..<win {
            let sec = Double(i) / Double(sr)
            if (sec >= 0.4 && sec <= 0.55) || (sec >= 1.1 && sec <= 1.25) {
                pulse[i] = 0.25 * sinf(Float(i) * 2.0 * .pi * 800.0 / Float(sr))
            }
        }
        XCTAssertTrue(AmbientRoomAwareness.hasEnvelopeModulation(pulse, rmsFloor: 0.005))
    }
}
