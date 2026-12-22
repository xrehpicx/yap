import Foundation

/// Picks the sentence of a transcript that says the most, for the card of a shared reel, short
/// or video. Quoted, never rewritten: the same transcript always gives the same quote.
public enum YapShareQuoteExtractor {
    static let maxWords = 28

    private static let signals = [
        "because", "the key", "the secret", "the trick", "the point", "the reason", "the best", "the biggest",
        "most important", "never", "always", "remember", "instead", "that's why", "that’s why", "it turns out",
    ]
    /// What every video says, and nobody saved it for.
    private static let housekeeping = [
        "subscribe", "follow me", "follow for", "link in", "like and", "sponsor", "comment below", "hit the bell",
        "welcome back", "what's up", "what’s up", "hey guys", "swipe up", "use code",
    ]

    /// `nil` when nothing in `transcript` is worth quoting.
    public static func quote(from transcript: String) -> String? {
        var best: (score: Double, sentence: YapSpokenText.Sentence)?
        for (index, sentence) in YapSpokenText.sentences(in: YapSpokenText.cleaned(transcript)).enumerated() {
            let lower = sentence.text.lowercased()
            guard !housekeeping.contains(where: lower.contains) else { continue }
            let words = YapSpokenText.wordCount(sentence.text)
            var score = signals.reduce(0.0) { lower.contains($1) ? $0 + 2 : $0 }
            score += (7...22).contains(words) ? 2 : words < 4 ? -3 : 0
            if sentence.text.contains(where: \.isNumber) { score += 0.5 }
            if sentence.isQuestion { score -= 1 }
            // Of two as good, the one said first.
            score -= Double(min(index, 100)) * 0.001
            if best.map({ score > $0.score }) ?? true { best = (score, sentence) }
        }
        guard let sentence = best?.sentence else { return nil }
        let cut = YapSpokenText.cut(sentence.text, toWords: maxWords)
        guard cut == sentence.text else { return cut + "…" }
        return cut + (sentence.isQuestion ? "?" : ".")
    }
}

/// What quotes and whispers both need: a transcript without what is not speech in it, a
/// sentence at a time.
enum YapSpokenText {
    struct Sentence: Equatable {
        /// Without the mark at its end.
        var text: String
        var isQuestion: Bool
    }

    /// Longest a cut may be, for a language that puts no spaces between its words.
    static let maxCharacters = 220

    /// The rest of a link, without the mark that ends the sentence it is in.
    private static let linkTail = #"(?:\S*[^\s.,!?;:)\]])?"#
    /// A port, then a path, a query or a fragment.
    private static let hostTail = #"(?::\d{1,5}(?!\d))?(?:/\#(linkTail)|[?#]\S*[^\s.,!?;:)\]])?"#
    /// Scripts that put spaces between their words, where a host name ends with the word.
    private static let hostLetters = #"\p{Latin}\p{Cyrillic}\p{Greek}"#
    /// What a part of a host name can be made of in any script: "例え.jp", "उदाहरण.भारत".
    private static let anyHostCharacters = #"\p{L}\p{M}\p{N}\x{200C}\x{200D}_-"#
    /// "0:12", "00:12.500", "1:02:03,250".
    private static let time = #"(?<!\d)\d{1,3}:\d{2}(?::\d{2}){0,2}(?:[.,]\d{1,3})?(?!\d)"#

