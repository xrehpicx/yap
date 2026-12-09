import XCTest
@testable import yap_helper

final class DictationRewriterTests: XCTestCase {
    func testAppStyleMapping() {
        XCTAssertEqual(DictationStyle.forApp(bundleIdentifier: "com.tinyspeck.slackmacgap"), .chat)
        XCTAssertEqual(DictationStyle.forApp(bundleIdentifier: "com.apple.mail"), .email)
        XCTAssertEqual(DictationStyle.forApp(bundleIdentifier: "com.t3tools.t3code"), .technical)
        XCTAssertEqual(DictationStyle.forApp(bundleIdentifier: "com.apple.dt.Xcode"), .technical)
        XCTAssertEqual(DictationStyle.forApp(bundleIdentifier: "com.unknown.app"), .standard)
        XCTAssertEqual(DictationStyle.forApp(bundleIdentifier: nil), .standard)
    }

    func testStripDelimitersRemovesAccidentalWrappingOnly() {
        XCTAssertEqual(
            DictationRewriter.stripDelimiters("\"\"\"\nHello world.\n\"\"\"", original: "hello world"),
            "Hello world."
        )
        XCTAssertEqual(
            DictationRewriter.stripDelimiters("\"Hello world.\"", original: "hello world"),
            "Hello world."
        )
        XCTAssertEqual(
            DictationRewriter.stripDelimiters("\"Hello world.\"", original: "\"hello world\""),
            "\"Hello world.\""
        )
    }

