import XCTest
@testable import YapCore

final class YapTextingStyleProfileTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_797_854_400) // 2026-12-21 12:00 UTC
    private let day: TimeInterval = 86_400
    private let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private func makeProfile(_ gate: YapStyleLearningGate = .open) -> YapTextingStyleProfile {
        YapTextingStyleProfile(fileURL: nil, gate: gate, now: start)
    }

    private func makeFileURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("YapTextingStyle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent(YapTextingStyleProfile.fileName)
    }

    private func type(
        _ word: String, after context: String = "", times: Int = 1, swiped: Bool = false,
        into profile: YapTextingStyleProfile, at date: Date? = nil
    ) {
        for _ in 0..<times {
            profile.recordTypedWord(word, after: context, swiped: swiped, now: date ?? start, calendar: utc)
        }
    }

    private func punctuate(
        _ event: YapPunctuationStyleEvent, in bucket: YapFieldStyleBucket = .chatSend, times: Int = 1,
        into profile: YapTextingStyleProfile, at date: Date? = nil
    ) {
        for _ in 0..<times { profile.recordPunctuation(event, in: bucket, now: date ?? start) }
    }

    /// Something of everything.
    private func fill(_ profile: YapTextingStyleProfile) {
        type("cuz", times: 4, into: profile)
        type("hello", swiped: true, into: profile)
        profile.learnShorthand("hyd", for: "Hyderabad", now: start)
        for _ in 0..<2 { profile.recordAutocorrectRejected(typed: "brokk", proposed: "broke", now: start) }
        punctuate(.deletedAutoCapital, times: 3, into: profile)
        punctuate(.deletedDoubleSpacePeriod, times: 3, into: profile)
        for _ in 0..<2 { profile.recordOpener("wait", in: .chatSend, now: start) }
        profile.recordReaction("😂", after: "haha", now: start)
        profile.recordSwipeCorrection(intended: "running", misdecoded: "run", now: start, calendar: utc)
        profile.recordVoiceVocabulary(["Priyanka"], now: start)
        profile.recordDictatedWords(20, now: start, calendar: utc)
        profile.recordAutocorrectAccepted(now: start, calendar: utc)
        profile.recordShorthandProtected(now: start, calendar: utc)
        profile.recordSend(in: .chatSend, now: start)
    }

    // MARK: - Shorthand

    func testUsingShorthandFlipsThePreferenceAndSuppressesAutocorrect() {
        for (short, long) in [("cuz", "because"), ("hv", "have"), ("plz", "please")] {
            let profile = makeProfile()
            XCTAssertNil(profile.preferredForm(for: long, now: start))
            XCTAssertFalse(profile.shouldSuppressAutocorrect(typed: short, proposed: long, now: start))

            type(long, times: 3, into: profile)
            XCTAssertEqual(profile.preferredForm(for: short, now: start), long)
            XCTAssertFalse(profile.shouldSuppressAutocorrect(typed: short, proposed: long, now: start))

            type(short, times: 6, into: profile)
            XCTAssertEqual(profile.preferredForm(for: long, now: start), short)
            XCTAssertEqual(profile.preferredForm(for: short, now: start), short)
            XCTAssertTrue(profile.shouldSuppressAutocorrect(typed: short, proposed: long, now: start))
            // Whatever else it might be turned into.
            XCTAssertTrue(profile.shouldSuppressAutocorrect(typed: short, proposed: "cut", now: start))
        }
    }

    func testOneUseIsNotAHabit() {
        let profile = makeProfile()
        type("cuz", into: profile)
        XCTAssertNil(profile.preferredForm(for: "because", now: start))
        XCTAssertFalse(profile.shouldSuppressAutocorrect(typed: "cuz", proposed: "because", now: start))
    }

    func testAYearsOldHabitGivesWayToANewOne() {
        let profile = makeProfile()
        type("because", times: 500, into: profile)
        type("cuz", times: 20, into: profile)
        XCTAssertEqual(profile.preferredForm(for: "because", now: start), "cuz")
        type("because", times: 40, into: profile)
        XCTAssertEqual(profile.preferredForm(for: "cuz", now: start), "because")
    }

    func testTakingACorrectionBackOutweighsALongHistory() {
        let profile = makeProfile()
        type("because", times: 500, into: profile)
        for _ in 0..<2 { profile.recordAutocorrectRejected(typed: "cuz", proposed: "because", now: start) }
        XCTAssertTrue(profile.shouldSuppressAutocorrect(typed: "cuz", proposed: "because", now: start))
    }

    func testSpeakingAWordNeverWeakensTypingItsShorthand() {
        let profile = makeProfile()
        type("cuz", times: 4, into: profile)
        let boost = profile.scoreBoost(for: "cuz", channel: .quickType, now: start)
        for _ in 0..<200 { profile.recordVoiceVocabulary(["because", "I don't know", "cuz"], now: start) }
        XCTAssertEqual(profile.preferredForm(for: "because", now: start), "cuz")
        XCTAssertTrue(profile.shouldSuppressAutocorrect(typed: "cuz", proposed: "because", now: start))
        XCTAssertEqual(profile.scoreBoost(for: "cuz", channel: .quickType, now: start), boost)
        XCTAssertEqual(profile.voiceVocabulary(now: start), [])
        XCTAssertFalse(profile.prefersRelaxedCaps(in: .chatSend, now: start))
        XCTAssertFalse(profile.prefersNoTrailingPeriod(in: .chatSend, now: start))
    }

    func testVoiceTermsAreKeptAsWrittenAndProtected() {
        let profile = makeProfile()
        profile.recordVoiceVocabulary(["priyanka", "Kubernetes"], now: start)
        profile.recordVoiceVocabulary("Priyanka", now: start)
        profile.recordVoiceVocabulary(["", "🙂", "4155550123", "one two three four five"], now: start)
        XCTAssertEqual(profile.voiceVocabulary(now: start), ["Priyanka", "Kubernetes"])
        XCTAssertTrue(profile.shouldSuppressAutocorrect(typed: "kubernetes", proposed: "cybernetics", now: start))
        // Giving it its capitals is not a correction to hold back.
        XCTAssertFalse(profile.shouldSuppressAutocorrect(typed: "priyanka", proposed: "Priyanka", now: start))
        XCTAssertGreaterThan(profile.scoreBoost(for: "Kubernetes", channel: .swipe, now: start), 0)
        XCTAssertEqual(profile.voiceVocabulary(limit: -1, now: start), [])
    }

    func testLongFormsOfSeveralWordsAreRecognized() {
        let profile = makeProfile()
        type("now", after: "I need it right ", times: 2, into: profile)
        XCTAssertEqual(profile.preferredForm(for: "rn", now: start), "right now")
        type("know", after: "honestly I don\u{2019}t ", times: 2, into: profile)
        XCTAssertEqual(profile.preferredForm(for: "idk", now: start), "I don't know")
        // It was not also "don't know".
        XCTAssertNil(profile.preferredForm(for: "dunno", now: start))
        // "what kind of" is not "kinda".
        type("of", after: "what kind ", times: 5, into: profile)
        XCTAssertNil(profile.preferredForm(for: "kinda", now: start))
        type("of", after: "I kind ", times: 2, into: profile)
        XCTAssertEqual(profile.preferredForm(for: "kinda", now: start), "kind of")
    }

    func testThePreferredFormTakesTheCapitalsOfTheWord() {
        let profile = makeProfile()
        type("cuz", times: 3, into: profile)
        type("idk", times: 3, into: profile)
        XCTAssertEqual(profile.preferredForm(for: "Because", now: start), "Cuz")
        XCTAssertEqual(profile.preferredForm(for: "BECAUSE", now: start), "CUZ")
        XCTAssertEqual(profile.preferredForm(for: "I don\u{2019}t know", now: start), "idk")
        XCTAssertNil(profile.preferredForm(for: "table", now: start))
        XCTAssertNil(profile.preferredForm(for: "", now: start))
    }

    func testShorthandOfTheUsersOwn() {
        let profile = makeProfile()
        XCTAssertTrue(profile.learnShorthand("Hyd", for: "Hyderabad", now: start))
        XCTAssertEqual(profile.preferredForm(for: "hyderabad", now: start), "hyd")
        XCTAssertEqual(profile.preferredForm(for: "Hyderabad", now: start), "hyd")
        XCTAssertEqual(profile.preferredForm(for: "HYDERABAD", now: start), "HYD")
        XCTAssertTrue(profile.shouldSuppressAutocorrect(typed: "hyd", proposed: "had", now: start))
        // No second meaning for a known form, no chains, nothing that is not a word.
        XCTAssertFalse(profile.learnShorthand("cuz", for: "cousin", now: start))
        XCTAssertFalse(profile.learnShorthand("because", for: "just because", now: start))
        XCTAssertFalse(profile.learnShorthand("hh", for: "hyd", now: start))
        XCTAssertFalse(profile.learnShorthand("hyderabad", for: "the city", now: start))
        XCTAssertFalse(profile.learnShorthand("4821", for: "my pin", now: start))
        XCTAssertFalse(profile.learnShorthand("pin", for: "482199", now: start))
        XCTAssertFalse(profile.learnShorthand("same", for: "Same", now: start))
        // A new meaning takes the place of the old one.
        XCTAssertTrue(profile.learnShorthand("hyd", for: "hydration", now: start))
        XCTAssertNil(profile.preferredForm(for: "Hyderabad", now: start))
        XCTAssertEqual(profile.preferredForm(for: "hydration", now: start), "hyd")
    }

    func testAWordTakenBackTwiceIsLeftAlone() {
        let profile = makeProfile()
        profile.recordAutocorrectRejected(typed: "brokk", proposed: "broke", now: start)
        XCTAssertFalse(profile.shouldSuppressAutocorrect(typed: "brokk", proposed: "broke", now: start))
        profile.recordAutocorrectRejected(typed: "brokk", proposed: "broke", now: start)
        XCTAssertTrue(profile.shouldSuppressAutocorrect(typed: "Brokk", proposed: "broke", now: start))
        XCTAssertFalse(profile.shouldSuppressAutocorrect(typed: "brokk", proposed: "broke", now: start + 400 * day))
    }

    func testBoostsStayBelowWhatTheyMustNotOverrule() {
        XCTAssertLessThan(YapStyleScoreChannel.quickType.maximumBoost, YapKeyboardEditDistance.autoApplyMargin)
        XCTAssertLessThan(YapStyleScoreChannel.swipe.maximumBoost, YapGlideDecoder.followerBonus)
        let profile = makeProfile()
        type("cuz", times: 300, into: profile)
        for channel in [YapStyleScoreChannel.quickType, .swipe] {
            XCTAssertEqual(profile.scoreBoost(for: "cuz", channel: channel, now: start), channel.maximumBoost, accuracy: 1e-9)
            XCTAssertEqual(profile.scoreBoost(for: "because", channel: channel, now: start), 0)
            XCTAssertEqual(profile.scoreBoost(for: "table", channel: channel, now: start), 0)
        }
    }

    // MARK: - Capitals and full stops

    func testRelaxingChatsLeavesNotesCrisp() {
        let profile = makeProfile()
        punctuate(.deletedAutoCapital, times: 2, into: profile)
        XCTAssertFalse(profile.prefersRelaxedCaps(in: .chatSend, now: start))
        punctuate(.deletedAutoCapital, into: profile)
        XCTAssertTrue(profile.prefersRelaxedCaps(in: .chatSend, now: start))
        XCTAssertFalse(profile.prefersRelaxedCaps(in: .composeReturn, now: start))
        XCTAssertFalse(profile.prefersRelaxedCaps(in: .searchGo, now: start))
        // Capitals say nothing about full stops.
        XCTAssertFalse(profile.prefersNoTrailingPeriod(in: .chatSend, now: start))

        punctuate(.deletedDoubleSpacePeriod, in: .composeReturn, times: 3, into: profile)
        XCTAssertTrue(profile.prefersNoTrailingPeriod(in: .composeReturn, now: start))
        XCTAssertFalse(profile.prefersNoTrailingPeriod(in: .chatSend, now: start))
        XCTAssertFalse(profile.prefersRelaxedCaps(in: .composeReturn, now: start))
    }

    func testAHabitOutlivesTheOverridesThatStoppedComing() {
        let used = makeProfile(), unused = makeProfile()
        for profile in [used, unused] { punctuate(.deletedAutoCapital, times: 3, into: profile) }
        for week in 1...52 {
            punctuate(.typedLowercaseStart, times: 5, into: used, at: start + Double(week) * 7 * day)
        }
        XCTAssertTrue(used.prefersRelaxedCaps(in: .chatSend, now: start + 365 * day))
        // One nobody goes along with fades.
        XCTAssertTrue(unused.prefersRelaxedCaps(in: .chatSend, now: start + 30 * day))
        XCTAssertFalse(unused.prefersRelaxedCaps(in: .chatSend, now: start + 90 * day))
    }

    func testPassiveSignsNeverTurnAHabitOn() {
        let profile = makeProfile()
        punctuate(.typedLowercaseStart, times: 100, into: profile)
        punctuate(.sentWithoutPeriod, times: 100, into: profile)
        XCTAssertFalse(profile.prefersRelaxedCaps(in: .chatSend, now: start))
        XCTAssertFalse(profile.prefersNoTrailingPeriod(in: .chatSend, now: start))
    }

    func testAHabitCanBeTakenBackAndComesThroughMonthsOfDefaults() {
        let profile = makeProfile()
        punctuate(.keptAutoCapital, times: 1_000, into: profile)
        punctuate(.deletedAutoCapital, times: 4, into: profile)
        XCTAssertTrue(profile.prefersRelaxedCaps(in: .chatSend, now: start))
        punctuate(.typedCapitalStart, times: 4, into: profile)
        XCTAssertFalse(profile.prefersRelaxedCaps(in: .chatSend, now: start))
    }

    func testBucketsFollowTheReturnKey() {
        XCTAssertEqual(YapFieldStyleBucket(returnKeyType: .send), .chatSend)
        for type in [YapReturnKeyType.default, .next, .done, .join, .continue, .emergencyCall] {
            XCTAssertEqual(YapFieldStyleBucket(returnKeyType: type), .composeReturn)
        }
        for type in [YapReturnKeyType.search, .google, .yahoo, .go, .route] {
            XCTAssertEqual(YapFieldStyleBucket(returnKeyType: type), .searchGo)
        }
        XCTAssertEqual(YapFieldStyleBucket(returnKeyType: .default, keyboardType: .webSearch), .searchGo)
    }

    // MARK: - Openers

    func testOpenersAreRankedPerBucketAndFade() {
        let profile = makeProfile()
        XCTAssertEqual(profile.topOpeners(in: .chatSend, now: start), [])
        for (word, times) in [("Wait,", 5), ("also", 4), ("yeah", 3), ("I", 2), ("once", 1)] {
            for _ in 0..<times { profile.recordOpener(word, in: .chatSend, now: start) }
        }
        XCTAssertEqual(profile.topOpeners(in: .chatSend, now: start), ["wait", "also", "yeah"])
        XCTAssertEqual(profile.topOpeners(in: .chatSend, limit: 10, now: start), ["wait", "also", "yeah", "I"])
        XCTAssertEqual(profile.topOpeners(in: .chatSend, limit: -3, now: start), [])
        XCTAssertEqual(profile.topOpeners(in: .composeReturn, now: start), [])

        // Three of this month come before five of two months ago, which are then gone.
        let later = start + 60 * day
        for _ in 0..<3 { profile.recordOpener("actually", in: .chatSend, now: later) }
        XCTAssertEqual(profile.topOpeners(in: .chatSend, now: later), ["actually"])
    }

    func testBurstLength() {
        let profile = makeProfile()
        for second in [0.0, 10, 20] { profile.recordSend(in: .chatSend, now: start + second) }
        XCTAssertNil(profile.typicalBurstLength)
        profile.recordSend(in: .chatSend, now: start + 1_000)
        XCTAssertEqual(profile.typicalBurstLength, 3)
        profile.recordSend(in: .composeReturn, now: start + 5_000)
        XCTAssertEqual(profile.typicalBurstLength, 3)
    }

    // MARK: - Reactions

    func testReactionsAreTheUsersOwn() {
        let profile = makeProfile()
        XCTAssertEqual(profile.preferredReactions(for: "haha", now: start), [])
        for _ in 0..<3 { profile.recordReaction("💀", after: "hahahaha", now: start) }
        profile.recordReaction("😂", after: "Haha!", now: start)
        profile.recordReaction("🔥", after: "that is fire", now: start)
        XCTAssertEqual(profile.preferredReactions(for: "haha", now: start), ["💀", "😂"])
        XCTAssertEqual(profile.preferredReactions(for: "hehe", limit: 1, now: start), ["💀"])
        XCTAssertEqual(profile.preferredReactions(for: "FIREEEE", now: start), ["🔥"])
        XCTAssertEqual(profile.preferredReactions(for: "nice", now: start), [])
    }

    func testOnlyReactionWordsAndEmojiAreKept() throws {
        let profile = makeProfile()
        profile.recordReaction("🎉", after: "Priyanka", now: start)
        profile.recordReaction("1", after: "nice", now: start)
        profile.recordReaction("ok", after: "nice", now: start)
        profile.recordReaction("🎉🎉", after: "nice", now: start)
        XCTAssertFalse(profile.hasUnsavedChanges)
        profile.recordReaction("\u{2764}", after: "love", now: start)
        profile.recordReaction("\u{2764}\u{FE0F}", after: "love", now: start)
        XCTAssertEqual(profile.preferredReactions(for: "love", now: start), ["\u{2764}\u{FE0F}"])
    }

    func testDrawnOutReactionWords() {
        for (word, key) in [
            ("lmaooooo", "lmao"), ("niceee", "nice"), ("hahah", "haha"), ("coool", "cool"),
            ("thx", "thanks"), ("LOL", "lol"), ("goood", "good"), ("yesss", "yes")
        ] {
            XCTAssertEqual(YapReactionTable.key(for: word), key, word)
        }
        XCTAssertNil(YapReactionTable.key(for: "heal"))
        XCTAssertNil(YapReactionTable.key(for: ""))
    }

    // MARK: - Swipes

    func testSwipeCorrectionsTuneTheCurve() {
        let profile = makeProfile()
        XCTAssertEqual(profile.swipeCurveStyle, .neutral)
        profile.recordSwipeCorrection(intended: "running", misdecoded: "run", now: start, calendar: utc)
        XCTAssertGreaterThan(profile.swipeCurveStyle.cornerCutTolerance, 1)
        XCTAssertLessThan(profile.swipeCurveStyle.earlyLiftEndTolerance, 1)

        for ending in ["wanted", "nicely", "faster", "going"] {
            var style = YapSwipeCurveStyle.neutral
            style.learn(intended: ending, misdecoded: "want")
            XCTAssertLessThan(style.earlyLiftEndTolerance, 1, ending)
        }
        var style = YapSwipeCurveStyle.neutral
        XCTAssertFalse(style.learn(intended: "same", misdecoded: "Same"))
        XCTAssertFalse(style.learn(intended: "", misdecoded: "x"))
        XCTAssertEqual(style, .neutral)
    }

    func testMeasuredCurvatureDecidesTheCorners() {
        var style = YapSwipeCurveStyle.neutral
        style.learn(intended: "pot", misdecoded: "pit", intendedCurvature: 4, misdecodedCurvature: 1)
        XCTAssertGreaterThan(style.cornerCutTolerance, 1)
        style = .neutral
        style.learn(intended: "pot", misdecoded: "pit", intendedCurvature: 1, misdecodedCurvature: 4)
        XCTAssertLessThan(style.cornerCutTolerance, 1)
    }

    func testSwipeTolerancesStayInRange() {
        var up = YapSwipeCurveStyle.neutral, down = YapSwipeCurveStyle.neutral
        for _ in 0..<5_000 {
            up.learn(intended: "going", misdecoded: "go", intendedCurvature: 9, misdecodedCurvature: 0)
            down.learn(intended: "go", misdecoded: "going", intendedCurvature: 0, misdecodedCurvature: 9)
        }
        XCTAssertEqual(up.cornerCutTolerance, 1.35, accuracy: 0.001)
        XCTAssertEqual(up.earlyLiftEndTolerance, 0.65, accuracy: 0.001)
        XCTAssertEqual(down.cornerCutTolerance, 0.85, accuracy: 0.001)
        XCTAssertEqual(down.earlyLiftEndTolerance, 1.15, accuracy: 0.001)
        for style in [up, down] {
            XCTAssertTrue(YapSwipeCurveStyle.cornerCutRange.contains(style.cornerCutTolerance))
            XCTAssertTrue(YapSwipeCurveStyle.earlyLiftEndRange.contains(style.earlyLiftEndTolerance))
        }
    }

    func testSwipeTolerancesSurviveNumbersThatAreNot() throws {
        for bad in [Double.nan, .infinity, -.infinity, .signalingNaN] {
            XCTAssertEqual(YapSwipeCurveStyle(cornerCutTolerance: bad, earlyLiftEndTolerance: bad), .neutral)
            var given = YapSwipeCurveStyle.neutral, worked = YapSwipeCurveStyle.neutral
            given.learn(intended: "going", misdecoded: "go", intendedCurvature: bad, misdecodedCurvature: bad)
            worked.learn(intended: "going", misdecoded: "go")
            XCTAssertEqual(given, worked)
        }
        let wide = YapSwipeCurveStyle(cornerCutTolerance: 9, earlyLiftEndTolerance: -9)
        XCTAssertEqual(wide.cornerCutTolerance, 1.35)
        XCTAssertEqual(wide.earlyLiftEndTolerance, 0.65)
        let read = try JSONDecoder().decode(YapSwipeCurveStyle.self, from: Data(#"{"corner":50,"lift":"x"}"#.utf8))
        XCTAssertEqual(read, YapSwipeCurveStyle(cornerCutTolerance: 1.35))
    }

    // MARK: - Privacy

    func testNothingIsLearnedBehindAClosedGate() {
        let gates = [
            YapStyleLearningGate(isSensitiveField: true, isPrivacyLocked: false, learningEnabled: true),
            YapStyleLearningGate(isSensitiveField: false, isPrivacyLocked: true, learningEnabled: true),
            YapStyleLearningGate(isSensitiveField: false, isPrivacyLocked: false, learningEnabled: false),
            .closed
        ]
        for gate in gates {
            let empty = makeProfile(gate)
            fill(empty)
            XCTAssertFalse(empty.hasUnsavedChanges)
            empty.gate = .open
            XCTAssertEqual(empty.settingsSummary(now: start), "Chat style: still learning · 0 personal words · 0 swipe tunes")
            XCTAssertTrue(empty.snapshot(isPrivacyLocked: false, now: start, calendar: utc).isEmpty)

            // Nor is anything there already changed.
            let full = makeProfile()
            fill(full)
            let before = full.snapshot(isPrivacyLocked: false, now: start, calendar: utc)
            full.gate = gate
            fill(full)
            full.gate = .open
            XCTAssertEqual(full.snapshot(isPrivacyLocked: false, now: start, calendar: utc), before)
        }
        XCTAssertFalse(YapTextingStyleProfile(fileURL: nil).gate.allowsLearning)
    }

    func testPersonalWordsAreNotAnsweredWhereTheyMayNotShow() {
        let profile = makeProfile()
        fill(profile)
        for (sensitive, locked) in [(true, false), (false, true)] {
            profile.gate = YapStyleLearningGate(isSensitiveField: sensitive, isPrivacyLocked: locked, learningEnabled: true)
            XCTAssertNil(profile.preferredForm(for: "because", now: start))
            XCTAssertEqual(profile.topOpeners(in: .chatSend, now: start), [])
            XCTAssertEqual(profile.preferredReactions(for: "haha", now: start), [])
            XCTAssertEqual(profile.voiceVocabulary(now: start), [])
            XCTAssertEqual(profile.scoreBoost(for: "cuz", channel: .swipe, now: start), 0)
            XCTAssertTrue(profile.snapshot(isPrivacyLocked: false, now: start, calendar: utc).isPrivacyLocked)
            XCTAssertEqual(profile.shouldSuppressAutocorrect(typed: "cuz", proposed: "because", now: start), !sensitive)
        }
        // Learning switched off is not forgetting.
        profile.gate = .closed
        XCTAssertEqual(profile.preferredForm(for: "because", now: start), "cuz")
    }

    func testTheGateFollowsTheFieldsPolicy() {
        func gate(_ traits: YapTextFieldTraits) -> YapStyleLearningGate {
            YapStyleLearningGate(policy: traits.policy, isPrivacyLocked: false, learningEnabled: true)
        }
        XCTAssertTrue(gate(YapTextFieldTraits()).allowsLearning)
        var secure = YapTextFieldTraits()
        secure.isSecureTextEntry = true
        XCTAssertFalse(gate(secure).allowsLearning)
        XCTAssertFalse(gate(secure).allowsPersonalText)
    }

    // MARK: - Disk

    func testEverythingComesBackFromDisk() throws {
        let url = try makeFileURL()
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        fill(profile)
        XCTAssertTrue(profile.hasUnsavedChanges)
        XCTAssertTrue(profile.save(now: start))
        XCTAssertFalse(profile.hasUnsavedChanges)

        let read = YapTextingStyleProfile(fileURL: url, now: start)
        XCTAssertFalse(read.hasUnsavedChanges)
        XCTAssertEqual(
            read.snapshot(isPrivacyLocked: false, now: start, calendar: utc),
            profile.snapshot(isPrivacyLocked: false, now: start, calendar: utc)
        )
        XCTAssertEqual(read.settingsSummary(now: start), "Chat style: relaxed · 3 personal words · 1 swipe tune")
        XCTAssertEqual(read.preferredForm(for: "because", now: start), "cuz")
        XCTAssertEqual(read.preferredForm(for: "Hyderabad", now: start), "hyd")
        XCTAssertTrue(read.shouldSuppressAutocorrect(typed: "brokk", proposed: "broke", now: start))
        XCTAssertTrue(read.shouldSuppressAutocorrect(typed: "priyanka", proposed: "piranha", now: start))
        XCTAssertTrue(read.prefersRelaxedCaps(in: .chatSend, now: start))
        XCTAssertTrue(read.prefersNoTrailingPeriod(in: .chatSend, now: start))
        XCTAssertEqual(read.topOpeners(in: .chatSend, now: start), ["wait"])
        XCTAssertEqual(read.preferredReactions(for: "haha", now: start), ["😂"])
        XCTAssertEqual(read.swipeCurveStyle, profile.swipeCurveStyle)
    }

    func testTheFileIsProtectedAndNotBackedUp() throws {
        XCTAssertEqual(YapTextingStyleProfile.protection, .completeUntilFirstUserAuthentication)
        let url = try makeFileURL()
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        for word in ["cuz", "hv"] {
            type(word, into: profile)
            XCTAssertTrue(profile.save(now: start))
            let fresh = URL(fileURLWithPath: url.path)
            XCTAssertEqual(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        }
        // Nothing half-written is left beside it.
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted(),
            [url.lastPathComponent, YapStyleFileLock(profileURL: url).url.lastPathComponent]
        )
        let type = try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
        try XCTSkipIf(type == nil, "this Mac's disk has no protection classes")
        XCTAssertEqual(type, .completeUntilFirstUserAuthentication)
    }

    func testResetForgetsMemoryAndDiskWhateverTheGate() throws {
        let url = try makeFileURL()
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        fill(profile)
        profile.save(now: start)
        type("cuz", into: profile)
        profile.gate = YapStyleLearningGate(isSensitiveField: true, isPrivacyLocked: true, learningEnabled: false)
        XCTAssertTrue(profile.resetAll())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(profile.hasUnsavedChanges)
        profile.gate = .open
        XCTAssertNil(profile.preferredForm(for: "because", now: start))
        XCTAssertEqual(profile.swipeCurveStyle, .neutral)
        XCTAssertTrue(profile.snapshot(isPrivacyLocked: false, now: start, calendar: utc).isEmpty)
        // A save with nothing new does not bring a file back.
        XCTAssertTrue(profile.save(now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAResetInTheAppHoldsInTheKeyboard() throws {
        let url = try makeFileURL()
        let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        fill(keyboard)
        keyboard.save(now: start)
        type("hv", times: 3, into: keyboard)

        let app = YapTextingStyleProfile(fileURL: url, now: start)
        XCTAssertEqual(app.preferredForm(for: "because", now: start), "cuz")
        app.resetAll()
        // The keyboard still has it all in memory, and must not write it back.
        XCTAssertTrue(keyboard.save(now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(keyboard.preferredForm(for: "because", now: start))
        XCTAssertNil(keyboard.preferredForm(for: "have", now: start))
    }

    func testASyncTakesWhatAnotherProcessSavedAndKeepsWhatIsUnsaved() throws {
        let url = try makeFileURL()
        let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        let app = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        type("cuz", times: 3, into: keyboard)
        keyboard.save(now: start)
        app.syncWithDisk(now: start)
        XCTAssertEqual(app.preferredForm(for: "because", now: start), "cuz")
        type("hv", times: 3, into: keyboard)
        keyboard.save(now: start)
        app.syncWithDisk(now: start)
        XCTAssertEqual(app.preferredForm(for: "have", now: start), "hv")

        type("plz", times: 3, into: keyboard)
        keyboard.syncWithDisk(now: start)
        XCTAssertEqual(keyboard.preferredForm(for: "please", now: start), "plz")
        XCTAssertTrue(keyboard.hasUnsavedChanges)
    }

    func testAResetThatCannotDeleteIsStillAReset() throws {
        let url = try makeFileURL()
        let folder = url.deletingLastPathComponent().path
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        fill(profile)
        profile.save(now: start)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        XCTAssertFalse(profile.resetAll())
        profile.syncWithDisk(now: start)
        XCTAssertNil(profile.preferredForm(for: "because", now: start))
        type("hv", times: 3, into: profile)
        XCTAssertFalse(profile.save(now: start))
        XCTAssertTrue(profile.hasUnsavedChanges)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        XCTAssertTrue(profile.save(now: start))
        let read = YapTextingStyleProfile(fileURL: url, now: start)
        XCTAssertNil(read.preferredForm(for: "because", now: start))
        XCTAssertEqual(read.preferredForm(for: "have", now: start), "hv")
    }

    private func stampURL(_ url: URL) -> URL { YapStyleResetStamp(profileURL: url).url }

    /// There was no file for the keyboard to miss: only the stamp tells it of the reset.
    func testAResetBeforeTheFirstSaveIsNotUndoneByTheKeyboard() throws {
        for syncsFirst in [true, false] {
            let url = try makeFileURL()
            let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            keyboard.recordVoiceVocabulary("Priyanka", now: start)
            type("cuz", times: 3, into: keyboard)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

            let app = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            XCTAssertTrue(app.resetAll())
            if syncsFirst {
                XCTAssertTrue(keyboard.syncWithDisk(now: start))
                XCTAssertEqual(keyboard.voiceVocabulary(now: start), [])
            }
            XCTAssertTrue(keyboard.save(now: start))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(keyboard.voiceVocabulary(now: start), [])
            XCTAssertNil(keyboard.preferredForm(for: "because", now: start))
            XCTAssertFalse(keyboard.hasUnsavedChanges)

            // What comes after the reset is learned and saved as ever, by both.
            type("hv", times: 3, into: keyboard)
            XCTAssertTrue(keyboard.save(now: start))
            XCTAssertTrue(app.syncWithDisk(now: start))
            XCTAssertEqual(app.preferredForm(for: "have", now: start), "hv")
            XCTAssertNil(app.preferredForm(for: "because", now: start))
        }
    }

    func testEveryResetIsSeen() throws {
        let url = try makeFileURL()
        let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        let app = YapTextingStyleProfile(fileURL: url, now: start)
        for _ in 1...3 {
            type("cuz", times: 3, into: keyboard)
            XCTAssertTrue(app.resetAll())
            XCTAssertTrue(keyboard.save(now: start))
            XCTAssertNil(keyboard.preferredForm(for: "because", now: start))
        }
        // With nothing new to save as well.
        type("cuz", times: 3, into: keyboard)
        XCTAssertTrue(keyboard.save(now: start))
        XCTAssertTrue(app.resetAll())
        XCTAssertTrue(keyboard.save(now: start))
        XCTAssertNil(keyboard.preferredForm(for: "because", now: start))
    }

    /// A save in another process that ended just after the reset.
    func testAFileFromBeforeTheResetIsNeverRead() throws {
        let url = try makeFileURL()
        let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        fill(keyboard)
        XCTAssertTrue(keyboard.save(now: start))
        let old = try Data(contentsOf: url)
        XCTAssertTrue(YapTextingStyleProfile(fileURL: url, now: start).resetAll())

        try old.write(to: url)
        let read = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        XCTAssertNil(read.preferredForm(for: "because", now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        try old.write(to: url)
        XCTAssertTrue(keyboard.save(now: start))
        XCTAssertNil(keyboard.preferredForm(for: "because", now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// Two that reset by turns, neither having seen what the other did.
    func testAResetByOneThatIsBehindNeverBringsBackAnEarlierStamp() throws {
        let url = try makeFileURL()
        let first = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        let second = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        var stamps = Set<String>()
        var files: [Data] = []
        for round in 0..<6 {
            type("cuz", times: 3, into: keyboard)
            keyboard.save(now: start)
            // The first save of a round only finds the reset.
            type("cuz", times: 3, into: keyboard)
            XCTAssertTrue(keyboard.save(now: start))
            files.append(try Data(contentsOf: url))
            XCTAssertTrue((round.isMultiple(of: 2) ? first : second).resetAll())
            let stamp = try String(contentsOf: stampURL(url), encoding: .utf8)
            XCTAssertEqual(UUID(uuidString: stamp)?.uuidString, stamp)
            XCTAssertTrue(stamps.insert(stamp).inserted)
        }
        // No file from before any of them fits the stamp there is now.
        for file in files {
            try file.write(to: url)
            let read = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            XCTAssertNil(read.preferredForm(for: "because", now: start))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    /// Everything here was learned before the resets, so none of it may be left, whichever
    /// way the saves and the resets fall.
    func testSavesAndResetsAtTheSameTimeLeaveNothingFromBefore() throws {
        for _ in 0..<10 {
            let url = try makeFileURL()
            let profiles = (0..<8).map { _ in YapTextingStyleProfile(fileURL: url, gate: .open, now: start) }
            for profile in profiles {
                profile.lockWait = 60
                type("cuz", times: 3, into: profile)
            }
            let now = start
            DispatchQueue.concurrentPerform(iterations: profiles.count) { index in
                if index % 4 == 1 {
                    XCTAssertTrue(profiles[index].resetAll())
                } else {
                    XCTAssertTrue(profiles[index].save(now: now))
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            for profile in profiles {
                XCTAssertTrue(profile.save(now: start))
                XCTAssertNil(profile.preferredForm(for: "because", now: start))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    #if os(macOS)
    func testNothingIsDoneWhileAnotherProcessIsAtTheFile() throws {
        let url = try makeFileURL()
        let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        let app = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        type("cuz", times: 3, into: keyboard)
        XCTAssertTrue(keyboard.save(now: start))
        let saved = try Data(contentsOf: url)
        type("hv", times: 3, into: keyboard)

        let other = Process()
        let (input, output) = (Pipe(), Pipe())
        other.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        other.arguments = [
            "-e", #"open(F, "<", $ARGV[0]) or die; flock(F, 2) or die; $| = 1; print "held"; <STDIN>;"#,
            YapStyleFileLock(profileURL: url).url.path
        ]
        (other.standardInput, other.standardOutput) = (input, output)
        try other.run()
        defer { other.terminate() }
        XCTAssertEqual(try output.fileHandleForReading.read(upToCount: 4), Data("held".utf8))

        (keyboard.lockWait, app.lockWait) = (0.05, 0.05)
        XCTAssertFalse(keyboard.save(now: start))
        XCTAssertFalse(keyboard.syncWithDisk(now: start))
        XCTAssertTrue(keyboard.hasUnsavedChanges)
        XCTAssertFalse(app.resetAll())
        XCTAssertEqual(try Data(contentsOf: url), saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stampURL(url).path))

        // It lets go, also by ending, and the reset is made up for.
        try input.fileHandleForWriting.close()
        other.waitUntilExit()
        (keyboard.lockWait, app.lockWait) = (60, 60)
        XCTAssertTrue(app.syncWithDisk(now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(keyboard.save(now: start))
        XCTAssertNil(keyboard.preferredForm(for: "have", now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    #endif

    func testALinkInPlaceOfTheStampStopsEverythingUntilAReset() throws {
        for isDangling in [true, false] {
            let url = try makeFileURL()
            let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            type("cuz", times: 3, into: keyboard)
            XCTAssertTrue(keyboard.save(now: start))
            let saved = try Data(contentsOf: url)
            type("hv", times: 3, into: keyboard)
            let target = url.deletingLastPathComponent().appendingPathComponent("elsewhere")
            let elsewhere = Data(UUID().uuidString.utf8)
            if !isDangling { try elsewhere.write(to: target) }
            try FileManager.default.createSymbolicLink(at: stampURL(url), withDestinationURL: target)

            XCTAssertNil(YapStyleResetStamp(profileURL: url).mark())
            XCTAssertFalse(keyboard.syncWithDisk(now: start))
            XCTAssertFalse(keyboard.save(now: start))
            let app = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            XCTAssertNil(app.preferredForm(for: "because", now: start))
            type("plz", times: 3, into: app)
            XCTAssertFalse(app.save(now: start))
            XCTAssertEqual(try Data(contentsOf: url), saved)

            // A reset puts a stamp in place of the link, and leaves alone what it led to.
            XCTAssertTrue(app.resetAll())
            let kind = try FileManager.default.attributesOfItem(atPath: stampURL(url).path)[.type] as? FileAttributeType
            XCTAssertEqual(kind, .typeRegular)
            XCTAssertEqual(try? Data(contentsOf: target), isDangling ? nil : elsewhere)
            XCTAssertTrue(keyboard.save(now: start))
            XCTAssertNil(keyboard.preferredForm(for: "because", now: start))
            XCTAssertNil(keyboard.preferredForm(for: "have", now: start))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testALinkInPlaceOfTheLockStopsEverything() throws {
        let url = try makeFileURL()
        let target = url.deletingLastPathComponent().appendingPathComponent("elsewhere")
        try FileManager.default.createSymbolicLink(at: YapStyleFileLock(profileURL: url).url, withDestinationURL: target)
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        type("cuz", times: 3, into: profile)
        XCTAssertFalse(profile.save(now: start))
        XCTAssertFalse(profile.resetAll())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testALinkInPlaceOfTheFolderStopsEverything() throws {
        func contents(of folder: URL) throws -> [String: Data] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return try Dictionary(uniqueKeysWithValues: names.map {
                ($0, try Data(contentsOf: folder.appendingPathComponent($0)))
            })
        }
        enum Decoy: CaseIterable { case missing, empty, withProfile }
        for decoy in Decoy.allCases {
            let root = try makeFileURL().deletingLastPathComponent()
            let target = root.appendingPathComponent("decoy", isDirectory: true)
            if decoy != .missing {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            }
            if decoy == .withProfile {
                // All there is to find: a stamp, a lock and a profile that fits them.
                let other = YapTextingStyleProfile(
                    fileURL: target.appendingPathComponent(YapTextingStyleProfile.fileName), gate: .open, now: start
                )
                XCTAssertTrue(other.resetAll())
                type("cuz", times: 3, into: other)
                XCTAssertTrue(other.save(now: start))
            }
            let before = decoy == .missing ? nil : try contents(of: target)
            XCTAssertEqual(before?.count, [.missing: nil, .empty: 0, .withProfile: 3][decoy] ?? nil)
            let folder = root.appendingPathComponent("folder", isDirectory: true)
            try FileManager.default.createSymbolicLink(
                atPath: folder.path, withDestinationPath: target.path
            )

            let url = folder.appendingPathComponent(YapTextingStyleProfile.fileName)
            let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            XCTAssertNil(profile.preferredForm(for: "because", now: start), "\(decoy)")
            type("hv", times: 3, into: profile)
            XCTAssertFalse(profile.syncWithDisk(now: start), "\(decoy)")
            XCTAssertFalse(profile.save(now: start), "\(decoy)")
            XCTAssertTrue(profile.hasUnsavedChanges)
            XCTAssertFalse(profile.resetAll(), "\(decoy)")
            // Nor by the reset that is still owed.
            type("plz", times: 3, into: profile)
            XCTAssertFalse(profile.save(now: start), "\(decoy)")

            XCTAssertEqual(decoy == .missing ? nil : try contents(of: target), before, "\(decoy)")
            XCTAssertEqual(FileManager.default.fileExists(atPath: target.path), decoy != .missing)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folder.path), target.path)

            // With the link gone the folder is made, and it all works again.
            try FileManager.default.removeItem(at: folder)
            XCTAssertTrue(profile.resetAll())
            type("cuz", times: 3, into: profile)
            XCTAssertTrue(profile.save(now: start))
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testAMalformedStampStopsEverythingUntilAReset() throws {
        let id = UUID().uuidString
        let malformed = ["", "0", "1", "one", id.lowercased(), id + "\n", " " + id, String(id.dropLast()), id + id]
        for stamp in malformed.map({ Data($0.utf8) }) + [Data([0xFF, 0xFE])] {
            let url = try makeFileURL()
            let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            type("cuz", times: 3, into: keyboard)
            XCTAssertTrue(keyboard.save(now: start))
            let saved = try Data(contentsOf: url)
            type("hv", times: 3, into: keyboard)
            try stamp.write(to: stampURL(url))

            // Neither read, nor written, nor deleted, and the stamp is left as it is.
            XCTAssertFalse(keyboard.syncWithDisk(now: start))
            XCTAssertFalse(keyboard.save(now: start))
            XCTAssertTrue(keyboard.hasUnsavedChanges)
            let app = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            XCTAssertNil(app.preferredForm(for: "because", now: start))
            type("plz", times: 3, into: app)
            XCTAssertFalse(app.save(now: start))
            XCTAssertEqual(try Data(contentsOf: url), saved)
            XCTAssertEqual(try Data(contentsOf: stampURL(url)), stamp)

            // Only a reset that was asked for replaces it, and then nothing from before is left.
            XCTAssertTrue(app.resetAll())
            XCTAssertNotNil(YapStyleResetStamp(profileURL: url).mark()?.id)
            XCTAssertTrue(keyboard.save(now: start))
            XCTAssertNil(keyboard.preferredForm(for: "because", now: start))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testAStampThatCannotBeReadStopsEverything() throws {
        let url = try makeFileURL()
        let keyboard = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        type("cuz", times: 3, into: keyboard)
        XCTAssertTrue(keyboard.save(now: start))
        let saved = try Data(contentsOf: url)
        // A folder in its place is there, and is not a file.
        try FileManager.default.createDirectory(at: stampURL(url), withIntermediateDirectories: false)
        let app = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        type("hv", times: 3, into: app)
        XCTAssertFalse(app.save(now: start))
        XCTAssertFalse(app.resetAll())
        XCTAssertEqual(try Data(contentsOf: url), saved)

        // The reset that was asked for is made up for as soon as it can be.
        try FileManager.default.removeItem(at: stampURL(url))
        XCTAssertTrue(app.syncWithDisk(now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        type("cuz", into: keyboard)
        XCTAssertTrue(keyboard.save(now: start))
        XCTAssertNil(keyboard.preferredForm(for: "because", now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAResetThatIsStampedHoldsThoughTheFileCannotBeDeleted() throws {
        let url = try makeFileURL()
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        fill(profile)
        XCTAssertTrue(profile.save(now: start))
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path) }
        XCTAssertFalse(profile.resetAll())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let read = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        XCTAssertNil(read.preferredForm(for: "because", now: start))
        XCTAssertFalse(read.syncWithDisk(now: start))

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
        XCTAssertTrue(read.syncWithDisk(now: start))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testTheStampStaysProtectedAndIsNotBackedUp() throws {
        let url = try makeFileURL()
        XCTAssertTrue(YapTextingStyleProfile(fileURL: url, now: start).resetAll())
        let stamp = stampURL(url)
        XCTAssertEqual(try stamp.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let type = try FileManager.default.attributesOfItem(atPath: stamp.path)[.protectionKey] as? FileProtectionType
        try XCTSkipIf(type == nil, "this Mac's disk has no protection classes")
        XCTAssertEqual(type, .completeUntilFirstUserAuthentication)
    }

    func testAFileThatIsNotAProfileIsReplaced() throws {
        let url = try makeFileURL()
        for junk in [Data("not json".utf8), Data(), Data(repeating: 0x20, count: 200_000)] {
            try junk.write(to: url)
            let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
            type("cuz", times: 3, into: profile)
            XCTAssertTrue(profile.save(now: start))
            XCTAssertEqual(YapTextingStyleProfile(fileURL: url, now: start).preferredForm(for: "because", now: start), "cuz")
        }
    }

    func testWhatIsWrongInAFileIsDroppedOnItsOwn() throws {
        let url = try makeFileURL()
        let now = Int(start.timeIntervalSince1970)
        let json = """
        {"forms":{"cuz":[5,\(now)],"hv":[1e300,99999999999],"secret words":[9,\(now)],"plz":"x"},
         "pairs":{"abc":"def","def":"ghi","12":"no"},
         "openers":{"chatSend":{"wait":[4,\(now)],"a b c":[9,\(now)]},"elsewhere":{"x":[9,\(now)]}},
         "reactions":{"haha":{"💀":[2,\(now)],"text":[9,\(now)]},"priyanka":{"🎉":[9,\(now)]}},
         "voice":7,"swipe":{"corner":-5},"tunes":-4,
         "days":[{"d":20261221,"t":-5,"s":9e18,"h":[1,2]}, 3]}
        """
        try Data(json.utf8).write(to: url)
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        XCTAssertEqual(profile.preferredForm(for: "because", now: start), "cuz")
        XCTAssertEqual(profile.topOpeners(in: .chatSend, now: start), ["wait"])
        XCTAssertEqual(profile.preferredReactions(for: "haha", now: start), ["💀"])
        XCTAssertEqual(profile.swipeCurveStyle.cornerCutTolerance, 0.85)
        // A time still to come does not keep a word for ever.
        XCTAssertFalse(profile.shouldSuppressAutocorrect(typed: "hv", proposed: "have", now: start + 3_000 * day))
        let vibes = profile.snapshot(isPrivacyLocked: false, now: start, calendar: utc)
        XCTAssertGreaterThanOrEqual(vibes.typedWords, 0)
        XCTAssertEqual(vibes.hourlyActivity.count, 24)
        XCTAssertEqual(vibes.topReactions, ["💀"])
    }

    /// Letters only, all different, `bytes` long.
    private func word(_ number: Int, bytes: Int) -> String {
        var letters = ""
        var rest = number
        for _ in 0..<4 {
            letters.append(Character(UnicodeScalar(UInt8(97 + rest % 26))))
            rest /= 26
        }
        return letters + String(repeating: "x", count: bytes - 4)
    }

    func testAFullProfileFitsInItsFile() throws {
        let url = try makeFileURL()
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        for number in 0..<400 {
            profile.learnShorthand(word(number, bytes: 24), for: word(number + 1_000, bytes: 48), now: start)
            type(word(number + 1_000, bytes: 24), into: profile)
            for _ in 0..<2 {
                profile.recordAutocorrectRejected(typed: word(number + 2_000, bytes: 24), proposed: "x", now: start)
            }
            profile.recordVoiceVocabulary([word(number + 3_000, bytes: 48)], now: start)
            for bucket in YapFieldStyleBucket.allCases {
                profile.recordOpener(word(number + 4_000, bytes: 24), in: bucket, now: start)
            }
        }
        for form in Array(YapShorthandTable.pairs.keys) { type(form, times: 3, into: profile) }
        for form in YapShorthandTable.longForms.keys {
            let words = form.split(separator: " ")
            type(String(words.last!), after: words.dropLast().joined(separator: " "), times: 3, into: profile)
        }
        let heads = ["👩🏽‍❤️‍💋‍👨🏻", "👨🏿‍❤️‍💋‍👨🏽", "👩🏻‍❤️‍💋‍👩🏿", "👨‍👩‍👧‍👦", "🏴󠁧󠁢󠁥󠁮󠁧󠁿", "🧑🏽‍🤝‍🧑🏻", "👩🏽‍💻", "😂"]
        for reaction in YapReactionTable.words {
            for head in heads { profile.recordReaction(head, after: reaction, now: start) }
        }
        for days in 0..<60 {
            for hour in 0..<24 {
                let date = start + Double(days) * day + Double(hour) * 3_600
                for _ in 0..<11 { profile.recordDictatedWords(10_000, now: date, calendar: utc) }
            }
        }
        let end = start + 61 * day
        XCTAssertTrue(profile.save(now: end))
        let bytes = try Data(contentsOf: url).count
        XCTAssertLessThanOrEqual(bytes, YapTextingStyleProfile.maximumFileBytes)
        XCTAssertGreaterThan(bytes, 25_000)
        // It was the limits that did it: nothing had to be thinned out to be saved.
        let read = YapTextingStyleProfile(fileURL: url, now: end)
        XCTAssertEqual(read.settingsSummary(now: end), profile.settingsSummary(now: end))
        XCTAssertEqual(
            read.snapshot(isPrivacyLocked: false, now: end, calendar: utc),
            profile.snapshot(isPrivacyLocked: false, now: end, calendar: utc)
        )
    }

    func testLearningAndSavingFromManyThreads() throws {
        let url = try makeFileURL()
        let profile = YapTextingStyleProfile(fileURL: url, gate: .open, now: start)
        let (start, utc) = (start, utc)
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            profile.recordTypedWord("cuz", now: start, calendar: utc)
            _ = profile.preferredForm(for: "because", now: start)
            if index.isMultiple(of: 20) { profile.save(now: start) }
        }
        XCTAssertTrue(profile.save(now: start))
        let read = YapTextingStyleProfile(fileURL: url, now: start)
        XCTAssertEqual(read.snapshot(isPrivacyLocked: false, now: start, calendar: utc).typedWords, 200)
    }

    // MARK: - Vibes

    private func counters(typed: Int = 0, swiped: Int = 0, dictated: Int = 0, hour: Int = 9) -> YapTypingDayCounters {
        var day = YapTypingDayCounters(day: 20_261_221)
        day.add(typed, .typed, hour: hour)
        day.add(swiped, .swiped, hour: hour)
        day.add(dictated, .dictated, hour: hour)
        return day
    }

    func testNothingWrittenIsNoRatioAtAll() {
        let vibes = makeProfile().snapshot(isPrivacyLocked: false, now: start, calendar: utc)
        XCTAssertTrue(vibes.isEmpty)
        XCTAssertEqual([vibes.dictatedShare, vibes.swipedShare, vibes.tappedShare], [0, 0, 0])
        XCTAssertEqual(vibes.hourlyActivity, [Int](repeating: 0, count: 24))
        XCTAssertNil(vibes.peakTypingHour)
        XCTAssertNil(vibes.peakVoiceHour)
        XCTAssertEqual(vibes.vibeLabel, "Balanced")
        XCTAssertEqual(vibes.personalization.progress, 0)
    }

    func testTheYapRatioAddsUp() {
        for (typed, swiped, dictated) in [(1, 1, 1), (100, 0, 0), (7, 11, 13), (0, 9_999, 1)] {
            let vibes = YapTypingVibesSnapshot(
                counters: counters(typed: typed, swiped: swiped, dictated: dictated), isPrivacyLocked: false
            )
            let shares = [vibes.dictatedShare, vibes.swipedShare, vibes.tappedShare]
            XCTAssertEqual(shares.reduce(0, +), 1, accuracy: 1e-9)
            XCTAssertTrue(shares.allSatisfy { (0...1).contains($0) })
            XCTAssertEqual(vibes.totalWords, typed + swiped + dictated)
        }
        var broken = YapTypingDayCounters()
        broken.typedWords = -50
        broken.swipedWords = .max
        broken.dictatedWords = .max
        let vibes = YapTypingVibesSnapshot(counters: broken, isPrivacyLocked: false)
        XCTAssertEqual(vibes.tappedShare, 0)
        XCTAssertEqual(vibes.dictatedShare + vibes.swipedShare, 1, accuracy: 1e-9)
        XCTAssertGreaterThan(vibes.totalWords, 0)
    }

    func testVibeLabels() {
        func label(_ counters: YapTypingDayCounters, _ style: YapChatStyle? = nil) -> String {
            YapTypingVibesSnapshot(counters: counters, chatStyle: style, isPrivacyLocked: false).vibeLabel
        }
        XCTAssertEqual(label(counters(typed: 40, dictated: 60), .relaxed), "Voice-First")
        XCTAssertEqual(label(counters(typed: 40, swiped: 60), .crisp), "Swipe Native")
        XCTAssertEqual(label(counters(typed: 100), .relaxed), "Relaxed & Fast")
        XCTAssertEqual(label(counters(typed: 100), .crisp), "Crisp & Structured")
        XCTAssertEqual(label(counters(typed: 100)), "Balanced")
        XCTAssertEqual(label(counters(dictated: 10), .relaxed), "Balanced")
    }

    func testChatStyleFollowsWhatWasLearned() {
        let relaxed = makeProfile()
        type("hello", times: 60, into: relaxed)
        punctuate(.deletedAutoCapital, times: 3, into: relaxed)
        XCTAssertEqual(relaxed.snapshot(isPrivacyLocked: false, now: start, calendar: utc).vibe, .relaxed)

        let crisp = makeProfile()
        for word in ["because", "please", "have"] { type(word, times: 20, into: crisp) }
        XCTAssertEqual(crisp.snapshot(isPrivacyLocked: false, now: start, calendar: utc).vibe, .crisp)
        XCTAssertTrue(crisp.settingsSummary(now: start).hasPrefix("Chat style: crisp"))
    }

    func testPeakHoursTellVoiceFromTyping() {
        let profile = makeProfile()
        type("hello", times: 5, into: profile, at: start + 2 * 3_600)
        type("hello", times: 5, into: profile, at: start - 3 * 3_600)
        profile.recordDictatedWords(80, now: start + 8 * 3_600, calendar: utc)
        let vibes = profile.snapshot(isPrivacyLocked: false, now: start + 9 * 3_600, calendar: utc)
        XCTAssertEqual(vibes.peakTypingHour, 9)
        XCTAssertEqual(vibes.peakVoiceHour, 20)
        XCTAssertEqual(vibes.hourlyActivity[20], 80)
        XCTAssertEqual(vibes.hourlyActivity.reduce(0, +), vibes.totalWords)
    }

    func testTheSnapshotCoversTheDaysAskedFor() {
        let profile = makeProfile()
        for back in 0..<45 { type("hello", into: profile, at: start - Double(44 - back) * day) }
        func words(_ days: Int) -> Int {
            profile.snapshot(isPrivacyLocked: false, days: days, now: start, calendar: utc).typedWords
        }
        XCTAssertEqual(words(1), 1)
        XCTAssertEqual(words(7), 7)
        XCTAssertEqual(words(365), 30)
        XCTAssertEqual(words(-4), 1)
    }

    func testDaysAreTheUsersOwnAndSurviveAClockThatWasWrong() {
        var tokyo = utc
        tokyo.timeZone = TimeZone(secondsFromGMT: 9 * 3_600)!
        let late = start + 6 * 3_600 // 18:00 UTC, 03:00 the next day in Tokyo
        XCTAssertEqual(YapTypingDayCounters.key(for: late, calendar: utc), 20_261_221)
        XCTAssertEqual(YapTypingDayCounters.key(for: late, calendar: tokyo), 20_261_222)
        XCTAssertEqual(YapTypingDayCounters.hour(of: late, calendar: tokyo), 3)
        XCTAssertEqual(YapTypingDayCounters.key(for: start, calendar: Calendar(identifier: .buddhist)) / 10_000, 2026)

        let profile = makeProfile()
        for ahead in 0..<40 { type("hello", into: profile, at: start + Double(1_000 + ahead) * day) }
        type("hello", into: profile)
        XCTAssertEqual(profile.snapshot(isPrivacyLocked: false, now: start, calendar: utc).typedWords, 1)
        type("hello", into: profile, at: start + day)
        XCTAssertEqual(profile.snapshot(isPrivacyLocked: false, now: start + day, calendar: utc).typedWords, 2)
    }

    func testALockedSnapshotHasNoPersonalTextInIt() {
        let profile = makeProfile()
        fill(profile)
        for second in [100.0, 2_000] { profile.recordSend(in: .chatSend, now: start + second) }
        let open = profile.snapshot(isPrivacyLocked: false, now: start, calendar: utc)
        XCTAssertEqual(open.topOpeners, ["wait"])
        XCTAssertEqual(open.topReactions, ["😂"])
        XCTAssertNotNil(open.typicalBurstLength)

        let locked = profile.snapshot(isPrivacyLocked: true, now: start, calendar: utc)
        XCTAssertTrue(locked.isPrivacyLocked)
        XCTAssertEqual(locked.topOpeners, [])
        XCTAssertEqual(locked.topReactions, [])
        XCTAssertNil(locked.typicalBurstLength)
        XCTAssertNil(locked.peakTypingHour)
        XCTAssertNil(locked.peakVoiceHour)
        XCTAssertEqual(locked.hourlyActivity, [Int](repeating: 0, count: 24))
        // The coarse counts stay.
        XCTAssertEqual(locked.totalWords, open.totalWords)
        XCTAssertEqual(locked.dictatedShare, open.dictatedShare)
        XCTAssertEqual(locked.personalization, open.personalization)
        XCTAssertEqual(locked.shorthandProtectedCount, 1)

        var dumped = ""
        dump(locked, to: &dumped)
        for personal in ["wait", "😂", "cuz", "hyd", "Hyderabad", "brokk", "Priyanka"] {
            XCTAssertFalse(dumped.contains(personal), personal)
        }
        // Also when whoever makes one hands them in.
        let handed = YapTypingVibesSnapshot(
            counters: counters(typed: 3), topOpeners: ["wait"], topReactions: ["😂"], isPrivacyLocked: true
        )
        XCTAssertEqual(handed.topOpeners + handed.topReactions, [])
    }

    func testPersonalizationProgressIsBounded() {
        XCTAssertEqual(YapStylePersonalization(shorthandHabits: -1, swipeTunes: -1, personalWords: -1).progress, 0)
        XCTAssertEqual(YapStylePersonalization(shorthandHabits: .max, swipeTunes: .max, personalWords: .max).progress, 1)
        XCTAssertEqual(YapStylePersonalization(shorthandHabits: 5, swipeTunes: 10, personalWords: 25).progress, 0.5, accuracy: 1e-9)
    }

    // MARK: - Source

    func testTheFilesImportFoundationAloneAndLogNothing() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/Keyboard/StyleProfile", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThanOrEqual(files.count, 2)
        for file in files {
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            let imports = text.components(separatedBy: .newlines).filter { $0.contains("import ") && !$0.hasPrefix("//") }
            XCTAssertEqual(imports, ["import Foundation"], file)
            // Whole names: "fingerprint(" is not "print(".
            let logging = #"\b(print|debugPrint|dump|NSLog|os_log|Logger|YapDiagnosticLog)\b"#
            XCTAssertNil(text.range(of: logging, options: .regularExpression), file)
        }
    }
}
