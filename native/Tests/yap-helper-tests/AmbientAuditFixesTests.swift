import Foundation
import XCTest

@testable import yap_helper

/// Regression tests for the Dec 9–10 Ambient audit: cross-slice over-splitting, Voice ID
/// duplicates, re-diarization rename scrambling, voiceprint pollution, mood rescans, and
/// name-call / open-loop false positives. Every test is hermetic (temp directories only).
final class AmbientAuditFixesTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-audit-fixes-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    // MARK: Helpers

    /// Unit vector in `dim` dimensions from leading components.
    private func vec(_ parts: [Float], dim: Int = 8) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        for (i, x) in parts.enumerated() { v[i] = x }
        return SpeakerVoiceprintStore.normalize(v)
    }

    /// A unit vector at exactly `cosine` to `e0` (in the e0/e1 plane).
    private func atCosine(_ cosine: Float, dim: Int = 8, axis: Int = 1) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[0] = cosine
        v[axis] = (1 - cosine * cosine).squareRoot()
        return v
    }

    private func seg(_ speaker: String, _ start: Double, _ end: Double, _ text: String = "some words spoken here") -> MeetingSegment {
        MeetingSegment(speakerId: speaker, speakerLabel: speaker, start: start, end: end, text: text, channel: .mic)
    }

    private func speaker(_ id: String, _ emb: [Float]?, seconds: Double) -> MeetingSpeaker {
        var s = MeetingSpeaker(id: id, displayName: id)
        s.embedding = emb
        s.totalSpeakingSeconds = seconds
        return s
    }

    private func doc(_ speakers: [MeetingSpeaker], _ segments: [MeetingSegment]) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: "slice", title: "Slice", createdAt: "", captureMode: .singleMic, speakers: speakers, segments: segments)
    }

    // MARK: - Fix 1: cross-slice over-splitting

    func testLightConsolidateLiftsSizeCapForSameSliceHighCosineNonOverlappingPair() {
        // SPEAKER_02 ~ SPEAKER_05 at 0.815, 52 s / 65 s, taking turns (never simultaneous).
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        let a = vec([1])
        let b = atCosine(0.815)
        st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 130, overlapPrefixSeconds: 0, doc: doc(
            [speaker("A", a, seconds: 52), speaker("B", b, seconds: 65)],
            [seg("A", 0, 52), seg("B", 53, 118)]))
        XCTAssertEqual(st.canonical.count, 2, "one slice, two local clusters → two canonical speakers")
        XCTAssertEqual(st.lightConsolidate(), 1, "0.815 >= 0.75 lifts the 15 s cap for a non-overlapping pair")
        XCTAssertEqual(st.canonical.count, 1)
        XCTAssertEqual(Set(st.committedSegments.map(\.speakerId)).count, 1)
    }

    func testLightConsolidateLiftsSizeCapAcrossDisjointSlicesAt0745() {
        // SPEAKER_01 ~ SPEAKER_03: drifted apart at first, 0.745+ after more speech, 200 s / 100 s.
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        let e1 = vec([1, 0, 0])
        let f = vec([0.5, 0.866, 0])
        let g = vec([0.8, 0.6, 0])
        st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 210, overlapPrefixSeconds: 0,
                       doc: doc([speaker("A", e1, seconds: 200)], [seg("A", 0, 200)]))
        let m1 = st.ingestSlice(sliceIndex: 1, sliceStartSeconds: 300, sliceEndSeconds: 330, overlapPrefixSeconds: 0,
                                doc: doc([speaker("B", f, seconds: 20)], [seg("B", 0, 20)]))
        XCTAssertEqual(m1["B"], "SPEAKER_01", "0.50 is below the 0.56 Tier 2 bar → new speaker")
        let m2 = st.ingestSlice(sliceIndex: 2, sliceStartSeconds: 400, sliceEndSeconds: 490, overlapPrefixSeconds: 0,
                                doc: doc([speaker("Y", g, seconds: 80)], [seg("Y", 0, 80)]))
        XCTAssertEqual(m2["Y"], "SPEAKER_01", "closest canonical wins")
        XCTAssertEqual(st.canonical.count, 2)
        let cos = SpeakerVoiceprintStore.cosine(st.canonical["SPEAKER_00"]!.centroid!, st.canonical["SPEAKER_01"]!.centroid!)
        XCTAssertGreaterThanOrEqual(cos, 0.72)
        XCTAssertLessThan(cos, 0.75)
        XCTAssertEqual(st.lightConsolidate(), 1, "disjoint >= 0.72 merges even when both have > 15 s")
        XCTAssertEqual(st.canonical.keys.sorted(), ["SPEAKER_00"])
    }

    func testConsolidationNeverMergesSpeakersTalkingOverEachOther() {
        // Two people with similar voices (0.815) who genuinely talk at the same time stay apart.
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 60, overlapPrefixSeconds: 0, doc: doc(
            [speaker("A", vec([1]), seconds: 50), speaker("B", atCosine(0.815), seconds: 50)],
            [seg("A", 0, 50), seg("B", 5, 55)]))
        XCTAssertEqual(st.lightConsolidate(), 0)
        XCTAssertEqual(st.retroactiveConsolidate(), 0)
        XCTAssertEqual(st.canonical.count, 2, "heavy simultaneous speech protects multi-speaker separation")
    }

    func testConsolidationKeepsDistinctMultiSpeakerMeetingApart() {
        // A short 3-person meeting (v0.1.41 collapse regression guard): distinct voices never fold.
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        let a = vec([1, 0, 0]), b = vec([0.3, 0.95, 0]), c = vec([0.3, 0.1, 0.95])
        st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 90, overlapPrefixSeconds: 0, doc: doc(
            [speaker("A", a, seconds: 30), speaker("B", b, seconds: 25), speaker("C", c, seconds: 20)],
            [seg("A", 0, 30), seg("B", 31, 56), seg("C", 57, 77)]))
        XCTAssertEqual(st.lightConsolidate(), 0)
        XCTAssertEqual(st.retroactiveConsolidate(), 0)
        XCTAssertEqual(st.canonical.count, 3)
    }

    func testTier2ShortClipThresholds() {
        let base: Float = 0.56
        XCTAssertEqual(CrossSliceSpeakerStitcher.tier2RequiredScore(localSeconds: 10, margin: 0.01, embedMergeThreshold: base), base)
        XCTAssertEqual(CrossSliceSpeakerStitcher.tier2RequiredScore(localSeconds: 2, margin: nil, embedMergeThreshold: base), base,
                       "a short clip with a single candidate is not penalized")
        XCTAssertEqual(CrossSliceSpeakerStitcher.tier2RequiredScore(localSeconds: 2, margin: 0.10, embedMergeThreshold: base), base,
                       "clear best match (margin >= 0.08) uses the normal bar")
        XCTAssertEqual(CrossSliceSpeakerStitcher.tier2RequiredScore(localSeconds: 2, margin: 0.03, embedMergeThreshold: base), 0.62,
                       "ambiguous short clip needs the stronger bar")
    }

    func testEmbeddinglessMicroFragmentAttachesToAdjacentSpeaker() {
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 12, overlapPrefixSeconds: 0,
                       doc: doc([speaker("A", vec([1]), seconds: 10)], [seg("A", 0, 10)]))
        // 0.8 s fragment with no embedding, 0.7 s after A's turn.
        let map = st.ingestSlice(sliceIndex: 1, sliceStartSeconds: 10.5, sliceEndSeconds: 12, overlapPrefixSeconds: 0,
                                 doc: doc([speaker("Z", nil, seconds: 0.8)], [seg("Z", 0.2, 1.0, "yeah okay")]))
        XCTAssertEqual(map["Z"], "SPEAKER_00", "orphan micro-fragment joins its single obvious neighbor")
        XCTAssertEqual(st.canonical.count, 1, "no zero-embedding SPEAKER_XX is stranded")
    }

    func testEmbeddinglessFragmentWithoutObviousNeighborStillMints() {
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 12, overlapPrefixSeconds: 0,
                       doc: doc([speaker("A", vec([1]), seconds: 10)], [seg("A", 0, 10)]))
        let far = st.ingestSlice(sliceIndex: 1, sliceStartSeconds: 40, sliceEndSeconds: 42, overlapPrefixSeconds: 0,
                                 doc: doc([speaker("Z", nil, seconds: 0.8)], [seg("Z", 0.2, 1.0, "yeah okay")]))
        XCTAssertEqual(far["Z"], "SPEAKER_01", "nothing within 2.5 s → keep it separate")

        // Equidistant between two different speakers → ambiguous, no attach.
        XCTAssertNil(CrossSliceSpeakerStitcher.nearestFragmentNeighbor(
            fragment: [(10, 11)], neighbors: [(5, 9.5, "SPEAKER_00"), (11.5, 14, "SPEAKER_01")]))
        XCTAssertEqual(CrossSliceSpeakerStitcher.nearestFragmentNeighbor(
            fragment: [(10, 11)], neighbors: [(5, 9.9, "SPEAKER_00"), (13.2, 14, "SPEAKER_01")]), "SPEAKER_00",
            "clearly nearer neighbor (>= 1 s closer) wins")
        // A fragment with an embedding is matched by voice, never by proximity.
        let st2 = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        st2.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 12, overlapPrefixSeconds: 0,
                        doc: doc([speaker("A", vec([1]), seconds: 10)], [seg("A", 0, 10)]))
        let voiced = st2.ingestSlice(sliceIndex: 1, sliceStartSeconds: 10.5, sliceEndSeconds: 12, overlapPrefixSeconds: 0,
                                     doc: doc([speaker("Z", vec([0, 1]), seconds: 0.8)], [seg("Z", 0.2, 1.0)]))
        XCTAssertEqual(voiced["Z"], "SPEAKER_01")
    }

    func testAmbientAuxEmbeddingsGate() {
        XCTAssertTrue(AmbientRecordingController.shouldComputeAuxEmbeddings(
            embedderChoice: .auto, campPlusCached: true, dictating: false))
        XCTAssertFalse(AmbientRecordingController.shouldComputeAuxEmbeddings(
            embedderChoice: .wespeaker, campPlusCached: true, dictating: false))
        XCTAssertFalse(AmbientRecordingController.shouldComputeAuxEmbeddings(
            embedderChoice: .campplus, campPlusCached: false, dictating: false))
        XCTAssertFalse(AmbientRecordingController.shouldComputeAuxEmbeddings(
            embedderChoice: .campplus, campPlusCached: true, dictating: true), "ANE stays free while dictating")
    }

    // MARK: - Fix 1: Voice ID duplicate names

    func testMatchDetailedNeverMintsSecondConfirmedClaimedName() {
        let raj = SpeakerVoiceprintStore.Entry(
            name: "Raj", samples: [.init(label: "a", embedding: vec([1])), .init(label: "b", embedding: vec([1, 0.05]))])
        let m = SpeakerVoiceprintStore.matchDetailed(
            embeddings: ["SPEAKER_04": vec([1, 0.1])], against: [raj],
            allowDuplicateUnsureSuggestions: true, claimedNames: ["raj"])
        XCTAssertNil(m.confident["SPEAKER_04"], "a name already confirmed elsewhere is never confirmed twice")
        XCTAssertEqual(m.claimedDuplicates["SPEAKER_04"], "Raj")
        XCTAssertEqual(m.unsure["SPEAKER_04"]?.assumedName, "Raj", "kept as a ? guess until resolved")
        let free = SpeakerVoiceprintStore.matchDetailed(embeddings: ["SPEAKER_04": vec([1, 0.1])], against: [raj])
        XCTAssertEqual(free.confident["SPEAKER_04"], "Raj")
    }

    func testDuplicateVoiceIdMergeDecisions() {
        let raj = vec([1])
        let segs = [seg("SPEAKER_00", 0, 30), seg("SPEAKER_03", 40, 60), seg("SPEAKER_05", 5, 28)]
        let secs = ["SPEAKER_00": 30.0, "SPEAKER_03": 20.0, "SPEAKER_05": 23.0]
        // Low temporal overlap → merge even with a so-so cosine.
        let low = AmbientRecordingController.duplicateVoiceIdMerges(
            claimedDuplicates: ["SPEAKER_03": "Raj"], confirmedHolders: ["SPEAKER_00": "Raj"],
            embeddings: ["SPEAKER_00": raj, "SPEAKER_03": atCosine(0.3)], segments: segs, speakingSeconds: secs)
        XCTAssertEqual(low.map(\.drop), ["SPEAKER_03"])
        XCTAssertEqual(low.map(\.keep), ["SPEAKER_00"])
        // Heavy simultaneous speech + different voices → two people, never merged.
        let heavy = AmbientRecordingController.duplicateVoiceIdMerges(
            claimedDuplicates: ["SPEAKER_05": "Raj"], confirmedHolders: ["SPEAKER_00": "Raj"],
            embeddings: ["SPEAKER_00": raj, "SPEAKER_05": atCosine(0.3)], segments: segs, speakingSeconds: secs)
        XCTAssertTrue(heavy.isEmpty)
        // Moderate overlap (~35 %) but the same voice (>= 0.52) → merge.
        let moderate = [seg("SPEAKER_00", 0, 30), seg("SPEAKER_05", 22, 42)]
        let same = AmbientRecordingController.duplicateVoiceIdMerges(
            claimedDuplicates: ["SPEAKER_05": "raj"], confirmedHolders: ["SPEAKER_00": "Raj"],
            embeddings: ["SPEAKER_00": raj, "SPEAKER_05": atCosine(0.6)], segments: moderate,
            speakingSeconds: ["SPEAKER_00": 30, "SPEAKER_05": 20])
        XCTAssertEqual(same.map(\.drop), ["SPEAKER_05"])
        // Heavy overlap even with a similar voice → keep apart (multi-speaker protection).
        let sameHeavy = AmbientRecordingController.duplicateVoiceIdMerges(
            claimedDuplicates: ["SPEAKER_05": "Raj"], confirmedHolders: ["SPEAKER_00": "Raj"],
            embeddings: ["SPEAKER_00": raj, "SPEAKER_05": atCosine(0.6)], segments: segs, speakingSeconds: secs)
        XCTAssertTrue(sameHeavy.isEmpty)
    }

    func testAmbientEpisodeFoldsDuplicateVoiceIdMatchIntoConfirmedSpeaker() throws {
        // Raj is enrolled. Slice 0's Raj and slice 1's Raj sound too different to stitch (0.28),
        // but both match Raj's voiceprint at 0.80. Before: two separate confirmed "Raj" IDs.
        let r = vec([1, 0, 0])
        SpeakerVoiceprintStore.save([
            SpeakerVoiceprintStore.Entry(name: "Raj", samples: [
                .init(label: "1", embedding: r), .init(label: "2", embedding: vec([1, 0.02, 0])),
                .init(label: "3", embedding: vec([1, -0.02, 0])),
            ]),
        ], root: tmpRoot)
        let first = vec([0.8, 0.6, 0])
        let second = vec([0.8, -0.6, 0])
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        controller.sliceTranscriberOverride = { _, slice in
            let emb = slice.index == 0 ? first : second
            return self.doc([self.speaker("S0", emb, seconds: 3)],
                            [self.seg("S0", 0.5, 3.5, slice.index == 0 ? "let me check the build" : "okay pushing it now")])
        }
        controller.applyConfig(ambientConfig())
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        controller.ingestSealedSliceForTesting(makeSlice(index: 1, startSec: 30, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())

        let dir = try XCTUnwrap(sessionDirs().first)
        let saved = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(saved.speakers.count, 1, "the duplicate Raj folded into the confirmed one")
        XCTAssertEqual(saved.speakerRenames.values.filter { $0 == "Raj" }.count, 1)
        XCTAssertEqual(Set(saved.segments.map(\.speakerLabel)), ["Raj"])
        XCTAssertEqual(saved.segments.count, 2)
        controller.closeEpisodeForTesting()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
    }

    func testAmbientPassesAuxEmbeddingsIntoStitcher() throws {
        // WeSpeaker alone (0.50) would split the speaker; the CAM++ second opinion rescues it.
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        let a = vec([1, 0])
        let b = atCosine(0.50)
        let camp = vec([0, 0, 1, 0.1], dim: 192)
        var auxCalls = 0
        let lock = NSLock()
        controller.auxEmbeddingsOverride = { _, sliceDoc in
            lock.lock(); auxCalls += 1; lock.unlock()
            return Dictionary(uniqueKeysWithValues: sliceDoc.speakers.map { ($0.id, camp) })
        }
        controller.sliceTranscriberOverride = { _, slice in
            self.doc([self.speaker("S0", slice.index == 0 ? a : b, seconds: 10)],
                     [self.seg("S0", 0.2, 3.8, "the same person talking again")])
        }
        controller.applyConfig(ambientConfig())
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        controller.ingestSealedSliceForTesting(makeSlice(index: 1, startSec: 30, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        lock.lock(); XCTAssertEqual(auxCalls, 2); lock.unlock()
        let saved = try XCTUnwrap(MeetingStore.loadTranscript(in: try XCTUnwrap(sessionDirs().first)))
        XCTAssertEqual(saved.speakers.count, 1, "CAM++ rescue keeps one speaker across slices")
        controller.closeEpisodeForTesting()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
    }

    // MARK: - Fix 2: re-diarization rename remapping

    private func priorDoc() -> MeetingTranscriptDocument {
        var d = MeetingTranscriptDocument(
            id: "f9787240", title: "Standup", createdAt: "", status: .completed, captureMode: .singleMic,
            speakers: [
                speaker("SPEAKER_00", vec([1, 0, 0, 0]), seconds: 20),
                speaker("SPEAKER_01", vec([0, 1, 0, 0]), seconds: 10),
                speaker("SPEAKER_02", vec([0, 0, 1, 0]), seconds: 10),
            ],
            segments: [
                seg("SPEAKER_00", 0, 10), seg("SPEAKER_01", 10, 20),
                seg("SPEAKER_00", 20, 30), seg("SPEAKER_02", 30, 40),
            ])
        d.speakerRenames = ["SPEAKER_00": "Raj", "SPEAKER_01": "Hitesh", "SPEAKER_02": "Pooja"]
        return d
    }

    func testRemapPriorRenamesFollowsTemporalOverlapNotRawIds() {
        // The new diarizer permuted IDs: new 00 = Pooja's turn, new 01 = Raj, new 02 = Hitesh.
        let newSegs = [
            seg("SPEAKER_01", 0.2, 9.8), seg("SPEAKER_02", 10.1, 19.9),
            seg("SPEAKER_01", 20.0, 30.0), seg("SPEAKER_00", 30.3, 40),
        ]
        let newSpeakers = [speaker("SPEAKER_00", nil, seconds: 10), speaker("SPEAKER_01", nil, seconds: 20),
                           speaker("SPEAKER_02", nil, seconds: 10)]
        let remapped = MeetingFinalizer.remapPriorSpeakerRenames(
            priorDoc: priorDoc(), priorEmbeddings: [:], newSpeakers: newSpeakers, newSegments: newSegs, newEmbeddings: [:])
        XCTAssertEqual(remapped, ["SPEAKER_01": "Raj", "SPEAKER_02": "Hitesh", "SPEAKER_00": "Pooja"])
    }

    func testRemapPriorRenamesByVoiceWhenTimingShifted() {
        // Re-transcription with a different clock offset: no time overlap, but voices agree.
        let newSegs = [seg("SPEAKER_00", 100, 110), seg("SPEAKER_01", 110, 130), seg("SPEAKER_02", 130, 140)]
        let newEmb = [
            "SPEAKER_00": vec([0.1, 0.05, 1, 0]),   // Pooja
            "SPEAKER_01": vec([1, 0.1, 0, 0.1]),    // Raj
            "SPEAKER_02": vec([0.05, 1, 0.1, 0]),   // Hitesh
        ]
        let remapped = MeetingFinalizer.remapPriorSpeakerRenames(
            priorDoc: priorDoc(), priorEmbeddings: [:],
            newSpeakers: newEmb.keys.sorted().map { speaker($0, newEmb[$0], seconds: 10) },
            newSegments: newSegs, newEmbeddings: newEmb)
        XCTAssertEqual(remapped, ["SPEAKER_01": "Raj", "SPEAKER_02": "Hitesh", "SPEAKER_00": "Pooja"])
    }

    func testRemapDropsUnprovenAndGuessedRenames() {
        var prior = priorDoc()
        prior.speakerSuggestions = ["SPEAKER_02": SpeakerMatchSuggestion(assumedName: "Pooja", confidencePercent: 70)]
        // New speakers: one lines up with Raj's turns, one is a weak, ambiguous re-cluster.
        let newSegs = [seg("SPEAKER_00", 0, 10), seg("SPEAKER_00", 20, 30), seg("SPEAKER_01", 12, 14), seg("SPEAKER_02", 30, 40)]
        let newEmb = ["SPEAKER_01": vec([0.5, 0.5, 0.5, 0.5])]
        let remapped = MeetingFinalizer.remapPriorSpeakerRenames(
            priorDoc: prior, priorEmbeddings: [:],
            newSpeakers: [speaker("SPEAKER_00", nil, seconds: 20), speaker("SPEAKER_01", newEmb["SPEAKER_01"], seconds: 2),
                          speaker("SPEAKER_02", nil, seconds: 10)],
            newSegments: newSegs, newEmbeddings: newEmb)
        XCTAssertEqual(remapped["SPEAKER_00"], "Raj")
        XCTAssertNil(remapped["SPEAKER_01"], "IoU 0.2 and cosine 0.5 prove nothing → fresh Voice ID decides")
        XCTAssertNil(remapped["SPEAKER_02"], "a prior ? guess is not carried over as a name")
        XCTAssertFalse(remapped.values.contains("Hitesh"))
    }

    func testRemapKeepsYouChannelAndIsOneToOne() {
        var prior = priorDoc()
        prior.speakers.append(MeetingSpeaker(id: "YOU", displayName: "You", isYou: true))
        prior.segments.append(seg("YOU", 40, 45))
        prior.speakerRenames["YOU"] = "Raj S"
        // Both new clusters overlap Raj's old turns; only the stronger one takes the name.
        let newSegs = [seg("SPEAKER_00", 0, 10), seg("SPEAKER_00", 20, 30), seg("SPEAKER_01", 0, 4), seg("YOU", 40, 45)]
        let ids = MeetingFinalizer.remapPriorSpeakerIds(
            priorDoc: prior, priorEmbeddings: [:],
            newSpeakers: [speaker("SPEAKER_00", nil, seconds: 20), speaker("SPEAKER_01", nil, seconds: 4)],
            newSegments: newSegs, newEmbeddings: [:])
        XCTAssertEqual(ids["YOU"], "YOU")
        XCTAssertEqual(ids["SPEAKER_00"], "SPEAKER_00")
        XCTAssertEqual(Set(ids.values).count, ids.count, "one-to-one")
    }

    // MARK: - Fix 3: voiceprint hygiene

    func testEnrollRejectsOutlierSampleForEstablishedProfile() {
        let r = vec([1, 0, 0])
        SpeakerVoiceprintStore.save([
            SpeakerVoiceprintStore.Entry(name: "Raj", samples: [
                .init(label: "1", embedding: r), .init(label: "2", embedding: vec([1, 0.1, 0])),
            ]),
        ], root: tmpRoot)
        // 0.40 to Raj's centroid (< 0.55): someone else's voice, rejected.
        var entries = SpeakerVoiceprintStore.enroll(name: "Raj", embedding: atCosine(0.40), meetingId: "m", speakerId: "S1", root: tmpRoot)
        XCTAssertEqual(entries.first { $0.name == "Raj" }?.samples.count, 2)
        // A healthy new sample (0.9) is accepted.
        entries = SpeakerVoiceprintStore.enroll(name: "Raj", embedding: atCosine(0.9), meetingId: "m", speakerId: "S2", root: tmpRoot)
        XCTAssertEqual(entries.first { $0.name == "Raj" }?.samples.count, 3)
    }

    func testEnrollRejectsSampleCloserToAnotherProfile() {
        SpeakerVoiceprintStore.save([
            SpeakerVoiceprintStore.Entry(name: "Raj", samples: [
                .init(label: "1", embedding: vec([1, 0, 0])), .init(label: "2", embedding: vec([1, 0.1, 0])),
            ]),
            SpeakerVoiceprintStore.Entry(name: "Bishal", samples: [.init(label: "1", embedding: vec([0.6, 0.8, 0]))]),
        ], root: tmpRoot)
        // 0.66 to Raj (passes the floor) but 0.93 to Bishal → Bishal's voice; never pollutes Raj.
        let sample = vec([0.66, 0.75, 0])
        let entries = SpeakerVoiceprintStore.enroll(name: "Raj", embedding: sample, meetingId: "m", speakerId: "S3", root: tmpRoot)
        XCTAssertEqual(entries.first { $0.name == "Raj" }?.samples.count, 2)
        let added = SpeakerVoiceprintStore.enrollTurnSamples(
            name: "Raj", embeddings: [sample, vec([1, -0.35, 0.3])], meetingId: "m2", speakerId: "S0", root: tmpRoot)
        XCTAssertEqual(added, 1, "turn samples get the same guard, clip by clip")
    }

    func testPruneOutlierSamplesDropsPoisonedClipAndKeepsHealthyOnes() throws {
        // Raj with 8 healthy clips plus s[8] at ~0.25 to the rest, as found on disk.
        var samples: [SpeakerVoiceprintStore.VoiceSample] = (0..<8).map { i in
            .init(label: "ok\(i)", embedding: vec([1, Float(i % 3) * 0.08, Float(i % 2) * 0.08, 0]))
        }
        samples.append(.init(id: "poison", label: "bad", embedding: atCosine(0.25, axis: 3)))
        let raj = SpeakerVoiceprintStore.Entry(name: "Raj", samples: samples)
        let tiny = SpeakerVoiceprintStore.Entry(name: "Pooja", samples: [
            .init(label: "1", embedding: vec([0, 0, 1])), .init(label: "2", embedding: vec([1, 0, 0])),
        ])
        let pruned = SpeakerVoiceprintStore.pruneOutlierSamples([raj, tiny])
        XCTAssertEqual(pruned.pruned, 1)
        let fixed = try XCTUnwrap(pruned.entries.first { $0.name == "Raj" })
        XCTAssertEqual(fixed.samples.count, 8)
        XCTAssertFalse(fixed.samples.contains { $0.id == "poison" })
        XCTAssertGreaterThan(SpeakerVoiceprintStore.cosine(fixed.centroid, vec([1])), 0.98, "centroid recomputed cleanly")
        XCTAssertEqual(pruned.entries.first { $0.name == "Pooja" }?.samples.count, 2, "never below 2 samples")

        // Load-time sanitization of a file written before the guard existed.
        let encoder = JSONEncoder()
        try encoder.encode([raj]).write(to: SpeakerVoiceprintStore.fileURL(root: tmpRoot))
        let loaded = SpeakerVoiceprintStore.load(root: tmpRoot)
        XCTAssertEqual(loaded.first?.samples.count, 8)
        XCTAssertEqual(loaded.first?.sampleCount, 8)
    }

    func testSingleStraySampleCannotHijackRecognition() {
        // Bishal's profile holds one stray clip identical to Raj's voice; his centroid is far away.
        let rajVoice = vec([1, 0, 0, 0])
        let bishal = SpeakerVoiceprintStore.Entry(name: "Bishal", samples: [
            .init(label: "1", embedding: vec([0, 1, 0, 0])), .init(label: "2", embedding: vec([0, 1, 0.1, 0])),
            .init(label: "3", embedding: vec([0, 1, 0, 0.1])), .init(label: "stray", embedding: rajVoice),
        ])
        let score = SpeakerVoiceprintStore.profileScore(rajVoice, bishal)
        XCTAssertLessThan(score, 0.5, "old max-over-samples scored 1.0 here")
        let ranked = SpeakerVoiceprintStore.rankedScores(for: rajVoice, against: [bishal])
        XCTAssertEqual(ranked.first?.score ?? 1, score)
        let match = SpeakerVoiceprintStore.matchDetailed(embeddings: ["S0": rajVoice], against: [bishal])
        XCTAssertNil(match.confident["S0"])

        // A healthy multi-sample profile still benefits from its two best clips.
        let raj = SpeakerVoiceprintStore.Entry(name: "Raj", samples: [
            .init(label: "near", embedding: vec([1, 0.2, 0, 0])), .init(label: "near2", embedding: vec([1, 0.25, 0, 0])),
            .init(label: "other-room", embedding: vec([0.5, 0, 0.8, 0])),
        ])
        let probe = vec([1, 0.22, 0, 0])
        let top2 = SpeakerVoiceprintStore.profileScore(probe, raj)
        XCTAssertGreaterThan(top2, SpeakerVoiceprintStore.cosine(probe, raj.centroid))
        XCTAssertLessThanOrEqual(top2, 1.0)
    }

    func testNameCasingHygiene() {
        XCTAssertEqual(SpeakerVoiceprintStore.normalizedNameCasing("hitesh"), "Hitesh")
        XCTAssertEqual(SpeakerVoiceprintStore.normalizedNameCasing("Hitesh"), "Hitesh")
        XCTAssertEqual(SpeakerVoiceprintStore.normalizedNameCasing("McKenzie"), "McKenzie")
        XCTAssertEqual(SpeakerVoiceprintStore.normalizedNameCasing("DJ"), "DJ")
        XCTAssertEqual(SpeakerVoiceprintStore.normalizedNameCasing("iPhone"), "iPhone")
        XCTAssertEqual(SpeakerVoiceprintStore.normalizedNameCasing("de vries"), "de vries", "multi-word left as typed")
        XCTAssertEqual(SpeakerVoiceprintStore.preferredDisplayName(existing: "Hitesh", incoming: "hitesh"), "Hitesh")
        XCTAssertEqual(SpeakerVoiceprintStore.preferredDisplayName(existing: "hitesh", incoming: "Hitesh"), "Hitesh")
        XCTAssertEqual(SpeakerVoiceprintStore.preferredDisplayName(existing: "Mckenzie", incoming: "McKenzie"), "McKenzie")

        SpeakerVoiceprintStore.enroll(name: "Hitesh", embedding: vec([1]), meetingId: "a", speakerId: "S0", root: tmpRoot)
        var entries = SpeakerVoiceprintStore.enroll(name: "hitesh", embedding: vec([1, 0.1]), meetingId: "b", speakerId: "S0", root: tmpRoot)
        XCTAssertEqual(entries.map(\.name), ["Hitesh"], "lowercase variant never overwrites the capitalized name")
        entries = SpeakerVoiceprintStore.enroll(name: "pooja", embedding: vec([0, 1]), meetingId: "c", speakerId: "S1", root: tmpRoot)
        XCTAssertTrue(entries.contains { $0.name == "Pooja" }, "new all-lowercase single-word names are capitalized")
        entries = SpeakerVoiceprintStore.updateProfile(
            oldName: "Pooja", newName: "pooja", role: nil, notes: nil, propagateToMeetings: false, root: tmpRoot)
        XCTAssertTrue(entries.contains { $0.name == "Pooja" })
    }

    // MARK: - Fix 4: mood scans

    func testMoodScanStampHelpers() {
        var tagged = doc([], [seg("S0", 0, 2)])
        XCTAssertFalse(AmbientRecordingController.sliceWasMoodTagged(tagged, emotionTagging: true))
        tagged.segments[0].emotion = "happy"
        XCTAssertTrue(AmbientRecordingController.sliceWasMoodTagged(tagged, emotionTagging: true))
        XCTAssertFalse(AmbientRecordingController.sliceWasMoodTagged(tagged, emotionTagging: false))
        var stamped = doc([], [seg("S0", 0, 2)])
        stamped.moodScanVersion = MeetingTranscriptDocument.currentMoodScanVersion
        XCTAssertTrue(AmbientRecordingController.sliceWasMoodTagged(stamped, emotionTagging: false))
        XCTAssertEqual(AmbientRecordingController.mergedMoodScanVersion(prior: 1, snapshot: nil), 1, "never lost on rewrite")
        XCTAssertEqual(AmbientRecordingController.mergedMoodScanVersion(prior: nil, snapshot: 1), 1)
        XCTAssertEqual(AmbientRecordingController.mergedMoodScanVersion(prior: 2, snapshot: 1), 2)
        XCTAssertNil(AmbientRecordingController.mergedMoodScanVersion(prior: nil, snapshot: nil))
    }

    func testAmbientEpisodeStampsAndPreservesMoodScanVersion() throws {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: storage())
        controller.sliceTranscriberOverride = { _, slice in
            var s = self.seg("S0", 0.5, 3.5, "this is going really well")
            if slice.index == 0 {
                s.emotion = "happy"
                s.emotionScore = 0.8
            }
            var d = self.doc([self.speaker("S0", nil, seconds: 3)], [s])
            if slice.index == 0 { d.moodScanVersion = MeetingTranscriptDocument.currentMoodScanVersion }
            return d
        }
        var cfg = ambientConfig()
        cfg.meetingEmotionHeatmap = true
        controller.applyConfig(cfg)
        waitUntil(10, "enabled") { controller.snapshot.isEnabled }
        controller.ingestSealedSliceForTesting(makeSlice(index: 0, startSec: 0, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        let dir = try XCTUnwrap(sessionDirs().first)
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.moodScanVersion, MeetingTranscriptDocument.currentMoodScanVersion)
        controller.ingestSealedSliceForTesting(makeSlice(index: 1, startSec: 10, seconds: 4))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        controller.closeEpisodeForTesting()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        let final = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(final.moodScanVersion, MeetingTranscriptDocument.currentMoodScanVersion,
                       "scanUntaggedMeetingsForMood skips this episode instead of rescanning it forever")
    }

    func testMoodScanSchedulerYieldsToGPUWorkAndPrefersANEWhenIdle() {
        XCTAssertEqual(MoodScanScheduler.decide(imageGenerating: true, ambientFinalizing: false, recordingOrDictating: false), .yield)
        XCTAssertEqual(MoodScanScheduler.decide(imageGenerating: false, ambientFinalizing: true, recordingOrDictating: false), .yield)
        XCTAssertEqual(MoodScanScheduler.decide(imageGenerating: false, ambientFinalizing: false, recordingOrDictating: false), .neuralEngine)
        XCTAssertEqual(MoodScanScheduler.decide(imageGenerating: false, ambientFinalizing: false, recordingOrDictating: true), .offANE)
        XCTAssertFalse(LocalImageGenerator.isGeneratingNow)
        XCTAssertFalse(AmbientRecordingController.isFinalizingSliceNow)
    }

    // MARK: - Fix 5: cues, open loops, diagnostics

    func testNameCallRejectsThirdPersonMentionsAndKeepsVocatives() {
        let names = ["raj"]
        for text in ["She is dating Raj now", "this one is for Raj", "we were talking about Raj",
                     "I told Raj already", "she met Raj at the party", "everyone likes Raj"] {
            XCTAssertFalse(AmbientRoomAwareness.textCallsName(text, names: names), text)
        }
        for text in ["Hey Raj, can you look at this?", "Yo Raj", "Raj, can you send the deck?",
                     "that's right, Raj?", "Raj!", "I told Raj already, hey Raj come here"] {
            XCTAssertTrue(AmbientRoomAwareness.textCallsName(text, names: names), text)
        }
    }

    func testOpenLoopsRejectReportedSpeech() {
        XCTAssertNil(AmbientOpenLoopStore.extractCommitmentClause("she just like I'll send you an account"))
        XCTAssertNil(AmbientOpenLoopStore.extractCommitmentClause("he's like I will email the whole team tonight"))
        XCTAssertNil(AmbientOpenLoopStore.extractCommitmentClause("they said I'll review the contract tomorrow"))
        XCTAssertEqual(AmbientOpenLoopStore.extractCommitmentClause("I'll send you the build"), "Send you the build")
        XCTAssertNotNil(AmbientOpenLoopStore.extractCommitmentClause(
            "She said the build is broken, I'll send you the fix tonight"), "a clause break makes it your own promise")
    }

    func testSliceBacklogWarning() {
        XCTAssertNil(AmbientRecordingController.sliceBacklogWarning(
            sliceIndex: 3, waitedSeconds: 20, processingSeconds: 15, queueDepth: 0, workerRunning: true,
            workerSuspended: false, tier: .balanced, thermal: .nominal, dictating: false))
        let line = AmbientRecordingController.sliceBacklogWarning(
            sliceIndex: 7, waitedSeconds: 80, processingSeconds: 12, queueDepth: 4, workerRunning: true,
            workerSuspended: true, tier: .deferred, thermal: .serious, dictating: false)
        XCTAssertNotNil(line)
        for part in ["slice=7", "waited=80.0s", "finalize=12.0s", "queue=4", "worker=suspended",
                     "deferred-tier", "worker-suspended", "thermal-serious"] {
            XCTAssertTrue(line?.contains(part) == true, "missing \(part) in \(line ?? "nil")")
        }
        let slow = AmbientRecordingController.sliceBacklogWarning(
            sliceIndex: 1, waitedSeconds: 2, processingSeconds: 90, queueDepth: 0, workerRunning: true,
            workerSuspended: false, tier: .balanced, thermal: .nominal, dictating: false)
        XCTAssertTrue(slow?.contains("reason=slow-finalize") == true)
    }

    func testSystemTapDemandGateFiltersBriefPulses() {
        var gate = SystemTapDemandGate()
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(gate.observe(outputActive: true, now: t0), "first sighting never opens a tap")
        XCTAssertFalse(gate.observe(outputActive: false, now: t0.addingTimeInterval(2)), "a chime ended")
        XCTAssertFalse(gate.observe(outputActive: true, now: t0.addingTimeInterval(4)))
        XCTAssertFalse(gate.observe(outputActive: true, now: t0.addingTimeInterval(5)), "only 1 s sustained")
        XCTAssertTrue(gate.observe(outputActive: true, now: t0.addingTimeInterval(6)), ">= 1.5 s sustained output")
        gate.reset()
        XCTAssertNil(gate.firstActiveAt)
    }

    // MARK: Controller helpers

    private func storage() -> AmbientRecordingController.Storage {
        AmbientRecordingController.Storage(
            meetingsRoot: tmpRoot,
            cuesURL: tmpRoot.appendingPathComponent("cues.json"),
            loopsURL: tmpRoot.appendingPathComponent("loops.json"))
    }

    private func ambientConfig() -> Config {
        var c = Config()
        c.ambientEnabled = true
        c.paused = false
        c.ambientDeferOnBatteryThermal = false
        c.ambientRoomAlerts = false
        c.ambientExtractOpenLoops = false
        c.ambientAgentContext = false
        c.meetingEmotionHeatmap = false
        c.meetingStorageBudgetGB = 50
        c.meetingAudioRetentionDays = 0
        return c
    }

    private func makeSlice(index: Int, startSec: Double, seconds: Double, episodeStart: Double = 100) -> SealedAudioSlice {
        let n = Int(seconds * 16_000)
        let samples = (0..<n).map { 0.15 * sinf(2 * .pi * 220 * Float($0) / 16_000) }
        let rel = Int64((startSec * 16_000).rounded())
        return SealedAudioSlice(
            index: index, episodeIndex: 0,
            startSeconds: episodeStart + startSec, endSeconds: episodeStart + startSec + seconds,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: seconds,
            primarySamples: samples, secondaryMicSamples: nil,
            episodeStartSeconds: episodeStart, startSample: rel, endSample: rel + Int64(samples.count),
            overlapPrefixSamples: 0)
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ what: String, _ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func sessionDirs() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: tmpRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }
}