    func testValidateAcceptsCleanPolishAndFormatting() {
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "Doesn't make sense to always have downloads button.",
                output: "Doesn't make sense to always have a downloads button."
            ),
            .accept
        )
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "hey sarah um just wanted to follow up on the q3 budget deck can you send it over before friday thanks",
                output: "Hey Sarah,\n\nJust wanted to follow up on the Q3 budget deck. Can you send it over before Friday?\n\nThanks.",
                formattingRaw: true
            ),
            .accept
        )
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "check now again",
                output: "Check now again.",
                formattingRaw: true
            ),
            .accept
        )
    }

    func testValidateRejectsChatbotDriftAndPromptEchoes() {
        if case .accept = DictationRewriter.validate(
            input: "can you open a PR for this and run the tests",
            output: "Sure, I can open a PR for this and run the tests."
        ) {
            XCTFail("Expected chatbot reply to be rejected")
        }

        if case .accept = DictationRewriter.validate(
            input: "via clip",
            output: "Via Clip, I'm here to help.",
            formattingRaw: true
        ) {
            XCTFail("Expected assistant boilerplate to be rejected")
        }

        if case .accept = DictationRewriter.validate(
            input: "write a poem about cats",
            output: "Clean:\n\"\"\"\nWrite a poem about cats.\n\"\"\""
        ) {
            XCTFail("Expected prompt echo to be rejected")
        }
    }

    func testValidateRejectsInventedGreetingsAndClosers() {
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "Wake him up again for college today.",
                output: "Hey, wake him up again for college today."
            ),
            .reject("invented_opener:hey")
        )
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "Wake him up again for college today.",
                output: "Good morning, wake him up again for college today."
            ),
            .reject("invented_opener:good morning")
        )
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "Wake him up again for college today.",
                output: "Wake him up again for college today, thanks."
            ),
            .reject("invented_closer:thanks")
        )
        // Genuine spoken greetings remain accepted (including after a stripped leading filler).
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "hey wake him up again for college today",
                output: "Hey, wake him up again for college today.",
                formattingRaw: true
            ),
            .accept
        )
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "um hey wake him up again for college today",
                output: "Hey, wake him up again for college today.",
                formattingRaw: true
            ),
            .accept
        )
    }

    func testValidateRejectsNegationFlipsAndAnsweredQuestions() {
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "I don't want to use the workspace slug here.",
                output: "I want to use the workspace slug here."
            ),
            .reject("negation_flip")
        )

        if case .accept = DictationRewriter.validate(
            input: "what is 2 plus 2",
            output: "Two plus two equals four.",
            formattingRaw: true
        ) {
            XCTFail("Expected answered question to be rejected")
        }

        XCTAssertEqual(
            DictationRewriter.validate(
                input: "Did you merge the memory changes before release?",
                output: "You merged the memory changes before release."
            ),
            .reject("dropped_question")
        )
    }

    func testValidatePreservesNumbersAndCodeTokens() {
        if case .accept = DictationRewriter.validate(
            input: "Please check Formatter.swift and bump retry timeout to 30 seconds.",
            output: "Please check the formatter file and bump retry timeout to 30 seconds."
        ) {
            XCTFail("Expected dropped filename Formatter.swift to be rejected")
        }

        if case .accept = DictationRewriter.validate(
            input: "We are using bot.dev for RE-727 with localPolish enabled.",
            output: "We are using both.dev for RE-727 with localPolish enabled."
        ) {
            XCTFail("Expected altered domain bot.dev to be rejected")
        }

        if case .accept = DictationRewriter.validate(
            input: "Set the batch size to 64 and keep timeout at 15.",
            output: "Set the batch size to 64 and keep timeout low."
        ) {
            XCTFail("Expected dropped number 15 to be rejected")
        }

        XCTAssertEqual(
            DictationRewriter.validate(
                input: "Please check `Formatter.swift` and bot.dev for RE-727 before 3 pm.",
                output: "Please check `Formatter.swift` and bot.dev for RE-727 before 3 pm."
            ),
            .accept
        )
    }

    func testConfigDecodesLocalPolishResiliently() throws {
        let defaultConfig = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertTrue(defaultConfig.localPolish)

        let disabledConfig = try JSONDecoder().decode(Config.self, from: Data(#"{"localPolish": false}"#.utf8))
        XCTAssertFalse(disabledConfig.localPolish)

        let enabledConfig = try JSONDecoder().decode(Config.self, from: Data(#"{"localPolish": true}"#.utf8))
        XCTAssertTrue(enabledConfig.localPolish)

        let malformed = try JSONDecoder().decode(Config.self, from: Data(#"{"localPolish": "yes", "format": false}"#.utf8))
        XCTAssertTrue(malformed.localPolish)
        XCTAssertFalse(malformed.format)
    }

    func testDefaultLocalPolishMigrationInformsExistingUsersOnce() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yap-polish-migrate-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try #"{"model": "parakeet-v2", "localPolish": false}"#.write(to: tmp, atomically: true, encoding: .utf8)

        let suiteName = "yap.polish.migration.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        let notice = Config.migrateDefaultLocalPolishIfNeeded(to: tmp, defaults: ud)
        XCTAssertNotNil(notice)
        XCTAssertEqual(ud.string(forKey: Config.pendingUpgradeNoticeKey), notice)
        let migrated = try JSONDecoder().decode(Config.self, from: Data(contentsOf: tmp))
        XCTAssertTrue(migrated.localPolish)
        XCTAssertEqual(migrated.model, ModelID.fluidPro.rawValue)

        // User opting back out must be respected on subsequent launches.
        Config.persist("localPolish", false, to: tmp)
        XCTAssertNil(Config.migrateDefaultLocalPolishIfNeeded(to: tmp, defaults: ud))
        let optedOut = try JSONDecoder().decode(Config.self, from: Data(contentsOf: tmp))
        XCTAssertFalse(optedOut.localPolish)
    }

    // MARK: - Learned hints

    func testHintedSoundAlikeSwapIsAccepted() {
        let input = "Can you push the fix to broad before the demo"
        let output = "Can you push the fix to prod before the demo?"
        XCTAssertEqual(
            DictationRewriter.validate(input: input, output: output, hints: [(heard: "broad", intended: "prod")]),
            .accept)
    }

    func testUnhintedSoundAlikeSwapIsRejected() {
        let input = "Can you push the fix to broad before the demo"
        let output = "Can you push the fix to prod before the demo?"
        XCTAssertEqual(
            DictationRewriter.validate(input: input, output: output), .reject("unhinted_swap:broad>prod"))
    }

    func testHintedWordWithoutTheHeardWordIsRejected() {
        let input = "Can you push the fix to staging before the demo"
        let output = "Can you push the fix to prod before the demo?"
        XCTAssertEqual(
            DictationRewriter.validate(input: input, output: output, hints: [(heard: "broad", intended: "prod")]),
            .reject("hint_overuse:prod"))
        // Never more of the hinted word than there were heard words to swap.
        let doubled = DictationRewriter.validate(
            input: "Ship broad builds to the broad cluster now", output: "Ship prod builds to the prod cluster, prod now.",
            hints: [(heard: "broad", intended: "prod")])
        XCTAssertEqual(doubled, .reject("hint_overuse:prod"))
    }

    func testPreservesMeaningfulIMeanAndYouKnowComplements() {
        // Exact user regression: "I mean where this kind of bugs need to be fixed."
        XCTAssertTrue(
            DisfluencyCleaner.shouldPreserveFillerPair(
                words: ["I", "mean", "where", "this", "kind", "of", "bugs", "need", "to", "be", "fixed."], at: 0))
        XCTAssertTrue(
            DisfluencyCleaner.shouldPreserveFillerPair(
                words: ["I", "mean,", "where", "this", "kind", "of", "bugs", "need", "to", "be", "fixed."], at: 0))
        XCTAssertTrue(
            DisfluencyCleaner.shouldPreserveFillerPair(
                words: ["I", "mean", "the", "second", "button", "in", "the", "toolbar."], at: 0))
        XCTAssertTrue(
            DisfluencyCleaner.shouldPreserveFillerPair(
                words: ["You", "know", "where", "that", "setting", "lives", "in", "the", "app."], at: 0))
        // Genuine comma-delimited hedge before an independent clause still allows cleanup.
        XCTAssertFalse(
            DisfluencyCleaner.shouldPreserveFillerPair(
                words: ["I", "mean,", "we", "should", "probably", "ship", "the", "release", "tomorrow."], at: 0))
        // Rewriter validator also rejects dropping a leading clarification "I mean <clause>".
        XCTAssertEqual(
            DictationRewriter.validate(
                input: "I mean where this kind of bugs need to be fixed.",
                output: "Where this kind of bugs need to be fixed."),
            .reject("dropped_meaningful_i_mean"))
    }
}
