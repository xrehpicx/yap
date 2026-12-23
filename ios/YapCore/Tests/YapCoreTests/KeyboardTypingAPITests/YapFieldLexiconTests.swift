import XCTest
@testable import YapCore

/// Words suited to the field, and nothing on the keyboard that says so.
final class YapFieldLexiconTests: XCTestCase {
    private func plan(
        _ kind: YapKeyboardKind = .default, returns: YapReturnKeyType = .default, contentType: String? = nil,
        usesCodeKeys: Bool = false, notes: Bool = false, _ change: (inout YapTextFieldTraits) -> Void = { _ in }
    ) -> YapFieldLexiconPlan {
        var traits = YapTextFieldTraits(
            keyboardKind: kind, isCodeOrIdentifierField: YapTextFieldTraits.isIdentifierContentType(contentType)
        )
        change(&traits)
        return YapFieldLexiconPlan(
            traits: traits, returnKeyType: returns, contentType: contentType, usesCodeKeys: usesCodeKeys, isTakingMeetingNotes: notes
        )
    }

    // MARK: - Routing

    func testAFieldIsKnownByWhatItSaysOfItself() {
        XCTAssertEqual(plan().purpose, .prose)
        XCTAssertEqual(plan(returns: .send).purpose, .prose)
        XCTAssertEqual(plan(.webSearch).purpose, .search)
        for returns in [YapReturnKeyType.search, .google, .yahoo] { XCTAssertEqual(plan(returns: returns).purpose, .search) }
        XCTAssertEqual(plan(returns: .go).purpose, .prose, "Go is on forms as well")
        XCTAssertEqual(plan(.emailAddress).purpose, .email)
        XCTAssertEqual(plan(contentType: "email").purpose, .email)
        XCTAssertEqual(plan(.url, returns: .go).purpose, .webAddress)
        XCTAssertEqual(plan(contentType: "username").purpose, .verbatim)
        XCTAssertEqual(plan(contentType: "one-time-code").purpose, .verbatim)
        XCTAssertEqual(plan { $0.isSecureTextEntry = true }.purpose, .verbatim)
        XCTAssertEqual(plan(usesCodeKeys: true).purpose, .verbatim)
        XCTAssertEqual(plan(.asciiCapable) { $0.autocorrectionEnabled = false; $0.spellCheckingEnabled = false }.purpose, .verbatim)
        XCTAssertEqual(plan(.asciiCapable).purpose, .prose, "plain ASCII alone is no code")
        XCTAssertEqual(plan { $0.autocorrectionEnabled = false }.purpose, .prose, "nor is a field without autocorrection")
        XCTAssertEqual(plan(notes: true).purpose, .meetingNotes)
        XCTAssertEqual(plan(returns: .search, notes: true).purpose, .search, "a search in a meeting is a search")
    }

    func testWhatEachFieldChanges() {
        let usual = YapTextFieldTraits()
        XCTAssertEqual(plan().applied(to: usual), usual)
        XCTAssertEqual(plan(notes: true).applied(to: usual), usual)

        let search = plan(.webSearch).applied(to: usual)
        XCTAssertEqual(search.resolvedAutocapitalization, .none)
        XCTAssertTrue(search.autocorrectionEnabled)
        var titles = usual
        titles.autocapitalizationKind = .words
        XCTAssertEqual(plan(.webSearch).applied(to: titles).resolvedAutocapitalization, .words, "it asked for that")

        for exact in [plan(usesCodeKeys: true), plan(.url)] {
            let traits = exact.applied(to: usual)
            XCTAssertFalse(traits.autocorrectionEnabled)
            XCTAssertFalse(traits.smartQuotesEnabled || traits.smartDashesEnabled)
            XCTAssertFalse(exact.allowsDictationRewrite)
        }
        XCTAssertTrue(plan().allowsDictationRewrite && plan(.webSearch).allowsDictationRewrite)
        XCTAssertTrue(plan(.emailAddress).completesAddresses)
        XCTAssertFalse(plan().completesAddresses)
        XCTAssertTrue(plan(notes: true).usesMeetingTerms)

        // It never switches on what the field or the user switched off.
        for purpose in YapFieldPurpose.allCases {
            let off = YapTextFieldTraits(
                autocapitalizationKind: YapAutocapitalizationKind.none, autocorrectionEnabled: false, spellCheckingEnabled: false,
                smartQuotesEnabled: false, smartDashesEnabled: false
            )
            XCTAssertEqual(YapFieldLexiconPlan(purpose: purpose).applied(to: off), off, "\(purpose)")
        }
    }

