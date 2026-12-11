import XCTest

@testable import yap_helper

final class PersonalVocabularyAndSendPolishTests: XCTestCase {

    // MARK: - 1. Built-in Apple/macOS terms & "Magbook" / "SmackBook" -> "MacBook"

    func testBuiltInAppleAndDeveloperTerms() {
        for expected in [
            "Yap", "MacBook", "macOS", "iPhone", "iPad", "AirPods",
            "iCloud", "Xcode", "FaceTime", "iMessage", "TestFlight",
        ] {
            XCTAssertTrue(Vocabulary.builtInTerms.contains(expected), "\(expected) missing from builtInTerms")
        }
        XCTAssertTrue(Vocabulary.builtInDeveloperTerms.contains("sudo"))
        XCTAssertTrue(Vocabulary.builtInDeveloperTerms.contains("GitHub"))

        let devTerms = Vocabulary.builtInTerms(forBundleIdentifier: "com.apple.Terminal")
        XCTAssertTrue(devTerms.contains("sudo"))
        XCTAssertTrue(devTerms.contains("GitHub"))
        XCTAssertTrue(devTerms.contains("MacBook"))

        let chatTerms = Vocabulary.builtInTerms(forBundleIdentifier: "com.apple.MobileSMS")
        XCTAssertTrue(chatTerms.contains("MacBook"))
        XCTAssertTrue(chatTerms.contains("iMessage"))
        XCTAssertFalse(chatTerms.contains("sudo"))
        XCTAssertFalse(chatTerms.contains("GitHub"))
    }

    func testSnapFixesMagbookAndSmackBookWithoutFalsePositives() {
        Vocabulary.warmUp()
        let terms = Vocabulary.builtInTerms

        XCTAssertEqual(
            Vocabulary.snap("Check my Magbook today.", to: terms),
            "Check my MacBook today.")
        XCTAssertEqual(
            Vocabulary.snap("This thread is running on the SmackBook", to: terms),
            "This thread is running on the MacBook")
        XCTAssertEqual(
            Vocabulary.snap("This thread is running on the SmackBook's battery.", to: terms),
            "This thread is running on the MacBook's battery.")
        XCTAssertEqual(
            Vocabulary.snap("Running on the smackbook right now.", to: terms),
            "Running on the MacBook right now.")

        XCTAssertTrue(Vocabulary.looksLikeMishearing("Magbook", of: "MacBook"))
        XCTAssertTrue(Vocabulary.looksLikeMishearing("SmackBook", of: "MacBook"))

        // Full Dictation pipeline with empty screen still gets built-in macOS terms.
        let emptyScreen = ScreenVocabulary(texts: [], always: [])
        XCTAssertEqual(
            Dictation.text(from: "This thread is running on the SmackBook", format: false, screen: emptyScreen),
            "This thread is running on the MacBook")
        XCTAssertEqual(
            Dictation.text(from: "Open it on the Magbook.", format: false, screen: emptyScreen),
            "Open it on the MacBook.")

        // Negative tests: everyday words, contractions, and code paths must remain untouched.
        for safe in [
            "smack",
            "book",
            "mac",
            "back",
            "Don't smack the book back on the mac.",
            "I couldn't find the book in the back.",
            "Send a message on the thread.",
            "I message him about the book.",
            "Check src/Magbook.swift for details.",
        ] {
            XCTAssertEqual(Vocabulary.snap(safe, to: terms), safe, "snap mutated: \(safe)")
            XCTAssertEqual(Dictation.text(from: safe, format: false, screen: emptyScreen), safe, "dictation mutated: \(safe)")
        }
        for safeWord in ["smack", "book", "mac", "back"] {
            XCTAssertFalse(Vocabulary.looksLikeMishearing(safeWord, of: "MacBook"), safeWord)
        }
    }

    // MARK: - 2. PersonalVocabulary: LocalDictionary, TextReplacements, history.jsonl & Priority

    func testLocalDictionaryParsingFiltersAndDedupes() {
        let raw = """
        Kuberflow
        Supabase
        supabase
        running
        the
        a1b2c3d4e5
        https://example.com
        Anusha
        """
        let parsed = PersonalVocabulary.parseLocalDictionary(raw)
        XCTAssertEqual(parsed, ["Kuberflow", "Supabase", "Anusha"])
    }

