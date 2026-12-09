import FluidAudio
import XCTest

@testable import yap_helper

/// SenseVoice mood tags, the Mood ribbon model, CAM++ dimension guards and stitching fusion,
/// LocalVQE/emotion/embedder config plumbing, and transcript backward compatibility.
final class MeetingEnhancementTests: XCTestCase {

    // MARK: - Emotion parsing & mapping

    func testSenseVoiceTagsFoldIntoFiveMoods() {
        XCTAssertEqual(MeetingEmotion(senseVoiceTag: "HAPPY"), .happy)
        XCTAssertEqual(MeetingEmotion(senseVoiceTag: "surprised"), .surprised)
        XCTAssertEqual(MeetingEmotion(senseVoiceTag: "ANGRY"), .angry)
        XCTAssertEqual(MeetingEmotion(senseVoiceTag: "DISGUSTED"), .angry)
        XCTAssertEqual(MeetingEmotion(senseVoiceTag: "SAD"), .sad)
        XCTAssertEqual(MeetingEmotion(senseVoiceTag: "FEARFUL"), .sad)
        XCTAssertEqual(MeetingEmotion(senseVoiceTag: "NEUTRAL"), .neutral)
        XCTAssertNil(MeetingEmotion(senseVoiceTag: "OTHER"))
        XCTAssertNil(MeetingEmotion(senseVoiceTag: "EMO_UNKNOWN"))
        XCTAssertNil(MeetingEmotion(senseVoiceTag: "Speech"))
        XCTAssertEqual(Set(MeetingEmotion.allCases.map(\.rawValue)), ["happy", "angry", "sad", "surprised", "neutral"])
    }

    private func scores(_ pairs: [(String, Float)]) -> [SenseVoiceTagScore] {
        pairs.map { SenseVoiceTagScore(tag: $0.0, probability: $0.1) }
    }

    func testConfidentExpressiveMoodWins() {
        let tag = MeetingEmotionTagger.tag(from: scores([("HAPPY", 0.82), ("NEUTRAL", 0.12), ("SAD", 0.06)]))
        XCTAssertEqual(tag?.emotion, .happy)
        XCTAssertEqual(tag?.score ?? 0, 0.82, accuracy: 0.001)
    }

    func testWeakExpressiveMoodReadsCalm() {
        let tag = MeetingEmotionTagger.tag(from: scores([("NEUTRAL", 0.6), ("ANGRY", 0.3), ("HAPPY", 0.1)]))
        XCTAssertEqual(tag?.emotion, .neutral)
        XCTAssertEqual(tag?.score ?? 0, 0.6, accuracy: 0.001)
    }

    func testRelatedTagsPoolTheirProbability() {
        // FEARFUL + SAD together clear the bar even though neither does alone.
        let tag = MeetingEmotionTagger.tag(from: scores([("FEARFUL", 0.3), ("SAD", 0.25), ("NEUTRAL", 0.45)]))
        XCTAssertEqual(tag?.emotion, .sad)
        XCTAssertEqual(tag?.score ?? 0, 0.55, accuracy: 0.001)
    }

    func testUnknownOrGarbageScoresStayUntagged() {
        XCTAssertNil(MeetingEmotionTagger.tag(from: scores([("EMO_UNKNOWN", 0.95), ("NEUTRAL", 0.03), ("HAPPY", 0.02)])))
        XCTAssertNil(MeetingEmotionTagger.tag(from: []))
        XCTAssertNil(MeetingEmotionTagger.tag(from: scores([("HAPPY", .nan), ("SAD", .infinity)])))
    }

    func testConditionalRenormalizationRecoversExpressiveMoodUnderEmoUnknown() {
        // Real SenseVoice behavior on English speech: EMO_UNKNOWN takes ~66%, HAPPY takes 33%, NEUTRAL 1%.
        let tag = MeetingEmotionTagger.tag(from: scores([("EMO_UNKNOWN", 0.66), ("HAPPY", 0.33), ("NEUTRAL", 0.01)]))
        XCTAssertEqual(tag?.emotion, .happy)
        XCTAssertGreaterThan(tag?.score ?? 0, 0.95)
    }

