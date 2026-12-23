import CoreGraphics
import XCTest
@testable import YapCore

/// "this is a Test": a contact's name, a business or a learned term that is also an everyday
/// word does not put its capital on that word in the middle of a sentence.
final class YapGlideCapitalsTests: XCTestCase {
    private let entries = ["Test User", "Top Golf", "Best Buy", "Raj Kowalski", "Mark", "iPhone", "OpenAI", "API"]
        .map { YapSupplementaryLexiconEntry(userInput: $0, documentText: $0) }

    private func corrector() -> YapKeyboardCorrectorEngine {
        YapKeyboardCorrectorEngine(
            spellChecker: MockSpellChecker(), lexicon: entries,
            learnedCorrections: [YapLearnedCorrection(heard: "toad", intended: "Home", confidence: 0.9)]
        )
    }

    // MARK: Which capitals count

    func testEverydayWordsAreTheOnesTheListHasInLowercase() {
        for word in ["test", "Test", "TOP", "mark", "apple", "best", "home", "don’t"] {
            XCTAssertTrue(YapGlideLexicon.english.isCommonLowercaseWord(word), word)
            XCTAssertTrue(YapEverydayWords.contains(word), word)
        }
        for word in ["Monday", "monday", "English", "I'm", "iPhone", "Kowalski", "qqq", "", "a1", "x"] {
            XCTAssertFalse(YapGlideLexicon.english.isCommonLowercaseWord(word), word)
            XCTAssertFalse(YapEverydayWords.contains(word), word)
        }
    }

    /// The small list says the same as the lexicon, word for word.
    func testTheSmallListAgreesWithTheLexicon() {
        for word in YapGlideLexicon.english.words {
            XCTAssertEqual(YapEverydayWords.contains(word), !word.contains(where: \.isUppercase), word)
        }
    }

    func testWhichOfTheUsersWordsAreKept() {
        for term in ["Raj", "Mayank", "Kubernetes", "San", "Francisco", "Kowalski", "iPhone", "OpenAI", "GitHub",
                     "TestFlight", "API", "NASA", "URL", "kubelet", "test"] {
            XCTAssertTrue(YapGlideLexicon.shouldKeepUserTerm(term), term)
            XCTAssertTrue(YapGlideLexicon.shouldKeepUserTerm(term, against: .english), term)
        }
        for term in ["Test", "TEST", "Top", "TOP", "Home", "HOME", "Apple", "Best", "Golf", "User", "Buy", "A"] {
            XCTAssertFalse(YapGlideLexicon.shouldKeepUserTerm(term), term)
            XCTAssertFalse(YapGlideLexicon.shouldKeepUserTerm(term, against: .english), term)
        }
        // Everyday in another list, and not in this one.
        let other = YapGlideLexicon(entries: [("raj", 0)])
        XCTAssertFalse(YapGlideLexicon.shouldKeepUserTerm("Raj", against: other))
        XCTAssertTrue(YapGlideLexicon.shouldKeepUserTerm("Test", against: other))
    }

    func testNamesArriveWithoutTheWordListBeingReadIntoMemory() {
        YapGlideLexicon.purgeCache()
        XCTAssertEqual(Set(corrector().vocabularyTerms), ["Raj", "Kowalski", "iPhone", "OpenAI", "API"])
        XCTAssertFalse(YapGlideLexicon.isEnglishCached)
    }

    // MARK: Swiped

    private func decoders() -> [(name: String, decoder: YapGlideDecoder)] {
        let terms = corrector().vocabularyTerms
        let names = YapSupplementaryVocabulary(lexicon: entries).names
        return [
            ("from names", .personal(terms: names, model: nil)),
            ("from the corrector", .personal(terms: terms, model: nil)),
            // As the keyboard puts one together itself.
            ("by hand", YapGlideDecoder(lexicons: [.english, YapGlideLexicon(userWords: terms)]))
        ]
    }

    private func swiped(_ word: String, after text: String, with decoder: YapGlideDecoder, seed: UInt64 = 7) -> String {
        let rig = YapGestureRig(text: text)
        rig.decoder = decoder
        rig.glide(word, from: 0, seed: seed)
        return rig.text
    }

    func testEverydayWordsAreSwipedInLowercaseWhoeverIsCalledByThem() {
        for (name, decoder) in decoders() {
            for seed in 1...6 as ClosedRange<UInt64> {
                XCTAssertEqual(swiped("test", after: "this is a", with: decoder, seed: seed), "this is a test", name)
                XCTAssertEqual(swiped("top", after: "rendered on", with: decoder, seed: seed), "rendered on top", name)
            }
            XCTAssertEqual(swiped("best", after: "the", with: decoder), "the best", name)
        }
    }

