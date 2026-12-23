import Foundation

/// Which guesses change what is meant when they are wrong: a name, a time, a "not".
enum YapShorthandSafety {
    /// Up to this many are pointed out. More would hide the sentence.
    static let maximumChips = 3

    static func kind(of text: String) -> YapSilentSafetyChip.Kind? {
        let words = text.split(separator: " ").map { YapKeyboardEditDistance.normalized(YapShorthandToken(String($0)).core) }
        if words.contains(where: isNegation) { return .negation }
        if words.contains(where: times.contains) { return .time }
        // "I'm" has a capital and is nobody.
        let isName = text.split(separator: " ").contains { word in
            let core = YapShorthandToken(String(word)).core
            return core.first?.isUppercase == true && core != "I" && !core.hasPrefix("I'") && !core.hasPrefix("I’") && core != "OK"
        }
        return isName ? .name : nil
    }

    static func isNegation(_ word: String) -> Bool {
        negations.contains(word) || word.hasSuffix("n't")
    }

    /// The chips for a decoded sentence: every guess of that kind, and every guess that was nearly
    /// its opposite. Each has its place in `words` for an ID.
    ///
    /// - Parameter isGuess: `false` for one that the user has settled themselves.
    static func chips(for words: [YapSilentDecoding.Word], capitalizedFirst: Bool, isGuess: (Int) -> Bool) -> [YapSilentSafetyChip] {
        var chips: [YapSilentSafetyChip] = []
        for (place, word) in words.enumerated() where word.isAdded && isGuess(place) && chips.count < maximumChips {
            // The capital of the first word is the sentence's.
            let text = place == 0 && capitalizedFirst ? word.text.lowercased() : word.text
            var found = kind(of: text)
            if found == nil, word.confidence < YapSilentDecoding.doubtfulConfidence,
               word.alternates.prefix(2).contains(where: { kind(of: $0) == .negation }) { found = .negation }
            guard let found else { continue }
            // The last of them is always what was typed.
            let typed = word.typed.map(YapShorthandDecoder.core)
            let others = word.alternates.map(YapShorthandDecoder.core).filter { $0 != typed }
            chips.append(YapSilentSafetyChip(
                id: place, kind: found, word: YapShorthandDecoder.core(word.text), alternates: others + (typed.map { [$0] } ?? [])))
        }
        return chips
    }

    /// Words nobody is to find in their message without having typed them.
    static func isCoarse(_ word: String) -> Bool { coarse.contains(word.lowercased()) }

    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without", "cannot"
    ]

    private static let times: Set<String> = [
        "today", "tonight", "tomorrow", "yesterday", "morning", "noon", "afternoon", "evening", "night", "midnight", "weekend",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "june", "july", "august", "september", "october", "november", "december",
        "second", "seconds", "minute", "minutes", "hour", "hours", "day", "days", "week", "weeks", "month", "months", "year", "years",
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "twenty", "thirty", "forty",
        "fifty", "half", "quarter", "hundred", "thousand", "before", "after"
    ]

    private static let coarse: Set<String> = [
        "shit", "shits", "shitty", "bullshit", "fuck", "fucks", "fucked", "fucking", "fucker", "bitch", "bitches", "slut", "sluts",
        "whore", "whores", "cock", "cocks", "dick", "dicks", "ass", "asses", "asshole", "assholes", "bastard", "bastards", "cunt",
        "piss", "pissed", "tits", "penis", "vagina", "porn", "rape", "raped", "nigger", "fag", "faggot", "damn", "crap", "boobs", "boob",
        "nude", "nudes", "sexy", "horny", "orgasm", "erection"
    ]
}

public extension YapSilentEdit {
    /// The same edit with another word in the place of the chip's. The word it had is the last of
    /// those the chip has to offer now, so that tapping goes round.
    func choosing(_ alternate: String, for chip: YapSilentSafetyChip) -> YapSilentEdit? {
        guard let place = chips.firstIndex(where: { $0.id == chip.id }), words.indices.contains(chip.id),
              chips[place].alternates.contains(alternate) else { return nil }
        // The words are in the text in their order, with nothing but spaces between them.
        var cursor = inserted.startIndex
        var found: Range<String.Index>?
        for index in 0...chip.id {
            guard let range = inserted.range(of: words[index].text, range: cursor..<inserted.endIndex) else { return nil }
            found = range
            cursor = range.upperBound
        }
        guard let found else { return nil }
        let word = YapShorthandToken(words[chip.id].text).with(alternate), old = chips[place].word
        var next = self
        next.inserted = inserted.replacingCharacters(in: found, with: word)
        next.words[chip.id].text = word
        next.words[chip.id].confidence = 1
        next.chips[place].word = alternate
        next.chips[place].alternates = chips[place].alternates.filter { $0 != alternate } + [old]
        next.doubts.removeAll { $0.word == old }
        return next
    }
}
