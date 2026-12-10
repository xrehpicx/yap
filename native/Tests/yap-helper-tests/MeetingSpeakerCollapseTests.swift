import XCTest

@testable import yap_helper

// MARK: - Deterministic Test Doubles

private struct StubASR: MeetingASRProvider {
    let wordsByTrack: [String: [MeetingTimedWord]]

    func transcribe(_ request: MeetingASRRequest) async throws -> [MeetingTimedWord] {
        let all = wordsByTrack[request.trackId] ?? []
        let end = request.startSeconds + Double(request.audio.count) / 16_000.0
        return all.compactMap { w in
            guard w.end > request.startSeconds && w.start < end else { return nil }
            var copy = w
            copy.start = max(0, w.start - request.startSeconds)
            copy.end = max(copy.start + 0.01, w.end - request.startSeconds)
            copy.channel = request.channel
            copy.speakerId = request.speakerId
            return copy
        }
    }
}

private struct StubDiarizer: MeetingDiarizationProvider {
    let output: MeetingDiarizationOutput

    func diarize(audio: [Float]) async throws -> MeetingDiarizationOutput {
        output
    }
}

private enum CollapseSynth {
    static func speechTone(duration: Double, level: Float = 0.15) -> [Float] {
        let n = Int(duration * 16_000)
        return (0..<n).map { i in
            let t = Float(i) / 16_000.0
            let mod = 0.6 + 0.4 * sinf(2 * .pi * 4.0 * t)
            return level * mod * (sinf(2 * .pi * 440 * t) + 0.5 * sinf(2 * .pi * 880 * t))
        }
    }

    static func makeWords(_ tokens: [(text: String, start: Double, end: Double)]) -> [MeetingTimedWord] {
        tokens.map { MeetingWord(text: $0.text, start: $0.start, end: $0.end, confidence: 0.95, speakerId: "ROOM_a", channel: .mic) }
    }
}

// MARK: - Multi-Speaker Collapse Regression Tests

final class MeetingSpeakerCollapseTests: XCTestCase {

    // MARK: 1. Collab Room Slot Resolution & Single-Speaker Precision

    func testResolveRoomDiarizationSlotsSeparatesOwnerPeerAndGuests() {
        let eBishal: [Float] = [1, 0, 0, 0]
        let eRaj: [Float]    = [0, 1, 0, 0]
        let eHitesh: [Float] = [0, 0, 1, 0]
        let ePooja: [Float]  = [0, 0, 0, 1]

        let participants: [MeetingMultiMicFusion.RoomParticipant] = [
            .init(deviceId: "dev-bishal", displayName: "Bishal", voiceprints: [eBishal]),
            .init(deviceId: "dev-raj", displayName: "Raj", voiceprints: [eRaj]),
        ]

        let res = MeetingMultiMicFusion.resolveRoomDiarizationSlots(
            slotIDs: ["SPEAKER_00", "SPEAKER_01", "SPEAKER_02", "SPEAKER_03"],
            slotDurations: ["SPEAKER_00": 15.0, "SPEAKER_01": 12.0, "SPEAKER_02": 10.0, "SPEAKER_03": 8.0],
            slotEmbeddings: [
                "SPEAKER_00": eHitesh,
                "SPEAKER_01": eBishal,
                "SPEAKER_02": ePooja,
                "SPEAKER_03": eRaj,
            ],
            ownerDeviceId: "dev-bishal",
            ownerSpeakerId: "ROOM_dev-bishal",
            participants: participants,
            trackIndex: 0)

        XCTAssertEqual(res.slotToTarget["SPEAKER_01"], "ROOM_dev-bishal")
        XCTAssertEqual(res.slotToTarget["SPEAKER_03"], "ROOM_dev-raj")
        XCTAssertTrue(res.slotToTarget["SPEAKER_00"]?.hasPrefix("TRACKGUEST_0_") == true)
        XCTAssertTrue(res.slotToTarget["SPEAKER_02"]?.hasPrefix("TRACKGUEST_0_") == true)
        XCTAssertNotEqual(res.slotToTarget["SPEAKER_00"], res.slotToTarget["SPEAKER_02"])
    }

