import XCTest
@testable import YapCore

final class YapCoreTests: XCTestCase {

    // MARK: - YapTextFormatter Tests

    func testFormatterRemovesFillersPreservesValidLike() {
        let formatter = YapTextFormatter()
        let raw = "um, I really like coffee, you know, uh it helps me focus"
        let result = formatter.format(raw)
        // "like" the verb stays. So does "you know": as on the Mac, the rules leave it for
        // the neural tagger, which can tell a filler from "you know where it is".
        XCTAssertEqual(result, "I really like coffee, you know it helps me focus.")
    }

    func testFormatterCleansHesitantLikeAndStutters() {
        let formatter = YapTextFormatter()
        let raw = "like, we we should ship the the ios build today"
        let result = formatter.format(raw)
        XCTAssertEqual(result, "We should ship the ios build today.")
    }

    func testFormatterCleansSelfRepairs() {
        let formatter = YapTextFormatter()

        let timeRepair = formatter.format("let's meet at 3 pm wait no 4 pm tomorrow")
        XCTAssertEqual(timeRepair, "Let's meet at 4 pm tomorrow.")

        let restartRepair = formatter.format("send the deck to bob scratch that send the deck to maya")
        XCTAssertEqual(restartRepair, "Send the deck to maya.")

        let nameRepair = formatter.format("assign it to alex i meant sarah")
        XCTAssertEqual(nameRepair, "Assign it to sarah.")
    }

    func testFormatterAppliesVocabularyAndSnippets() {
        let formatter = YapTextFormatter()
        let vocab = [
            YapVocabularyEntry(spokenForm: "fluid audio", replacement: "FluidAudio"),
            YapVocabularyEntry(spokenForm: "tail scale", replacement: "Tailscale")
        ]
        let snippets = [
            YapSnippet(label: "Email", trigger: "my work email", expansion: "alex@yap.local")
        ]

        let vocabResult = formatter.format(
            "uh fluid audio runs locally and connects over tail scale",
            vocabulary: vocab,
            snippets: snippets
        )
        XCTAssertEqual(vocabResult, "FluidAudio runs locally and connects over Tailscale.")

        let wholeSnippet = formatter.format("my work email", vocabulary: vocab, snippets: snippets)
        XCTAssertEqual(wholeSnippet, "alex@yap.local")

        let inlineSnippet = formatter.format("please send notes to my work email", vocabulary: vocab, snippets: snippets)
        XCTAssertEqual(inlineSnippet, "Please send notes to alex@yap.local.")
    }

    func testFormatterQuestionDetectionAndPronounCapitalization() {
        let formatter = YapTextFormatter()
        let question = formatter.format("can i test the keyboard on iphone")
        XCTAssertEqual(question, "Can I test the keyboard on iphone?")

        let contraction = formatter.format("i'm ready to ship because i've tested it")
        XCTAssertEqual(contraction, "I'm ready to ship because I've tested it.")
    }

    func testFormatterRespectsDisabledConfigToggles() {
        let formatter = YapTextFormatter()
        let config = YapFormattingConfig(
            removeFillerWords: false,
            smartPunctuation: false,
            autoCapitalize: false,
            cleanSelfRepairs: false
        )
        let result = formatter.format("um wait no keep raw text", config: config)
        XCTAssertEqual(result, "um wait no keep raw text")
    }

    // MARK: - YapQuickRecapEngine Tests

    func testQuickRecapWindowFiltering5_10_15Minutes() {
        let engine = YapQuickRecapEngine()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let turns = YapSharedStore.makeSampleConversation(now: now)

        let five = engine.summarize(turns: turns, window: .fiveMinutes, now: now)
        let ten = engine.summarize(turns: turns, window: .tenMinutes, now: now)
        let fifteen = engine.summarize(turns: turns, window: .fifteenMinutes, now: now)

        XCTAssertEqual(five.turnCount, 2)
        XCTAssertEqual(five.speakerCount, 2)
        XCTAssertTrue((1...2).contains(five.bullets.count), "two short sentences are not padded")

        XCTAssertEqual(ten.turnCount, 4)
        XCTAssertEqual(ten.speakerCount, 3)
        XCTAssertGreaterThanOrEqual(ten.bullets.count, 2)
        XCTAssertLessThanOrEqual(ten.bullets.count, 4)

        XCTAssertEqual(fifteen.turnCount, 6)
        XCTAssertEqual(fifteen.speakerCount, 3)
        XCTAssertGreaterThanOrEqual(fifteen.bullets.count, 2)
        XCTAssertLessThanOrEqual(fifteen.bullets.count, 4)
    }

