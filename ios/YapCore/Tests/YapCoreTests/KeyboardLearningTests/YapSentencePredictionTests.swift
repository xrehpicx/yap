import Foundation
import XCTest
@testable import YapCore

/// A clock a test can wind on.
private final class SentenceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSinceReferenceDate: 800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(days: Double) { lock.withLock { date += days * 86_400 } }
}

final class YapSentencePredictionTests: XCTestCase {
    private let clock = SentenceClock()
    private var folder: URL!
    private var url: URL { YapSentencePredictionEngine.storageURL(inContainer: folder) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-sentences-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func engine(stored: Bool = false, locked: Bool = false) -> YapSentencePredictionEngine {
        let clock = clock
        return YapSentencePredictionEngine(storageURL: stored ? url : nil, isPrivacyLocked: locked, now: { clock.now })
    }

    private func texts(_ engine: YapSentencePredictionEngine, _ context: String, limit: Int = 3) -> [String] {
        engine.predictions(after: context, limit: limit).map(\.text)
    }

    /// Everything offered that is not Yap's own.
    private func own(_ engine: YapSentencePredictionEngine, _ context: String, sensitive: Bool = false) -> [YapSentenceCandidate] {
        engine.predictions(after: context, limit: 50, isSensitiveField: sensitive).filter { $0.source != .starter }
    }

    // MARK: Yap's own sentences

    func testItIsOfSomeUseOnTheFirstDay() {
        let engine = engine()
        XCTAssertGreaterThanOrEqual(YapSentenceStarters.phrases.count, 180)
        XCTAssertEqual(Set(YapSentenceStarters.phrases.map(\.id)).count, YapSentenceStarters.phrases.count, "one is there twice")
        for phrase in YapSentenceStarters.phrases {
            XCTAssertTrue((3...12).contains(phrase.wordCount), phrase.text)
            XCTAssertTrue(YapSentenceText.isHarmless(phrase.text), phrase.text)
        }
        XCTAssertEqual(texts(engine, "").first, "On my way in a few minutes")
        XCTAssertEqual(texts(engine, "").count, 3)
        XCTAssertEqual(texts(engine, "Done. ").count, 3, "a sentence begins here too")
        XCTAssertTrue(texts(engine, "Let me know ").contains("what you think"))
        XCTAssertTrue(texts(engine, "ok, let me know").contains("what you think"), "with no space yet")
        XCTAssertTrue(texts(engine, "test it").contains("and see how it looks"))
        XCTAssertTrue(engine.predictions(after: "let me ").allSatisfy { $0.source == .starter })
        // Nothing to go on is nothing to say.
        for context in ["the ", "she bought a zebra ", "thi", "it was a "] { XCTAssertEqual(texts(engine, context), [], context) }
        XCTAssertEqual(engine.predictions(after: "", limit: 0), [])
    }

    // MARK: Learning

    func testASentenceIsLearnedAndComesBeforeYapsOwn() {
        let engine = engine()
        XCTAssertTrue(engine.recordSentence("Let me know once the kubelet restarts."))
        XCTAssertEqual(engine.predictions(after: "let me know ").first?.text, "once the kubelet restarts")
        XCTAssertEqual(engine.predictions(after: "let me know ").first?.source, .personal)
        // From one, two and three words, in the middle of it too, whatever the capitals.
        for context in ["the kubelet ", "Once the kubelet ", "KUBELET "] { XCTAssertEqual(texts(engine, context), ["restarts"].filter { _ in context != "KUBELET " }, context) }
        XCTAssertEqual(texts(engine, "know once "), ["the kubelet restarts"])
        // Whole sentences are for habits: once is not one.
        XCTAssertFalse(texts(engine, "", limit: 50).contains("Let me know once the kubelet restarts"))
        engine.recordSentence("Let me know once the kubelet restarts")
        XCTAssertEqual(texts(engine, "").first, "Let me know once the kubelet restarts")
        XCTAssertEqual(engine.learnedCount, 1)
    }

    func testItGetsBetterWithUseAndForgetsWhatIsOver() {
        let engine = engine()
        for _ in 0..<2 { engine.recordSentence("Ping the staging server before lunch") }
        for _ in 0..<5 { engine.recordSentence("Ping the staging cluster after standup") }
        XCTAssertEqual(texts(engine, "ping the staging "), ["cluster after standup", "server before lunch"])
        let before = engine.predictions(after: "ping the staging ")[0].score
        clock.advance(days: 120)
        XCTAssertLessThan(engine.predictions(after: "ping the staging ")[0].score, before)
        // What is written now counts for more than what was written more often back then.
        engine.recordSentence("Ping the staging server before lunch")
        XCTAssertEqual(texts(engine, "ping the staging ").first, "server before lunch")
    }

    func testWhatIsPickedComesSoonerAndWhatIsTakenBackStaysAway() {
        let engine = engine()
        for _ in 0..<2 { engine.recordSentence("Book the big room for Monday") }
        engine.recordSentence("Book the small room for Tuesday")
        XCTAssertEqual(texts(engine, "book the ").first, "big room for Monday")
        for _ in 0..<2 { engine.noteAccepted("small room for Tuesday", after: "Book the ") }
        XCTAssertEqual(texts(engine, "book the ").first, "small room for Tuesday")
        XCTAssertEqual(engine.learnedCount, 2, "it is the same sentence")

        let score = engine.predictions(after: "book the ")[0].score
        engine.noteRejected("small room for Tuesday", after: "Book the ")
        let now = engine.predictions(after: "book the ").first { $0.text == "small room for Tuesday" }
        XCTAssertLessThan(now?.score ?? 0, score)
        engine.noteRejected("small room for Tuesday", after: "Book the ")
        XCTAssertFalse(texts(engine, "book the ", limit: 50).contains("small room for Tuesday"))
        // Written often enough, it is theirs again.
        for _ in 0..<3 { engine.recordSentence("Book the small room for Tuesday") }
        XCTAssertTrue(texts(engine, "book the ").contains("small room for Tuesday"))
    }

    func testAPickOfYapsOwnIsLearnedAndOneTakenBackIsNotOfferedThereAgain() {
        let engine = engine()
        engine.noteAccepted("what you think", after: "let me know ")
        XCTAssertEqual(engine.predictions(after: "let me know ").first, engine.predictions(after: "let me know ").first { $0.source == .personal })
        XCTAssertEqual(texts(engine, "let me know ").first, "what you think")
        engine.noteRejected("how it goes", after: "let me know ")
        XCTAssertFalse(texts(engine, "let me know ", limit: 50).contains("how it goes"))
        XCTAssertTrue(texts(engine, "I'll let you know ", limit: 50).contains("how it goes"), "only there")
    }

    func testWhatIsKeptIsASentenceAndHoldsNoSecret() {
        let engine = engine()
        for text in ["", "ok", "see you", "🔥 🔥", "HELP ME RIGHT NOW",
                     "my password is hunter2", "Sam's password hunter2 still works", "the PIN is my birthday", "the code is 482913", "the door code is 4821", "write to raj@example.com today",
                     "see https://example.com/a for more", "card 4242 4242 4242 4242 please",
                     "one two three four five six seven eight nine ten eleven twelve thirteen",
                     "a \(String(repeating: "x", count: 40)) b c"] {
            XCTAssertFalse(engine.recordSentence(text), text)
        }
        XCTAssertEqual(engine.learnedCount, 0)
        // A long one in the parts its commas make of it.
        XCTAssertTrue(engine.recordSentence("If the build is green by noon, we ship it to everyone, and then we all go home early"))
        XCTAssertEqual(texts(engine, "we ship "), ["it to everyone"])
        // Two sentences are two.
        XCTAssertTrue(engine.recordSentence("The demo went well. Dr. Rao liked the graphs!"))
        XCTAssertEqual(texts(engine, "Dr. Rao "), ["liked the graphs"])
    }

    func testWhereItWasWrittenCounts() {
        let engine = engine()
        engine.recordSentence("Send the deck to the board", contextKey: "work")
        engine.recordSentence("Send the pictures to grandma", contextKey: "home")
        func first(_ key: String) -> String? { engine.predictions(after: "send the ", contextKey: key).first?.text }
        XCTAssertEqual(first("work"), "deck to the board")
        XCTAssertEqual(first("home"), "pictures to grandma")
    }

    func testThereIsAnEndToHowMuchIsKept() throws {
        let engine = engine(stored: true)
        for _ in 0..<5 { engine.recordSentence("Keep this one around for good") }
        func word(_ number: Int) -> String {
            String((0..<5).map { place in Character(UnicodeScalar(UInt8(97 + (number / Int(pow(7, Double(place)))) % 7 + place))) })
        }
        for number in 0..<1_500 {
            let filler = String(repeating: "wonderfully ", count: 8)
            engine.recordSentence("\(word(number)) \(filler)\(word(number + 9)) \(word(number + 77))")
        }
        XCTAssertLessThanOrEqual(engine.learnedCount, YapSentencePredictionEngine.maximumPhrases)
        XCTAssertGreaterThan(engine.learnedCount, 500)
        XCTAssertEqual(texts(engine, "keep this ").first, "one around for good", "what counts for most stays")
        XCTAssertTrue(try engine.flush())
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThan(size, 300_000)
        let fastest = yapFastest { _ = engine.predictions(after: "we should keep this ") }
        print("Sentences, 600 learned: \(Int(fastest * 1e6)) µs, \(size) bytes on disk")
        // Far over the millisecond it takes when it is optimized: this build is not.
        XCTAssertLessThan(fastest, 0.05)
    }

    // MARK: Words the user strings together

    func testItPutsSentencesTogetherFromTheUsersOwnWords() {
        let engine = engine()
        let model = YapPersonalKeyboardModel(storageURL: nil)
        engine.personalModel = model
        let words = ["deploy", "canary", "builds", "every", "friday"]
        for _ in 0..<3 {
            for (index, word) in words.enumerated() {
                model.recordWord(
                    word, previous: index > 0 ? words[index - 1] : nil, beforePrevious: index > 1 ? words[index - 2] : nil,
                    isSensitiveField: false
                )
            }
        }
        let found = engine.predictions(after: "we deploy ")
        XCTAssertEqual(found.map(\.text), ["canary builds every friday"])
        XCTAssertEqual(found.map(\.source), [.markov])
        // Going round in circles ends.
        for _ in 0..<3 {
            model.recordWord("deploy", previous: "friday", beforePrevious: "every", isSensitiveField: false)
        }
        XCTAssertEqual(texts(engine, "we deploy ").first, "canary builds every friday")
        model.isPrivacyLocked = true
        XCTAssertEqual(texts(engine, "we deploy "), [])
    }

    // MARK: Ambient

    private let shipping = "ship Build 15 to TestFlight tonight"

    func testAmbientFinishesASentenceAboutWhatIsGoingOn() {
        for snippet in [shipping, "We need to \(shipping).", "Agreed to \(shipping)", "Let’s \(shipping)!"] {
            let engine = engine()
            engine.updateAmbientContext(snippets: [snippet, "The weather was lovely"])
            for context in ["let's ", "Let’s", "ok so we should ", "we need to ", "can you ", "what about ", "I'm going to "] {
                let first = engine.predictions(after: context).first
                XCTAssertEqual(first?.text, shipping, "\(context) \(snippet)")
                XCTAssertEqual(first?.source, .ambient)
            }
            // From the middle of it.
            XCTAssertEqual(texts(engine, "did you ship Build 15 ").first, "to TestFlight tonight")
            // "Thanks to" asks for nothing, and "let's" is not followed by the weather.
            XCTAssertFalse(texts(engine, "thanks to ", limit: 50).contains(shipping))
            XCTAssertFalse(texts(engine, "let's ", limit: 50).contains { $0.lowercased().contains("weather") })
            XCTAssertFalse(texts(engine, "", limit: 50).contains(shipping))
        }
    }

    func testWhatTheSentenceIsAboutDecidesBetweenTwo() {
        let engine = engine()
        engine.updateAmbientContext(snippets: ["Call the plumber about the kitchen sink", "Send Priya the budget slides"])
        XCTAssertEqual(texts(engine, "let's ").first, "call the plumber about the kitchen sink")
        XCTAssertEqual(texts(engine, "the budget is done so we should ").first, "send Priya the budget slides")
        // What the user writes themselves comes first.
        for _ in 0..<2 { engine.recordSentence("Let's order in tonight") }
        XCTAssertEqual(texts(engine, "let's ").first, "order in tonight")
    }

    func testAmbientHasASwitchAndHoldsNothingSecret() {
        let engine = engine()
        engine.updateAmbientContext(snippets: ["Send the password hunter2 to Sam", "Call 555 010 4477 back", "Mail raj@example.com the deck"])
        XCTAssertEqual(engine.ambientCount, 0)
        engine.updateAmbientContext(snippets: [shipping])
        XCTAssertEqual(engine.ambientCount, 1)
        XCTAssertEqual(own(engine, "let's ", sensitive: true), [], "nor in a sensitive field")
        engine.useAmbientContextForPredictions = false
        XCTAssertEqual(engine.ambientCount, 0)
        engine.updateAmbientContext(snippets: [shipping])
        XCTAssertEqual(own(engine, "let's "), [])
        engine.useAmbientContextForPredictions = true
        engine.updateAmbientContext(snippets: (0..<500).map { "Ship number \($0) of them tonight" })
        XCTAssertLessThanOrEqual(engine.ambientCount, YapSentencePredictionEngine.maximumAmbientPhrases)
    }

    private func store() -> YapSharedStore {
        let suite = "yap-sentences-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return YapSharedStore(customContainerURL: folder, customDefaults: defaults, enableDarwinNotifications: false)
    }

    private func turn(_ text: String, minutesAgo: Double, source: YapTurnSource = .ambient, origin: YapTurnOrigin? = nil) -> YapTranscriptTurn {
        YapTranscriptTurn(
            speaker: "You", text: text, timestamp: Date().addingTimeInterval(-minutesAgo * 60), source: source, origin: origin
        )
    }

    func testAmbientsPhrasesComeOutOfTheStore() throws {
        let store = store()
        store.saveTurns([
            turn("We need to ship Build 15 to TestFlight tonight.", minutesAgo: 60),
            turn("The Wi-Fi password is sunflower99", minutesAgo: 59),
            turn("I'll send the quarterly numbers to the board", minutesAgo: 30, source: .meeting),
            turn("I need to renew the passport this month", minutesAgo: 60 * 24 * 20)
        ])
        store.appendDictation(YapDictationItem(rawText: "", formattedText: "Order the cake for Saturday"))
        let tracker = folder.appendingPathComponent("mac-parity")
        try FileManager.default.createDirectory(at: tracker, withIntermediateDirectories: true)
        try JSONEncoder().encode([
            YapOpenLoop(id: "1", summary: "Send Sarah the benchmark deck", createdAt: Date()),
            YapOpenLoop(id: "2", summary: "Book the flights", createdAt: Date(), status: .done)
        ]).write(to: tracker.appendingPathComponent("open-loops.json"))

        let phrases = YapSentencePredictionEngine.extractAmbientPhrases(from: store)
        XCTAssertEqual(phrases.first, "Send Sarah the benchmark deck")
        XCTAssertTrue(phrases.contains { $0.contains("ship Build 15") })
        XCTAssertTrue(phrases.contains("Order the cake for Saturday"))
        for missing in ["sunflower", "quarterly", "passport", "flights"] {
            XCTAssertFalse(phrases.contains { $0.contains(missing) }, missing)
        }
        let engine = store.makeSentencePredictionEngine()
        XCTAssertTrue(texts(engine, "let's ", limit: 50).contains(shipping))
        XCTAssertTrue(texts(engine, "we should ", limit: 50).contains("order the cake for Saturday"))
        XCTAssertEqual(engine.storageURL, url)

        store.updateKeyboardPreferences { $0.useAmbientContextForPredictions = false }
        XCTAssertEqual(store.makeSentencePredictionEngine().ambientCount, 0)
        store.updateKeyboardPreferences { $0.useAmbientContextForPredictions = true }

        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        XCTAssertTrue(store.saveSettings(settings))
        XCTAssertEqual(YapSentencePredictionEngine.extractAmbientPhrases(from: store), [])
        let locked = store.makeSentencePredictionEngine()
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(own(locked, "let's "), [])
    }

    /// The keyboard makes its engine on the main thread with nothing read, and fills it later.
    func testAnUnloadedEngineReadsNothingUntilItIsToldAndNothingUnderTheLock() throws {
        let store = store()
        store.appendDictation(YapDictationItem(rawText: "", formattedText: "Order the cake for Saturday"))
        let writer = store.makeSentencePredictionEngine()
        XCTAssertTrue(writer.recordSentence("The kiln opens at noon"))
        XCTAssertTrue(try writer.flush())

        let engine = store.makeUnloadedSentencePredictionEngine()
        XCTAssertEqual(engine.storageURL, url)
        XCTAssertEqual(engine.learnedCount, 0)
        XCTAssertEqual(engine.ambientCount, 0)
        XCTAssertTrue(engine.load(from: store))
        XCTAssertEqual(engine.learnedCount, 1)
        XCTAssertGreaterThan(engine.ambientCount, 0)

        var settings = store.loadSettings()
        settings.privacyLockEnabled = true
        XCTAssertTrue(store.saveSettings(settings))
        let locked = store.makeUnloadedSentencePredictionEngine()
        XCTAssertFalse(locked.load(from: store), "the store has the last word")
        XCTAssertEqual(locked.learnedCount, 0)
        XCTAssertEqual(locked.ambientCount, 0)
    }

    func testNothingOfALockedMomentComesOut() throws {
        func iso(_ minutesAgo: Double) -> String {
            ISO8601DateFormatter().string(from: Date().addingTimeInterval(-minutesAgo * 60))
        }
        func vibes(ambientLocked: Bool = false) throws -> YapVibesSnapshot {
            let json: [String: Any] = [
                "version": 1, "generatedAt": iso(0), "macName": "Mac", "timeZone": "UTC", "ambientLocked": ambientLocked,
                "days": [], "meetings": [
                    ["id": "a", "title": "Locked moment", "createdAt": iso(120), "durationSeconds": 600, "isAmbient": true,
                     "isLocked": true, "summary": "Plan the secret party"],
                    ["id": "b", "title": "Kitchen", "createdAt": iso(60), "durationSeconds": 60, "isAmbient": true,
                     "isLocked": false, "summary": "Paint the kitchen green"]
                ]
            ]
            return try JSONDecoder().decode(YapVibesSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let store = store()
        store.saveTurns([
            turn("We need to hide the birthday presents", minutesAgo: 115),
            turn("We need to order more green paint", minutesAgo: 60, origin: .mac),
            turn("I need to water the plants", minutesAgo: 20)
        ])
        func found() -> String { YapSentencePredictionEngine.extractAmbientPhrases(from: store).joined(separator: "\n") }

        // What the Mac says of its moments is not known yet: none of its words.
        XCTAssertFalse(found().contains("green paint"))
        XCTAssertTrue(found().contains("water the plants"))
        store.saveVibesSnapshot(try vibes())
        XCTAssertTrue(found().contains("green paint"))
        XCTAssertTrue(found().contains("Paint the kitchen green"))
        XCTAssertFalse(found().contains("presents"), "said while the locked moment was going on")
        XCTAssertFalse(found().contains("secret party"))
        store.saveVibesSnapshot(try vibes(ambientLocked: true))
        XCTAssertFalse(found().contains("green"))
        XCTAssertTrue(found().contains("water the plants"))
    }

    func testStaleMacTurnExcludedAfterLockedMomentFallsOutOfVibesWindow() throws {
        func iso(_ minutesAgo: Double) -> String {
            ISO8601DateFormatter().string(from: Date().addingTimeInterval(-minutesAgo * 60))
        }
        // 30 newer meetings push an older locked Mac moment out of `vibes.meetings`.
        let newerMeetings: [[String: Any]] = (1...30).map { index in
            [
                "id": "m-\(index)", "title": "Recent \(index)", "createdAt": iso(Double(index * 10)),
                "durationSeconds": 60, "isAmbient": true, "isLocked": false, "summary": "Routine update \(index)"
            ]
        }
        let json: [String: Any] = [
            "version": 1, "generatedAt": iso(0), "macName": "Mac", "timeZone": "UTC", "ambientLocked": false,
            "days": [], "meetings": newerMeetings
        ]
        let snapshot = try JSONDecoder().decode(YapVibesSnapshot.self, from: JSONSerialization.data(withJSONObject: json))

        let store = store()
        store.saveTurns([
            turn("We need to reveal the locked acquisition terms", minutesAgo: 600, origin: .mac),
            turn("We need to paint the porch blue", minutesAgo: 10, origin: .mac),
            turn("I need to water the plants", minutesAgo: 600)
        ])
        store.saveVibesSnapshot(snapshot)

        let found = YapSentencePredictionEngine.extractAmbientPhrases(from: store).joined(separator: "\n")
        XCTAssertFalse(found.contains("acquisition terms"), "older Mac turn outside Vibes window must not leak")
        XCTAssertTrue(found.contains("porch blue"), "Mac turn inside an explicitly unlocked moment is still allowed")
        XCTAssertTrue(found.contains("water the plants"), "local iPhone turn is unaffected")
    }

    // MARK: Privacy

    func testPrivacyLockEmptiesItAndKeepsItEmpty() throws {
        let engine = engine(stored: true)
        engine.recordSentence("Water the ficus every morning")
        engine.recordSentence("Water the ficus every morning")
        engine.updateAmbientContext(snippets: [shipping])
        XCTAssertTrue(try engine.flush())
        engine.recordSentence("Never saved to the disk")
        let saved = try Data(contentsOf: url)

        engine.isPrivacyLocked = true
        XCTAssertEqual(engine.learnedCount, 0)
        XCTAssertEqual(engine.ambientCount, 0)
        XCTAssertFalse(engine.recordSentence("Typed under the lock tonight"))
        engine.noteAccepted("and see how it looks", after: "test it ")
        engine.updateAmbientContext(snippets: [shipping])
        engine.refresh()
        XCTAssertFalse(try engine.flush())
        for context in ["", "water the ", "let's ", "typed under "] { XCTAssertEqual(own(engine, context), [], context) }
        XCTAssertFalse(texts(engine, "").isEmpty, "Yap's own are still there")
        XCTAssertEqual(try Data(contentsOf: url), saved, "and so is the file, as it was")

        engine.isPrivacyLocked = false
        XCTAssertEqual(engine.learnedCount, 0, "it does not come back by itself")
        engine.refresh()
        XCTAssertEqual(texts(engine, "water the ficus "), ["every morning"])
        XCTAssertEqual(engine.learnedCount, 1)
        // One that starts out locked does not even read.
        XCTAssertEqual(self.engine(stored: true, locked: true).learnedCount, 0)
    }

    func testASensitiveFieldAndTheSwitchTeachNothing() {
        let engine = engine()
        XCTAssertFalse(engine.recordSentence("Open the vault at nine", isSensitiveField: true))
        engine.noteAccepted("and see how it looks", after: "test it ", isSensitiveField: true)
        engine.recordSentence("Water the ficus every morning")
        engine.updateAmbientContext(snippets: [shipping])
        XCTAssertEqual(engine.ambientCount, 1)
        XCTAssertEqual(own(engine, "water the ficus ", sensitive: true), [])
        engine.isLearningEnabled = false
        XCTAssertEqual(engine.ambientCount, 0, "turning learning off clears held Ambient phrases")
        XCTAssertFalse(engine.recordSentence("Open the vault at nine"))
        engine.updateAmbientContext(snippets: [shipping])
        XCTAssertEqual(engine.ambientCount, 0, "Ambient snippets are ignored while learning is off")
        XCTAssertEqual(own(engine, "water the ficus "), [], "kept, and not handed out")
        XCTAssertEqual(own(engine, "let's "), [], "Ambient is not offered while learning is off")
        engine.isLearningEnabled = true
        XCTAssertEqual(own(engine, "water the ficus ").count, 1)
        XCTAssertEqual(engine.learnedCount, 1)
        engine.updateAmbientContext(snippets: [shipping])
        XCTAssertEqual(engine.ambientCount, 1)
        XCTAssertEqual(own(engine, "let's ").first?.source, .ambient)
    }

    // MARK: Disk

    func testWhatWasLearnedIsThereTheNextTime() throws {
        let first = engine(stored: true)
        for _ in 0..<3 { first.recordSentence("Zoë's kubelet is fine, thanks", contextKey: "work") }
        first.noteRejected("what you think", after: "let me know ")
        XCTAssertTrue(try first.flush())
        XCTAssertFalse(try first.flush(), "nothing has changed since")
        let second = engine(stored: true)
        XCTAssertEqual(second.learnedCount, 2)
        XCTAssertEqual(second.predictions(after: "zoë's kubelet ", contextKey: "work"), first.predictions(after: "zoë's kubelet ", contextKey: "work"))
        XCTAssertFalse(texts(second, "let me know ", limit: 50).contains("what you think"))
    }

    func testTwoProcessesPutTheirsTogether() throws {
        let app = engine(stored: true), keyboard = engine(stored: true)
        app.recordSentence("From the app to you")
        for _ in 0..<2 { keyboard.recordSentence("From the keyboard to you") }
        XCTAssertTrue(try app.flush())
        XCTAssertTrue(try keyboard.flush())
        app.refresh()
        XCTAssertEqual(texts(app, "from the ", limit: 2), ["keyboard to you", "app to you"])
        // Taking the same file in twice changes nothing.
        let once = app.predictions(after: "from the ")
        app.refresh()
        XCTAssertEqual(app.predictions(after: "from the "), once)
    }

    func testAResetIsForGoodAndForEveryProcess() throws {
        let app = engine(stored: true), keyboard = engine(stored: true)
        keyboard.recordSentence("Forget that I said this")
        XCTAssertTrue(try keyboard.flush())
        keyboard.recordSentence("And forget about this one")
        app.refresh()
        XCTAssertEqual(app.learnedCount, 1)

        XCTAssertTrue(app.resetAllLearnedData())
        XCTAssertEqual(app.learnedCount, 0)
        XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("orget"))
        // The other one still has both in memory, and must not write them back.
        XCTAssertFalse(try keyboard.flush())
        XCTAssertEqual(keyboard.learnedCount, 0)
        XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("orget"))
        keyboard.recordSentence("Start over from here on")
        XCTAssertTrue(try keyboard.flush())
        app.refresh()
        XCTAssertEqual(texts(app, "start over "), ["from here on"])
        // Under the lock too.
        app.isPrivacyLocked = true
        XCTAssertTrue(app.resetAllLearnedData())
        XCTAssertEqual(engine(stored: true).learnedCount, 0)
    }

    func testAFileThatMakesNoSenseIsWrittenOver() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"version\":".utf8).write(to: url)
        let engine = engine(stored: true)
        XCTAssertEqual(engine.learnedCount, 0)
        engine.recordSentence("Better than what was there")
        XCTAssertTrue(try engine.flush())
        XCTAssertEqual(self.engine(stored: true).learnedCount, 1)
        // One from a later build is left alone.
        let later = Data(#"{"version":9,"sentences":[]}"#.utf8)
        try later.write(to: url)
        engine.recordSentence("Not over this one though")
        XCTAssertThrowsError(try engine.flush())
        XCTAssertEqual(try Data(contentsOf: url), later)
    }
}