    func testResolveRoomDiarizationSlotsNeverOverSplitsSingleEnrolledSpeaker() {
        let eOwner: [Float]   = [1, 0, 0, 0]
        let eOwnerAlt: [Float] = [0.85, 0.52, 0, 0] // cosine 0.85 to owner (> 0.54)

        let participants: [MeetingMultiMicFusion.RoomParticipant] = [
            .init(deviceId: "dev-bishal", displayName: "Bishal", voiceprints: [eOwner]),
        ]

        let res = MeetingMultiMicFusion.resolveRoomDiarizationSlots(
            slotIDs: ["SPEAKER_00", "SPEAKER_01", "SPEAKER_02"],
            slotDurations: ["SPEAKER_00": 30.0, "SPEAKER_01": 6.0, "SPEAKER_02": 0.4],
            slotEmbeddings: [
                "SPEAKER_00": eOwner,
                "SPEAKER_01": eOwnerAlt,
            ],
            ownerDeviceId: "dev-bishal",
            ownerSpeakerId: "ROOM_dev-bishal",
            participants: participants,
            trackIndex: 0)

        XCTAssertEqual(Set(res.slotToTarget.values), ["ROOM_dev-bishal"],
                       "same-voice split and <0.8s blip must collapse back to single owner")
    }

    func testResolveRoomDiarizationSlotsHandlesUnenrolledOwnerWithoutOverSplit() {
        // Owner has NO saved Voice ID, yet diarizer split their monologue into two similar slots.
        let eAlex1: [Float] = [0.95, 0.31, 0, 0]
        let eAlex2: [Float] = [0.90, 0.43, 0, 0] // cosine ~0.99
        let eGuest: [Float] = [0, 0, 1, 0]       // cosine 0.0

        let participants: [MeetingMultiMicFusion.RoomParticipant] = [
            .init(deviceId: "dev-alex", displayName: "Alex", voiceprints: []),
        ]

        let single = MeetingMultiMicFusion.resolveRoomDiarizationSlots(
            slotIDs: ["SPEAKER_00", "SPEAKER_01"],
            slotDurations: ["SPEAKER_00": 25.0, "SPEAKER_01": 10.0],
            slotEmbeddings: ["SPEAKER_00": eAlex1, "SPEAKER_01": eAlex2],
            ownerDeviceId: "dev-alex",
            ownerSpeakerId: "ROOM_dev-alex",
            participants: participants,
            trackIndex: 0)
        XCTAssertEqual(Set(single.slotToTarget.values), ["ROOM_dev-alex"])

        let multi = MeetingMultiMicFusion.resolveRoomDiarizationSlots(
            slotIDs: ["SPEAKER_00", "SPEAKER_01"],
            slotDurations: ["SPEAKER_00": 25.0, "SPEAKER_01": 10.0],
            slotEmbeddings: ["SPEAKER_00": eAlex1, "SPEAKER_01": eGuest],
            ownerDeviceId: "dev-alex",
            ownerSpeakerId: "ROOM_dev-alex",
            participants: participants,
            trackIndex: 0)
        XCTAssertEqual(multi.slotToTarget["SPEAKER_00"], "ROOM_dev-alex")
        XCTAssertTrue(multi.slotToTarget["SPEAKER_01"]?.hasPrefix("TRACKGUEST_0_") == true)
    }

    func testCollapseProbabilityMatrixTakesPerFrameMax() {
        let mat = SpeakerProbabilityMatrix(
            speakerIDs: ["S0", "S1", "S2"],
            frameDurationSeconds: 0.1,
            probabilities: [
                0.8, 0.2, 0.1,
                0.1, 0.9, 0.7,
            ])
        let collapsed = MeetingMultiMicFusion.collapseProbabilityMatrix(
            mat, slotMapping: ["S0": "A", "S1": "A", "S2": "B"])
        XCTAssertEqual(collapsed.speakerIDs, ["A", "B"])
        XCTAssertEqual(collapsed.numFrames, 2)
        XCTAssertEqual(collapsed.probabilities[0], 0.8, accuracy: 1e-5)
        XCTAssertEqual(collapsed.probabilities[1], 0.1, accuracy: 1e-5)
        XCTAssertEqual(collapsed.probabilities[2], 0.9, accuracy: 1e-5)
        XCTAssertEqual(collapsed.probabilities[3], 0.7, accuracy: 1e-5)
    }

