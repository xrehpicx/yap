import XCTest
@testable import YapCore

/// The QuickType candidates, the autocorrection gate, lexicon and learned-term protection,
/// case preservation and the privacy gates (spec section 3.6).
final class YapKeyboardCorrectorEngineTests: XCTestCase {
    private func makeEngine(
        checker: MockSpellChecker = MockSpellChecker(),
        lexicon: [YapSupplementaryLexiconEntry] = [],
        learned: [YapLearnedCorrection] = []
    ) -> YapKeyboardCorrectorEngine {
        YapKeyboardCorrectorEngine(spellChecker: checker, lexicon: lexicon, learnedCorrections: learned)
    }

    private func context(
        _ text: String,
        atFieldStart: Bool = true,
        capsLock: Bool = false,
        curly: Bool = false,
        traits: YapTextFieldTraits = YapTextFieldTraits(),
        pendingUndo: LastAutoReplacement? = nil
    ) -> YapCorrectorContext {
        YapCorrectorContext(
            contextBefore: text,
            startsAtFieldStart: atFieldStart,
            isCapsLockActive: capsLock,
            prefersCurlyApostrophe: curly,
            traits: traits,
            pendingUndo: pendingUndo
        )
    }

    private func corrected(
        _ text: String,
        engine: YapKeyboardCorrectorEngine? = nil,
        capsLock: Bool = false,
        traits: YapTextFieldTraits = YapTextFieldTraits()
    ) -> String? {
        (engine ?? makeEngine()).autoCorrection(in: context(text, capsLock: capsLock, traits: traits))?.replacement
    }

    // MARK: - Keyboard-aware edit distance

    func testNeighbouringKeysAreAdjacent() {
        let adjacent: [(Character, Character)] = [
            ("e", "r"), ("q", "w"), ("a", "s"), ("a", "q"), ("a", "z"), ("g", "h"), ("g", "t"),
            ("g", "v"), ("o", "p"), ("n", "m"), ("E", "r")
        ]
        for (first, second) in adjacent {
            XCTAssertTrue(YapKeyboardEditDistance.areAdjacent(first, second), "\(first)\(second)")
            XCTAssertTrue(YapKeyboardEditDistance.areAdjacent(second, first), "\(second)\(first)")
        }
        let distant: [(Character, Character)] = [("a", "p"), ("q", "m"), ("a", "e"), ("g", "r"), ("a", "a"), ("a", "1")]
        for (first, second) in distant {
            XCTAssertFalse(YapKeyboardEditDistance.areAdjacent(first, second), "\(first)\(second)")
        }
    }