    func testTextReplacementsExtractsWithTermsAndIgnoresDisabledOrTriggers() {
        let items: [[String: Any]] = [
            ["on": 1, "replace": "omw", "with": "On my way!"],
            ["on": 1, "replace": "zb", "with": "Ping Zorblax about Kuberflow"],
            ["on": 0, "replace": "off", "with": "DisabledTermXyz"],
            ["on": false, "replace": "off2", "with": "AlsoDisabledTerm"],
            ["on": true, "replace": "eml", "with": "raj@acme.dev and https://linear.app/issue"],
            ["on": 1, "replace": "dup", "with": "zorblax and FluidAudio"],
        ]
        let terms = PersonalVocabulary.parseTextReplacements(items)
        XCTAssertEqual(terms, ["Zorblax", "Kuberflow", "FluidAudio"])
        XCTAssertFalse(terms.contains("omw"))
        XCTAssertFalse(terms.contains("zb"))
        XCTAssertFalse(terms.contains("DisabledTermXyz"))
        XCTAssertFalse(terms.contains("AlsoDisabledTerm"))
    }

    func testRecurringHistoryTermsRequireDistinctEntriesAndCapAt20() throws {
        // One term repeated 5 times in a single entry must NOT qualify (only 1 distinct entry).
        var entries: [String] = [
            "SingleTakeTerm SingleTakeTerm SingleTakeTerm SingleTakeTerm SingleTakeTerm",
            "Check Zorblax and Kuberflow today.",
            "Deploy Zorblax to production.",
            "Zorblax and Kuberflow are both green.",
            "Ask Anusha about Zorblax.",
            "Ask Anusha to review the PR.",
        ]
        // Add 25 recurring synthetic terms (2 distinct entries each) to verify top-20 cap.
        for i in 0..<25 {
            let term = "SynthTerm\(String(format: "%02d", i))X"
            entries.append("Working on \(term) right now.")
            entries.append("Finished \(term) tests.")
        }

        let extracted = PersonalVocabulary.recurringHistoryTerms(in: entries)
        XCTAssertEqual(extracted.count, 20)
        // Highest distinct-entry frequency first: Zorblax (4), Kuberflow (2), Anusha (2)...
        XCTAssertEqual(extracted.first, "Zorblax")
        XCTAssertTrue(extracted.contains("Kuberflow"))
        XCTAssertTrue(extracted.contains("Anusha"))
        XCTAssertFalse(extracted.contains("SingleTakeTerm"))

        // Also test reading from an isolated temp history.jsonl file + XCTest default guard.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-personal-vocab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let historyURL = tmpDir.appendingPathComponent("history.jsonl")
        let lines = [
            #"{"at":"2026-12-11T10:00:00Z","text":"Ship Quorvex to staging","delivery":"pasted"}"#,
            #"{"at":"2026-12-11T10:05:00Z","text":"Quorvex looks clean now","delivery":"pasted"}"#,
            #"{"at":"2026-12-11T10:10:00Z","text":"OneOffTermXyz only once","delivery":"pasted"}"#,
        ].joined(separator: "\n") + "\n"
        try lines.write(to: historyURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(PersonalVocabulary.loadHistoryTerms(from: historyURL), ["Quorvex"])
        // Default Paths.history is guarded under XCTest so real user history never pollutes tests.
        XCTAssertEqual(PersonalVocabulary.loadHistoryTerms(from: Paths.history, underTest: true), [])
    }

    func testPersonalVocabularyCacheLoadsAndInvalidatesOnMtimeChange() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-personal-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let localDictURL = tmpDir.appendingPathComponent("LocalDictionary")
        let historyURL = tmpDir.appendingPathComponent("history.jsonl")
        try "Kuberflow\n".write(to: localDictURL, atomically: true, encoding: .utf8)
        let historyJSON = """
            {"at":"2026-12-11T10:00:00Z","text":"Check Quorvex metrics","delivery":"pasted"}
            {"at":"2026-12-11T10:01:00Z","text":"Quorvex latency dropped","delivery":"pasted"}
            """
        try (historyJSON + "\n").write(to: historyURL, atomically: true, encoding: .utf8)

        let cache = PersonalVocabularyCache(
            localDictionaryURL: localDictURL,
            historyURL: historyURL,
            ttlSeconds: 300,
            underTest: true,
            textReplacementsLoader: { ["Zorblax", "kuberflow"] }
        )

        // Before first reload, hot-path cachedTerms() is instant & empty.
        XCTAssertEqual(cache.cachedTerms(), [])

        let first = cache.reloadNow()
        XCTAssertEqual(first, ["Kuberflow", "Zorblax", "Quorvex"])
        XCTAssertEqual(cache.cachedTerms(), ["Kuberflow", "Zorblax", "Quorvex"])

        // Update LocalDictionary with a newer mtime and verify cache picks up the change.
        try "Kuberflow\nVeltrix\n".write(to: localDictURL, atomically: true, encoding: .utf8)
        let futureDate = Date().addingTimeInterval(10)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: localDictURL.path)

