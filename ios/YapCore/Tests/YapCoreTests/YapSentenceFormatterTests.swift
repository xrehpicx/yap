import XCTest

@testable import YapCore

/// The rules in `YapMacFormatterSentences.swift`. `FormatterSentencesTests` runs the same cases
/// through Yap for Mac. The class name keeps "Formatter" in it so a formatter filter finds it.
final class YapSentenceFormatterTests: XCTestCase {
    private struct Cases: Decodable {
        struct Written: Decodable { let said, written: String }
        struct Closed: Decodable { let said, closed, anyThreeWords: String }
        let format: [Written]
        let closing: [Closed]
    }

    private let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private let formatter = YapTextFormatter()

    private func cases() throws -> Cases {
        try JSONDecoder().decode(Cases.self, from: Data(
            contentsOf: repository.appendingPathComponent("ios/YapCore/Tests/Fixtures/sentence-rules.json")))
    }

    func testTheSharedCasesAreWrittenAsOnTheMac() throws {
        let cases = try cases()
        XCTAssertGreaterThan(cases.format.count, 80)
        for item in cases.format { XCTAssertEqual(YapMacFormatter.format(item.said), item.written, item.said) }
    }

    func testTheSharedCasesAreClosedAsOnTheMac() throws {
        let cases = try cases()
        XCTAssertGreaterThan(cases.closing.count, 80)
        for item in cases.closing {
            XCTAssertEqual(YapMacFormatter.closingSentence(item.said), item.closed, item.said)
            XCTAssertEqual(YapMacFormatter.closingSentence(item.said, anyThreeWords: true), item.anyThreeWords, item.said)
        }
    }

    /// One file on both platforms. A rule changed there and not here fails this, and its twin on the Mac.
    func testTheRulesAreTheMacsOwn() throws {
        func rules(_ path: String) throws -> String {
            let text = try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
            return String(text[try XCTUnwrap(text.range(of: "    // MARK: - Tokens")).lowerBound...])
                .replacingOccurrences(of: "public static", with: "static")
        }
        XCTAssertEqual(
            try rules("ios/YapCore/Sources/YapCore/YapMacFormatterSentences.swift"),
            try rules("native/Sources/yap-helper/FormatterSentences.swift"))
    }

    func testTheWholeFormatterAsksPausesAndCloses() {
        for (said, written) in [
            ("hello can you hear me", "Hello, can you hear me?"),
            ("hey are you there", "Hey, are you there?"),
            ("Hey, hey can you check", "Hey, can you check?"),
            ("can you check this", "Can you check this?"),
            ("Review this , tomorrow", "Review this, tomorrow."),
            ("what i meant was the other one", "What I meant was the other one."),
            ("how it works is simple", "How it works is simple."),
            ("can do", "Can do"),
            ("three things milk eggs bread", "Three things: milk, eggs, bread."),
            ("meet at 3 wait no 4", "Meet at 4."),
            // Was "There time today." and "One is here yet."
            ("there is no wait time today", "There is no wait time today."),
            ("please wait no one is here yet", "Please wait no one is here yet."),
        ] {
            XCTAssertEqual(formatter.format(said), written, said)
        }
    }

    func testCodeAddressesAndNamesKeepTheirSpelling() {
        for text in [
            "iPhone apps are fun.", "t3 code is great.", "git push origin main", "See e.g. foo in the notes.",
            "Fields in https://x.com/?q=a,b", "Check package.json, .env and run it.", "Say \"a,b\" out loud.",
        ] {
            XCTAssertEqual(formatter.format(text), text)
        }
        XCTAssertEqual(formatter.finish("for i in items we loop"), "For i in items we loop.")
        XCTAssertEqual(formatter.finish("pens,paper and ink"), "Pens, paper and ink.")
    }

    func testSmartPunctuationSwitchedOffAddsNoMarks() {
        var config = YapFormattingConfig()
        config.smartPunctuation = false
        XCTAssertEqual(formatter.format("hello can you hear me", config: config), "Hello can you hear me")
        XCTAssertEqual(formatter.format("we should ship it today", config: config), "We should ship it today")
    }

    func testARestatedNounPhraseIsReplacedAsOnTheMac() {
        XCTAssertEqual(
            YapMacFormatter.format("The reaction, I mean, the re rendering of the reaction."),
            "The re rendering of the reaction.")
        XCTAssertEqual(
            YapMacFormatter.format("I like the dog, I mean, the dog is loud."), "I like the dog, I mean, the dog is loud.")
        XCTAssertEqual(
            YapMacFormatter.collapseSpliceDuplicates(
                "We should fix the the re rendering.", original: "We should fix the reaction, I mean, the re rendering."),
            "We should fix the re rendering.")
        XCTAssertEqual(
            YapMacFormatter.collapseSpliceDuplicates("Say the the twice.", original: "Say the the twice, please."),
            "Say the the twice.")
    }

    func testAnEmailsLocalPartIsNeverInlineCode() {
        for said in ["Email john.doe at gmail.com please.", "Raj.fps 2000 at gmail.com.", "Send it to user_name at gmail.com"] {
            XCTAssertEqual(YapMacFormatter.formatInlineCode(said), said)
        }
        XCTAssertEqual(
            YapMacFormatter.formatInlineCode("See config.json at docs.yap.dev for the keys."),
            "See `config.json` at docs.yap.dev for the keys.")
    }
}