    /// Each host is tried from its first part only, and not again from every dot in it: a long
    /// run of dots would otherwise take seconds.
    ///
    /// In this order: a link may hold a time, and a speaker's name may follow one. Any host and
    /// any time goes, "Node.js" and "at 3:30" with them: better that than a link read out loud.
    private static let removals: [(pattern: String, replacement: String)] = [
        (#"(?i)(?<![a-z0-9])(?:[a-z][a-z0-9+.-]{1,20}://|www\.)\#(linkTail)"#, " "),
        // Percent-encoded, as a link inside another one is. "50% of it" is not.
        (#"(?i)(?<![!-~&&[^(\[]])(?:(?<![\#(anyHostCharacters)])(?:[\#(anyHostCharacters)]++\.)++[\#(anyHostCharacters)]*+)?+[!-~&&[^(\[]]*%[0-9a-f]{2}\#(linkTail)"#, " "),
        (#"(?<![^\s(\[])[^\s(\[]+@\S+\.\w+"#, " "),
        // A host under any top-level domain, or an address in numbers. "2.5" is neither. One
        // that goes on in another script is left whole for the next pattern.
        (#"(?i)(?<![\#(hostLetters)\p{M}\p{N}_-])(?<![\#(anyHostCharacters)]\.)(?:(?:[\#(hostLetters)\p{N}_-]++\.)+(?:xn--[a-z0-9-]{2,59}|[\#(hostLetters)]{2,24})(?![\#(hostLetters)\p{M}\p{N}]|\.[\#(anyHostCharacters)])|\d{1,3}(?:\.\d{1,3}){3}(?!\d))\#(hostTail)"#, " "),
        // Then a host in any script. After the one above, so that "資料はexample.meに" loses the
        // host and not the sentence, which has no spaces to tell the two apart by.
        (#"(?<![\#(anyHostCharacters)])(?<![\#(anyHostCharacters)]\.)(?:[\#(anyHostCharacters)]++\.)+\p{L}[\#(anyHostCharacters)]+\#(hostTail)"#, " "),
        // Subtitle times, then anything in square or angle brackets: "[00:12]", "[Speaker 2]".
        (#"\#(time)\s*-->\s*\#(time)"#, " "),
        (#"\[[^\]]*\]|<[^>]*>"#, " "),
        (#"(?i)\(\s*(?:speaker\s*\w{1,3}|laugh\w*|music|applause|inaudible|crosstalk|noise|silence|cough\w*)\s*\)"#, " "),
        // "12:04 - ..." at the start of a line, then every other time, with the "at" before it
        // and the "pm" after it.
        (#"(?m)^\s*\#(time)\s*[-–—|]\s*"#, ""),
        (#"(?i)(?:\b(?:at|by|around|before|after|until|till|from)\s+)?[\[(]?\#(time)(?:\s*[ap]\.?m\b\.?)?[\])]?"#, " "),
        (#"\(\s*\)|\[\s*\]"#, " "),
        (#"(?m)^\s*(?:(?i:speaker\s*\w{1,3}|you)|\p{Lu}[\w'’]+(?:\s\p{Lu}[\w'’]+)?)\s*:\s+"#, ""),
        (#"(?i),\s*(?:you know|i mean|like)\s*,"#, ","),
        (#"(?i)(?<![\w'’-])(?:u+m+|u+h+|er|erm+|a+h+|h+m+|m+h+m+|mm+|uh-huh)(?![\w'’-]),?"#, " "),
        (#"(?i)\b(\w+)(?:\s+\1\b)+"#, "$1"),
        (#"\s*[—–;]\s*|\s+-\s+"#, ", "),
        (#"…|\.{2,}"#, " "),
        (#"\s+"#, " "),
        (#"\s+([,.!?])"#, "$1"),
        (#",(?:\s*,)+"#, ","),
        (#"([.!?])\s*,"#, "$1"),
    ]

    static func cleaned(_ text: String) -> String {
        removals.reduce(text) { text, removal in
            text.replacingOccurrences(of: removal.pattern, with: removal.replacement, options: .regularExpression)
        }
        .trimmingCharacters(in: edges)
    }

    /// The sentences of a cleaned text that have a letter in them.
    static func sentences(in text: String) -> [Sentence] {
        var found: [Sentence] = []
        var current = ""
        func close(isQuestion: Bool) {
            let trimmed = current.trimmingCharacters(in: edges)
            if trimmed.contains(where: \.isLetter) { found.append(Sentence(text: trimmed, isQuestion: isQuestion)) }
            current = ""
        }
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            let endsHere: Bool
            switch character {
            case "。", "！", "？", "।": endsHere = true
            // "3.5" and "v2.0" go on.
            case ".", "!", "?": endsHere = index + 1 == characters.count || characters[index + 1].isWhitespace
            default: endsHere = false
            }
            if endsHere {
                close(isQuestion: character == "?" || character == "？")
            } else {
                current.append(character)
            }
        }
        close(isQuestion: false)
        return found
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    private static let edges = CharacterSet(charactersIn: " ,.:;-–—\n\t")
    private static let dangling: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "with", "from", "by", "if",
        "that", "which", "because", "when", "as", "is", "are", "was", "will", "we", "i", "my", "our", "your",
    ]

    /// `text` when it fits, or as much of it as does: up to a comma where there is one in the
    /// second half, and never ending on an "and" or a "the".
    static func cut(_ text: String, toWords limit: Int) -> String {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count > limit {
            words = Array(words.prefix(limit))
            if let comma = words.lastIndex(where: { $0.hasSuffix(",") }), comma >= limit / 2 {
                words = Array(words[...comma])
            }
            while words.count > 1, let last = words.last, dangling.contains(last.lowercased()) { words.removeLast() }
        }
        return String(words.joined(separator: " ").prefix(maxCharacters)).trimmingCharacters(in: edges)
    }
}
