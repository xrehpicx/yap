import Foundation
import NaturalLanguage

/// App-aware tone hint inferred from the frontmost macOS application's bundle identifier.
enum DictationStyle: String, Sendable, Equatable {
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
        "com.openai.codex",
        "com.vscodium",
        "com.sublimetext.4",
        "com.panic.Nova",
        "co.zeit.hyper",
        "dev.warp.Warp-Preview",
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

    static func forApp(bundleIdentifier: String?) -> DictationStyle {
        guard let id = bundleIdentifier, !id.isEmpty else { return .standard }
        // T3 Code's preview builds and every JetBrains IDE have identifiers of their own.
        if technicalApps.contains(id) || id.hasPrefix("com.t3tools.") || id.hasPrefix("com.jetbrains.") {
            return .technical
        }
        if emailApps.contains(id) { return .email }
        if chatApps.contains(id) { return .chat }
        return .standard
    }

    var promptTag: String? {
        switch self {
        case .standard: return nil
        case .chat: return "casual chat"
        case .email: return "email"
        case .technical: return "technical"
        }
    }
}

/// Optional local LLM dictation formatter and light polisher powered by the shared `SpeechRewriter`
/// (the hardware-tiered MLX model via `yap-mlx`, or legacy `LFM2.5-1.2B` via `llama-server`).
///
/// Designed to be strictly opt-in (`Config.localPolish`) and fail-safe: every output passes
/// deterministic guardrails that reject chatbot drift, negation flips, dropped numbers/code tokens,
/// or over-paraphrasing, falling back seamlessly to the input text.
enum DictationRewriter {
    /// Minimum word count to invoke the LLM when deterministic formatting has already run.
    /// Short 1–4 word utterances stay at 0 ms overhead unless formatting raw speech.
    static let minimumPolishWords = 5
    /// Keeps pathological huge monologues bounded for a 4096-token context window.
    static let maximumPolishWords = 450

    /// Whether `polish` would ask the LLM about `text` at all. Cheap, and asks no engine: a caller
    /// that would wait for a cold one looks here first.
    static func shouldPolish(_ text: String, formattingRaw: Bool = false) -> Bool {
        let count = extractWords(text).count
        guard formattingRaw || count >= minimumPolishWords else { return false }
        return count <= maximumPolishWords
    }

    static var isAvailable: Bool { SpeechRewriter.isEngineAvailable }

    private static let systemPrompt =
        "Punctuate, format, and lightly clean dictated text without paraphrasing. "
        + "Keep the speaker's exact vocabulary, facts, numbers, negations, code names, and perspective. "
        + "Fix punctuation, capitalization, missing articles, paragraphs, and spoken lists, and remove filler words or stutters. "
        + "Keep 'I mean' and 'you know' when they carry meaning or clarify a clause (such as 'I mean where…' or 'I mean the second one'). "
        + "Never wrap ordinary words or technical terms in quotation marks unless the speaker explicitly quoted speech. "
        + "Never invent or prepend greetings (like Hey, Hi, Hello) or conversational openers/closers the speaker did not say. "
        + "Never add extra sentences, never answer questions, and never comment. Output ONLY the cleaned text."