    func testDictationContextDetectsSubtleExpressiveInflectionsAboveCalmBaseline() {
        // 38% happy vs 62% neutral: calm in a meeting, upbeat in solo dictation where tone is flatter.
        let s = scores([("NEUTRAL", 0.62), ("HAPPY", 0.38)])
        XCTAssertEqual(MeetingEmotionTagger.tag(from: s, context: .meeting)?.emotion, .neutral)
        XCTAssertEqual(MeetingEmotionTagger.tag(from: s, context: .dictation)?.emotion, .happy)
    }

    func testCombinedExpressiveMassNeverMislabelsAsCalm() {
        // 43% surprised + 40% happy + 17% neutral = 83% expressive; must NOT fall through to Calm!
        let tag = MeetingEmotionTagger.tag(from: scores([("SURPRISED", 0.43), ("HAPPY", 0.40), ("NEUTRAL", 0.17)]))
        XCTAssertEqual(tag?.emotion, .surprised)
        // Completely ambiguous split where neutral < 35% and no expressive mood beats neutral stays untagged.
        XCTAssertNil(MeetingEmotionTagger.tag(from: scores([("NEUTRAL", 0.25), ("HAPPY", 0.25), ("SAD", 0.25), ("ANGRY", 0.25)])))
    }

    func testAudioWindowPicksTheTurnsChannelAndCapsLength() {
        let mic = [Float](repeating: 0.1, count: 16_000 * 60)
        let sys = [Float](repeating: 0.2, count: 16_000 * 60)
        let remote = MeetingSegment(speakerId: "S1", start: 10, end: 12, text: "hi", channel: .system)
        XCTAssertEqual(MeetingEmotionTagger.audioWindow(for: remote, mic: mic, sys: sys)?.first, 0.2)
        let you = MeetingSegment(speakerId: "YOU", start: 10, end: 12, text: "hi", channel: .mic)
        XCTAssertEqual(MeetingEmotionTagger.audioWindow(for: you, mic: mic, sys: sys)?.count, 32_000)
        let blip = MeetingSegment(speakerId: "S1", start: 10, end: 10.3, text: "uh")
        XCTAssertNil(MeetingEmotionTagger.audioWindow(for: blip, mic: mic, sys: sys))
        let monologue = MeetingSegment(speakerId: "S1", start: 0, end: 59, text: "long")
        XCTAssertEqual(MeetingEmotionTagger.audioWindow(for: monologue, mic: mic, sys: sys)?.count, 16_000 * 25)
        // A system turn in a mic-only recording still reads the audio that exists.
        XCTAssertNotNil(MeetingEmotionTagger.audioWindow(for: remote, mic: mic, sys: []))
    }

    // MARK: - MeetingSegment backward compatibility

    func testSegmentsWithoutEmotionDecodeAndStayByteCompatible() throws {
        let legacy = #"{"id":"a","speakerId":"S1","speakerLabel":"Pooja","start":1,"end":2,"text":"hi","words":[],"channel":"mixed","isOverlap":false,"isProvisional":false}"#
        let seg = try JSONDecoder().decode(MeetingSegment.self, from: Data(legacy.utf8))
        XCTAssertNil(seg.emotion)
        XCTAssertNil(seg.emotionScore)
        XCTAssertNil(seg.moodEmotion)
        let encoded = String(decoding: try JSONEncoder().encode(seg), as: UTF8.self)
        XCTAssertFalse(encoded.contains("emotion"), "untagged turns must not grow new keys")
    }

    func testEmotionRoundTripsAndUnknownValuesAreIgnored() throws {
        var seg = MeetingSegment(speakerId: "S1", start: 0, end: 3, text: "Wow!", emotion: "surprised", emotionScore: 0.71)
        let back = try JSONDecoder().decode(MeetingSegment.self, from: try JSONEncoder().encode(seg))
        XCTAssertEqual(back.moodEmotion, .surprised)
        XCTAssertEqual(back.emotionScore ?? 0, 0.71, accuracy: 0.0001)
        seg.emotion = "ecstatic"
        XCTAssertNil(seg.moodEmotion, "a mood this build does not know is ignored, not crashed on")
    }