// MARK: - In a text field

final class YapSentenceTypingTests: XCTestCase {
    private let engine = YapSentencePredictionEngine(storageURL: nil)

    private func harness(_ text: String = "", traits: YapTextFieldTraits = YapTextFieldTraits()) -> TypingHarness {
        let harness = TypingHarness(text: text, traits: traits)
        harness.coordinator.sentenceEngine = engine
        return harness
    }

    private func knows(_ text: String, after context: String) -> Bool {
        engine.predictions(after: context, limit: 50).contains { $0.text == text && $0.source == .personal }
    }

    private func offer(_ text: String, in harness: TypingHarness) throws -> YapSentenceCandidate {
        let found = harness.coordinator.sentencePredictions(limit: 50)
        return try XCTUnwrap(found.first { $0.text == text }, "\(found.map(\.text))")
    }

    private func tap(_ candidate: YapSentenceCandidate, in harness: TypingHarness) -> YapTypingResult {
        harness.advance(0.3)
        return harness.coordinator.handleSentenceSuggestionTap(candidate, now: harness.now)
    }

    func testSentencesAreLearnedAsTheyAreFinished() {
        let harness = harness()
        for (ending, word) in [(".", "one"), ("!", "two"), ("?", "three"), ("\n", "four"), ("  ", "five")] {
            harness.type("Water the \(word) plants\(ending)")
            XCTAssertTrue(knows("\(word) plants", after: "water the "), "\(ending) \(harness.text)")
            if ending != "\n", ending != "  " { harness.space() }
        }
        XCTAssertEqual(engine.learnedCount, 5)
    }