    // MARK: 2. End-to-End Collab Room Track Multi-Speaker Separation

    func testCollabRoomTrackDiarizesContinuousMultiSpeakerConversation() async throws {
        // Simulates Bishal's laptop mic picking up a continuous 12 s 3-person back-and-forth
        // (Guest 1 -> Bishal -> Guest 2) with zero long silences between turns.
        let audio = CollapseSynth.speechTone(duration: 12.0, level: 0.12)
        let track = MeetingFusionTrack.inMemory(
            id: "mic:dev-bishal", kind: .room, ownerDeviceId: "dev-bishal", displayName: "Bishal", samples: audio)
        let grid = MeetingMultiMicFusion.makeGrid(tracks: [track])!
        let analysis = MeetingMultiMicFusion.analyze(room: [track], system: [], grid: grid)

        let eBishal: [Float] = [1, 0, 0, 0]
        let eGuest1: [Float] = [0, 1, 0, 0]
        let eGuest2: [Float] = [0, 0, 1, 0]
        let participants: [MeetingMultiMicFusion.RoomParticipant] = [
            .init(deviceId: "dev-bishal", displayName: "Bishal", voiceprints: [eBishal]),
        ]

        let words = CollapseSynth.makeWords([
            ("nobody", 0.5, 1.2), ("gets", 1.3, 1.9), ("horny.", 2.0, 3.0),
            ("why", 4.2, 4.7), ("not", 4.8, 5.4), ("possible?", 5.5, 6.8),
            ("we", 8.2, 8.8), ("analyze", 8.9, 10.0), ("ourselves.", 10.1, 11.2),
        ])
        let segs: [(speakerId: String, start: Double, end: Double)] = [
            ("SPEAKER_00", 0.2, 3.5),
            ("SPEAKER_01", 4.0, 7.2),
            ("SPEAKER_02", 7.8, 11.6),
        ]
        let diarOut = MeetingDiarizationOutput(
            engine: .nemotron3Rolling,
            segments: segs,
            matrix: SpeakerProbabilityMatrix.fromSegments(segs, frameDurationSeconds: 0.05),
            speakerEmbeddings: ["SPEAKER_00": eGuest1, "SPEAKER_01": eBishal, "SPEAKER_02": eGuest2],
            processingSeconds: 0.1)

        let result = try await MeetingMultiMicFusion.transcribe(
            room: [track], system: [], analysis: analysis, participants: participants,
            asr: StubASR(wordsByTrack: ["mic:dev-bishal": words]),
            embedder: nil,
            diarizer: StubDiarizer(output: diarOut))

        func spk(_ text: String) -> String? { result.words.first { $0.text == text }?.speakerId }
        XCTAssertEqual(spk("why"), "ROOM_dev-bishal")
        XCTAssertEqual(spk("possible?"), "ROOM_dev-bishal")
        XCTAssertEqual(spk("nobody"), "GUEST_1")
        XCTAssertEqual(spk("analyze"), "GUEST_2")
        XCTAssertEqual(Set(result.words.map(\.speakerId)).count, 3,
                       "3 speakers in one continuous 12 s room region must not collapse into Bishal")
    }

