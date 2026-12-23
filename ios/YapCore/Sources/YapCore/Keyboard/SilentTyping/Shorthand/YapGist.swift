import Foundation

/// Gist: a message jotted down as fragments, and what it says when it is written out.
///
/// The fragments are on lines of their own, or have " / " or ";" between them. What is written out
/// here is made at once, from the fragments alone: a sentence of each, with nothing in it that was
/// not there. `YapSilentComposer`, in Yap, asks this iPhone's model for something more fluent.
public struct YapGist: Equatable, Sendable, YapRedactedDebugOutput {
    public static let maximumBeats = 12
    static let maximumCharacters = 1_000
    /// iOS cuts what it shows of a text anywhere only when that is long. Shorter, it begins with
    /// the text or with a sentence.
    static let shortestCut = 200

    /// The text the message takes the place of: the exact end of what is before the cursor.
    public private(set) var source: String
    /// As they were typed, without bullets.
    public private(set) var beats: [String]

    public var redactedSummary: String { "YapGist(\(beats.count) beats)" }

    /// `nil` when there are none, too many, or it cannot be told where they begin. Also with Privacy
    /// Lock on, or when there is no telling.
    public init?(in context: YapSilentContext) {
        guard !context.gate.isPrivacyLocked, context.gate.allows(YapSilentFeature.gist), !context.hasSelection else { return nil }
        let before = context.before
        let end = before.lastIndex { !$0.isWhitespace }.map(before.index(after:)) ?? before.startIndex
        guard end > before.startIndex else { return nil }
        // A blank line ends what was written before.
        var start = before.startIndex, lineBreaks = 0, isAfterBlankLine = false
        for index in before[..<end].indices.reversed() {
            let character = before[index]
            if character.isNewline { lineBreaks += 1 } else if !character.isWhitespace { lineBreaks = 0 }
            if lineBreaks == 2 {
                start = before.index(after: index)
                isAfterBlankLine = true
                break
            }
        }
        if !isAfterBlankLine, !context.startsAtFieldStart, before.count >= Self.shortestCut {
            // The app shows only the end of a long text, and the first line of it may have been cut.
            guard let cut = before[..<end].firstIndex(where: \.isNewline) else { return nil }
            start = before.index(after: cut)
        }
        start = before[start...].firstIndex { !$0.isWhitespace } ?? start
        let source = String(before[start...])
        let beats = Self.split(source)
        guard !beats.isEmpty, beats.count <= Self.maximumBeats, source.count <= Self.maximumCharacters else { return nil }
        self.source = source
        self.beats = beats
    }

