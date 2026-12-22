import Foundation
import XCTest

@testable import yap_helper

/// "I've not been near my MacBook in many hours. In Ambient I still see me as a speaker."
/// Hermetic: temp folders, made-up voices, injected transcripts and user presence.
final class AmbientSelfSpeakerTests: XCTestCase {
    private typealias Entry = SpeakerVoiceprintStore.Entry
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-amb-self-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    // MARK: Helpers

    private let dim = 16
    private let away = AmbientUserPresence(idleSeconds: 6 * 3600, screenLocked: false, displayAsleep: false)
    private let locked = AmbientUserPresence(idleSeconds: 5, screenLocked: true, displayAsleep: false)

    private func vec(_ parts: [Float]) -> [Float] {
        SpeakerVoiceprintStore.normalize(parts + [Float](repeating: 0, count: dim - parts.count))
    }

    /// A voice at `cosine` to axis 0, with the rest of it on its own axis.
    private func voice(_ cosine: Float, spare: Int = 1) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        v[0] = cosine
        v[spare] = (1 - cosine * cosine).squareRoot()
        return v
    }

    /// Clean clips of one person around axis 0.
    private func rajClips() -> [SpeakerVoiceprintStore.VoiceSample] {
        (8..<12).map { .init(label: "clip \($0)", embedding: voice(0.96, spare: $0)) }
    }

    private func raj(_ samples: [SpeakerVoiceprintStore.VoiceSample]? = nil) -> Entry {
        Entry(name: "Raj", samples: samples ?? rajClips(), isSelf: true)
    }

    private func evidence(
        _ presence: AmbientSelfEvidence.Presence = .attended, seconds: Double = 30, near: Double? = nil,
        system: Double = 0
    ) -> AmbientSelfEvidence {
        AmbientSelfEvidence(
            presence: presence, localSeconds: seconds, nearFieldSeconds: near ?? seconds, systemSeconds: system)
    }

    private func match(
        _ embedding: [Float], _ entries: [Entry], _ evidence: AmbientSelfEvidence,
        sensitivity: SpeakerMatchSensitivity = .balanced
    ) -> SpeakerVoiceprintStore.DetailedMatch {
        SpeakerVoiceprintStore.matchDetailed(
            embeddings: ["S0": embedding], against: entries, sensitivity: sensitivity,
            allowDuplicateUnsureSuggestions: true, ambientSelfEvidence: ["S0": evidence])
    }

    // MARK: 1. Strangers, televisions, noisy samples

    func testWeakMatchesAgainstTheOnlyProfileAreNeverMe() {
        for sensitivity in SpeakerMatchSensitivity.allCases {
            for cosine: Float in [0.36, 0.40, 0.45, 0.50, 0.55] {
                let result = match(voice(cosine), [raj()], evidence(), sensitivity: sensitivity)
                XCTAssertTrue(result.isEmpty, "\(cosine) at \(sensitivity) must stay Speaker N")
            }
        }
        // The same voice was `Raj ?` by the ordinary rules.
        let before = SpeakerVoiceprintStore.matchDetailed(embeddings: ["S0": voice(0.45)], against: [raj()])
        XCTAssertEqual(before.unsure["S0"]?.assumedName, "Raj")
    }

    func testOneNoisySampleCannotPullStrangersIn() {
        // A television sounds just like the one far-field clip in a small profile, whose centroid
        // that clip has dragged halfway over.
        let television = voice(0.30, spare: 5)
        let noisy = SpeakerVoiceprintStore.VoiceSample(label: "far", embedding: television)
        let small = raj([.init(label: "near", embedding: voice(1)), noisy])
        XCTAssertGreaterThan(SpeakerVoiceprintStore.profileScore(television, small), 0.75, "the trap")
        XCTAssertLessThan(AmbientSelfPolicy.anchoredScore(television, small), 0.45)
        XCTAssertTrue(match(television, [small], evidence()).isEmpty)

        let larger = raj(rajClips() + [noisy])
        XCTAssertTrue(match(television, [larger], evidence()).isEmpty)
        // That clip doesn't stop the real person from being recognized.
        XCTAssertEqual(match(voice(0.95), [larger], evidence()).confident, ["S0": "Raj"])
    }

    func testARejectedSelfMatchNeverComesBackAsRunnerUp() {
        let bishal = Entry(name: "Bishal", samples: [.init(label: "b", embedding: voice(0, spare: 1))])
        // Closest to Bishal, with Raj a weak second.
        let result = match(vec([0.45, 0.6, 0.66]), [raj(), bishal], evidence())
        XCTAssertEqual(result.unsure["S0"]?.assumedName, "Bishal")
        XCTAssertNil(result.unsure["S0"]?.runnerUpName)
        XCTAssertNil(result.confident["S0"])
    }

    // MARK: 2. Nobody at the Mac

    func testUnattendedMacNeedsAnExtraordinaryMatchAndNeverGuesses() {
        for cosine: Float in [0.45, 0.56, 0.62, 0.70, 0.76] {
            XCTAssertTrue(match(voice(cosine), [raj()], evidence(.unattended)).isEmpty, "\(cosine)")
        }
        XCTAssertEqual(match(voice(0.95), [raj()], evidence(.unattended)).confident, ["S0": "Raj"])
        XCTAssertTrue(match(voice(0.95), [raj()], evidence(.unattended, seconds: 5)).isEmpty, "too short")
        XCTAssertTrue(match(voice(0.95), [raj()], evidence(.unattended, near: 2)).isEmpty, "far away")
    }

    func testPresenceRule() {
        XCTAssertFalse(AmbientUserPresence.active.isUnattended)
        XCTAssertFalse(AmbientUserPresence(idleSeconds: 14 * 60, screenLocked: false, displayAsleep: false).isUnattended)
        XCTAssertTrue(AmbientUserPresence(idleSeconds: 15 * 60, screenLocked: false, displayAsleep: false).isUnattended)
        XCTAssertTrue(AmbientUserPresence(idleSeconds: 0, screenLocked: true, displayAsleep: false).isUnattended)
        XCTAssertTrue(AmbientUserPresence(idleSeconds: 0, screenLocked: false, displayAsleep: true).isUnattended)
    }

    // MARK: 3. Evidence

    func testShortSnippetsNeverConfirm() {
        XCTAssertTrue(match(voice(0.99), [raj()], evidence(seconds: 1)).isEmpty)
        let three = match(voice(0.99), [raj()], evidence(seconds: 3))
        XCTAssertTrue(three.confident.isEmpty)
        XCTAssertEqual(three.unsure["S0"]?.assumedName, "Raj")
        XCTAssertEqual(match(voice(0.99), [raj()], evidence(seconds: 5)).confident, ["S0": "Raj"])
    }

    func testTheMacsOwnPlaybackIsNeverMe() {
        XCTAssertTrue(match(voice(0.99), [raj()], evidence(seconds: 5, system: 60)).isEmpty)
    }

    func testEvidenceCountsOnlyCleanRoomSpeech() throws {
        func seg(_ id: String, _ a: Double, _ b: Double, _ channel: MeetingChannel, overlap: Bool = false) -> MeetingSegment {
            var s = MeetingSegment(speakerId: id, speakerLabel: id, start: a, end: b, text: "words", channel: channel)
            s.isOverlap = overlap
            return s
        }
        let segments = [
            seg("A", 0, 10, .mic), seg("A", 20, 24, .mic, overlap: true), seg("B", 21, 25, .mic, overlap: true),
            seg("A", 30, 33, .mic, overlap: true), seg("TV", 29, 35, .system, overlap: true),
            seg("C", 40, 60, .mic),
        ]
        let log = AmbientPresenceLog(unattended: [[38, 100]], farField: [[0, 10]])
        let result = AmbientSelfEvidence.bySpeaker(in: segments, log: log)
        let a = try XCTUnwrap(result["A"])
        XCTAssertEqual(a.localSeconds, 13, accuracy: 0.001, "talking over playback counts, over a person does not")
        XCTAssertEqual(a.nearFieldSeconds, 3, accuracy: 0.001)
        XCTAssertEqual(a.presence, .attended)
        XCTAssertEqual(result["TV"]?.systemSeconds, 6)
        XCTAssertEqual(result["C"]?.presence, .unattended)
        XCTAssertEqual(AmbientSelfEvidence.bySpeaker(in: segments, log: nil)["A"]?.presence, .unknown)
    }

    func testFarFieldSpansComeFromTheNoiseFloor() {
        var samples = [Float](repeating: 0.002, count: 16_000 * 12)
        for i in 16_000 * 2..<16_000 * 5 { samples[i] = 0.1 }
        for i in 16_000 * 7..<16_000 * 9 { samples[i] = 0.005 }
        let segments = [
            MeetingSegment(speakerId: "near", speakerLabel: "", start: 2, end: 5, text: "", channel: .mic),
            MeetingSegment(speakerId: "far", speakerLabel: "", start: 7, end: 9, text: "", channel: .mic),
        ]
        XCTAssertEqual(AmbientSelfPolicy.farFieldSpans(in: segments, samples: samples), [[7, 9]])
        XCTAssertEqual(AmbientSelfPolicy.farFieldSpans(in: segments, samples: []), [])
    }

    // MARK: 4. Meetings keep their rules

    func testOrdinaryVoiceIDRulesAreUnchangedOutsideAmbient() {
        let result = SpeakerVoiceprintStore.matchDetailed(
            embeddings: ["S0": voice(0.70), "S1": voice(0.45, spare: 2)], against: [raj()],
            allowDuplicateUnsureSuggestions: true)
        XCTAssertEqual(result.confident, ["S0": "Raj"])
        XCTAssertEqual(result.unsure["S1"]?.assumedName, "Raj")
    }

    // MARK: 5. The microphone channel is not a person

    private func twoChannelDoc() -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: "slice", title: "", createdAt: "", captureMode: .dualChannel,
            speakers: [
                MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                MeetingSpeaker(id: "SPEAKER_00", displayName: "Speaker 1"),
            ],
            segments: [
                MeetingSegment(speakerId: "YOU", speakerLabel: "You", start: 0, end: 6, text: "people in the room", channel: .mic),
                MeetingSegment(speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 7, end: 12, text: "a video", channel: .system),
            ])
    }

    func testMicChannelAloneNeverNamesYou() {
        for (attended, hasVoice) in [(false, false), (false, true), (true, true)] {
            var doc = twoChannelDoc()
            AmbientSelfPolicy.resolveMicChannel(in: &doc, attended: attended, hasSelfVoiceprint: hasVoice)
            XCTAssertFalse(doc.speakers.contains { $0.isYou || $0.id == "YOU" })
            XCTAssertFalse(doc.segments.contains { $0.speakerId == "YOU" || $0.speakerLabel == "You" })
        }
        // With no Voice ID to compare, the one voice in the room with you at the Mac stays you.
        var doc = twoChannelDoc()
        AmbientSelfPolicy.resolveMicChannel(in: &doc, attended: true, hasSelfVoiceprint: false)
        XCTAssertEqual(doc.speakers.filter(\.isYou).map(\.id), ["YOU"])
    }

    func testRoomVoicesAreToldApartOnTheMicChannel() {
        let words = [
            MeetingWord(text: "hello", start: 0.2, end: 0.6, confidence: 1, speakerId: "YOU", channel: .mic),
            MeetingWord(text: "there", start: 5.2, end: 5.6, confidence: 1, speakerId: "YOU", channel: .mic),
        ]
        let matrix = SpeakerProbabilityMatrix.fromSegments([("SPEAKER_00", 0, 2), ("SPEAKER_01", 5, 7)])
        let told = MeetingFinalizer.attributeRoomVoices(
            words: words, matrix: matrix, embeddings: ["SPEAKER_01": voice(1)])
        XCTAssertEqual(told.words.map(\.speakerId), ["MIC_00", "MIC_01"])
        XCTAssertEqual(told.embeddings, ["MIC_01": voice(1)])
        let unheard = MeetingFinalizer.attributeRoomVoices(words: words, matrix: nil, embeddings: [:])
        XCTAssertEqual(Set(unheard.words.map(\.speakerId)), ["MIC_00"])
    }

    // MARK: 6. The real commit path

    private func controller(_ presence: @escaping () -> AmbientUserPresence) -> AmbientRecordingController {
        var c = Config()
        c.ambientEnabled = true
        c.ambientRoomAlerts = false
        c.ambientExtractOpenLoops = false
        c.ambientAgentContext = false
        c.meetingEmotionHeatmap = false
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: DispatchQueue(label: "yap.test.self"),
            storage: .init(
                meetingsRoot: tmpRoot, cuesURL: tmpRoot.appendingPathComponent("cues.json"),
                loopsURL: tmpRoot.appendingPathComponent("loops.json")))
        controller.userPresenceProvider = presence
        controller.applyConfig(c)
        return controller
    }

    private func slice(_ index: Int, seconds: Double = 20) -> SealedAudioSlice {
        // Quiet room, loud speech from second 1 on.
        var samples = [Float](repeating: 0.001, count: Int(seconds * 16_000))
        for i in 16_000 * 4..<samples.count { samples[i] = 0.1 }
        let start = Double(index) * seconds
        let rel = Int64(start * 16_000)
        return SealedAudioSlice(
            index: index, episodeIndex: 0, startSeconds: start, endSeconds: start + seconds,
            overlapPrefixSeconds: 0, trigger: .silence, confirmedSpeechSeconds: seconds - 4,
            primarySamples: samples, secondaryMicSamples: nil,
            episodeStartSeconds: 0, startSample: rel, endSample: rel + Int64(samples.count), overlapPrefixSamples: 0)
    }

    private func spoken(_ embedding: [Float], seconds: Double = 14, id: String = "SPEAKER_00") -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: "slice", title: "", createdAt: "", captureMode: .singleMic,
            speakers: [MeetingSpeaker(
                id: id, displayName: "Speaker 1", isYou: id == "YOU", totalSpeakingSeconds: seconds, embedding: embedding)],
            segments: [MeetingSegment(
                speakerId: id, speakerLabel: "Speaker 1", start: 4.5, end: 4.5 + seconds,
                text: "enough words to keep this slice", channel: .mic)])
    }

    private func commit(_ controller: AmbientRecordingController, _ docs: [MeetingTranscriptDocument]) throws -> MeetingTranscriptDocument {
        controller.sliceTranscriberOverride = { _, slice in docs[slice.index] }
        for i in docs.indices {
            controller.ingestSealedSliceForTesting(slice(i))
            XCTAssertTrue(controller.waitUntilQuiescentForTesting(timeout: 30))
        }
        return try saved()
    }

    private func saved() throws -> MeetingTranscriptDocument {
        let dirs = try FileManager.default.contentsOfDirectory(at: tmpRoot, includingPropertiesForKeys: nil)
        return try XCTUnwrap(dirs.compactMap { MeetingStore.loadTranscript(in: $0) }.first)
    }

    private func assertNobodyIsMe(_ doc: MeetingTranscriptDocument, _ why: String, line: UInt = #line) {
        XCTAssertFalse(doc.speakers.contains { $0.isYou || $0.id == "YOU" }, why, line: line)
        XCTAssertNil(doc.speakerSuggestions, why, line: line)
        XCTAssertFalse(doc.segments.contains { ["raj", "you"].contains($0.speakerLabel.lowercased()) }, why, line: line)
    }

    func testAwayFromTheMacBackgroundVoicesAreNotMe() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        for presence in [away, locked] {
            for cosine: Float in [0.45, 0.60, 0.70] {
                let doc = try commit(controller { presence }, [spoken(voice(cosine))])
                assertNobodyIsMe(doc, "\(cosine) with \(presence)")
                XCTAssertEqual(doc.ambientPresence?.unattended, [[0, 20]])
                try FileManager.default.removeItem(at: MeetingStore.sessionDirectory(id: doc.id, root: tmpRoot))
            }
        }
    }

    func testSpeakingAtTheMacIsStillMe() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        let doc = try commit(controller { .active }, [spoken(voice(0.84))])
        XCTAssertEqual(doc.speakers.map(\.isYou), [true])
        XCTAssertEqual(doc.resolvedLabel(for: "SPEAKER_00"), "Raj")
        XCTAssertNil(doc.speakerSuggestions)
    }

    func testAOneSecondSnippetIsNotMe() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        assertNobodyIsMe(try commit(controller { .active }, [spoken(voice(0.95), seconds: 1)]), "1 s")
    }

    func testAChannelStampedSliceIsNotMe() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        let doc = try commit(controller { self.away }, [spoken(voice(0.3), id: "YOU")])
        assertNobodyIsMe(doc, "a television heard while the Mac plays audio")
    }

    func testATelevisionDoesNotJoinMeAfterILeave() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        var presence = AmbientUserPresence.active
        // 0.62 to Raj's speaker: near enough to be stitched onto it by the ordinary rule.
        let doc = try commit(controller {
            defer { presence = self.away }
            return presence
        }, [spoken(voice(1)), spoken(voice(0.62))])
        XCTAssertEqual(doc.speakers.count, 2)
        XCTAssertEqual(doc.speakers.filter(\.isYou).map(\.id), ["SPEAKER_00"])
        XCTAssertNil(doc.speakerSuggestions)
    }

    func testAnAutomaticMeIsCheckedAgainButAUserNameIsFinal() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        let c = controller { .active }
        // The first clip sounds like Raj; much more speech then shows it is somebody else.
        let docs = [spoken(voice(0.80), seconds: 5), spoken(voice(0.30), seconds: 15)]
        var doc = try commit(c, [docs[0]])
        XCTAssertEqual(doc.speakers.map(\.isYou), [true])
        c.sliceTranscriberOverride = { _, _ in docs[1] }
        c.ingestSealedSliceForTesting(slice(1))
        XCTAssertTrue(c.waitUntilQuiescentForTesting(timeout: 30))
        doc = try saved()
        XCTAssertEqual(doc.speakers.count, 1, "one stitched speaker")
        assertNobodyIsMe(doc, "the name goes when the voice no longer fits")

        let named = expectation(description: "renamed")
        c.applySpeakerEdit(
            sessionId: doc.id, speakerId: "SPEAKER_00", name: "Raj", markAsSelf: true, enrollVoiceprint: false
        ) { _ in named.fulfill() }
        wait(for: [named], timeout: 10)
        c.ingestSealedSliceForTesting(slice(2))
        XCTAssertTrue(c.waitUntilQuiescentForTesting(timeout: 30))
        doc = try saved()
        XCTAssertEqual(doc.speakers.map(\.isYou), [true], "what the user said stays")
        XCTAssertEqual(doc.resolvedLabel(for: "SPEAKER_00"), "Raj")
    }

    // MARK: 7. Saved episodes

    func testRetroactivePassFollowsTheSameRules() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        func store(_ cosine: Float, log: AmbientPresenceLog?, guess: Bool = false) throws -> URL {
            let created = try MeetingStore.createSession(
                title: "Ambient", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
            var doc = spoken(voice(cosine))
            doc.id = created.id
            doc.isAmbient = true
            doc.ambientPresence = log
            if guess {
                doc.speakerRenames = ["SPEAKER_00": "Raj"]
                doc.speakerSuggestions = ["SPEAKER_00": .init(assumedName: "Raj", confidencePercent: 70, originalLabel: "Speaker 1")]
            }
            try MeetingStore.saveTranscript(doc, in: created.directory)
            return created.directory
        }
        let unattended = try store(0.72, log: .init(unattended: [[0, 30]]))
        let oldGuess = try store(0.48, log: nil, guess: true)
        let mine = try store(0.90, log: nil)
        MeetingStore.retroactivelyMatchSavedSessions(root: tmpRoot)

        for dir in [unattended, oldGuess] {
            let doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
            XCTAssertFalse(doc.speakers[0].isYou)
            XCTAssertTrue(MeetingSpeaker.isUnnamedLabel(doc.resolvedLabel(for: "SPEAKER_00")))
            XCTAssertNil(doc.speakerSuggestions, "an old weak guess is taken back")
        }
        XCTAssertEqual(MeetingStore.loadTranscript(in: mine)?.speakers.first?.isYou, true)
    }

    func testAmbientsOwnGuessesAreNotLearnedAsMyVoice() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        let created = try MeetingStore.createSession(
            title: "Ambient", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        var doc = spoken(voice(0.7))
        doc.id = created.id
        doc.isAmbient = true
        doc.speakers[0].isYou = true
        doc.speakerRenames = ["SPEAKER_00": "Raj"]
        try MeetingStore.saveTranscript(doc, in: created.directory)
        XCTAssertEqual(MeetingStore.backfillVoiceprintsFromLabeledSessions(root: tmpRoot), 0)
        try MeetingStore.appendManifestEvent(
            .speakerRenamed(speakerId: "SPEAKER_00", displayName: "Raj"), in: created.directory)
        XCTAssertEqual(MeetingStore.backfillVoiceprintsFromLabeledSessions(root: tmpRoot), 1)
    }

    func testCorrectingAWrongMeTakesTheMarkAway() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        let created = try MeetingStore.createSession(
            title: "Ambient", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        var doc = spoken(voice(0.7))
        doc.id = created.id
        doc.isAmbient = true
        doc.speakers[0].isYou = true
        try MeetingStore.saveTranscript(doc, in: created.directory)
        let fixed = try MeetingStore.renameSpeaker(
            id: created.id, speakerId: "SPEAKER_00", displayName: "Bishal", enrollVoiceprint: false, root: tmpRoot)
        XCTAssertEqual(fixed?.speakers.map(\.isYou), [false])
    }
}
