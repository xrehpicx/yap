import AVFoundation
import CoreBluetooth
import CryptoKit
import XCTest

@testable import yap_helper

/// Ghost Mode on the Mac: the same protocol as the iPhone's, and what Ambient and a meeting take
/// back for somebody nearby who is in it. The rules themselves are tested in YapCore
/// (`YapGhostTests.swift`), which is held to the same golden vectors.
final class GhostTests: XCTestCase {
    private enum Golden {
        // BEGIN GOLDEN VECTORS (scripts/ghost-vectors.mjs)
        static let tokenHashes = [
            "abc484881ffa8f11edfe8e7b4487af64a4f5d2d29747f11baff87f1534ca62b3",
            "d06146d8b72b608e9b18225d053cb9f487e3563b3764f0eed4937940961dc114",
        ]
        static let active = "0101000102030405060708090a0b0c0d0e0fafc9f5c139e15dc3cc646df5339eb964eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        static let ending = "0100000102030405060708090a0b0c0d0e0fafc9f5c139e15dc3cc646df5339eb964eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        // END GOLDEN VECTORS
    }

    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-ghost-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: The Protocol

    func testFramesAreTheGoldenOnes() {
        let keyring = GhostKeyring(tokenHashes: Golden.tokenHashes)
        for (isActive, golden) in [(true, Golden.active), (false, Golden.ending)] {
            let frame = keyring.frame(isActive: isActive, nonce: Data(0..<16), filler: { Data(repeating: 0xEE, count: 8) })
            XCTAssertEqual(frame.data.map { String(format: "%02x", $0) }.joined(), golden)
            XCTAssertEqual(GhostFrame(frame.data), frame)
            XCTAssertTrue(GhostKeyring(tokenHashes: [Golden.tokenHashes[1]]).recognises(frame))
            XCTAssertFalse(GhostKeyring(tokenHashes: [String(repeating: "0", count: 64)]).recognises(frame))
        }
    }