    // MARK: - Mood ribbon model

    private func moodSegments() -> [MeetingSegment] {
        [
            MeetingSegment(speakerId: "A", start: 0, end: 10, text: "", emotion: "neutral", emotionScore: 0.9),
            MeetingSegment(speakerId: "B", start: 10, end: 20, text: "", emotion: "angry", emotionScore: 0.8),
            MeetingSegment(speakerId: "A", start: 30, end: 40, text: "", emotion: "happy", emotionScore: 0.7),
            MeetingSegment(speakerId: "B", start: 40, end: 50, text: ""),
        ]
    }

    func testMoodBinsPickDominantMoodAndLeaveGapsEmpty() {
        let bins = MeetingMoodTimeline.bins(segments: moodSegments(), viewStart: 0, viewSpan: 50, binCount: 5)
        XCTAssertEqual(bins.count, 5)
        XCTAssertEqual(bins[0]?.emotion, .neutral)
        XCTAssertEqual(bins[0]?.intensity ?? 0, 0.9, accuracy: 0.001)
        XCTAssertEqual(bins[1]?.emotion, .angry)
        XCTAssertEqual(bins[1]?.intensity ?? 0, 0.8, accuracy: 0.001)
        XCTAssertNil(bins[2], "silence has no mood")
        XCTAssertEqual(bins[3]?.emotion, .happy)
        XCTAssertNil(bins[4], "untagged turns draw nothing")
    }

    func testExpressiveMoodOutweighsCalmInASharedBin() {
        let segs = [
            MeetingSegment(speakerId: "A", start: 0, end: 6, text: "", emotion: "neutral", emotionScore: 0.9),
            MeetingSegment(speakerId: "B", start: 6, end: 10, text: "", emotion: "angry", emotionScore: 0.8),
        ]
        let bins = MeetingMoodTimeline.bins(segments: segs, viewStart: 0, viewSpan: 10, binCount: 1)
        XCTAssertEqual(bins.first??.emotion, .angry)
    }

    func testMoodHitTestingPrefersExpressiveTurnsAndCounts() {
        let segs = moodSegments() + [
            MeetingSegment(speakerId: "C", start: 12, end: 14, text: "", emotion: "neutral", emotionScore: 0.99),
        ]
        XCTAssertEqual(MeetingMoodTimeline.segment(at: 13, in: segs)?.moodEmotion, .angry)
        XCTAssertNil(MeetingMoodTimeline.segment(at: 25, in: segs))
        XCTAssertEqual(MeetingMoodTimeline.segment(at: 27, in: segs, tolerance: 6)?.moodEmotion, .happy)
        XCTAssertEqual(MeetingMoodTimeline.segment(at: 22, in: segs, tolerance: 9)?.moodEmotion, .angry, "nearest wins")
        XCTAssertEqual(MeetingMoodTimeline.expressiveCount(segs), 2)
        XCTAssertTrue(MeetingMoodTimeline.hasMood(segs))
        XCTAssertFalse(MeetingMoodTimeline.hasMood([MeetingSegment(speakerId: "A", start: 0, end: 1, text: "")]))
    }

    // MARK: - CAM++ embedder choice & dimension guards