    func testOneSentenceIsLearnedOnce() {
        let harness = harness()
        harness.type("Water the plants today.")
        let once = engine.predictions(after: "water the ").first?.score
        harness.type(".. ")
        harness.type("\n\n")
        XCTAssertEqual(engine.predictions(after: "water the ").first?.score ?? 0, once ?? 1, accuracy: 0.001)
        XCTAssertEqual(engine.learnedCount, 1)
        // Its full stop taken back and typed again.
        let again = self.harness()
        again.type("Feed the cat today.")
        let before = engine.predictions(after: "feed the ").first?.score
        again.backspace()
        again.type(".")
        XCTAssertEqual(engine.predictions(after: "feed the ").first?.score ?? 0, before ?? 1, accuracy: 0.001)
        // Numbers and abbreviations do not end one.
        let numbers = self.harness()
        numbers.type("it costs about 3.")
        numbers.type("ask kindly for Dr.")
        XCTAssertEqual(engine.learnedCount, 2)
    }

    func testAMessageThatIsSentWithoutAFullStopIsLearned() {
        let harness = harness()
        harness.type("water the plants tonight")
        harness.hostCallback()
        harness.memory.setText("")
        harness.hostCallback()
        XCTAssertTrue(knows("plants tonight", after: "water the "))
    }