    /// The iPhone and the Mac have the same files, but for the prefix and `public`.
    func testBothSidesAreTheSame() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let core = "ios/YapCore/Sources/YapCore/Ghost/YapGhost", helper = "native/Sources/yap-helper/Ghost/Ghost"
        var files = ["Frame", "Keyring", "WindowEngine", "Session", "Radio"].map { ("\(core)\($0).swift", "\(helper)\($0).swift") }
        files.append(("ios/Yap/Services/YapGhostBluetooth.swift", "\(helper)Bluetooth.swift"))
        files.append(("ios/YapCore/Tests/YapCoreTests/YapGhostRadioTests.swift", "native/Tests/yap-helper-tests/GhostRadioTests.swift"))
        for (name, other) in files {
            let phone = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            let mac = try String(contentsOf: root.appendingPathComponent(other), encoding: .utf8)
            let same = phone.replacingOccurrences(of: "YapGhost", with: "Ghost")
                .replacingOccurrences(of: #"\bpublic (?=[a-z@])"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "@testable import YapCore", with: "@testable import yap_helper")
                .replacingOccurrences(of: "import YapCore\n", with: "")
            XCTAssertTrue(same == mac, name)
        }
        func vectors(_ url: URL) throws -> Substring {
            let text = try String(contentsOf: url, encoding: .utf8)
            let start = try XCTUnwrap(text.range(of: "// BEGIN GOLDEN" + " VECTORS"))
            return text[start.lowerBound..<(try XCTUnwrap(text.range(of: "// END GOLDEN" + " VECTORS")).lowerBound)]
        }
        XCTAssertEqual(
            try vectors(root.appendingPathComponent("ios/YapCore/Tests/YapCoreTests/YapGhostTests.swift")),
            try vectors(URL(fileURLWithPath: #filePath)))
    }

    // MARK: The Window

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    /// They turned it off, and on again. Their beacon was seen all the while.
    @MainActor
    func testOneThatEndedAndIsTurnedOnAgainIsNotOverlooked() {
        func ended() -> (GhostWindowEngine, UUID) {
            var engine = GhostWindowEngine()
            let ghost = UUID()
            _ = engine.sighted(ghost, rssi: -60, at: at(0))
            _ = engine.read(ghost, .other(isActive: true), at: at(1))
            _ = engine.read(ghost, .other(isActive: false), at: at(10))
            XCTAssertEqual(engine.tick(at: at(15)), [.close])
            return (engine, ghost)
        }
        // Said to be on, and not to be read.
        for reading in [GhostWindowEngine.Reading.other(isActive: true), .unreadable] {
            var (engine, ghost) = ended()
            XCTAssertEqual(engine.sighted(ghost, rssi: -60, at: at(18)), [], "it may still say that it is ending")
            XCTAssertEqual(engine.read(ghost, reading, at: at(19)), [.open(cutoff: at(-1))])
            XCTAssertEqual(engine.phase, .ghosted)
        }
        // Never read again: being seen does not keep it known as one that has ended.
        var (engine, ghost) = ended()
        var effects: [GhostWindowEngine.Effect] = []
        for second in stride(from: 16.0, through: 30, by: 1) { effects += engine.sighted(ghost, rssi: -60, at: at(second)) }
        XCTAssertEqual(effects, [.hold, .open(cutoff: at(5))])
        // While it says that it is ending, that is all it is.
        (engine, ghost) = ended()
        for second in stride(from: 16.0, to: 10 + GhostSession.endingServe, by: 0.5) {
            XCTAssertEqual(engine.sighted(ghost, rssi: -60, at: at(second)), [])
            XCTAssertEqual(engine.read(ghost, .other(isActive: false), at: at(second)), [])
        }
        XCTAssertGreaterThan(GhostWindowEngine.endedMemory, GhostSession.endingServe)
        XCTAssertLessThan(GhostWindowEngine.endedMemory, GhostWindowEngine.preRoll)
    }

    /// A new beacon every few milliseconds, and none of them ever read.
    func testAFloodOfUnreadBeaconsIsNotHeldForForever() {
        var engine = GhostWindowEngine()
        var effects: [GhostWindowEngine.Effect] = []
        for index in 0..<65 { effects += engine.sighted(UUID(), rssi: -60, at: at(Double(index) / 100)) }
        XCTAssertEqual(effects, [.hold, .open(cutoff: at(-20))])
        XCTAssertEqual(engine.phase, .ghosted)
        for index in 65..<2_000 { XCTAssertEqual(engine.sighted(UUID(), rssi: -60, at: at(Double(index) / 100)), []) }
        // Read as somebody's own, one more changes nothing about the rest.
        engine = GhostWindowEngine()
        for _ in 0..<64 { _ = engine.sighted(UUID(), rssi: -60, at: at(0)) }
        XCTAssertEqual(engine.read(UUID(), .own, at: at(1)), [.open(cutoff: at(-20))])
        XCTAssertEqual(engine.tick(at: at(20)), [.close])
    }

    // MARK: The Open Slice

    private let chunkSeconds = Double(TwoStageSpeechGate.chunkSamples) / 16_000

    private func chunk(_ value: Float) -> [Float] { [Float](repeating: value, count: TwoStageSpeechGate.chunkSamples) }

    /// Speech in which every chunk has a value of its own.
    private func feed(_ machine: AmbientSliceStateMachine, _ range: Range<Int>) -> [SealedAudioSlice] {
        range.compactMap { machine.ingest(primary: chunk(Float($0 + 1) / 10_000), stage1Awake: true, isSpeech: true) }
    }

    func testTheTailOfTheOpenSliceGoesAndTheRestIsUntouched() throws {
        let whole = AmbientSliceStateMachine(), cut = AmbientSliceStateMachine()
        _ = feed(whole, 0..<200)
        _ = feed(cut, 0..<200)
        cut.trimTail(seconds: 20)
        let before = try XCTUnwrap(whole.finish(trigger: .manualFlush)), after = try XCTUnwrap(cut.finish(trigger: .manualFlush))
        let dropped = Int((20 / chunkSeconds).rounded(.up)) * TwoStageSpeechGate.chunkSamples
        XCTAssertEqual(after.primarySamples, Array(before.primarySamples.dropLast(dropped)))
        XCTAssertEqual(after.startSample, before.startSample)
        XCTAssertEqual(after.endSample, before.endSample - Int64(dropped))
        XCTAssertEqual(after.confirmedSpeechSeconds, Double(after.primarySamples.count) / 16_000, accuracy: 0.001)
        XCTAssertEqual(whole.currentCursorSamples, cut.currentCursorSamples, "the time has passed all the same")
    }

    func testNothingIsLeftOfASliceThatIsAllRecent() {
        let machine = AmbientSliceStateMachine()
        _ = feed(machine, 0..<40)
        machine.trimTail(seconds: 20)
        XCTAssertEqual(machine.state, .idle)
        XCTAssertNil(machine.finish(trigger: .manualFlush))
        // The moments before speech are gone as well.
        _ = machine.ingest(primary: chunk(0.9), stage1Awake: false, isSpeech: false)
        machine.trimTail(seconds: 20)
        _ = feed(machine, 0..<20)
        XCTAssertFalse(machine.finish(trigger: .manualFlush)?.primarySamples.contains(0.9) ?? true)
    }

    func testWhatARollingCutCarriedOverIsNotKeptTwice() {
        var config = AmbientSliceConfig.default
        (config.firstSliceHardMaxSeconds, config.hardMaxSliceSeconds) = (60, 60)
        let machine = AmbientSliceStateMachine(config: config)
        var fed = 0
        while feed(machine, fed..<(fed + 1)).isEmpty { fed += 1 }
        _ = feed(machine, 0..<20)
        // Five seconds of its own, after twenty-five that the slice before it has.
        machine.trimTail(seconds: 20)
        XCTAssertNil(machine.finish(trigger: .manualFlush))
    }

    func testASealedSliceIsCut() throws {
        let slice = SealedAudioSlice(
            index: 3, episodeIndex: 1, startSeconds: 100, endSeconds: 160, overlapPrefixSeconds: 25, trigger: .rollingHard,
            confirmedSpeechSeconds: 50, primarySamples: (0..<960_000).map { Float($0) }, secondaryMicSamples: nil,
            startSample: 16_000, endSample: 976_000, overlapPrefixSamples: 400_000)
        let cut = try XCTUnwrap(slice.cut(atSeconds: 40))
        XCTAssertEqual(cut.primarySamples, Array(slice.primarySamples.prefix(640_000)))
        XCTAssertEqual(cut.endSample, 656_000)
        XCTAssertEqual(cut.confirmedSpeechSeconds, 40)
        XCTAssertNil(slice.cut(atSeconds: 25), "the slice before it has all of that")
        XCTAssertEqual(slice.cut(atSeconds: 90)?.primarySamples.count, 960_000)
    }

    // MARK: The Transcript

    private func segment(_ speaker: String, _ start: Double, _ text: String) -> MeetingSegment {
        let words = text.split(separator: " ").enumerated().map {
            MeetingWord(text: String($1), start: start + Double($0), end: start + Double($0) + 0.9, speakerId: speaker)
        }
        return MeetingSegment(
            id: "\(speaker)-\(start)", speakerId: speaker, start: start, end: start + Double(words.count), text: text, words: words)
    }

    private func document(_ segments: [MeetingSegment], embeddings: [String: [Float]] = [:]) -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(
            id: "slice", title: "", createdAt: "", captureMode: .singleMic,
            speakers: Set(segments.map(\.speakerId)).sorted().map {
                var speaker = MeetingSpeaker(id: $0, displayName: $0)
                speaker.embedding = embeddings[$0]
                return speaker
            },
            segments: segments)
    }

    /// The same words by different speakers, "YOU" among them: only when they were said counts.
    func testAWindowIsTakenOutWhoeverIsSaidToBeSpeaking() {
        var texts: [[String]] = []
        for speakers in [["S0"], ["YOU"], ["YOU", "S0", "S1"], ["S1", "YOU"]] {
            let stitcher = CrossSliceSpeakerStitcher(stableSpeakerLabels: true)
            let lines = (0..<6).map { segment(speakers[$0 % speakers.count], Double($0) * 10, "line \($0) goes on a while") }
            stitcher.ingestSlice(sliceIndex: 0, sliceStartSeconds: 0, sliceEndSeconds: 60, overlapPrefixSeconds: 0, doc: document(lines))
            let before = stitcher.committedSegments
            XCTAssertTrue(stitcher.scrubWindow(from: 32.5))
            XCTAssertEqual(Array(stitcher.committedSegments.prefix(3)), Array(before.prefix(3)), "not a letter of what was before")
            XCTAssertFalse(stitcher.committedWords.contains { $0.end > 32.5 })
            XCTAssertFalse(stitcher.committedSegments.contains { $0.isPeerMuted }, "nothing says that there was a window")
            XCTAssertEqual(Set(stitcher.canonical.keys), Set(stitcher.committedSegments.map(\.speakerId)))
            texts.append(stitcher.committedSegments.map(\.text))
            XCTAssertFalse(stitcher.scrubWindow(from: 32.5))
        }
        XCTAssertEqual(Set(texts).count, 1)
        XCTAssertEqual(texts[0].last, "line 3")
    }

    func testASliceBeingReadLosesItsEndAndEveryVoiceInIt() {
        var doc = document([segment("S0", 0, "hello there"), segment("S1", 30, "too late")], embeddings: ["S0": [1, 0], "S1": [0, 1]])
        doc.soundEvents = [MeetingSoundEvent(label: "Knock", start: 31, end: 32, confidence: 1)]
        doc.dropWindow(from: 20)
        XCTAssertEqual(doc.segments.map(\.text), ["hello there"])
        XCTAssertEqual(doc.speakers.map(\.id), ["S0"])
        XCTAssertNil(doc.speakers[0].embedding, "it was measured with the end of it")
        XCTAssertTrue(doc.soundEvents.isEmpty)
    }

    // MARK: Ambient

    private func makeController() -> AmbientRecordingController {
        let controller = AmbientRecordingController(
            hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated),
            storage: AmbientRecordingController.Storage(
                meetingsRoot: tmp, cuesURL: tmp.appendingPathComponent("cues.json"), loopsURL: tmp.appendingPathComponent("loops.json"),
                agentContextURL: tmp.appendingPathComponent("recent.md")))
        var config = Config()
        (config.ambientEnabled, config.paused, config.ambientRoomAlerts) = (true, false, false)
        (config.ambientExtractOpenLoops, config.ambientAgentContext, config.meetingEmotionHeatmap) = (false, false, false)
        config.ambientDeferOnBatteryThermal = false
        controller.applyConfig(config)
        return controller
    }

    private func wait(_ what: String, seconds: Double = 10, until isSo: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if isSo() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func speak(_ controller: AmbientRecordingController, seconds: Double) {
        controller.ingestLiveChunksForTesting(
            (0..<Int(seconds / chunkSeconds)).map { (samples: chunk(Float($0 + 1) / 10_000), speech: true) })
    }

    func testAmbientSealsWhatWasBeforeAndClosesTheMicrophone() {
        let controller = makeController()
        let lock = NSLock()
        var slices: [SealedAudioSlice] = []
        controller.sliceFinalizerOverride = { slice in
            lock.withLock { slices.append(slice) }
            return .discarded(words: 0)
        }
        speak(controller, seconds: 60)
        controller.holdWindow()
        XCTAssertNil(controller.liveAudioTailForCatchUp(), "nothing is handed out while it is being found out")
        controller.dropWindow(from: Date().addingTimeInterval(-20))
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertEqual(slices.count, 1)
        let kept = slices.first?.primarySamples.count ?? 0
        XCTAssertTrue((30...41).contains(Double(kept) / 16_000), "\(kept)")
        XCTAssertLessThanOrEqual(slices.first?.primarySamples.max() ?? 1, Float(40 / chunkSeconds + 2) / 10_000)
        XCTAssertEqual(controller.snapshot.phase, .pausedGhostNearby)
        XCTAssertFalse(controller.snapshot.isActivelyListening)
        XCTAssertEqual(controller.listeningNow().microphone, .waiting)
        XCTAssertEqual(controller.snapshot.phase.label, "Ambient paused — Ghost Mode active nearby")
        XCTAssertEqual(controller.snapshot.phase.savedLabel, "Paused")

        // Unmuting does not open it, and a mute outlasts it.
        controller.setPrivacyMuted(true)
        controller.setPrivacyMuted(false)
        XCTAssertEqual(controller.listeningNow().microphone, .waiting)
        controller.setPrivacyMuted(true)
        controller.endWindow()
        wait("the mute") { if case .privacyMuted = controller.snapshot.phase { return true } else { return false } }
        controller.setPrivacyMuted(false)
        wait("listening again") { controller.snapshot.phase != .privacyMuted(until: nil) }
        XCTAssertNotEqual(controller.snapshot.phase, .pausedGhostNearby)
    }

    /// Sealed a moment ago, and waiting because a window may still reach it.
    func testASliceWaitsUntilNoWindowCanReachIt() {
        let controller = makeController()
        let lock = NSLock()
        var slices: [SealedAudioSlice] = []
        controller.sliceFinalizerOverride = { slice in
            lock.withLock { slices.append(slice) }
            return .discarded(words: 0)
        }
        controller.setGhostWatched(true)
        let heard = Date()
        speak(controller, seconds: 60)
        controller.setPrivacyMuted(true)
        controller.setPrivacyMuted(false)
        wait("the slice") { controller.snapshot.pendingSlicesCount == 1 }
        XCTAssertTrue(lock.withLock { slices.isEmpty })
        controller.dropWindow(from: heard.addingTimeInterval(-20))
        // Nobody can be noticed any more, so nothing has to wait.
        controller.setGhostWatched(false)
        XCTAssertTrue(controller.waitUntilQuiescentForTesting())
        XCTAssertEqual(slices.count, 1)
        let kept = Double(slices.first?.primarySamples.count ?? 0) / 16_000
        XCTAssertTrue((30...41).contains(kept), "\(kept)")
        controller.endWindow()
    }

    func testAWaitingSliceIsReadOnceItIsOldEnough() {
        let controller = makeController()
        controller.sliceFinalizerOverride = { _ in .discarded(words: 0) }
        controller.setGhostWatched(true, settleSeconds: 1)
        speak(controller, seconds: 10)
        controller.setPrivacyMuted(true)
        wait("the slice") { controller.snapshot.pendingSlicesCount == 1 }
        XCTAssertTrue(controller.waitUntilQuiescentForTesting(timeout: 5))
    }

    /// Read and written down already: gone from its transcript, its audio and what was made of it.
    /// Who said it is not asked, and everybody who is known stays as they were.
    func testNothingIsLeftOfAWindowThatReachesIntoWhatIsSaved() throws {
        SpeakerVoiceprintStore.save(["Ghost", "Maya"].enumerated().map { index, name in
            SpeakerVoiceprintStore.Entry(
                name: name, samples: [.init(label: "1", embedding: (0..<8).map { $0 == index ? 1 : 0 })])
        }, root: tmp)
        let known = SpeakerVoiceprintStore.fileURL(root: tmp)
        let before = SHA256.hash(data: try Data(contentsOf: known))
        for speakers in [["S0"], ["S0", "S1", "YOU"]] {
            let controller = makeController()
            controller.sliceTranscriberOverride = { [self] _, _ in
                document((0..<6).map { segment(speakers[$0 % speakers.count], Double($0) * 10, "line \($0) goes on a while") })
            }
            wait("Ambient") { controller.snapshot.isEnabled }
            // Counted from here, however long a busy Mac takes for the rest.
            let heard = Date()
            controller.ingestSealedSliceForTesting(SealedAudioSlice(
                index: 0, episodeIndex: 0, startSeconds: 0, endSeconds: 60, overlapPrefixSeconds: 0, trigger: .rollingHard,
                confirmedSpeechSeconds: 60, primarySamples: [Float](repeating: 0.05, count: 960_000), secondaryMicSamples: nil,
                startSample: 0, endSample: 960_000))
            XCTAssertTrue(controller.waitUntilQuiescentForTesting())
            let session = try XCTUnwrap(controller.snapshot.activeEpisodeId)
            let dir = MeetingStore.sessionDirectory(id: session, root: tmp)
            XCTAssertEqual(MeetingStore.loadTranscript(in: dir)?.segments.count, 6)
            let knock = AmbientAlertEvent(kind: .roomSound, symbol: "door.left.hand.closed", title: "Knock", detail: "", at: Date())
            AmbientTimelineStore.recordCue(knock, sessionId: session, in: tmp.appendingPathComponent("cues.json"))

            controller.dropWindow(from: heard.addingTimeInterval(-20))
            XCTAssertTrue(controller.waitUntilQuiescentForTesting())
            let saved = try XCTUnwrap(MeetingStore.loadTranscript(in: dir))
            XCTAssertEqual(saved.segments.map(\.text), (0..<4).map { "line \($0) goes on a while" })
            XCTAssertFalse(String(data: try JSONEncoder().encode(saved), encoding: .utf8)?.lowercased().contains("ghost") ?? true)
            let audio = try AmbientEpisodeTestAudio.samples(in: dir)
            XCTAssertGreaterThan(audio[..<(35 * 16_000)].map(abs).max() ?? 0, 0.01)
            XCTAssertLessThan(audio[(41 * 16_000)...].map(abs).max() ?? 1, 0.005)
            XCTAssertEqual(AmbientTimelineStore.loadCues(from: tmp.appendingPathComponent("cues.json")), [])
            // Its photos, its place in the list and its first minutes are still there.
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
            controller.stop()
        }
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: known)), before)
    }

    // MARK: A Meeting's Files

    func testOnlyTheNewestSoundOfARecordingIsSilenced() throws {
        let dir = tmp.appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = MeetingRecorder.ChannelWriter(channel: .mic, directory: dir)
        for second in 0..<130 {
            try writer.append(
                samples16k: [Float](repeating: Float(second + 1) / 200, count: 16_000), firstHostTime: 0,
                anchorSessionSeconds: Double(second), sessionDir: tmp)
        }
        // Over the end of the second minute.
        writer.silenceTail(seconds: 20, sessionDir: tmp)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(names, ["000000.wav", "000001.wav", "000002.wav"])
        let all = try names.flatMap { try PCM16WAVFile.readFloats(from: dir.appendingPathComponent($0)) }
        XCTAssertEqual(all.count, 130 * 16_000)
        XCTAssertTrue(all[(110 * 16_000)...].allSatisfy { $0 == 0 })
        for second in 0..<110 { XCTAssertEqual(all[second * 16_000 + 8_000], Float(second + 1) / 200, accuracy: 0.001) }
    }

    func testAResumedMeetingKeepsWhatItHad() throws {
        let dir = tmp.appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = MeetingRecorder.ChannelWriter(channel: .mic, directory: dir, startingChunkIndex: 4, existingSamples: 16_000 * 90)
        try writer.append(samples16k: [Float](repeating: 0.3, count: 16_000 * 5), firstHostTime: 0, anchorSessionSeconds: 90, sessionDir: tmp)
        writer.silenceTail(seconds: 20, sessionDir: tmp)
        let all = try PCM16WAVFile.readFloats(from: dir.appendingPathComponent("000004.wav"))
        XCTAssertEqual(all.count, 16_000 * 5)
        XCTAssertTrue(all.allSatisfy { $0 == 0 })
    }

    /// Slept and woke again and again: the chunks are short, and there are many of them.
    func testShortChunksAreSilencedAsFarBackAsLongOnes() throws {
        let dir = tmp.appendingPathComponent("mic", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = MeetingRecorder.ChannelWriter(channel: .mic, directory: dir)
        for second in 0..<80 {
            try writer.append(
                samples16k: [Float](repeating: 0.3, count: 16_000), firstHostTime: 0,
                anchorSessionSeconds: Double(second), sessionDir: tmp)
            if second % 2 == 1 { try writer.rotateChunk(sessionDir: tmp) }
        }
        writer.silenceTail(seconds: 30, sessionDir: tmp)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let all = try names.flatMap { try PCM16WAVFile.readFloats(from: dir.appendingPathComponent($0)) }
        XCTAssertEqual(all.count, 80 * 16_000)
        XCTAssertTrue(all[(50 * 16_000)...].allSatisfy { $0 == 0 })
        XCTAssertTrue(all[..<(50 * 16_000)].allSatisfy { $0 > 0.2 })
    }

    // MARK: The App

    @MainActor
    func testTheSwitchComesAndGoesWithTheRadio() {
        let radio = GhostFakeTransport()
        radio.isAvailable = false
        let service = GhostService(
            ambient: makeController(), meeting: MeetingController(), transport: radio, tokenHashes: { [] },
            file: tmp.appendingPathComponent("ghost.json"))
        XCTAssertTrue(service.isOffered)
        XCTAssertFalse(service.canSwitch)
        radio.isAvailable = true
        XCTAssertTrue(service.canSwitch)
        service.set(true)
        XCTAssertEqual(service.status?.hasPrefix(GhostCopy.announcing), true)
        radio.reach = .denied
        XCTAssertTrue(service.isOn)
        XCTAssertTrue(service.canSwitch, "off always can")
        XCTAssertEqual(service.status, GhostCopy.unheard)
        service.set(false)
        XCTAssertFalse(service.canSwitch)
        radio.reach = .unsupported
        XCTAssertFalse(service.isOffered)
    }

    /// macOS asks once there is a reason: something is being recorded, or it is turned on here.
    @MainActor
    func testNobodyIsAskedUntilSomethingIsRecorded() {
        let controller = makeController(), radio = GhostFakeTransport()
        wait("Ambient") { controller.snapshot.isEnabled }
        radio.reach = .unknown
        radio.needsAsking = true
        let service = GhostService(
            ambient: controller, meeting: MeetingController(), transport: radio, tokenHashes: { [] },
            file: tmp.appendingPathComponent("ghost.json"))
        XCTAssertEqual(radio.asked, [])
        for _ in 0..<3 { service.recordingChanged(ambient: controller.snapshot, isMeetingRecording: false) }
        XCTAssertEqual(radio.asked, [true])
        service.set(true)
        XCTAssertTrue(service.isTurningOn)
        XCTAssertFalse(service.isOn)
        XCTAssertEqual(service.status, GhostCopy.waiting)
        radio.reach = .ready
        XCTAssertTrue(service.isOn)
        XCTAssertFalse(service.isTurningOn)
    }

    /// Somebody nearby in Ghost Mode never stops a table: it is told, and goes on. Their beacon is looked for as long
    /// as one is going on, also with nothing else being recorded.
    @MainActor
    func testATableSessionIsToldAndGoesOn() {
        let controller = makeController(), radio = GhostFakeTransport(), visitor = GhostFakeTransport(), meeting = MeetingController()
        let service = GhostService(
            ambient: controller, meeting: meeting, transport: radio, tokenHashes: { [] }, file: tmp.appendingPathComponent("ghost.json"))
        var told: [Date?] = []
        service.onTable = { told.append($0) }
        var quiet = controller.snapshot
        quiet.isEnabled = false
        service.recordingChanged(ambient: quiet, isMeetingRecording: false)
        XCTAssertFalse(radio.isListening)
        service.recordingChanged(ambient: quiet, isMeetingRecording: false, isAtTable: true)
        XCTAssertTrue(radio.isListening)
        let frame = GhostKeyring(tokenHashes: [String(repeating: "ab", count: 32)])
        visitor.announce { frame.frame(isActive: true).data }
        for _ in 0..<3 { visitor.serve.map { _ in radio.meet(visitor) } }
        XCTAssertEqual(told.count, 1)
        XCTAssertNotNil(told.first ?? nil, "from when on it counts")
        XCTAssertFalse(meeting.isGhostPaused, "there is no meeting, and nothing is paused")
        service.recordingChanged(ambient: quiet, isMeetingRecording: false)
        XCTAssertFalse(radio.isListening)
        XCTAssertNil(told.last ?? nil)
    }

    /// Privacy Mute is read anew at the click, before the microphone has closed, and again however it
    /// went on or off.
    @MainActor
    func testPrivacyMuteIsHeardOfAtOnce() throws {
        let controller = makeController(), radio = GhostFakeTransport()
        wait("Ambient") { controller.snapshot.isEnabled }
        let service = GhostService(
            ambient: controller, meeting: MeetingController(), transport: radio, tokenHashes: { [] },
            file: tmp.appendingPathComponent("ghost.json"))
        // As in the app: `onPrivacyClosing` runs `systemPrivacyClosed`.
        var wasLocked: [Bool] = []
        controller.onPrivacyClosing = {
            MainActor.assumeIsolated {
                service.refresh()
                wasLocked.append(controller.isPrivacyMutedOrAboutToBe)
            }
        }
        controller.setPrivacyMuted(true)
        XCTAssertEqual(radio.refreshes, 1, "before the click is over")
        XCTAssertEqual(wasLocked, [true])
        wait("muted") { controller.snapshot.isPrivacyMuted }
        for _ in 0..<3 { service.recordingChanged(ambient: controller.snapshot, isMeetingRecording: false) }
        XCTAssertEqual(radio.refreshes, 2)
        controller.setPrivacyMuted(false)
        wait("unmuted") { !controller.snapshot.isPrivacyMuted }
        for _ in 0..<3 { service.recordingChanged(ambient: controller.snapshot, isMeetingRecording: false) }
        XCTAssertEqual(radio.refreshes, 3)

        let app = try source("App.swift")
        let start = try XCTUnwrap(app.range(of: "    private func systemPrivacyClosed() {")).lowerBound
        let end = try XCTUnwrap(app.range(of: "\n    }\n", range: start..<app.endIndex)).lowerBound
        XCTAssertTrue(app[start..<end].contains("self.ghost?.refresh()"))
    }

    /// With the radio itself: half a frame that was still to be had is gone at the click.
    @MainActor
    func testPrivacyMuteLeavesNothingToRead() {
        final class Hardware: GhostRadioHardware {
            let permission = GhostRadioPermission.granted
            var onEvent: ((GhostRadioEvent) -> Void)?
            var onRequest: ((UUID, Int) -> Data?)?
            func powerUp() {}
            func publish() { onEvent?(.published(true)) }
            func unpublish() {}
            func scan() {}
            func stopScanning() {}
            func read(_ beacon: UUID) {}
            func cancel(_ beacon: UUID) {}
            func keep(only beacons: Set<UUID>) {}
        }
        let controller = makeController(), hardware = Hardware(), reader = UUID()
        wait("Ambient") { controller.snapshot.isEnabled }
        let service = GhostService(
            ambient: controller, meeting: MeetingController(),
            transport: GhostRadio(hardware: hardware, isLocked: { controller.isPrivacyMutedOrAboutToBe }),
            tokenHashes: { [] }, file: tmp.appendingPathComponent("ghost.json"))
        controller.onPrivacyClosing = { MainActor.assumeIsolated { service.refresh() } }
        hardware.onEvent?(.power(.on))
        service.set(true)
        XCTAssertNotNil(hardware.onRequest?(reader, 0))
        XCTAssertNotNil(hardware.onRequest?(reader, 22))
        controller.setPrivacyMuted(true)
        XCTAssertNil(hardware.onRequest?(reader, 22))
        XCTAssertTrue(service.isOn, "it goes on: less is recorded that way")
    }

    /// Every reading asks whose the paired iPhones are. That is not read from the disk each time.
    func testThePairedIPhonesAreReadFromTheDiskOnce() throws {
        let app = try source("App.swift")
        XCTAssertEqual(app.components(separatedBy: "PhoneSyncDeviceStore()").count, 2, "one list for all of Yap")
        XCTAssertTrue(app.contains("private let pairedPhones = PhoneSyncDeviceStore()"))
        XCTAssertTrue(app.contains("PhoneSyncService(host: host, model: store.phoneSync, devices: pairedPhones)"))
        XCTAssertTrue(app.contains("tokenHashes: { [pairedPhones] in pairedPhones.devices.map(\\.tokenHash) }"))
        // One that is paired or let go of later is known at once.
        let store = PhoneSyncDeviceStore(url: tmp.appendingPathComponent("devices.json"))
        XCTAssertEqual(store.devices.count, 0)
        _ = try store.pair(deviceId: "one", deviceName: "iPhone")
        XCTAssertEqual(store.devices.map(\.deviceId), ["one"])
        store.unpair(deviceId: "one")
        XCTAssertEqual(store.devices.count, 0)
    }

    private func source(_ name: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/yap-helper/\(name)"), encoding: .utf8)
    }

    // MARK: Bluetooth

    /// Only the whole of what Yap puts on the air is taken over when iOS starts it again.
    @MainActor
    func testOnlyAWholeBeaconIsTakenOver() {
        func service(_ id: CBUUID = GhostBluetooth.service, _ frames: [CBUUID] = [GhostBluetooth.frame], value: Data? = nil) -> CBMutableService {
            let service = CBMutableService(type: id, primary: true)
            service.characteristics = frames.map {
                CBMutableCharacteristic(type: $0, properties: .read, value: value, permissions: .readable)
            }
            return service
        }
        func isWhole(_ services: [CBMutableService]?, _ advertised: [String: Any]?) -> Bool {
            var state: [String: Any] = [:]
            state[CBPeripheralManagerRestoredStateServicesKey] = services
            state[CBPeripheralManagerRestoredStateAdvertisementDataKey] = advertised
            return GhostBluetooth.isWhole(restored: state)
        }
        let other = CBUUID(string: "180F"), ours = GhostBluetooth.advertisement
        XCTAssertTrue(isWhole([service()], ours))
        XCTAssertFalse(isWhole(nil, ours))
        XCTAssertFalse(isWhole([], ours))
        XCTAssertFalse(isWhole([service()], nil), "nobody could find it")
        XCTAssertFalse(isWhole([service()], [CBAdvertisementDataServiceUUIDsKey: [other]]))
        XCTAssertFalse(isWhole([service(other)], ours))
        XCTAssertFalse(isWhole([service(), service(other)], ours))
        XCTAssertFalse(isWhole([service(GhostBluetooth.service, [])], ours))
        XCTAssertFalse(isWhole([service(GhostBluetooth.service, [other])], ours))
        XCTAssertFalse(isWhole([service(value: Data([1]))], ours), "the same for everybody")
    }

    func testWhatBluetoothSaysIsUnderstood() {
        let powers: [(CBManagerState, GhostRadioPower)] = [
            (.poweredOn, .on), (.poweredOff, .off), (.unauthorized, .unauthorized), (.unsupported, .unsupported),
            (.resetting, .resetting), (.unknown, .unknown),
        ]
        let permissions: [(CBManagerAuthorization, GhostRadioPermission)] = [
            (.notDetermined, .unasked), (.allowedAlways, .granted), (.denied, .refused), (.restricted, .refused),
        ]
        MainActor.assumeIsolated {
            for (state, power) in powers { XCTAssertEqual(GhostBluetooth.power(state), power) }
            for (said, permission) in permissions { XCTAssertEqual(GhostBluetooth.permission(said), permission) }
            XCTAssertEqual(Array(GhostBluetooth.advertisement.keys), [CBAdvertisementDataServiceUUIDsKey])
            XCTAssertEqual(GhostBluetooth.advertisement[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID], [GhostBluetooth.service])
            // Without managers, which a test may not have, it does nothing and does not fall over.
            let radio = GhostBluetooth()
            var lost: [GhostRadioEvent] = []
            radio.onEvent = { lost.append($0) }
            let beacon = UUID()
            radio.publish()
            radio.scan()
            radio.read(beacon)
            radio.cancel(beacon)
            radio.keep(only: [])
            radio.stopScanning()
            radio.unpublish()
            XCTAssertEqual(lost, [.lost(beacon)])
        }
    }

    @MainActor
    func testTheServiceStopsAmbientForAStrangerAndNotForAnIPhoneOfOnesOwn() throws {
        for isOwn in [true, false] {
            let controller = makeController(), radio = GhostFakeTransport(), other = GhostFakeTransport()
            wait("Ambient") { controller.snapshot.isEnabled }
            let service = GhostService(
                ambient: controller, meeting: MeetingController(), transport: radio,
                tokenHashes: { [Golden.tokenHashes[0]] }, file: tmp.appendingPathComponent("ghost-\(isOwn).json"))
            let phone = GhostKeyring(tokenHashes: [Golden.tokenHashes[isOwn ? 0 : 1]])
            other.announce { phone.frame(isActive: true).data }
            XCTAssertFalse(radio.isListening)
            service.recordingChanged(ambient: controller.snapshot, isMeetingRecording: false)
            XCTAssertTrue(radio.isListening)
            radio.meet(other)
            XCTAssertEqual(service.isPausedNearby, !isOwn)
            XCTAssertEqual(controller.listeningNow().microphone, isOwn ? .open : .waiting)
            // While it is paused it goes on looking.
            service.recordingChanged(ambient: controller.snapshot, isMeetingRecording: false)
            XCTAssertTrue(radio.isListening)

            XCTAssertEqual(service.reach, .ready)
            service.set(true, for: .twoHours)
            XCTAssertTrue(service.isOn)
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(contentsOf: tmp.appendingPathComponent("ghost-\(isOwn).json"))) as? [String: Any])
            XCTAssertEqual(Set(saved.keys), ["active", "expiresAt"])
            XCTAssertTrue(GhostKeyring(tokenHashes: [Golden.tokenHashes[0]]).recognises(try XCTUnwrap(GhostFrame(XCTUnwrap(radio.serve?())))))
        }
    }

    @MainActor
    func testWithoutARadioThereIsNoSwitchAndNothingStops() {
        XCTAssertNil(GhostService.makeTransport(isLocked: { true }), "a test never uses the radio")
        let controller = makeController()
        let service = GhostService(
            ambient: controller, meeting: MeetingController(), transport: nil, tokenHashes: { [] },
            file: tmp.appendingPathComponent("ghost.json"))
        service.recordingChanged(ambient: controller.snapshot, isMeetingRecording: true)
        service.set(true)
        XCTAssertFalse(service.isOffered)
        XCTAssertFalse(service.isTurningOn)
        XCTAssertFalse(service.isOn)
        XCTAssertFalse(service.isPausedNearby)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("ghost.json").path))
    }
}

private enum AmbientEpisodeTestAudio {
    /// What is kept of an episode, whether as chunks or as the finished file.
    static func samples(in dir: URL) throws -> [Float] {
        let mic = dir.appendingPathComponent("mic", isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: mic.path)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
        if !names.isEmpty { return try names.flatMap { try PCM16WAVFile.readFloats(from: mic.appendingPathComponent($0)) } }
        let file = try AVAudioFile(forReading: dir.appendingPathComponent("audio.m4a"))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}
