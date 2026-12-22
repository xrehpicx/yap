import XCTest
@testable import YapCore

final class YapKeyboardVoiceMagicTests: XCTestCase {
    private var folder: URL!
    private let now = Date(timeIntervalSince1970: 1_766_000_000)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("voice-magic-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Punch-In

    private let pier = "Let's meet Tuesday at five by the pier."

    private func punch(_ context: String, _ patch: String, names: [String] = []) -> YapPunchInEdit? {
        YapPunchInEngine.edit(
            documentContextBeforeInput: context, spokenPatch: patch, isPrivacyLocked: false, isSensitiveField: false,
            knownNames: names
        )
    }

    private func apply(_ edit: YapPunchInEdit, to bridge: YapInMemoryTextBridge) {
        for _ in 0..<edit.deleteBackwardCount { bridge.deleteBackward() }
        bridge.insertText(edit.replacementText)
    }

    private func result(_ context: String, _ patch: String, names: [String] = []) throws -> String {
        let bridge = YapInMemoryTextBridge()
        bridge.setText(context)
        apply(try XCTUnwrap(punch(context, patch, names: names), patch), to: bridge)
        return bridge.text
    }

    func testPunchInChangesOnlyTheWordThatDiffers() throws {
        let edit = try XCTUnwrap(punch(pier, "Thursday at five"))
        XCTAssertEqual(edit.changedOriginalSpan, YapVoiceTextSpan(text: "Tuesday", offset: 11))
        XCTAssertEqual(edit.changedNewSpan, YapVoiceTextSpan(text: "Thursday", offset: 11))
        XCTAssertEqual(edit.deleteBackwardCount, "Tuesday at five by the pier.".count)
        XCTAssertEqual(edit.replacementText, "Thursday at five by the pier.")
        XCTAssertEqual(edit.undoRestoreText, "Tuesday at five by the pier.")
        XCTAssertGreaterThanOrEqual(edit.confidence, 0.8)
        XCTAssertFalse(edit.requiresConfirmation)
        XCTAssertEqual(try result(pier, "Thursday at five"), "Let's meet Thursday at five by the pier.")
    }

    func testPunchInUndoPutsTheTextBack() throws {
        let edit = try XCTUnwrap(punch(pier, "Thursday at five"))
        let bridge = YapInMemoryTextBridge()
        bridge.setText(pier)
        XCTAssertTrue(edit.canApply(to: bridge.documentContextBeforeInput))
        apply(edit, to: bridge)
        XCTAssertTrue(edit.canUndo(in: bridge.documentContextBeforeInput))
        XCTAssertFalse(edit.canApply(to: bridge.documentContextBeforeInput))
        for _ in 0..<edit.undoDeleteBackwardCount { bridge.deleteBackward() }
        bridge.insertText(edit.undoRestoreText)
        XCTAssertEqual(bridge.text, pier)
        XCTAssertFalse(edit.canApply(to: pier + " Bye"), "typed since")
    }

    func testPunchInKeepsCapitalsAndPunctuation() throws {
        XCTAssertEqual(try result("Tuesday at five works.", "thursday at five."), "Thursday at five works.")
        XCTAssertEqual(try result("See you Tuesday, at five!", "Thursday at five"), "See you Thursday, at five!")
        XCTAssertEqual(try result(pier, "Tuesday at six."), "Let's meet Tuesday at six by the pier.")
        // The recognizer writes the number its own way; the one in the text stays.
        XCTAssertEqual(try result(pier, "Thursday at 5"), "Let's meet Thursday at five by the pier.")
        // A phrase's first capital is not the word's.
        XCTAssertEqual(try result("I will bring the red car home", "Blue car home"), "I will bring the blue car home")
        XCTAssertEqual(try result("lunch with bob at the pier", "Siobhan at the pier", names: ["Siobhan Murphy"]),
                       "lunch with Siobhan at the pier")
        XCTAssertEqual(try result("👩‍👩‍👧 café Tuesday at five 🎉", "Thursday at five"), "👩‍👩‍👧 café Thursday at five 🎉")
    }

    func testPunchInAddsAndRemovesWordsButAsksFirst() throws {
        let added = try XCTUnwrap(punch("Let's meet Tuesday at five.", "Tuesday morning at five"))
        XCTAssertTrue(added.requiresConfirmation)
        XCTAssertEqual(added.changedOriginalSpan.text, "")
        XCTAssertEqual(try result("Let's meet Tuesday at five.", "Tuesday morning at five"), "Let's meet Tuesday morning at five.")

        let removed = try XCTUnwrap(punch(pier, "let's meet at five"))
        XCTAssertTrue(removed.requiresConfirmation)
        XCTAssertEqual(try result(pier, "let's meet at five"), "Let's meet at five by the pier.")
    }

    func testPunchInAsksWhenThePhraseFitsTwice() throws {
        let twice = "Call Ana Tuesday at five. Call Bob Tuesday at five."
        let edit = try XCTUnwrap(punch(twice, "Thursday at five"))
        XCTAssertTrue(edit.requiresConfirmation)
        XCTAssertLessThan(edit.confidence, 0.8)
        // The later one is offered.
        XCTAssertEqual(try result(twice, "Thursday at five"), "Call Ana Tuesday at five. Call Bob Thursday at five.")
    }

    func testPunchInAsksWhenLittleHoldsItInPlace() throws {
        XCTAssertEqual(punch(pier, "Thursday")?.requiresConfirmation, true)
        XCTAssertEqual(try result(pier, "Thursday"), "Let's meet Thursday at five by the pier.")
        XCTAssertEqual(punch(pier, "by the station")?.requiresConfirmation, true)
        XCTAssertEqual(try result(pier, "by the station"), "Let's meet Tuesday at five by the station.")
        // Said the same way and spelled another: only the spelling can be meant.
        let respelled = try XCTUnwrap(punch("dinner with Shivon at five", "Siobhan at five"))
        XCTAssertTrue(respelled.requiresConfirmation)
        XCTAssertEqual(respelled.changedNewSpan.text, "Siobhan")
    }

    func testPunchInAsksWhenTheContextIsTruncated() {
        let edit = YapPunchInEngine.edit(
            documentContextBeforeInput: pier, spokenPatch: "Thursday at five", isPrivacyLocked: false,
            isSensitiveField: false, isContextTruncated: true
        )
        XCTAssertEqual(edit?.requiresConfirmation, true)
        XCTAssertEqual(edit?.changedNewSpan.text, "Thursday")
    }

    func testPunchInHearsACorrectionCue() throws {
        XCTAssertEqual(try result(pier, "No, Thursday at five"), "Let's meet Thursday at five by the pier.")
        XCTAssertEqual(try result(pier, "I mean Thursday at five"), "Let's meet Thursday at five by the pier.")
    }

    func testPunchInLeavesOrdinaryDictationAlone() {
        XCTAssertNil(punch(pier, "bring some warm jackets"))
        XCTAssertNil(punch(pier, "Tuesday at five"), "nothing would change")
        XCTAssertNil(punch(pier, ""))
        XCTAssertNil(punch("", "Thursday at five"))
        XCTAssertNil(punch("...", "Thursday at five"))
    }

    func testPunchInRefusesUnderPrivacyLockAndInASensitiveField() {
        // With and without a cue, which is lined up on its own.
        for patch in ["Thursday at five", "No, Thursday at five"] {
            func edit(locked: Bool, sensitive: Bool) -> YapPunchInEdit? {
                YapPunchInEngine.edit(
                    documentContextBeforeInput: pier, spokenPatch: patch, isPrivacyLocked: locked, isSensitiveField: sensitive
                )
            }
            XCTAssertNil(edit(locked: true, sensitive: false), patch)
            XCTAssertNil(edit(locked: false, sensitive: true), patch)
            XCTAssertNil(edit(locked: true, sensitive: true), patch)
            XCTAssertEqual(edit(locked: false, sensitive: false)?.changedNewSpan.text, "Thursday", patch)
        }
    }

    func testPunchInLeavesAWordTheCursorIsInsideOf() {
        let edit = YapPunchInEngine.edit(
            documentContextBeforeInput: "meet at five Tues", spokenPatch: "Thursday", isPrivacyLocked: false,
            isSensitiveField: false, documentContextAfterInput: "day"
        )
        XCTAssertNil(edit)
    }

    /// Whatever is said over whatever text, what it deletes is there and undo restores it.
    func testPunchInPlansAlwaysFitTheirContext() {
        let contexts = [
            pier, "One. Two three four.\nFive six", "the the the the", "  spaced   out words  ", "no no no yes no",
            "Bob — call me (Tuesday) at \"five\"…", "पांच बजे मिलते हैं", String(repeating: "meet Tuesday at five ", count: 80)
        ]
        let patches = [
            "Thursday at five", "the the", "three five four", "no yes", "call me Friday at six", "meet at", "yes no no",
            "Two four", "called you tuesday add five", "पांच बजे", "a b c d e f g h"
        ]
        for context in contexts {
            for patch in patches {
                guard let edit = punch(context, patch) else { continue }
                XCTAssertTrue(edit.canApply(to: context), "\(context) + \(patch)")
                XCTAssertEqual(edit.deleteBackwardCount, edit.undoRestoreText.count)
                XCTAssertTrue((0...1).contains(edit.confidence))
                let bridge = YapInMemoryTextBridge()
                bridge.setText(context)
                apply(edit, to: bridge)
                XCTAssertNotEqual(bridge.text, context)
                XCTAssertTrue(String(bridge.text.dropFirst(edit.changedNewSpan.offset)).hasPrefix(edit.changedNewSpan.text)
                              || edit.changedNewSpan.text.isEmpty)
                for _ in 0..<edit.undoDeleteBackwardCount { bridge.deleteBackward() }
                bridge.insertText(edit.undoRestoreText)
                XCTAssertEqual(bridge.text, context, patch)
            }
        }
    }

    // MARK: - Duet

    /// Words of 0.3 s with 0.1 s between them, the first at 100 s.
    private func tokens(_ text: String, from start: TimeInterval = 100, confidence: Double = 0.95) -> [YapTimedSpeechToken] {
        text.split(separator: " ").enumerated().map { index, word in
            let begins = start + Double(index) * 0.4
            return YapTimedSpeechToken(text: String(word), startUptime: begins, endUptime: begins + 0.3, confidence: confidence)
        }
    }

    private func merge(_ tokens: [YapTimedSpeechToken], _ events: [YapDuetTapEvent], names: [String] = []) -> YapDuetMergeResult {
        YapDuetStreamMerger(lexiconNames: names).merge(tokens: tokens, events: events)
    }

    func testDuetPutsALiteralRunWhereItWasTyped() {
        let spoken = tokens("send it to") + tokens("before Friday", from: 103)
        let merged = merge(spoken, [YapDuetTapEvent(.literalRun("GX-4417"), at: 101.6)])
        XCTAssertEqual(merged.text, "send it to GX-4417 before Friday")
        XCTAssertEqual(merged.pieces.map(\.source).filter { $0 == .literal }.count, 1)
        XCTAssertEqual(merged.spokenTokens, spoken)
        XCTAssertTrue(merged.unresolvedEvents.isEmpty)
        // Not a letter of it is changed, not even at the start of a sentence.
        XCTAssertEqual(
            merge(tokens("done"), [.init(.punctuation("."), at: 100.31), .init(.literalRun("gx-4417"), at: 100.5)]).text,
            "done. gx-4417"
        )
    }

    func testDuetPunctuatesInMidSpeech() {
        let spoken = tokens("yes I can are you sure see you there")
        // Words start at 100, 100.4, 100.8, 101.2, 101.6, 102, 102.4, 102.8, 103.2.
        let merged = merge(spoken, [
            .init(.punctuation("\n"), at: 103.6),
            .init(.punctuation(","), at: 100.35),
            // Late: the next word has just begun.
            .init(.punctuation("."), at: 101.25),
            // Early: the word is nearly over.
            .init(.punctuation("?"), at: 102.25)
        ])
        XCTAssertEqual(merged.text, "yes, I can. Are you sure? See you there\n")
    }

    func testDuetToleranceDecidesHowLateATapMayBe() {
        let spoken = [
            YapTimedSpeechToken(text: "well", startUptime: 10, endUptime: 10.3),
            YapTimedSpeechToken(text: "unfortunately", startUptime: 10.3, endUptime: 11.5)
        ]
        XCTAssertEqual(merge(spoken, [.init(.punctuation(","), at: 10.6)]).text, "well, unfortunately")
        XCTAssertEqual(merge(spoken, [.init(.punctuation(","), at: 10.8)]).text, "well unfortunately,")
        let strict = YapDuetStreamMerger(toleranceWindow: 0.1)
        XCTAssertEqual(strict.merge(tokens: spoken, events: [.init(.punctuation(","), at: 10.6)]).text, "well unfortunately,")
    }

    func testDuetTapReplacesTheRecognizersOwnPunctuation() {
        XCTAssertEqual(merge(tokens("is it Friday."), [.init(.punctuation("?"), at: 101.12)]).text, "is it Friday?")
        XCTAssertEqual(merge(tokens("it is Friday."), [.init(.punctuation("\n"), at: 101.12)]).text, "it is Friday.\n")
    }

    func testDuetShiftCapitalizesTheWordBeingSaid() {
        XCTAssertEqual(merge(tokens("ask will about it"), [.init(.shiftCapitalize, at: 100.5)]).text, "ask Will about it")
        // Just ahead of the word.
        XCTAssertEqual(merge(tokens("ask will about it"), [.init(.shiftCapitalize, at: 100.36)]).text, "ask Will about it")
        let early = merge(tokens("ask will"), [.init(.shiftCapitalize, at: 105)])
        XCTAssertEqual(early.text, "ask will")
        XCTAssertEqual(early.unresolvedEvents, [YapDuetTapEvent(.shiftCapitalize, at: 105)])
    }

    func testDuetBackspaceDropsTheLastClause() {
        let spoken = tokens("see you Friday call me later")
        XCTAssertEqual(
            merge(spoken, [.init(.punctuation(","), at: 101.12), .init(.backspacePhrase, at: 102.4)]).text, "see you Friday,"
        )
        // What is said afterwards goes on from there.
        XCTAssertEqual(
            merge(spoken + tokens("bring cake", from: 103), [.init(.punctuation(","), at: 101.12), .init(.backspacePhrase, at: 102.4)]).text,
            "see you Friday, bring cake"
        )
        // A pause ends a clause as well.
        XCTAssertEqual(merge(tokens("see you Friday") + tokens("or not", from: 102.5), [.init(.backspacePhrase, at: 104)]).text, "see you Friday")
        // The recognizer's punctuation, and a literal among the words.
        XCTAssertEqual(
            merge(tokens("Hello. Send it to"), [.init(.literalRun("GX-4417"), at: 101.6), .init(.backspacePhrase, at: 102)]).text, "Hello."
        )
        XCTAssertEqual(merge(tokens("Send it") + tokens("call me", from: 102), [.init(.backspacePhrase, at: 101)]).text, "Call me")
        XCTAssertEqual(merge([], [.init(.backspacePhrase, at: 1)]).text, "")
    }

    func testDuetDoesNotDependOnTheOrderItIsGivenThingsIn() {
        let spoken = tokens("send it to Shivon before Friday or call me")
        let events: [YapDuetTapEvent] = [
            .init(.firstLetterHint("s"), at: 101.3), .init(.punctuation(","), at: 102.32), .init(.shiftCapitalize, at: 102.9),
            .init(.literalRun("GX-4417"), at: 101.55), .init(.punctuation("?"), at: 104)
        ]
        let merged = merge(spoken, events, names: ["Siobhan"])
        XCTAssertEqual(merged.text, "send it to Siobhan GX-4417 before Friday, or Call me?")
        XCTAssertEqual(merge(spoken.reversed(), events.reversed(), names: ["Siobhan"]), merged)
    }

    func testDuetTakesATapDeliveredTwiceOnce() {
        let spoken = tokens("send it to before Friday")
        let literal = YapDuetTapEvent(.literalRun("GX-4417"), at: 101.02)
        let comma = YapDuetTapEvent(.punctuation(","), at: 101.52)
        // Another tap at the same moment does not hide the repeat.
        XCTAssertEqual(merge(spoken, [literal, comma, literal, comma]).text, merge(spoken, [literal, comma]).text)
        XCTAssertEqual(merge(tokens("is it Friday"), [
            .init(.punctuation("?"), at: 101.12), .init(.literalRun("x"), at: 101.121), .init(.punctuation("?"), at: 101.125)
        ]).text, "is it Friday? x")
        // One clause is taken back, not two.
        let clauses = tokens("see you Friday") + tokens("or not", from: 102.5)
        let back = YapDuetTapEvent(.backspacePhrase, at: 104)
        XCTAssertEqual(merge(clauses, [back, back]).text, "see you Friday")
        let early = YapDuetTapEvent(.shiftCapitalize, at: 200)
        XCTAssertEqual(merge(spoken, [early, early]).unresolvedEvents, [early])

        // Tapped twice, or two different things at once, is not a repeat.
        XCTAssertEqual(merge(clauses, [back, .init(.backspacePhrase, at: 104.1)]).text, "")
        XCTAssertEqual(merge(tokens("no"), [.init(.punctuation("!"), at: 101), .init(.punctuation("!"), at: 101.08)]).pieces.count, 3)
        XCTAssertEqual(merge([], [.init(.literalRun("A1"), at: 1), .init(.literalRun("B2"), at: 1)]).text, "A1 B2")
    }

    func testDuetTakesAWordDeliveredTwiceOnce() {
        let spoken = tokens("send it to Priya")
        XCTAssertEqual(merge(spoken + spoken, []), merge(spoken, []))

        // The surer of two, with what either thought it might be, whichever came first.
        var guess = spoken[3]
        guess.text = "priya."
        guess.confidence = 0.4
        guess.startUptime += 0.004
        guess.alternates = ["Pria"]
        for words in [spoken + [guess], [guess] + spoken] {
            let merged = merge(words, [])
            XCTAssertEqual(merged.text, "send it to Priya")
            XCTAssertEqual(merged.spokenTokens.last?.alternates, ["Pria"])
        }
        // As sure of both: still the same text either way round.
        guess.confidence = spoken[3].confidence
        XCTAssertEqual(merge(spoken + [guess], []).text, merge([guess] + spoken, []).text)

        // Said twice, and another word over the same time, are not repeats.
        XCTAssertEqual(merge(tokens("no no it had had time"), []).text, "no no it had had time")
        var other = spoken[3]
        other.text = "Maya"
        XCTAssertEqual(merge(spoken + [other], []).spokenTokens.count, 5)
    }

    func testFirstLetterFindsTheContact() throws {
        let spoken = tokens("ask Shivon's brother", confidence: 0.6)
        let contacts = ["Siobhan Murphy", "Sharon", "Steven", "Priya"]
        let merged = merge(spoken, [.init(.firstLetterHint("S"), at: 100.5)], names: contacts)
        XCTAssertEqual(merged.text, "ask Siobhan's brother")
        XCTAssertEqual(merged.spokenTokens[1].alternates.first, "Shivon's")
        XCTAssertEqual(merge(tokens("Shivon"), [.init(.firstLetterHint("S"), at: 100.1)], names: contacts).text, "Siobhan")
        // The letter need not be the one the recognizer began with.
        XCTAssertEqual(merge(tokens("call Kathy."), [.init(.firstLetterHint("c"), at: 100.5)], names: ["Cathy"]).text, "call Cathy.")
    }

    func testFirstLetterLeavesTheWordWhenNoContactFits() {
        for names in [[], ["Priya", "Steven", "Sam", "Sharon"], ["Shivani", "Simon"]] {
            XCTAssertEqual(merge(tokens("ask Shivon now"), [.init(.firstLetterHint("S"), at: 100.5)], names: names).text, "ask Shivon now")
        }
        for word in ["send", "some", "so", "same", "said", "stop"] {
            let merged = merge(tokens(word), [.init(.firstLetterHint("S"), at: 100.1)], names: ["Sandy", "Simon", "Sue", "Siobhan", "Stephen"])
            XCTAssertEqual(merged.text, word)
        }
        // Siobhan is there, but it is not her letter.
        XCTAssertEqual(merge(tokens("ask Shivon now"), [.init(.firstLetterHint("M"), at: 100.5)], names: ["Siobhan"]).text, "ask Shivon now")
    }

    // MARK: - Phonetics

    func testPhoneticDistance() {
        XCTAssertEqual(YapPhoneticDistance.key(for: "Shivon"), YapPhoneticDistance.key(for: "Siobhan"))
        XCTAssertEqual(YapPhoneticDistance.distance("Priya", "priya"), 0)
        XCTAssertEqual(YapPhoneticDistance.similarity("", "Priya"), 0)
        for (first, second) in [("Jon", "John"), ("Steven", "Stephen"), ("Katherine", "Catherine"), ("Shivon", "Siobhan"), ("night", "nite")] {
            XCTAssertGreaterThan(YapPhoneticDistance.similarity(first, second), 0.88, "\(first) \(second)")
        }
        for (first, second) in [("Shivon", "Priya"), ("table", "Siobhan"), ("Tuesday", "pier")] {
            XCTAssertLessThan(YapPhoneticDistance.similarity(first, second), 0.5, "\(first) \(second)")
        }
        for (first, second) in [("Shivon", "Sharon"), ("knight", "Kate"), ("प्रिया", "प्रिय")] {
            XCTAssertEqual(
                YapPhoneticDistance.similarity(first, second), YapPhoneticDistance.similarity(second, first), accuracy: 1e-9
            )
        }
    }

    // MARK: - Second Hearing

    private let dictationID = UUID()

    private func evidence(_ engine: YapSecondHearingEngine) -> YapLastDictationEvidence {
        var spoken = tokens("dinner with Shivon at the pier")
        spoken[2].confidence = 0.4
        spoken[5].alternates = ["peer", "beer"]
        return engine.evidence(tokens: spoken, recordingStartUptime: 99.5, dictationID: dictationID, createdAt: now)
    }

    private func match(
        _ engine: YapSecondHearingEngine, _ before: String, _ after: String = "", offset: Int? = nil,
        locked: Bool = false, sensitive: Bool = false, at date: Date? = nil
    ) -> YapSecondHearingMatch? {
        engine.match(
            in: evidence(engine), documentContextBeforeInput: before, documentContextAfterInput: after, cursorOffset: offset,
            isPrivacyLocked: locked, isSensitiveField: sensitive, now: date ?? now
        )
    }

    func testSecondHearingOffersNamesTheRecognizerDidNot() throws {
        let engine = YapSecondHearingEngine(lexiconNames: ["Siobhan Murphy", "Priya"])
        let found = try XCTUnwrap(match(engine, "Hi! Dinner with Shiv", "on at the pier"))
        XCTAssertEqual(found.word, YapVoiceTextSpan(text: "Shivon", offset: 16))
        XCTAssertEqual(found.wordIndex, 2)
        XCTAssertTrue(found.isUncertain)
        XCTAssertEqual(found.runnerUps.first?.text, "Siobhan")
        XCTAssertEqual(found.runnerUps.first?.source, .lexicon)
        XCTAssertFalse(found.runnerUps.contains { $0.text == "Priya" })
    }

    func testSecondHearingFindsTheAudioOfAWord() throws {
        let found = try XCTUnwrap(match(YapSecondHearingEngine(), "dinner with Shivon", " at the pier"))
        let slice = try XCTUnwrap(found.audioSlice)
        XCTAssertEqual(slice.dictationID, dictationID)
        XCTAssertEqual(slice.startSec, 1.3, accuracy: 1e-6)
        XCTAssertEqual(slice.endSec, 1.6, accuracy: 1e-6)
        XCTAssertEqual(slice.padded(by: 2).startSec, 0)
        XCTAssertEqual(slice.padded(by: 2).endSec, 3.6, accuracy: 1e-6)
    }

    func testHearItRefusesTimesThatCannotBePlayed() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        func decode(_ start: String, _ end: String) throws -> YapHearItSlice {
            let json = #"{"dictationID":"\#(dictationID.uuidString)","startSec":\#(start),"endSec":\#(end)}"#
            return try decoder.decode(YapHearItSlice.self, from: Data(json.utf8))
        }
        for (start, end) in [
            (Double.nan, 1), (0, .nan), (.infinity, .infinity), (0, .infinity), (-.infinity, 1), (-0.1, 1), (-2, -1), (2, 1)
        ] {
            XCTAssertNil(YapHearItSlice(dictationID: dictationID, startSec: start, endSec: end), "\(start) \(end)")
            func json(_ value: Double) -> String { value.isFinite ? "\(value)" : "\"\(value)\"" }
            XCTAssertThrowsError(try decode(json(start), json(end)), "\(start) \(end)") { error in
                guard case DecodingError.dataCorrupted = error else { return XCTFail("\(error)") }
            }
        }
        let slice = try XCTUnwrap(YapHearItSlice(dictationID: dictationID, startSec: 1, endSec: 1.5))
        XCTAssertEqual(try decode("1", "1.5"), slice)
        XCTAssertEqual(try decoder.decode(YapHearItSlice.self, from: JSONEncoder().encode(slice)), slice)
        XCTAssertNotNil(YapHearItSlice(dictationID: dictationID, startSec: 0, endSec: 0))

        for padding in [-5, -0.3, 0, .nan, .infinity, -.infinity] {
            XCTAssertEqual(slice.padded(by: padding), slice, "\(padding)")
        }
        let most = try XCTUnwrap(YapHearItSlice(dictationID: dictationID, startSec: 1, endSec: .greatestFiniteMagnitude))
        for padded in [slice.padded(), slice.padded(by: 1e300), most.padded(by: .greatestFiniteMagnitude)] {
            XCTAssertTrue(padded.startSec >= 0 && padded.startSec <= padded.endSec && padded.endSec.isFinite)
        }
    }

