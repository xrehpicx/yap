import Foundation
import XCTest

@testable import yap_helper

/// Ambient ASR parity, name calls, the diarization guard and speaker adaptation.
final class AmbientForensicFixesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-amb-forensic-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    private func words(_ text: String, start: Double, end: Double, speaker: String, confidence: Float = 0.95) -> [MeetingWord] {
        let parts = text.split(separator: " ").map(String.init)
        let step = (end - start) / Double(max(1, parts.count))
        return parts.enumerated().map { i, w in
            MeetingWord(text: w, start: start + Double(i) * step, end: start + Double(i + 1) * step,
                        confidence: confidence, speakerId: speaker)
        }
    }

    private func turn(
        _ speaker: String, _ start: Double, _ end: Double, _ text: String, id: String = UUID().uuidString,
        confidence: Float = 0.95
    ) -> MeetingSegment {
        MeetingSegment(id: id, speakerId: speaker, start: start, end: end, text: text,
                       words: words(text, start: start, end: end, speaker: speaker, confidence: confidence), channel: .mic)
    }

    private func document(_ segments: [MeetingSegment], id: String = "slice", voices: [String: [Float]] = [:],
                          posterior: [String: Float] = [:]) -> MeetingTranscriptDocument {
        let ids = Array(Set(segments.map(\.speakerId))).sorted()
        var speakers = ids.map { id in
            MeetingSpeaker(
                id: id, displayName: id,
                totalSpeakingSeconds: segments.filter { $0.speakerId == id }.reduce(0) { $0 + $1.end - $1.start },
                embedding: voices[id])
        }
        for i in speakers.indices { speakers[i].diarizerConfidence = posterior[speakers[i].id] }
        return MeetingTranscriptDocument(id: id, title: "T", createdAt: "2026-12-23T10:00:00Z", captureMode: .singleMic,
                                         speakers: speakers, segments: segments)
    }

    /// A unit vector of its own in 64 dimensions.
    private func axis(_ i: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 64)
        v[i] = 1
        return v
    }

    private func near(_ base: Int, _ other: Int, cosine: Float) -> [Float] {
        var v = axis(base)
        v[base] = cosine
        v[other] = (1 - cosine * cosine).squareRoot()
        return v
    }

    private func wav(seconds: Double) throws -> URL {
        let url = root.appendingPathComponent("\(UUID().uuidString).wav")
        let file = try PCM16WAVFile(creating: url)
        // A second of quiet room, then a tone.
        file.closeAfter {
            try? file.append(floats: (0..<16_000).map { _ in Float.random(in: -0.001...0.001) })
            try? file.append(floats: (0..<Int((seconds - 1) * 16_000)).map { 0.2 * sinf(2 * .pi * 220 * Float($0) / 16_000) })
        }
        return url
    }

    // MARK: 1. ASR parity

    func testWorkerUsesTheUsersEnhancementsAndStaysOffTheNeuralEngine() {
        var config = Config()
        config.meetingDenoiseBeforeTranscribe = true
        config.meetingMusicSuppression = true
        var options = AmbientFinalizeWorker.options(from: config)
        XCTAssertTrue(options.denoiseBeforeTranscribe)
        XCTAssertTrue(options.suppressMusic)
        XCTAssertTrue(options.quietKeystrokes)
        XCTAssertTrue(options.micIsRoom)
        XCTAssertEqual(options.computeUnits, .cpuAndGPU)
        XCTAssertFalse(options.enableBoundedSlicing)

        config.meetingDenoiseBeforeTranscribe = false
        options = AmbientFinalizeWorker.options(from: config)
        XCTAssertFalse(options.denoiseBeforeTranscribe)
    }

    func testWorkerCleansAudioFormatsTextAndTimesItsPhases() async throws {
        var config = Config()
        config.meetingMusicSuppression = false
        let request = AmbientFinalizeWorker.Request(
            sessionDir: root.path, sliceIndex: 3, startSeconds: 60, endSeconds: 66, overlapPrefixSeconds: 0,
            micPath: try wav(seconds: 6).path, sysPath: nil, isDualChannel: false)
        let heard = document([turn("S0", 1, 6, "um we think the the build is at 5 not 6")])
        let doc = try await AmbientFinalizeWorker.finalize(
            request, config: config,
            transcriber: { _, mic, sys, options in
                XCTAssertTrue(options.denoiseBeforeTranscribe)
                XCTAssertNil(sys)
                XCTAssertLessThan(mic.map(abs).max() ?? 1, 0.15, "the models hear the cleaned audio")
                var doc = heard
                doc.metrics.asrSeconds = 1.5
                doc.metrics.diarizationSeconds = 0.5
                return doc
            },
            denoiser: { mic, sys, _ in (mic.map { $0 * 0.5 }, sys) }, useModels: false)

        XCTAssertEqual(doc.segments[0].text, "we think the build is at 5 not 6")
        XCTAssertEqual(doc.segments[0].words.map(\.text).joined(separator: " "), doc.segments[0].text)
        let slice = try XCTUnwrap(doc.ambientDiagnostics?.slices.first)
        XCTAssertEqual(slice.denoise, .applied)
        XCTAssertEqual(slice.sliceIndex, 3)
        XCTAssertEqual(slice.asrSeconds, 1.5)
        XCTAssertEqual(slice.diarizationSeconds, 0.5)
        XCTAssertNotEqual(slice.rawTranscriptHash, slice.finalTranscriptHash)
        XCTAssertEqual(slice.rawTranscriptHash, AmbientTextFormatter.transcriptHash(heard.segments))
        XCTAssertGreaterThan(slice.inputRMS, slice.preparedRMS)
        XCTAssertGreaterThan(slice.estimatedSNRdB, 20)
        XCTAssertEqual(slice.activeSpeechSeconds, 5, accuracy: 0.01)
        XCTAssertEqual(slice.fillersBySpeaker, ["S0": ["um": 1]])
    }

    func testDenoiseOutcomeSaysWhyItWasNotApplied() async {
        var options = MeetingFinalizer.Options()
        let audio = [Float](repeating: 0.1, count: 16_000)
        var out = await MeetingFinalizer.prepareReporting(mic: audio, sys: [], dualChannel: false, options: options)
        XCTAssertEqual(out.denoise, .skippedOff)
        options.denoiseBeforeTranscribe = true
        out = await MeetingFinalizer.prepareReporting(
            mic: audio, sys: [], dualChannel: false, options: options, denoiser: { _, _, _ in nil })
        XCTAssertEqual(out.denoise, .failed)
        XCTAssertEqual(out.mic, audio, "the raw audio is heard instead")
    }

    func testFormatterNeverLosesNumbersNegationsOrMeaning() {
        for (heard, want) in [
            ("um I think it's fine", "I think it's fine"),
            ("we we should go", "we should go"),
        ] {
            XCTAssertEqual(AmbientTextFormatter.clean(heard, useModels: false).text, want)
        }
        // Dictation would keep only the correction. A record of a conversation keeps both.
        for heard in ["let's meet at 3, wait no, 4", "send it Tuesday, scratch that, send it Wednesday"] {
            let result = AmbientTextFormatter.clean(heard, useModels: false).text.lowercased()
            for word in ["3", "4", "tuesday", "wednesday"] where heard.lowercased().contains(word) {
                XCTAssertTrue(result.contains(word), "\(word) in \(result)")
            }
        }
        XCTAssertTrue(AmbientTextFormatter.clean("is that a question mark or not", useModels: false).text.contains("question mark"))
        XCTAssertFalse(AmbientTextFormatter.clean("first we ship second we rest third we plan", useModels: false).text.contains("\n"))

        XCTAssertFalse(AmbientTextFormatter.preservesContent(from: "do not ship it", to: "ship it"))
        XCTAssertFalse(AmbientTextFormatter.preservesContent(from: "it costs 50 dollars", to: "it costs dollars"))
        XCTAssertFalse(AmbientTextFormatter.preservesContent(from: "call Priya", to: "call"))
        XCTAssertFalse(AmbientTextFormatter.preservesContent(from: "ship it", to: "ship it tomorrow"))
        XCTAssertTrue(AmbientTextFormatter.preservesContent(from: "use open router", to: "use OpenRouter"))
        XCTAssertTrue(AmbientTextFormatter.preservesContent(from: "about twenty five people", to: "about 25 people"))
    }

    // MARK: 2. Name calls

    func testMisheardNamesAreRecognizedAndOrdinaryWordsAreNot() {
        for text in ["Hey Rodge, can you look at this?", "Raju, come here", "hey Raaj are you there", "Yo Raj"] {
            XCTAssertTrue(AmbientRoomAwareness.textCallsName(text, names: ["raj"]), text)
        }
        for text in ["Hey Roger, can you look", "Hey Ravi, are you free", "what a rage, honestly", "Hey ridge", "hey garage"] {
            XCTAssertFalse(AmbientRoomAwareness.textCallsName(text, names: ["raj"]), text)
        }
        XCTAssertTrue(AmbientRoomAwareness.textCallsName("Hey Myank, quick one", names: ["mayank"]))
        XCTAssertTrue(AmbientRoomAwareness.textCallsName("Hey Raj, quick one", names: ["Raj Sharma"]), "given name alone")
        // Raju is somebody else here.
        let targets = AmbientNameCallout.targets(for: ["raj"], others: ["Raju"])
        XCTAssertFalse(targets[0].aliases.contains("raju"))
    }

    func testCallingSomebodyIsToldFromTalkingAboutThem() {
        let names = ["raj"]
        for text in [
            "Raj said it was fine", "tell Raj that we're late", "Raj's laptop is here", "Raj and Priya went home",
            "I think Raj is coming", "so then Raj came over", "Raj, who runs infra, agreed", "Mayank, Raj, and Priya are coming",
            "Raj did it yesterday",
        ] {
            XCTAssertFalse(AmbientRoomAwareness.textCallsName(text, names: names), text)
        }
        for text in [
            "Hey Raj, tell them", "Raj, can you", "so Raj what do you think", "Raj did you see this", "can you help me Raj",
            "okay Raj let's go", "Raj?",
        ] {
            XCTAssertTrue(AmbientRoomAwareness.textCallsName(text, names: names), text)
        }
        XCTAssertFalse(AmbientRoomAwareness.textCallsName("tell Rodge that we're late", names: names))
    }

    func testEveryNewTurnIsLookedAtNotJustTheLastSix() {
        let awareness = AmbientRoomAwareness()
        var segments = [turn("S1", 0, 3, "Hey Raj, can you check this?", id: "call")]
        for i in 1...12 { segments.append(turn("S1", Double(i) * 5, Double(i) * 5 + 3, "and then we moved on", id: "t\(i)")) }
        let doc = document(segments, id: "ep")
        let alerts = awareness.nameCalls(in: doc, targetNames: ["Raj"])
        XCTAssertEqual(alerts.map(\.timestampSeconds), [0])
        XCTAssertTrue(awareness.nameCalls(in: doc, targetNames: ["Raj"]).isEmpty, "each turn is judged once")
        XCTAssertEqual(awareness.nameCalloutCounters.literalHit, 1)
    }

    func testCooldownIsPerNameAndFollowsTheConversation() {
        let awareness = AmbientRoomAwareness()
        let doc = document([
            turn("S1", 0, 2, "Hey Raj, are you there?"),
            turn("S1", 10, 12, "Raj, hello?"),
            turn("S1", 12, 14, "Hey Boss, one second"),
            turn("S2", 300, 302, "Raj, can you send the deck?"),
            turn("S2", 310, 312, "I told Raj already"),
        ], id: "ep")
        let alerts = awareness.nameCalls(in: doc, targetNames: ["Raj, boss"])
        XCTAssertEqual(alerts.map(\.timestampSeconds), [0, 12, 300], "one slice, three calls")
        let counters = awareness.nameCalloutCounters
        XCTAssertEqual(counters.literalHit, 3)
        XCTAssertEqual(counters.cooldownSuppressed, 1)
        XCTAssertEqual(counters.rejectedThirdPerson, 1)
    }

    func testDoubtfulNameCountsOnceItIsCalledAgain() {
        let targets = AmbientNameCallout.targets(for: ["raj"])
        // "rage" is a word. Barely made out and called like a name, it is a maybe.
        let words = [MeetingWord(text: "Hey", start: 0, end: 0.2), MeetingWord(text: "rage,", start: 0.2, end: 0.5, confidence: 0.3)]
        let hit = AmbientNameCallout.hits(in: "Hey rage,", words: words, targets: targets).first
        XCTAssertEqual(hit?.match, .doubtful)

        func unsure(_ start: Double, _ id: String) -> MeetingSegment {
            turn("S1", start, start + 1, "Hey rage", id: id, confidence: 0.3)
        }
        let awareness = AmbientRoomAwareness()
        XCTAssertTrue(awareness.nameCalls(in: document([unsure(0, "a")], id: "ep"), targetNames: ["Raj"]).isEmpty)
        XCTAssertEqual(awareness.nameCalloutCounters.lowConfidenceCandidate, 1)
        let again = document([unsure(0, "a"), unsure(8, "b")], id: "ep")
        XCTAssertEqual(awareness.nameCalls(in: again, targetNames: ["Raj"]).count, 1)
        XCTAssertEqual(awareness.nameCalloutCounters.retryConfirmedHit, 1)
    }

    func testTurnsFromBeforeAlertsWereSwitchedOnAreLeftAlone() {
        let doc = document([turn("S1", 0, 2, "Hey Raj, you there?"), turn("S1", 900, 902, "Hey Raj, lunch?")], id: "ep")
        XCTAssertEqual(
            AmbientRoomAwareness().nameCalls(in: doc, targetNames: ["Raj"], since: 800).map(\.timestampSeconds), [900])
    }

    // MARK: 3. Diarization guard

    /// Two people talking for four slices, and seven bursts of noise in each, all with a voiceprint.
    private func noisyEpisode() -> CrossSliceSpeakerStitcher {
        let st = CrossSliceSpeakerStitcher(stableSpeakerLabels: true, quarantinesFragments: true)
        var noise = 10
        for slice in 0..<4 {
            var segments: [MeetingSegment] = []
            var voices: [String: [Float]] = ["A": axis(0), "B": axis(1)]
            for i in 0..<4 {
                segments.append(turn("A", Double(i) * 20, Double(i) * 20 + 6, "we should look at the plan again"))
                segments.append(turn("B", Double(i) * 20 + 7, Double(i) * 20 + 12, "yes and the budget too"))
            }
            for i in 0..<7 {
                segments.append(turn("N\(i)", Double(i) * 10 + 13.2, Double(i) * 10 + 14.9, "mhm okay"))
                voices["N\(i)"] = axis(noise)
                noise += 1
            }
            st.ingestSlice(
                sliceIndex: slice, sliceStartSeconds: Double(slice) * 100, sliceEndSeconds: Double(slice) * 100 + 90,
                overlapPrefixSeconds: 0, doc: document(segments.sorted { $0.start < $1.start }, voices: voices))
        }
        return st
    }

    private func build(_ st: CrossSliceSpeakerStitcher, _ context: AmbientDiarizationContext? = .init()) -> MeetingTranscriptDocument {
        st.buildDocument(id: "e", title: "t", createdAt: "", endedAt: nil, captureMode: .singleMic, languageMode: .auto,
                         durationSeconds: 0, asrEngine: "", diarizerEngine: "", processingSeconds: 0, isAmbient: true,
                         diarization: context)
    }

    func testThirtyVoicesOfNoiseDoNotBecomeThirtySpeakers() {
        let st = noisyEpisode()
        XCTAssertGreaterThanOrEqual(build(st, nil).speakers.count, 30, "what used to be shown")
        let doc = build(st)
        XCTAssertEqual(doc.metrics.speakerCount, 2)
        XCTAssertEqual(doc.visibleSpeakerCount, 2)
        XCTAssertEqual(doc.speakers.map(\.displayName).sorted(), ["Speaker 1", "Speaker 2", "Unknown"])
        XCTAssertNil(doc.speakers.first { $0.id == AmbientDiarizationGuard.unknownSpeakerId }?.embedding)
        XCTAssertEqual(doc.segments.count, st.committedSegments.count, "every word is still there")
        XCTAssertEqual(doc.ambientDiagnostics?.quarantined["tooShort"], 28)
        XCTAssertEqual(MeetingStore.summaryRecord(for: doc, directoryPath: root.path).speakerCount, 2)
        XCTAssertFalse(MeetingStore.summaryRecord(for: doc, directoryPath: root.path).speakerNames.contains("Unknown"))
    }

    func testGuardRules() {
        typealias E = AmbientDiarizationGuard.Evidence
        let host = E(id: "H", cleanSeconds: 60, turns: 10, voice: axis(0))
        let guest = E(id: "G", cleanSeconds: 30, turns: 5, voice: axis(1))
        func shown(_ e: E) -> Bool { AmbientDiarizationGuard.decide([host, guest, e]).visible.contains("X") }
        XCTAssertFalse(shown(E(id: "X", cleanSeconds: 1.9, turns: 4)), "under 2 s")
        XCTAssertFalse(shown(E(id: "X", cleanSeconds: 4, turns: 1)), "said one short thing")
        XCTAssertFalse(shown(E(id: "X", cleanSeconds: 9, turns: 4, posterior: 0.3)), "the diarizer was guessing")
        XCTAssertFalse(shown(E(id: "X", cleanSeconds: 9, turns: 4, farFieldRatio: 0.9)), "from across the room")
        XCTAssertTrue(shown(E(id: "X", cleanSeconds: 9, turns: 1)), "one long clean turn is a person")
        XCTAssertTrue(shown(E(id: "X", cleanSeconds: 4.5, turns: 2)))
        XCTAssertTrue(shown(E(id: "X", cleanSeconds: 3.5, turns: 2, slices: 2)), "found again in another slice")
        XCTAssertTrue(shown(E(id: "X", cleanSeconds: 0.8, turns: 1, isProtected: true)), "the user named them")

        // It joins somebody only by voice, and nobody when it could be either.
        let like = AmbientDiarizationGuard.decide([host, guest, E(id: "X", cleanSeconds: 1, turns: 1, voice: near(0, 5, cosine: 0.7))])
        XCTAssertEqual(like.folds, ["X": "H"])
        let either = AmbientDiarizationGuard.decide([host, guest, E(id: "X", cleanSeconds: 1, turns: 1, voice: near(0, 1, cosine: 0.7))])
        XCTAssertEqual(either.unknown, ["X"])

        // A short exchange between two people stays one, and somebody alone is not "Unknown".
        let hello = AmbientDiarizationGuard.decide([E(id: "A", cleanSeconds: 3, turns: 1), E(id: "B", cleanSeconds: 2.5, turns: 1)])
        XCTAssertEqual(hello.visible, ["A", "B"])
        XCTAssertEqual(AmbientDiarizationGuard.decide([E(id: "A", cleanSeconds: 0.9, turns: 1)]).visible, ["A"])
        // Fragments do not make room for more fragments.
        XCTAssertEqual(AmbientDiarizationGuard.decide((0..<10).map { E(id: "\($0)", cleanSeconds: 3, turns: 1) }).visible.count, 2)
    }

    func testAQuarantinedVoiceIsShownOnceThereIsMoreOfIt() {
        let st = noisyEpisode()
        XCTAssertEqual(build(st).visibleSpeakerCount, 2)
        st.ingestSlice(
            sliceIndex: 9, sliceStartSeconds: 900, sliceEndSeconds: 960, overlapPrefixSeconds: 0,
            doc: document([turn("C", 0, 8, "sorry I am late everybody"), turn("C", 12, 20, "what did I miss so far")],
                          voices: ["C": axis(10)]))
        let doc = build(st)
        XCTAssertEqual(doc.visibleSpeakerCount, 3)
        XCTAssertTrue(doc.speakers.contains { $0.displayName == "Speaker 3" }, "numbers have no gaps")
        XCTAssertEqual(doc.segments.first { $0.speakerId == doc.speakers.first { $0.displayName == "Speaker 3" }?.id }?.start ?? 0,
                       13.2, accuracy: 0.1, "their first words are theirs again")
    }

    func testWholeEpisodePassJoinsSpeakersHeardAsOneVoice() {
        func window(_ i: Int, _ start: Double, _ end: Double, _ voices: [(String, [[Double]], [Float]?)]) -> AmbientEpisodeDiarizer.WindowVoices {
            .init(index: i, start: start, end: end, voices: voices.map { (id: $0.0, spans: $0.1, embedding: $0.2) })
        }
        // S0 of the second window is S1 of the first: they talk at the same moments of the overlap.
        let clusters = AmbientEpisodeDiarizer.cluster([
            window(0, 0, 100, [("S0", [[0, 40]], axis(0)), ("S1", [[50, 70], [75, 95]], axis(1))]),
            window(1, 70, 170, [("S0", [[75, 95], [100, 120]], axis(1)), ("S1", [[130, 150]], axis(2))]),
            window(2, 140, 240, [("S0", [[200, 230]], axis(0))]),
        ], channel: .room)
        XCTAssertEqual(clusters.count, 3, "0 and 2 of the first voice are far apart, and still one")
        XCTAssertEqual(clusters.first { $0.spans.first == [0, 40] }?.spans.last, [200, 230])

        let segments = [turn("A", 0, 40, "x"), turn("B", 200, 230, "y"), turn("C", 50, 70, "z")]
        let diarization = AmbientEpisodeDiarization(clusters: clusters)
        let merges = AmbientEpisodeDiarizer.merges(segments: segments, voices: [:], diarization: diarization)
        XCTAssertEqual(merges.map(\.drop), ["B"])
        XCTAssertEqual(merges.map(\.keep), ["A"])
        XCTAssertTrue(AmbientEpisodeDiarizer.merges(
            segments: segments, voices: ["A": axis(0), "B": axis(5)], diarization: diarization).isEmpty,
            "two long, unlike voices are two people whatever one pass says")

        let windows = AmbientEpisodeDiarizer.planWindows(totalSeconds: 3 * 3600)
        XCTAssertTrue(windows.allSatisfy { $0.end - $0.start <= 1_500 })
        XCTAssertTrue(zip(windows, windows.dropFirst()).allSatisfy { $0.end - $1.start == 30 })
        XCTAssertEqual(windows.last?.end, 3 * 3600)
    }

    func testClosingAnEpisodeRunsTheWholeEpisodePassAndSavesTimings() throws {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: DispatchQueue(label: "forensic-finalize"),
            storage: .init(meetingsRoot: root, cuesURL: root.appendingPathComponent("cues.json"),
                           loopsURL: root.appendingPathComponent("loops.json"),
                           mediaRoot: root.appendingPathComponent("media"), homeCoversDir: root.appendingPathComponent("covers"),
                           agentContextURL: root.appendingPathComponent("recent.md"),
                           attachmentsRoot: root.appendingPathComponent("attachments")))
        var config = Config()
        config.ambientEnabled = true
        config.ambientDeferOnBatteryThermal = false
        config.meetingStorageBudgetGB = 50
        controller.applyConfig(config)
        // Too unlike for the stitcher, and not so unlike that they must be two people.
        let split = near(0, 20, cosine: 0.45)
        controller.sliceTranscriberOverride = { [self] request, _ in
            // One person, heard as two voices in two slices.
            var doc = document([turn("S0", 1, 12, "let us go over the plan"), turn("S0", 14, 28, "and then the budget")],
                               voices: ["S0": request.sliceIndex == 0 ? axis(0) : split])
            doc.metrics.asrSeconds = 2
            doc.metrics.diarizationSeconds = 1
            return doc
        }
        var passes = 0
        controller.episodeDiarizerOverride = { _ in
            passes += 1
            return AmbientEpisodeDiarization(
                clusters: [.init(id: "room-0", channel: .room, spans: [[0, 60]], embedding: nil)], windows: 1, processingSeconds: 4)
        }
        for index in 0..<2 {
            let start = Double(index) * 30
            controller.ingestSealedSliceForTesting(SealedAudioSlice(
                index: index, episodeIndex: 0, startSeconds: start, endSeconds: start + 30, overlapPrefixSeconds: 0,
                trigger: .silence, confirmedSpeechSeconds: 25,
                primarySamples: (0..<(30 * 16_000)).map { 0.1 * sinf(Float($0) * 0.05) }, secondaryMicSamples: nil))
        }
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        controller.closeEpisodeForTesting()
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertEqual(passes, 1)
        let dir = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles).first {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent("transcript.json").path)
            })
        let doc = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
        XCTAssertEqual(doc.speakers.count, 1, "the two halves are one again")
        XCTAssertEqual(doc.metrics.asrSeconds, 4)
        XCTAssertEqual(doc.metrics.diarizationSeconds, 6, "two slices and the pass over the episode")
        XCTAssertEqual(doc.ambientDiagnostics?.globalPass, .init(windows: 1, clusters: 1, merges: 1, seconds: 4))
    }

    // MARK: 4. Speaker adaptation

    private func enrollPriya() -> SpeakerVoiceprintStore.Entry {
        SpeakerVoiceprintStore.enroll(name: "Priya", embedding: axis(0), root: root).first { $0.name == "Priya" }!
    }

    private func conversation(_ id: String, _ text: String = "the Kubernetes rollout is ready", posterior: Float? = 0.9)
        -> MeetingTranscriptDocument
    {
        var doc = document(
            (0..<4).map { turn("S0", Double($0) * 10, Double($0) * 10 + 5, text) }, id: id, voices: ["S0": axis(0)],
            posterior: posterior.map { ["S0": $0] } ?? [:])
        doc.speakerRenames = ["S0": "Priya"]
        return doc
    }

    func testAdaptationIsLearnedKeptAndForgottenByConversation() throws {
        let priya = enrollPriya()
        let store = SpeakerAdaptationStore(root: root)
        for id in ["m1", "m2", "m1"] {
            store.learn(from: conversation(id), heard: .init(fillers: ["S0": ["um": 2]]), userNamed: ["S0"], enrolled: [priya])
        }
        let profile = try XCTUnwrap(store.load().first)
        XCTAssertEqual(profile.id, priya.id)
        XCTAssertEqual(profile.provenance.sourceSessions, ["m1", "m2"], "the same conversation teaches once")
        XCTAssertEqual(profile.provenance.consent, .confirmedByUser)
        XCTAssertNotNil(profile.provenance.lastConfirmedAt)
        XCTAssertEqual(profile.lexicon.first { !$0.isPhrase }?.text, "Kubernetes")
        XCTAssertEqual(profile.lexicon.first { !$0.isPhrase }?.count, 8)
        XCTAssertEqual(profile.voiceprints.count, 2)
        XCTAssertEqual(profile.voiceprints[0].backend, "wespeaker")
        XCTAssertGreaterThan(profile.acoustic.speakingRate ?? 0, 0)
        XCTAssertEqual(profile.style.fillerRates["um"] ?? 0, 10, accuracy: 0.01)
        let mode = try FileManager.default.attributesOfItem(
            atPath: root.appendingPathComponent(SpeakerAdaptationStore.fileName).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        store.forget(sessionIds: ["m1"])
        XCTAssertEqual(store.load().first?.lexicon.first { !$0.isPhrase }?.count, 4)
        MeetingRetentionManager.permanentlyDeleteSession(id: "m2", root: root)
        XCTAssertEqual(store.load().first?.lexicon, [], "forgetting a conversation forgets what it taught")
    }

    func testAdaptationLearnsOnlyFromSpeechThatIsClearlyTheirs() {
        let priya = enrollPriya()
        let store = SpeakerAdaptationStore(root: root)
        func learned(_ change: (inout MeetingTranscriptDocument) -> Void = { _ in }, named: Set<String> = ["S0"],
                     farField: [[Double]] = [], posterior: Float? = 0.9) -> Bool {
            var doc = conversation("m-\(UUID().uuidString)", posterior: posterior)
            change(&doc)
            let before = store.load().first?.observations.count ?? 0
            store.learn(from: doc, heard: .init(farField: farField), userNamed: named, enrolled: [priya])
            return (store.load().first?.observations.count ?? 0) > before
        }
        XCTAssertFalse(learned(named: []), "nobody has said this is Priya")
        XCTAssertFalse(learned(posterior: 0.4), "the diarizer was not sure")
        XCTAssertFalse(learned(farField: [[0, 100]]), "from across the room")
        XCTAssertFalse(learned { doc in for i in doc.segments.indices { doc.segments[i].isOverlap = true } }, "talked over")
        XCTAssertFalse(learned { $0.speakerSuggestions = ["S0": .init(assumedName: "Priya", confidencePercent: 80)] }, "a guess")
        XCTAssertFalse(learned { $0.speakerMatchDecisions = ["S0": .unknown] })
        XCTAssertFalse(learned { $0.agentSpeakerEdits = ["S0": .init(kind: .assign, operationId: "op", agent: "a", at: "")] })
        XCTAssertFalse(learned { doc in
            doc.speakers[0].id = AmbientDiarizationGuard.unknownSpeakerId
            doc.speakerRenames = [AmbientDiarizationGuard.unknownSpeakerId: "Priya"]
        })
        XCTAssertTrue(learned())
        XCTAssertTrue(learned(named: []), "once confirmed, a sure match is enough")
        XCTAssertTrue(learned(posterior: nil), "no probability, but the voice matches")
    }

    func testAdaptationReadsOlderAndDamagedParts() throws {
        let json = #"[{"id":"p1","name":"Priya"},{"id":"p2","name":"Sam","lexicon":"not a list","style":{"fillerRates":{"um":2},"toneTags":{}}}]"#
        try Data(json.utf8).write(to: root.appendingPathComponent(SpeakerAdaptationStore.fileName))
        let profiles = SpeakerAdaptationStore(root: root).load()
        XCTAssertEqual(profiles.map(\.id), ["p1", "p2"])
        XCTAssertEqual(profiles[1].style.fillerRates["um"], 2)
        XCTAssertEqual(profiles[1].lexicon, [])

        // The voiceprint file is read and written as it always was.
        let legacy = #"[{"name":"Old","centroid":[1,0],"sampleCount":1,"updatedAt":"2025-01-01T00:00:00Z"}]"#
        XCTAssertEqual(try JSONDecoder().decode([SpeakerVoiceprintStore.Entry].self, from: Data(legacy.utf8)).first?.name, "Old")
        XCTAssertNil(try JSONDecoder().decode(MeetingTranscriptDocument.self, from: JSONEncoder().encode(conversation("x"))).ambientDiagnostics)
    }

    func testKnownWordsFixOnlyDoubtfulNearMisses() throws {
        let priya = enrollPriya()
        let store = SpeakerAdaptationStore(root: root)
        for id in ["m1", "m2"] {
            store.learn(from: conversation(id), heard: .init(), userNamed: ["S0"], enrolled: [priya])
        }
        func corrected(_ text: String, confidence: Float, name: String = "Priya") -> String {
            var doc = document([turn("S0", 0, 5, text, confidence: confidence)], id: "new")
            doc.speakerRenames = ["S0": name]
            store.correct(&doc, enrolled: [priya])
            XCTAssertEqual(doc.segments[0].words.map(\.text).joined(separator: " "), doc.segments[0].text)
            return doc.segments[0].text
        }
        XCTAssertEqual(corrected("the Kubernetis, rollout costs 50", confidence: 0.4), "the Kubernetes, rollout costs 50")
        XCTAssertEqual(corrected("the Kubernetis rollout", confidence: 0.95), "the Kubernetis rollout", "clearly heard")
        XCTAssertEqual(corrected("the Kubernetis rollout", confidence: 0.4, name: "Sam"), "the Kubernetis rollout", "not her word")
    }

    func testProfilesMergeOnlyWhenTheUserSaysSo() {
        let store = SpeakerAdaptationStore(root: root)
        let priya = enrollPriya()
        let pri = SpeakerVoiceprintStore.enroll(name: "Pri", embedding: axis(3), root: root).first { $0.name == "Pri" }!
        store.learn(from: conversation("m1"), heard: .init(), userNamed: ["S0"], enrolled: [priya])
        var other = conversation("m2")
        other.speakerRenames = ["S0": "Pri"]
        store.learn(from: other, heard: .init(), userNamed: ["S0"], enrolled: [pri])
        XCTAssertFalse(store.merge(keep: priya.id, name: "Priya", drop: pri.id, confirmation: .agent("codex")))
        XCTAssertEqual(store.load().count, 2)
        // Renaming one onto the other in Yap is the user saying it.
        SpeakerVoiceprintStore.updateProfile(oldName: "Pri", newName: "Priya", role: nil, notes: nil, propagateToMeetings: false, root: root)
        XCTAssertEqual(store.load().count, 1)
        XCTAssertEqual(store.load().first?.provenance.sourceSessions.sorted(), ["m1", "m2"])
    }
}

private extension PCM16WAVFile {
    func closeAfter(_ body: () -> Void) {
        body()
        close()
    }
}
