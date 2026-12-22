import XCTest
@testable import YapCore

/// Build 5 Part A (0.1.84): the Mac's five-stage dictation pipeline on the iPhone, learned
/// corrections, sound and mood detection, and Ambient Alerts.
final class YapBuild5Tests: XCTestCase {

    // MARK: - Helpers

    private func makeStore() -> (YapSharedStore, () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild5Tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = "com.yap.tests.build5.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = YapSharedStore(
            customContainerURL: directory,
            customDefaults: defaults,
            enableDarwinNotifications: false
        )
        return (store, {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        })
    }

    private let formatter = YapTextFormatter()

    // MARK: - Stage 1: the Mac formatter behind the iPhone's switches

    func testMacFormatterRulesRunThroughTheIPhoneFormatter() {
        // Cued, inline and trailing self-corrections.
        XCTAssertEqual(
            formatter.format("Please sync and update the, not sync, I mean just update the proxy."),
            "Please just update the proxy."
        )
        XCTAssertEqual(
            formatter.format("Is there season three in Chainsaw Man? I mean season two."),
            "Is there season two in Chainsaw Man?"
        )
        XCTAssertEqual(formatter.format("Let's meet on Tuesday at 5. I mean Wednesday at 5."), "Let's meet on Wednesday at 5.")
        // A restart keeps the second attempt.
        XCTAssertEqual(formatter.format("I want to I want to ship it today."), "I want to ship it today.")
        // "Scratch that" takes the sentence before it.
        XCTAssertEqual(formatter.format("Send the deck to Bob. Scratch that. Send the deck to Maya."), "Send the deck to Maya.")
        // Tech homophones and brand names.
        XCTAssertEqual(formatter.format("Run pseudo commands on the server."), "Run sudo commands on the server.")
        XCTAssertEqual(formatter.format("I wrote pseudo code for it first."), "I wrote pseudo code for it first.")
        XCTAssertEqual(formatter.format("Push it to git hub today."), "Push it to GitHub today.")
        // Spoken addresses, filenames and stutters.
        XCTAssertEqual(formatter.format("Email me at john dot smith at gmail dot com."), "Email me at john.smith@gmail.com.")
        XCTAssertEqual(formatter.format("Open package dot json first."), "Open package.json first.")
        XCTAssertEqual(formatter.format("We we should ship the the build."), "We should ship the build.")
    }

    func testFillerLikeGoesAndTheVerbStays() {
        XCTAssertEqual(formatter.format("I like coffee."), "I like coffee.")
        XCTAssertEqual(formatter.format("It looks like rain today."), "It looks like rain today.")
        XCTAssertEqual(formatter.format("Or, like, have it as an option first."), "Or, have it as an option first.")
        XCTAssertEqual(formatter.format("We can set up like a schedule that runs for like an hour."), "We can set up a schedule that runs for an hour.")
        XCTAssertEqual(formatter.format("Um, I think we should, uh, ship it."), "I think we should ship it.")
        // Words that merely contain a filler survive.
        XCTAssertEqual(formatter.format("The umbrella is humming."), "The umbrella is humming.")
    }

    func testSpokenNumbersListsAndPunctuation() {
        XCTAssertEqual(formatter.format("The code is one two three four."), "The code is 1234.")
        XCTAssertEqual(
            formatter.format("I need three things from the store. 1. Milk. 2. Eggs. 3. A loaf of bread."),
            "I need three things from the store:\n1. Milk\n2. Eggs\n3. A loaf of bread"
        )
        XCTAssertEqual(formatter.format("Can you check if the tests pass question mark?"), "Can you check if the tests pass?")
        XCTAssertEqual(formatter.format("We shipped it exclamation point"), "We shipped it!")
        XCTAssertEqual(
            formatter.format("Dear team, new paragraph, the release is delayed until Friday, new line, thanks, Raj"),
            "Dear team,\n\nThe release is delayed until Friday.\nThanks, Raj"
        )
    }

    func testSettingsSwitchesTakeTheirPassesOut() {
        let fillersKept = YapFormattingConfig(removeFillerWords: false)
        XCTAssertEqual(formatter.format("Um, I think we should ship it.", config: fillersKept), "Um, I think we should ship it.")

        let restartsKept = YapFormattingConfig(cleanSelfRepairs: false)
        XCTAssertEqual(
            formatter.format("Send the deck to Bob. Scratch that. Send the deck to Maya.", config: restartsKept),
            "Send the deck to Bob. Scratch that. Send the deck to Maya."
        )

        let literal = YapFormattingConfig(smartPunctuation: false)
        XCTAssertEqual(formatter.format("We shipped it exclamation point", config: literal), "We shipped it exclamation point")

        let lowercase = YapFormattingConfig(autoCapitalize: false)
        XCTAssertEqual(formatter.format("we should go. then eat.", config: lowercase), "we should go. then eat.")

        // The rest of the Mac's rules still run with every switch off.
        let allOff = YapFormattingConfig(
            removeFillerWords: false, smartPunctuation: false, autoCapitalize: false, cleanSelfRepairs: false
        )
        XCTAssertEqual(formatter.format("um email john at gmail dot com", config: allOff), "um email john@gmail.com")
    }

    func testUnpunctuatedCorrectionsOnlyFireWithoutPunctuation() {
        XCTAssertEqual(formatter.format("let's meet at 3 pm wait no 4 pm tomorrow"), "Let's meet at 4 pm tomorrow.")
        XCTAssertEqual(formatter.format("assign it to alex i meant sarah"), "Assign it to sarah.")
        // In punctuated speech these are ordinary sentences and nothing is cut out of them.
        XCTAssertEqual(formatter.format("There's actually no way to do that."), "There's actually no way to do that.")
        XCTAssertEqual(formatter.format("Yes, that's what I meant to say."), "Yes, that's what I meant to say.")
        XCTAssertEqual(formatter.format("that's what i meant to say"), "That's what I meant to say.")
    }

    func testFinishLeavesAddressesFilenamesAndListsAlone() {
        XCTAssertEqual(formatter.finish("package.json has the version"), "package.json has the version.")
        XCTAssertEqual(formatter.finish("mail i@yap.app about the build i made"), "Mail i@yap.app about the build I made.")
        XCTAssertEqual(formatter.finish("i think i'm done and i've checked"), "I think I'm done and I've checked.")
        XCTAssertEqual(formatter.finish("Shopping:\n1. Milk\n2. Eggs"), "Shopping:\n1. Milk\n2. Eggs")
        XCTAssertEqual(formatter.finish("that costs 1,000 dollars"), "That costs 1,000 dollars.")
    }

    func testSnippetExpansionsWithDollarSignsAreInsertedLiterally() {
        let snippets = [YapSnippet(label: "Rate", trigger: "my rate", expansion: "$150 per hour (net $0)")]
        XCTAssertEqual(
            formatter.format("I charge my rate for this", snippets: snippets),
            "I charge $150 per hour (net $0) for this."
        )
    }

    // MARK: - Learned corrections

    func testConfidentLearnedCorrectionsAreAppliedAsWholeWords() {
        let learned = [YapLearnedCorrection(heard: "broad", intended: "prod", confidence: 0.95)]
        let outcome = YapLearnedCorrections.apply(learned, to: "Ship it to broad. Broad is down, the broadcast is fine.")
        XCTAssertEqual(outcome.text, "Ship it to prod. Prod is down, the broadcast is fine.")
        XCTAssertEqual(outcome.appliedCount, 2)
        XCTAssertTrue(outcome.hints.isEmpty)
    }

    func testUncertainLearnedCorrectionsBecomeHintsAndDeletedOnesDoNothing() {
        let learned = [
            YapLearnedCorrection(heard: "broad", intended: "prod", confidence: 0.5),
            YapLearnedCorrection(heard: "stage", intended: "staging", confidence: 0.99, deleted: true),
            YapLearnedCorrection(heard: "kite", intended: "kit", confidence: 0.1),
            YapLearnedCorrection(heard: "absent", intended: "present", confidence: 0.5),
        ]
        let outcome = YapLearnedCorrections.apply(learned, to: "Push broad to stage with the kite.")
        XCTAssertEqual(outcome.text, "Push broad to stage with the kite.")
        XCTAssertEqual(outcome.appliedCount, 0)
        XCTAssertEqual(outcome.hints, [YapLearnedHint(heard: "broad", intended: "prod")])
    }

    func testLearnedCorrectionKeepsMixedCaseAndPrefersTheMoreConfidentOfTwo() {
        let learned = [
            YapLearnedCorrection(heard: "get hub", intended: "GitHub", confidence: 0.9),
            YapLearnedCorrection(heard: "tale", intended: "tail", confidence: 0.85),
            YapLearnedCorrection(heard: "tale", intended: "tile", confidence: 0.95),
        ]
        let outcome = YapLearnedCorrections.apply(learned, to: "Get hub has the tale.")
        XCTAssertEqual(outcome.text, "GitHub has the tile.")
    }

    func testLearnedCorrectionsRoundTripThroughTheStoreNewestWins() throws {
        let (store, cleanup) = makeStore()
        defer { cleanup() }
        XCTAssertTrue(store.loadLearnedCorrections().isEmpty)

        let old = YapLearnedCorrection(
            heard: "broad", intended: "prod", confidence: 0.4, updatedAt: Date(timeIntervalSince1970: 100)
        )
        let new = YapLearnedCorrection(
            heard: "Broad", intended: "prod", confidence: 0.9, updatedAt: Date(timeIntervalSince1970: 200)
        )
        store.saveLearnedCorrections([old])
        store.upsertLearnedCorrection(new)
        store.upsertLearnedCorrection(old)

        let loaded = store.loadLearnedCorrections()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.confidence, 0.9)
        XCTAssertEqual(loaded.first?.id, "broad→prod")

        // What the Mac will send in Part B decodes, with or without the optional fields.
        let wire = #"[{"heard":"tale","intended":"tail"},{"heard":"a","intended":"b","confidence":7,"deleted":true}]"#
        let decoded = try JSONDecoder().decode([YapLearnedCorrection].self, from: Data(wire.utf8))
        XCTAssertEqual(decoded[0].confidence, 1.0)
        XCTAssertFalse(decoded[0].deleted)
        XCTAssertEqual(decoded[1].confidence, 1.0)
        XCTAssertFalse(decoded[1].isUsable)
    }

    // MARK: - The five-stage pipeline

    private func options(
        formatting: YapFormattingConfig = YapFormattingConfig(),
        vocabulary: [YapVocabularyEntry] = [],
        snippets: [YapSnippet] = [],
        learned: [YapLearnedCorrection] = [],
        neural: Bool = true,
        rewrite: Bool = true
    ) -> YapDictationOptions {
        YapDictationOptions(
            formatting: formatting,
            vocabulary: vocabulary,
            snippets: snippets,
            learned: learned,
            neuralFormattingEnabled: neural,
            smartRewriteEnabled: rewrite
        )
    }

    func testPipelineRunsTheStagesInTheMacsOrder() async {
        let order = Recorder()
        let stages = YapDictationStages(
            cleanDisfluencies: { text in
                order.add("clean:\(text)")
                return text.replacingOccurrences(of: " you know,", with: "")
            },
            repairSentences: { text in
                order.add("repair:\(text)")
                return text.replacingOccurrences(of: "Open the settings tab. ", with: "")
            },
            rewrite: { request in
                order.add("rewrite:\(request.input)")
                return .text(request.input)
            }
        )
        let vocabulary = [YapVocabularyEntry(spokenForm: "history tab", replacement: "History tab")]
        let result = await YapDictationPipeline.run(
            "Um, open the settings tab. Open the history tab, you know, right now please.",
            options: options(vocabulary: vocabulary),
            stages: stages
        )

        XCTAssertEqual(order.items, [
            // Stage 1 already took the "um" out before the tagger saw it.
            "clean:Open the settings tab. Open the history tab, you know, right now please.",
            "repair:Open the settings tab. Open the history tab, right now please.",
            // Stage 4 (vocabulary) ran before the rewrite.
            "rewrite:Open the History tab, right now please.",
        ])
        XCTAssertEqual(result.text, "Open the History tab, right now please.")
        XCTAssertTrue(result.ranDisfluencyCleaner)
        XCTAssertTrue(result.ranSentenceRepair)
        XCTAssertTrue(result.neuralChangedText)
        XCTAssertEqual(result.rewrite, .unchanged)
    }

    func testPipelineKeepsThePolishOnlyWhenTheValidatorAcceptsIt() async {
        let input = "can you open a PR for this and run the tests before merging"

        let accepted = await YapDictationPipeline.run(
            input,
            options: options(),
            stages: YapDictationStages(rewrite: { _ in .text("Can you open a PR for this, and run the tests before merging?") })
        )
        XCTAssertEqual(accepted.rewrite, .accepted)
        XCTAssertEqual(accepted.text, "Can you open a PR for this, and run the tests before merging?")
        XCTAssertEqual(accepted.textBeforeRewrite, "Can you open a PR for this and run the tests before merging?")

        // A chatbot answer, an invented greeting and a made-up sentence are all thrown away.
        for (bad, code) in [
            ("Sure, I can help you open a PR and run the tests before merging!", "assistant_phrase"),
            ("Hey, can you open a PR for this and run the tests before merging?", "invented_opener"),
            ("Can you open a PR? The deployment pipeline requires approval from security reviewers.", "too_many_novel"),
        ] {
            let result = await YapDictationPipeline.run(
                input, options: options(), stages: YapDictationStages(rewrite: { _ in .text(bad) })
            )
            XCTAssertEqual(result.rewrite, .rejected(code: code), bad)
            XCTAssertEqual(result.text, "Can you open a PR for this and run the tests before merging?", bad)
        }
    }

    func testPipelineKeepsTheNeuralTextWhenTheModelIsSlowMissingOrFails() async {
        let input = "please send the notes to the whole team before friday"
        let expected = "Please send the notes to the whole team before friday."
        for (response, outcome) in [
            (YapRewriteResponse.timedOut, YapRewriteOutcome.timedOut),
            (.unavailable, .unavailable),
            (.failed, .failed),
        ] {
            let result = await YapDictationPipeline.run(
                input, options: options(), stages: YapDictationStages(rewrite: { _ in response })
            )
            XCTAssertEqual(result.rewrite, outcome)
            XCTAssertEqual(result.text, expected)
        }
    }

    func testPipelineSkipsThePolishForShortTakesSnippetsAndWhenSwitchedOff() async {
        let called = Recorder()
        let stages = YapDictationStages(rewrite: { request in
            called.add(request.input)
            return .text("Something else entirely.")
        })

        let short = await YapDictationPipeline.run("ship it today", options: options(), stages: stages)
        XCTAssertEqual(short.rewrite, .skipped)
        XCTAssertEqual(short.text, "Ship it today.")

        let off = await YapDictationPipeline.run(
            "please send the notes to the whole team", options: options(rewrite: false), stages: stages
        )
        XCTAssertEqual(off.rewrite, .off)

        // The polish removes fillers and punctuates: with one of those switched off it stays out.
        let fillersKept = await YapDictationPipeline.run(
            "please send the notes to the whole team",
            options: options(formatting: YapFormattingConfig(removeFillerWords: false)),
            stages: stages
        )
        XCTAssertEqual(fillersKept.rewrite, .off)

        let snippets = [YapSnippet(label: "OMW", trigger: "on my way note", expansion: "On my way now, there in 10.")]
        let snippet = await YapDictationPipeline.run("On my way note.", options: options(snippets: snippets), stages: stages)
        XCTAssertTrue(snippet.wasWholeSnippet)
        XCTAssertEqual(snippet.text, "On my way now, there in 10.")

        XCTAssertTrue(called.items.isEmpty)
    }

    func testNeuralStagesFollowTheirSwitches() async {
        let called = Recorder()
        let stages = YapDictationStages(
            cleanDisfluencies: { called.add("clean"); return $0 },
            repairSentences: { called.add("repair"); return $0 }
        )
        let text = "We should ship the build today."

        _ = await YapDictationPipeline.run(text, options: options(neural: false), stages: stages)
        XCTAssertEqual(called.items, [])

        _ = await YapDictationPipeline.run(
            text, options: options(formatting: YapFormattingConfig(removeFillerWords: false)), stages: stages
        )
        XCTAssertEqual(called.items, ["repair"])

        called.reset()
        _ = await YapDictationPipeline.run(
            text, options: options(formatting: YapFormattingConfig(cleanSelfRepairs: false)), stages: stages
        )
        XCTAssertEqual(called.items, ["clean"])

        // A tagger that deleted everything is ignored.
        let wiped = await YapDictationPipeline.run(
            text, options: options(), stages: YapDictationStages(cleanDisfluencies: { _ in "" })
        )
        XCTAssertEqual(wiped.text, text)
    }

    func testPolishMayNotRewriteVocabularyOrSnippetText() async {
        let vocabulary = [YapVocabularyEntry(spokenForm: "fluid audio", replacement: "FluidAudio")]
        let result = await YapDictationPipeline.run(
            "the fluid audio models run on this phone all the time",
            options: options(vocabulary: vocabulary),
            stages: YapDictationStages(rewrite: { _ in .text("The Fluid Audio models run on this phone all the time.") })
        )
        XCTAssertEqual(result.rewrite, .rejected(code: "changed_personal_term"))
        XCTAssertEqual(result.text, "The FluidAudio models run on this phone all the time.")
    }

    func testPolishKeepsTheDictationsOwnQuoteStyle() async {
        // The model only swapped a straight apostrophe for a curly one: nothing changed.
        let curly = await YapDictationPipeline.run(
            "let's ship the keyboard build at four today",
            options: options(),
            stages: YapDictationStages(rewrite: { _ in .text("Let’s ship the keyboard build at four today.") })
        )
        XCTAssertEqual(curly.rewrite, .unchanged)
        XCTAssertEqual(curly.text, "Let's ship the keyboard build at four today.")

        XCTAssertEqual(
            YapDictationPipeline.matchQuoteStyle(of: "she said \"go\" and it's done", in: "She said “go” and it’s done."),
            "She said \"go\" and it's done."
        )
        // A dictation that already had typographic quotes keeps them.
        XCTAssertEqual(YapDictationPipeline.matchQuoteStyle(of: "it’s “fine”", in: "It’s “fine”."), "It’s “fine”.")
    }

    func testLearnedHintsReachTheRewriteAndOnlyAnExactSwapIsAccepted() async {
        let learned = [YapLearnedCorrection(heard: "broad", intended: "prod", confidence: 0.5)]
        let seen = Recorder()
        let swapped = await YapDictationPipeline.run(
            "can you push the fix to broad before the demo",
            options: options(learned: learned),
            stages: YapDictationStages(rewrite: { request in
                seen.add(request.system)
                return .text("Can you push the fix to prod before the demo?")
            })
        )
        XCTAssertEqual(swapped.rewrite, .accepted)
        XCTAssertEqual(swapped.hintCount, 1)
        XCTAssertTrue(seen.items.first?.contains("often says “broad” when they mean “prod”") ?? false)

        // Without the hint the same swap is the model re-hearing audio it never heard.
        let unhinted = await YapDictationPipeline.run(
            "can you push the fix to broad before the demo",
            options: options(),
            stages: YapDictationStages(rewrite: { _ in .text("Can you push the fix to prod before the demo?") })
        )
        XCTAssertEqual(unhinted.rewrite, .rejected(code: "unhinted_swap"))
        XCTAssertEqual(unhinted.text, "Can you push the fix to broad before the demo?")
    }

    func testRewriteRequestIsTheMacsPromptAndOutcomesNeverLogWords() {
        let request = YapDictationRewriter.makeRequest("please send the notes to the whole team")
        XCTAssertEqual(request?.system, YapDictationRewriter.systemPrompt)
        XCTAssertEqual(request?.prompt, "Clean:\n\"\"\"\nplease send the notes to the whole team\n\"\"\"")
        XCTAssertEqual(request?.examples.count, 14)
        XCTAssertEqual(request?.messages.count, 16)
        XCTAssertEqual(request?.messages.first?["role"], "system")
        XCTAssertEqual(request?.maxTokens, 48)
        XCTAssertNil(YapDictationRewriter.makeRequest("ship it"))
        XCTAssertNil(YapDictationRewriter.makeRequest(String(repeating: "word ", count: 451)))
        XCTAssertEqual(
            YapDictationRewriter.makeRequest("reply to the thread soon", style: .email)?.prompt.hasPrefix("Clean (email):\n"),
            true
        )

        XCTAssertEqual(YapDictationRewriter.reasonCode("dropped_number:42"), "dropped_number")
        XCTAssertEqual(YapDictationRewriter.reasonCode("unhinted_swap:broad>prod"), "unhinted_swap")
        XCTAssertEqual(YapRewriteOutcome.rejected(code: "dropped_number").logValue, "rejected_dropped_number")
        XCTAssertEqual(YapRewriteOutcome.timedOut.logValue, "timeout")
    }

    func testValidatorKeepsNumbersAddressesAndQuestions() {
        func verdict(_ input: String, _ output: String) -> YapDictationRewriter.Verdict {
            YapDictationRewriter.validate(input: input, output: output)
        }
        XCTAssertEqual(verdict("meet me at 4 30 in room 12 tomorrow", "Meet me at 4 30 in room 12 tomorrow."), .accept)
        XCTAssertEqual(verdict("meet me at 4 30 in room 12 tomorrow", "Meet me in room 12 tomorrow."), .reject("dropped_number:4"))
        XCTAssertEqual(
            verdict("open yap.app/docs and check config.json today", "Open the docs and check the config today."),
            .reject("dropped_code:yap.app")
        )
        XCTAssertEqual(verdict("what is 2 plus 2", "4"), .reject("len_ratio:0.20"))
        XCTAssertEqual(verdict("do not merge this branch until friday", "Merge this branch on Friday."), .reject("negation_flip"))
        XCTAssertEqual(verdict("is the build ready to ship yet?", "The build is ready to ship."), .reject("dropped_question"))
    }

    // MARK: - Settings & stored turns

    func testSettingsFromAnOlderBuildGetTheNewDefaults() throws {
        let legacy = #"{"speechEngine":"parakeet_local","privacyLockEnabled":true}"#
        let settings = try JSONDecoder().decode(YapSettings.self, from: Data(legacy.utf8))
        XCTAssertTrue(settings.privacyLockEnabled)
        XCTAssertTrue(settings.neuralFormattingEnabled)
        XCTAssertTrue(settings.smartRewriteEnabled)
        XCTAssertEqual(settings.ambientAlerts, YapAmbientAlertSettings())
        XCTAssertFalse(settings.ambientAlerts.needsNotifications)

        var changed = YapSettings()
        changed.neuralFormattingEnabled = false
        changed.smartRewriteEnabled = false
        changed.ambientAlerts = YapAmbientAlertSettings(
            mentionAlertsEnabled: true, watchWords: "Raj, urgent", soundAlertsEnabled: true, soundCategories: [.doorbell, .knocking]
        )
        let roundTrip = try JSONDecoder().decode(YapSettings.self, from: JSONEncoder().encode(changed))
        XCTAssertEqual(roundTrip, changed)

        let future = #"{"ambientAlerts":{"soundAlertsEnabled":true,"soundCategories":["doorbell","meteor"]}}"#
        let decoded = try JSONDecoder().decode(YapSettings.self, from: Data(future.utf8))
        XCTAssertEqual(decoded.ambientAlerts.soundCategories, [.doorbell])
    }

    func testTurnsDecodeAcrossBuilds() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Build 4: no confidence.
        let old = #"{"id":"59415000-0000-4000-8000-000000000001","speaker":"Maya","text":"Hi","timestamp":"2026-12-19T10:00:00Z","source":"meeting","soundTags":["decision"],"moodTag":"focused"}"#
        let oldTurn = try decoder.decode(YapTranscriptTurn.self, from: Data(old.utf8))
        XCTAssertEqual(oldTurn.soundTags, [.decision])
        XCTAssertEqual(oldTurn.moodTag, .focused)
        XCTAssertNil(oldTurn.moodConfidence)
        XCTAssertEqual(oldTurn.source, .meeting)

        // A later build: a tag and a mood this one has never heard of.
        let future = #"{"id":"59415000-0000-4000-8000-000000000002","speaker":"Alex","text":"Hi","timestamp":"2026-12-19T10:00:00Z","source":"ambient","soundTags":["laughter","thunderclap"],"moodTag":"wistful","moodConfidence":0.7}"#
        let futureTurn = try decoder.decode(YapTranscriptTurn.self, from: Data(future.utf8))
        XCTAssertEqual(futureTurn.soundTags, [.laughter])
        XCTAssertNil(futureTurn.moodTag)
        XCTAssertEqual(futureTurn.moodConfidence, 0.7)

        let (store, cleanup) = makeStore()
        defer { cleanup() }
        let turn = YapTranscriptTurn(
            speaker: "You", text: "That is hilarious.", soundTags: [.laughter, .dogBark], moodTag: .upbeat, moodConfidence: 0.81
        )
        store.appendTurn(turn)
        XCTAssertEqual(store.loadTurns().first?.soundTags, [.laughter, .dogBark])
        XCTAssertEqual(store.loadTurns().first?.moodTag, .upbeat)
        XCTAssertEqual(store.loadTurns().first?.moodConfidence, 0.81)
    }

    func testEverySoundTagAndMoodHasALabelAndASymbol() {
        for tag in YapSoundTag.allCases {
            XCTAssertFalse(tag.displayLabel.isEmpty)
            XCTAssertFalse(tag.symbolName.isEmpty)
        }
        XCTAssertEqual(YapSoundTag.allCases.filter { !$0.isAcoustic }, [.decision, .actionItem, .question, .focus])
        for mood in YapMoodTag.allCases {
            XCTAssertFalse(mood.symbolName.isEmpty)
        }
        XCTAssertEqual(YapMoodTag.tense.displayLabel, "Tense")
        XCTAssertEqual(YapMoodTag.energetic.displayLabel, "Energetic")
    }

    // MARK: - Unfinished phrases

    func testAnUnfinishedPhraseIsNotClosedWithAPeriod() {
        let formatter = YapTextFormatter()
        XCTAssertEqual(formatter.format("I can just talk and then"), "I can just talk and then")
        XCTAssertEqual(formatter.format("We try dictation, it will like"), "We try dictation, it will like")
        XCTAssertEqual(formatter.format("we should ship it BECAUSE"), "We should ship it BECAUSE")
        for word in ["by", "without", "between", "against", "during", "towards", "via", "per", "despite"] {
            XCTAssertEqual(formatter.format("It was built \(word)"), "It was built \(word)")
        }
        XCTAssertEqual(formatter.format("We need to do this without"), "We need to do this without")
        // Finished sentences still get their closing mark.
        XCTAssertEqual(formatter.format("This is insane"), "This is insane.")
        XCTAssertEqual(formatter.format("we shipped the new android"), "We shipped the new android.")
        XCTAssertEqual(formatter.format("what is this for"), "What is this for?")
        // What the speaker or the recognizer closed stays closed.
        XCTAssertEqual(formatter.format("Turn the lights on."), "Turn the lights on.")
        XCTAssertEqual(formatter.format("we need pens, paper, etc."), "We need pens, paper, etc.")
    }

    /// The same phrases as `FormatterTests` on the Mac.
    func testAFinishedSentenceThatEndsInAParticleIsClosed() {
        let formatter = YapTextFormatter()
        XCTAssertEqual(formatter.format("The meeting is over"), "The meeting is over.")
        XCTAssertEqual(formatter.format("I'll be right over"), "I'll be right over.")
        XCTAssertEqual(formatter.format("Let's head out"), "Let's head out.")
        XCTAssertEqual(formatter.format("Come on."), "Come on.")
        XCTAssertEqual(formatter.format("I went to the"), "I went to the")
        for closed in [
            "The meeting is over", "I'll be right over", "Come on", "Let's head out", "Turn it on", "Count me in", "He walked in",
            "The site is down", "The time is up", "The deal is off", "We made it through", "She turned around", "The end is near",
            "We are falling behind", "The company went under", "I have seen this before", "I think so", "I know that",
            "See you then", "The day after", "I will call her", "The book is his", "We chose plan A",
        ] {
            XCTAssertFalse(YapMacFormatter.endsOpen(closed), closed)
            XCTAssertEqual(YapMacFormatter.keepingOpenEnd(closed + ".", of: closed), closed + ".")
            XCTAssertEqual(formatter.format(closed + "."), closed + ".")
        }
        for open in [
            "I can just talk and then", "We try dictation, it will like", "It was built by", "We need to do this without",
            "I went to the", "Send it from", "Talked about", "Between", "During", "Into", "Without", "With", "Because", "And",
            "It is going to be a", "this is for my", "we put it underneath", "and so", "we moved it so that",
        ] {
            XCTAssertTrue(YapMacFormatter.endsOpen(open), open)
            XCTAssertEqual(YapMacFormatter.keepingOpenEnd(open + ".", of: open), open)
            XCTAssertFalse(formatter.format(open).hasSuffix("."), open)
        }
        XCTAssertEqual(
            YapMacFormatter.format("The meeting is over new line we ship it"), "The meeting is over.\nWe ship it")
    }

    func testAnUnfinishedLineBeforeASpokenLineBreakStaysOpen() {
        XCTAssertEqual(
            YapMacFormatter.format("I can just talk and then new line we ship it"), "I can just talk and then\nWe ship it")
        XCTAssertEqual(
            YapMacFormatter.format("Please turn the lights on. New line. We ship it."),
            "Please turn the lights on.\nWe ship it.")
        XCTAssertEqual(
            YapMacFormatter.format("the release slipped again new line we ship it"),
            "The release slipped again.\nWe ship it")
        XCTAssertEqual(YapMacFormatter.format("It was built by new line we ship it"), "It was built by\nWe ship it")
    }

    func testAnAbbreviationKeepsItsPeriodBeforeASpokenLineBreak() {
        XCTAssertEqual(YapMacFormatter.format("Dear Dr. new line go"), "Dear Dr.\nGo")
        XCTAssertEqual(YapMacFormatter.format("Acme Inc. new paragraph go"), "Acme Inc.\n\nGo")
        // Any other short line still ends in a comma.
        XCTAssertEqual(YapMacFormatter.format("Dear team. new line go"), "Dear team,\nGo")
        XCTAssertEqual(YapMacFormatter.format("Dear team new line go"), "Dear team,\nGo")
    }

    func testWordsAreCountedWhateverTheirApostropheOrScript() {
        for short in ["I’m on my way", "I'm on my way", "Iʼm on my way", "'", "’ ' ‘ ʼ '", "we ' ' ' go", "", "don’t"] {
            XCTAssertFalse(YapDictationRewriter.shouldPolish(short), short)
        }
        for long in ["I’m on my way home", "I'm on my way home", "où est passé l’été dernier", "мы сегодня идём домой пешком"] {
            XCTAssertTrue(YapDictationRewriter.shouldPolish(long), long)
        }
    }

    func testThePolishDoesNotCloseAnUnfinishedPhrase() async {
        func polished(_ raw: String, answer: String) async -> String {
            let stages = YapDictationStages(rewrite: { _ in .text(answer) })
            return await YapDictationPipeline.run(raw, options: YapDictationOptions(), stages: stages).text
        }
        var text = await polished("I can just talk and then", answer: "I can just talk and then.")
        XCTAssertEqual(text, "I can just talk and then")
        text = await polished("We try dictation, it will like", answer: "We try dictation, it will like...")
        XCTAssertEqual(text, "We try dictation, it will like")
        text = await polished("I think that this is insane", answer: "I think that this is insane.")
        XCTAssertEqual(text, "I think that this is insane.")
        // A question the model recognized is a question.
        text = await polished("so tell me what it looks like", answer: "So tell me, what does it look like?")
        XCTAssertFalse(text.hasSuffix("."))
    }

    // MARK: - Sound events

    func testSoundRulesPickCuratedSoundsAndIgnoreSpeech() {
        let labels = ["Speech", "Laughter", "Doorbell", "Dog", "Music", "Silence", "Owl", "Ding"]
        // Somebody laughing over a doorbell; "Owl" is not something Yap reports.
        let sounds = YapSoundEventRules.sounds(probs: [0.5, 0.61, 0.44, 0.10, 0.20, 0.9, 0.95, 0.31], labels: labels)
        XCTAssertEqual(sounds.map(\.tag), [.laughter, .doorbell])
        XCTAssertEqual(sounds.first?.confidence ?? 0, 0.61, accuracy: 0.001)

        // Below a rule's own threshold nothing is reported.
        XCTAssertTrue(YapSoundEventRules.sounds(probs: [0, 0.29, 0.31, 0.31, 0.35, 0, 0, 0.31], labels: labels).isEmpty)
        XCTAssertEqual(
            YapSoundEventRules.sounds(probs: [0, 0, 0.33, 0.33, 0, 0, 0, 0], labels: labels).map(\.tag),
            [.dogBark, .doorbell]
        )
    }

    func testMusicNeedsMoreEvidenceWhileSomeoneIsTalking() {
        let labels = ["Speech", "Music", "Crying"]
        XCTAssertEqual(YapSoundEventRules.sounds(probs: [0.2, 0.5, 0.5], labels: labels).map(\.tag), [.crying, .music])
        XCTAssertTrue(YapSoundEventRules.sounds(probs: [0.9, 0.5, 0.5], labels: labels).isEmpty)
        XCTAssertEqual(YapSoundEventRules.sounds(probs: [0.9, 0.7, 0.5], labels: labels).map(\.tag), [.music])
    }

    func testSoundsOfAnUtteranceAreMergedAndWindowed() {
        let merged = YapSoundEventRules.merge([
            [YapDetectedSound(tag: .laughter, confidence: 0.4), YapDetectedSound(tag: .music, confidence: 0.5)],
            [YapDetectedSound(tag: .laughter, confidence: 0.9)],
            [YapDetectedSound(tag: .dogBark, confidence: 0.6), YapDetectedSound(tag: .knock, confidence: 0.35)],
        ])
        XCTAssertEqual(merged.map(\.tag), [.laughter, .dogBark, .music])
        XCTAssertEqual(merged.first?.confidence, 0.9)

        XCTAssertEqual(YapSoundEventRules.windowOffsets(sampleCount: 0), [])
        XCTAssertEqual(YapSoundEventRules.windowOffsets(sampleCount: 3_000), [])
        XCTAssertEqual(YapSoundEventRules.windowOffsets(sampleCount: 16_000), [0])
        XCTAssertEqual(YapSoundEventRules.windowOffsets(sampleCount: 40_800), [0])
        XCTAssertEqual(YapSoundEventRules.windowOffsets(sampleCount: 81_600), [0, 20_400, 40_800])
        XCTAssertTrue(YapSoundEventRules.isAudible(rms: 0.0001, peak: 0.02))
        XCTAssertFalse(YapSoundEventRules.isAudible(rms: 0.0001, peak: 0.001))

        // Every rule's tag is a sound, and a doorbell is a rule of its own on the iPhone.
        XCTAssertTrue(YapSoundEventRules.curatedRules.allSatisfy { $0.tag.isAcoustic })
        XCTAssertEqual(Set(YapSoundEventRules.curatedRules.map(\.tag)).count, YapSoundEventRules.curatedRules.count)
        for category in YapSoundAlertCategory.allCases {
            XCTAssertTrue(YapSoundEventRules.curatedRules.contains { $0.tag == category.tag }, category.rawValue)
        }
    }

    // MARK: - Mood

    func testMoodFollowsSoundsWordsAndDelivery() {
        let analyzer = YapMoodAnalyzer()

        XCTAssertEqual(analyzer.analyze(text: "Okay that one got me.", soundTags: [.laughter])?.mood, .upbeat)
        XCTAssertEqual(analyzer.analyze(text: "I'm worried, this is broken and I'm frustrated.", soundTags: [.sigh])?.mood, .tense)
        XCTAssertEqual(analyzer.analyze(text: "This is urgent, we need it right now, the deadline is today.")?.mood, .urgent)
        XCTAssertEqual(analyzer.analyze(text: "Next step: we need to verify the build and make sure the plan holds.")?.mood, .focused)
        XCTAssertEqual(analyzer.analyze(text: "No rush, take your time, it's all good.")?.mood, .calm)
        XCTAssertEqual(analyzer.analyze(text: "Looking back, I wonder if perhaps we moved too fast.")?.mood, .reflective)

        let loudAndFast = YapProsody(loudness: 0.2, variability: 0.9, wordsPerSecond: 4.2)
        XCTAssertEqual(analyzer.analyze(text: "Wow, I'm so excited, let's go!", prosody: loudAndFast)?.mood, .energetic)

        let quietAndSlow = YapProsody(loudness: 0.02, variability: 0.3, wordsPerSecond: 1.4)
        XCTAssertEqual(
            analyzer.analyze(text: "The table is by the window near the door.", prosody: quietAndSlow, sentiment: 0)?.mood,
            .calm
        )

        let steady = YapProsody(loudness: 0.07, variability: 0.3, wordsPerSecond: 2.6)
        XCTAssertEqual(
            analyzer.analyze(text: "The table is by the window near the door.", prosody: steady, sentiment: 0)?.mood,
            .focused
        )
        // The same flat sentence said angrily reads as tense, said happily as upbeat.
        XCTAssertEqual(analyzer.analyze(text: "The table is by the window near the door.", sentiment: -0.9)?.mood, .tense)
        XCTAssertEqual(analyzer.analyze(text: "The table is by the window near the door.", sentiment: 0.9)?.mood, .upbeat)
    }

    func testMoodNeedsEvidenceAndReportsItsConfidence() {
        let analyzer = YapMoodAnalyzer()
        XCTAssertNil(analyzer.analyze(text: ""))
        XCTAssertNil(analyzer.analyze(text: "The table is by the window near the door.", sentiment: 0))
        XCTAssertNil(analyzer.analyze(text: "The table is by the window near the door.", sentiment: 0.2))

        let strong = analyzer.analyze(text: "This is urgent, do it immediately, it's an emergency.", soundTags: [.alarm])
        let weak = analyzer.analyze(text: "Okay.", soundTags: [.laughter])
        XCTAssertEqual(strong?.mood, .urgent)
        XCTAssertGreaterThan(strong?.confidence ?? 0, weak?.confidence ?? 1)
        for reading in [strong, weak].compactMap({ $0 }) {
            XCTAssertGreaterThanOrEqual(reading.confidence, YapMoodAnalyzer.minimumConfidence)
            XCTAssertLessThanOrEqual(reading.confidence, YapMoodAnalyzer.maximumConfidence)
        }

        // Whole words only: "great" is not in "greatly", "easy" is not in "uneasy".
        XCTAssertNil(analyzer.analyze(text: "Greatly uneasy grates.", sentiment: 0))
    }

    func testProsodyIsMeasuredFromSamples() {
        // One second of a steady tone, then one of near silence.
        let tone = (0..<16_000).map { Float(sin(Double($0) * 0.2) * 0.3) }
        let quiet = [Float](repeating: 0.0005, count: 16_000)
        let prosody = YapProsody.measure(samples: tone + quiet, speechDuration: 1.0, wordCount: 3)
        XCTAssertNotNil(prosody)
        XCTAssertEqual(prosody?.loudness ?? 0, 0.212, accuracy: 0.01)
        XCTAssertLessThan(prosody?.variability ?? 1, 0.05)
        XCTAssertEqual(prosody?.wordsPerSecond ?? 0, 3.0, accuracy: 0.001)

        XCTAssertNil(YapProsody.measure(samples: [], speechDuration: 1, wordCount: 1))
        XCTAssertNil(YapProsody.measure(samples: [Float](repeating: 0, count: 16_000), speechDuration: 1, wordCount: 1))
    }

    // MARK: - Ambient Alerts

    func testWatchWordsAreParsedFromWhatWasTyped() {
        let settings = YapAmbientAlertSettings(mentionAlertsEnabled: true, watchWords: " Raj ,urgent,, raj\nproject x; a ")
        XCTAssertEqual(settings.parsedWatchWords, ["Raj", "urgent", "project x"])
        XCTAssertTrue(settings.watchesMentions)
        XCTAssertFalse(YapAmbientAlertSettings(mentionAlertsEnabled: true, watchWords: " , ").watchesMentions)
        XCTAssertFalse(YapAmbientAlertSettings(mentionAlertsEnabled: false, watchWords: "Raj").watchesMentions)
        XCTAssertTrue(YapAmbientAlertSettings(mentionAlertsEnabled: true).needsNotifications)

        XCTAssertTrue(YapAmbientAlertEngine.mentions("Raj", in: "Ask raj's team."))
        XCTAssertTrue(YapAmbientAlertEngine.mentions("project x", in: "Is Project  X late?"))
        XCTAssertFalse(YapAmbientAlertEngine.mentions("art", in: "Start the party."))
    }

    func testMentionAlertQuotesTheTurnAndCoolsDownPerWord() {
        var engine = YapAmbientAlertEngine()
        let settings = YapAmbientAlertSettings(mentionAlertsEnabled: true, watchWords: "Raj, urgent")
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        let first = engine.alerts(
            text: "Raj, this is urgent.", soundTags: [], settings: settings, privacyLockEnabled: false, now: start
        )
        XCTAssertEqual(first.map(\.ruleKey), ["mention:raj", "mention:urgent"])
        XCTAssertEqual(first.first?.title, "“Raj” mentioned")
        XCTAssertEqual(first.first?.body, "“Raj, this is urgent.”")

        // Said again within 45 seconds: nothing. A different word still fires.
        XCTAssertTrue(engine.alerts(
            text: "Raj?", soundTags: [], settings: settings, privacyLockEnabled: false, now: start.addingTimeInterval(44)
        ).isEmpty)
        XCTAssertTrue(engine.isCoolingDown("mention:raj", now: start.addingTimeInterval(44)))

        let later = engine.alerts(
            text: "Raj?", soundTags: [], settings: settings, privacyLockEnabled: false, now: start.addingTimeInterval(45)
        )
        XCTAssertEqual(later.map(\.ruleKey), ["mention:raj"])

        // A clock that jumped back does not silence the rule.
        XCTAssertFalse(engine.isCoolingDown("mention:raj", now: start.addingTimeInterval(-3_600)))
    }

    func testSoundAlertsFireOnlyForChosenCategoriesWithTheirOwnCooldown() {
        var engine = YapAmbientAlertEngine()
        let settings = YapAmbientAlertSettings(soundAlertsEnabled: true, soundCategories: [.doorbell, .dogBarking])
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        let first = engine.alerts(
            text: "", soundTags: [.doorbell, .laughter, .dogBark], settings: settings, privacyLockEnabled: false, now: start
        )
        XCTAssertEqual(first.map(\.ruleKey), ["sound:doorbell", "sound:dogBarking"])
        XCTAssertEqual(first.first?.body, "Sound detected: Doorbell")

        let again = engine.alerts(
            text: "", soundTags: [.doorbell], settings: settings, privacyLockEnabled: false, now: start.addingTimeInterval(10)
        )
        XCTAssertTrue(again.isEmpty)

        engine.reset()
        XCTAssertEqual(engine.alerts(
            text: "", soundTags: [.doorbell], settings: settings, privacyLockEnabled: false, now: start.addingTimeInterval(11)
        ).count, 1)

        // Switched off: nothing, whatever is heard.
        var off = YapAmbientAlertEngine()
        XCTAssertTrue(off.alerts(
            text: "Raj", soundTags: [.doorbell], settings: YapAmbientAlertSettings(), privacyLockEnabled: false, now: start
        ).isEmpty)
    }

    func testPrivacyLockKeepsWhatWasSaidOutOfNotifications() {
        var engine = YapAmbientAlertEngine()
        let settings = YapAmbientAlertSettings(
            mentionAlertsEnabled: true, watchWords: "Raj, salary", soundAlertsEnabled: true, soundCategories: [.doorbell]
        )
        let secret = "Raj, your salary review is on Thursday at the Blue Bottle on Fifth."
        let alerts = engine.alerts(
            text: secret, soundTags: [.doorbell], settings: settings, privacyLockEnabled: true,
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(alerts.count, 3)
        for alert in alerts {
            let shown = "\(alert.title) \(alert.body)".lowercased()
            for word in ["raj", "salary", "review", "thursday", "blue", "bottle", "fifth"] {
                XCTAssertFalse(shown.contains(word), "\(word) leaked into a locked notification")
            }
        }
        XCTAssertEqual(alerts[0].body, "Keyword heard in Ambient")
        XCTAssertEqual(alerts[0].title, "Yap Ambient")
        XCTAssertEqual(alerts[2].body, "Sound detected: Doorbell")

        // A long turn is cut on a word, with an ellipsis.
        let long = String(repeating: "word ", count: 60)
        var unlocked = YapAmbientAlertEngine()
        let quote = unlocked.alerts(
            text: "Raj " + long, soundTags: [], settings: settings, privacyLockEnabled: false
        ).first?.body ?? ""
        XCTAssertTrue(quote.hasSuffix("…”"))
        XCTAssertLessThanOrEqual(quote.count, YapAmbientAlertEngine.maxQuoteLength + 3)
    }

    // MARK: - Bundled models

    func testBundledModelCatalogAndStatusRows() throws {
        XCTAssertEqual(YapBundledModel.allCases.map(\.directoryName), [
            "yap-formatter-65m-coreml", "yap-repair-22m-coreml", "yap-sound-tagger-coreml",
        ])

        let resources = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapBuild5Models-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: resources) }
        XCTAssertFalse(YapBundledModel.formatter.isBundled(in: resources))
        XCTAssertFalse(YapBundledModel.formatter.isBundled(in: nil))

        let directory = resources.appendingPathComponent("yap-formatter-65m-coreml", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("YapFormatter.mlmodelc", isDirectory: true), withIntermediateDirectories: true
        )
        // The model without its vocabulary is not usable.
        XCTAssertFalse(YapBundledModel.formatter.isBundled(in: resources))
        try Data("[PAD]".utf8).write(to: directory.appendingPathComponent("vocab.txt"))
        XCTAssertTrue(YapBundledModel.formatter.isBundled(in: resources))

        let active = YapNeuralEngineStatus.bundled(.formatter, isBundled: true, measuredBytes: 63_700_000, isEnabled: true)
        XCTAssertEqual(active.detail, "Bundled · 64 MB · Active")
        XCTAssertEqual(active.state, .active)
        XCTAssertEqual(active.modelName, "YapFormatter-65M")
        let off = YapNeuralEngineStatus.bundled(.repair, isBundled: true, measuredBytes: nil, isEnabled: false)
        XCTAssertEqual(off.detail, "Bundled · 22 MB · Off")
        let missing = YapNeuralEngineStatus.bundled(.soundTagger, isBundled: false, measuredBytes: nil, isEnabled: true)
        XCTAssertEqual(missing.detail, "Unavailable")
        XCTAssertEqual(missing.state, .unavailable)

        XCTAssertEqual(YapLanguageModelAvailability.available.detail(isEnabled: true), "Apple Intelligence · On-device · Active")
        XCTAssertEqual(YapLanguageModelAvailability.available.state(isEnabled: false), .off)
        XCTAssertEqual(YapLanguageModelAvailability.notEnabled.state(isEnabled: true), .unavailable)
    }
}

/// Collects what the stage closures were called with, from whatever thread calls them.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func add(_ item: String) {
        lock.lock()
        storage.append(item)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    var items: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
