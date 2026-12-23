import XCTest
@testable import YapCore

/// Shorthand: what is written out, what is left alone, what is pointed out, and that one Delete
/// brings back exactly what was typed.
final class YapSilentShorthandTests: XCTestCase {
    private func gate(
        _ change: (inout YapSilentTypingConfig) -> Void = { _ in }, sensitive: Bool = false, locked: Bool = false
    ) -> YapSilentGate {
        var config = YapSilentTypingConfig()
        change(&config)
        return YapSilentGate(config: config, isSensitiveField: sensitive, isPrivacyLocked: locked, hasFullAccess: true)
    }

    private func context(_ before: String, _ gate: YapSilentGate? = nil, selection: Bool = false, start: Bool = true) -> YapSilentContext {
        YapSilentContext(before: before, startsAtFieldStart: start, hasSelection: selection, gate: gate ?? self.gate())
    }

    /// The whole text after a flick up on Space. `nil` when it is a space.
    private func flick(_ before: String, _ gate: YapSilentGate? = nil, decoder: YapShorthandDecoder = .init()) -> String? {
        guard let edit = decoder.expansion(in: context(before, gate)) else { return nil }
        XCTAssertTrue(before.hasSuffix(edit.replaced))
        return before.dropLast(edit.replaced.count) + edit.inserted
    }

    // MARK: - Writing it out

    func testSentencesAreWrittenOut() {
        for (typed, wanted) in [
            ("cn u snd th rprt", "Can you send the report"),
            ("Cn u hlp?", "Can you help?"),
            ("c u tmrw", "See you tomorrow"),
            ("whr r u", "Where are you"),
            ("can u b thr at 5?", "can you be there at 5?"),
            ("jst gt bck frm wrk", "Just got back from work"),
            ("dnt frgt th mtg", "Don't forget the meeting"),
            ("The plan. cn u snd it", "The plan. Can you send it"),
            ("Hi.\ncn u cm", "Hi.\nCan you come"),
            ("i dont know", "I don't know"),
            ("ill nt b thr", "I'll not be there"),
            ("he ws ill tdy", "he was ill today"),
            ("(cn u cm)", "(Can you come)"),
            ("cn u  snd it ", "Can you  send it ")
        ] { XCTAssertEqual(flick(typed), wanted, typed) }
    }

    func testWithNothingShortItIsASpace() {
        for typed in [
            "", " ", "See you tomorrow", "i am here", "she is ill", "ill again", "hello there", "lol ok", "btw idk", "THX", "NYC", "Mr", "sana kal", "meet at 5 pm",
            "it took 3 hr", "plan b", "kubernetes", "https://a.co/cn", "me@th.co", "@th", "#cn", "x2", "12 34", "🙂", "my gym", "нт"
        ] { XCTAssertNil(flick(typed), typed) }
        XCTAssertNil(YapShorthandDecoder().expansion(in: context("cn u", selection: true)))
        XCTAssertNil(flick("cn u", gate(sensitive: true)), "nothing in a private field")
        XCTAssertNil(flick("cn u", gate { $0.expand = false }))
        XCTAssertNil(flick("cn u", gate { $0.stubs = false; $0.telegraph = false }))
    }

    func testNamesAndCapitalsStay() {
        XCTAssertEqual(flick("tlk to Rj abt NYC thx"), "Talk to Rj about NYC thanks")
        XCTAssertNil(flick("ask Jn"))
    }

    func testEachSwitchIsItsOwn() {
        XCTAssertEqual(flick("tm rprt", gate { $0.telegraph = false }), "Tomorrow rprt")
        XCTAssertEqual(flick("mtg rprt", gate { $0.stubs = false }), "mtg report")
    }

    func testAContactIsAWordToo() {
        let decoder = YapShorthandDecoder(terms: ["Srinivas"])
        let edit = decoder.expansion(in: context("cll srnvs"))
        XCTAssertEqual(edit?.inserted, "Call Srinivas")
        XCTAssertEqual(edit?.chips.map(\.kind), [.name])
        XCTAssertNil(flick("ask srinivas", decoder: decoder), "written in full")
    }