    func testSecondHearingHasNoAudioForAWordWithoutATime() throws {
        let engine = YapSecondHearingEngine()
        for (start, end) in [(2.0, 1.0), (-1, 1), (.nan, 1), (0, .infinity)] {
            let words = evidence(engine).words.map { word in
                YapDictatedWord(token: word.token, startSec: start, endSec: end, runnerUps: word.runnerUps, isUncertain: word.isUncertain)
            }
            let found = try XCTUnwrap(engine.match(
                in: YapLastDictationEvidence(createdAt: now, words: words), documentContextBeforeInput: "dinner with Shivon at the pier",
                isPrivacyLocked: false, isSensitiveField: false, now: now
            ))
            XCTAssertNil(found.audioSlice, "\(start) \(end)")
            XCTAssertEqual(found.runnerUps.map(\.text), ["peer", "beer"])
        }
    }

    func testSecondHearingReplacesTheWordTheCaretIsIn() throws {
        let engine = YapSecondHearingEngine(lexiconNames: ["Siobhan"])
        let bridge = YapInMemoryTextBridge()
        bridge.setText("🎉 dinner with Shivon at the pier", cursorGraphemeOffset: 17)
        let found = try XCTUnwrap(match(engine, bridge.textBeforeCursor, bridge.textAfterCursor))
        let plan = found.replacement(with: "Siobhan")
        XCTAssertEqual(plan.deleteBackwardCount, 6)
        XCTAssertEqual(plan.restoreCursorUTF16, 0)
        carryOut(plan, on: bridge)
        XCTAssertEqual(bridge.text, "🎉 dinner with Siobhan at the pier")

        // It is known for what it was, and what it was can be had back.
        let again = try XCTUnwrap(match(engine, bridge.textBeforeCursor, bridge.textAfterCursor))
        XCTAssertEqual(again.wordIndex, 2)
        XCTAssertFalse(again.isUncertain)
        XCTAssertTrue(again.runnerUps.contains { $0.text == "Shivon" })
    }