    func testCollabRoomTrackSingleSpeakerMonologueStaysUnsplit() async throws {
        let audio = CollapseSynth.speechTone(duration: 12.0, level: 0.12)
        let track = MeetingFusionTrack.inMemory(
            id: "mic:dev-bishal", kind: .room, ownerDeviceId: "dev-bishal", displayName: "Bishal", samples: audio)
        let grid = MeetingMultiMicFusion.makeGrid(tracks: [track])!
        let analysis = MeetingMultiMicFusion.analyze(room: [track], system: [], grid: grid)

        let eBishal1: [Float] = [1.0, 0.0, 0, 0]
        let eBishal2: [Float] = [0.92, 0.39, 0, 0] // same speaker, cosine 0.92
        let participants: [MeetingMultiMicFusion.RoomParticipant] = [
            .init(deviceId: "dev-bishal", displayName: "Bishal", voiceprints: [eBishal1]),
        ]
        let words = CollapseSynth.makeWords([
            ("a", 0.5, 1.5), ("macbook", 1.6, 3.0), ("has", 3.1, 4.0),
            ("six", 6.0, 7.0), ("speakers", 7.1, 9.0), ("inside.", 9.1, 11.0),
        ])
        let segs: [(speakerId: String, start: Double, end: Double)] = [
            ("SPEAKER_00", 0.2, 5.5),
            ("SPEAKER_01", 5.8, 11.4),
        ]
        let diarOut = MeetingDiarizationOutput(
            engine: .nemotron3Rolling,
            segments: segs,
            matrix: SpeakerProbabilityMatrix.fromSegments(segs, frameDurationSeconds: 0.05),
            speakerEmbeddings: ["SPEAKER_00": eBishal1, "SPEAKER_01": eBishal2],
            processingSeconds: 0.1)

        let result = try await MeetingMultiMicFusion.transcribe(
            room: [track], system: [], analysis: analysis, participants: participants,
            asr: StubASR(wordsByTrack: ["mic:dev-bishal": words]),
            embedder: nil,
            diarizer: StubDiarizer(output: diarOut))

        XCTAssertEqual(Set(result.words.map(\.speakerId)), ["ROOM_dev-bishal"],
                       "single speaker monologue must stay 100% owner with zero phantom guests")
        XCTAssertEqual(result.guestCount, 0)
    }

    // MARK: 3. Single-Mic Long-Turn Collapse Detection & Splicing

    func testDetectLongTurnCandidatesBridgesUpToTwoSecondPausesAndContention() {
        // SPEAKER_00 talks 2..8 s and 9.7..22 s (1.7 s pause <= 2.0 s), with SPEAKER_01
        // contending at 7.2..8.0 s — must surface as one continuous >=14 s candidate!
        let segs: [(speakerId: String, start: Double, end: Double)] = [
            ("SPEAKER_00", 2.0, 8.0),
            ("SPEAKER_01", 7.2, 8.0),
            ("SPEAKER_00", 9.7, 22.0),
        ]
        let mat = SpeakerProbabilityMatrix.fromSegments(segs, frameDurationSeconds: 0.05)
        let cands = MeetingDiarizerRunner.detectLongTurnCandidates(matrix: mat)
        XCTAssertEqual(cands.count, 1)
        XCTAssertEqual(cands[0].speakerIndex, 0)
        XCTAssertLessThanOrEqual(Double(cands[0].startFrame) * mat.frameDurationSeconds, 2.1)
        XCTAssertGreaterThanOrEqual(Double(cands[0].endFrame) * mat.frameDurationSeconds, 21.9)
    }

