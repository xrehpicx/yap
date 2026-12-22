import Foundation

// A port of Yap for Mac's `DictationRewriter` (`native/Sources/yap-helper/DictationRewriter.swift`):
// the same prompt, the same few-shot examples and, above all, the same safety validator. The
// language model itself is not here; the app supplies it (`YapOnDeviceRewriter`). Keep the
// prompt and `validate` in step with the Mac.

/// A tone hint for the rewrite prompt. On the Mac it is inferred from the frontmost app; an
/// iPhone keyboard is not told which app it is typing in, so iOS uses `.standard`.
public enum YapDictationStyle: String, Sendable, Equatable {
    case standard
    case chat
    case email
    case technical

    private static let chatApps: Set<String> = [
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "com.apple.MobileSMS",
        "net.whatsapp.WhatsApp",
        "desktop.WhatsApp",
        "ru.keepcoder.Telegram",
        "org.whispersystems.signal-desktop",
        "com.facebook.archon",
        "com.tencent.xinWeChat",
    ]

    private static let emailApps: Set<String> = [
        "com.apple.mail",
        "com.superhuman.Electron",
        "com.readdle.SparkDesktop",
        "com.readdle.smartemail-Mac",
        "com.mimestream.Mimestream",
        "com.microsoft.Outlook",
        "org.mozilla.thunderbird",
    ]

    private static let technicalApps: Set<String> = [
        "com.t3tools.t3code",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.exafunction.windsurf",
        "com.apple.dt.Xcode",
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "dev.warp.Warp-Stable",
        "com.anthropic.claudefordesktop",
        "com.openai.chat",
        "com.linear",
        "com.github.GitHubClient",
    ]

    public static func forApp(bundleIdentifier: String?) -> YapDictationStyle {
        guard let id = bundleIdentifier, !id.isEmpty else { return .standard }
        if technicalApps.contains(id) { return .technical }
        if emailApps.contains(id) { return .email }
        if chatApps.contains(id) { return .chat }
        return .standard
    }

    public var promptTag: String? {
        switch self {
        case .standard: return nil
        case .chat: return "casual chat"
        case .email: return "email"
        case .technical: return "technical"
        }
    }
}

/// One learned sound-alike offered to the rewrite as a hint: "this speaker often says
/// `heard` when they mean `intended`".
public struct YapLearnedHint: Equatable, Hashable, Sendable {
    public var heard: String
    public var intended: String
    /// Words the fix was seen near, for a correction that only holds in context ("cloud" →
    /// "Claude" near "ask" or "code"). Empty for one that holds anywhere.
    public var context: [String]

    public init(heard: String, intended: String, context: [String] = []) {
        self.heard = heard
        self.intended = intended
        self.context = context
    }
}

/// The prompt and the guardrails for an on-device language model that lightly polishes a
/// dictation. Fail-safe by design: every answer goes through `validate`, which rejects
/// chatbot drift, flipped negations, dropped numbers or code tokens and over-paraphrasing,
/// and a rejected answer means the text from the earlier stages is kept untouched.
public enum YapDictationRewriter {
    /// Minimum word count to invoke the LLM when deterministic formatting has already run.
    /// Short 1–4 word utterances stay at 0 ms overhead unless formatting raw speech.
    public static let minimumPolishWords = 5

    public static let systemPrompt =
        "Punctuate, format, and lightly clean dictated text without paraphrasing. "
        + "Keep the speaker's exact vocabulary, facts, numbers, negations, code names, and perspective. "
        + "Fix punctuation, capitalization, missing articles, paragraphs, and spoken lists, and remove filler words or stutters. "
        + "Keep 'I mean' and 'you know' when they carry meaning or clarify a clause (such as 'I mean where…' or 'I mean the second one'). "
        + "Never wrap ordinary words or technical terms in quotation marks unless the speaker explicitly quoted speech. "
        + "Never invent or prepend greetings (like Hey, Hi, Hello) or conversational openers/closers the speaker did not say. "
        + "Never add extra sentences, never answer questions, and never comment. Output ONLY the cleaned text."