    func testSecondHearingReplacesAWordBehindTheCursor() throws {
        let engine = YapSecondHearingEngine(lexiconNames: ["Siobhan"])
        let bridge = YapInMemoryTextBridge()
        bridge.setText("dinner with Shivon at the pier 🎉")
        let found = try XCTUnwrap(match(engine, bridge.textBeforeCursor, offset: 14))
        carryOut(found.replacement(with: "Siobhan"), on: bridge)
        XCTAssertEqual(bridge.text, "dinner with Siobhan at the pier 🎉")
        XCTAssertEqual(bridge.textAfterCursor, "")
    }

    private func carryOut(_ plan: YapSecondHearingReplacement, on bridge: YapInMemoryTextBridge) {
        if plan.moveCursorUTF16 != 0 { bridge.adjustTextPosition(byCharacterOffset: plan.moveCursorUTF16) }
        XCTAssertTrue(bridge.textBeforeCursor.hasSuffix(plan.undoRestoreText))
        for _ in 0..<plan.deleteBackwardCount { bridge.deleteBackward() }
        bridge.insertText(plan.insertText)
        if plan.restoreCursorUTF16 != 0 { bridge.adjustTextPosition(byCharacterOffset: plan.restoreCursorUTF16) }
    }

    func testSecondHearingRanksTheRecognizersGuesses() throws {
        let found = try XCTUnwrap(match(YapSecondHearingEngine(), "dinner with Shivon at the pier."))
        XCTAssertEqual(found.word.text, "pier")
        XCTAssertFalse(found.isUncertain)
        XCTAssertEqual(found.runnerUps.map(\.text), ["peer", "beer"])
        XCTAssertGreaterThan(found.runnerUps[0].score, found.runnerUps[1].score)
        // A name the recognizer thought of too is ahead of one it did not.
        let both = YapSecondHearingEngine(lexiconNames: ["Siobhan"]).runnerUps(
            for: YapTimedSpeechToken(text: "Shivon", startUptime: 0, endUptime: 1, confidence: 0.3, alternates: ["Chevron", "siobhan"])
        )
        XCTAssertEqual(both.map(\.text), ["Siobhan", "Chevron"])
    }

