import Foundation

/// The rule-based half of dictation cleanup on the iPhone.
///
/// It has three steps, which the full pipeline (`YapDictationPipeline`) runs with the Core
/// ML models in between:
///
/// 1. `deterministic`: Yap for Mac's formatter, pass for pass (`YapMacFormatter`), gated by
///    the Settings switches, then a short fallback for recognizers that do not punctuate.
/// 2. `personalize`: snippets, personal vocabulary and learned sound-alike corrections.
/// 3. `finish`: spacing, capitalization and a closing period or question mark.
///
/// `format` runs all three back to back. That is everything a caller without the models
/// gets, and what the unit tests and the extensions' previews use.
public struct YapTextFormatter: Sendable {
    public init() {}

    public func format(
        _ rawText: String,
        config: YapFormattingConfig = YapFormattingConfig(),
        vocabulary: [YapVocabularyEntry] = [],
        snippets: [YapSnippet] = [],
        learned: [YapLearnedCorrection] = []
    ) -> String {
        let text = Self.normalizeInput(rawText)
        guard !text.isEmpty else { return "" }
        if let expanded = wholeSnippet(text, snippets: snippets) {
            return expanded
        }
        let cleaned = deterministic(text, config: config)
        let personalized = personalize(cleaned, vocabulary: vocabulary, snippets: snippets, learned: learned)
        return finish(personalized.text, config: config)
    }

    static func normalizeInput(_ rawText: String) -> String {
        rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Step 1: Yap for Mac's Deterministic Formatter

    /// Stage 1 of the pipeline. With every switch on this is exactly `Formatter.format` on
    /// the Mac; each switch that is off takes its group of passes out.
    public func deterministic(_ text: String, config: YapFormattingConfig = YapFormattingConfig()) -> String {
        guard !text.isEmpty else { return "" }
        let options = YapMacFormatter.Options(
            removeFillers: config.removeFillerWords,
            cleanRestarts: config.cleanSelfRepairs,
            spokenPunctuation: config.smartPunctuation,
            capitalizeSentences: config.autoCapitalize
        )
        var output = YapMacFormatter.format(text, options: options)
        // The Mac's rules read the punctuation Parakeet writes. A recognizer that leaves it
        // out ("meet at 3 pm wait no 4 pm") still gets its corrections honored.
        if config.cleanSelfRepairs {
            output = YapMacFormatter.repairUnpunctuatedCorrections(output)
        }
        return YapMacFormatter.tidy(output, capitalize: config.autoCapitalize)
    }

    // MARK: - Step 2: Snippets, Vocabulary & Learned Corrections

    /// A dictation that is exactly a snippet's trigger phrase becomes that snippet, untouched
    /// by any other step.
    public func wholeSnippet(_ text: String, snippets: [YapSnippet]) -> String? {
        let normalized = text
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
        guard !normalized.isEmpty else { return nil }

        for snippet in snippets where !snippet.isDeleted {
            let trigger = snippet.trigger
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !trigger.isEmpty && normalized == trigger {
                return snippet.expansion
            }
        }
        return nil
    }

    /// Stage 4 of the pipeline: inline snippets, personal vocabulary, then learned
    /// sound-alike corrections. Deleted entries are sync tombstones and are never applied.
    public func personalize(
        _ text: String,
        vocabulary: [YapVocabularyEntry] = [],
        snippets: [YapSnippet] = [],
        learned: [YapLearnedCorrection] = []
    ) -> YapLearnedOutcome {
        guard !text.isEmpty else { return YapLearnedOutcome(text: "") }
        var output = applyInlineSnippets(text, snippets: snippets.filter { !$0.isDeleted })
        output = applyVocabulary(output, vocabulary: vocabulary.filter { !$0.isDeleted })
        return YapLearnedCorrections.apply(learned, to: output)
    }

    /// The snippet expansions and vocabulary spellings that are in `text` right now. The
    /// on-device rewrite must hand every one of them back unchanged.
    public func protectedTerms(
        in text: String,
        vocabulary: [YapVocabularyEntry],
        snippets: [YapSnippet]
    ) -> [String] {
        let candidates = vocabulary.filter { !$0.isDeleted }.map(\.replacement)
            + snippets.filter { !$0.isDeleted }.map(\.expansion)
        var seen = Set<String>()
        return candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && text.contains($0) && seen.insert($0).inserted }
    }

    private func applyInlineSnippets(_ text: String, snippets: [YapSnippet]) -> String {
        var output = text
        let sorted = snippets
            .filter { !$0.trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.trigger.count > $1.trigger.count }

        for snippet in sorted {
            let escaped = NSRegularExpression.escapedPattern(for: snippet.trigger.trimmingCharacters(in: .whitespacesAndNewlines))
            let pattern = #"(?i)\b"# + escaped + #"\b"#
            output = replaceRegex(pattern, in: output, with: NSRegularExpression.escapedTemplate(for: snippet.expansion))
        }
        return output
    }