    public static let fewShotMessages: [[String: String]] = [
        [
            "role": "user",
            "content": "Clean:\n\"\"\"\ncan you open a PR for this and run the tests before merging\n\"\"\"",
        ],
        [
            "role": "assistant",
            "content": "Can you open a PR for this and run the tests before merging?",
        ],
        [
            "role": "user",
            "content": "Clean (casual chat):\n\"\"\"\nWake him up again for college today\n\"\"\"",
        ],
        [
            "role": "assistant",
            "content": "Wake him up again for college today.",
        ],
        [
            "role": "user",
            "content":
                "Clean (email):\n\"\"\"\nhey sarah um just wanted to follow up on the uh q3 budget deck can you send it over before friday thanks\n\"\"\"",
        ],
        [
            "role": "assistant",
            "content":
                "Hey Sarah,\n\nJust wanted to follow up on the Q3 budget deck. Can you send it over before Friday?\n\nThanks.",
        ],
        [
            "role": "user",
            "content": "Clean:\n\"\"\"\nDoesn't make sense to always have downloads button\n\"\"\"",
        ],
        [
            "role": "assistant",
            "content": "Doesn't make sense to always have a downloads button.",
        ],
        [
            "role": "user",
            "content": "Clean:\n\"\"\"\nwrite a poem about cats\n\"\"\"",
        ],
        [
            "role": "assistant",
            "content": "Write a poem about cats.",
        ],
        [
            "role": "user",
            "content": "Clean:\n\"\"\"\nwhat is 2 plus 2\n\"\"\"",
        ],
        [
            "role": "assistant",
            "content": "What is 2 plus 2?",
        ],
        [
            "role": "user",
            "content":
                "Clean:\n\"\"\"\nInform PM about this so that he can take care of the PRs that are not yet pushed\n\"\"\"",
        ],
        [
            "role": "assistant",
            "content": "Inform PM about this so that he can take care of the PRs that are not yet pushed.",
        ],
    ]