    func testQuickRecapDeduplicatesRepeatedAndSubsetTurns() {
        let engine = YapQuickRecapEngine()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let turns = [
            YapTranscriptTurn(speaker: "Maya", text: "Ship on Friday", timestamp: now.addingTimeInterval(-120)),
            YapTranscriptTurn(speaker: "Maya", text: "Ship on Friday!", timestamp: now.addingTimeInterval(-115)),
            YapTranscriptTurn(speaker: "Maya", text: "Ship on Friday with the local keyboard", timestamp: now.addingTimeInterval(-105)),
            YapTranscriptTurn(speaker: "Alex", text: "Confirmed, all tests pass.", timestamp: now.addingTimeInterval(-60))
        ]

        let deduped = engine.filterAndDeduplicate(turns: turns, window: .fiveMinutes, now: now)
        XCTAssertEqual(deduped.count, 2)
        XCTAssertEqual(deduped.first?.text, "Ship on Friday with the local keyboard")
    }

    func testQuickRecapRespectsPrivacyLock() {
        let engine = YapQuickRecapEngine()
        let now = Date()
        let turns = YapSharedStore.makeSampleConversation(now: now)

        let summary = engine.summarize(
            turns: turns,
            window: .fifteenMinutes,
            now: now,
            privacyLockEnabled: true
        )

        XCTAssertTrue(summary.isPrivacyLocked)
        XCTAssertTrue(summary.bullets.isEmpty)
        XCTAssertEqual(summary.turnCount, 0)
        XCTAssertEqual(summary.speakerCount, 0)
        XCTAssertTrue(summary.shareableText.contains("locked"))
    }

    func testQuickRecapCachingReturnsConsistentSummaryAndHandlesEmpty() {
        let engine = YapQuickRecapEngine()
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let empty = engine.summarize(turns: [], window: .fiveMinutes, now: now)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(empty.bullets.isEmpty)

        let turns = YapSharedStore.makeSampleConversation(now: now)
        let first = engine.summarize(turns: turns, window: .tenMinutes, now: now)
        let second = engine.summarize(turns: turns, window: .tenMinutes, now: now.addingTimeInterval(1))
        XCTAssertEqual(first.bullets, second.bullets)
        XCTAssertEqual(first.generatedAt, second.generatedAt)
    }

    // MARK: - YapSharedStore & Keyboard IPC Tests

    func testSharedStorePersistenceAndKeyboardIPCRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapCoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.yap.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = YapSharedStore(
            customContainerURL: tempDir,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )

        // Dictation history round-trip
        let item = YapDictationItem(
            rawText: "um hello world",
            formattedText: "Hello world.",
            durationSeconds: 1.8,
            engineUsed: .parakeetLocal,
            source: .keyboard
        )
        store.appendDictation(item)
        XCTAssertEqual(store.loadHistory().count, 1)
        XCTAssertEqual(store.loadHistory().first?.formattedText, "Hello world.")
        XCTAssertEqual(store.loadHistory().first?.wordCount, 2)

        // Settings round-trip
        var settings = store.loadSettings()
        settings.defaultCatchUpWindow = .fifteenMinutes
        settings.privacyLockEnabled = true
        settings.vocabulary.append(YapVocabularyEntry(spokenForm: "yap os", replacement: "YapOS"))
        store.saveSettings(settings)

        let reloadedSettings = store.loadSettings()
        XCTAssertEqual(reloadedSettings.defaultCatchUpWindow, .fifteenMinutes)
        XCTAssertTrue(reloadedSettings.privacyLockEnabled)
        XCTAssertTrue(reloadedSettings.vocabulary.contains { $0.replacement == "YapOS" })

        // Keyboard IPC command round-trip (post -> consume once -> nil)
        let cmd = YapKeyboardCommand(action: .startDictation, payload: "keyboard", windowMinutes: 10)
        store.postKeyboardCommand(cmd)
        XCTAssertEqual(store.loadPendingKeyboardCommand()?.id, cmd.id)
        let consumed = store.consumePendingKeyboardCommand()
        XCTAssertEqual(consumed?.action, .startDictation)
        XCTAssertNil(store.consumePendingKeyboardCommand())

        // Keyboard live session round-trip
        let finalId = UUID()
        let session = YapKeyboardSessionState(
            status: .completed,
            partialText: "shipping local voice",
            finalText: "Shipping local voice on iOS.",
            finalTextId: finalId,
            audioLevel: 0.72,
            engineLabel: "Parakeet ANE"
        )
        store.saveKeyboardSession(session)
        let loadedSession = store.loadKeyboardSession()
        XCTAssertEqual(loadedSession.status, .completed)
        XCTAssertEqual(loadedSession.finalText, "Shipping local voice on iOS.")
        XCTAssertEqual(loadedSession.finalTextId, finalId)
    }
}