    func testASearchIsNotTypedInSentences() {
        for (search, expected) in [(false, "Hi"), (true, "hi")] {
            let bridge = YapInMemoryTextBridge()
            let returns = search ? YapReturnKeyType.search : .default
            let traits = plan(returns: returns).applied(to: YapTextFieldTraits())
            let coordinator = YapTypingSessionCoordinator(bridge: bridge, spellChecker: MockSpellChecker(), traits: traits)
            coordinator.handleCharacter("h", now: 1)
            coordinator.handleCharacter("i", now: 1.1)
            XCTAssertEqual(bridge.text, expected)
        }
    }

    // MARK: - Addresses

    private let lexicon = [
        YapSupplementaryLexiconEntry(userInput: "Priya", documentText: "Priya"),
        YapSupplementaryLexiconEntry(userInput: "Prakash Rao", documentText: "Prakash Rao"),
        YapSupplementaryLexiconEntry(userInput: "@@", documentText: "me@work.example"),
        YapSupplementaryLexiconEntry(userInput: "omw", documentText: "On my way!")
    ]

    func testNamesAndAddressesComeFirstWhereAnAddressGoes() {
        let book = YapAddressLexicon(lexicon: lexicon, savedEmail: "raj@home.example", learnedTerms: ["Prisma", "lowercase"])
        func offered(_ text: String) -> [String] { book.completions(forTextBeforeCursor: text).map(\.text) }
        XCTAssertEqual(offered("pr"), ["Priya", "Prakash Rao", "Prisma"])
        XCTAssertEqual(offered("ra"), ["raj@home.example", "Prakash Rao"], "by any of the names")
        XCTAssertEqual(offered("ana@example.org, pri"), ["Priya", "Prisma"], "the one being typed")
        XCTAssertEqual(offered("@@"), [], "two are no address")
        XCTAssertEqual(offered(""), ["raj@home.example"])
        XCTAssertEqual(offered("om"), [], "a text replacement is no name")
        XCTAssertEqual(offered("ana@"), ["ana@home.example", "ana@work.example", "ana@gmail.com"])
        XCTAssertEqual(offered("ana@g"), ["ana@gmail.com"])
        XCTAssertEqual(offered("ana@gmail.com"), [], "it is all there")
        XCTAssertFalse("\(book)".contains("raj"))
    }

    func testANameOrADomainTakesThePlaceOfWhatWasTyped() throws {
        let bridge = YapInMemoryTextBridge(text: "ana@g")
        let coordinator = YapTypingSessionCoordinator(
            bridge: bridge, spellChecker: MockSpellChecker(), traits: YapTextFieldTraits(keyboardKind: .emailAddress)
        )
        let completion = try XCTUnwrap(YapAddressLexicon().completions(forTextBeforeCursor: "ana@g").first)
        XCTAssertEqual(coordinator.handleFieldCompletion(completion, now: 1).events, [.suggestionAccepted])
        XCTAssertEqual(bridge.text, "ana@gmail.com", "and no space after it")
        // One worked out for other text changes nothing.
        XCTAssertEqual(coordinator.handleFieldCompletion(completion, now: 2).events, [.ignored])
        XCTAssertEqual(bridge.text, "ana@gmail.com")
    }

    // MARK: - The meeting

    func testPeopleAndTermsOfTheMeetingComeFirstInItsNotes() {
        let meeting = YapMeetingSession(title: "Weekly Helios review", participants: ["You", "Anoushka Rao", "Speaker 2"])
        func turn(_ speaker: String, _ text: String, in session: UUID?) -> YapTranscriptTurn {
            YapTranscriptTurn(speaker: speaker, text: text, sessionId: session)
        }
        let terms = YapMeetingVocabulary.terms(of: meeting, turns: [
            turn("Dmitri", "We move the Kubernetes work to OpenShift.", in: meeting.id),
            turn("You", "Then OpenShift it is.", in: meeting.id),
            turn("Zelda", "This is from another day about Zanzibar.", in: UUID())
        ])
        XCTAssertEqual(Array(terms.prefix(4)), ["Anoushka", "Rao", "Dmitri", "Helios"])
        XCTAssertTrue(terms.contains("OpenShift") && terms.contains("Kubernetes"))
        for other in ["Zelda", "Zanzibar", "You", "Speaker", "Weekly", "2"] { XCTAssertFalse(terms.contains(other), other) }
    }