    /// The fragments of `text`, in order.
    public static func split(_ text: String) -> [String] {
        var beats: [String] = [], current = ""
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            let next = index + 1 < characters.count ? characters[index + 1] : " "
            let previous = index > 0 ? characters[index - 1] : " "
            // "24/7" and an address have no space round theirs, and ";)" is a wink.
            let isSlash = character == "/" && previous.isWhitespace && next.isWhitespace
            let isSemicolon = character == ";" && !")-PpDd(".contains(next)
            if character.isNewline || isSlash || isSemicolon {
                beats.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        beats.append(current)
        return beats.map(withoutBullet).filter { $0.contains { $0.isLetter || $0.isNumber || YapTextClass.isEmoji($0) } }
    }

    private static func withoutBullet(_ beat: String) -> String {
        let text = beat.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let space = text.firstIndex(of: " ") else { return text }
        let mark = text[..<space]
        let isNumbered = mark.count <= 3 && (mark.last == "." || mark.last == ")") && mark.dropLast().allSatisfy(\.isNumber) && mark.count > 1
        guard isNumbered || ["-", "–", "—", "*", "•", "·"].contains(mark) else { return text }
        return text[space...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Writing it out

    /// The message, to go in at once. `nil` when it would say the same in the same words.
    ///
    /// - Parameter decoder: writes out what is typed short, where Shorthand is on.
    public func edit(in context: YapSilentContext, decoder: YapShorthandDecoder) -> YapSilentEdit? {
        let plain = plainBeats(in: context, decoder: decoder)
        return edit(saying: Self.message(from: plain.beats, curly: decoder.prefersCurlyApostrophe), chips: plain.chips)
    }

    /// The fragments with nothing short in them, for whoever writes the message.
    public func plainBeats(in context: YapSilentContext, decoder: YapShorthandDecoder) -> (beats: [String], chips: [YapSilentSafetyChip]) {
        var chips: [YapSilentSafetyChip] = []
        let plain = beats.map { beat -> String in
            var alone = context
            alone.before = beat
            alone.startsAtFieldStart = false
            guard let expansion = decoder.expansion(in: alone) else { return beat }
            chips += expansion.chips
            return beat.dropLast(expansion.replaced.count) + expansion.inserted
        }
        return (plain, chips)
    }

    /// `message` in the place of the fragments, with the words in it that nobody typed marked.
    public func edit(saying message: String, chips: [YapSilentSafetyChip] = []) -> YapSilentEdit? {
        guard !message.isEmpty, message != source else { return nil }
        func bare(_ word: Substring) -> String { YapKeyboardEditDistance.normalized(YapShorthandToken(String(word)).core) }
        var typed: [String: Int] = [:]
        for word in source.split(whereSeparator: \.isWhitespace) { typed[bare(word), default: 0] += 1 }
        let words = message.split(whereSeparator: \.isWhitespace).map { word -> YapSilentDecoding.Word in
            let key = bare(word), left = typed[key] ?? 0
            guard left > 0 else { return YapSilentDecoding.Word(String(word), typed: nil) }
            typed[key] = left - 1
            return YapSilentDecoding.Word(String(word), typed: String(word))
        }
        var placed: [YapSilentSafetyChip] = []
        for chip in chips where placed.count < YapShorthandSafety.maximumChips {
            let wanted = bare(chip.word[...])
            guard let place = words.indices.first(where: { index in
                bare(words[index].text[...]) == wanted && !placed.contains { $0.id == index }
            }) else { continue }
            placed.append(YapSilentSafetyChip(id: place, kind: chip.kind, word: YapShorthandDecoder.core(words[place].text), alternates: chip.alternates))
        }
        return YapSilentEdit(
            source: .gist, replacing: source, with: message, words: words,
            doubts: placed.map {
                YapFaultLineCandidate(word: $0.word, reason: .shorthand, alternates: $0.alternates)
            },
            chips: placed)
    }

    /// A sentence of each fragment, in order.
    ///
    /// - Parameter curly: which apostrophe goes into the words that are added.
    public static func message(from beats: [String], curly: Bool = false) -> String {
        var message = "", isAfterGreeting = false
        for (index, beat) in beats.enumerated() {
            let greeting = index == 0 && beats.count > 1 ? greeting(beat) : nil
            var next = greeting ?? sentence(beat, curly: curly)
            if isAfterGreeting { next = continued(next) }
            if !message.isEmpty { message += " " }
            message += next
            isAfterGreeting = greeting != nil
        }
        return message
    }

    /// "hi sam" is "Hi Sam,": the message goes on after it.
    private static func greeting(_ beat: String) -> String? {
        let words = beat.split(separator: " ").map(String.init)
        guard (1...3).contains(words.count), ["hi", "hey", "hello", "dear"].contains(key(words[0])),
              words.allSatisfy({ $0.allSatisfy { $0.isLetter || $0 == "-" || $0 == "," } }) else { return nil }
        let everyone: Set<String> = ["all", "team", "there", "everyone", "folks", "guys", "again", "both"]
        let named = words.enumerated().map { index, word in
            index > 0 && everyone.contains(key(word)) ? word : YapShorthandDecoder.capitalized(word)
        }
        return named.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",")) + ","
    }

    /// The sentence after "Hi Sam," goes on in lowercase, unless its first word has a capital anywhere.
    private static func continued(_ sentence: String) -> String {
        guard let first = sentence.split(separator: " ").first else { return sentence }
        let core = YapShorthandToken(String(first)).core
        guard let known = YapSkeletonIndex.english.entry(for: core), known.word.first?.isLowercase == true else { return sentence }
        return sentence.prefix(1).lowercased() + sentence.dropFirst()
    }

    private static func sentence(_ beat: String, curly: Bool) -> String {
        var words = beat.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return beat }
        for index in words.indices { words[index] = withCapital(words[index]) }
        let keys = words.map(key)
        let isThanks = ["thanks", "thank you", "thanks again", "thanks so much", "thank you so much"].contains(keys.joined(separator: " "))
        let subject = isFinished(beat) ? "" : YapKeyboardCorrectorEngine.apostrophe(subject(for: keys) ?? "", curly: curly)
        let text = YapShorthandDecoder.capitalized(subject + words.joined(separator: " "))
        guard let last = text.last, last.isLetter || last.isNumber || "'’\")”%$€£".contains(last) else { return text }
        // A full stop would become part of the address.
        if let end = words.last, end.contains("://") || end.contains("@") || end.dropLast().contains(".") && !end.contains(where: \.isNumber) {
            return text
        }
        return text + (isThanks ? "!" : isQuestion(keys) ? "?" : ".")
    }