    func testOnlyWhatChangesIsReplaced() {
        let edit = YapShorthandDecoder().expansion(in: context("Please snd it"))
        XCTAssertEqual(edit?.replaced, "snd it")
        XCTAssertEqual(edit?.inserted, "send it")
        XCTAssertEqual(edit?.words.map(\.isAdded), [true, false])
    }

    func testFirstLettersAreOffUnlessAskedFor() {
        XCTAssertNil(flick("q z tomorrow"))
        let on = gate { $0.initials = true }
        let edit = YapShorthandDecoder().expansion(in: context("i w b l tomorrow", on))
        let words = edit?.inserted.split(separator: " ").map(String.init) ?? []
        XCTAssertEqual(words.count, 4 + (edit?.replaced.hasPrefix("i") == true ? 1 : 0))
        XCTAssertEqual(words.last, "tomorrow", "the word that was swiped stays")
        XCTAssertTrue(edit?.words.contains { $0.confidence < YapSilentDecoding.doubtfulConfidence } == true, "one letter is a guess")
        XCTAssertFalse(edit?.doubts.isEmpty ?? true)
        XCTAssertEqual(flick("u r late", on), "You are late")
    }

    /// Typed without its vowels, most of a sentence has to come back. These are not the sentences
    /// the costs were chosen by.
    func testAccuracyWithoutVowels() {
        let sentences = [
            "Could you pick up some milk on the way home", "What do you think about the new design",
            "I do not want to go to the gym today", "Please review the document and send it back", "We should book the hotel this week",
            "Did they fix the problem with the website", "I will call the bank in the morning", "There is a problem with my computer",
            "Is there anything else you need from the store", "Tell him I said happy birthday", "We are running out of time",
            "How much does the ticket cost", "I left my phone in the office", "Can you help me move the table", "He never answers my calls",
            "They have not paid the rent yet", "Would you like to watch a movie with us"
        ]
        var right = 0, all = 0
        for sentence in sentences {
            let words = sentence.lowercased().split(separator: " ").map(String.init)
            let typed = words.map { word in
                word == "you" ? "u" : word.count < 3 ? word : word.prefix(1) + word.dropFirst().filter { !"aeiou".contains($0) }
            }.joined(separator: " ")
            let read = YapShorthandDecoder().decode(YapSentenceLattice(text: typed), in: context(typed))?.words.map { $0.text.lowercased() }
            right += zip(words, read ?? []).filter { $0 == $1 }.count
            all += words.count
        }
        XCTAssertGreaterThan(Double(right) / Double(all), 0.92, "\(right) of \(all)")
    }

    func testAnotherLanesReadingsAreDecidedWithTheRest() {
        let lattice = YapSentenceLattice(tokens: [
            YapSilentToken(typed: "thsnk", trailing: " ", readings: [
                .init("thank", kind: .spelling, cost: 0.4), .init("think", kind: .spelling, cost: 0.4), .init("thsnk", kind: .asTyped, cost: 6)
            ]),
            YapSilentToken(typed: "you")
        ])
        let burst = gate { $0.expand = false; $0.burst = true }
        let read = YapShorthandDecoder().decode(lattice, in: context("", burst))
        XCTAssertEqual(read?.text, "Thank you", "Shorthand may be off")
        XCTAssertNil(YapShorthandDecoder().decode(YapSentenceLattice(tokens: []), in: context("")))
    }

    // MARK: - Privacy Lock

    /// On, or when nobody can tell, which the gate has as on.
    func testUnderPrivacyLockNothingIsWrittenOutOrProtected() throws {
        var book = YapStubBook()
        try book.set("adr", to: "Main Street")
        let decoder = YapShorthandDecoder(book: book, terms: ["Srinivas"])
        let all: (inout YapSilentTypingConfig) -> Void = { $0 = YapSilentTypingConfig().switched(on: true); $0.initials = true }
        for typed in ["cn u snd th rprt", "tm", "adr", "cll srnvs", "i w b l tomorrow"] {
            XCTAssertNotNil(flick(typed, gate(all), decoder: decoder), typed)
            XCTAssertNil(flick(typed, gate(all, locked: true), decoder: decoder), typed)
            XCTAssertNil(decoder.decode(YapSentenceLattice(text: typed), in: context(typed, gate(all, locked: true))), typed)
        }
        XCTAssertNotNil(YapShorthandTokenGuard(gate: gate(all), book: book))
        XCTAssertNil(YapShorthandTokenGuard(gate: gate(all, locked: true), book: book))
    }