    func testTheTermsOfTheFieldLeadTheBarKeepTheirCapitalsAndAreLeftAlone() {
        var corrector = YapKeyboardCorrectorEngine(spellChecker: MockSpellChecker())
        func bar(_ text: String) -> [String] {
            let traits = YapTextFieldTraits()
            let context = YapCorrectorContext(
                contextBefore: text, startsAtFieldStart: true, isCapsLockActive: false, prefersCurlyApostrophe: false,
                traits: traits, policy: traits.policy, pendingUndo: nil
            )
            return corrector.barState(in: context).slots.dropFirst().compactMap { $0?.text }
        }
        XCTAssertFalse(bar("ask anou").contains("Anoushka"))
        corrector.updateFieldTerms(["Anoushka", "OpenShift"])
        XCTAssertEqual(bar("ask anou").first, "Anoushka")
        XCTAssertTrue(corrector.isKnownWord("openshift"))
        XCTAssertTrue(corrector.vocabularyTerms.contains("OpenShift"), "and can be swiped")
        corrector.updateFieldTerms([])
        XCTAssertFalse(bar("ask anou").contains("Anoushka"))
    }

    func testNothingIsReadOfAMeetingUnderPrivacyLockOrWithNoneGoingOn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-lexicon-\(UUID().uuidString)")
        let suite = "yap.tests.lexicon.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let store = YapSharedStore(
            customContainerURL: folder, customDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)), enableDarwinNotifications: false
        )
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false)))
        store.saveMeetings([YapMeetingSession(title: "Sync", participants: ["Anoushka"])])
        XCTAssertEqual(YapMeetingVocabulary.load(from: store), [], "none is being recorded")
        store.setMeetingActive(true)
        XCTAssertEqual(YapMeetingVocabulary.load(from: store), ["Anoushka"])
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertEqual(YapMeetingVocabulary.load(from: store), [])
    }

    // MARK: - Where names may be held

    /// The names of the user's contacts and what Yap has learned are in memory nowhere they may
    /// not be used, and an answer that comes late does not put them there.
    func testNamesAreLetGoOfInARestrictedFieldAndUnderPrivacyLock() {
        let names = [YapSupplementaryLexiconEntry(userInput: "Priya", documentText: "Priya")]
        let learned = [YapLearnedCorrection(heard: "clawd", intended: "Claude", count: 3)]
        let restricted = [
            YapTextFieldTraits(isSecureTextEntry: true), YapTextFieldTraits(isCodeOrIdentifierField: true),
            YapTextFieldTraits(keyboardKind: .numberPad)
        ]
        func typing() -> YapTypingSessionCoordinator {
            let coordinator = YapTypingSessionCoordinator(
                bridge: YapInMemoryTextBridge(text: "", documentIdentifier: "field"), spellChecker: MockSpellChecker(),
                lexicon: names, learnedCorrections: learned, now: 1
            )
            XCTAssertEqual(Set(coordinator.corrector.vocabularyTerms), ["Priya", "Claude"])
            return coordinator
        }
        for traits in restricted {
            for changesDocument in [true, false] {
                let coordinator = typing()
                if changesDocument {
                    coordinator.handleDocumentChanged(traits: traits, now: 2)
                } else {
                    coordinator.handleTraitsChanged(traits, now: 2)
                }
                XCTAssertEqual(coordinator.corrector.vocabularyTerms, [])
                XCTAssertFalse(coordinator.corrector.holdsLexicons)
                coordinator.updateSupplementaryLexicon(names)
                coordinator.updateLearnedCorrections(learned)
                XCTAssertFalse(coordinator.corrector.holdsLexicons, "too late")
                coordinator.handleTraitsChanged(YapTextFieldTraits(), now: 3)
                XCTAssertFalse(coordinator.corrector.holdsLexicons, "nor do they come back by themselves")
                coordinator.updateSupplementaryLexicon(names)
                XCTAssertEqual(coordinator.corrector.vocabularyTerms, ["Priya"])
            }
        }
        let locked = typing()
        locked.forgetSuggestions()
        XCTAssertFalse(locked.corrector.holdsLexicons)
    }
}