    func testOnlyWhatWasTypedHereIsLearned() {
        // Text that was there before the keyboard.
        let before = harness("The merger is off")
        before.type(".")
        before.type(" and then some.")
        XCTAssertFalse(knows("is off", after: "the merger "))
        // The cursor put into the middle of something.
        let moved = harness()
        moved.type("open the green door")
        moved.coordinator.handleCursorMoved(now: moved.now)
        moved.type(".")
        XCTAssertFalse(knows("green door", after: "open the "))
        // Typed under the lock, and finished after it.
        let hidden = harness()
        engine.isPrivacyLocked = true
        hidden.type("the secret garden party")
        engine.isPrivacyLocked = false
        hidden.type(".")
        XCTAssertFalse(knows("garden party", after: "the secret "))
        hidden.type(" water the plants now.")
        XCTAssertTrue(knows("plants now", after: "water the "), "a new one, all of it seen")
    }

    func testNothingIsLearnedOrOfferedInAPrivateField() {
        engine.recordSentence("Water the plants today")
        for traits in [YapTextFieldTraits(isSecureTextEntry: true), YapTextFieldTraits(keyboardKind: .emailAddress),
                       YapTextFieldTraits(keyboardKind: .url), YapTextFieldTraits(isCodeOrIdentifierField: true)] {
            let harness = harness(traits: traits)
            harness.type("water the horses now.")
            XCTAssertEqual(harness.coordinator.sentencePredictions(), [])
            XCTAssertEqual(tap(YapSentenceCandidate(text: "plants", source: .personal, score: 1), in: harness).events, [.ignored])
        }
        let named = harness()
        named.coordinator.isSensitiveContent = true
        named.type("water the horses now.")
        XCTAssertEqual(named.coordinator.sentencePredictions(), [])
        // Privacy Lock on the word model alone is enough.
        let model = YapPersonalKeyboardModel(storageURL: nil, isPrivacyLocked: true)
        let locked = harness()
        locked.coordinator.personalModel = model
        locked.type("water the horses now. water the ")
        XCTAssertFalse(locked.coordinator.sentencePredictions(limit: 50).contains { $0.source != .starter })
        XCTAssertEqual(engine.learnedCount, 1)
    }