    func testEmbedderChoiceParsesLenientlyAndFallsBackToWeSpeaker() {
        XCTAssertEqual(MeetingSpeakerEmbedderChoice(configValue: "auto"), .auto)
        XCTAssertEqual(MeetingSpeakerEmbedderChoice(configValue: "CAM++"), .campplus)
        XCTAssertEqual(MeetingSpeakerEmbedderChoice(configValue: "campplus"), .campplus)
        XCTAssertEqual(MeetingSpeakerEmbedderChoice(configValue: " WeSpeaker "), .wespeaker)
        XCTAssertEqual(MeetingSpeakerEmbedderChoice(configValue: "titanet"), .auto)

        XCTAssertEqual(MeetingSpeakerEmbedder.resolveBackend(.auto, campPlusAvailable: true), .campplus)
        XCTAssertEqual(MeetingSpeakerEmbedder.resolveBackend(.auto, campPlusAvailable: false), .wespeaker)
        XCTAssertEqual(MeetingSpeakerEmbedder.resolveBackend(.campplus, campPlusAvailable: false), .wespeaker)
        XCTAssertEqual(MeetingSpeakerEmbedder.resolveBackend(.wespeaker, campPlusAvailable: true), .wespeaker)
        XCTAssertEqual(MeetingSpeakerEmbeddingBackend.campplus.dimension, 192)
        XCTAssertNotEqual(
            MeetingSpeakerEmbeddingBackend.campplus.modelVersion, SpeakerVoiceprintStore.currentModelVersion)
    }

    func testGuardedCosineRefusesToCompareDifferentEmbeddingSpaces() {
        let camPlus = [Float](repeating: 0.1, count: 192)
        let weSpeaker = [Float](repeating: 0.1, count: 256)
        XCTAssertFalse(MeetingSpeakerEmbedder.isCompatible(camPlus, weSpeaker))
        XCTAssertNil(MeetingSpeakerEmbedder.guardedCosine(camPlus, weSpeaker))
        XCTAssertNil(MeetingSpeakerEmbedder.guardedCosine([], []))
        XCTAssertNil(MeetingSpeakerEmbedder.guardedCosine([1, .nan], [1, 0]))
        XCTAssertEqual(MeetingSpeakerEmbedder.guardedCosine(camPlus, camPlus) ?? 0, 1, accuracy: 0.0001)
        XCTAssertEqual(MeetingSpeakerEmbedder.guardedCosine([2, 0], [0, 3]) ?? 1, 0, accuracy: 0.0001)
    }

    func testStitchFusionRescuesBorderlineAndVetoesDoubtfulMatches() {
        let t: Float = 0.56
        // No CAM++ opinion: WeSpeaker passes straight through.
        XCTAssertEqual(MeetingSpeakerEmbedder.stitchSimilarity(wespeaker: 0.5, campPlus: nil, threshold: t), 0.5)
        XCTAssertEqual(MeetingSpeakerEmbedder.stitchSimilarity(wespeaker: nil, campPlus: nil, threshold: t), -1)
        // Rescue: borderline WeSpeaker + confident CAM++.
        XCTAssertGreaterThanOrEqual(MeetingSpeakerEmbedder.stitchSimilarity(wespeaker: 0.50, campPlus: 0.9, threshold: t), t)
        XCTAssertGreaterThanOrEqual(MeetingSpeakerEmbedder.stitchSimilarity(wespeaker: nil, campPlus: 0.9, threshold: t), t)
        // A clear WeSpeaker mismatch is never rescued.
        XCTAssertLessThan(MeetingSpeakerEmbedder.stitchSimilarity(wespeaker: 0.2, campPlus: 0.95, threshold: t), t)
        // Veto: WeSpeaker says match, CAM++ says different people.
        XCTAssertLessThan(MeetingSpeakerEmbedder.stitchSimilarity(wespeaker: 0.8, campPlus: 0.05, threshold: t), t)
        // Middling CAM++ changes nothing.
        XCTAssertEqual(MeetingSpeakerEmbedder.stitchSimilarity(wespeaker: 0.7, campPlus: 0.4, threshold: t), 0.7)
    }

