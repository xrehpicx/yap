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
            output = repairUnpunctuatedCorrections(output)
        }
        return YapMacFormatter.tidy(output, capitalize: config.autoCapitalize)
    }

    /// The correction cues the Mac's formatter resolves when they are set off by
    /// punctuation, for text that has none at all.
    private static let unpunctuatedCues = ["wait no", "no wait", "i meant", "or rather"]

    /// Words after "I meant" that make it part of the sentence instead of a correction:
    /// "that's what I meant to say", "I meant it".
    private static let meantContinuations: Set<String> = [
        "to", "it", "that", "this", "what", "was", "is", "by", "for", "when", "every", "all", "no", "well",
    ]

    private static let sentencePunctuation = CharacterSet(charactersIn: ",.?!;:\n")

    /// "meet at 3 pm wait no 4 pm" → "meet at 4 pm". Only for text with no punctuation in it
    /// anywhere, which is what a recognizer that does not punctuate hands over: in punctuated
    /// text "there's actually no way" and "that's what I meant" are ordinary sentences, and
    /// real corrections are set off by commas the Mac's rules already read.
    private func repairUnpunctuatedCorrections(_ text: String) -> String {
        guard text.rangeOfCharacter(from: Self.sentencePunctuation) == nil else { return text }
        var output = text
        for cue in Self.unpunctuatedCues {
            let escaped = NSRegularExpression.escapedPattern(for: cue).replacingOccurrences(of: " ", with: #"[ \t]+"#)
            // The slot being corrected is the word (or "3 pm") right before the cue, and a
            // replacement has to follow it.
            let pattern = #"(?i)(?<![\p{L}\p{N}])(\d+[ \t]*(?:am|pm)|[\p{L}\p{N}'’-]+(?:[ \t]+(?:am|pm))?)[ \t]+"#
                + escaped + #"[ \t]+(?=([\p{L}\p{N}'’-]+))"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for _ in 0..<4 {
                let range = NSRange(output.startIndex..., in: output)
                guard let match = regex.firstMatch(in: output, range: range),
                      let whole = Range(match.range, in: output),
                      let slot = Range(match.range(at: 1), in: output),
                      let next = Range(match.range(at: 2), in: output) else { break }
                if cue == "i meant", Self.meantContinuations.contains(output[next].lowercased()) { break }
                // The slot never reaches back over the cue itself ("no wait no wait").
                if cue.split(separator: " ").contains(where: { $0 == output[slot].lowercased() }) { break }
                output.replaceSubrange(whole, with: "")
            }
        }
        // "wait no" with nothing before it to correct: only the cue goes.
        output = replaceRegex(#"(?i)^[ \t]*wait[ \t]+no[ \t]+(?=\S)"#, in: output, with: "")
        return output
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

    private func normalizeWhitespaceAndPunctuation(_ text: String) -> String {
        var output = text
        output = replaceRegex(#"[ \t]{2,}"#, in: output, with: " ")
        output = replaceRegex(#"[ \t]+([,;:!?])"#, in: output, with: "$1")
        // A period only loses the space before it when it ends something: " .env" stays.
        output = replaceRegex(#"[ \t]+\.(?![\p{L}\p{N}_./])"#, in: output, with: ".")
        // A missing space after a comma or semicolon. Numbers ("1,000") are left alone.
        output = replaceRegex(#"([,;])(\p{L})"#, in: output, with: "$1 $2")
        output = replaceRegex(#"^[,;:\s]+"#, in: output, with: "")
        output = replaceRegex(#",[ \t]*([.!?])"#, in: output, with: "$1")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func applyAutoCapitalization(_ text: String) -> String {
        var chars = Array(text)
        var shouldCapitalize = true

        for i in chars.indices {
            let ch = chars[i]
            if shouldCapitalize && ch.isLetter {
                // A line that opens with a filename or an address keeps its own spelling.
                if !Self.startsLiteralToken(chars, at: i) {
                    let upper = String(ch).uppercased()
                    if let first = upper.first, upper.count == 1 {
                        chars[i] = first
                    }
                }
                shouldCapitalize = false
            } else if ch == "!" || ch == "?" || ch == "\n" {
                shouldCapitalize = true
            } else if ch == "." {
                // Only capitalize after a period if followed by whitespace/newline (not inside emails/URLs).
                let nextIndex = i + 1
                if nextIndex < chars.count && (chars[nextIndex].isWhitespace || chars[nextIndex].isNewline) {
                    shouldCapitalize = true
                }
            } else if !ch.isWhitespace && ch != "\"" && ch != "'" && ch != "(" && ch != "“" && ch != "‘" {
                shouldCapitalize = false
            }
        }

        var output = String(chars)
        // Capitalize standalone pronoun "i" and contractions "i'm", "i'll", "i've", "i'd".
        // Never inside an address, a path or "i.e.".
        output = replaceRegex(#"(?<![\p{L}\p{N}_.@/'’-])i(?![\p{L}\p{N}_@/'’-]|\.\p{L})"#, in: output, with: "I")
        output = replaceRegex(#"(?<![\p{L}\p{N}_.@/'’-])i(['’])(m|ll|ve|d)\b"#, in: output, with: "I$1$2")
        return output
    }

    /// Whether the word starting at `index` is something written exactly as it is: an email
    /// address, a URL, a filename or a path ("package.json", "raj@yap.app", "src/main.swift").
    private static func startsLiteralToken(_ chars: [Character], at index: Int) -> Bool {
        var end = index
        while end < chars.count, !chars[end].isWhitespace { end += 1 }
        var token = String(chars[index..<end])
        while let last = token.last, ".,!?;:".contains(last) { token.removeLast() }
        guard token.count > 1 else { return false }
        if token.contains("@") || token.contains("/") || token.contains("_") { return true }
        // A dot inside the word: "package.json", "fal.ai". Not "e.g" style initials.
        if let dot = token.firstIndex(of: "."), dot != token.startIndex {
            let after = token[token.index(after: dot)...]
            return after.count >= 2 && after.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." }
        }
        return false
    }

    private func applySmartPunctuation(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return "" }
        if ".!?\"')]:”’…".contains(last) {
            return trimmed
        }
        // A list or several paragraphs is laid out on purpose: leave its last line alone.
        if trimmed.contains("\n") {
            return trimmed
        }

        // Check if the final sentence looks like a question.
        let lastSentence = trimmed
            .components(separatedBy: CharacterSet(charactersIn: ".!?\n"))
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? trimmed.lowercased()

        let questionStarters = [
            "who ", "what ", "where ", "when ", "why ", "how ",
            "is ", "are ", "was ", "were ", "can ", "could ",
            "would ", "should ", "do ", "does ", "did ", "will ", "have ", "has "
        ]
        if questionStarters.contains(where: { lastSentence.hasPrefix($0) }) {
            return trimmed + "?"
        }

        // "I can just talk and then": the speaker stopped mid-thought, so nothing closes it.
        if YapMacFormatter.endsOpen(trimmed) {
            return trimmed
        }

        // Only add a period if there are at least 3 words (avoid over-punctuating single-word inputs).
        let words = trimmed.split(whereSeparator: { $0.isWhitespace })
        if words.count >= 3 {
            return trimmed + "."
        }
        return trimmed
    }

    private func replaceRegex(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
