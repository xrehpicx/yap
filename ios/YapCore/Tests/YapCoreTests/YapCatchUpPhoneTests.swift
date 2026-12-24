import Foundation
import XCTest

@testable import YapCore

/// Quick Catch-Up on the iPhone: with and without a language model, from a paired Mac, and whose
/// voice was heard in Ambient Listening. What both platforms share is in `YapCatchUpCoreTests`.
final class YapCatchUpPhoneTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    private lazy var turns: [YapTranscriptTurn] = [
            ("Priya", 240, "I want to move the launch to Thursday because the App Store review takes longer than we thought."),
            ("You", 220, "Thursday works for me but the onboarding screens are not finished yet, two pictures are still missing."),
            ("Speaker", 200, "The agency is waiting for the press list and they have asked for it twice since Monday."),
            ("Speaker 2", 180, "I can finish the onboarding screens by Wednesday night if somebody else takes the billing bug."),
            ("Priya", 60, "Okay then we have decided, the launch is on Thursday."),
        ].map { YapTranscriptTurn(speaker: $0.0, text: $0.2, timestamp: now.addingTimeInterval(-$0.1)) }

    private final class Model: YapCatchUpEngine, @unchecked Sendable {
        let id = YapCatchUpEngineID.appleIntelligence
        let modelName: String? = nil
        let contextSize = 4_096
        let answerTimeout: TimeInterval = 5
        let totalTimeout: TimeInterval = 5
        private let lock = NSLock()
        private var count = 0
        private var why: YapCatchUpFailure?
        private var closes = false
        /// Privacy Lock comes on while it is reading.
        var closesMeanwhile: Bool {
            get { lock.withLock { closes } }
            set { lock.withLock { closes = newValue } }
        }
        var asked: Int { lock.withLock { count } }
        var blocked: YapCatchUpFailure? {
            get { lock.withLock { why } }
            set { lock.withLock { why = newValue } }
        }
        func unavailability(for sample: String) async -> YapCatchUpFailure? { blocked }
        func answer(_ prompt: YapCatchUpPrompt) async -> Result<String, YapCatchUpFailure> {
            lock.withLock { count += 1 }
            if closesMeanwhile { return .failure(.privacyClosed) }
            return .success(#"""
                {"gist":"Priya wants the launch on Thursday.","decisions":[{"turn":"t5","text":"Priya says the launch is on Thursday."}],
                "positions":[{"turn":"t3","text":"Unidentified speaker says the agency is waiting for the press list."}]}
                """#)
        }
    }

    // MARK: - The engine

    func testTheModelWritesItAndTheQuotesStandInMeanwhile() async throws {
        let model = Model(), engine = YapQuickRecapEngine(models: [model])
        let quick = engine.summarize(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(quick.digest?.engine, .extractive)
        XCTAssertEqual(quick.speakers, ["Priya", "You", "Unidentified speaker", "Speaker 2"])
        XCTAssertEqual(model.asked, 0, "quoting asks no model")

        let written = await engine.summarizeAsync(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(written.digest?.engine, .appleIntelligence)
        XCTAssertEqual(written.bullets, [
            "Priya wants the launch on Thursday.", "Decision (Priya): says the launch is on Thursday.",
            "Unidentified speaker says the agency is waiting for the press list.",
        ])
        XCTAssertEqual(written.spokenText, "Priya wants the launch on Thursday.")
        XCTAssertFalse(written.spokenText.contains("turns"))
        _ = await engine.summarizeAsync(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(model.asked, 1, "the second time it is there already")
        engine.clearCache()
        _ = await engine.summarizeAsync(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(model.asked, 2)
        // The Live Activity quotes, whatever a model wrote.
        XCTAssertEqual(engine.summarizeExtractive(turns: turns, window: .fiveMinutes, now: now).digest?.engine, .extractive)
    }

    func testAModelThatIsNotReadyIsAskedAgainAndSaysWhy() async {
        let model = Model(), engine = YapQuickRecapEngine(models: [model])
        model.blocked = .modelNotReady
        let first = await engine.summarizeAsync(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(first.digest?.engine, .extractive)
        XCTAssertEqual(first.digest?.engineExplanation, "Apple Intelligence is still downloading.")
        XCTAssertFalse(first.bullets.isEmpty)
        model.blocked = nil
        let second = await engine.summarizeAsync(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(second.digest?.engine, .appleIntelligence)
        // Switched off in Settings: the same, and nothing is asked.
        let off = Model()
        off.blocked = .optedOut
        let quoted = await YapQuickRecapEngine(models: [off]).summarizeAsync(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(quoted.digest?.engine, .extractive)
        XCTAssertEqual(off.asked, 0)
    }

    func testUnderPrivacyLockThereIsNoCardAndNoModel() async {
        let model = Model(), engine = YapQuickRecapEngine(models: [model])
        for summary in [
            engine.summarize(turns: turns, window: .fiveMinutes, now: now, privacyLockEnabled: true),
            await engine.summarizeAsync(turns: turns, window: .fiveMinutes, now: now, privacyLockEnabled: true),
        ] {
            XCTAssertNil(summary.digest)
            XCTAssertEqual(summary.bullets, [])
            XCTAssertFalse(summary.spokenText.contains("Priya"))
        }
        XCTAssertEqual(model.asked, 0)
    }

    func testALockWhileTheModelReadsLeavesNothingOfIt() async {
        let model = Model(), engine = YapQuickRecapEngine(models: [model])
        model.closesMeanwhile = true
        let summary = await engine.summarizeAsync(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(model.asked, 1)
        XCTAssertNil(summary.digest)
        XCTAssertEqual(summary.bullets, [])
        XCTAssertEqual(summary.speakers, [])
        XCTAssertTrue(summary.isPrivacyLocked)
    }

    func testAVoiceNobodyKnowsIsNotOneMoreSpeaker() {
        let two = [
            YapTranscriptTurn(speaker: "Priya", text: "I want to move the launch to Thursday.", timestamp: now.addingTimeInterval(-60)),
            YapTranscriptTurn(speaker: "Speaker", text: "The agency is waiting for the press list.", timestamp: now.addingTimeInterval(-40)),
        ]
        let summary = YapQuickRecapEngine().summarize(turns: two, window: .fiveMinutes, now: now)
        XCTAssertEqual(summary.speakerCount, 1)
        XCTAssertEqual(summary.speakerCount, summary.digest?.speakerCount)
        XCTAssertEqual(summary.speakers, ["Priya", "Unidentified speaker"], "both are still listed")
        XCTAssertTrue(summary.headline.hasSuffix("across 1 speaker"), summary.headline)
        let alone = YapQuickRecapEngine().summarize(turns: [two[1]], window: .fiveMinutes, now: now)
        XCTAssertEqual(alone.speakerCount, 1, "somebody did speak")
    }

    // MARK: - From a Mac

    private func status(_ digest: YapCatchUpDigest?, vault: Bool = false) -> YapRemoteMacStatus {
        YapRemoteMacStatus(
            macId: "M", macName: "Studio", mode: .ambient, vaultLocked: vault, catchUpWindowMinutes: 5, catchUpBullets: ["Priya: Thursday"],
            catchUp: digest, updatedAt: 5)
    }

    private var digest: YapCatchUpDigest? { YapQuickRecapEngine().summarize(turns: turns, window: .fiveMinutes, now: now).digest }

    func testAMacsSummaryHasItsSpeakersItsCountsAndItsTurns() throws {
        let sent = try JSONEncoder().encode(status(digest))
        let read = try YapRemoteMacStatus.decode(from: sent, privacyLocked: false)
        XCTAssertEqual(read, status(digest))
        let summary = YapCatchUpSummary.fromPairedComputer(read, computerName: "Studio", window: .fiveMinutes, privacyLocked: false, now: now)
        XCTAssertEqual(summary.turnCount, 5)
        XCTAssertEqual(summary.speakerCount, 3, "a voice nobody knows may be one of them")
        XCTAssertEqual(summary.speakers, ["Priya", "You", "Unidentified speaker", "Speaker 2"])
        XCTAssertEqual(summary.digest?.turns.count, 5)
        XCTAssertEqual(summary.engineDescription, "From Studio")
    }

    func testAMacFromBeforeThatStillWorks() throws {
        let old = #"{"macId":"M","macName":"Studio","mode":"ambient","catchUpWindowMinutes":5,"catchUpBullets":["Ship on Friday"],"updatedAt":1}"#
        let read = try YapRemoteMacStatus.decode(from: Data(old.utf8), privacyLocked: false)
        XCTAssertNil(read.catchUp)
        let summary = YapCatchUpSummary.fromPairedComputer(read, computerName: "Studio", window: .fiveMinutes, privacyLocked: false, now: now)
        XCTAssertEqual(summary.bullets, ["Ship on Friday"])
        XCTAssertEqual(summary.turnCount, 0)
        // A broken one costs itself and nothing else.
        let broken = #"{"macName":"Studio","mode":"ambient","catchUpBullets":["Ship on Friday"],"catchUp":{"card":7},"updatedAt":1}"#
        XCTAssertEqual(try YapRemoteMacStatus.decode(from: Data(broken.utf8), privacyLocked: false).catchUpBullets, ["Ship on Friday"])
    }

    func testALockedVaultOrPrivacyLockKeepsNothingOfIt() throws {
        let leaking = Data(String(decoding: try JSONEncoder().encode(status(digest)), as: UTF8.self)
            .replacingOccurrences(of: #""vaultLocked":false"#, with: #""vaultLocked":true"#).utf8)
        XCTAssertNil(try YapRemoteMacStatus.decode(from: leaking, privacyLocked: false).catchUp, "a Mac that sends it all the same")
        XCTAssertNil(try YapRemoteMacStatus.decode(from: JSONEncoder().encode(status(digest)), privacyLocked: true).catchUp)
        XCTAssertNil(status(digest, vault: true).catchUp)
        XCTAssertNil(status(digest).redacted().catchUp)
        var edited = status(nil, vault: true)
        edited.catchUp = digest
        XCTAssertNil(edited.catchUp)
        for hidden in [try status(digest).encode(privacyLocked: true), try JSONEncoder().encode(status(digest, vault: true))] {
            let text = String(decoding: hidden, as: UTF8.self)
            for word in ["Priya", "Thursday", "speakers", "turnCount"] { XCTAssertFalse(text.contains(word), word) }
        }
        let locked = YapCatchUpSummary.fromPairedComputer(status(digest), computerName: "Studio", window: .fiveMinutes, privacyLocked: true, now: now)
        XCTAssertNil(locked.digest)
        XCTAssertEqual(locked.speakers, [])
        XCTAssertEqual(locked.turnCount, 0)
    }

    // MARK: - Whose voice (A10)

    private func voice(_ axis: Int, seconds: Double = 3, engine: YapSpeakerEngine = .neural) -> YapVoiceprint {
        var vector = [Float](repeating: 0.02, count: 16)
        vector[axis] = 1
        return YapVoiceprint(engine: engine, vector: vector, speechSeconds: seconds)
    }

    func testAmbientSpeakersAreToldApartAndRecognized() {
        var session = YapAmbientSpeakerSession()
        let maya = voice(2).vector
        func say(_ voiceprint: YapVoiceprint?, at: TimeInterval) -> String? {
            session.speaker(for: voiceprint, turnID: UUID(), at: now.addingTimeInterval(at)) {
                YapMobileSpeakerClusterer.cosine($0, maya) > 0.9 ? "Maya" : nil
            }
        }
        XCTAssertNil(say(nil, at: 0), "nobody has been heard")
        XCTAssertEqual(say(voice(0), at: 1), "Speaker 1")
        XCTAssertEqual(say(voice(2), at: 5), "Maya")
        XCTAssertEqual(say(voice(0), at: 9), "Speaker 1")
        XCTAssertEqual(say(nil, at: 12), "Speaker 1", "a word too short to have a voice")
        XCTAssertNil(say(nil, at: 60), "that was too long ago to say")
        XCTAssertTrue(session.hasVoiceprints)
        // Half an hour of silence, and nobody is assumed to be who they were.
        XCTAssertEqual(say(voice(5), at: 60 + 30 * 60), "Speaker 1")
        // Another way of measuring means other numbers.
        XCTAssertEqual(say(voice(7, engine: .acoustic), at: 61 + 30 * 60), "Speaker 1")
    }

    func testVoicesOfAmbientListeningStayInMemoryAndGoWithTheLock() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        XCTAssertTrue(bridge.contains("if settings.privacyLockEnabled { forgetAmbientVoices() }"))
        XCTAssertTrue(bridge.contains("ambientEndedAt = Date()\n        forgetAmbientVoices()"))
        XCTAssertTrue(bridge.contains("guard !settings.privacyLockEnabled else { return nil }\n        return ambientSpeakers.speaker("))
        let speech = try source("Yap/Services/YapSpeechService.swift")
        XCTAssertTrue(speech.contains("guard captured.meetingId == nil, !YapSharedStore.shared.loadPrivacyLockEnabled() else { return nil }"))
        let session = try source("YapCore/Sources/YapCore/YapAmbientSpeakerSession.swift")
        for saved in ["Codable", "write(", "UserDefaults", "FileManager", "yapLog"] { XCTAssertFalse(session.contains(saved), saved) }
    }

    /// Deleting what somebody said takes their voice, and with the last of it their name.
    func testADeletedTurnTakesItsVoiceAndItsNameWithIt() {
        var session = YapAmbientSpeakerSession()
        var known: [String: [Float]] = ["Maya": voice(2).vector]
        func say(_ axis: Int, _ id: UUID, at: TimeInterval) -> String? {
            session.speaker(for: voice(axis), turnID: id, at: now.addingTimeInterval(at)) { heard in
                known.first { YapMobileSpeakerClusterer.cosine(heard, $0.value) > 0.9 }?.key
            }
        }
        let first = UUID(), second = UUID(), other = UUID()
        XCTAssertEqual(say(2, first, at: 0), "Maya")
        XCTAssertEqual(say(0, other, at: 4), "Speaker 2")
        XCTAssertEqual(say(2, second, at: 8), "Maya")
        known = [:]
        session.remove(turnID: first)
        XCTAssertEqual(say(2, first, at: 12), "Maya", "something else they said is still there")
        session.remove(turnID: first)
        session.remove(turnID: second)
        XCTAssertNil(session.speaker(for: nil, turnID: UUID(), at: now.addingTimeInterval(13)) { _ in nil }, "nor were they just speaking")
        XCTAssertEqual(say(0, UUID(), at: 14), "Speaker 2", "the others stay who they are")
        XCTAssertEqual(say(2, UUID(), at: 16), "Speaker 1", "nobody knows that voice any more")
        session.remove(turnID: UUID())
        XCTAssertTrue(session.hasVoiceprints)
    }

    func testAForgottenTurnIsTakenOutOfTheAverage() {
        var clusterer = YapMobileSpeakerClusterer(engine: .neural)
        var leaning = voice(1).vector
        leaning[3] = 0.9
        let kept = UUID(), gone = UUID(), short = UUID()
        XCTAssertEqual(clusterer.assign(voice(1), turnID: kept), 0)
        let alone = clusterer.clusters[0].centroid
        XCTAssertEqual(clusterer.assign(YapVoiceprint(engine: .neural, vector: leaning, speechSeconds: 8), turnID: gone), 0)
        XCTAssertLessThan(YapMobileSpeakerClusterer.cosine(clusterer.clusters[0].centroid, alone), 0.95)
        // Too short to be anybody: counted with whoever it is most like, and not averaged.
        XCTAssertEqual(clusterer.assign(voice(9, seconds: 0.5), turnID: short), 0)
        XCTAssertNil(clusterer.forget(turnID: gone))
        XCTAssertEqual(YapMobileSpeakerClusterer.cosine(clusterer.clusters[0].centroid, alone), 1, accuracy: 0.0001)
        XCTAssertEqual(clusterer.clusters[0].count, 2)
        XCTAssertEqual(clusterer.forget(turnID: kept), 0)
        XCTAssertTrue(clusterer.isEmpty)
        XCTAssertEqual(clusterer.clusters[0].sum, [])
    }

    /// Clearing, deleting, forgetting somebody and turning Remember Voices off all reach the voices
    /// Ambient Listening has in memory.
    func testEveryWayToForgetReachesTheVoicesOfAmbientListening() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift"), people = try source("Yap/Services/YapPeopleModel.swift")
        func body(_ start: String, in text: String) throws -> Substring {
            let rest = text[try XCTUnwrap(text.range(of: start), start).upperBound...]
            return rest.prefix(upTo: try XCTUnwrap(rest.range(of: "\n    }\n"), start).lowerBound)
        }
        XCTAssertTrue(try body("func clearAmbientTurns() {", in: bridge).contains("forgetAmbientVoices()"))
        for start in ["func deleteTurn(_ turn: YapTranscriptTurn) {", "func deleteTurns(_ removing: [YapTranscriptTurn]) {"] {
            XCTAssertTrue(try body(start, in: bridge).contains("gone.forEach { ambientSpeakers.remove(turnID: $0) }"), start)
        }
        let forgetting = try body("private func forgetAmbientVoices() {", in: bridge)
        XCTAssertTrue(forgetting.contains("ambientSpeakers = YapAmbientSpeakerSession()"))
        XCTAssertTrue(forgetting.contains("YapMobileDiarizer.shared.end(meeting: YapMobileDiarizer.ambientSession)"))
        XCTAssertTrue(bridge.contains("people.onVoicesForgotten = { [weak self] in self?.forgetAmbientVoices() }"))
        // After the library has let go, or the next sentence would bring the name back.
        for (start, change, told) in [
            ("func forget(_ person: YapPersonSummary) {", "library.forget(person)", "\n        onVoicesForgotten()"),
            ("func setRemembersVoices(_ on: Bool) {", "library.setRemembersVoices(on)", "if !on { onVoicesForgotten() }"),
        ] {
            let method = try body(start, in: people)
            let changed = try XCTUnwrap(method.range(of: change), start), tells = try XCTUnwrap(method.range(of: told), start)
            XCTAssertLessThan(changed.lowerBound, tells.lowerBound, start)
        }
    }

    // MARK: - The app

    /// A12: the model used to run for every turn, saved setting and photo with nobody looking.
    func testTheModelIsOnlyAskedWhileSomebodyIsLooking() throws {
        let bridge = try source("Yap/Services/YapDictationBridge.swift")
        let start = try XCTUnwrap(bridge.range(of: "func refreshCatchUp(keepsShown: Bool = false) {"))
        let body = bridge[start.upperBound...].prefix(4_000)
        let gate = try XCTUnwrap(body.range(of: "guard !settings.privacyLockEnabled, isShowingCatchUpSheet, !quick.isEmpty else {"))
        let asking = try XCTUnwrap(body.range(of: "recapEngine.summarizeAsync("))
        XCTAssertLessThan(gate.lowerBound, asking.lowerBound)
        XCTAssertTrue(bridge.contains("toggleReadAloud(text: catchUpSummary.spokenText)"))
        XCTAssertTrue(bridge.contains("isWanted: { YapSharedStore.shared.loadSettings().useAppleIntelligence }"))
        XCTAssertTrue(bridge.contains("!now.privacyLockEnabled && now.privacyLockGeneration == before.privacyLockGeneration"))
    }

    func testTheSwitchIsOnUntilItIsSwitchedOffAndCanBeFound() throws {
        XCTAssertTrue(YapSettings().useAppleIntelligence)
        XCTAssertTrue(try JSONDecoder().decode(YapSettings.self, from: Data("{}".utf8)).useAppleIntelligence)
        XCTAssertTrue(try JSONDecoder().decode(YapSettings.self, from: Data(#"{"useAppleIntelligence":"?"}"#.utf8)).useAppleIntelligence)
        var settings = YapSettings()
        settings.useAppleIntelligence = false
        XCTAssertFalse(try JSONDecoder().decode(YapSettings.self, from: JSONEncoder().encode(settings)).useAppleIntelligence)
        XCTAssertTrue(YapSettingsCatalog.shown.settings.contains { $0.id == "ambient.appleIntelligence" })
        XCTAssertEqual(YapSettingsCatalog.target(for: "ambient.appleIntelligence")?.row, "ambient_settings_apple_intelligence")
        let page = try source("Yap/Views/AmbientSettingsView.swift")
        XCTAssertTrue(page.contains("model.settingBinding(\\.useAppleIntelligence)"))
        XCTAssertTrue(page.contains("YapCatchUpAppleEngine.statusText"))
    }

    func testNoWordIsBoostedForBeingAboutYap() {
        let plain = YapCatchUpExtractive.salience("The parakeet sat on the keyboard for a while.")
        XCTAssertEqual(plain, YapCatchUpExtractive.salience("The ostrich sat on the typewriter for a while."))
    }

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }
}