    func testSpeakerClipTakesLongestCleanTurnsUpToTheCap() {
        let mic = (0..<(16_000 * 60)).map { Float($0 % 7) / 7 }
        let segs = [
            MeetingSegment(speakerId: "A", start: 0, end: 1, text: ""),
            MeetingSegment(speakerId: "A", start: 5, end: 20, text: ""),
            MeetingSegment(speakerId: "A", start: 30, end: 40, text: ""),
            MeetingSegment(speakerId: "A", start: 41, end: 50, text: "", isOverlap: true),
            MeetingSegment(speakerId: "B", start: 50, end: 59, text: ""),
        ]
        let clip = MeetingSpeakerEmbedder.speakerClip(speakerId: "A", segments: segs, mic: mic, sys: [])
        XCTAssertEqual(clip?.count, 16_000 * 20, "15 s + first 5 s of the 10 s turn, overlap skipped")
        XCTAssertNil(MeetingSpeakerEmbedder.speakerClip(
            speakerId: "A", segments: [segs[0]], mic: mic, sys: []), "1 s is too little to embed")
        XCTAssertNil(MeetingSpeakerEmbedder.speakerClip(speakerId: "Z", segments: segs, mic: mic, sys: []))
    }

    // MARK: - Voiceprints never mix embedding sizes

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("yap-enh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testVoiceprintStoreRejectsMismatchedEmbeddingDimensions() throws {
        let root = try tempRoot()
        let weSpeaker = (0..<256).map { Float(sin(Double($0))) }
        let camPlus = (0..<192).map { Float(cos(Double($0))) }
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: weSpeaker, meetingId: "m1", speakerId: "S1", root: root)
        let afterBad = SpeakerVoiceprintStore.enroll(
            name: "Priya", embedding: camPlus, meetingId: "m2", speakerId: "S1", root: root)
        let priya = try XCTUnwrap(afterBad.first { $0.name == "Priya" })
        XCTAssertEqual(priya.samples.count, 1, "a 192-d CAM++ vector must not join a 256-d WeSpeaker profile")
        XCTAssertEqual(priya.centroid.count, 256)
        XCTAssertEqual(SpeakerVoiceprintStore.embeddingDimension(of: priya), 256)
        XCTAssertTrue(SpeakerVoiceprintStore.acceptsEmbedding(weSpeaker, into: priya))
        XCTAssertFalse(SpeakerVoiceprintStore.acceptsEmbedding(camPlus, into: priya))
        XCTAssertTrue(SpeakerVoiceprintStore.acceptsEmbedding(camPlus, into: SpeakerVoiceprintStore.Entry(name: "New")))

        let sync = SpeakerVoiceprintStore.importSyncedProfile(
            name: "Priya", role: nil, colorHex: nil, centroid: camPlus, modelVersion: "campplus-v1",
            sourceProfileId: "p", syncedFrom: "Studio Mac", root: root)
        XCTAssertEqual(sync, .rejected)

        let selfEntries = SpeakerVoiceprintStore.upsertSelfSample(name: "Priya", embedding: camPlus, label: "Voice ID", root: root)
        XCTAssertEqual(selfEntries.first { $0.name == "Priya" }?.samples.count, 1)