    func testSentencesAreOfferedWhereverTheCursorIs() {
        for _ in 0..<2 { engine.recordSentence("Water the plants today") }
        let harness = harness()
        XCTAssertEqual(harness.coordinator.sentencePredictions().first?.text, "Water the plants today")
        harness.type("Water the ")
        XCTAssertEqual(harness.coordinator.sentencePredictions().first?.text, "plants today")
        harness.type("plants")
        XCTAssertEqual(harness.coordinator.sentencePredictions().map(\.text), ["today"], "before there is a space")
        harness.type(" today.")
        XCTAssertEqual(harness.coordinator.sentencePredictions().first?.text, "Water the plants today", "after a full stop")
        // Straight after a swipe.
        let swiped = self.harness("please water")
        swiped.advance(1)
        swiped.coordinator.handleGlide(candidates: ["the", "tree"], now: swiped.now)
        XCTAssertEqual(swiped.coordinator.sentencePredictions().first?.text, "plants today")
        XCTAssertEqual(self.harness("#").coordinator.sentencePredictions(), [])
        XCTAssertEqual(TypingHarness().coordinator.sentencePredictions(), [], "without an engine")
    }

    func testCapitalsFollowTheField() throws {
        engine.updateAmbientContext(snippets: ["Ship Build 15 to TestFlight tonight"])
        for _ in 0..<2 { engine.recordSentence("i'm at Zoka with Raj") }
        let start = harness()
        XCTAssertEqual(start.coordinator.sentencePredictions().first?.text, "I’m at Zoka with Raj")
        let middle = harness("let's ")
        XCTAssertEqual(middle.coordinator.sentencePredictions().first?.text, "ship Build 15 to TestFlight tonight")
        let plain = harness(traits: YapTextFieldTraits(autocapitalizationKind: YapAutocapitalizationKind.none))
        XCTAssertTrue(plain.coordinator.sentencePredictions(limit: 50).contains { $0.text == "on my way in a few minutes" })
        let shouting = harness("let's ")
        shouting.shiftTap()
        shouting.coordinator.handleShiftTap(now: shouting.now + 0.1)
        XCTAssertEqual(shouting.coordinator.shiftState, .capsLock)
        XCTAssertEqual(shouting.coordinator.sentencePredictions().first?.text, "SHIP BUILD 15 TO TESTFLIGHT TONIGHT")
    }