    func testSpliceSubTurnSplitSeparatesDistinctVoicesAndRejectsSameVoiceOverSplit() {
        let baseSegs: [(speakerId: String, start: Double, end: Double)] = [
            ("SPEAKER_00", 0.0, 20.0),
        ]
        let baseMatrix = SpeakerProbabilityMatrix.fromSegments(baseSegs, frameDurationSeconds: 0.1)
        let cands = MeetingDiarizerRunner.detectLongTurnCandidates(matrix: baseMatrix)
        XCTAssertEqual(cands.count, 1)
        XCTAssertTrue(cands[0].isSingleSpeakerMatrix)

        let subSegs: [(speakerId: String, start: Double, end: Double)] = [
            ("SPEAKER_00", 0.0, 10.0),
            ("SPEAKER_01", 10.2, 19.8),
        ]
        let subMatrix = SpeakerProbabilityMatrix.fromSegments(subSegs, frameDurationSeconds: 0.1)

        // Distinct voices (cosine = 0.0 < 0.65) -> MUST split cleanly into 2 columns!
        let split = MeetingDiarizerRunner.spliceSubTurnSplit(
            into: baseMatrix,
            embMap: ["SPEAKER_00": [0.7, 0.7, 0, 0]],
            candidate: cands[0],
            subOriginSeconds: 0.0,
            subMatrix: subMatrix,
            subEmbeddings: ["SPEAKER_00": [1, 0, 0, 0], "SPEAKER_01": [0, 1, 0, 0]])
        XCTAssertTrue(split.didSplit)
        XCTAssertEqual(split.matrix.numSpeakers, 2)
        // Frame at 5.0 s -> SPEAKER_00 dominant; frame at 15.0 s -> SPEAKER_01 dominant!
        let p5 = split.matrix.meanProbabilities(start: 4.5, end: 5.5)
        let p15 = split.matrix.meanProbabilities(start: 14.5, end: 15.5)
        XCTAssertGreaterThan(p5[0], p5[1])
        XCTAssertGreaterThan(p15[1], p15[0])
        // Mixed embedding replaced with clean per-speaker embeddings.
        XCTAssertEqual(split.embeddings["SPEAKER_00"]?[0] ?? 0, 1.0, accuracy: 1e-4)
        XCTAssertEqual(split.embeddings["SPEAKER_01"]?[1] ?? 0, 1.0, accuracy: 1e-4)

        // Same voice (cosine = 0.96 >= 0.65) -> MUST reject over-split!
        let noSplit = MeetingDiarizerRunner.spliceSubTurnSplit(
            into: baseMatrix,
            embMap: ["SPEAKER_00": [1, 0, 0, 0]],
            candidate: cands[0],
            subOriginSeconds: 0.0,
            subMatrix: subMatrix,
            subEmbeddings: ["SPEAKER_00": [1, 0, 0, 0], "SPEAKER_01": [0.96, 0.28, 0, 0]])
        XCTAssertFalse(noSplit.didSplit)
        XCTAssertEqual(noSplit.matrix.numSpeakers, 1)
    }

    func testSpliceSubTurnSplitRoutesSubSpeakerIntoExistingGlobalColumn() {
        // SPEAKER_00 talked 0..20 s (secretly containing SPEAKER_01 from 10..15 s), while
        // SPEAKER_01 also had a clean turn at 22..28 s. Splicing should reuse SPEAKER_01's
        // existing column instead of minting a duplicate SPEAKER_02!
        let baseSegs: [(speakerId: String, start: Double, end: Double)] = [
            ("SPEAKER_00", 0.0, 20.0),
            ("SPEAKER_01", 22.0, 28.0),
        ]
        let baseMatrix = SpeakerProbabilityMatrix.fromSegments(baseSegs, frameDurationSeconds: 0.1)
        let cands = MeetingDiarizerRunner.detectLongTurnCandidates(matrix: baseMatrix)
        XCTAssertEqual(cands.count, 1)

        let subSegs: [(speakerId: String, start: Double, end: Double)] = [
            ("SUB_A", 0.0, 9.8),
            ("SUB_B", 10.0, 15.0),
            ("SUB_A", 15.2, 20.0),
        ]
        let subMatrix = SpeakerProbabilityMatrix.fromSegments(subSegs, frameDurationSeconds: 0.1)
        let e0: [Float] = [1, 0, 0, 0]
        let e1: [Float] = [0, 1, 0, 0]

        let res = MeetingDiarizerRunner.spliceSubTurnSplit(
            into: baseMatrix,
            embMap: ["SPEAKER_00": e0, "SPEAKER_01": e1],
            candidate: cands[0],
            subOriginSeconds: 0.0,
            subMatrix: subMatrix,
            subEmbeddings: ["SUB_A": e0, "SUB_B": e1])

        XCTAssertTrue(res.didSplit)
        XCTAssertEqual(res.matrix.numSpeakers, 2, "must reuse existing SPEAKER_01 column")
        let p12 = res.matrix.meanProbabilities(start: 11.5, end: 13.5)
        XCTAssertGreaterThan(p12[1], 0.8)
        XCTAssertLessThan(p12[0], 0.1)
    }
}
