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
        var needed: [String: Int] = [:]
        for token in exactTokens(in: input) { needed[token, default: 0] += 1 }
        guard !needed.isEmpty else { return nil }
        var found: [String: Int] = [:]
        for token in exactTokens(in: output) { found[token, default: 0] += 1 }
        return needed.contains(where: { found[$0.key, default: 0] < $0.value }) ? "literal_token" : nil
    }

    /// Flags, paths, file names, identifiers, operators and anything else whose spelling is its meaning.
    static func exactTokens(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).compactMap { piece in
            var token = piece.trimmingCharacters(in: CharacterSet(charactersIn: "`\"“”"))
            while let last = token.last, ".,;:!?`\"”".contains(last), !isOperator(token) { token.removeLast() }
            return isExact(token) ? token : nil
        }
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