        let second = cache.reloadNow()
        XCTAssertEqual(second, ["Kuberflow", "Veltrix", "Zorblax", "Quorvex"])
    }

    func testPriorityOrderNeverStarvesScreenTermsAndPersonalTermsStillSnap() {
        Vocabulary.warmUp()
        let userVocab = ["UserCustomOne", "UserCustomTwo"]
        let speakerNames = Vocabulary.speakerNameTerms(from: ["Bishal", "Hitesh"])
        let always = Vocabulary.appendingSpeakerNames(speakerNames, to: userVocab)
        let screenWordList = (0..<90).map { "ScreenToken\($0)Z" }
        let personalTerms = (0..<25).map { "PersonalTerm\($0)Q" } + ["Kuberflow"]

        let screen = ScreenVocabulary(
            texts: [screenWordList.joined(separator: " ")],
            always: always,
            personal: personalTerms,
            bundleIdentifier: "com.apple.Notes")

        XCTAssertEqual(screen.terms.count, Vocabulary.maxTerms)
        // Priority 1 & 2: user vocab & enrolled speaker names are always present.
        for term in always {
            XCTAssertTrue(screen.terms.contains(term), "always term \(term) missing")
        }
        // Priority 3: built-in macOS terms are reserved and present.
        for builtIn in Vocabulary.builtInTerms {
            XCTAssertTrue(screen.terms.contains(builtIn), "builtIn term \(builtIn) missing")
        }
        // Priority 4: active screen terms fill ALL remaining slots (100 - 4 always - 11 builtIn = 85),
        // NEVER starved by personal terms!
        let screenHits = screenWordList.filter { screen.terms.contains($0) }
        let expectedScreenSlots = Vocabulary.maxTerms - always.count - Vocabulary.builtInTerms.count
        XCTAssertEqual(screenHits.count, expectedScreenSlots)
        XCTAssertFalse(screen.terms.contains("Kuberflow"), "personal terms must not displace screen terms")

        // Even when 90 screen terms fill the 100-term cap, `Vocabulary.snap` still receives `personalTerms`
        // and repairs a misheard personal word cleanly!
        XCTAssertEqual(
            Dictation.text(from: "Deploy Kuberflo right now.", format: false, screen: screen),
            "Deploy Kuberflow right now.")

        // When screen has room, personal terms fill ONLY the remaining slots up to 100.
        let sparseScreen = ScreenVocabulary(
            texts: ["Vercel Supabase"],
            always: always,
            personal: ["Kuberflow", "vercel", "Zorblax"],
            bundleIdentifier: "com.apple.Notes")
        XCTAssertTrue(sparseScreen.terms.contains("Vercel"))
        XCTAssertTrue(sparseScreen.terms.contains("Supabase"))
        XCTAssertTrue(sparseScreen.terms.contains("Kuberflow"))
        XCTAssertTrue(sparseScreen.terms.contains("Zorblax"))
        // Case-insensitive deduplication preserved screen casing ("Vercel", not duplicate "vercel").
        XCTAssertEqual(sparseScreen.terms.filter { $0.lowercased() == "vercel" }.count, 1)
    }

    // MARK: - 3. "send message" Polish Deadline Wait & Late-Polish Skip

    func testPolishKeyUpDeadlineMsMatchesSendState() {
        XCTAssertEqual(SpeculativePolisher.polishKeyUpDeadlineMs(willPressReturn: true), 300)
        XCTAssertEqual(SpeculativePolisher.polishKeyUpDeadlineMs(willPressReturn: false), 30)
    }

    func testWillPressReturnBeforePolishDetectsVoiceCommandsAndAutoSend() {
        let rules = VoiceCommandRule.defaults
        let hookRule = VoiceCommandRule(phrase: "log note", action: .hook, enabled: true)

        XCTAssertTrue(SpeculativePolisher.willPressReturnBeforePolish(
            raw: "hey can you check this send message",
            format: true, voiceCommands: rules, autoSendsReturn: false))
        XCTAssertTrue(SpeculativePolisher.willPressReturnBeforePolish(
            raw: "hey can you check this, send message.",
            format: true, voiceCommands: rules, autoSendsReturn: false))
        XCTAssertTrue(SpeculativePolisher.willPressReturnBeforePolish(
            raw: "ship it submit message",
            format: true, voiceCommands: rules, autoSendsReturn: false))
        XCTAssertTrue(SpeculativePolisher.willPressReturnBeforePolish(
            raw: "just a normal message",
            format: true, voiceCommands: [], autoSendsReturn: true))

        XCTAssertFalse(SpeculativePolisher.willPressReturnBeforePolish(
            raw: "just a normal message",
            format: true, voiceCommands: rules, autoSendsReturn: false))
        XCTAssertFalse(SpeculativePolisher.willPressReturnBeforePolish(
            raw: "remember the groceries log note",
            format: true, voiceCommands: [hookRule], autoSendsReturn: false))
        XCTAssertFalse(SpeculativePolisher.willPressReturnBeforePolish(
            raw: "hey can you check this send message",
            format: true, voiceCommands: rules, autoSendsReturn: true, suppressPostActions: true))
    }

    func testSendDeadlineWaitsForInFlightPolishWhileNormalDeadlineStaysSnappy() async {
        let polisher = SpeculativePolisher { work in
            if work.localPolish {
                try? await Task.sleep(nanoseconds: 90_000_000) // 90 ms (misses 30 ms, beats 300 ms)
                return Dictation.Output(text: "Hey, can you check this? Send message")
            }
            return Dictation.Output(text: "hey can you check this send message")
        }
        let ctx = TakePolishContext(
            take: 1, format: true, localPolish: true, enableITN: false,
            bundleIdentifier: nil, inlineCode: false, learned: .empty,
            voiceCommands: VoiceCommandRule.defaults)

        // Normal non-send take: 30 ms deadline -> fast fallback + late patch task.
        await polisher.beginTake(101)
        let normalKey = PolishRequestKey(takeID: 101, raw: "hey can you check this", context: ctx, screenVersion: 0)
        let normalRes = await polisher.resolveFinalWithDeadline(
            key: normalKey, context: ctx, screen: nil,
            deadlineMs: SpeculativePolisher.polishKeyUpDeadlineMs(willPressReturn: false))
        guard case .deadlineFallback(_, let late) = normalRes else {
            return XCTFail("expected deadline fallback for 30 ms normal deadline, got \(normalRes)")
        }
        late.cancel()

        // Send-message take: 300 ms deadline -> waits 90 ms and delivers polished text BEFORE Return!
        await polisher.beginTake(102)
        let sendKey = PolishRequestKey(takeID: 102, raw: "hey can you check this send message", context: ctx, screenVersion: 0)
        let sendRes = await polisher.resolveFinalWithDeadline(
            key: sendKey, context: ctx, screen: nil,
            deadlineMs: SpeculativePolisher.polishKeyUpDeadlineMs(willPressReturn: true))
        guard case .ready(let polishedEntry) = sendRes else {
            return XCTFail("expected polished entry within 300 ms send deadline, got \(sendRes)")
        }
        XCTAssertEqual(polishedEntry.output.text, "Hey, can you check this? Send message")
    }

    func testLatePolishIsSkippedWhenPressReturnFired() {
        XCTAssertTrue(LatePolishPatcher.shouldSchedule(postAction: nil, sent: false))
        XCTAssertFalse(LatePolishPatcher.shouldSchedule(postAction: .pressReturn, sent: false))
        XCTAssertFalse(LatePolishPatcher.shouldSchedule(postAction: nil, sent: true))
        XCTAssertFalse(LatePolishPatcher.shouldSchedule(postAction: .pressReturn, sent: true))

        let decision = LatePolishPatcher.decide(
            delivered: "ship it ",
            polished: "Ship it. ",
            sameTake: true,
            sameFocus: true,
            postActionRan: true,
            fieldTextBeforeCaret: "ship it ",
            selectionLength: 0)
        XCTAssertEqual(decision, .skip("post-paste action ran"))
    }
}