    func testNamesBrandsAndSentencesKeepTheirCapitals() {
        for (name, decoder) in decoders() {
            XCTAssertEqual(swiped("test", after: "Done.", with: decoder), "Done. Test", name)
            XCTAssertEqual(swiped("test", after: "", with: decoder), "Test", name)
            for word in ["Kowalski", "iPhone", "OpenAI", "Raj"] {
                let path = YapGlideSynthesizer.exact(word, on: .standard())
                XCTAssertEqual(decoder.decode(path: path, geometry: .standard()).first?.word, word, name)
            }
            let api = decoder.decode(path: YapGlideSynthesizer.exact("API", on: .standard()), geometry: .standard())
            XCTAssertTrue(api.contains { $0.word == "API" }, "\(name): \(api.map(\.word))")
        }
    }

    // MARK: Tapped

    func testReedReadsEverydayWordsInLowercaseToo() throws {
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
        let layout = try XCTUnwrap(YapReedLayoutEngine.layout(snapshot))
        func read(_ word: String) -> String? {
            var decoder = YapReedDecoder.personal(
                geometry: layout.geometry, terms: YapSupplementaryVocabulary(lexicon: entries).names, model: nil
            )
            for letter in word { decoder.append(YapReedTap(pinned: letter)!) }
            return decoder.finalize().candidates.first?.word
        }
        XCTAssertEqual(read("test"), "test")
        XCTAssertEqual(read("top"), "top")
        XCTAssertEqual(read("kowalski"), "Kowalski")
        XCTAssertEqual(read("openai"), "OpenAI")
    }

    func testTheBarOffersNoCapitalForAnEverydayWord() {
        let engine = corrector()
        func bar(_ text: String) -> [String] {
            engine.barState(in: YapCorrectorContext(contextBefore: text)).slots.compactMap { $0?.text }
        }
        for (typed, capital) in [("this is a test", "Test"), ("rendered on top", "Top"), ("go home", "Home")] {
            XCTAssertFalse(bar(typed).contains(capital), typed)
            XCTAssertNil(engine.autoCorrection(in: YapCorrectorContext(contextBefore: typed)), typed)
        }
        XCTAssertEqual(engine.autoCorrection(in: YapCorrectorContext(contextBefore: "ask kowalski"))?.replacement, "Kowalski")
        XCTAssertEqual(engine.autoCorrection(in: YapCorrectorContext(contextBefore: "my iphone"))?.replacement, "iPhone")
        XCTAssertEqual(engine.autoCorrection(in: YapCorrectorContext(contextBefore: "the api"))?.replacement, "API")
    }

    func testNothingLearnedPutsTheCapitalBack() {
        // What the old swipes taught the model: "Test" and "Top", in the middle of sentences.
        let model = YapPersonalKeyboardModel(storageURL: nil)
        for _ in 0..<4 {
            for word in ["a", "on"] { model.recordWord(word, isSensitiveField: false) }
            model.recordWord("Test", previous: "a", beforePrevious: "is", isSensitiveField: false)
            model.recordWord("Top", previous: "on", beforePrevious: "rendered", isSensitiveField: false)
        }
        let decoder = YapGlideDecoder.personal(terms: ["Test", "Top"], model: model)
        XCTAssertEqual(swiped("test", after: "this is a", with: decoder), "this is a test")
        XCTAssertEqual(swiped("top", after: "rendered on", with: decoder), "rendered on top")
        let rig = YapGestureRig(text: "this is a ")
        rig.coordinator.personalModel = model
        XCTAssertEqual(rig.coordinator.refreshQuickType().primary?.text, "test")
    }

    func testAllCapsEverydayContactOrLearnedWordDoesNotShoutTest() {
        let shoutingEntries = ["TEST", "TEST USER", "TOP", "API", "NASA"]
            .map { YapSupplementaryLexiconEntry(userInput: $0, documentText: $0) }
        let engine = YapKeyboardCorrectorEngine(spellChecker: MockSpellChecker(), lexicon: shoutingEntries)
        XCTAssertEqual(Set(engine.vocabularyTerms), ["API", "NASA"])
        let model = YapPersonalKeyboardModel(storageURL: nil)
        for _ in 0..<4 {
            model.recordWord("a", isSensitiveField: false)
            model.recordWord("TEST", previous: "a", beforePrevious: "is", isSensitiveField: false)
        }
        let decoder = YapGlideDecoder.personal(terms: engine.vocabularyTerms + ["TEST"], model: model)
        XCTAssertEqual(swiped("test", after: "this is a", with: decoder), "this is a test")
        let rig = YapGestureRig(text: "this is a ")
        rig.coordinator.personalModel = model
        XCTAssertEqual(rig.coordinator.refreshQuickType().primary?.text, "test")
    }
}