    func testSecondHearingKnowsWhichOfTwoTheSameWordIs() throws {
        let engine = YapSecondHearingEngine()
        let evidence = engine.evidence(
            tokens: tokens("the pier near the park"), recordingStartUptime: 100, dictationID: dictationID, createdAt: now
        )
        func place(_ before: String, _ after: String) -> Int? {
            engine.match(
                in: evidence, documentContextBeforeInput: before, documentContextAfterInput: after,
                isPrivacyLocked: false, isSensitiveField: false, now: now
            )?.wordIndex
        }
        XCTAssertEqual(place("the", " pier near the park"), 0)
        XCTAssertEqual(place("the pier near the", " park"), 3)
        // Not dictated: only the word is the same.
        XCTAssertNil(place("over the", " moon it went. the pier near the park"))
        XCTAssertNil(place("the pier near the park ", ""), "on no word")
        XCTAssertNil(place("", ""))
    }

    func testSecondHearingFlagsUncertainWords() {
        let engine = YapSecondHearingEngine(lexiconNames: ["Siobhan"])
        func flagged(locked: Bool = false, sensitive: Bool = false) -> [YapVoiceTextSpan] {
            engine.uncertainWords(
                in: evidence(engine), documentContextBeforeInput: "Dinner with Shivon at the pier",
                isPrivacyLocked: locked, isSensitiveField: sensitive, now: now
            ).map(\.word)
        }
        XCTAssertEqual(flagged(), [YapVoiceTextSpan(text: "Shivon", offset: 12)])
        XCTAssertEqual(flagged(locked: true), [])
        XCTAssertEqual(flagged(sensitive: true), [])
    }

