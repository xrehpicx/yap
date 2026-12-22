import Foundation

/// Takes out what a speaker says while looking for the next word, by rule and in well under a
/// millisecond, so a take reads clean even when the polish model misses its deadline.
///
/// It runs before `Formatter`, which already drops a plain "um". This handles what the formatter
/// leaves: fillers that trail off ("uh..."), words started twice across a dash ("I— I want"),
/// and a hum written as a letter ("And m get me"). Every rule names the words it applies to.
/// Anything it does not recognise, code above all, passes through untouched.
enum HesitationCleaner {
    /// Words people restart on. Content words are left out: "the build — build twelve" is not a stutter.
    private static let restartable =
        "i|i'm|i've|i'll|i'd|we|we're|you|you're|he|she|they|it|it's|the|a|an|to|and|but|if|in|on|of|for|with|is|are"
        + "|can|could|should|would|will|do|does|did|this|that|there|let's|let|my|our|your|when|where"
    private static let gap = #"(?:\s*[—–]\s*|\s*-\s+|\s*(?:\.{2,}|…)\s*)"#
    private static let notInsideToken = #"(?<![\w./\\$@#'’`-])"#

    private static let trailingOff = regex(
        #"(?:,\s*)?"# + notInsideToken + #"(uh+m*|um+|erm?|hm+)\s*(?:\.{2,}|…|[—–]|-(?=\s|$))\s*"#)
    private static let restart = regex(
        notInsideToken + #"((?:"# + restartable + #")(?:\s+[a-z']+)?)"# + gap + #"(?=\1(?:\s+[a-z]|['’][a-z]))"#)
    private static let hyphenatedI = regex(#"(?<![\w-])(?:I-)+I(?=['’\s])"#)
    private static let cutOff = regex(notInsideToken + #"([a-z]{1,3})(?:[—–]\s*|-\s+)([a-z]+)\b(?![-_./(])"#)
    private static let hum = regex(
        #"((?:^\s*|[.!?]\s+|\n)(?:(?:and|but|so|then|okay|ok|well|yeah),?\s+)?)(m|mm|hm),?\s+"#
            + #"(?=(?:get|give|make|let|we|you|i|show|add|fix|run|check|tell|open|what|how|why|when|where|please"#
            + #"|maybe|take|put|use|try|look|find|set|go|change|update|remove|create|write|move)\b)"#)
    /// "I was like, um, wait". A person was "like" and then lost the word. "He is like, um, a
    /// brother" compares, so its "like" stays and only the "um" goes, later.
    private static let lostWordLike = regex(
        #"(\b(?:i|he|she|we|you|they)(?:\s+(?:am|is|are|was|were)|['’](?:m|s|re)))(?:\s+just)?\s*(,?)\s*like(,?)\s+"#
            + #"(?:uh+m*|um+|erm?|hm+)\b(,?)\s+(?!(?:a|an|the|this|that|these|those|some|one|my|your|our|his|her|its|their"#
            + #"|me|him|us|them|it|when|what|how|if)\b)(?=[a-z])"#)
    private static let bracketedYouKnow = regex(#"(\b[a-z'’]+),\s+you know,\s+(?=\w)"#)
    private static let openingYouKnow = regex(#"(^\s*|[.!?]\s+|\n)you know,\s+(?=\w+(?:\s+\w+){2})"#)

    /// Prefixes and small words that end in a hyphen or dash on purpose.
    private static let notCutOff: Set<String> = [
        "re", "pre", "non", "un", "co", "de", "sub", "bi", "tri", "ex", "a", "i", "an", "in", "on", "to", "so", "no",
        "do", "go", "he", "me", "be", "the", "and", "for", "all", "can", "or", "of", "is", "it", "as", "at", "by", "up",
        "x", "y", "z", "n",
    ]
    /// After these, "…, you know, …" interrupts a phrase, so its commas go too.
    private static let openPhraseWords: Set<String> = [
        "is", "are", "was", "were", "be", "it's", "that's", "the", "a", "an", "to", "of", "for", "with", "my", "our",
        "just", "and", "but", "can", "should", "would", "will",
    ]

    static func clean(_ input: String) -> String {
        guard input.contains(where: \.isLetter) else { return input }
        var text = input
        text = replace(trailingOff, in: text) { match, source in
            let filler = source.substring(with: match.range(at: 1))
            // "ER..." is a department.
            guard filler != filler.uppercased() else { return nil }
            let end = NSMaxRange(match.range)
            guard match.range.location > 0, end < source.length else { return "" }
            let before = source.substring(with: NSRange(location: match.range.location - 1, length: 1))
            return before.first?.isWhitespace == true ? "" : " "
        }
        text = replace(hyphenatedI, in: text) { _, _ in "I" }
        for _ in 0..<2 {
            text = keepingCapital(restart, in: text) { _, _ in true }
        }
        text = replace(cutOff, in: text) { match, source in
            let stub = source.substring(with: match.range(at: 1))
            let word = source.substring(with: match.range(at: 2))
            // "git—github" names two things.
            guard !notCutOff.contains(stub.lowercased()), stub.count < 3 || !Vocabulary.isEveryday(stub.lowercased()),
                  stub.lowercased() != "git", word.count > stub.count,
                  word.lowercased().hasPrefix(stub.lowercased()) else { return nil }
            return stub.first?.isUppercase == true ? word.prefix(1).uppercased() + word.dropFirst() : word
        }
        text = replace(hum, in: text) { match, source in
            let sound = source.substring(with: match.range(at: 2))
            // A capital M is a name or a size.
            guard sound != "M" else { return nil }
            return source.substring(with: match.range(at: 1))
        }
        text = replace(lostWordLike, in: text) { match, source in
            let paused = (2...4).contains { match.range(at: $0).length > 0 }
            return source.substring(with: match.range(at: 1)) + (paused ? ", " : " ")
        }
        text = replace(bracketedYouKnow, in: text) { match, source in
            let word = source.substring(with: match.range(at: 1))
            let key = word.lowercased().replacingOccurrences(of: "’", with: "'")
            return word + (openPhraseWords.contains(key) ? " " : ", ")
        }
        text = replace(openingYouKnow, in: text) { match, source in source.substring(with: match.range(at: 1)) }
        return text
    }

    private static let protected = regex(#""[^"\n]*"|“[^”\n]*”|`[^`\n]*`"#)

    private static func replace(
        _ pattern: NSRegularExpression, in text: String,
        with replacement: (NSTextCheckingResult, NSString) -> String?
    ) -> String {
        let source = text as NSString
        let whole = NSRange(location: 0, length: source.length)
        let matches = pattern.matches(in: text, range: whole)
        guard !matches.isEmpty else { return text }
        let quoted = protected.matches(in: text, range: whole).map(\.range)
        let out = NSMutableString(string: text)
        for match in matches.reversed() {
            guard !quoted.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                  let new = replacement(match, source) else { continue }
            out.replaceCharacters(in: match.range, with: new)
        }
        return out as String
    }

    /// Removes the first attempt and gives its capital to the second: "The— the" becomes "The".
    private static func keepingCapital(
        _ pattern: NSRegularExpression, in text: String, where allowed: (NSTextCheckingResult, NSString) -> Bool
    ) -> String {
        let source = text as NSString
        let whole = NSRange(location: 0, length: source.length)
        let quoted = protected.matches(in: text, range: whole).map(\.range)
        let out = NSMutableString(string: text)
        for match in pattern.matches(in: text, range: whole).reversed()
        where allowed(match, source) && !quoted.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
            let next = NSRange(location: NSMaxRange(match.range), length: 1)
            if source.substring(with: match.range(at: 1)).first?.isUppercase == true {
                out.replaceCharacters(in: next, with: source.substring(with: next).uppercased())
            }
            out.replaceCharacters(in: match.range, with: "")
        }
        return out as String
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }
}

/// Holds a live take back until a real word has been heard, so a breath or an "um" never types,
/// or prepares, anything. Once open it stays open for the take.
struct FirstWordGate: Equatable, Sendable {
    private(set) var isOpen = false

    mutating func admit(_ hypothesis: String) -> Bool {
        if !isOpen { isOpen = Self.containsWord(hypothesis) }
        return isOpen
    }

    static func containsWord(_ text: String) -> Bool {
        text.split(whereSeparator: \.isWhitespace).contains { piece in
            let token = String(piece)
            guard token.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
            return !hums.contains(StablePrefixConsensus.normalizeToken(token))
                && !StablePrefixConsensus.isStreamingBareFiller(token)
                && !StablePrefixConsensus.isStreamingTruncatedFragment(token)
                && !StablePrefixConsensus.isStreamingSingleConsonantFragment(token)
        }
    }

    private static let hums: Set<String> = ["mm", "hm", "hmmm", "uhm", "ummm", "uhhh"]
}