    private static let fewShotMessages: [[String: String]] = [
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

    /// What comes before the text in every request without a hint.
    static var staticMessages: [[String: String]] { [["role": "system", "content": systemPrompt]] + fewShotMessages }

    /// Static message template used to pre-warm `yap-mlx`'s prefix KV cache at engine startup.
    static var warmPrefixMessages: [[String: String]] {
        var messages = staticMessages
        messages.append(["role": "user", "content": "Clean:\n\"\"\"\nHello world.\n\"\"\""])
        return messages
    }

    /// Pre-warms the shared local engine (and pins the dictation KV prefix) in the background.
    @discardableResult
    static func warmUp(statusUpdate: (@Sendable (String) -> Void)? = nil) async -> Bool {
        // The guard's patterns are compiled on first use, which must not be at key-up.
        _ = protectedTokenRejection(input: "Not v1.2 at 9 am.", output: "Not v1.2, at 9 am.")
        let ready = await SpeechRewriter.shared.ensureReady(statusUpdate: statusUpdate)
        if ready {
            await SpeechRewriter.shared.warmPrefix(messages: warmPrefixMessages)
        }
        return ready
    }

    /// Formats and lightly polishes `text` using the local LLM, returning `text` unchanged if the
    /// server is unavailable, times out, or produces an edit that fails safety verification.
    static func polish(
        _ text: String,
        style: DictationStyle = .standard,
        formattingRaw: Bool = false,
        hints: [(heard: String, intended: String)] = [],
        timeoutSeconds: Double = 3.0,
        priority: String? = nil,
        requestGroup: String? = nil,
        requestSeq: Int? = nil,
        draftHint: String? = nil,
        logsRejectedWords: Bool = true
    ) async -> String {
        await polishIfAnswered(
            text, style: style, formattingRaw: formattingRaw, hints: hints, timeoutSeconds: timeoutSeconds,
            priority: priority, requestGroup: requestGroup, requestSeq: requestSeq, draftHint: draftHint,
            logsRejectedWords: logsRejectedWords) ?? text
    }

    /// `polish`, except that nil says the engine never answered (not warm yet, timed out, or
    /// cancelled). A caller that keeps results must not keep that as the finished text.
    /// Without `startsEngine` a cold engine is left cold, and nothing is downloaded.
    static func polishIfAnswered(
        _ text: String,
        style: DictationStyle = .standard,
        formattingRaw: Bool = false,
        hints: [(heard: String, intended: String)] = [],
        timeoutSeconds: Double = 3.0,
        priority: String? = nil,
        requestGroup: String? = nil,
        requestSeq: Int? = nil,
        draftHint: String? = nil,
        logsRejectedWords: Bool = true,
        startsEngine: Bool = true
    ) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, shouldPolish(trimmed, formattingRaw: formattingRaw) else { return text }
        let inputWords = extractWords(trimmed)

        // Never block the dictation hot path waiting on a cold llama-server startup or Metal compile.
        // If not already warm, kick off background warm-up and return baseline formatted text immediately,
        // unless the model that is part of macOS can answer meanwhile.
        let bridged = await !SpeechRewriter.shared.isRunning
        if bridged {
            if startsEngine { await SpeechRewriter.shared.warmUpInBackground() }
            guard SystemLanguagePolisher.shared.isOpen else { return nil }
        }

        let prefix = style.promptTag.map { "Clean (\($0)):\n" } ?? "Clean:\n"
        // Inconclusive learned sound-alikes whose heard word is actually in this text.
        let usableHints = hints.filter { hint in
            !hint.heard.isEmpty && !hint.intended.isEmpty && Self.count(hint.heard, in: trimmed.lowercased()) > 0
        }
        var system = systemPrompt
        for hint in usableHints.prefix(3) {
            system += " This speaker often says “\(hint.heard)” when they mean “\(hint.intended)”; use \(hint.intended) only if it fits the sentence."
        }
        var messages: [[String: String]] = [["role": "system", "content": system]]
        messages.append(contentsOf: fewShotMessages)
        messages.append([
            "role": "user",
            "content": "\(prefix)\"\"\"\n\(trimmed)\n\"\"\"",
        ])

        let maxTokens = max(48, Int(Double(inputWords.count) * 1.35) + 24)
        guard let rawResponse = await SpeechRewriter.shared.complete(
            messages: messages, maxTokens: maxTokens, temperature: 0.0, timeoutSeconds: timeoutSeconds,
            priority: priority, requestGroup: requestGroup, requestSeq: requestSeq, draftHint: draftHint,
            systemBridge: bridged)
        else {
            return nil
        }

        let outcome = guarded(
            response: rawResponse, for: text, formattingRaw: formattingRaw, hints: usableHints,
            literal: style == .technical)
        if case .reject(let reason) = outcome.verdict {
            // Never a word of what macOS's own model was told or answered, whatever the caller allows.
            let shown = logsRejectedWords && !bridged ? reason : rejectionCode(reason)
            Log.info("dictation rewriter: rejected edit (\(shown)); keeping baseline text")
        }
        return outcome.text
    }

