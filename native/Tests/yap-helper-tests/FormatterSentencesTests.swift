import XCTest

@testable import yap_helper

/// The rules in `FormatterSentences.swift`. `YapSentenceFormatterTests` runs the same cases on the iPhone's copy.
final class FormatterSentencesTests: XCTestCase {
    private struct Cases: Decodable {
        struct Written: Decodable { let said, written: String }
        struct Closed: Decodable { let said, closed, anyThreeWords: String }
        let format: [Written]
        let closing: [Closed]
    }

    private let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func cases() throws -> Cases {
        try JSONDecoder().decode(Cases.self, from: Data(
            contentsOf: repository.appendingPathComponent("ios/YapCore/Tests/Fixtures/sentence-rules.json")))
    }

    private func finalized(_ said: String, commands: [VoiceCommandRule] = [], format: Bool = true) async -> String {
        await Dictation.finalizeDetailed(
            from: said, format: format, localPolish: false, useFDT: false, screen: nil, voiceCommands: commands).text
    }

    func testTheSharedCasesAreWrittenAsOnTheIPhone() throws {
        let cases = try cases()
        XCTAssertGreaterThan(cases.format.count, 80)
        for item in cases.format { XCTAssertEqual(Formatter.format(item.said), item.written, item.said) }
    }

    func testTheSharedCasesAreClosedAsOnTheIPhone() throws {
        let cases = try cases()
        XCTAssertGreaterThan(cases.closing.count, 80)
        for item in cases.closing {
            XCTAssertEqual(Formatter.closingSentence(item.said), item.closed, item.said)
            XCTAssertEqual(Formatter.closingSentence(item.said, anyThreeWords: true), item.anyThreeWords, item.said)
        }
    }

    /// One file on both platforms. A rule changed there and not here fails this, and its twin on the iPhone.
    func testTheRulesAreTheIPhonesOwn() throws {
        func rules(_ path: String) throws -> String {
            let text = try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
            return String(text[try XCTUnwrap(text.range(of: "    // MARK: - Tokens")).lowerBound...])
                .replacingOccurrences(of: "public static", with: "static")
        }
        XCTAssertEqual(
            try rules("native/Sources/yap-helper/FormatterSentences.swift"),
            try rules("ios/YapCore/Sources/YapCore/YapMacFormatterSentences.swift"))
    }

    func testAFinishedDictationIsClosedBeforePolish() async {
        for (said, written) in [
            ("hello can you hear me", "Hello, can you hear me?"),
            ("hey are you there", "Hey, are you there?"),
            ("Hey, hey can you check", "Hey, can you check?"),
            ("can you check this", "Can you check this?"),
            ("Review this , tomorrow", "Review this, tomorrow."),
            ("what i meant was the other one", "What I meant was the other one."),
            ("three things milk eggs bread", "Three things: milk, eggs, bread."),
            ("meet at 3 wait no 4", "Meet at 4"),
            ("there is no wait time today", "There is no wait time today."),
            // Too open to close.
            ("can do", "Can do"),
            ("git push origin main", "git push origin main"),
            ("swift concurrency notes", "Swift concurrency notes"),
            ("can you open package.json", "Can you open package.json"),
        ] {
            let text = await finalized(said)
            XCTAssertEqual(text, written, said)
        }
        let raw = await finalized("can you check this", format: false)
        XCTAssertEqual(raw, "can you check this", "formatting switched off changes nothing")
    }

    func testAVoiceCommandKeepsTheMarkOfTheSentenceInFrontOfIt() async {
        for (said, body) in [
            ("can you check this send message", "Can you check this?"),
            ("Can you check this, send message?", "Can you check this?"),
            ("Can you check this? Send message.", "Can you check this?"),
            ("Ship it now! Send message.", "Ship it now!"),
            ("The build is broken, send message.", "The build is broken"),
        ] {
            let text = await finalized(said, commands: VoiceCommandRule.defaults)
            XCTAssertEqual(text, body + " send message", said)
            XCTAssertEqual(VoiceCommandMatcher.match(in: text, rules: VoiceCommandRule.defaults)?.remainingText, body, said)
        }
    }

    // MARK: - `lab format --stdin`

    private func lines(of input: Data, limit: Int) throws -> [String] {
        let file = try XCTUnwrap(tmpfile())
        defer { fclose(file) }
        _ = input.withUnsafeBytes { fwrite($0.baseAddress, 1, $0.count, file) }
        rewind(file)
        var lines: [String] = []
        while let line = try LabFormat.boundedLine(from: file, limit: limit) { lines.append(String(decoding: line, as: UTF8.self)) }
        return lines
    }

    func testLabInputIsReadLineByLineUpToALimit() throws {
        XCTAssertEqual(try lines(of: Data("\"one\"\n\n\"é\u{2028}\"\nlast".utf8), limit: 8), ["\"one\"", "", "\"é\u{2028}\"", "last"])
        XCTAssertEqual(try lines(of: Data("12345678\n12345678".utf8), limit: 8), ["12345678", "12345678"], "the limit itself fits")
        XCTAssertEqual(try lines(of: Data("\n".utf8), limit: 8), [""])
        for input in ["123456789", "123456789\n", "1\n123456789\n2"] {
            XCTAssertThrowsError(try lines(of: Data(input.utf8), limit: 8), input) { error in
                guard case LabFormat.InputError.lineTooLong(limit: 8) = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testAnEndlessLabLineStopsAtTheLimit() throws {
        let zeros = try XCTUnwrap(fopen("/dev/zero", "r"))
        defer { fclose(zeros) }
        XCTAssertThrowsError(try LabFormat.boundedLine(from: zeros))
        XCTAssertEqual(LabFormat.maxLineBytes, 256 * 1024)
    }

    // MARK: - "I mean" in the neural cleanup

    private func kept(_ sentence: String) -> Bool? {
        let words = sentence.split(separator: " ").map(String.init)
        let bare = words.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        guard let index = bare.indices.dropLast().first(where: { bare[$0] == "i" && bare[$0 + 1] == "mean" }) else { return nil }
        return DisfluencyCleaner.shouldPreserveFillerPair(words: words, at: index)
    }

    func testTheNeuralCleanupKeepsIMeanWithAnObject() {
        for said in [
            "I mean where the bug is in the parser.", "I mean the second one on the left.", "I mean it when I say we ship.",
            "Stop doing that right now, I mean it.", "I mean to say that we should wait.", "Well, what I mean is that we ship today.",
            "That is not at all what I mean when I ask.", "I mean Friday and not the day after.",
        ] {
            XCTAssertEqual(kept(said), true, said)
        }
        for said in [
            "The thing is, I mean, really broken today.", "I mean we should probably ship it today.",
            "Could we, I mean, just ship the release tomorrow?", "It was fine, I mean, mostly fine yesterday.",
            "I mean it works great on my machine.", "That, I mean, is really quite wrong here.",
        ] {
            XCTAssertEqual(kept(said), false, said)
        }
    }

    /// The iPhone's tagger lives in the app target, out of reach of a unit test, so its copy is held to this one.
    func testTheIPhonesNeuralGuardIsThisOne() throws {
        func rule(_ path: String) throws -> String {
            let text = try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
            let start = try XCTUnwrap(text.range(of: "    private static let pairQuotingVerbs"))
            let end = try XCTUnwrap(text.range(of: "    private static let subjectPronouns"))
            return String(text[start.lowerBound..<end.lowerBound])
        }
        XCTAssertEqual(
            try rule("native/Sources/yap-helper/DisfluencyCleaner.swift"), try rule("ios/Yap/Services/YapDisfluencyCleaner.swift"))
    }
}