    private static func isFinished(_ beat: String) -> Bool { beat.last.map(YapTextClass.sentenceTerminators.contains) ?? false }
    private static func key(_ word: String) -> String { YapKeyboardEditDistance.normalized(YapShorthandToken(word).core) }

    /// "i" and "friday", as they are written.
    private static func withCapital(_ word: String) -> String {
        let token = YapShorthandToken(word)
        let known = key(word)
        if known == "i" || known.hasPrefix("i'") { return token.with(YapShorthandDecoder.capitalized(token.core)) }
        return days.contains(known) ? token.with(YapShorthandDecoder.capitalized(token.core)) : word
    }

    private static let days: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "january", "february", "april", "june", "july",
        "august", "september", "october", "november", "december"
    ]

    // MARK: Who and what

    /// Whom the fragment is about, where only the user can be meant. Everything else is left
    /// without: "late" may be the train.
    private static func subject(for keys: [String]) -> String? {
        let first = keys[0], next = keys.count > 1 ? keys[1] : ""
        if doing.contains(first) || (["still", "almost", "just", "already", "not", "now"].contains(first) && doing.contains(next)) { return "I'm " }
        if first == "on", keys.starts(with: ["on", "my", "way"]) { return "I'm " }
        if needing.contains(first), !next.isEmpty { return "I " }
        if refusing.contains(first), personal.contains(next) { return "I " }
        return nil
    }

    private static let doing: Set<String> = ["running", "coming", "heading", "leaving", "waiting", "thinking", "hoping", "driving", "trying"]
    private static let needing: Set<String> = ["need", "want", "hope", "think", "guess", "forgot"]
    private static let refusing: Set<String> = ["can't", "won't", "didn't", "couldn't", "haven't"]
    private static let personal: Set<String> = [
        "make", "come", "go", "get", "find", "be", "wait", "see", "call", "join", "attend", "talk", "believe", "remember", "have", "hear",
        "know", "think", "send", "heard", "seen", "got", "found", "had"
    ]

    private static func isQuestion(_ keys: [String]) -> Bool {
        let first = keys[0], next = keys.count > 1 ? keys[1] : ""
        let people: Set<String> = ["you", "we", "i", "he", "she", "they", "it", "anyone", "someone", "everyone", "anybody"]
        let helpers: Set<String> = [
            "is", "are", "am", "was", "were", "do", "does", "did", "can", "could", "will", "would", "should", "have", "has", "may"
        ]
        if ["who's", "what's", "where's", "how's", "when's", "why's", "why"].contains(first) { return true }
        if ["what", "when", "where", "who", "how", "which"].contains(first) {
            return helpers.contains(next) || (first == "how" && ["about", "much", "many", "long", "come", "far"].contains(next))
                || (first == "what" && ["time", "about"].contains(next))
        }
        guard helpers.contains(first) else { return false }
        return people.contains(next) || (["is", "are", "was", "were"].contains(first) && ["the", "this", "that", "there", "your"].contains(next))
    }
}