    func testEditCostsMatchTheSpecifiedWeights() {
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "thr", candidate: "the"), 0.45, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "teh", candidate: "the"), 0.55, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "helo", candidate: "hello"), 0.75, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "helllo", candidate: "hello"), 0.75, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "tha", candidate: "the"), 1.40, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "dont", candidate: "don't"), 0.20, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "dont", candidate: "don’t"), 0.20, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "the", candidate: "the"), 0)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "Teh", candidate: "THE"), 0.55, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "", candidate: "ab"), 1.50, accuracy: 1e-9)
        XCTAssertEqual(YapKeyboardEditDistance.cost(typed: "ab", candidate: ""), 1.50, accuracy: 1e-9)
    }

    func testOnlyACheapFirstGuessReachesTheAutoApplyScore() {
        let threshold = YapKeyboardEditDistance.autoApplyScore
        XCTAssertGreaterThanOrEqual(YapKeyboardEditDistance.score(cost: 0.45, length: 3, rank: 0), threshold)
        XCTAssertGreaterThanOrEqual(YapKeyboardEditDistance.score(cost: 0.55, length: 3, rank: 0), threshold)
        XCTAssertGreaterThanOrEqual(YapKeyboardEditDistance.score(cost: 0.75, length: 5, rank: 0), threshold)
        // The same slip, as the checker's second guess.
        XCTAssertLessThan(YapKeyboardEditDistance.score(cost: 0.45, length: 3, rank: 1), threshold)
        XCTAssertLessThan(YapKeyboardEditDistance.score(cost: 0, length: 5, rank: 1), threshold)
        // A substitution across the keyboard, and an insert in a three-letter word.
        XCTAssertLessThan(YapKeyboardEditDistance.score(cost: 1.40, length: 5, rank: 0), threshold)
        XCTAssertLessThan(YapKeyboardEditDistance.score(cost: 0.75, length: 3, rank: 0), threshold)
        XCTAssertEqual(YapKeyboardEditDistance.score(cost: 0, length: 5, rank: 3), 0)
        XCTAssertEqual(YapKeyboardEditDistance.score(cost: 0, length: 1, rank: 0), 0)
        XCTAssertEqual(YapKeyboardEditDistance.score(cost: 0, length: 6, rank: 0), 1)
    }

    func testEditLimitsGrowWithLength() {
        var previous = 0.0
        for length in 1...14 {
            let limit = YapKeyboardEditDistance.editLimit(forLength: length)
            XCTAssertGreaterThanOrEqual(limit, previous, "length \(length)")
            previous = limit
        }
        XCTAssertEqual(YapKeyboardEditDistance.editLimit(forLength: 1), 0)
    }

    // MARK: - Confidence gate

    func testAHighConfidenceSlipIsCorrected() {
        let engine = makeEngine()
        let decision = engine.autoCorrection(in: context("see teh"))
        XCTAssertEqual(decision?.original, "teh")
        XCTAssertEqual(decision?.replacement, "the")
        XCTAssertEqual(decision?.source, .spellChecker)
        XCTAssertEqual(decision?.replacementKind, .correction)
        XCTAssertGreaterThanOrEqual(decision?.score ?? 0, 0.90)
        XCTAssertGreaterThanOrEqual(decision?.margin ?? 0, 0.20)

        XCTAssertEqual(corrected("go thr"), "the")
        XCTAssertEqual(corrected("hello wprld"), "world")
        XCTAssertEqual(corrected("i recieved"), "received")
        XCTAssertEqual(corrected("my freind"), "friend")
    }

    func testAValidWordIsNeverCorrected() {
        for word in ["the", "hello", "world", "cat", "going"] {
            XCTAssertNil(corrected("say \(word)"), word)
        }
    }

    func testTwoCloseGuessesAreNotAppliedAutomatically() {
        // "bst" is one key from both "bat" and "bet".
        XCTAssertNil(corrected("the bst"))
        // "helo" could be "hello" or "help".
        XCTAssertNil(corrected("say helo"))
        let bar = makeEngine().barState(in: context("the bst"))
        XCTAssertEqual(bar.primary?.text, "bat")
        XCTAssertEqual(bar.primary?.willAutoApply, false)
        XCTAssertEqual(bar.secondary?.text, "bet")
    }

    func testADistantGuessIsShownButNotApplied() {
        XCTAssertNil(corrected("some zzxq"))
        let bar = makeEngine().barState(in: context("some zzxq"))
        XCTAssertEqual(bar.primary?.text, "jazz")
        XCTAssertEqual(bar.primary?.willAutoApply, false)
    }

    func testAGuessOutsideTheCheckersTopThreeIsIgnored() {
        let checker = MockSpellChecker(guesses: ["teh": ["tee", "tea", "ten", "the"]])
        XCTAssertNil(corrected("see teh", engine: makeEngine(checker: checker)))
    }

    func testAWordWithNoGuessesIsLeftAlone() {
        XCTAssertNil(corrected("call xyzzy"))
    }

    func testTwoLetterTokensAreNotSpellCorrected() {
        let checker = MockSpellChecker(guesses: ["te": ["the"], "hw": ["he"]])
        let engine = makeEngine(checker: checker)
        XCTAssertNil(corrected("see te", engine: engine))
        XCTAssertNil(corrected("so hw", engine: engine))
    }

    func testMultiWordAndNonLetterGuessesAreSkipped() {
        let checker = MockSpellChecker(guesses: ["alot": ["a lot", "al0t", "allot"]])
        // "allot" is only the third guess, so it does not reach the threshold.
        XCTAssertNil(corrected("thanks alot", engine: makeEngine(checker: checker)))
    }

    // MARK: - Contractions

    func testUnambiguousApostropheDropFormsAreAlwaysCorrected() {
        let forms: [(String, String)] = [
            ("im", "I'm"), ("ive", "I've"), ("dont", "don't"), ("cant", "can't"), ("wont", "won't"),
            ("didnt", "didn't"), ("doesnt", "doesn't"), ("isnt", "isn't"), ("arent", "aren't"),
            ("wasnt", "wasn't"), ("werent", "weren't"), ("hasnt", "hasn't"), ("havent", "haven't"),
            ("couldnt", "couldn't"), ("wouldnt", "wouldn't"), ("shouldnt", "shouldn't"),
            ("youre", "you're"), ("theyre", "they're"), ("thats", "that's"), ("whats", "what's"),
            ("heres", "here's"), ("theres", "there's")
        ]
        let engine = makeEngine()
        for (typed, expected) in forms {
            let decision = engine.autoCorrection(in: context("so \(typed)"))
            XCTAssertEqual(decision?.replacement, expected, typed)
            XCTAssertEqual(decision?.source, .contraction, typed)
        }
    }

    func testContractionsUseTheCurlyApostropheWhereSmartQuotesApply() {
        let engine = makeEngine()
        XCTAssertEqual(engine.autoCorrection(in: context("i dont", curly: true))?.replacement, "don’t")
        XCTAssertEqual(engine.autoCorrection(in: context("so im", curly: true))?.replacement, "I’m")
    }

    func testAStandaloneLowercaseIBecomesThePronoun() {
        let engine = makeEngine()
        let decision = engine.autoCorrection(in: context("so i"))
        XCTAssertEqual(decision?.replacement, "I")
        XCTAssertEqual(decision?.source, .standaloneI)
        XCTAssertEqual(corrected("i"), "I")
        XCTAssertNil(corrected("so I"))
    }

    func testValidAmbiguousFormsAreNeverChangedUnasked() {
        let engine = makeEngine()
        for word in ["its", "were", "well", "ill", "id", "shell", "hell", "wed", "shed"] {
            XCTAssertNil(engine.autoCorrection(in: context("and \(word)")), word)
            XCTAssertNil(engine.autoCorrection(in: context("And \(word.capitalized)", atFieldStart: true)), word)
        }
    }

    func testAmbiguousFormsAreOfferedWithoutTheAutoApplyHighlight() {
        let engine = makeEngine()
        let expected = ["its": "it's", "were": "we're", "hell": "he'll", "well": "we'll", "ill": "I'll"]
        for (typed, offered) in expected {
            let bar = engine.barState(in: context("and \(typed)"))
            XCTAssertEqual(bar.verbatim?.text, typed)
            XCTAssertEqual(bar.primary?.text, offered, typed)
            XCTAssertEqual(bar.primary?.kind, .contraction, typed)
            XCTAssertEqual(bar.primary?.willAutoApply, false, typed)
        }
    }

    func testTheContractionTablesDoNotOverlap() {
        let unambiguous = Set(YapKeyboardCorrectorEngine.contractions.keys)
        let ambiguous = Set(YapKeyboardCorrectorEngine.ambiguousContractions.keys)
        XCTAssertTrue(unambiguous.isDisjoint(with: ambiguous))
        for word in ["its", "were", "well", "ill", "id", "shell", "hell", "wed"] {
            XCTAssertNil(YapKeyboardCorrectorEngine.contractions[word], word)
        }
    }

    // MARK: - Case preservation

    func testCaseOfTheTypedWordIsPreserved() {
        XCTAssertEqual(corrected("teh"), "the")
        XCTAssertEqual(corrected("Teh"), "The")
        XCTAssertEqual(corrected("Done. Teh"), "The")
        XCTAssertEqual(corrected("TEH", capsLock: true), "THE")
        XCTAssertEqual(corrected("HELLO TEH"), "THE", "the user is typing in capitals")
        XCTAssertEqual(corrected("Dont"), "Don't")
        XCTAssertEqual(corrected("DONT", capsLock: true), "DON'T")
        XCTAssertEqual(corrected("Im"), "I'm")
    }

    func testAllCapitalsModeCorrectsInCapitals() {
        let traits = YapTextFieldTraits(autocapitalizationKind: .allCharacters)
        XCTAssertEqual(corrected("SEE TEH", traits: traits), "THE")
    }

    func testAcronymsMixedCaseAndLikelyProperNounsAreLeftAlone() {
        XCTAssertNil(corrected("the TEH"), "capitals outside Caps Lock are an acronym")
        XCTAssertNil(corrected("the tEh"), "mixed case is deliberate")
        XCTAssertNil(corrected("my iPhone"))
        XCTAssertNil(corrected("i met Wprld"), "a capital mid-sentence is probably a name")
        XCTAssertNil(corrected("IM"))
        XCTAssertEqual(corrected("Wprld"), "World", "a capital at a sentence start is just a capital")
    }

    func testAGuessThatDiffersOnlyInCaseIsApplied() {
        let checker = MockSpellChecker(guesses: ["monday": ["Monday"]])
        XCTAssertEqual(corrected("see you monday", engine: makeEngine(checker: checker)), "Monday")
    }

    // MARK: - Supplementary lexicon

    private let contacts = [
        YapSupplementaryLexiconEntry(userInput: "Priya Sharma", documentText: "Priya Sharma"),
        YapSupplementaryLexiconEntry(userInput: "Mark", documentText: "Mark"),
        YapSupplementaryLexiconEntry(userInput: "omw", documentText: "On my way!"),
        YapSupplementaryLexiconEntry(userInput: "  ", documentText: "ignored"),
        YapSupplementaryLexiconEntry(userInput: "two words", documentText: "not a shortcut")
    ]

    func testContactNamesAreProtectedFromCorrection() {
        let checker = MockSpellChecker(guesses: ["priya": ["prior"], "sharma": ["sharpa"]])
        let engine = makeEngine(checker: checker, lexicon: contacts)
        XCTAssertNil(corrected("call Priya", engine: engine))
        XCTAssertNil(corrected("call Sharma", engine: engine))
        XCTAssertTrue(engine.isKnownWord("Priya"))
        XCTAssertTrue(engine.isKnownWord("sharma"))
        XCTAssertFalse(engine.isKnownWord("qwrtp"))
    }

    func testANameTypedInLowercaseGetsItsCapitalsBack() {
        let engine = makeEngine(lexicon: contacts)
        let decision = engine.autoCorrection(in: context("call priya"))
        XCTAssertEqual(decision?.replacement, "Priya")
        XCTAssertEqual(decision?.source, .lexiconCasing)
        XCTAssertEqual(decision?.replacementKind, .correction)
    }

    func testANameThatIsAlsoAWordIsNotForcedToACapital() {
        XCTAssertNil(corrected("hit the mark", engine: makeEngine(lexicon: contacts)))
    }

    func testTextReplacementsExpand() {
        let engine = makeEngine(lexicon: contacts)
        let decision = engine.autoCorrection(in: context("ok omw"))
        XCTAssertEqual(decision?.original, "omw")
        XCTAssertEqual(decision?.replacement, "On my way!")
        XCTAssertEqual(decision?.source, .textReplacement)
        XCTAssertEqual(decision?.replacementKind, .textReplacement)

        let bar = engine.barState(in: context("ok omw"))
        XCTAssertEqual(bar.primary?.text, "On my way!")
        XCTAssertEqual(bar.primary?.kind, .textReplacement)
        XCTAssertEqual(bar.primary?.willAutoApply, true)
    }

    func testMalformedLexiconEntriesAreIgnored() {
        let engine = makeEngine(lexicon: contacts)
        XCTAssertNil(corrected("two", engine: engine))
        XCTAssertNil(corrected("for words", engine: engine))
    }

    func testReplacingTheLexiconDropsTheOldEntries() {
        var engine = makeEngine(lexicon: contacts)
        engine.updateSupplementaryLexicon([])
        XCTAssertNil(corrected("ok omw", engine: engine))
        XCTAssertFalse(engine.isKnownWord("Priya"))
    }

    // MARK: - Learned corrections

    private let learned = [
        YapLearnedCorrection(heard: "clawd", intended: "Claude", confidence: 0.9),
        YapLearnedCorrection(heard: "git hub", intended: "GitHub", confidence: 0.9, kind: .spelling),
        YapLearnedCorrection(heard: "cloud", intended: "Anthropic", confidence: 0.9, kind: .termFromWord),
        YapLearnedCorrection(heard: "zorp", intended: "Zorpex", confidence: 0.9, deleted: true),
        YapLearnedCorrection(heard: "flim", intended: "Flimsy", confidence: 0.1)
    ]

    func testLearnedTermsAreProtectedAndKeepTheirBrandCapitals() {
        let checker = MockSpellChecker(guesses: ["claude", "github"].reduce(into: [:]) { $0[$1] = ["cloud"] })
        let engine = makeEngine(checker: checker, learned: learned)
        XCTAssertNil(corrected("ask Claude", engine: engine))
        XCTAssertNil(corrected("on GitHub", engine: engine))
        XCTAssertEqual(corrected("ask claude", engine: engine), "Claude")
        XCTAssertEqual(corrected("on github", engine: engine), "GitHub")
        XCTAssertTrue(engine.isKnownWord("github"))
    }

    func testAHeardFormIsOfferedButNeverForced() {
        // The checker would turn "clawd" into "claw". The learned term comes first.
        let checker = MockSpellChecker(guesses: ["clawd": ["claw"]])
        XCTAssertEqual(corrected("ask clawd", engine: makeEngine(checker: checker)), "claw")
        let engine = makeEngine(checker: checker, learned: learned)
        XCTAssertNil(corrected("ask clawd", engine: engine))
        let bar = engine.barState(in: context("ask clawd"))
        XCTAssertEqual(bar.primary?.text, "Claude")
        XCTAssertEqual(bar.primary?.kind, .learnedTerm)
        XCTAssertEqual(bar.primary?.willAutoApply, false)
    }

    func testContextualDeletedAndWeakLearnedCorrectionsAreNotOffered() {
        let checker = MockSpellChecker()
        checker.validWords.insert("cloud")
        let engine = makeEngine(checker: checker, learned: learned)
        // "cloud" is an everyday word: its learned pair only applies in context.
        XCTAssertNil(corrected("the cloud", engine: engine))
        XCTAssertFalse(engine.barState(in: context("the cloud")).slots.contains { $0?.text == "Anthropic" })
        // A deleted pair protects nothing and offers nothing.
        XCTAssertFalse(engine.isKnownWord("zorpex"))
        XCTAssertFalse(engine.barState(in: context("a zorp")).slots.contains { $0?.text == "Zorpex" })
        // A pair the Mac is not sure about yet is not offered either.
        XCTAssertFalse(engine.barState(in: context("a flim")).slots.contains { $0?.text == "Flimsy" })
    }

    func testLearnedCorrectionsAreOnlyRead() {
        var engine = makeEngine(learned: learned)
        let before = learned
        _ = engine.autoCorrection(in: context("ask claude"))
        _ = engine.barState(in: context("ask clawd"))
        engine.suppress("claude")
        engine.noteAccepted("Claude")
        XCTAssertEqual(learned, before)
        engine.updateLearnedCorrections([])
        engine.resetSession()
        XCTAssertFalse(engine.isKnownWord("claude"))
    }

    // MARK: - Session suppression

    func testASuppressedWordIsNotCorrectedAgainThisSession() {
        var engine = makeEngine()
        XCTAssertEqual(corrected("see teh", engine: engine), "the")
        engine.suppress("teh")
        XCTAssertTrue(engine.isSuppressed("TEH"))
        XCTAssertNil(corrected("see teh", engine: engine))
        XCTAssertNil(corrected("Teh", engine: engine))
        XCTAssertTrue(engine.isKnownWord("teh"))
        XCTAssertEqual(corrected("go thr", engine: engine), "the", "other words are still corrected")

        engine.resetSession()
        XCTAssertFalse(engine.isSuppressed("teh"))
        XCTAssertEqual(corrected("see teh", engine: engine), "the")
    }

    func testSuppressionCoversContractionsAndReplacements() {
        var engine = makeEngine(lexicon: contacts)
        engine.suppress("dont")
        engine.suppress("omw")
        XCTAssertNil(corrected("i dont", engine: engine))
        XCTAssertNil(corrected("ok omw", engine: engine))
    }

    // MARK: - Privacy and field gates

    func testNothingIsCorrectedWhenTheFieldTurnsAutocorrectionOff() {
        let traits = YapTextFieldTraits(autocorrectionEnabled: false)
        XCTAssertNil(corrected("see teh", traits: traits))
        XCTAssertNil(corrected("i dont", traits: traits))
        // The bar still offers the fix.
        let bar = makeEngine().barState(in: context("see teh", traits: traits))
        XCTAssertEqual(bar.primary?.text, "the")
        XCTAssertEqual(bar.primary?.willAutoApply, false)
    }

    func testSpellCheckingOffStopsCheckerDrivenCorrectionOnly() {
        let traits = YapTextFieldTraits(spellCheckingEnabled: false)
        XCTAssertNil(corrected("see teh", traits: traits))
        XCTAssertEqual(corrected("i dont", traits: traits), "don't")
        XCTAssertEqual(corrected("so i", traits: traits), "I")
    }

    func testRestrictedAndAddressFieldsAreNeverCorrected() {
        let fields: [YapTextFieldTraits] = [
            YapTextFieldTraits(isSecureTextEntry: true),
            YapTextFieldTraits(isCodeOrIdentifierField: true),
            YapTextFieldTraits(keyboardKind: .url),
            YapTextFieldTraits(keyboardKind: .emailAddress),
            YapTextFieldTraits(keyboardKind: .numberPad),
            YapTextFieldTraits(keyboardKind: .decimalPad),
            YapTextFieldTraits(keyboardKind: .phonePad),
            YapTextFieldTraits(keyboardKind: .namePhonePad)
        ]
        let engine = makeEngine(lexicon: contacts)
        for traits in fields {
            XCTAssertNil(corrected("see teh", engine: engine, traits: traits), "\(traits.keyboardKind)")
            XCTAssertNil(corrected("i dont", engine: engine, traits: traits), "\(traits.keyboardKind)")
            XCTAssertNil(corrected("ok omw", engine: engine, traits: traits), "\(traits.keyboardKind)")
            let bar = engine.barState(in: context("see teh", traits: traits))
            XCTAssertTrue(bar.isSuppressed, "\(traits.keyboardKind)")
            XCTAssertTrue(bar.isEmpty, "\(traits.keyboardKind)")
            XCTAssertTrue(engine.nextWordCandidates(in: context("I am ", traits: traits)).isEmpty)
        }
    }

    func testHandlesHashtagsPathsAndIdentifiersAreLeftAlone() {
        for text in ["hi @teh", "#teh", "open /teh", "see http://teh", "www.teh", "my_teh", "run `teh", "a=teh", "3teh"] {
            XCTAssertNil(corrected(text), text)
        }
        XCTAssertEqual(corrected("mail raj@yap.app or teh"), "the", "an address earlier in the line protects only itself")
    }

    func testTokensThatAreNotLettersAndApostrophesAreNotCorrected() {
        XCTAssertNil(corrected("teh2"))
        XCTAssertNil(corrected("teh "))
        XCTAssertNil(corrected(""))
        XCTAssertNil(corrected("teh'"))
    }

    func testTwitterFieldsAskForMoreConfidence() {
        let traits = YapTextFieldTraits(keyboardKind: .twitter)
        // A transposition in a three-letter word clears 0.90 but not 0.95.
        XCTAssertEqual(corrected("see teh"), "the")
        XCTAssertNil(corrected("see teh", traits: traits))
        XCTAssertEqual(corrected("go thr", traits: traits), "the")
        XCTAssertNil(corrected("hi @thr", traits: traits))
        XCTAssertNil(corrected("#thr", traits: traits))
    }

    // MARK: - QuickType bar

    func testTheBarShowsVerbatimTheCorrectionAndTheSecondCandidate() {
        let bar = makeEngine().barState(in: context("see teh"))
        XCTAssertEqual(bar.slots.count, 3)
        XCTAssertFalse(bar.isSuppressed)
        XCTAssertEqual(bar.verbatim?.text, "teh")
        XCTAssertEqual(bar.verbatim?.displayText, "“teh”")
        XCTAssertEqual(bar.verbatim?.kind, .verbatim)
        XCTAssertEqual(bar.verbatim?.willAutoApply, false)
        XCTAssertEqual(bar.primary?.text, "the")
        XCTAssertEqual(bar.primary?.kind, .correction)
        XCTAssertEqual(bar.primary?.willAutoApply, true)
        XCTAssertEqual(bar.secondary?.text, "ten")
        XCTAssertEqual(bar.secondary?.willAutoApply, false)
    }

    func testCompletionsFillTheBarForAPrefixWithoutHighlight() {
        let bar = makeEngine().barState(in: context("say hel"))
        XCTAssertEqual(bar.verbatim?.text, "hel")
        XCTAssertEqual(bar.primary?.text, "hello")
        XCTAssertEqual(bar.primary?.kind, .completion)
        XCTAssertEqual(bar.primary?.willAutoApply, false)
        XCTAssertEqual(bar.secondary?.text, "help")
    }

    func testCandidatesFollowTheCaseOfWhatWasTyped() {
        let engine = makeEngine()
        XCTAssertEqual(engine.barState(in: context("Hel")).primary?.text, "Hello")
        XCTAssertEqual(engine.barState(in: context("Teh")).primary?.text, "The")
        XCTAssertEqual(engine.barState(in: context("SAY HEL", capsLock: true)).primary?.text, "HELLO")
    }

    func testRecentlyAcceptedCompletionsRankFirst() {
        var engine = makeEngine()
        engine.noteAccepted("help")
        let bar = engine.barState(in: context("say hel"))
        XCTAssertEqual(bar.primary?.text, "help")
        XCTAssertEqual(bar.secondary?.text, "hello")
        engine.resetSession()
        XCTAssertEqual(engine.barState(in: context("say hel")).primary?.text, "hello")
    }

    func testNextWordPredictionsComeFromTheStaticTableAfterASpace() {
        let engine = makeEngine()
        let bar = engine.barState(in: context("I am "))
        XCTAssertEqual(bar.primary?.text, "I")
        XCTAssertEqual(bar.primary?.kind, .nextWord)
        XCTAssertEqual(bar.secondary?.text, "not")
        XCTAssertEqual(bar.verbatim?.text, "so")
        XCTAssertEqual(bar.primary?.willAutoApply, false)

        XCTAssertEqual(engine.nextWordCandidates(in: context("thank ")).map(\.text), ["you", "god", "goodness"])
        XCTAssertEqual(engine.nextWordCandidates(in: context("so i don't ")).map(\.text), ["know", "have", "think"])
        XCTAssertEqual(engine.nextWordCandidates(in: context("so i don’t ")).map(\.text), ["know", "have", "think"])
        XCTAssertEqual(engine.nextWordCandidates(in: context("the xylophone ")).map(\.text), YapNextWordTable.fallback)
    }

    func testSentenceStartsOfferSentenceStarters() {
        let engine = makeEngine()
        XCTAssertEqual(engine.nextWordCandidates(in: context("")).map(\.text), ["I", "The", "I'm"])
        XCTAssertEqual(engine.nextWordCandidates(in: context("Done. ")).map(\.text), ["I", "The", "I'm"])
        XCTAssertEqual(engine.nextWordCandidates(in: context("Done. ", curly: true)).last?.text, "I’m")
    }

    func testNoNextWordPredictionsInTheMiddleOfAWordOrARestrictedField() {
        let engine = makeEngine()
        XCTAssertTrue(engine.nextWordCandidates(in: context("I am")).isEmpty)
        XCTAssertTrue(engine.nextWordCandidates(in: context("I am.")).isEmpty)
        let secure = YapTextFieldTraits(isSecureTextEntry: true)
        XCTAssertTrue(engine.nextWordCandidates(in: context("I am ", traits: secure)).isEmpty)
        XCTAssertEqual(engine.barState(in: context("", traits: secure)), .suppressed)
    }

    func testCapsLockPredictionsAreCapitals() {
        let words = makeEngine().nextWordCandidates(in: context("THANK ", capsLock: true)).map(\.text)
        XCTAssertEqual(words, ["YOU", "GOD", "GOODNESS"])
    }

    func testTheNextWordTableIsCompactAndWellFormed() {
        XCTAssertEqual(YapNextWordTable.predictions(after: "The"), ["same", "first", "best"])
        XCTAssertEqual(YapNextWordTable.predictions(after: "I"), ["am", "have", "think"])
        XCTAssertEqual(YapNextWordTable.predictions(after: "when"), ["you", "I", "the"])
        XCTAssertTrue(YapNextWordTable.predictions(after: "xylophone").isEmpty)
        for word in ["i", "you", "the", "to", "and", "don't", "can't", "thanks", "good"] {
            let predictions = YapNextWordTable.predictions(after: word)
            XCTAssertEqual(predictions.count, 3, word)
            XCTAssertEqual(Set(predictions).count, 3, word)
            XCTAssertFalse(predictions.contains { $0.isEmpty || $0.contains(" ") || $0 == "i" }, word)
        }
    }

    func testAPendingReplacementIsOfferedBackInTheVerbatimSlot() {
        let undo = LastAutoReplacement(
            original: "teh", replacement: "the", triggerSuffix: " ", kind: .correction,
            documentID: "d", cursorToken: 1, timestamp: 1
        )
        let bar = makeEngine().barState(in: context("see the ", pendingUndo: undo))
        XCTAssertEqual(bar.verbatim?.text, "teh")
        XCTAssertEqual(bar.verbatim?.kind, .undo)
        XCTAssertEqual(bar.primary?.kind, .nextWord)

        var tapped = undo
        tapped.kind = .suggestion
        let afterTap = makeEngine().barState(in: context("see the ", pendingUndo: tapped))
        XCTAssertNotEqual(afterTap.verbatim?.kind, .undo, "a suggestion the user chose is not offered back")
    }

    func testTheBarNeverRepeatsACandidate() {
        let checker = MockSpellChecker(
            guesses: ["hel": ["hello", "help"]],
            completions: ["hel": ["hello", "help", "helmet"]]
        )
        let bar = makeEngine(checker: checker).barState(in: context("say hel"))
        let texts = bar.slots.compactMap { $0?.text }
        XCTAssertEqual(texts.count, Set(texts).count)
        XCTAssertEqual(texts.count, 3)
    }

    // MARK: - Accessory bar priority

    func testQuickTypeHasTheBarWhileYapIsIdleAndThereIsSomethingToShow() {
        let bar = makeEngine().barState(in: context("see teh"))
        let content = YapAccessoryBarContent.resolve(activity: .idle, quickType: bar, policy: YapTextFieldTraits().policy)
        XCTAssertEqual(content, .quickType(bar))
        XCTAssertTrue(content.showsCompactYapToggle)
    }

    func testCapturePendingAndResultTakeTheBarInThatOrder() {
        let bar = makeEngine().barState(in: context("see teh"))
        let open = YapTextFieldTraits().policy
        let secure = YapTextFieldTraits(isSecureTextEntry: true).policy
        let cases: [(YapAccessoryBarContent.Activity, YapAccessoryBarContent.Reason)] = [
            (.capturing, .capturing), (.pending, .pending), (.result, .result)
        ]
        for (activity, reason) in cases {
            for policy in [open, secure] {
                let content = YapAccessoryBarContent.resolve(activity: activity, quickType: bar, policy: policy)
                XCTAssertEqual(content, .yapControls(reason), "\(activity)")
                XCTAssertFalse(content.showsCompactYapToggle)
            }
        }
    }

    func testRestrictedAndPredictionlessFieldsShowYapControls() {
        let engine = makeEngine()
        let secure = YapTextFieldTraits(isSecureTextEntry: true)
        XCTAssertEqual(
            YapAccessoryBarContent.resolve(
                activity: .idle, quickType: engine.barState(in: context("abc", traits: secure)), policy: secure.policy
            ),
            .yapControls(.privacyRestricted)
        )
        let url = YapTextFieldTraits(keyboardKind: .url)
        XCTAssertEqual(
            YapAccessoryBarContent.resolve(
                activity: .idle, quickType: engine.barState(in: context("abc", traits: url)), policy: url.policy
            ),
            .yapControls(.noPredictions)
        )
        XCTAssertEqual(
            YapAccessoryBarContent.resolve(activity: .idle, quickType: .empty, policy: YapTextFieldTraits().policy),
            .yapControls(.noPredictions)
        )
    }

    // MARK: - Tokens

    func testTrailingTokenIsTheRunOfLettersAndApostrophesAtTheCursor() {
        XCTAssertEqual(YapKeyboardCorrectorEngine.trailingToken(in: "hello wor")?.text, "wor")
        XCTAssertEqual(YapKeyboardCorrectorEngine.trailingToken(in: "hello wor")?.prefix, "hello ")
        XCTAssertEqual(YapKeyboardCorrectorEngine.trailingToken(in: "i don't")?.text, "don't")
        XCTAssertEqual(YapKeyboardCorrectorEngine.trailingToken(in: "i don’t")?.text, "don’t")
        XCTAssertEqual(YapKeyboardCorrectorEngine.trailingToken(in: "say ‘hello")?.text, "hello")
        XCTAssertEqual(YapKeyboardCorrectorEngine.trailingToken(in: "naïve café")?.text, "café")
        XCTAssertNil(YapKeyboardCorrectorEngine.trailingToken(in: "hello "))
        XCTAssertNil(YapKeyboardCorrectorEngine.trailingToken(in: ""))
        XCTAssertNil(YapKeyboardCorrectorEngine.trailingToken(in: "abc1"))
        XCTAssertNil(YapKeyboardCorrectorEngine.trailingToken(in: "wow 👍"))
        XCTAssertNil(YapKeyboardCorrectorEngine.trailingToken(in: "'"))
    }

    // MARK: - Selection suggestions

    func testSelectingAMisspelledWordOffersReplacementSuggestionsWithoutAutoApply() {
        let engine = makeEngine()
        let bar = engine.barState(in: YapCorrectorContext(contextBefore: "see ", selectedText: "teh"))
        XCTAssertTrue(bar.isSelectionSuggestions)
        XCTAssertEqual(bar.primary?.text, "the")
        XCTAssertEqual(bar.primary?.displayText, "the")
        XCTAssertEqual(bar.primary?.kind, .selectionReplacement)
        XCTAssertEqual(bar.primary?.willAutoApply, false)
    }

    func testSelectingAWordPreservesOuterWhitespaceAndPunctuationInReplacementText() {
        let engine = makeEngine()
        let bar = engine.barState(in: YapCorrectorContext(contextBefore: "say ", selectedText: " \"teh\", "))
        XCTAssertTrue(bar.isSelectionSuggestions)
        XCTAssertEqual(bar.primary?.displayText, "the")
        XCTAssertEqual(bar.primary?.text, " \"the\", ")
        XCTAssertEqual(bar.primary?.kind, .selectionReplacement)
    }

    func testSelectingAValidWordOffersCaseVariantsAndCompletions() {
        let checker = MockSpellChecker(completions: ["hello": ["hello", "hellos", "helloworld"]])
        let engine = makeEngine(checker: checker)
        let bar = engine.barState(in: YapCorrectorContext(contextBefore: "", selectedText: "hello"))
        XCTAssertTrue(bar.isSelectionSuggestions)
        let candidates = bar.slots.compactMap { $0 }
        let texts = candidates.map(\.text)
        XCTAssertFalse(texts.contains("hello"), "should not suggest replacing a word with itself")
        XCTAssertTrue(texts.contains("Hello") || texts.contains("hellos"), "offers alternate casing or completions: \(texts)")
        XCTAssertTrue(candidates.allSatisfy { $0.kind == .selectionReplacement && !$0.willAutoApply })
    }

    func testSelectingMultipleWordsOrRestrictedFieldReturnsNoWordSuggestions() {
        let engine = makeEngine()
        let phrase = engine.barState(in: YapCorrectorContext(contextBefore: "", selectedText: "hello world"))
        XCTAssertEqual(phrase, .empty)

        let secure = engine.barState(in: YapCorrectorContext(
            contextBefore: "",
            traits: YapTextFieldTraits(isSecureTextEntry: true),
            selectedText: "teh"
        ))
        XCTAssertEqual(secure, .suppressed)
    }

    // MARK: - Memory boundary

    /// The extension must stay far below its memory ceiling, so nothing in this folder may
    /// pull in UIKit, the system text checker, an embedding, or Yap's large lexicon.
    func testTheTextCorrectorSourcesImportFoundationOnly() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/Keyboard/TextCorrector", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 7)
        let forbidden = ["UIKit", "UITextChecker", "NLEmbedding", "NaturalLanguage", "YapLexicon", "CoreML", "SwiftUI"]
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for token in forbidden {
                XCTAssertFalse(source.contains(token), "\(file.lastPathComponent) mentions \(token)")
            }
            let imports = source.split(separator: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports.map(String.init), ["import Foundation"], file.lastPathComponent)
        }
    }
}
