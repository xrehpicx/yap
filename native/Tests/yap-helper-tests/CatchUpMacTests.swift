import AppKit
import XCTest

@testable import yap_helper

/// Quick Catch-Up on the Mac: when things were said, whose voice it was, what goes when something
/// is locked, and what an iPhone is told. What both platforms share is in `YapCatchUpCoreTests`.
final class CatchUpMacTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private var folders: [URL] = []

    override func tearDown() {
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
        folders = []
        super.tearDown()
    }

    private func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yap-catchup-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folders.append(url)
        return url
    }

    private func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    private func segment(_ id: String, _ who: String, _ start: Double, _ text: String, speaker: String? = nil) -> MeetingSegment {
        MeetingSegment(id: id, speakerId: speaker ?? "S-\(who)", speakerLabel: who, start: start, end: start + 5, text: text)
    }

    // MARK: - When it was said (A4, A5)

    func testAPauseDoesNotWidenTheWindow() {
        // Recorded for 8 minutes, paused for 10, and on again for 2.
        let started = now.addingTimeInterval(-20 * 60)
        var clock = MeetingSessionClock(startedAt: started)
        for second in 1...480 { clock.note(seconds: Double(second), at: started.addingTimeInterval(Double(second))) }
        for second in 0..<600 { clock.note(seconds: 480, at: started.addingTimeInterval(480 + Double(second))) }
        for second in 1...120 { clock.note(seconds: 480 + Double(second), at: started.addingTimeInterval(1_080 + Double(second))) }

        let meeting = LiveMeetingRecapInput(
            sessionId: "m", title: "Review", startedAt: started, baseSeconds: 0, currentSessionSeconds: 600,
            segments: [
                segment("a", "Priya", 460, "Said just before the pause."), segment("b", "Priya", 475, "The last thing before it."),
                segment("c", "Marco", 482, "The first thing after it."), segment("d", "Marco", 590, "Just now."),
            ], clock: clock)
        func said(_ window: QuickRecapWindow) -> [String] {
            QuickRecapCollector.collectTurns(windowSeconds: window.seconds, now: now, activeMeeting: meeting, scansSavedSessions: false)
                .turns.map { String($0.id.suffix(1)) }
        }
        XCTAssertEqual(said(.five), ["c", "d"], "what came before the pause was said twelve minutes ago")
        XCTAssertEqual(said(.fifteen), ["a", "b", "c", "d"])
        let turns = QuickRecapCollector.collectTurns(windowSeconds: 900, now: now, activeMeeting: meeting, scansSavedSessions: false).turns
        XCTAssertEqual(turns[1].endTimestamp.timeIntervalSince(started), 480, accuracy: 1.1, "before the pause, not after it")
        XCTAssertEqual(turns[2].timestamp.timeIntervalSince(started), 1_082, accuracy: 1.1)
    }

    func testAClockThatRunsThroughStaysAsItIs() {
        var clock = MeetingSessionClock(baseSeconds: 100, startedAt: now)
        for second in 1...50 { clock.note(seconds: 100 + Double(second), at: now.addingTimeInterval(Double(second) + Double(second % 3) * 0.2)) }
        XCTAssertEqual(clock.date(atSeconds: 140), now.addingTimeInterval(40))
    }

    func testASavedMeetingIsPlacedByItsPauses() {
        let started = now.addingTimeInterval(-1_800)
        var pause = MeetingPauseEvent(pausedBy: "You", pausedAtSessionSeconds: 60, pausedAt: iso(started.addingTimeInterval(60)))
        pause.resumedAtSessionSeconds = 60
        pause.resumedAt = iso(started.addingTimeInterval(660))
        let clock = MeetingSessionClock(startedAt: started, pauses: [pause])
        XCTAssertEqual(clock.date(atSeconds: 30), started.addingTimeInterval(30))
        XCTAssertEqual(clock.date(atSeconds: 90), started.addingTimeInterval(690))
        let back = MeetingSessionClock(endedAt: started.addingTimeInterval(700), seconds: 100, pauses: [pause])
        XCTAssertEqual(back.date(atSeconds: 90), started.addingTimeInterval(690))
        XCTAssertEqual(back.date(atSeconds: 30), started.addingTimeInterval(30))
    }

    func testAResumedMeetingKeepsWhatWasSaidBeforeIt() throws {
        // Ten minutes long, ended four minutes ago, resumed one minute ago.
        let root = folder(), ended = now.addingTimeInterval(-240)
        let earlier = [segment("old", "Priya", 60, "From the beginning."), segment("late", "Priya", 590, "We agreed on Thursday.")]
        let doc = MeetingTranscriptDocument(
            id: "m", title: "Review", createdAt: iso(ended.addingTimeInterval(-600)), endedAt: iso(ended), status: .completed,
            captureMode: .singleMic, speakers: [], segments: earlier, metrics: MeetingQualityMetadata(durationSeconds: 600))
        let dir = root.appendingPathComponent("m")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MeetingStore.saveTranscript(doc, in: dir)
        var meeting = LiveMeetingRecapInput(
            sessionId: "m", title: "Review", startedAt: now.addingTimeInterval(-60), baseSeconds: 600, currentSessionSeconds: 660,
            segments: earlier + [segment("new", "Marco", 640, "Back again.")])
        func collect(scans: Bool) -> [QuickRecapTurn] {
            QuickRecapCollector.collectTurns(
                windowSeconds: 300, now: now, activeMeeting: meeting, meetingsRoot: root, isSessionEncrypted: { _ in false }, scansSavedSessions: scans).turns
        }
        let turns = collect(scans: true)
        XCTAssertEqual(turns.map(\.text), ["We agreed on Thursday.", "Back again."])
        XCTAssertEqual(turns[0].timestamp.timeIntervalSince(ended), -10, accuracy: 0.01)
        XCTAssertLessThan(turns[0].timestamp, turns[1].timestamp)
        // An iPhone asks every few seconds and nothing is read from disk for it: the app has it in memory.
        XCTAssertEqual(collect(scans: false).map(\.text), ["Back again."])
        meeting.earlierClock = MeetingSessionClock(saved: doc)
        XCTAssertEqual(collect(scans: false).map(\.text), ["We agreed on Thursday.", "Back again."])
    }

    func testOpenInYapGoesToWhereItBegins() {
        let turns = [("a", 10.0), ("b", 200.0)].map { id, at in
            QuickRecapTurn(
                id: id, sessionId: "s", isAmbient: true, isLiveMeeting: false, speakerLabel: "Priya", text: "Words.",
                timestamp: now.addingTimeInterval(at - 300), endTimestamp: now.addingTimeInterval(at - 298), sessionOffsetSeconds: at)
        }
        let snapshot = QuickRecapCollector.makeSnapshot(
            window: .five, now: now, turns: turns, lockedAmbientCount: 0, ambientIsEnabled: true, activeMeetingSessionId: nil, meetingIsRecording: false)
        XCTAssertEqual(snapshot.primarySessionJumpSeconds, 10)
    }

    // MARK: - Whose voice it was (F1)

    private func voice(_ axis: Int, _ lean: Float = 0.1) -> [Float] {
        var v = [Float](repeating: 0, count: 8)
        v[axis] = 1
        v[(axis + 1) % 8] = lean
        return v
    }

    private func tailTurn(_ id: String, _ at: Double, seconds: Double = 4, far: Bool = false) -> QuickRecapTurn {
        QuickRecapTurn(
            id: id, sessionId: "e", isAmbient: true, isLiveMeeting: false, speakerLabel: "Unidentified speaker", text: "words",
            timestamp: now.addingTimeInterval(at), endTimestamp: now.addingTimeInterval(at + seconds), sessionOffsetSeconds: at,
            isLiveTail: true, isFarEnd: far)
    }

    private func person(_ name: String, _ voice: [Float], isSelf: Bool = false) -> SpeakerVoiceprintStore.Entry {
        SpeakerVoiceprintStore.Entry(name: name, samples: [.init(label: "s", embedding: voice)], isSelf: isSelf)
    }

    func testTheTailKnowsPeopleThenTheEpisodesSpeakersThenNobody() {
        let turns = [
            tailTurn("me", 0, seconds: 9), tailTurn("maya", 10, seconds: 9), tailTurn("two", 20, seconds: 9), tailTurn("short", 30, seconds: 1),
            tailTurn("stranger", 60, seconds: 9), tailTurn("lonely", 100, seconds: 1), tailTurn("faraway", 110, seconds: 9, far: true),
        ]
        let named = CatchUpTailAttribution.attributed(
            turns, voices: [
                "me": voice(0), "maya": voice(1), "two": voice(3), "stranger": voice(5),
                // The owner's own voice, coming back over the call: never you.
                "faraway": voice(0),
            ],
            enrolled: [person("Raj", voice(0), isSelf: true), person("Maya", voice(1))],
            known: [.init(id: "e:S1", label: "Speaker 2", isYou: false, voice: SpeakerVoiceprintStore.normalize(voice(3)))], sensitivity: .balanced)
        XCTAssertEqual(named.turns.map(\.speaker.name), [
            "You", "Maya", "Speaker 2", "Speaker 2", "Unidentified speaker", "Unidentified speaker", "Unidentified speaker",
        ], "a short word is whoever was just speaking, or nobody's")
        XCTAssertEqual(named.turns.map(\.isYou), [true, false, false, false, false, false, false])
        XCTAssertEqual(named.turns[2].speakerId, "e:S1", "the same speaker as in the turns before")
        XCTAssertEqual(named.matched, 3)
        XCTAssertEqual(named.unmatched, 2)
        XCTAssertNotEqual(named.turns[4].speaker.id, named.turns[6].speaker.id)
    }

    func testAWeakLikenessIsNotAName() {
        // Halfway between two people, and somewhat like the owner.
        var between = voice(1, 0)
        between[2] = 1
        let named = CatchUpTailAttribution.attributed(
            [tailTurn("x", 0, seconds: 9), tailTurn("y", 20, seconds: 9)], voices: ["x": between, "y": [0.6, 0, 0, 0, 0, 0, 0.8, 0]],
            enrolled: [person("Maya", voice(1, 0)), person("Alex", voice(2, 0)), person("Raj", voice(0, 0), isSelf: true)], known: [], sensitivity: .balanced)
        XCTAssertEqual(Set(named.turns.map(\.speaker.name)), ["Unidentified speaker"])
        XCTAssertEqual(named.matched, 0)
    }

    private func tail(seconds: Double, dual: Bool = false) -> LiveAmbientAudioTail {
        let loud = [Float](repeating: 0.2, count: Int(seconds * 16_000))
        return LiveAmbientAudioTail(sessionId: "e", episodeCreatedAt: now.addingTimeInterval(-seconds), chunks: [
            LiveAudioTailChunk(
                sessionId: "e", episodeCreatedAt: now.addingTimeInterval(-seconds), startSample: 0, micSamples: loud,
                systemSamples: dual ? loud : nil, isOpenSlice: false)
        ])
    }

    private static func words(_ samples: [Float]) -> QuickRecapLiveASRResult {
        let seconds = Double(samples.count) / 16_000
        let words = stride(from: 0.5, to: seconds - 1, by: 0.5).enumerated().map { index, at in
            QuickRecapLiveASRWord(text: "word\(index)", start: at, end: at + 0.4)
        }
        return QuickRecapLiveASRResult(text: words.map(\.text).joined(separator: " "), words: words)
    }

    func testTheTranscriberNamesTheTailAndForgetsItsVoices() async {
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func add(_ n: Int) { lock.withLock { value += n } }
            var total: Int { lock.withLock { value } }
        }
        let measured = Count(), maya = voice(1), entry = person("Maya", voice(1))
        let service = QuickRecapLiveTailTranscriber(
            asr: { Self.words($0) },
            voices: { clips in
                measured.add(clips.count)
                return clips.map { _ in maya }
            }, enrolled: { ([entry], .balanced) })
        let audio = tail(seconds: 40), start = now.addingTimeInterval(-300)
        let first = await service.read(audio, windowStart: start, now: now)
        XCTAssertFalse(first.turns.isEmpty)
        XCTAssertEqual(Set(first.turns.map(\.speakerLabel)), ["Maya"])
        XCTAssertEqual(first.report.voicesMatched, 1)
        XCTAssertEqual(first.report.missingSeconds, 0)
        XCTAssertEqual(first.report.seconds, 40, accuracy: 0.1)
        let once = measured.total
        _ = await service.read(audio, windowStart: start, now: now)
        XCTAssertEqual(measured.total, once, "a voice is measured once")
        service.clearCache()
        _ = await service.read(audio, windowStart: start, now: now)
        XCTAssertEqual(measured.total, 2 * once, "and not kept past a lock")
    }

    /// A2: a dictation model that only takes speech as it is spoken used to make the newest minutes
    /// disappear without a word.
    func testAPieceThatCannotBeReadIsCountedAndTheOthersAreRead() async {
        struct Unreadable: Error {}
        let service = QuickRecapLiveTailTranscriber(asr: { samples in
            // The newest piece is the short one.
            if samples.count < 30 * 16_000 { throw Unreadable() }
            return Self.words(samples)
        })
        let reading = await service.read(tail(seconds: 110), windowStart: now.addingTimeInterval(-300), now: now)
        XCTAssertFalse(reading.turns.isEmpty, "one piece that fails does not end the pass")
        XCTAssertGreaterThan(reading.report.missingSeconds, 10)
        XCTAssertLessThan(reading.report.missingSeconds, 40)
        let busy = QuickRecapLiveTailTranscriber(asr: { _ in nil })
        let nothing = await busy.read(tail(seconds: 60), windowStart: now.addingTimeInterval(-300), now: now)
        XCTAssertEqual(nothing.turns, [])
        XCTAssertEqual(nothing.report.missingSeconds, 60, accuracy: 0.1, "and the reader is told")
    }

    func testAStreamingModelHasSomebodyElseReadTheTail() throws {
        let app = try source("App.swift")
        XCTAssertTrue(app.contains("if await transcriber.isStreamingOnly { return await backup.transcribe(samples, while: isFree) }"))
        let transcriber = try source("Transcriber.swift")
        XCTAssertTrue(transcriber.contains("var isStreamingOnly: Bool { streaming != nil && lab == nil }"))
    }

    func testAMutedPeerWithholdsTheTailAndTheCardSaysSo() async {
        let created = now.addingTimeInterval(-600)
        let doc = MeetingTranscriptDocument(
            id: "e", title: "", createdAt: iso(created), captureMode: .singleMic, speakers: [],
            segments: [segment("a", "Maya", 440, "We should go through the budget once more.")],
            metrics: MeetingQualityMetadata(durationSeconds: 480), isAmbient: true)
        let service = QuickRecapLiveTailTranscriber(asr: { _ in
            XCTFail("a muted peer may be in it")
            return nil
        })
        let now = now, root = folder()
        let snapshot = await service.snapshot(window: .five, liveTail: { _ in nil }, collectCommitted: {
            let live = LiveAmbientRecapInput(
                isEnabled: true, isVaultLocked: false, hasActiveLockedEpisode: false, activeDocument: doc, isTailWithheld: true)
            return (QuickRecapCollector.collect(window: .five, now: now, liveAmbient: live, meetingsRoot: root), live)
        }, now: now)
        XCTAssertEqual(snapshot.tail.missingSeconds, 120, accuracy: 1)
        guard case .ready(let summary) = QuickRecapSummarizer.quick(snapshot).state else { return XCTFail("something was said") }
        XCTAssertEqual(summary.digest.coverageLines, ["About 2 minutes of audio isn’t transcribed yet."])
    }

    func testYourVoiceIDOnDiskIsYouInTheLiveEpisode() {
        let root = folder(), created = now.addingTimeInterval(-120)
        func doc(isYou: Bool) -> MeetingTranscriptDocument {
            MeetingTranscriptDocument(
                id: "e", title: "", createdAt: iso(created), captureMode: .singleMic,
                speakers: [MeetingSpeaker(id: "S0", displayName: isYou ? "Raj" : "Speaker 1", isYou: isYou)],
                segments: [segment("a", "Speaker 1", 10, "I will send it tonight.", speaker: "S0")],
                metrics: MeetingQualityMetadata(durationSeconds: 60), isAmbient: true)
        }
        let dir = root.appendingPathComponent("e")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? MeetingStore.saveTranscript(doc(isYou: true), in: dir)
        let live = LiveAmbientRecapInput(isEnabled: true, isVaultLocked: false, hasActiveLockedEpisode: false, activeDocument: doc(isYou: false))
        let turns = QuickRecapCollector.collectTurns(windowSeconds: 300, now: now, liveAmbient: live, meetingsRoot: root, isSessionEncrypted: { _ in false }).turns
        XCTAssertEqual(turns.map(\.speaker), [.you])
    }

    // MARK: - Engines and the cache (A1)

    private func snapshot(_ text: String? = nil) -> QuickRecapActivitySnapshot {
        let long = text ?? "I want to move the launch to Thursday because the review takes longer than we thought, and the onboarding screens are still "
            + "missing two pictures that Marco has promised us since last week. If they are not there by tomorrow we go without them, because the "
            + "press list goes out in the afternoon and nobody wants to explain to the agency why the date has moved for the third time this month."
        return QuickRecapCollector.makeSnapshot(
            window: .five, now: now, turns: [QuickRecapTurn(
                id: "a", sessionId: "s", isAmbient: true, isLiveMeeting: false, speakerLabel: "Priya", text: long,
                timestamp: now.addingTimeInterval(-100), endTimestamp: now.addingTimeInterval(-60), sessionOffsetSeconds: 5)],
            lockedAmbientCount: 0, ambientIsEnabled: true, activeMeetingSessionId: nil, meetingIsRecording: false)
    }

    private struct Apple: YapCatchUpEngine {
        let id = YapCatchUpEngineID.appleIntelligence
        let modelName: String? = nil
        let contextSize = 4_096
        let answerTimeout: TimeInterval = 5
        let totalTimeout: TimeInterval = 5
        var blocked: YapCatchUpFailure?
        func unavailability(for sample: String) async -> YapCatchUpFailure? { blocked }
        func answer(_ prompt: YapCatchUpPrompt) async -> Result<String, YapCatchUpFailure> {
            .success(#"{"gist":"Priya wants to move the launch to Thursday.","positions":[]}"#)
        }
    }

    func testQuotesThatStandInForAColdModelAreNotKept() async {
        final class Local: @unchecked Sendable {
            private let lock = NSLock()
            private var asked = 0
            func next() -> Int { lock.withLock { asked += 1; return asked } }
        }
        let local = Local()
        let summarizer = QuickRecapSummarizer(localComplete: { _, _, _ in
            local.next() == 1 ? .failure(.engineCold) : .success(#"{"gist":"Priya wants to move the launch to Thursday.","positions":[]}"#)
        }, modelLabelProvider: { "Gemma 4 E2B" })
        let snapshot = snapshot()
        guard case .ready(let first) = await summarizer.summarize(snapshot, now: now).state else { return XCTFail("quotes") }
        XCTAssertEqual(first.digest.engine, .extractive)
        XCTAssertNil(summarizer.cachedSummary(for: snapshot.cacheKey, now: now), "opened again, the model is asked again")
        guard case .ready(let second) = await summarizer.summarize(snapshot, now: now).state else { return XCTFail("a summary") }
        XCTAssertEqual(second.digest.engine, .yapLocal)
        XCTAssertEqual(second.digest.engineLabel(on: "this Mac"), "Yap Local · Gemma 4 E2B")
        XCTAssertNotNil(summarizer.cachedSummary(for: snapshot.cacheKey, now: now))
        summarizer.clearCache()
        XCTAssertNil(summarizer.cachedSummary(for: snapshot.cacheKey, now: now))
    }

    func testAppleIntelligenceComesFirstAndYapsOwnModelBehindIt() async {
        let summarizer = QuickRecapSummarizer(localComplete: { _, _, _ in
            .success(#"{"gist":"Priya wants to move the launch to Thursday.","positions":[]}"#)
        }, modelLabelProvider: { "Gemma 4 E2B" })
        func engine() async -> YapCatchUpEngineID? {
            guard case .ready(let summary) = await summarizer.summarize(snapshot(), now: now).state else { return nil }
            return summary.digest.engine
        }
        var written = await engine()
        XCTAssertEqual(written, .yapLocal, "nobody handed Apple's over")
        summarizer.use(apple: Apple())
        written = await engine()
        XCTAssertEqual(written, .appleIntelligence, "and what the other wrote is not shown instead")
        for reason in [YapCatchUpFailure.optedOut, .privacyClosed, .modelNotReady] {
            summarizer.use(apple: Apple(blocked: reason))
            written = await engine()
            XCTAssertEqual(written, .yapLocal, "\(reason)")
        }
    }

    /// Vault, Privacy Mute and the screen lock each close Apple's model, and one that came and went
    /// while it was thinking takes its answer back.
    func testAPassThatIsTakenBackMeansNoAnswer() async {
        let epoch = MacPrivacyEpoch()
        final class Locks: @unchecked Sendable {
            private let lock = NSLock()
            private var state = MacSystemPrivacy.open
            var value: MacSystemPrivacy {
                get { lock.withLock { state } }
                set { lock.withLock { state = newValue } }
            }
        }
        let locks = Locks()
        let pass: YapCatchUpAppleEngine.Pass = {
            MacPrivacyPass(privacy: { locks.value }, epoch: { epoch.count }).map { pass in { pass.isValid } }
        }
        let engine = YapCatchUpAppleEngine(isWanted: { true }, pass: pass)
        for closed in [
            MacSystemPrivacy(privacyLocked: true, vaultLocked: false, macLocked: false), MacSystemPrivacy(privacyLocked: false, vaultLocked: true, macLocked: false),
            MacSystemPrivacy(privacyLocked: false, vaultLocked: false, macLocked: true),
        ] {
            locks.value = closed
            let why = await engine.unavailability(for: "anything")
            XCTAssertEqual(why, .privacyClosed)
            let answer = await engine.answer(YapCatchUpPrompt(answer: .notes, instructions: "", text: "secret", sample: "", maxTokens: 1))
            guard case .failure(.privacyClosed) = answer else { return XCTFail("shown to the model") }
        }
        locks.value = .open
        let given = pass()
        XCTAssertEqual(given?(), true)
        epoch.advance()
        XCTAssertEqual(given?(), false, "it was locked meanwhile, if only for a moment")
        let off = await YapCatchUpAppleEngine(isWanted: { false }, pass: pass).unavailability(for: "anything")
        XCTAssertEqual(off, .optedOut)
    }

    func testTheSwitchIsOnUntilItIsSwitchedOff() throws {
        XCTAssertTrue(MacCraftConfig().appleIntelligenceForSummaries)
        for json in ["{}", #"{"system":{"craft":{}}}"#, #"{"system":{"craft":{"appleIntelligenceForSummaries":"maybe","trackpadFeedback":false}}}"#] {
            XCTAssertTrue(try JSONDecoder().decode(Config.self, from: Data(json.utf8)).system.craft.appleIntelligenceForSummaries, json)
        }
        var config = Config()
        config.system.craft.appleIntelligenceForSummaries = false
        let read = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        XCTAssertFalse(read.system.craft.appleIntelligenceForSummaries)
        XCTAssertTrue(read.system.craft.systemLanguageModel, "the one for dictation is another")
        XCTAssertTrue(try source("SettingsWindow.swift").contains("Toggle(isOn: binding(\\.system.craft.appleIntelligenceForSummaries)) {\n                Text(\"Use Apple Intelligence\")"))
    }

    func testTheLocalModelSaysWhyItGaveNoAnswer() async {
        let cold = await SpeechRewriter().completeDetailed(messages: [["role": "user", "content": "x"]], maxTokens: 1)
        XCTAssertEqual(cold, .failure(.engineCold))
        let nothing = await SpeechRewriter().complete(messages: [["role": "user", "content": "x"]], maxTokens: 1)
        XCTAssertNil(nothing)
    }

    // MARK: - The panel (A6, A7)

    @MainActor
    func testASharedScreenDoesNotShowThePanel() {
        XCTAssertEqual(QuickRecapController().ensurePanel().sharingType, .none)
    }

    @MainActor
    func testTheQuotesComeFirstAndTheCardAfterThem() async throws {
        let gate = DispatchSemaphore(value: 0)
        let summarizer = QuickRecapSummarizer(localComplete: { _, _, _ in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { gate.wait(); done.resume() }
            }
            return .success(#"{"gist":"Priya wants to move the launch to Thursday.","positions":[]}"#)
        })
        let controller = QuickRecapController(summarizer: summarizer)
        let snapshot = snapshot()
        controller.collectSnapshot = { _, _, _ in snapshot }
        controller.show(window: .five)
        defer { controller.hide() }
        try await until { controller.model.isImproving }
        guard case .ready(let quick)? = controller.model.result?.state else { return XCTFail("quotes at once") }
        XCTAssertEqual(quick.digest.engine, .extractive)
        XCTAssertFalse(controller.model.isLoading)
        gate.signal()
        try await until { !controller.model.isImproving }
        guard case .ready(let card)? = controller.model.result?.state else { return XCTFail("the card") }
        XCTAssertEqual(card.digest.engine, .yapLocal)
    }

    @MainActor
    func testALockEmptiesEvenAPinnedPanelAndWhatIsStillBeingWritten() async throws {
        for isPinned in [true, false] {
            let gate = DispatchSemaphore(value: 0)
            let summarizer = QuickRecapSummarizer(localComplete: { _, _, _ in
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().async { gate.wait(); done.resume() }
                }
                return .success(#"{"gist":"Priya wants to move the launch to Thursday.","positions":[]}"#)
            })
            let controller = QuickRecapController(summarizer: summarizer)
            let snapshot = snapshot()
            controller.collectSnapshot = { _, _, _ in snapshot }
            controller.show(window: .five)
            controller.model.isPinned = isPinned
            try await until { controller.model.isImproving }
            controller.privacyClosed()
            XCTAssertNil(controller.model.result)
            XCTAssertEqual(controller.isVisible, isPinned, "a pinned panel stays, with nothing in it")
            XCTAssertEqual(controller.model.isBlanked, isPinned)
            gate.signal()
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertNil(controller.model.result, "what was being written does not come back")
            XCTAssertNil(summarizer.cachedSummary(for: snapshot.cacheKey, now: now))
            controller.hide()
            XCTAssertNil(controller.model.result)
        }
    }

    @MainActor
    private func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition())
    }

    /// Every way to lock or forget goes through the one function that empties Catch-Up.
    func testEveryLockAndForgetReachesCatchUp() throws {
        let app = try source("App.swift")
        XCTAssertEqual(app.components(separatedBy: "catchUpPrivacyClosed()").count - 1, 6, "the function, the locks, and both ways to forget, before and after")
        for cleared in ["quickRecapLiveTail?.clearCache()", "remoteRecapSummarizer.clearCache()", "quickRecapController.privacyClosed()"] {
            XCTAssertTrue(app.contains(cleared), cleared)
        }
    }

    // MARK: - What an iPhone is told (F4)

    private func recap() -> PhoneSyncRemoteRecap {
        guard case .ready(let summary) = QuickRecapSummarizer.quick(snapshot()).state else { return PhoneSyncRemoteRecap() }
        return PhoneSyncRemoteRecap(recentLine: "line", bullets: summary.bullets, catchUp: summary.digest)
    }

    private func status(_ recap: PhoneSyncRemoteRecap?, vault: Bool = false, mode: PhoneSyncRemoteMode = .ambient) -> PhoneSyncRemoteStatus {
        PhoneSyncRemote.status(
            macId: "M", macName: "Mac", session: PhoneSyncRemoteSession(mode: mode, vaultLocked: vault), recap: recap, window: .five, now: now)
    }

    func testAnIPhoneGetsWhoSaidWhatAndAnOlderOneItsBullets() throws {
        let sent = try JSONEncoder().encode(status(recap()))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        let catchUp = try XCTUnwrap(object["catchUp"] as? [String: Any])
        for key in ["speakers", "speakerCount", "turnCount", "engine", "partialCoverage", "turns", "card"] { XCTAssertNotNil(catchUp[key], key) }
        XCTAssertEqual((catchUp["speakers"] as? [[String: Any]])?.count, 1)

        /// The status as the iPhone app before this one reads it.
        struct Before: Decodable {
            var macId: String, mode: String, vaultLocked: Bool, recentLine: String?, catchUpWindowMinutes: Int, catchUpBullets: [String]
        }
        let before = try JSONDecoder().decode(Before.self, from: sent)
        XCTAssertEqual(before.catchUpWindowMinutes, 5)
        XCTAssertFalse(before.catchUpBullets.isEmpty)
        XCTAssertTrue(before.catchUpBullets[0].hasPrefix("Priya: "))
        // Without one the key is not there at all, as before.
        let bare = try JSONSerialization.jsonObject(with: JSONEncoder().encode(status(nil))) as? [String: Any]
        XCTAssertNil(bare?["catchUp"])
    }

    func testTheVaultSendsNoWordNoNameAndNoCount() throws {
        var leaky = status(recap(), vault: true)
        XCTAssertNil(leaky.catchUp)
        // Not even one somebody put there by hand.
        leaky.catchUp = recap().catchUp
        for closed in [status(recap(), vault: true), status(PhoneSyncRemoteRecap(recentLine: "x", bullets: ["y"], catchUp: recap().catchUp, vaultLocked: true)), leaky] {
            let text = String(decoding: try JSONEncoder().encode(closed), as: UTF8.self)
            XCTAssertFalse(text.contains("catchUp\""), text)
            for word in ["Priya", "Thursday", "Marco", "speakers", "turnCount"] { XCTAssertFalse(text.contains(word), word) }
        }
        XCTAssertNil(status(recap(), mode: .idle).catchUp)
        XCTAssertNil(PhoneSyncRemoteRecap.locked.catchUp)
    }

    func testWhatIsLiveOnThisMacHasACardToo() {
        let meeting = LiveMeetingRecapInput(
            sessionId: "m", title: "", startedAt: now.addingTimeInterval(-100), baseSeconds: 0, currentSessionSeconds: 100,
            segments: [segment("a", "Raj", 80, "Did the build finish overnight?", speaker: "YOU")])
        let live = PhoneSyncRemoteRecapEngine.live(window: .five, now: now, activeMeeting: meeting, liveAmbient: nil, ambientVaultEnabled: false)
        XCTAssertEqual(live.catchUp?.speakers.map(\.speaker), [.you])
        XCTAssertEqual(live.catchUp?.turnCount, 1)
        XCTAssertNil(PhoneSyncRemoteRecapEngine.live(window: .five, now: now, activeMeeting: meeting, liveAmbient: nil, ambientVaultEnabled: true).catchUp)
    }

    // MARK: - Forgotten or muted while an iPhone waits

    private func ambient() -> AmbientRecordingController {
        let root = folder()
        return AmbientRecordingController(hardwareEnabled: false, finalizeQueue: .global(qos: .userInitiated), storage: .init(
            meetingsRoot: root.appendingPathComponent("Meetings"), cuesURL: root.appendingPathComponent("cues.json"),
            loopsURL: root.appendingPathComponent("loops.json"), mediaRoot: root.appendingPathComponent("media"),
            homeCoversDir: root.appendingPathComponent("covers"), agentContextURL: root.appendingPathComponent("recent.md"),
            attachmentsRoot: root.appendingPathComponent("attachments")))
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var total: Int { lock.withLock { value } }
    }

    /// Apple's model, which something happens to while it is reading. Like the real one it takes its
    /// answer back when its pass is.
    private struct Interrupted: YapCatchUpEngine {
        let id = YapCatchUpEngineID.appleIntelligence
        let modelName: String? = nil
        let contextSize = 4_096
        let answerTimeout: TimeInterval = 5
        let totalTimeout: TimeInterval = 5
        let pass: MacPrivacyPass?
        let meanwhile: @Sendable () -> Void
        func unavailability(for sample: String) async -> YapCatchUpFailure? { nil }
        func answer(_ prompt: YapCatchUpPrompt) async -> Result<String, YapCatchUpFailure> {
            meanwhile()
            return pass?.isValid == true
                ? .success(#"{"gist":"Priya wants to move the launch to Thursday.","positions":[]}"#) : .failure(.privacyClosed)
        }
    }

    /// Forget Recent Audio, Forget This Moment and Privacy Mute, each at the worst time: with Apple's
    /// model reading, and with Yap's own.
    func testWhatIsForgottenOrMutedMeanwhileIsNotToldToAnIPhone() async throws {
        let ways: [(name: String, act: (@Sendable (AmbientRecordingController) -> Void)?)] = [
            ("nothing", nil), ("forget", { $0.forget(.last15Minutes) }), ("moment", { $0.forgetSession(id: "s") }),
            ("mute", { $0.setPrivacyMuted(true) }),
            ("mute, and off again", { $0.setPrivacyMuted(true); $0.setPrivacyMuted(false) }),
        ]
        for (name, act) in ways {
            for asksApple in [true, false] {
                let controller = ambient(), epoch = MacPrivacyEpoch(), local = Count()
                defer { controller.stop() }
                controller.onPrivacyClosing = { epoch.advance() }
                let pass = PhoneSyncRemoteRecapEngine.pass(ambient: controller, epoch: epoch)
                XCTAssertNotNil(pass)
                let meanwhile: @Sendable () -> Void = { act?(controller) }
                let summarizer = QuickRecapSummarizer(localComplete: { _, _, _ in
                    local.add()
                    if !asksApple { meanwhile() }
                    return .success(#"{"gist":"Priya wants to move the launch to Thursday.","positions":[]}"#)
                }, apple: asksApple ? Interrupted(pass: pass, meanwhile: meanwhile) : nil)
                let snapshot = snapshot()
                let recap = await PhoneSyncRemoteRecapEngine.unlessWithdrawn(pass) { _ in
                    // The vault stays off: it is not what keeps this back.
                    await PhoneSyncRemoteRecapEngine.full(snapshot, summarizer: summarizer, vaultLocked: { false })
                }
                let what = "\(name), \(asksApple ? "Apple's" : "Yap's own")"
                XCTAssertEqual(local.total, asksApple ? 0 : 1, what)
                guard act != nil else {
                    XCTAssertNotNil(recap.catchUp, what)
                    XCTAssertNotNil(recap.recentLine, what)
                    continue
                }
                XCTAssertEqual(recap, PhoneSyncRemoteRecap(), what)
                XCTAssertNil(status(recap).catchUp, what)
                XCTAssertFalse(status(recap).vaultLocked, "nothing is said of a vault that is off")
            }
        }
    }

    func testWhileAmbientIsMutedOrForgettingNothingIsReadForAnIPhone() async {
        let controller = ambient(), epoch = MacPrivacyEpoch(), work = Count()
        defer { controller.stop() }
        func ask() async -> PhoneSyncRemoteRecap {
            await PhoneSyncRemoteRecapEngine.unlessWithdrawn(PhoneSyncRemoteRecapEngine.pass(ambient: controller, epoch: epoch)) { _ in
                work.add()
                return self.recap()
            }
        }
        controller.setPrivacyMuted(true)
        var told = await ask()
        XCTAssertEqual(told, PhoneSyncRemoteRecap())
        XCTAssertEqual(work.total, 0)
        controller.setPrivacyMuted(false)
        _ = controller.liveRecapInput()
        told = await ask()
        XCTAssertNotNil(told.catchUp)
        // Until what is forgotten is off the disk it could still be read there.
        for forget in [{ (done: @escaping () -> Void) in controller.forget(.lastHour) { _ in done() } },
                       { (done: @escaping () -> Void) in controller.forgetSession(id: "none") { _ in done() } }] {
            let gone = expectation(description: "gone")
            forget { gone.fulfill() }
            await fulfillment(of: [gone], timeout: 20)
            XCTAssertFalse(controller.isForgetting)
            told = await ask()
            XCTAssertNotNil(told.catchUp)
        }
    }

    /// A panel or an iPhone gets neither a card nor the turns it would have been made of.
    func testASummaryThatIsWithdrawnHasNothingInIt() async {
        let local = Count()
        let summarizer = QuickRecapSummarizer(localComplete: { _, _, _ in
            local.add()
            return .failure(.failed)
        }, apple: Interrupted(pass: nil, meanwhile: {}))
        let snapshot = snapshot()
        let result = await summarizer.summarize(snapshot, now: now)
        XCTAssertEqual(result.state, .empty(ambientEnabled: true, meetingRecording: false))
        XCTAssertEqual(result.snapshot.turns, [])
        XCTAssertEqual(local.total, 0)
        XCTAssertNil(summarizer.cachedSummary(for: snapshot.cacheKey, now: now))
    }

    func testTheAppAsksForThePassAroundTheWholeRecap() throws {
        let app = try source("App.swift")
        let start = try XCTUnwrap(app.range(of: "private func phoneSyncRemoteRecap("))
        let body = app[start.upperBound...].prefix(3_200)
        for part in [
            "PhoneSyncRemoteRecapEngine.unlessWithdrawn(", "PhoneSyncRemoteRecapEngine.pass(ambient: ambientCtrl, epoch: systemPrivacyEpoch)",
            "guard pass.isValid else { return true }", "withheldWhile: isClosed", "vaultLocked: isClosed)",
            "shutter.acceptResponse(ticket: ticket, value: told) ?? .locked",
        ] { XCTAssertTrue(body.contains(part), part) }
    }

    private func source(_ name: String) throws -> String {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/yap-helper")
        return try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
    }
}