    func testATapPutsItInAndBackspaceTakesAllOfItOut() throws {
        engine.updateAmbientContext(snippets: ["ship Build 15 to TestFlight tonight"])
        for context in ["let's", "let's "] {
            let harness = harness(context)
            let candidate = try offer("ship Build 15 to TestFlight tonight", in: harness)
            let result = tap(candidate, in: harness)
            XCTAssertEqual(result.events, [.suggestionAccepted])
            XCTAssertEqual(harness.text, "let's ship Build 15 to TestFlight tonight ")
            XCTAssertTrue(knows("ship Build 15 to TestFlight tonight", after: "let's "), "picked is learned")
            XCTAssertFalse(result.quickType?.slots.contains { $0?.kind == .undo } ?? true)

            XCTAssertEqual(harness.backspace().events, [.undidReplacement])
            XCTAssertEqual(harness.text, context, "just as it was")
            XCTAssertFalse(harness.coordinator.sentencePredictions(limit: 50).contains { $0.text == candidate.text }, "taken back is not offered again")
            XCTAssertEqual(harness.coordinator.rememberedText.filter { $0.contains("Build") }, [])
            XCTAssertTrue(engine.resetAllLearnedData())
        }
    }

    func testBackspaceTakesOutASentenceLongerThanTheShadowRemembers() throws {
        let long = "bring the countersigned contracts and the replacement projector to the headquarters"
        XCTAssertGreaterThan(long.count, YapTextShadow.maxTailGraphemes)
        engine.recordSentence("Please \(long)")
        let harness = harness("ok please ")
        _ = tap(try offer(long, in: harness), in: harness)
        XCTAssertEqual(harness.text, "ok please \(long) ")
        harness.hostCallback()
        XCTAssertEqual(harness.backspace().events, [.undidReplacement])
        XCTAssertEqual(harness.text, "ok please ")
    }