    /// Asked directly, and with what another lane has read already: that is no way round the lock.
    func testUnderPrivacyLockAnotherLanesReadingsAreNotTakenEither() {
        let decoder = YapShorthandDecoder(), burst: (inout YapSilentTypingConfig) -> Void = { $0.burst = true }
        // Past the most there may be, the words before the end are read by another way.
        for count in [1, 2, most, most + 30] {
            let lattice = YapSentenceLattice(tokens: (0..<count).map { index in
                YapSilentToken(typed: "thsnk", trailing: index == count - 1 ? "" : " ", readings: [
                    .init("thank", kind: .spelling, cost: 0), .init("thsnk", kind: .asTyped, cost: 6)
                ])
            })
            XCTAssertEqual(decoder.decode(lattice, in: context("", gate(burst)))?.words.count, count)
            XCTAssertNil(decoder.decode(lattice, in: context("", gate(burst, locked: true))), "\(count)")
        }
    }

    // MARK: - Long text

    private var most: Int { YapShorthandDecoder.maximumTokens }

    func testOnlyTheEndOfALongSentenceIsRead() throws {
        XCTAssertEqual(YapShorthandDecoder.end(of: "  cn  u "), "  cn  u ")
        XCTAssertEqual(YapShorthandDecoder.end(of: ""), "")
        let all = (0..<200).map { "w\($0)" }
        XCTAssertEqual(YapShorthandDecoder.end(of: all.joined(separator: " ") + " "), " " + all.suffix(most).joined(separator: " ") + " ")

        for count in [most - 1, most, most + 1, most + 40, 5 * most] {
            let typed = String(repeating: "rprt ", count: count - 1) + "tm"
            let edit = try XCTUnwrap(YapShorthandDecoder().expansion(in: context(typed)))
            XCTAssertLessThanOrEqual(edit.words.count, most)
            XCTAssertTrue(typed.hasSuffix(edit.replaced), "\(count)")
            let after = typed.dropLast(edit.replaced.count) + edit.inserted
            XCTAssertTrue(after.hasSuffix(" report tomorrow"))
            XCTAssertEqual(after.split(separator: " ").count, count)
            XCTAssertEqual(after.hasPrefix("Report report "), count <= most, "what is before the end stays as it is: \(count)")
            XCTAssertFalse(after.dropFirst().contains("Report"), "the end begins no sentence")
        }
    }

    func testALongLatticeOfAnotherLaneIsReadToTheEnd() throws {
        let tokens = (0..<most + 30).map { index in
            YapSilentToken(typed: "thsnk", trailing: index == most + 29 ? "" : " ", readings: [
                .init("think", kind: .spelling, cost: 0.4), .init("thsnk", kind: .asTyped, cost: 6)
            ])
        }
        let read = try XCTUnwrap(YapShorthandDecoder().decode(YapSentenceLattice(tokens: tokens), in: context("")))
        XCTAssertEqual(read.words.count, tokens.count)
        XCTAssertEqual(read.words.compactMap(\.typed).count, tokens.count)
        XCTAssertEqual(read.text.lowercased(), Array(repeating: "think", count: tokens.count).joined(separator: " "))
    }

    /// What is said of each word is kept for the words asked about last, and not a whole sentence's.
    func testTheHabitsOfAWholeSentenceAreNotKept() {
        var habits = YapShorthandContext()
        for match in YapSkeletonIndex.english.commonest.values.joined() { _ = habits.bonus(for: "the", after: match.word) }
        XCTAssertLessThanOrEqual(habits.keptCount, YapShorthandContext.maximumKept)
    }

