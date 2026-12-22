import Foundation

/// What a polish may not do to an instruction dictated into an editor, a terminal or a coding
/// agent: be polite on the speaker's behalf, or respell anything that has to be exact.
enum LiteralCodeGuard {
    private static let softeners = [
        "please", "kindly", "could you", "can you", "would you", "will you", "would like", "i'd like", "thanks",
        "thank you", "let's", "feel free", "perhaps", "if possible", "you should", "you can", "we should",
    ]
    private static let articles: Set<String> = ["a", "an", "the"]

    /// The rule `output` breaks, or nil. The name never carries a word that was said.
    static func violation(input: String, output: String) -> String? {
        let said = " " + words(in: input).joined(separator: " ") + " "
        let written = " " + words(in: output).joined(separator: " ") + " "
        for phrase in softeners where occurrences(of: phrase, in: written) > occurrences(of: phrase, in: said) {
            return "literal_softened"
        }
        if let opening = words(in: output).first, !articles.contains(opening),
           !Set(words(in: input)).contains(opening)
        {
            return "literal_opening"
        }
        // In the order they were said: "rename fooBar to bazQux" is not "rename bazQux to fooBar".
        // Tokens the polish spelled out itself ("api" to "API") are new, and do not count.
        let needed = exactTokens(in: input)
        let known = Set(needed)
        guard exactTokens(in: output).filter(known.contains) == needed else { return "literal_token" }
        // Plain numbers may be written another way, but not trade places.
        let (saidNumbers, writtenNumbers) = (plainNumbers(in: input), plainNumbers(in: output))
        if saidNumbers != writtenNumbers, saidNumbers.sorted() == writtenNumbers.sorted() { return "literal_token" }
        return nil
    }

    /// Flags, paths, file names, identifiers, operators and anything else whose spelling is its meaning.
    static func exactTokens(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).compactMap { piece in
            var token = piece.trimmingCharacters(in: CharacterSet(charactersIn: "`\"“”"))
            while let last = token.last, ".,;:!?`\"”".contains(last), !isOperator(token) { token.removeLast() }
            return isExact(token) ? token : nil
        }
    }

    private static func plainNumbers(in text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && !"._-".contains($0) }).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        }.filter { !$0.isEmpty && $0.allSatisfy { $0.isNumber || $0 == "." } }
    }

    private static func isOperator(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy { "=<>!&|+*/%^~?:-".contains($0) } && token != "-" && token != "?"
            && token != "!" && token != ":"
    }

    private static func isExact(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        if isOperator(token) { return true }
        if token.contains(where: { "_=<>{}[]$#@|&*\\~^/".contains($0) }) { return true }
        let letters = token.filter(\.isLetter)
        guard !letters.isEmpty else { return false }
        if token.hasPrefix("-") || token.hasPrefix(".") || token.contains("()") { return true }
        if token.contains(where: \.isNumber) { return true }
        // "Transcriber.swift", never the end of a sentence.
        if let dot = token.firstIndex(of: "."), dot != token.startIndex, token.index(after: dot) != token.endIndex {
            return true
        }
        if letters.count >= 2, letters.allSatisfy(\.isUppercase) { return true }
        return token.dropFirst().contains(where: \.isUppercase) && token.contains(where: \.isLowercase)
    }

    private static func words(in text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)
    }

    private static func occurrences(of phrase: String, in padded: String) -> Int {
        padded.components(separatedBy: " \(phrase) ").count - 1
    }
}