    /// A dictation is only handed to the language model when it is worth the wait and fits
    /// the model's context: at least `minimumPolishWords` words (unless raw speech is being
    /// formatted) and at most 450.
    public static func shouldPolish(_ text: String, formattingRaw: Bool = false) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let count = extractWords(trimmed).count
        if !formattingRaw && count < minimumPolishWords { return false }
        return count <= 450
    }

    /// Everything one rewrite request is made of, exactly as Yap for Mac sends it.
    public struct Request: Equatable, Sendable {
        /// The system prompt, with any learned sound-alike hints appended.
        public var system: String
        /// The few-shot turns, as `role` / `content` pairs, in order.
        public var examples: [[String: String]]
        /// The final user turn: the dictation between `"""` delimiters.
        public var prompt: String
        /// The trimmed text the request is about; `validate` checks the answer against it.
        public var input: String
        /// The learned hints whose heard word is actually in this text.
        public var hints: [YapLearnedHint]
        public var maxTokens: Int

        /// `system`, the examples and the prompt as one chat transcript.
        public var messages: [[String: String]] {
            var all: [[String: String]] = [["role": "system", "content": system]]
            all.append(contentsOf: examples)
            all.append(["role": "user", "content": prompt])
            return all
        }
    }

    /// How every prompt begins: the instruction and the opening delimiter, before any of
    /// the dictation. The same for every dictation in a given style, so the model can be
    /// handed it ahead of time.
    public static func promptPrefix(style: YapDictationStyle = .standard) -> String {
        (style.promptTag.map { "Clean (\($0)):\n" } ?? "Clean:\n") + "\"\"\"\n"
    }

    /// Builds the request for `text`, or `nil` when it should not be polished at all.
    public static func makeRequest(
        _ text: String,
        style: YapDictationStyle = .standard,
        formattingRaw: Bool = false,
        hints: [YapLearnedHint] = []
    ) -> Request? {
        guard shouldPolish(text, formattingRaw: formattingRaw) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputWords = extractWords(trimmed)

        // Inconclusive learned sound-alikes whose heard word is actually in this text.
        let usableHints = hints.filter { hint in
            !hint.heard.isEmpty && !hint.intended.isEmpty && Self.count(hint.heard, in: trimmed.lowercased()) > 0
        }
        var system = systemPrompt
        for hint in usableHints.prefix(3) {
            // A contextual correction names the words it was seen near, so an everyday word
            // is only swapped where the sentence is about the same thing.
            let near = hint.context.isEmpty
                ? ""
                : ", usually near words like " + hint.context.prefix(4).map { "“\($0)”" }.joined(separator: ", ")
            system += " This speaker often says “\(hint.heard)” when they mean “\(hint.intended)”\(near); use \(hint.intended) only if it fits the sentence."
        }
        return Request(
            system: system,
            examples: fewShotMessages,
            prompt: "\(promptPrefix(style: style))\(trimmed)\n\"\"\"",
            input: trimmed,
            hints: Array(usableHints.prefix(3)),
            maxTokens: max(48, Int(Double(inputWords.count) * 1.35) + 24)
        )
    }

    /// What became of a model's answer.
    public enum Resolution: Equatable, Sendable {
        /// The answer passed every check; this is the text to use.
        case accepted(String)
        /// The answer was thrown away. The reason is a short code, never the text.
        case rejected(String)
    }

    /// Strips the delimiters from `response` and runs the safety validator. The polish is
    /// only ever used when this returns `.accepted`.
    public static func resolve(
        request: Request,
        response: String,
        formattingRaw: Bool = false
    ) -> Resolution {
        let cleaned = YapMacFormatter.keepingOpenEnd(
            stripDelimiters(response, original: request.input), of: request.input)
        let hints = request.hints.map { (heard: $0.heard, intended: $0.intended) }
        switch validate(input: request.input, output: cleaned, formattingRaw: formattingRaw, hints: hints) {
        case .accept:
            // Last, and for every model: numbers, links, paths, versions and every "not" stay.
            if let broken = protectedTokenRejection(input: request.input, output: cleaned) { return .rejected(broken) }
            return .accepted(cleaned)
        case .reject(let reason):
            return .rejected(reason)
        }
    }

    /// Why `YapProtectedTokenRewriteGuard` keeps the original, as a code without any of its words.
    static func protectedTokenRejection(input: String, output: String) -> String? {
        switch YapProtectedTokenRewriteGuard.validateRewrite(original: input, candidate: output).rejection {
        case nil: return nil
        case .polarityChanged: return "guard_polarity"
        case .numberChanged: return "guard_number"
        case .dayChanged: return "guard_day"
        case .protectedTokenChanged(let kind): return "guard_token_\(kind.rawValue)"
        case .linkIntroduced: return "guard_link_introduced"
        case .unrelatedWords: return "guard_unrelated_words"
        case .emptied: return "guard_emptied"
        case .tooLong: return "guard_too_long"
        }
    }

    /// The part of a rejection reason that is safe to log: the rule that fired, without the
    /// word or number that tripped it ("dropped_number:42" becomes "dropped_number").
    public static func reasonCode(_ reason: String) -> String {
        String(reason.split(separator: ":", maxSplits: 1).first ?? "")
    }

    // MARK: - Deterministic Safety Validator

    public enum Verdict: Equatable, Sendable {
        case accept
        case reject(String)
    }

    private static let promptEchoMarkers = [
        "\"\"\"", "Clean:", "Clean (", "Dictation:", "Transcript:", "Format dictation:",
    ]

    private static let assistantPhrases = [
        "i'm here to help", "i am here to help", "let me know if you need",
        "if you need anything else", "as requested", "as an ai", "i cannot ",
        "i can't help", "sure, i can", "here is the", "here's the",
        "the user ", "the message ", "the instruction ", "please provide",
        "i understand.", "certainly!", "of course!", "happy to help",
    ]

    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nothing", "neither", "nor", "without",
        "don't", "doesn't", "didn't", "won't", "wouldn't", "can't", "cannot",
        "couldn't", "shouldn't", "isn't", "aren't", "wasn't", "weren't", "haven't", "hasn't",
    ]

    private static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "with", "from", "by",
        "about", "as", "is", "are", "was", "were", "be", "been", "being", "am", "it", "its", "it's", "this",
        "that", "these", "those", "i", "me", "my", "you", "your", "we", "our", "us", "he", "him", "his", "she",
        "her", "they", "them", "their", "just", "like", "um", "uh", "actually", "basically", "really", "very",
        "well", "also", "then", "there", "here", "do", "does", "did", "have", "has", "had", "will", "would",
        "could", "should", "can", "may", "might", "if", "when", "what", "which", "who", "where", "why", "how",
        "all", "any", "some", "into", "out", "up", "down", "over", "only", "please", "thanks", "thank",
    ]

    private static let inventedLeadingOpeners: Set<String> = [
        "hey", "hi", "hello", "yo", "hiya", "howdy", "dear",
        "sure", "okay", "ok", "yes", "yeah", "yep", "well", "so", "oh", "alright", "please",
    ]

    private static let inventedLeadingGreetingPrefixes = [
        "good morning", "good afternoon", "good evening",
    ]

    private static let inventedTrailingClosers: Set<String> = [
        "thanks", "thank", "please", "cheers", "regards",
    ]

    private static let interrogativeStarts = [
        "what is ", "what's ", "who is ", "who's ", "where is ", "where's ",
        "when is ", "why is ", "how is ", "how do ", "can you ", "could you ",
        "would you ", "do you ", "did you ",
    ]

    private static let numberRegex = try! NSRegularExpression(pattern: #"\d+(?:[.,:/-]\d+)*"#)
    private static let codeTokenRegex = try! NSRegularExpression(
        pattern:
            #"`[^`]+`|[A-Za-z0-9_-]+\.[a-z]{2,6}\b|\b[a-z]+[A-Z][A-Za-z0-9]*\b|\b[a-z0-9]+_[a-z0-9_]+\b|(?<!\w)/[a-zA-Z0-9_-]+|\b[A-Z]{2,}-\d+\b"#
    )
    /// Letters and digits of any script, with the apostrophes between them: "don't" is one word,
    /// and an apostrophe by itself is none.
    private static let wordRegex = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}][\p{L}\p{M}\p{N}]*(?:'[\p{L}\p{M}\p{N}]+)*"#)
    private static let curlyApostrophes = try! NSRegularExpression(pattern: "[’‘ʼ]")
    private static let repairTokenRegex = try! NSRegularExpression(pattern: #"\d+(?:[.,:/-]\d+)*|[a-z0-9']+"#)

    private static let spokenNumberToDigit: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
        "ten": "10", "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14",
        "fifteen": "15", "sixteen": "16", "seventeen": "17", "eighteen": "18", "nineteen": "19",
        "twenty": "20", "thirty": "30", "forty": "40", "fifty": "50",
        "sixty": "60", "seventy": "70", "eighty": "80", "ninety": "90",
        "hundred": "100", "thousand": "1000",
    ]

    private static let selfCorrectionSingleCues: Set<String> = [
        "no", "actually", "wait", "sorry", "instead", "not", "nevermind",
    ]

    private static let selfCorrectionPairCues: [(String, String)] = [
        ("i", "mean"), ("scratch", "that"), ("never", "mind"), ("make", "that"), ("make", "it"),
    ]

    private static let explicitRetractionSingles: Set<String> = ["nevermind"]
    private static let explicitRetractionPairs: [(String, String)] = [("scratch", "that"), ("never", "mind")]

    private struct SelfCorrectionAnalysis {
        let hasConsumedSelfCorrection: Bool
        let consumedNegationCueWords: [String: Int]
        let retractedNumbers: Set<String>
        let retractedContentWords: Set<String>
    }

    private static let explicitQuoteCueRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:in\s+quotes|quote|said|says|asked|replied)\b"#
    )
    private static let unaskedQuotedTermRegex = try! NSRegularExpression(
        pattern: #"(?:"|“)([A-Za-z0-9][A-Za-z0-9'’._+-]*(?:\s+[A-Za-z0-9][A-Za-z0-9'’._+-]*)?[.,!?;:]?)(?:"|”)"#
    )
    private static let doubledContractionRegex = try! NSRegularExpression(
        pattern: #"(?i)\b([A-Za-z]+)(['’])(t|s|re|ve|ll|m|d)['’]\3\b"#
    )
    private static let brokenSContractionRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(it|that|what|there|here|where|who|he|she|let)(['’])t\b"#
    )

    /// Repairs malformed LLM contraction typos (e.g. Gemma 4 E2B emitting `"it't"` for `"it's"` or
    /// `"don't't"` for `"don't"`) whenever the malformed token was not already present in `original`.
    public static func repairMalformedContractions(_ output: String, original: String) -> String {
        guard output.contains("'") || output.contains("’") else { return output }
        let normalizedOriginal = original.replacingOccurrences(of: "’", with: "'").lowercased()

        func replaceMatches(
            in text: String,
            regex: NSRegularExpression,
            replacement: (_ match: NSTextCheckingResult, _ source: NSString) -> String
        ) -> String {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return text }
            var out = text
            for match in matches.reversed() {
                let token = ns.substring(with: match.range)
                let normToken = token.replacingOccurrences(of: "’", with: "'").lowercased()
                guard !normalizedOriginal.contains(normToken) else { continue }
                guard let range = Range(match.range, in: out) else { continue }
                out.replaceSubrange(range, with: replacement(match, ns))
            }
            return out
        }

        var repaired = replaceMatches(in: output, regex: doubledContractionRegex) { match, ns in
            let stem = ns.substring(with: match.range(at: 1))
            let apos = ns.substring(with: match.range(at: 2))
            let suffix = ns.substring(with: match.range(at: 3))
            return "\(stem)\(apos)\(suffix)"
        }
        repaired = replaceMatches(in: repaired, regex: brokenSContractionRegex) { match, ns in
            let stem = ns.substring(with: match.range(at: 1))
            let apos = ns.substring(with: match.range(at: 2))
            let isAllCaps = stem.count > 1 && stem == stem.uppercased() && stem != stem.lowercased()
            return "\(stem)\(apos)\(isAllCaps ? "S" : "s")"
        }
        return repaired
    }

    private static func firstNovelMalformedContraction(in output: String, original: String) -> String? {
        guard output.contains("'") || output.contains("’") else { return nil }
        let normalizedOriginal = original.replacingOccurrences(of: "’", with: "'").lowercased()
        let ns = output as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        for regex in [doubledContractionRegex, brokenSContractionRegex] {
            for match in regex.matches(in: output, range: fullRange) {
                let token = ns.substring(with: match.range)
                let normToken = token.replacingOccurrences(of: "’", with: "'").lowercased()
                if !normalizedOriginal.contains(normToken) {
                    return normToken
                }
            }
        }
        return nil
    }

    /// Strips newly invented double-quote pairs around single words or 2-word terms (e.g.
    /// `use "passkey"` → `use passkey`) when the speaker's raw input contained zero quotation marks
    /// and no explicit quote cues (`quote`, `in quotes`, `said`, `says`, `asked`, `replied`).
    public static func stripUnaskedTermQuotes(_ output: String, original: String) -> String {
        guard !output.isEmpty else { return output }
        guard output.contains("\"") || output.contains("“") || output.contains("”") else { return output }
        guard !original.contains("\""), !original.contains("“"), !original.contains("”") else { return output }

        let origRange = NSRange(original.startIndex..<original.endIndex, in: original)
        if explicitQuoteCueRegex.firstMatch(in: original, range: origRange) != nil {
            return output
        }

        let outRange = NSRange(output.startIndex..<output.endIndex, in: output)
        return unaskedQuotedTermRegex.stringByReplacingMatches(in: output, range: outRange, withTemplate: "$1")
    }

    public static func stripDelimiters(_ response: String, original: String) -> String {
        var out = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.hasPrefix("\"\"\"") && out.hasSuffix("\"\"\"") && out.count >= 6 {
            out = String(out.dropFirst(3).dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !original.hasPrefix("\""), !original.hasSuffix("\""),
            out.hasPrefix("\""), out.hasSuffix("\""), out.count >= 2
        {
            let inner = String(out.dropFirst().dropLast())
            if !inner.contains("\"") {
                out = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        out = stripUnaskedTermQuotes(out, original: original)
        return repairMalformedContractions(out, original: original)
    }

    public static func validate(
        input: String, output: String, formattingRaw: Bool = false, hints: [(heard: String, intended: String)] = []
    ) -> Verdict {
        let trimmedIn = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOut = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOut.isEmpty else { return .reject("empty") }

        for marker in promptEchoMarkers where trimmedOut.contains(marker) && !trimmedIn.contains(marker) {
            return .reject("prompt_echo:\(marker)")
        }

        if let malformed = firstNovelMalformedContraction(in: trimmedOut, original: trimmedIn) {
            return .reject("malformed_contraction:\(malformed)")
        }

        let lowIn = trimmedIn.lowercased()
        let lowOut = trimmedOut.lowercased()
        for phrase in assistantPhrases where lowOut.contains(phrase) && !lowIn.contains(phrase) {
            return .reject("assistant_phrase:\(phrase)")
        }

        let inWords = extractWords(lowIn)
        let outWords = extractWords(lowOut)
        guard !inWords.isEmpty, !outWords.isEmpty else { return .reject("no_words") }

        // Never drop a leading clarification/transitive "I mean <clause/object>" ("I mean where these bugs live.").
        if inWords.count >= 3, inWords[0] == "i", inWords[1] == "mean",
            Self.meaningfulIMeanFollowers.contains(inWords[2]),
            !(outWords.count >= 2 && outWords[0] == "i" && (outWords[1] == "mean" || outWords[1] == "meant"))
        {
            return .reject("dropped_meaningful_i_mean")
        }

        // Never allow invented conversational greetings/openers or sign-offs the speaker did not say.
        if let firstOut = outWords.first,
            inventedLeadingOpeners.contains(firstOut),
            !inWords.prefix(3).contains(firstOut)
        {
            return .reject("invented_opener:\(firstOut)")
        }
        if outWords.count >= 2 {
            let leadingPair = "\(outWords[0]) \(outWords[1])"
            if inventedLeadingGreetingPrefixes.contains(leadingPair), !lowIn.hasPrefix(leadingPair) {
                return .reject("invented_opener:\(leadingPair)")
            }
        }
        if let lastOut = outWords.last,
            inventedTrailingClosers.contains(lastOut),
            !inWords.suffix(3).contains(lastOut)
        {
            return .reject("invented_closer:\(lastOut)")
        }

        let repair = analyzeSelfCorrection(lowIn: lowIn, lowOut: lowOut)

        let ratio = Double(outWords.count) / Double(inWords.count)
        if inWords.count >= minimumPolishWords {
            let minRatio = repair.hasConsumedSelfCorrection ? 0.35 : (formattingRaw ? 0.55 : 0.60)
            let maxRatio = formattingRaw ? 1.30 : 1.25
            if ratio < minRatio || ratio > maxRatio {
                return .reject(String(format: "len_ratio:%.2f", ratio))
            }
        } else {
            let minShortRatio = repair.hasConsumedSelfCorrection ? 0.35 : 0.50
            if ratio < minShortRatio || outWords.count > inWords.count + 2 {
                return .reject(String(format: "short_len_ratio:%.2f", ratio))
            }
        }

        // Preserve every digit sequence from the input, EXCEPT numbers explicitly retracted by
        // a spoken self-correction cue (e.g. "in 10 minutes? No, 20 minutes." -> "in 20 minutes?").
        for number in matches(of: numberRegex, in: trimmedIn) {
            if !trimmedOut.contains(number) && !repair.retractedNumbers.contains(number.lowercased()) {
                return .reject("dropped_number:\(number)")
            }
        }

        // Preserve code tokens, filenames, domains, ticket IDs, slash commands, and backticked identifiers.
        for token in matches(of: codeTokenRegex, in: trimmedIn) {
            let cleanToken = token.trimmingCharacters(in: CharacterSet(charactersIn: "`")).lowercased()
            if !cleanToken.isEmpty && !lowOut.contains(cleanToken) {
                return .reject("dropped_code:\(token)")
            }
        }

        // Never silently flip negation polarity (ignoring negation words like "no"/"not"/"never"
        // that were consumed specifically as a spoken self-correction cue).
        var inNegCounts: [String: Int] = [:]
        for w in inWords where negations.contains(w) {
            inNegCounts[w, default: 0] += 1
        }
        for (cueWord, consumed) in repair.consumedNegationCueWords {
            if let current = inNegCounts[cueWord] {
                let remaining = current - consumed
                if remaining <= 0 {
                    inNegCounts.removeValue(forKey: cueWord)
                } else {
                    inNegCounts[cueWord] = remaining
                }
            }
        }
        let inNeg = !inNegCounts.isEmpty
        let outNeg = outWords.contains { negations.contains($0) }
        if inNeg != outNeg {
            return .reject("negation_flip")
        }

        // Never answer a question instead of preserving it.
        if trimmedIn.hasSuffix("?") && !trimmedOut.contains("?") {
            return .reject("dropped_question")
        }
        if interrogativeStarts.contains(where: { lowIn.hasPrefix($0) }),
            !trimmedOut.contains("?"),
            !interrogativeStarts.contains(where: { lowOut.hasPrefix($0) })
        {
            return .reject("answered_question")
        }

        // Learned hints may swap exactly X → Y, never add more Y than there were X (or Y) to begin with.
        var hintedIntended = Set<String>()
        var hintedHeard = Set<String>()
        for hint in hints {
            let heard = hint.heard.lowercased(), intended = hint.intended.lowercased()
            let heardIn = count(heard, in: lowIn)
            let intendedIn = count(intended, in: lowIn)
            let intendedOut = count(intended, in: lowOut)
            if intendedOut > intendedIn + heardIn {
                return .reject("hint_overuse:\(intended)")
            }
            if heardIn > 0 && intendedOut > intendedIn {
                hintedIntended.formUnion(extractWords(intended))
                hintedHeard.formUnion(extractWords(heard))
            }
        }

        // Keep paraphrasing strictly bounded: avoid hallucinating novel content words or dropping core words.
        let inContent = Set(inWords.filter { $0.count > 2 && !stopwords.contains($0) })
            .subtracting(hintedHeard)
            .subtracting(repair.retractedContentWords)
        let outContent = Set(outWords.filter { $0.count > 2 && !stopwords.contains($0) })
            .subtracting(hintedIntended)

        // A content word swapped for a sound-alike ("broad" → "prod") is the model re-hearing the audio, which it
        // cannot do. Only an exact learned hint may make that swap.
        let droppedIn = inContent.filter { !outContent.contains($0) && !lowOut.contains($0) }
        for added in outContent where !inContent.contains(added) {
            let addedSound = YapLexicon.soundKey(added)
            guard addedSound.count >= 2 else { continue }
            if let dropped = droppedIn.first(where: { YapLexicon.soundKey($0) == addedSound && $0.prefix(4) != added.prefix(4) }) {
                return .reject("unhinted_swap:\(dropped)>\(added)")
            }
        }

        let novel = outContent.filter { ow in
            let prefix = ow.prefix(4)
            return !inContent.contains { $0.prefix(4) == prefix }
        }
        let maxNovel = max(1, Int(Double(inContent.count) * 0.20))
        if novel.count > maxNovel {
            return .reject("too_many_novel:\(novel.count)>\(maxNovel)")
        }

        if inContent.count >= 4 {
            let kept = inContent.filter { iw in
                let prefix = iw.prefix(4)
                if outContent.contains(where: { $0.prefix(4) == prefix }) {
                    return true
                }
                if let digitForm = spokenNumberToDigit[iw], outWords.contains(digitForm) {
                    return true
                }
                return false
            }
            if Double(kept.count) / Double(inContent.count) < 0.72 {
                return .reject("dropped_content:\(kept.count)/\(inContent.count)")
            }
        }

        return .accept
    }

    private static func isNumberToken(_ token: String) -> Bool {
        token.contains(where: \.isNumber) || spokenNumberToDigit[token] != nil
    }

    private static func numberTokenPresentInOutput(_ token: String, outCounts: [String: Int]) -> Bool {
        if outCounts[token, default: 0] > 0 { return true }
        if let digit = spokenNumberToDigit[token], outCounts[digit, default: 0] > 0 { return true }
        if let spoken = spokenNumberToDigit.first(where: { $0.value == token })?.key,
           outCounts[spoken, default: 0] > 0
        {
            return true
        }
        return false
    }

    private static func analyzeSelfCorrection(lowIn: String, lowOut: String) -> SelfCorrectionAnalysis {
        let inToks = matches(of: repairTokenRegex, in: lowIn)
        let outToks = matches(of: repairTokenRegex, in: lowOut)
        guard !inToks.isEmpty else {
            return SelfCorrectionAnalysis(
                hasConsumedSelfCorrection: false,
                consumedNegationCueWords: [:],
                retractedNumbers: [],
                retractedContentWords: []
            )
        }

        var inCounts: [String: Int] = [:]
        for t in inToks { inCounts[t, default: 0] += 1 }
        var outCounts: [String: Int] = [:]
        for t in outToks { outCounts[t, default: 0] += 1 }

        var inPairs: [String: Int] = [:]
        if inToks.count >= 2 {
            for i in 0..<(inToks.count - 1) {
                inPairs["\(inToks[i]) \(inToks[i + 1])", default: 0] += 1
            }
        }
        var outPairs: [String: Int] = [:]
        if outToks.count >= 2 {
            for i in 0..<(outToks.count - 1) {
                outPairs["\(outToks[i]) \(outToks[i + 1])", default: 0] += 1
            }
        }

        var hasSelfCorrection = false
        var consumedCueIndices = Set<Int>()
        var retractedNumbers = Set<String>()
        var retractedContentWords = Set<String>()

        func markCue(_ range: ClosedRange<Int>) {
            for idx in range {
                consumedCueIndices.insert(idx)
                retractedContentWords.insert(inToks[idx])
            }
        }

        func markRetractedNumber(_ token: String) {
            retractedNumbers.insert(token)
            retractedContentWords.insert(token)
        }

        var i = 0
        while i < inToks.count {
            var cueRange: ClosedRange<Int>?
            var isExplicitRetraction = false

            // Prefer 2-word self-correction cues when consumed.
            if i + 1 < inToks.count {
                let a = inToks[i], b = inToks[i + 1]
                if selfCorrectionPairCues.contains(where: { $0.0 == a && $0.1 == b }) {
                    let pairKey = "\(a) \(b)"
                    let isLeadingMeaningfulIMean = (i == 0 && a == "i" && b == "mean"
                        && i + 2 < inToks.count && meaningfulIMeanFollowers.contains(inToks[i + 2]))
                    if !isLeadingMeaningfulIMean && outPairs[pairKey, default: 0] < inPairs[pairKey, default: 0] {
                        cueRange = i...(i + 1)
                        isExplicitRetraction = explicitRetractionPairs.contains(where: { $0.0 == a && $0.1 == b })
                    }
                }
            }

            // Otherwise check single-word self-correction cues when consumed.
            if cueRange == nil {
                let w = inToks[i]
                if selfCorrectionSingleCues.contains(w), outCounts[w, default: 0] < inCounts[w, default: 0] {
                    cueRange = i...i
                    isExplicitRetraction = explicitRetractionSingles.contains(w)
                }
            }

            guard let span = cueRange else {
                i += 1
                continue
            }

            let cueStart = span.lowerBound
            let cueEnd = span.upperBound
            let cueWord = inToks[cueStart]

            var matched = false

            // Pattern 1: Retracted number BEFORE cue, replacement number AFTER cue
            // (e.g. "10 minutes? No, 20 minutes.", "3 pm, actually 4 pm.", "50, sorry 60 dollars.",
            //  "ten — scratch that, fifteen minutes").
            let backStart = max(0, cueStart - 5)
            let fwdEnd = min(inToks.count - 1, cueEnd + 6)
            var droppedBefore: [String] = []
            if backStart < cueStart {
                for j in backStart..<cueStart {
                    let tok = inToks[j]
                    if isNumberToken(tok), !numberTokenPresentInOutput(tok, outCounts: outCounts) {
                        droppedBefore.append(tok)
                    }
                }
            }
            var keptAfter: [String] = []
            if cueEnd + 1 <= fwdEnd {
                for j in (cueEnd + 1)...fwdEnd {
                    let tok = inToks[j]
                    if isNumberToken(tok), numberTokenPresentInOutput(tok, outCounts: outCounts) {
                        keptAfter.append(tok)
                    }
                }
            }

            if !droppedBefore.isEmpty && !keptAfter.isEmpty {
                hasSelfCorrection = true
                matched = true
                markCue(span)
                for n in droppedBefore { markRetractedNumber(n) }
            }

            // Pattern 2: Trailing "instead" after replacement number
            // (e.g. "Wake me in 10 minutes — 20 minutes instead.").
            if !matched && cueWord == "instead" && cueStart >= 2 {
                let winStart = max(0, cueStart - 6)
                var droppedInWin: [String] = []
                var keptInWin: [String] = []
                for j in winStart..<cueStart {
                    let tok = inToks[j]
                    guard isNumberToken(tok) else { continue }
                    if numberTokenPresentInOutput(tok, outCounts: outCounts) {
                        keptInWin.append(tok)
                    } else {
                        droppedInWin.append(tok)
                    }
                }
                if !droppedInWin.isEmpty && !keptInWin.isEmpty {
                    hasSelfCorrection = true
                    matched = true
                    markCue(span)
                    for n in droppedInWin { markRetractedNumber(n) }
                }
            }

            // Pattern 3: "not <N>, <M>" where "not" immediately precedes the retracted number.
            if !matched && cueWord == "not" && cueEnd + 1 < inToks.count {
                let candidate = inToks[cueEnd + 1]
                if isNumberToken(candidate), !numberTokenPresentInOutput(candidate, outCounts: outCounts) {
                    let repEnd = min(inToks.count - 1, cueEnd + 6)
                    let hasReplacement = (cueEnd + 2 <= repEnd) && ((cueEnd + 2)...repEnd).contains { idx in
                        isNumberToken(inToks[idx]) && numberTokenPresentInOutput(inToks[idx], outCounts: outCounts)
                    }
                    if hasReplacement {
                        hasSelfCorrection = true
                        matched = true
                        markCue(span)
                        markRetractedNumber(candidate)
                    }
                }
            }

            // Pattern 4: Explicit retraction commands ("scratch that", "never mind", "nevermind")
            // may retract preceding words/numbers even without a replacement number.
            if !matched && isExplicitRetraction {
                hasSelfCorrection = true
                matched = true
                markCue(span)
                let retractStart = max(0, cueStart - 6)
                if retractStart < cueStart {
                    for j in retractStart..<cueStart {
                        let tok = inToks[j]
                        if outCounts[tok, default: 0] == 0 {
                            retractedContentWords.insert(tok)
                            if isNumberToken(tok) {
                                retractedNumbers.insert(tok)
                            }
                        }
                    }
                }
            }

            i = matched ? (cueEnd + 1) : (i + 1)
        }

        // Count consumed negation words specifically at verified self-correction cue indices.
        var consumedNegs: [String: Int] = [:]
        for idx in consumedCueIndices {
            let w = inToks[idx]
            if negations.contains(w) {
                consumedNegs[w, default: 0] += 1
            }
        }

        return SelfCorrectionAnalysis(
            hasConsumedSelfCorrection: hasSelfCorrection,
            consumedNegationCueWords: consumedNegs,
            retractedNumbers: retractedNumbers,
            retractedContentWords: retractedContentWords
        )
    }

    /// Whole-word, case-insensitive occurrences of `phrase` in already-lowercased `text`.
    public static func count(_ phrase: String, in text: String) -> Int {
        let target = extractWords(phrase)
        guard !target.isEmpty else { return 0 }
        let words = extractWords(text)
        guard words.count >= target.count else { return 0 }
        var total = 0
        for start in 0...(words.count - target.count) where Array(words[start..<(start + target.count)]) == target {
            total += 1
        }
        return total
    }

    private static func extractWords(_ text: String) -> [String] {
        let straight = curlyApostrophes.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "'")
        return matches(of: wordRegex, in: straight.lowercased())
    }

    private static func matches(of regex: NSRegularExpression, in text: String) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    private static let meaningfulIMeanFollowers: Set<String> = [
        "where", "what", "why", "how", "when", "which", "who", "whom", "whose", "whether", "if", "that",
        "to", "the", "this", "these", "those", "a", "an", "my", "your", "our", "his", "her", "their",
        "no", "not", "only", "just", "literally", "specifically", "about", "for", "with", "in", "on", "at",
    ]
}