    func testItsSpaceGoesBeforeAMarkAndTheWholeSentenceIsLearned() throws {
        let harness = harness()
        harness.type("Test it")
        _ = tap(try offer("and see how it looks", in: harness), in: harness)
        XCTAssertEqual(harness.text, "Test it and see how it looks ")
        harness.key(".")
        XCTAssertEqual(harness.text, "Test it and see how it looks.")
        // With something typed since, Backspace is one character.
        harness.backspace()
        XCTAssertEqual(harness.text, "Test it and see how it looks")
        XCTAssertEqual(engine.predictions(after: "test it ").first?.source, .personal)
        XCTAssertEqual(engine.predictions(after: "test it ").first?.text, "and see how it looks")
    }

    func testASentenceGoesOverASelectionAndIsForgottenWithTheSession() throws {
        let harness = harness("let me go")
        harness.memory.moveCursor(toGraphemeOffset: 7)
        harness.memory.selectForward(graphemes: 2)
        harness.hostCallback()
        XCTAssertEqual(harness.coordinator.sentencePredictions(), [], "text is selected")
        XCTAssertEqual(tap(YapSentenceCandidate(text: "know what you think", source: .starter, score: 1), in: harness).events, [.suggestionAccepted])
        XCTAssertEqual(harness.text, "let me know what you think ")

        let other = self.harness("let me")
        _ = tap(try offer("know what you think", in: other), in: other)
        XCTAssertFalse(other.coordinator.rememberedText.isEmpty)
        other.coordinator.forgetSuggestions()
        XCTAssertEqual(other.coordinator.rememberedText, [])
        XCTAssertEqual(other.backspace().events, [.deleted(graphemes: 1)])
    }
}