    /// As many readings of as many words as there may be.
    func testTheMostThereCanBeIsReadInTime() {
        let typed = String(repeating: "t w s c b ", count: 100), on = gate { $0.initials = true }
        _ = flick(typed, on)
        // This thread's own time: a Mac that is busy with something else says nothing about it.
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        XCTAssertNotNil(flick(typed, on))
        XCTAssertLessThan(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1e9, 2)
    }

    func testTheWordsAreReadFromSeveralThreadsAtOnce() {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var all: [[Character: [YapSkeletonIndex.Match]]] = []
        }
        // A new one each time: what is made on first use is made by whoever is first.
        for _ in 0..<8 {
            let index = YapSkeletonIndex(source: "the they report rapport can't send sand Monday"), seen = Seen()
            DispatchQueue.concurrentPerform(iterations: 64) { place in
                let commonest = index.commonest
                XCTAssertTrue(index.matches(for: "rprt").contains { $0.word == "report" })
                XCTAssertEqual(index.entry(for: "send")?.word, "send")
                if place % 8 == 0 { seen.lock.withLock { seen.all.append(commonest) } }
            }
            XCTAssertEqual(seen.all.count, 8)
            XCTAssertTrue(seen.all.allSatisfy { $0 == seen.all[0] && $0["r"]?.count == 2 })
        }
        let context = context("cn u snd th rprt", gate { $0.initials = true })
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            XCTAssertEqual(YapShorthandDecoder().expansion(in: context)?.inserted, "Can you send the report")
        }
    }

    // MARK: - Safety chips

    func testGuessesThatChangeTheMeaningArePointedOut() throws {
        let edit = try XCTUnwrap(YapShorthandDecoder().expansion(in: context("i cnt mk it tm")))
        XCTAssertEqual(edit.inserted, "I can't make it tomorrow")
        XCTAssertEqual(edit.chips.map(\.kind), [.negation, .time])
        XCTAssertEqual(edit.chips.map(\.word), ["can't", "tomorrow"])
        XCTAssertEqual(edit.chips.map { $0.alternates.last }, ["cnt", "tm"], "what was typed is always among them")
        for chip in edit.chips {
            XCTAssertTrue(edit.doubts.contains { $0.word == chip.word && $0.reason == .shorthand })
        }
        let off = try XCTUnwrap(YapShorthandDecoder().expansion(in: context("i cnt mk it tm", gate { $0.safetyChips = false })))
        XCTAssertTrue(off.chips.isEmpty)
        XCTAssertEqual(off.inserted, edit.inserted)
        // What the user typed themselves is no guess.
        XCTAssertEqual(YapShorthandDecoder().expansion(in: context("not tomorrow plz"))?.chips, [])
    }

    func testAnotherWordForAChip() throws {
        let edit = try XCTUnwrap(YapShorthandDecoder().expansion(in: context("i cnt mk it tm.")))
        let time = edit.chips[1]
        let typed = try XCTUnwrap(edit.choosing("tm", for: time))
        XCTAssertEqual(typed.inserted, "I can't make it tm.")
        XCTAssertEqual(typed.replaced, edit.replaced)
        XCTAssertEqual(typed.chips[1].alternates.last, "tomorrow", "it goes round")
        XCTAssertFalse(typed.doubts.contains { $0.word == "tomorrow" })
        XCTAssertEqual(typed.choosing("tomorrow", for: typed.chips[1])?.inserted, edit.inserted)
        XCTAssertNil(edit.choosing("never", for: time), "only what the chip has")
    }

    // MARK: - In the text, and back out

    func testOneDeleteBringsBackExactlyWhatWasTyped() throws {
        for typed in ["cn u snd th rprt", "Hey.  cn u  cll jhn? ", "ok\nwhr r u"] {
            let keyboard = TypingHarness(text: typed), coordinator = keyboard.coordinator
            coordinator.tracksFaultLines = true
            let edit = try XCTUnwrap(YapShorthandDecoder().expansion(in: context(typed)))
            XCTAssertTrue(coordinator.handleSilentEdit(edit, now: 200).contains(.suggestionAccepted))
            XCTAssertEqual(keyboard.text, typed.dropLast(edit.replaced.count) + edit.inserted)
            XCTAssertEqual(coordinator.faultLines.candidates.count, edit.doubts.count)
            coordinator.handleBackspaceDown(now: 201)
            coordinator.handleBackspaceUp(now: 201.05)
            XCTAssertEqual(keyboard.text, typed)
        }
    }

    func testAutocorrectLeavesShortFormsAlone() throws {
        let words = try XCTUnwrap(YapShorthandTokenGuard(gate: gate(), book: YapStubBook()))
        for word in ["cn", "Th", "rprt", "tm", "thx", "ur"] { XCTAssertTrue(words.protects(word), word) }
        for word in ["teh", "my", "why", "tv", "hmm", "report", "b2", "s", ""] { XCTAssertFalse(words.protects(word), word) }
        XCTAssertNil(YapShorthandTokenGuard(gate: gate { $0.expand = false }, book: YapStubBook()))
        XCTAssertNil(YapShorthandTokenGuard(gate: gate(sensitive: true), book: YapStubBook()))

        func typed(_ text: String, guarded: Bool) -> String {
            let keyboard = TypingHarness()
            if guarded { keyboard.coordinator.tokenGuard = words }
            keyboard.type(text)
            return keyboard.text
        }
        XCTAssertEqual(typed("so wprld teh ", guarded: false), "So world the ")
        XCTAssertEqual(typed("so wprld teh ", guarded: true), "So wprld the ")
    }

    // MARK: - The words

    func testTheIndexIsSmallAndFindsEveryWord() {
        let index = YapSkeletonIndex.english
        XCTAssertLessThan(index.byteCount, 260_000)
        XCTAssertEqual(index.count, YapGlideWordList.wordCount)
        for word in ["report", "I'm", "Monday", "deserter", "the"] { XCTAssertEqual(index.entry(for: word)?.word, word) }
        XCTAssertNil(index.entry(for: "rprt"))
        XCTAssertTrue(index.matches(for: "rprt").contains { $0.word == "report" && $0.dropped == 2 })
        XCTAssertFalse(index.matches(for: "reprt").contains { $0.word == "rapport" }, "a vowel that was typed is in the word")
        XCTAssertTrue(index.matches(for: "").isEmpty)
        XCTAssertTrue(index.matches(for: String(repeating: "b", count: 90)).isEmpty)
        for (short, texts) in YapStubTable.all {
            XCTAssertFalse(texts.isEmpty)
            XCTAssertFalse(YapStubTable.keptAsTyped.contains(short), short)
        }
    }

    func testNobodyFindsACoarseWordTheyDidNotType() {
        for typed in ["sht", "fck", "dck", "btch"] {
            let read = YapShorthandDecoder().decode(YapSentenceLattice(text: typed), in: context(typed))
            for word in read?.words ?? [] {
                XCTAssertFalse(([word.text] + word.alternates).contains(where: YapShorthandSafety.isCoarse), typed)
            }
        }
    }

    func testALongTextIsReadAtOnce() {
        let long = String(repeating: "cn u snd th rprt ", count: 400)
        let started = Date()
        XCTAssertNotNil(YapShorthandDecoder(terms: (0..<5_000).map { "Name\($0)" }).expansion(in: context(long)))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    /// Nothing that was typed is in what these print.
    func testNothingTypedIsPrinted() throws {
        let edit = try XCTUnwrap(YapShorthandDecoder().expansion(in: context("cn u snd th rprt")))
        var book = YapStubBook()
        try book.set("zq", to: "secret place")
        let gist = try XCTUnwrap(YapGist(in: context("secret one\nsecret two", gate { $0.gist = true })))
        let words = try XCTUnwrap(YapShorthandTokenGuard(gate: gate(), book: book)), decoder = YapShorthandDecoder(book: book, terms: ["secret"])
        XCTAssertFalse("\(words)".contains("zq"))
        for text in ["\(edit)", "\(decoder)", "\(book)", "\(book.own)", "\(gist)", "\(YapStubBook.Lesson(words: edit.words))", String(reflecting: book)] {
            for word in ["report", "secret", "send"] { XCTAssertFalse(text.contains(word), text) }
        }
    }
}