    func testSecondHearingIsBlankWhenLockedSensitiveOrExpired() {
        let engine = YapSecondHearingEngine(lexiconNames: ["Siobhan"])
        let text = "dinner with Shivon"
        XCTAssertNotNil(match(engine, text, at: now.addingTimeInterval(299)))
        XCTAssertNil(match(engine, text, at: now.addingTimeInterval(300)))
        XCTAssertNil(match(engine, text, at: now.addingTimeInterval(-60)), "dated in the future")
        XCTAssertNil(match(engine, text, locked: true))
        XCTAssertNil(match(engine, text, sensitive: true))
    }

    func testEvidenceIsKeptUntilItExpiresOrPrivacyLockComesOn() throws {
        let store = YapVoiceMagicStore<YapLastDictationEvidence>(containerURL: folder)
        let kept = evidence(YapSecondHearingEngine(lexiconNames: ["Siobhan"]))
        XCTAssertNil(store.load(isPrivacyLocked: false, now: now))
        XCTAssertTrue(store.save(kept, isPrivacyLocked: false, now: now))
        XCTAssertEqual(store.load(isPrivacyLocked: false, now: now), kept)

        XCTAssertNil(store.load(isPrivacyLocked: false, now: now.addingTimeInterval(301)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "expired")

        XCTAssertTrue(store.save(kept, isPrivacyLocked: false, now: now))
        XCTAssertNil(store.load(isPrivacyLocked: true, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "locked")

        XCTAssertTrue(store.save(kept, isPrivacyLocked: false, now: now))
        XCTAssertFalse(store.save(kept, isPrivacyLocked: true, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "saved while locked")

        XCTAssertTrue(store.save(kept, isPrivacyLocked: false, now: now))
        XCTAssertTrue(YapVoiceMagicStorage.clearAll(containerURL: folder))
        // The stamps stay, and there is nothing in them but that.
        let left = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(left.count, 3)
        for file in left {
            XCTAssertEqual(file.pathExtension, "stamp")
            XCTAssertNotNil(UUID(uuidString: try String(contentsOf: file, encoding: .utf8)))
        }
    }

    // MARK: - Clearing

    private func reachStore() -> YapVoiceMagicStore<YapReachSelectionPayload> { .init(containerURL: folder) }

    private var selection: YapReachSelectionPayload {
        YapReachSelectionPayload(text: "hello", sourceMacName: "Studio", capturedAt: now)
    }

    func testAClearedSnapshotStaysUnreadableWhenItsFileComesBack() throws {
        let store = reachStore()
        XCTAssertTrue(store.save(selection, isPrivacyLocked: false, now: now))
        let old = try Data(contentsOf: store.fileURL)
        XCTAssertTrue(YapVoiceMagicStorage.clearAll(containerURL: folder))

        // As a write that was under way when the lock came on would leave it.
        try old.write(to: store.fileURL)
        XCTAssertNil(store.load(isPrivacyLocked: false, now: now))
        XCTAssertTrue(store.clear())
        try old.write(to: store.fileURL)
        XCTAssertNil(store.load(isPrivacyLocked: false, now: now))

        // The next one is read as ever, and clearing one kind leaves the others.
        XCTAssertTrue(store.save(selection, isPrivacyLocked: false, now: now))
        XCTAssertTrue(YapVoiceMagicStore<YapLastDictationEvidence>(containerURL: folder).clear())
        XCTAssertEqual(store.load(isPrivacyLocked: false, now: now), selection)
    }

    func testNothingIsReadWithoutAGoodStamp() throws {
        let store = reachStore()
        for damaged in [Data(), Data("7".utf8), Data([0xFF, 0xFE])] {
            XCTAssertTrue(store.save(selection, isPrivacyLocked: false, now: now))
            let old = try Data(contentsOf: store.fileURL)
            try damaged.write(to: store.stampURL)
            XCTAssertNil(store.load(isPrivacyLocked: false, now: now))
            // An error for a save, which leaves neither the new one nor the old one.
            XCTAssertFalse(store.save(selection, isPrivacyLocked: false, now: now))
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
            try old.write(to: store.fileURL)
            XCTAssertNil(store.load(isPrivacyLocked: false, now: now))

            try damaged.write(to: store.stampURL)
            XCTAssertTrue(store.clear(), "a new stamp takes its place")
        }
        XCTAssertTrue(store.save(selection, isPrivacyLocked: false, now: now))
        try FileManager.default.removeItem(at: store.stampURL)
        XCTAssertNil(store.load(isPrivacyLocked: false, now: now), "no stamp")
    }

    func testTheFirstSaveCannotUndoAClear() throws {
        let store = reachStore()
        // Cleared just after the save found no stamp.
        XCTAssertTrue(store.clear())
        let cleared = try Data(contentsOf: store.stampURL)
        XCTAssertThrowsError(try store.makeFirstStamp())
        XCTAssertEqual(try Data(contentsOf: store.stampURL), cleared)
    }

    func testClearSaysWhenTheStampCannotBeWritten() throws {
        let store = reachStore()
        XCTAssertTrue(store.save(selection, isPrivacyLocked: false, now: now))
        // A folder that is not empty cannot be written over.
        try FileManager.default.removeItem(at: store.stampURL)
        try FileManager.default.createDirectory(at: store.stampURL.appendingPathComponent("in the way"), withIntermediateDirectories: true)
        XCTAssertFalse(store.clear())
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "deleted all the same")
        XCTAssertFalse(store.save(selection, isPrivacyLocked: false, now: now))

        // The others are cleared even so.
        let evidenceStore = YapVoiceMagicStore<YapLastDictationEvidence>(containerURL: folder)
        XCTAssertTrue(evidenceStore.save(evidence(YapSecondHearingEngine()), isPrivacyLocked: false, now: now))
        XCTAssertFalse(YapVoiceMagicStorage.clearAll(containerURL: folder))
        XCTAssertNil(evidenceStore.load(isPrivacyLocked: false, now: now))
    }

    func testClearSaysWhenTheFileCannotBeDeleted() throws {
        let store = reachStore()
        XCTAssertTrue(store.save(selection, isPrivacyLocked: false, now: now))
        let files = FileManager.default
        // Neither a new stamp nor a deletion is possible in here.
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        XCTAssertFalse(store.clear())
        XCTAssertFalse(YapVoiceMagicStorage.clearAll(containerURL: folder))
        XCTAssertNil(store.load(isPrivacyLocked: true, now: now))
        XCTAssertNil(store.load(isPrivacyLocked: false, now: now), "after the lock goes off")
        XCTAssertEqual(try Data(contentsOf: store.fileURL), Data(), "emptied")

        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertTrue(store.clear())
        XCTAssertTrue(store.save(selection, isPrivacyLocked: false, now: now))
        XCTAssertEqual(store.load(isPrivacyLocked: false, now: now), selection)
    }

    func testASnapshotThatCannotBeDeletedIsStillCleared() throws {
        let store = reachStore()
        XCTAssertTrue(store.save(selection, isPrivacyLocked: false, now: now))
        let files = FileManager.default
        // The stamp can be replaced, but this file can be neither deleted nor emptied.
        try files.setAttributes([.immutable: true], ofItemAtPath: store.fileURL.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: store.fileURL.path) }
        XCTAssertFalse(store.clear())
        XCTAssertFalse(try Data(contentsOf: store.fileURL).isEmpty)
        XCTAssertNil(store.load(isPrivacyLocked: false, now: now))
    }

    func testEvidenceOfALongDictationStaysSmall() throws {
        let long = (0..<3_000).map { index in
            YapTimedSpeechToken(
                text: "word\(index)", startUptime: Double(index), endUptime: Double(index) + 0.5, confidence: 0.3,
                alternates: (0..<8).map { "alternate\($0)of\(index)" + String(repeating: "x", count: 25) }
            )
        }
        let kept = YapSecondHearingEngine().evidence(tokens: long, recordingStartUptime: 0, createdAt: now)
        XCTAssertEqual(kept.words.count, YapLastDictationEvidence.maximumWords)
        let store = YapVoiceMagicStore<YapLastDictationEvidence>(containerURL: folder)
        XCTAssertTrue(store.save(kept, isPrivacyLocked: false, now: now))
        XCTAssertLessThanOrEqual(try Data(contentsOf: store.fileURL).count, YapLastDictationEvidence.maximumFileBytes)
        XCTAssertEqual(store.load(isPrivacyLocked: false, now: now)?.words.last?.token.text, "word2999")
    }

    // MARK: - Heard

    private func heard(_ text: String, speaker: String = "Priya", label: String = "10:42", ago: TimeInterval = 600) -> YapHeardTurn {
        YapHeardTurn(speaker: speaker, timestampLabel: label, text: text, recordedAt: now.addingTimeInterval(-ago))
    }

    private func complete(
        _ index: YapHeardPhraseIndex, _ context: String, locked: Bool = false, sensitive: Bool = false
    ) -> YapHeardCompletion? {
        index.completion(documentContextBeforeInput: context, isPrivacyLocked: locked, isSensitiveField: sensitive, now: now)
    }

    func testHeardFinishesTheSentence() throws {
        let index = YapHeardPhraseIndex(turns: [
            heard("Morning everyone.", speaker: "Dev", label: "10:40"),
            heard("So the deadline moved to 14 March because of the audit.")
        ])
        let found = try XCTUnwrap(complete(index, "FYI, the deadline moved to "))
        XCTAssertEqual(found.text, "14 March")
        XCTAssertEqual(found.insertText, "14 March")
        XCTAssertEqual(found.source, "Priya · 10:42")
        XCTAssertTrue(found.isHighSignal)
        XCTAssertEqual(complete(index, "The deadline moved to")?.insertText, " 14 March")
        XCTAssertEqual(complete(index, "deadline moved")?.text, "to 14 March")
        // Begun already.
        XCTAssertEqual(complete(index, "the deadline moved to 14 Ma")?.insertText, "rch")
        XCTAssertNil(complete(index, "the deadline moved to 14 March"))
    }

    func testHeardPicksOutWhatMatters() {
        let index = YapHeardPhraseIndex(turns: [
            heard("The flight lands at 6:45 pm on Friday, so be early."),
            heard("Please send the invoice to Marcus Webb when you can."),
            heard("The rental car costs 340 dollars a week."),
            heard("The kitchen tap needs a new rubber washer before we use it.")
        ])
        XCTAssertEqual(complete(index, "the flight lands at ")?.text, "6:45 pm")
        XCTAssertEqual(complete(index, "send the invoice to ")?.text, "Marcus Webb")
        XCTAssertEqual(complete(index, "The rental car costs ")?.text, "340 dollars")
        let phrase = complete(index, "the kitchen tap needs ")
        XCTAssertEqual(phrase?.text, "a new rubber washer")
        XCTAssertEqual(phrase?.isHighSignal, false)
    }

    func testHeardPrefersTheLatestOfTwoThatAgree() {
        let index = YapHeardPhraseIndex(turns: [
            heard("the deadline moved to 20 March", speaker: "Dev", label: "10:50", ago: 60),
            heard("the deadline moved to 14 March")
        ])
        XCTAssertEqual(complete(index, "the deadline moved to ")?.text, "20 March")
    }

    func testHeardStaysQuietWithoutAStrongMatch() {
        let index = YapHeardPhraseIndex(turns: [
            heard("the deadline moved to 14 March"), heard("I think it was in the garden"), heard("we should go to Lisbon")
        ])
        for context in [
            "", " ", "to", "moved to ", "I moved to ", "she went to ", "it was in the ", "was in the ", "in the ", "go to ",
            "the deadline moved to. ", "the deadline moved to\n", "the deadline is ", "deadline. moved to ", "the headline moved to "
        ] {
            XCTAssertNil(complete(index, context), "\"\(context)\"")
        }
        XCTAssertNotNil(complete(index, "we should go to "))
    }

    func testHeardIsBlankWhenLockedSensitiveOrStale() {
        let turns = [heard("the deadline moved to 14 March")]
        let index = YapHeardPhraseIndex(turns: turns)
        XCTAssertNotNil(complete(index, "the deadline moved to "))
        XCTAssertNil(complete(index, "the deadline moved to ", locked: true))
        XCTAssertNil(complete(index, "the deadline moved to ", sensitive: true))
        XCTAssertNil(complete(YapHeardPhraseIndex(turns: turns, ttlSeconds: 599), "the deadline moved to "))

        let store = YapVoiceMagicStore<YapHeardPhraseIndex>(containerURL: folder)
        XCTAssertTrue(store.save(index, isPrivacyLocked: false, now: now))
        XCTAssertEqual(store.load(isPrivacyLocked: false, now: now), index)
        XCTAssertNotNil(store.load(isPrivacyLocked: false, now: now).flatMap { complete($0, "the deadline moved to ") })
        XCTAssertNil(store.load(isPrivacyLocked: true, now: now))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testHeardTakesTranscriptTurns() throws {
        let turn = YapTranscriptTurn(speaker: "Priya", text: "the deadline moved to 14 March", timestamp: now)
        let index = YapHeardPhraseIndex(transcript: [turn], timeZone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        XCTAssertEqual(complete(index, "the deadline moved to ")?.source, "Priya · 19:33")
    }

    func testHeardStaysSmallAndQuick() throws {
        let words = ["deadline", "moved", "to", "the", "budget", "Friday", "review", "with", "Marcus", "42", "वीडियो", "and"]
        var generator = SystemRandomNumberGenerator()
        let turns = (0..<900).map { index -> YapHeardTurn in
            let text = (0..<120).map { _ in words.randomElement(using: &generator)! }.joined(separator: " ")
            return heard(text, ago: Double(1_000 - index))
        } + [heard("honestly the launch party moved to 14 March", ago: 1)]
        let index = YapHeardPhraseIndex(turns: turns)
        XCTAssertLessThanOrEqual(index.entries.count, YapHeardPhraseIndex.maximumEntries)
        XCTAssertTrue(index.entries.allSatisfy { $0.text.count <= YapHeardPhraseIndex.maximumEntryCharacters })
        let store = YapVoiceMagicStore<YapHeardPhraseIndex>(containerURL: folder)
        XCTAssertTrue(store.save(index, isPrivacyLocked: false, now: now))
        XCTAssertLessThan(try Data(contentsOf: store.fileURL).count, 500_000)
        XCTAssertEqual(complete(index, "the launch party moved to ")?.text, "14 March")

        // The quickest of many, so a busy machine does not count against it.
        var quickest = Double.infinity
        for _ in 0..<200 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = complete(index, "the budget review with ")
            quickest = min(quickest, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        print("Heard lookup: \(quickest) ms")
        #if DEBUG
        XCTAssertLessThan(quickest, 5)
        #else
        XCTAssertLessThan(quickest, 1)
        #endif
    }

    // MARK: - Reach

    func testReachPayloadIsCapped() throws {
        let long = YapReachSelectionPayload(text: String(repeating: "é", count: 900), sourceMacName: "Studio", capturedAt: now)
        XCTAssertEqual(long.text.count, 500)
        XCTAssertEqual(long.charCount, 500)
        XCTAssertTrue(long.isTruncated)
        XCTAssertEqual(long.ttlSeconds, 120)
        XCTAssertFalse(YapReachSelectionPayload(text: "short", sourceMacName: "Studio", capturedAt: now).isTruncated)
        XCTAssertEqual(try JSONDecoder().decode(YapReachSelectionPayload.self, from: JSONEncoder().encode(long)), long)

        // One that says otherwise is held to it as well.
        let sent = #"{"text":"\#(String(repeating: "a", count: 700))","sourceMacName":"Studio","capturedAt":0,"ttlSeconds":1e9,"charCount":3}"#
        let decoded = try JSONDecoder().decode(YapReachSelectionPayload.self, from: Data(sent.utf8))
        XCTAssertEqual(decoded.charCount, 500)
        XCTAssertEqual(decoded.ttlSeconds, YapReachSelectionPayload.maximumTTLSeconds)
    }

    func testReachPayloadExpires() {
        let payload = YapReachSelectionPayload(text: "hello", sourceMacName: "Studio", capturedAt: now)
        XCTAssertFalse(payload.isExpired(now: now))
        XCTAssertFalse(payload.isExpired(now: now.addingTimeInterval(119.9)))
        XCTAssertTrue(payload.isExpired(now: now.addingTimeInterval(120)))
        XCTAssertFalse(payload.isExpired(now: now.addingTimeInterval(-5)), "the Mac's clock is a little ahead")
        XCTAssertTrue(payload.isExpired(now: now.addingTimeInterval(-300)))
        XCTAssertNil(payload.visiblePayload(isPrivacyLocked: false, isSensitiveField: false, now: now.addingTimeInterval(121)))
    }

    func testReachPayloadIsHiddenInASensitiveField() {
        XCTAssertNotNil(selection.visiblePayload(isPrivacyLocked: false, isSensitiveField: false, now: now))
        XCTAssertNil(selection.visiblePayload(isPrivacyLocked: false, isSensitiveField: true, now: now))
        XCTAssertNil(selection.visiblePayload(isPrivacyLocked: true, isSensitiveField: true, now: now))
    }

    func testReachPayloadIsHiddenByPrivacyLock() {
        let payload = YapReachSelectionPayload(text: "hello", sourceMacName: "Studio", capturedAt: now)
        XCTAssertEqual(payload.visiblePayload(isPrivacyLocked: false, isSensitiveField: false, now: now), payload)
        XCTAssertNil(payload.visiblePayload(isPrivacyLocked: true, isSensitiveField: false, now: now))
        XCTAssertNil(
            YapReachSelectionPayload(text: " \n", sourceMacName: "Studio", capturedAt: now)
                .visiblePayload(isPrivacyLocked: false, isSensitiveField: false, now: now)
        )
        let store = YapVoiceMagicStore<YapReachSelectionPayload>(containerURL: folder)
        XCTAssertTrue(store.save(payload, isPrivacyLocked: false, now: now))
        XCTAssertEqual(store.load(isPrivacyLocked: false, now: now), payload)
        XCTAssertNil(store.load(isPrivacyLocked: true, now: now))
        XCTAssertNil(store.load(isPrivacyLocked: false, now: now), "deleted, not hidden")
    }

    func testReachChipPreview() {
        func preview(_ text: String) -> String {
            YapReachSelectionPayload(text: text, sourceMacName: "Studio", capturedAt: now).chipPreview
        }
        XCTAssertEqual(preview("short"), "short")
        XCTAssertEqual(preview("1234567890123456789012345678"), "1234567890123456789012345678")
        XCTAssertEqual(preview("12345678901234567890123456789"), "1234567890123456789012345678…")
        XCTAssertEqual(preview("  two\n\n lines\tand\u{202E} more  "), "two lines and more")
        XCTAssertEqual(preview("a family 👩‍👩‍👧"), "a family 👩‍👩‍👧")
        XCTAssertEqual(preview(String(repeating: "👩‍👩‍👧", count: 40)), String(repeating: "👩‍👩‍👧", count: 28) + "…")
    }

    // MARK: - Rules

    func testVoiceMagicImportsFoundationOnlyAndLogsNothing() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/YapCore/Keyboard/VoiceMagic")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 5)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let imports = text.components(separatedBy: .newlines).filter { $0.contains("import ") && !$0.contains("///") }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
            for call in ["print(", "NSLog", "os_log", "Logger(", "YapDiagnosticLog", "UserDefaults(", "UserDefaults."] {
                XCTAssertFalse(text.contains(call), "\(file.lastPathComponent): \(call)")
            }
        }
    }
}