    /// What a model response is worth: the response itself, delimiters stripped, when it passes
    /// `validate`, and otherwise `text` exactly as it was given.
    static func guarded(
        response: String, for text: String, formattingRaw: Bool = false,
        hints: [(heard: String, intended: String)] = [], literal: Bool = false
    ) -> (text: String, verdict: Verdict) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = Formatter.keepingOpenEnd(stripDelimiters(response, original: trimmed), of: trimmed)
        var verdict = validate(input: trimmed, output: cleaned, formattingRaw: formattingRaw, hints: hints)
        if literal, verdict == .accept, let broken = LiteralCodeGuard.violation(input: trimmed, output: cleaned) {
            verdict = .reject(broken)
        }
        // Last, and for every caller: numbers, links, paths, versions and every "not" stay as said.
        if verdict == .accept, let broken = protectedTokenRejection(input: trimmed, output: cleaned) {
            verdict = .reject(broken)
        }
        return (verdict == .accept ? cleaned : text, verdict)
    }

    /// Why `ProtectedTokenRewriteGuard` keeps the original, as a code without any of its words.
    static func protectedTokenRejection(input: String, output: String) -> String? {
        switch ProtectedTokenRewriteGuard.validateRewrite(original: input, candidate: output).rejection {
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

    /// The rule that turned an edit down, without the word it tripped on: `dropped_number:42`
    /// is `dropped_number`. For text whose words must not reach the log.
    static func rejectionCode(_ reason: String) -> String {
        String(reason.prefix { $0 != ":" })
    }

    // MARK: - Deterministic Safety Validator

    enum Verdict: Equatable {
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
    static func repairMalformedContractions(_ output: String, original: String) -> String {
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
    static func stripUnaskedTermQuotes(_ output: String, original: String) -> String {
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

    static func stripDelimiters(_ response: String, original: String) -> String {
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

    static func validate(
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

        // An "I mean" that carries meaning anywhere in the take ("I told I mean now", "I mean, when are
        // you doing?") is held to the rule the neural cleanup follows: it stays, unless it was the cue of
        // a spoken self-correction that the output resolved.
        if !repair.hasConsumedSelfCorrection {
            let spoken = trimmedIn.split(whereSeparator: \.isWhitespace).map(String.init)
            let bare: (String) -> String = { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
            var required = 0
            for index in spoken.indices.dropLast()
            where bare(spoken[index]) == "i" && bare(spoken[index + 1]) == "mean"
                && DisfluencyCleaner.shouldPreserveFillerPair(words: spoken, at: index)
            {
                required += 1
            }
            if required > 0, count("i mean", in: lowOut) + count("i meant", in: lowOut) < required {
                return .reject("dropped_meaningful_i_mean")
            }
        }

        // Compare what was said, not how it was written: "don't" is "do not", "gonna" is "going to", and
        // "data base" is "database". Everything below reads these word lists.
        let rawInCanon = canonicalWords(lowIn)
        let outSentences = canonicalSentences(lowOut)
        let rawOutCanon = outSentences.flatMap { $0 }
        guard !rawInCanon.isEmpty, !rawOutCanon.isEmpty else { return .reject("no_words") }
        let inCanon = mergingCompounds(rawInCanon, foundIn: Set(rawOutCanon))
        let outCanonSentences = outSentences.map { mergingCompounds($0, foundIn: Set(rawInCanon)) }
        let outCanon = outCanonSentences.flatMap { $0 }

        let ratio = Double(outCanon.count) / Double(inCanon.count)
        if inWords.count >= minimumPolishWords {
            let minRatio = repair.hasConsumedSelfCorrection ? 0.35 : (formattingRaw ? 0.55 : 0.60)
            let maxRatio = formattingRaw ? 1.30 : 1.25
            if ratio < minRatio || ratio > maxRatio {
                return .reject(String(format: "len_ratio:%.2f", ratio))
            }
        } else {
            let minShortRatio = repair.hasConsumedSelfCorrection ? 0.35 : 0.50
            if ratio < minShortRatio || outCanon.count > inCanon.count + 2 {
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

        // Keep paraphrasing strictly bounded: the output may leave words out (fillers, stutters, restarts)
        // and respell them, but every content word in it must be one the speaker said, where they said it.
        let isContent: (String) -> Bool = { $0.count > 2 && !stopwords.contains($0) }
        let inContent = Set(inCanon.filter(isContent))
            .subtracting(hintedHeard)
            .subtracting(repair.retractedContentWords)
        let outContent = Set(outCanon.filter(isContent))
            .subtracting(hintedIntended)

        // A content word swapped for a sound-alike ("broad" → "prod") is the model re-hearing the audio, which it
        // cannot do. Only an exact learned hint may make that swap.
        let droppedIn = inContent.filter { !outContent.contains($0) && !lowOut.contains($0) }
        for added in outContent.sorted() where !inContent.contains(added) {
            let addedSound = Vocabulary.soundKey(added)
            guard addedSound.count >= 2 else { continue }
            if let dropped = droppedIn.sorted().first(where: {
                Vocabulary.soundKey($0) == addedSound && $0.prefix(4) != added.prefix(4)
            }) {
                return .reject("unhinted_swap:\(dropped)>\(added)")
            }
        }

        let inWordSet = Set(inCanon)
        let inStems = Set(inCanon.map(stem))
        let outStems = Set(outCanon.map(stem))
        let inHasNumber = inCanon.contains(where: isNumberToken)

        // An invented clause: two or more content words in a row, in one sentence, that the speaker did not
        // say at that point. The words themselves may have been said elsewhere in the take ("What happens,
        // all of that." → "What happens when the user clicks this?"), which is why this reads the order.
        let inSequence = inCanon.filter { isContent($0) && !hintedHeard.contains($0) }.map(stem)
        var outSequence: [(word: String, sentence: Int)] = []
        for (sentence, words) in outCanonSentences.enumerated() {
            for word in words where isContent(word) && !hintedIntended.contains(word) {
                outSequence.append((word, sentence))
            }
        }
        let said = alignedToInput(inSequence, outSequence.map { stem($0.word) })
        var run: [String] = []
        var runSentence = -1
        for (index, entry) in outSequence.enumerated() {
            if said[index] || isNumberToken(entry.word) {
                run = []
                continue
            }
            if entry.sentence != runSentence { run = [] }
            runSentence = entry.sentence
            run.append(entry.word)
            if run.count >= 2 { return .reject("invented_phrase:\(run.joined(separator: " "))") }
        }

        // A word that was never said. One the input has in another form ("need" → "needs", "ship" →
        // "shipped", "data base" → "database", "fifteen" → "15") is the same word.
        var inLemmas: Set<String>?
        var respelled = 0
        var seenNovel = Set<String>()
        for word in outCanon where outContent.contains(word) && seenNovel.insert(word).inserted {
            if inWordSet.contains(word) || inStems.contains(stem(word)) { continue }
            if isNumberToken(word) {
                // Digits written for a spoken number, or the reverse.
                if inHasNumber { continue }
                return .reject("novel_word:\(word)")
            }
            if inLemmas == nil { inLemmas = lemmas(in: lowIn) }
            if let lemma = lemmas(in: word).first, inLemmas?.contains(lemma) == true || inWordSet.contains(lemma) {
                continue
            }
            // The same word spelled better ("superbase" → "Supabase", "seperate" → "separate"): it takes
            // the place of a close spelling that is gone from the output.
            let key = Array(word.utf8)
            let isRespelling = respellingSources(inCanon).contains { source in
                source.first == word.first && !outStems.contains(stem(source))
                    && Vocabulary.similarity(Array(source.utf8), key) >= 0.6
            }
            guard isRespelling else { return .reject("novel_word:\(word)") }
            respelled += 1
        }
        let maxRespelled = 1 + inContent.count / 40
        if respelled > maxRespelled {
            return .reject("too_many_novel:\(respelled)>\(maxRespelled)")
        }

        // Words left out. Fillers, spoken punctuation and number words written as digits are expected to
        // go; anything else is content.
        let substantive = inContent.filter {
            !droppableWords.contains($0) && !(isNumberToken($0) && spokenNumberToDigit[$0] != nil)
        }
        let isKept: (String) -> Bool = { word in
            if outContent.contains(word) || outStems.contains(stem(word)) { return true }
            let prefix = word.prefix(4)
            if outContent.contains(where: { $0.prefix(4) == prefix }) { return true }
            if let digitForm = spokenNumberToDigit[word], outWords.contains(digitForm) { return true }
            return false
        }
        // A dropped clause: three content words in a row that are gone altogether
        // ("reading out verbatim instead of like actually rewording it" → "reading out clearly").
        var gone: [String] = []
        for word in inCanon where isContent(word) && !hintedHeard.contains(word) {
            if droppableWords.contains(word) || isNumberToken(word) || repair.retractedContentWords.contains(word) {
                continue
            }
            if isKept(word) {
                gone = []
                continue
            }
            gone.append(word)
            if gone.count >= 3 { return .reject("dropped_phrase:\(gone.joined(separator: " "))") }
        }
        if substantive.count >= 4 {
            let kept = substantive.filter(isKept)
            if Double(kept.count) / Double(substantive.count) < 0.72 {
                return .reject("dropped_content:\(kept.count)/\(substantive.count)")
            }
        }

        return .accept
    }

    // MARK: - Comparing words

    /// Casual and contracted forms, written out, so that normalising them is never mistaken for a change
    /// of wording. Regular contractions ("don't", "we're", "it'll") are expanded by rule.
    private static let writtenOutForms: [String: [String]] = [
        "gonna": ["going", "to"], "wanna": ["want", "to"], "gotta": ["got", "to"], "hafta": ["have", "to"],
        "tryna": ["trying", "to"], "kinda": ["kind", "of"], "sorta": ["sort", "of"], "outta": ["out", "of"],
        "lemme": ["let", "me"], "gimme": ["give", "me"], "dunno": ["do", "not", "know"],
        "coulda": ["could", "have"], "shoulda": ["should", "have"], "woulda": ["would", "have"],
        "cannot": ["can", "not"], "can't": ["can", "not"], "won't": ["will", "not"], "shan't": ["shall", "not"],
        "ain't": ["is", "not"], "let's": ["let", "us"], "y'all": ["you", "all"],
        "ok": ["okay"], "cuz": ["because"], "til": ["until"], "thru": ["through"], "tho": ["though"],
        "yeah": ["yes"], "yep": ["yes"], "yup": ["yes"], "nope": ["no"], "alright": ["all", "right"],
        "etc": ["et", "cetera"], "vs": ["versus"],
    ]
    private static let contractionTails: [(suffix: String, word: String)] = [
        ("n't", "not"), ("'re", "are"), ("'ve", "have"), ("'ll", "will"), ("'d", "would"), ("'m", "am"), ("'s", "is"),
    ]

    /// Words whose absence from the output is cleanup, not lost content: fillers and hedges, and the
    /// spoken punctuation and layout commands a formatter turns into marks.
    private static let droppableWords: Set<String> = [
        "know", "mean", "kind", "sort", "guess", "okay", "yes", "right", "literally", "honestly", "anyway",
        "anyways", "whatever", "sorry", "wait", "hmm", "erm", "umm", "uhh",
        "comma", "period", "colon", "semicolon", "question", "mark", "exclamation", "point", "new", "line",
        "newline", "paragraph", "quote", "unquote", "dash", "hyphen", "slash", "dot", "bullet", "open", "close",
        "paren", "parenthesis", "parentheses", "bracket", "full", "stop",
    ]

    /// Lowercased words with contractions and casual forms written out.
    static func canonicalWords(_ text: String) -> [String] {
        var out: [String] = []
        for word in extractWords(text.replacingOccurrences(of: "’", with: "'")) {
            let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            guard !trimmed.isEmpty else { continue }
            if let written = writtenOutForms[trimmed] {
                out.append(contentsOf: written)
            } else if let tail = contractionTails.first(where: { trimmed.hasSuffix($0.suffix) }),
                trimmed.count > tail.suffix.count
            {
                out.append(String(trimmed.dropLast(tail.suffix.count)))
                out.append(tail.word)
            } else {
                out.append(trimmed)
            }
        }
        return out
    }

    private static let sentenceBreak = try! NSRegularExpression(pattern: #"[.!?]+(?=\s|$)|\n+"#)

    /// `canonicalWords` for each sentence of `text`.
    private static func canonicalSentences(_ text: String) -> [[String]] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let marked = sentenceBreak.stringByReplacingMatches(in: text, range: range, withTemplate: "\u{1}")
        return marked.split(separator: "\u{1}").map { canonicalWords(String($0)) }.filter { !$0.isEmpty }
    }

    /// Joins runs of two to four words that the other text writes as one ("data base" with "database"
    /// there, "u s a" with "usa"), so a compound written closed or open is the same word on both sides.
    private static func mergingCompounds(_ words: [String], foundIn other: Set<String>) -> [String] {
        guard words.count >= 2 else { return words }
        var out: [String] = []
        var index = 0
        while index < words.count {
            var merged = false
            for length in stride(from: min(4, words.count - index), through: 2, by: -1) {
                let joined = words[index..<(index + length)].joined()
                if joined.count >= 3, other.contains(joined) {
                    out.append(joined)
                    index += length
                    merged = true
                    break
                }
            }
            if !merged {
                out.append(words[index])
                index += 1
            }
        }
        return out
    }

    /// A light stem, so an inflection is not read as a new word: "needs" and "need", "shipped" and
    /// "ship", "making" and "make", "rewording" and "reword". Deliberately narrower than a shared prefix:
    /// "content" and "control" stay apart.
    static func stem(_ word: String) -> String {
        guard word.count > 3, word.allSatisfy(\.isLetter) else { return word }
        var stem = word
        let hasVowel: (String) -> Bool = { $0.contains(where: { "aeiouy".contains($0) }) }
        if stem.hasSuffix("ies"), stem.count > 4 {
            stem = String(stem.dropLast(3)) + "y"
        } else if stem.hasSuffix("sses") {
            stem = String(stem.dropLast(2))
        } else if stem.hasSuffix("s"), !stem.hasSuffix("ss"), !stem.hasSuffix("us"), !stem.hasSuffix("is") {
            stem = String(stem.dropLast())
        }
        if stem.hasSuffix("ied"), stem.count > 4 {
            stem = String(stem.dropLast(3)) + "y"
        } else {
            for (suffix, minimum) in [
                ("ation", 3), ("ment", 3), ("ness", 3), ("ing", 3), ("ion", 3), ("ed", 3), ("ly", 4), ("er", 4), ("en", 4),
            ] where stem.hasSuffix(suffix) {
                let rest = String(stem.dropLast(suffix.count))
                if rest.count >= minimum, hasVowel(rest) { stem = rest }
                break
            }
        }
        if stem.count > 3, stem.hasSuffix("e") { stem = String(stem.dropLast()) }
        if stem.count > 3, let last = stem.last, !"aeiou".contains(last), stem.dropLast().last == last {
            stem = String(stem.dropLast())
        }
        return stem
    }

    /// Dictionary forms of the words in `text` ("went" → "go", "given" → "give"), for the irregular
    /// inflections `stem` cannot see.
    private static func lemmas(in text: String) -> Set<String> {
        var found = Set<String>()
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = text
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex, unit: .word, scheme: .lemma,
            options: [.omitWhitespace, .omitPunctuation]
        ) { tag, _ in
            if let lemma = tag?.rawValue.lowercased(), !lemma.isEmpty { found.insert(lemma) }
            return true
        }
        return found
    }

    /// What a respelled word may stand in for: each input word, and each pair said next to each other
    /// ("super base" for "Supabase").
    private static func respellingSources(_ words: [String]) -> [String] {
        var sources = words.filter { $0.count >= 4 }
        for index in words.indices.dropLast() {
            let joined = words[index] + words[index + 1]
            if joined.count >= 5 { sources.append(joined) }
        }
        return sources
    }

    /// For each output word, whether it sits in the longest run of words the output shares with the
    /// input in the same order. A cleanup only deletes, so all of its words do.
    private static func alignedToInput(_ input: [String], _ output: [String]) -> [Bool] {
        var aligned = [Bool](repeating: false, count: output.count)
        guard !input.isEmpty, !output.isEmpty else { return aligned }
        let n = input.count, m = output.count
        var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = input[i] == output[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var i = 0, j = 0
        while i < n, j < m {
            if input[i] == output[j] {
                aligned[j] = true
                i += 1
                j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return aligned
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
    static func count(_ phrase: String, in text: String) -> Int {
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