    private func applyVocabulary(_ text: String, vocabulary: [YapVocabularyEntry]) -> String {
        var output = text
        let sorted = vocabulary
            .filter {
                !$0.spokenForm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !$0.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .sorted { $0.spokenForm.count > $1.spokenForm.count }

        for entry in sorted {
            let spoken = entry.spokenForm.trimmingCharacters(in: .whitespacesAndNewlines)
            let escaped = NSRegularExpression.escapedPattern(for: spoken)
            let pattern = #"(?i)\b"# + escaped + #"\b"#
            output = replaceRegex(pattern, in: output, with: NSRegularExpression.escapedTemplate(for: entry.replacement))
        }
        return output
    }

    // MARK: - Step 3: Whitespace, Capitalization & Punctuation

    /// The last step: tidy spacing, then capitalization and a closing mark if those
    /// switches are on.
    public func finish(_ text: String, config: YapFormattingConfig = YapFormattingConfig()) -> String {
        var output = normalizeWhitespaceAndPunctuation(text)
        guard !output.isEmpty else { return "" }
        if config.autoCapitalize {
            output = applyAutoCapitalization(output)
        }
        if config.smartPunctuation {
            output = applySmartPunctuation(output)
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let unspacedMark = try! NSRegularExpression(pattern: #"\S*[,;]\p{L}\S*"#)

    private func normalizeWhitespaceAndPunctuation(_ text: String) -> String {
        var output = text
        output = replaceRegex(#"[ \t]{2,}"#, in: output, with: " ")
        output = YapMacFormatter.closingUpPunctuation(output)
        // A missing space after a comma or semicolon. Numbers ("1,000"), URLs and code are left alone.
        output = YapMacFormatter.editing(Self.unspacedMark, in: output) { match, source in
            let token = source.substring(with: match.range)
            if YapMacFormatter.isLiteralToken(token) || token.contains("(") { return nil }
            return token.replacingOccurrences(of: #"([,;])(\p{L})"#, with: "$1 $2", options: .regularExpression)
        }
        output = replaceRegex(#"^[,;:\s]+"#, in: output, with: "")
        output = replaceRegex(#",[ \t]*([.!?])(?=[\s"'”’)\]]|$)"#, in: output, with: "$1")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func applyAutoCapitalization(_ text: String) -> String {
        var chars = Array(text)
        var shouldCapitalize = true

        for i in chars.indices {
            let ch = chars[i]
            if shouldCapitalize && ch.isLetter {
                // A line that opens with a filename or an address keeps its own spelling.
                if !Self.startsLiteralToken(chars, at: i),
                   ch.isUppercase || !YapMacFormatter.opensCommand(Substring(String(chars[i...]))) {
                    let upper = String(ch).uppercased()
                    if let first = upper.first, upper.count == 1 {
                        chars[i] = first
                    }
                }
                shouldCapitalize = false
            } else if ch == "\n" {
                shouldCapitalize = true
            } else if ch == "!" || ch == "?" {
                // Not inside a URL's query or an operator.
                if i + 1 < chars.count, chars[i + 1].isWhitespace, !Self.staysInSentence(chars, at: i) {
                    shouldCapitalize = true
                }
            } else if ch == "." {
                // Only capitalize after a period if followed by whitespace/newline (not inside emails/URLs).
                let nextIndex = i + 1
                if nextIndex < chars.count && (chars[nextIndex].isWhitespace || chars[nextIndex].isNewline)
                    && !Self.staysInSentence(chars, at: i)
                {
                    shouldCapitalize = true
                }
            } else if !ch.isWhitespace && ch != "\"" && ch != "'" && ch != "(" && ch != "“" && ch != "‘" {
                shouldCapitalize = false
            }
        }

        return YapMacFormatter.capitalizingPronoun(String(chars))
    }

    /// Whether the word whose last mark is at `index` ends no sentence ("e.g.", "..").
    private static func staysInSentence(_ chars: [Character], at index: Int) -> Bool {
        let start = chars[...index].lastIndex(where: \.isWhitespace).map { $0 + 1 } ?? 0
        return start <= index && YapMacFormatter.staysInSentence(String(chars[start...index]))
    }

    /// Whether the word starting at `index` is something written exactly as it is: an email
    /// address, a URL, a filename, a path or a name with its own capitals ("package.json",
    /// "raj@yap.app", "src/main.swift", "iPhone", "t3").
    private static func startsLiteralToken(_ chars: [Character], at index: Int) -> Bool {
        var end = index
        while end < chars.count, !chars[end].isWhitespace { end += 1 }
        var token = String(chars[index..<end])
        while let last = token.last, ".,!?;:".contains(last) { token.removeLast() }
        guard token.count > 1 else { return false }
        if token.contains("@") || token.contains("/") || token.contains("_") { return true }
        if token.contains(where: \.isNumber) || token.range(of: #"\p{Ll}\p{Lu}"#, options: .regularExpression) != nil {
            return true
        }
        // A dot inside the word: "package.json", "fal.ai". Not "e.g" style initials.
        if let dot = token.firstIndex(of: "."), dot != token.startIndex {
            let after = token[token.index(after: dot)...]
            return after.count >= 2 && after.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." }
        }
        return false
    }

    /// The closing mark. What asks a question and what is too open to close is the Mac's rule too.
    private func applySmartPunctuation(_ text: String) -> String {
        YapMacFormatter.closingSentence(text, anyThreeWords: true)
    }

    private func replaceRegex(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
