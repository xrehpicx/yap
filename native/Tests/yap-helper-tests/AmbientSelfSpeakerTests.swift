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
        var doc = twoChannelDoc()
        AmbientSelfPolicy.resolveMicChannel(in: &doc)
        XCTAssertFalse(doc.speakers.contains { $0.isYou || $0.id == "YOU" })
        XCTAssertFalse(doc.segments.contains { $0.speakerId == "YOU" || $0.speakerLabel == "You" })
    }

    func testWithoutAVoiceIDTheOneVoiceInTheRoomIsNotMeEither() throws {
        // A visitor talks beside an active Mac that is playing a video. Nobody has a Voice ID.
        let doc = try commit(controller { .active }, [twoChannelDoc()])
        assertNobodyIsMe(doc, "nothing says whose voice this is")
        XCTAssertTrue(doc.speakers.allSatisfy { MeetingSpeaker.isUnnamedLabel(doc.resolvedLabel(for: $0.id)) })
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

    // MARK: 8. Nothing slips into me later

    private func close(_ c: AmbientRecordingController) throws -> MeetingTranscriptDocument {
        c.closeEpisodeForTesting()
        XCTAssertTrue(c.waitUntilQuiescentForTesting(timeout: 30))
        return try saved()
    }

    private func rename(_ c: AmbientRecordingController, _ id: String, _ name: String, me: Bool = false) throws {
        let done = expectation(description: name)
        c.applySpeakerEdit(
            sessionId: try saved().id, speakerId: id, name: name, markAsSelf: me, enrollVoiceprint: false
        ) { _ in done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    private func names(_ doc: MeetingTranscriptDocument) -> [String] {
        doc.speakers.map { doc.resolvedLabel(for: $0.id) }.sorted()
    }

    func testKeepingTheNameUnattendedTakesTheUnattendedEvidence() {
        func keeps(_ cosine: Float, _ e: AmbientSelfEvidence) -> Bool {
            AmbientSelfPolicy.retains(voice(cosine), profile: raj(), evidence: e)
        }
        XCTAssertTrue(keeps(0.66, evidence(seconds: 19)), "somebody is there: it doesn't flicker")
        XCTAssertFalse(keeps(0.66, evidence(.unattended, seconds: 19)))
        XCTAssertFalse(keeps(0.76, evidence(.unattended, seconds: 19)))
        XCTAssertFalse(keeps(0.95, evidence(.unattended, seconds: 19, near: 5)), "far away")
        XCTAssertTrue(keeps(0.95, evidence(.unattended, seconds: 19)))
        // No voice left to compare, for example after the user took some of its turns out.
        XCTAssertFalse(AmbientSelfPolicy.retains(nil, profile: raj(), evidence: evidence(.unattended)))
        XCTAssertTrue(AmbientSelfPolicy.retains(nil, profile: raj(), evidence: evidence()))
    }

    func testUnattendedSpeechDoesNotInheritMe() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        var presence = AmbientUserPresence.active
        let c = controller { defer { presence = self.away }; return presence }
        // 5 s of me, then 14 s of a voice much like that speaker but only 0.58 like my profile.
        var doc = try commit(c, [spoken(voice(0.80), seconds: 5), spoken(voice(0.58))])
        for step in ["open", "closed"] {
            XCTAssertEqual(doc.speakers.map(\.isYou), [true, false], step)
            XCTAssertEqual(doc.speakers.first?.totalSpeakingSeconds ?? 0, 5, accuracy: 0.01, step)
            XCTAssertNil(doc.speakerSuggestions, step)
            if step == "open" { doc = try close(c) }
        }
    }

    func testMyOwnVoiceStillJoinsMeWhileUnattended() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        var presence = AmbientUserPresence.active
        let c = controller { defer { presence = self.away }; return presence }
        let doc = try commit(c, [spoken(voice(0.95)), spoken(voice(0.93))])
        XCTAssertEqual(doc.speakers.map(\.isYou), [true])
    }

    func testRollingOverlapNeedsTheSameEvidence() {
        func stitch(guarded: Set<String>, second: [Float]?) -> [String: String] {
            let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
            func doc(_ v: [Float]?, _ start: Double) -> MeetingTranscriptDocument {
                var d = spoken(v ?? [], seconds: 12)
                if v == nil { d.speakers[0].embedding = nil }
                d.segments[0].start = start
                d.segments[0].end = start + 12
                return d
            }
            st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 20, overlapPrefixSeconds: 0,
                           doc: doc(voice(1), 8))
            return st.ingestSlice(sliceIndex: 1, sliceStartSeconds: 10, sliceEndSeconds: 30, overlapPrefixSeconds: 10,
                                  doc: doc(second, 0), guardedIds: guarded)
        }
        XCTAssertEqual(stitch(guarded: [], second: voice(0.50)), ["SPEAKER_00": "SPEAKER_00"], "the ordinary rule")
        XCTAssertEqual(stitch(guarded: ["SPEAKER_00"], second: voice(0.50)), ["SPEAKER_00": "SPEAKER_01"])
        XCTAssertEqual(stitch(guarded: ["SPEAKER_00"], second: nil), ["SPEAKER_00": "SPEAKER_01"], "no voice, no proof")
        XCTAssertEqual(stitch(guarded: ["SPEAKER_00"], second: voice(0.80)), ["SPEAKER_00": "SPEAKER_00"])
    }

    /// Me at the Mac, then a voice 0.70 like me with nobody there: two speakers while the episode is open.
    private func meThenATelevision() throws -> AmbientRecordingController {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        var presence = AmbientUserPresence.active
        let c = controller { defer { presence = self.away }; return presence }
        XCTAssertEqual(try commit(c, [spoken(voice(1)), spoken(voice(0.70))]).speakers.map(\.isYou), [true, false])
        return c
    }

    func testTheClosingPassWouldFoldThoseTwoByItself() {
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
        for (i, v) in [voice(1), voice(0.70)].enumerated() {
            st.ingestSlice(sliceIndex: i, sliceStartSeconds: Double(i) * 20, sliceEndSeconds: Double(i + 1) * 20,
                           overlapPrefixSeconds: 0, doc: spoken(v), guardedIds: ["SPEAKER_00"])
        }
        XCTAssertEqual(st.lightConsolidate(), 0)
        XCTAssertEqual(st.retroactiveConsolidate { _, _ in false }, 0)
        XCTAssertEqual(st.retroactiveConsolidate(), 1, "so the next tests are about the policy")
    }

    func testClosingTheEpisodeDoesNotFoldATelevisionIntoMe() throws {
        for manual in [false, true] {
            let c = try meThenATelevision()
            if manual { try rename(c, "SPEAKER_00", "Raj", me: true) }
            let doc = try close(c)
            XCTAssertEqual(doc.speakers.map(\.isYou), [true, false], "manual: \(manual)")
            XCTAssertEqual(doc.speakers.map(\.totalSpeakingSeconds), [14, 14])
            try FileManager.default.removeItem(at: MeetingStore.sessionDirectory(id: doc.id, root: tmpRoot))
        }
    }

    func testClosingTheEpisodeKeepsTwoNamesTheUserGave() throws {
        let c = try meThenATelevision()
        try rename(c, "SPEAKER_00", "Asha")
        try rename(c, "SPEAKER_01", "Bishal")
        let doc = try close(c)
        XCTAssertEqual(names(doc), ["Asha", "Bishal"])
        XCTAssertEqual(doc.speakers.map(\.isYou), [false, false])
    }

    func testAnUnnamedVoiceNeverBridgesTwoNames() throws {
        // An unnamed voice between Asha and Bishal takes in Asha, name and all. It is Asha from
        // then on, so the very next merge must not take in Bishal too.
        let c = controller { .active }
        let off = (1 - Float(0.85 * 0.85)).squareRoot()
        let asha = vec([0.85, off]), middle = vec([1]), bishal = vec([0.85, -off])
        func slice(_ voices: [(id: String, voice: [Float], seconds: Double)]) -> MeetingTranscriptDocument {
            var out: MeetingTranscriptDocument?
            var at = 0.0
            for v in voices {
                var next = spoken(v.voice, seconds: v.seconds, id: v.id)
                next.segments[0].start = at
                next.segments[0].end = at + v.seconds
                at += v.seconds
                out?.speakers += next.speakers
                out?.segments += next.segments
                if out == nil { out = next }
            }
            return out!
        }
        let docs = [
            slice([("A", asha, 1), ("C", bishal, 1)]),
            slice([("A", asha, 1), ("M", middle, 14), ("C", bishal, 1)]),
        ]
        _ = try commit(c, [docs[0]])
        try rename(c, "SPEAKER_00", "Asha")
        try rename(c, "SPEAKER_01", "Bishal")
        c.sliceTranscriberOverride = { _, slice in docs[slice.index] }
        c.ingestSealedSliceForTesting(self.slice(1))
        XCTAssertTrue(c.waitUntilQuiescentForTesting(timeout: 30))
        XCTAssertEqual(try saved().speakers.count, 2, "the unnamed voice did join one of them")
        XCTAssertEqual(names(try saved()), ["Asha", "Bishal"])
        XCTAssertEqual(names(try close(c)), ["Asha", "Bishal"])
    }

    func testAFragmentHeardWhileAwayIsNotFoldedIntoMe() {
        func recovered(_ log: AmbientPresenceLog) -> Int {
            var doc = spoken(voice(1), seconds: 10)
            doc.isAmbient = true
            doc.ambientPresence = log
            doc.speakers[0].isYou = true
            doc.speakers.append(MeetingSpeaker(id: "SPEAKER_01", displayName: "Speaker 2"))
            doc.segments.append(MeetingSegment(
                speakerId: "SPEAKER_01", speakerLabel: "Speaker 2", start: 15, end: 16, text: "yes", channel: .mic))
            AmbientSpeakerCleanup.consolidateRecovered(&doc)
            return doc.speakers.count
        }
        XCTAssertEqual(recovered(.init()), 1, "the ordinary rule")
        XCTAssertEqual(recovered(.init(unattended: [[14.8, 30]])), 2)
    }

    // MARK: 9. Rejected guesses leave nothing behind

    private func store(_ doc: MeetingTranscriptDocument) throws -> URL {
        let created = try MeetingStore.createSession(
            title: "Ambient", captureMode: .singleMic, languageMode: .auto, root: tmpRoot)
        var doc = doc
        doc.id = created.id
        doc.isAmbient = true
        try MeetingStore.saveTranscript(doc, in: created.directory)
        return created.directory
    }

    func testARejectedGuessGivesBackThePlaceholderAndTeachesNothing() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        for original in ["Speaker 3", nil] {
            // As Ambient saves a guess: the assumed name everywhere it is shown.
            var doc = spoken(voice(0.48))
            doc.speakers[0].displayName = "Raj"
            doc.segments[0].speakerLabel = "Raj"
            doc.speakerRenames = ["SPEAKER_00": "Raj"]
            doc.speakerSuggestions = [
                "SPEAKER_00": .init(assumedName: "Raj", confidencePercent: 70, originalLabel: original)]
            let dir = try store(doc)
            MeetingStore.retroactivelyMatchSavedSessions(root: tmpRoot)
            let after = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
            let label = original ?? "Speaker 1"
            XCTAssertEqual(after.speakers.map(\.displayName), [label])
            XCTAssertEqual(after.segments.map(\.speakerLabel), [label])
            XCTAssertTrue(after.speakerRenames.isEmpty)
            XCTAssertNil(after.speakerSuggestions)
        }
        XCTAssertEqual(MeetingStore.backfillVoiceprintsFromLabeledSessions(root: tmpRoot), 0)
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: tmpRoot).first?.samples.count, 4)
    }

    func testOnlyWhatTheUserSaidAboutThisSpeakerIsLearned() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        var doc = spoken(voice(0.7))
        doc.speakers[0].isYou = true
        doc.speakers.append(MeetingSpeaker(id: "SPEAKER_01", displayName: "Speaker 2", embedding: voice(0.1, spare: 3)))
        doc.speakerRenames = ["SPEAKER_00": "Raj"]
        let dir = try store(doc)
        // Another speaker was called Raj for a moment, then marked unknown.
        try MeetingStore.appendManifestEvent(.speakerRenamed(speakerId: "SPEAKER_01", displayName: "Raj"), in: dir)
        XCTAssertEqual(MeetingStore.backfillVoiceprintsFromLabeledSessions(root: tmpRoot), 0)
        try MeetingStore.appendManifestEvent(.speakerMarkedUnknown(speakerId: "SPEAKER_01"), in: dir)
        XCTAssertEqual(MeetingStore.manualSpeakerNames(in: dir), [:])
        XCTAssertEqual(MeetingStore.backfillVoiceprintsFromLabeledSessions(root: tmpRoot), 0)
        // Renaming the whole profile is no statement about this speaker either.
        MeetingStore.propagateSpeakerProfileRename(from: "Raj", to: "Raj G", root: tmpRoot)
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.resolvedLabel(for: "SPEAKER_00"), "Raj G")
        XCTAssertEqual(MeetingStore.manualSpeakerNames(in: dir), [:])
    }

    // MARK: 10. A corrected "Me" is not me any more

    private func meAndVisitor(ambient: Bool = true) throws -> (id: String, dir: URL) {
        var doc = spoken(voice(0.7))
        doc.speakers[0].isYou = true
        doc.speakers[0].displayName = "Raj"
        doc.speakers.append(MeetingSpeaker(id: "SPEAKER_01", displayName: "Visitor", embedding: voice(0.1, spare: 3)))
        doc.speakerRenames = ["SPEAKER_00": "Raj", "SPEAKER_01": "Visitor"]
        let dir = try store(doc)
        if !ambient {
            var meeting = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
            meeting.isAmbient = false
            try MeetingStore.saveTranscript(meeting, in: dir)
        }
        return (dir.lastPathComponent, dir)
    }

    func testRenamingMeToAnExistingVisitorDoesNotMakeTheVisitorMe() throws {
        for (ambient, enrolled) in [(true, true), (true, false), (false, true), (false, false)] {
            SpeakerVoiceprintStore.save(enrolled ? [raj()] : [], root: tmpRoot)
            for me in [false, true] {
                let why = "ambient=\(ambient) enrolled=\(enrolled) me=\(me)"
                let (id, dir) = try meAndVisitor(ambient: ambient)
                let merged = try XCTUnwrap(MeetingStore.renameSpeaker(
                    id: id, speakerId: "SPEAKER_00", displayName: "Visitor", markAsSelf: me,
                    enrollVoiceprint: false, root: tmpRoot))
                for doc in [merged, try XCTUnwrap(MeetingStore.loadTranscript(in: dir))] {
                    XCTAssertEqual(doc.speakers.map(\.id), ["SPEAKER_01"], why)
                    XCTAssertEqual(doc.speakers.map(\.isYou), [me], why)
                    XCTAssertEqual(doc.resolvedLabel(for: "SPEAKER_01"), "Visitor", why)
                }
            }
        }
    }

    func testFoldingAVoiceIntoMeKeepsMe() throws {
        for enrolled in [true, false] {
            SpeakerVoiceprintStore.save(enrolled ? [raj()] : [], root: tmpRoot)
            let (id, _) = try meAndVisitor()
            let doc = try XCTUnwrap(MeetingStore.renameSpeaker(
                id: id, speakerId: "SPEAKER_01", displayName: "Raj", enrollVoiceprint: false, root: tmpRoot))
            XCTAssertEqual(doc.speakers.map(\.id), ["SPEAKER_00"])
            XCTAssertEqual(doc.speakers.map(\.isYou), [true])
        }
    }

    func testMyMicrophoneUnderMyOwnNameStaysMeThroughAMerge() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        var call = spoken(voice(0.9), id: "YOU")
        call.speakers.append(MeetingSpeaker(id: "SPEAKER_01", displayName: "Raj"))
        let dir = try store(call)
        let doc = try MeetingStore.renameSpeaker(
            id: dir.lastPathComponent, speakerId: "YOU", displayName: "Raj", enrollVoiceprint: false, root: tmpRoot)
        XCTAssertEqual(doc?.speakers.map(\.id), ["SPEAKER_01"])
        XCTAssertEqual(doc?.speakers.map(\.isYou), [true])
    }

    /// In a call the microphone channel is you under any name, so whoever it is merged with is you
    /// too, with and without a Voice ID, whichever of the two survives. Ambient has no such channel.
    func testACallsMicrophoneStaysMeWhenMergedIntoAnExistingName() throws {
        for (ambient, enrolled) in [(false, true), (false, false), (true, true), (true, false)] {
            SpeakerVoiceprintStore.save(enrolled ? [raj()] : [], root: tmpRoot)
            for source in ["YOU", "SPEAKER_01"] {
                let target = source == "YOU" ? "SPEAKER_01" : "YOU"
                let why = "ambient=\(ambient) enrolled=\(enrolled) source=\(source)"
                var call = twoChannelDoc()
                call.speakers = [
                    MeetingSpeaker(id: "YOU", displayName: "You", isYou: true),
                    MeetingSpeaker(id: "SPEAKER_01", displayName: "Speaker 1"),
                ]
                call.speakerRenames = [target: "Raj Gupta"]
                let dir = try store(call)
                var saved = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
                saved.isAmbient = ambient
                try MeetingStore.saveTranscript(saved, in: dir)
                let merged = try XCTUnwrap(MeetingStore.renameSpeaker(
                    id: saved.id, speakerId: source, displayName: "Raj Gupta", markAsSelf: false,
                    enrollVoiceprint: false, root: tmpRoot))
                for doc in [merged, try XCTUnwrap(MeetingStore.loadTranscript(in: dir))] {
                    XCTAssertEqual(doc.speakers.map(\.id), [target], why)
                    // Folding a voice into the speaker already marked as you never unmarks them.
                    XCTAssertEqual(doc.speakers.map(\.isYou), [!ambient || target == "YOU"], why)
                }
            }
        }
    }

    func testRenamingMeToANewNameTakesTheMarkAway() throws {
        for (ambient, enrolled) in [(true, true), (true, false), (false, true)] {
            SpeakerVoiceprintStore.save(enrolled ? [raj()] : [], root: tmpRoot)
            let (id, dir) = try meAndVisitor(ambient: ambient)
            _ = try MeetingStore.renameSpeaker(
                id: id, speakerId: "SPEAKER_00", displayName: "Bishal", enrollVoiceprint: false, root: tmpRoot)
            XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.speakers.map(\.isYou), [false, false], "\(ambient) \(enrolled)")
        }
        // In a call the microphone channel is you, whatever you call yourself.
        var call = twoChannelDoc()
        call.speakers = [MeetingSpeaker(id: "YOU", displayName: "You", isYou: true)]
        let dir = try store(call)
        var saved = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        saved.isAmbient = false
        try MeetingStore.saveTranscript(saved, in: dir)
        let named = try MeetingStore.renameSpeaker(
            id: saved.id, speakerId: "YOU", displayName: "Raj Gupta", enrollVoiceprint: false, root: tmpRoot)
        XCTAssertEqual(named?.speakers.map(\.isYou), [true])
    }

    func testMarkingMeUnknownTakesTheMarkAway() throws {
        let (_, dir) = try meAndVisitor()
        XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.speakers.map(\.isYou), [true, false])
        MeetingStore.markSpeakerUnknown(speakerId: "SPEAKER_00", in: dir)
        let doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakers.map(\.isYou), [false, false])
        XCTAssertTrue(MeetingSpeaker.isUnnamedLabel(doc.resolvedLabel(for: "SPEAKER_00")))
        XCTAssertTrue(doc.isMarkedUnknown("SPEAKER_00"))
    }

    /// The same corrections while the episode is still open, with and without a Voice ID.
    func testCorrectingMeInAnOpenEpisode() throws {
        for (enrolled, how) in [(true, "merge"), (false, "merge"), (true, "rename"), (false, "rename"), (true, "unknown"), (false, "unknown")] {
            let why = "enrolled=\(enrolled) \(how)"
            try tearDownWithError()
            try setUpWithError()
            SpeakerVoiceprintStore.save(enrolled ? [raj()] : [], root: tmpRoot)
            let c = controller { .active }
            var two = spoken(voice(0.9))
            two.speakers.append(MeetingSpeaker(
                id: "SPEAKER_01", displayName: "Speaker 2", totalSpeakingSeconds: 8, embedding: voice(0.0, spare: 3)))
            two.segments[0].end = 10
            two.segments.append(MeetingSegment(
                speakerId: "SPEAKER_01", speakerLabel: "Speaker 2", start: 11, end: 19,
                text: "somebody else says enough words here", channel: .mic))
            XCTAssertEqual(try commit(c, [two]).speakers.count, 2, why)
            try rename(c, "SPEAKER_00", "Raj", me: true)
            try rename(c, "SPEAKER_01", "Visitor")
            XCTAssertEqual(try saved().speakers.filter(\.isYou).map(\.id), ["SPEAKER_00"], why)
            switch how {
            case "merge": try rename(c, "SPEAKER_00", "Visitor")
            case "rename": try rename(c, "SPEAKER_00", "Bishal")
            default:
                let done = expectation(description: why)
                c.markSpeakerUnknown(sessionId: try saved().id, speakerId: "SPEAKER_00") { _ in done.fulfill() }
                wait(for: [done], timeout: 10)
            }
            XCTAssertEqual(try saved().speakers.count, how == "merge" ? 1 : 2, why)
            XCTAssertFalse(try saved().speakers.contains(where: \.isYou), why)
            XCTAssertFalse(try close(c).speakers.contains(where: \.isYou), "\(why), closed")
        }
    }

    func testMarkingASplitOffTurnUnknownWorksWhileTheEpisodeIsOpen() throws {
        SpeakerVoiceprintStore.save([raj()], root: tmpRoot)
        let c = controller { .active }
        var two = spoken(voice(0.1, spare: 3), seconds: 6)
        two.segments.append(MeetingSegment(
            speakerId: "SPEAKER_00", speakerLabel: "Speaker 1", start: 11.5, end: 18,
            text: "a second turn with enough words", channel: .mic))
        let doc = try commit(c, [two])
        let dir = MeetingStore.sessionDirectory(id: doc.id, root: tmpRoot)
        let split = try MeetingStore.excludeSpeakerTurns(
            .init(excluded: [try XCTUnwrap(doc.segments.last?.id)]), speakerID: "SPEAKER_00", in: dir)
        let turn = try XCTUnwrap(split.speakers.first { $0.id.hasPrefix("UNKNOWN-") }).id
        try rename(c, turn, "Raj", me: true)
        XCTAssertEqual(try saved().speakers.filter(\.isYou).map(\.id), [turn])
        let done = expectation(description: "unknown")
        c.markSpeakerUnknown(sessionId: doc.id, speakerId: turn) { _ in done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertFalse(try saved().speakers.contains(where: \.isYou))
        XCTAssertFalse(try close(c).speakers.contains(where: \.isYou))
    }

    // MARK: 11. Logs, broken vectors, timings

    func testLogsNeverNameAnybody() throws {
        let match = SpeakerVoiceprintStore.DetailedMatch(
            confident: ["S0": "Raj"],
            unsure: ["S1": .init(assumedName: "Priya", confidencePercent: 80, runnerUpName: "Bishal", runnerUpPercent: 60),
                     "S2": .init(assumedName: "Asha", confidencePercent: 65)])
        XCTAssertEqual(match.logSummary, "confirmed=1 likely=1 possible=1")
        XCTAssertNil(SpeakerVoiceprintStore.DetailedMatch().logSummary)

        let priya = Entry(name: "Priya", samples: [.init(label: "p", embedding: voice(0.60, spare: 2))])
        let raj = raj()
        for sample in [voice(0.62, spare: 2), voice(0.2)] {
            let reason = try XCTUnwrap(SpeakerVoiceprintStore.outlierRejectionReason(sample, profile: raj, among: [raj, priya]))
            XCTAssertFalse(reason.contains("Raj") || reason.contains("Priya"), reason)
        }
    }

    func testAVectorWithANonFiniteValueIsNoVoiceAtAll() {
        for bad: Float in [.nan, .infinity, -.infinity] {
            XCTAssertEqual(SpeakerVoiceprintStore.normalize([1, bad]), [])
            XCTAssertNil(SpeakerVoiceprintStore.unit([1, bad]))
            XCTAssertEqual(SpeakerVoiceprintStore.cosine([1, bad], [1, 0]), -1)
            var broken = voice(1)
            broken[5] = bad
            XCTAssertTrue(match(broken, [raj()], evidence()).isEmpty)
            XCTAssertFalse(AmbientSelfPolicy.retains(broken, profile: raj(), evidence: evidence()))
            XCTAssertTrue(SpeakerVoiceprintStore.matchDetailed(embeddings: ["S": broken], against: [raj()]).isEmpty)

            // It never becomes, or wipes out, a speaker's voice in an episode.
            let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
            st.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 20, overlapPrefixSeconds: 0, doc: spoken(voice(1)))
            st.ingestSlice(sliceIndex: 1, sliceStartSeconds: 60, sliceEndSeconds: 80, overlapPrefixSeconds: 0, doc: spoken(broken),
                           auxEmbeddings: ["SPEAKER_00": [1, bad]])
            XCTAssertEqual(st.canonical["SPEAKER_00"]?.centroid, voice(1))
            XCTAssertEqual(st.canonical.count, 2)
            XCTAssertNil(st.canonical["SPEAKER_01"]?.centroid)
            XCTAssertNil(st.canonical["SPEAKER_01"]?.auxCentroid)
        }
        XCTAssertEqual(SpeakerVoiceprintStore.normalize([.greatestFiniteMagnitude, .greatestFiniteMagnitude]), [])
        // Padding after the 256 real values is still cut off first.
        XCTAssertEqual(SpeakerVoiceprintStore.normalize([1] + [Float](repeating: 0, count: 255) + [Float](repeating: .nan, count: 256)).count, 256)
    }

    func testTheRoomsOwnDiarizationIsTimed() async {
        let words = [MeetingWord(text: "hello", start: 0.2, end: 0.6, confidence: 1, speakerId: "YOU", channel: .mic)]
        let matrix = SpeakerProbabilityMatrix.fromSegments([("SPEAKER_00", 0, 2)])
        let told = await MeetingFinalizer.identifyRoomVoices(
            words: words, mic: [Float](repeating: 0.1, count: 32_000), regions: [.init(startSeconds: 0, endSeconds: 1)],
            micMapper: MeetingTimelineMapper(anchors: []), options: .init()
        ) { audio, options in
            XCTAssertEqual(audio.filter { $0 != 0 }.count, 16_000, "only what the bleed gate kept")
            return MeetingDiarizationOutput(
                engine: options.diarizerEngine, segments: [], matrix: matrix, speakerEmbeddings: [:], processingSeconds: 2.5)
        }
        XCTAssertEqual(told.seconds, 2.5)
        XCTAssertEqual(told.words.map(\.speakerId), ["MIC_00"])
    }
}