        // Matching a CAM++ vector against WeSpeaker voiceprints never produces a (bogus) match.
        let entries = SpeakerVoiceprintStore.load(root: root)
        XCTAssertTrue(SpeakerVoiceprintStore.match(embeddings: ["S1": camPlus], against: entries).isEmpty)
        XCTAssertEqual(SpeakerVoiceprintStore.match(embeddings: ["S1": weSpeaker], against: entries)["S1"], "Priya")
    }

    // MARK: - Cross-slice stitching with CAM++

    private func sliceDoc(_ id: String, speaker: String, embedding: [Float], start: Double = 10) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: id, title: "Ep", createdAt: "2026-12-08T10:00:00Z", endedAt: nil,
            status: .completed, captureMode: .singleMic, languageMode: .auto,
            speakers: [MeetingSpeaker(id: speaker, displayName: speaker, totalSpeakingSeconds: 60, embedding: embedding)],
            segments: [MeetingSegment(speakerId: speaker, start: start, end: start + 60, text: "hello there")],
            metrics: MeetingQualityMetadata(durationSeconds: 600))
    }

    private let weA: [Float] = [1, 0, 0, 0]
    private let weBorderline: [Float] = [0.5, 0.866, 0, 0]  // cosine 0.50 to weA (< 0.56)
    private let weStrong: [Float] = [0.8, 0.6, 0, 0]       // cosine 0.80 to weA
    private let camA: [Float] = [0, 0, 1, 0, 0, 0]
    private let camOther: [Float] = [0, 0, 0, 0, 1, 0]

    func testWithoutCampPlusStitchingIsUnchanged() {
        let stitcher = CrossSliceSpeakerStitcher()
        let a = stitcher.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 600, overlapPrefixSeconds: 0,
                                     doc: sliceDoc("s0", speaker: "L0", embedding: weA))["L0"]
        let b = stitcher.ingestSlice(sliceIndex: 1, sliceStartSeconds: 3_000, sliceEndSeconds: 3_600, overlapPrefixSeconds: 0,
                                     doc: sliceDoc("s1", speaker: "L0", embedding: weBorderline))["L0"]
        XCTAssertNotEqual(a, b, "a 0.50 WeSpeaker score alone stays below the 0.56 merge bar")
    }

    func testCampPlusRescuesABorderlineReturningSpeaker() {
        let stitcher = CrossSliceSpeakerStitcher()
        let a = stitcher.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 600, overlapPrefixSeconds: 0,
                                     doc: sliceDoc("s0", speaker: "L0", embedding: weA), auxEmbeddings: ["L0": camA])["L0"]
        let b = stitcher.ingestSlice(sliceIndex: 1, sliceStartSeconds: 3_000, sliceEndSeconds: 3_600, overlapPrefixSeconds: 0,
                                     doc: sliceDoc("s1", speaker: "L0", embedding: weBorderline), auxEmbeddings: ["L0": camA])["L0"]
        XCTAssertEqual(a, b, "CAM++ agreement keeps the same person under one ID")
        XCTAssertEqual(stitcher.canonical[a!]?.auxCentroid?.count, camA.count)
    }

    func testCampPlusVetoesAWeSpeakerFalseMerge() {
        let stitcher = CrossSliceSpeakerStitcher()
        let a = stitcher.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 600, overlapPrefixSeconds: 0,
                                     doc: sliceDoc("s0", speaker: "L0", embedding: weA), auxEmbeddings: ["L0": camA])["L0"]
        let b = stitcher.ingestSlice(sliceIndex: 1, sliceStartSeconds: 3_000, sliceEndSeconds: 3_600, overlapPrefixSeconds: 0,
                                     doc: sliceDoc("s1", speaker: "L0", embedding: weStrong), auxEmbeddings: ["L0": camOther])["L0"]
        XCTAssertNotEqual(a, b, "CAM++ disagreement splits two similar-sounding people")
    }

    func testMismatchedCampPlusDimensionsAreIgnoredNotCrashed() {
        let stitcher = CrossSliceSpeakerStitcher()
        let a = stitcher.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 600, overlapPrefixSeconds: 0,
                                     doc: sliceDoc("s0", speaker: "L0", embedding: weA), auxEmbeddings: ["L0": camA])["L0"]
        let b = stitcher.ingestSlice(sliceIndex: 1, sliceStartSeconds: 3_000, sliceEndSeconds: 3_600, overlapPrefixSeconds: 0,
                                     doc: sliceDoc("s1", speaker: "L0", embedding: weStrong), auxEmbeddings: ["L0": [1, 0]])["L0"]
        XCTAssertEqual(a, b, "an incompatible CAM++ vector falls back to the WeSpeaker decision")
    }

    // MARK: - Config & finalizer options

    func testMeetingEnhancementConfigDefaultsAndDecoding() throws {
        let defaults = Config()
        XCTAssertTrue(defaults.meetingEmotionHeatmap)
        XCTAssertTrue(defaults.meetingDenoiseBeforeTranscribe)
        XCTAssertEqual(defaults.meetingSpeakerEmbedder, "auto")

        let legacy = try JSONDecoder().decode(Config.self, from: Data(#"{"meetingDiarizer": "nemotron3-rolling"}"#.utf8))
        XCTAssertTrue(legacy.meetingEmotionHeatmap)
        XCTAssertTrue(legacy.meetingDenoiseBeforeTranscribe)
        XCTAssertEqual(legacy.meetingSpeakerEmbedder, "auto")

        let explicitOff = try JSONDecoder().decode(
            Config.self,
            from: Data(#"{"meetingEmotionHeatmap": false, "meetingDenoiseBeforeTranscribe": false}"#.utf8)
        )
        XCTAssertFalse(explicitOff.meetingEmotionHeatmap)
        XCTAssertFalse(explicitOff.meetingDenoiseBeforeTranscribe)

        let json = #"{"meetingEmotionHeatmap": true, "meetingDenoiseBeforeTranscribe": true, "meetingSpeakerEmbedder": "CAM++"}"#
        let on = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        XCTAssertTrue(on.meetingEmotionHeatmap)
        XCTAssertTrue(on.meetingDenoiseBeforeTranscribe)
        XCTAssertEqual(on.meetingSpeakerEmbedder, "campplus")

        var opts = MeetingFinalizer.Options()
        XCTAssertFalse(opts.denoiseBeforeTranscribe)
        XCTAssertFalse(opts.emotionTagging)
        XCTAssertEqual(opts.speakerEmbedder, .wespeaker, "library callers keep today's behavior")
        opts.applyEnhancements(from: on)
        XCTAssertTrue(opts.denoiseBeforeTranscribe)
        XCTAssertTrue(opts.emotionTagging)
        XCTAssertEqual(opts.speakerEmbedder, .campplus)
    }

    func testDefaultEnhancementsMigrationRunsOnceForExistingInstalls() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-migrate-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try #"{"meetingEmotionHeatmap": false, "meetingDenoiseBeforeTranscribe": false}"#.write(
            to: tmp, atomically: true, encoding: .utf8)

        let suiteName = "yap.migration.test.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(Config.migrateDefaultEnhancementsIfNeeded(to: tmp, defaults: ud))
        let migrated = try JSONDecoder().decode(Config.self, from: Data(contentsOf: tmp))
        XCTAssertTrue(migrated.meetingEmotionHeatmap)
        XCTAssertTrue(migrated.meetingDenoiseBeforeTranscribe)

        // If user later explicitly opts out, migration must NOT flip them back on.
        Config.persist("meetingEmotionHeatmap", false, to: tmp)
        XCTAssertFalse(Config.migrateDefaultEnhancementsIfNeeded(to: tmp, defaults: ud))
        let optedOut = try JSONDecoder().decode(Config.self, from: Data(contentsOf: tmp))
        XCTAssertFalse(optedOut.meetingEmotionHeatmap)
        XCTAssertTrue(optedOut.meetingDenoiseBeforeTranscribe)
    }

    func testDenoiseFallsBackToRawAudioWhenModelMissing() async throws {
        guard !MeetingVoiceIsolator.isModelCached else {
            throw XCTSkip("LocalVQE is downloaded on this Mac; the fallback path is not reachable")
        }
        let cleaned = await MeetingFinalizer.denoiseForTranscription(
            mic: [Float](repeating: 0.01, count: 16_000), sys: [], dualChannel: false)
        XCTAssertNil(cleaned, "without LocalVQE on disk the finalizer transcribes the raw audio")
    }

    func testEmotionAnalyzerLeavesSegmentsAloneWithoutModel() async throws {
        guard !MeetingEmotionAnalyzer.isModelCached else {
            throw XCTSkip("SenseVoice is downloaded on this Mac; the fallback path is not reachable")
        }
        let segs = [MeetingSegment(speakerId: "A", start: 0, end: 3, text: "hi")]
        let out = await MeetingEmotionAnalyzer.shared.annotate(
            segments: segs, mic: [Float](repeating: 0, count: 48_000), sys: [])
        XCTAssertEqual(out, segs)
    }
}
