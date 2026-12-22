import Foundation

// The words the texting style profile knows before it has learned any: common shorthand and
// what it stands for, and the words people react with. Nothing here is about the user.

/// How the profile writes words down, so one word is always the same key.
enum YapStyleText {
    static let maximumWordBytes = 24
    static let maximumPhraseBytes = 48

    /// Lowercase, with straight apostrophes.
    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
    }

    /// One word, normalized. `nil` for anything that is not a word: a number, a web
    /// address, something with a symbol in it, or far too long.
    static func word(_ text: String) -> String? {
        let word = normalized(text)
        guard !word.isEmpty, word.utf8.count <= maximumWordBytes,
              word.contains(where: \.isLetter),
              word.allSatisfy({ $0.isLetter || $0 == "'" })
        else { return nil }
        return word
    }

    /// Up to four words as they should be shown, with single spaces. `nil` when it is more
    /// than a term, or has a long number in it: that is a code or a phone number.
    static func phrase(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard (1...4).contains(words.count) else { return nil }
        let phrase = words.joined(separator: " ")
        guard phrase.utf8.count <= maximumPhraseBytes,
              phrase.contains(where: \.isLetter),
              phrase.filter(\.isNumber).count <= 4,
              phrase.allSatisfy({ $0.isLetter || $0.isNumber || " '\u{2019}-.&+".contains($0) })
        else { return nil }
        return phrase
    }

    /// How a normalized word is shown: the pronoun has its capital.
    static func display(_ normalized: String) -> String {
        guard normalized == "i" || normalized.hasPrefix("i'") else { return normalized }
        return "I" + normalized.dropFirst()
    }

    /// `form` with the capitals `typed` had: "Cuz" for "Because", "PLZ" for "PLEASE".
    static func matchingCase(of typed: String, _ form: String) -> String {
        let letters = typed.filter(\.isLetter)
        guard let first = letters.first, first.isUppercase else { return form }
        if letters.count > 1, letters.allSatisfy(\.isUppercase) { return form.uppercased() }
        // "I know" begins with a capital wherever it stands.
        let lowered = normalized(typed)
        if lowered.hasPrefix("i ") || lowered.hasPrefix("i'") { return form }
        return form.prefix(1).uppercased() + form.dropFirst()
    }
}

/// Shorthand and what it is short for.
enum YapShorthandTable {
    /// One meaning each. Left out on purpose: "gonna" and "gotta", because "going to" and
    /// "got to" are as often something else.
    static let pairs: [String: String] = [
        "hv": "have", "cuz": "because", "coz": "because", "bc": "because", "plz": "please",
        "pls": "please", "kinda": "kind of", "wanna": "want to", "rn": "right now",
        "tbh": "to be honest", "idk": "I don't know", "ngl": "not gonna lie", "u": "you",
        "ur": "your", "thx": "thanks", "ty": "thank you", "omw": "on my way",
        "lmk": "let me know", "imo": "in my opinion", "lemme": "let me", "gimme": "give me",
        "dunno": "don't know", "tho": "though", "ppl": "people", "msg": "message",
        "tmrw": "tomorrow", "nvm": "never mind", "btw": "by the way", "abt": "about",
        "smth": "something", "prolly": "probably", "rly": "really", "ik": "I know",
        "jk": "just kidding", "sry": "sorry", "def": "definitely", "bday": "birthday"
    ]

    /// The long forms as they are shown, by how they are looked up.
    static let longForms: [String: String] = Dictionary(
        pairs.values.map { (YapStyleText.normalized($0), $0) }, uniquingKeysWith: { first, _ in first }
    )

    static let shortForms: [String: [String]] = Dictionary(
        grouping: pairs.keys.sorted(), by: { YapStyleText.normalized(pairs[$0] ?? "") }
    )

    /// The most words in a long form.
    static let maximumWords = 4

    /// "what kind of", "this kind of": not what "kinda" is short for.
    static let kindDeterminers: Set<String> = [
        "a", "any", "another", "each", "every", "my", "no", "one", "some", "that", "the",
        "this", "what", "whatever", "which", "your"
    ]
}

/// The words an emoji tends to follow. Only these are ever kept with an emoji, so a
/// reaction never brings a word of the message along with it.
enum YapReactionTable {
    static let words: Set<String> = [
        "haha", "lol", "lmao", "fire", "nice", "thanks", "sad", "love", "wow", "cool", "yay",
        "congrats", "sorry", "ok", "yes", "no", "please", "good", "hi", "bye", "cute", "dead",
        "crying", "birthday"
    ]

    static let aliases: [String: String] = [
        "hehe": "haha", "heh": "haha", "lmfao": "lmao", "rofl": "lmao", "lit": "fire",
        "noice": "nice", "thx": "thanks", "ty": "thanks", "tysm": "thanks", "thank": "thanks",
        "luv": "love", "ily": "love", "omg": "wow", "whoa": "wow", "congratulations": "congrats",
        "sry": "sorry", "okay": "ok", "k": "ok", "kk": "ok", "yep": "yes", "yeah": "yes",
        "yup": "yes", "nope": "no", "nah": "no", "pls": "please", "plz": "please",
        "great": "good", "hey": "hi", "hello": "hi", "aww": "cute", "aw": "cute", "cry": "crying",
        "bday": "birthday", "hbd": "birthday"
    ]

    /// The reaction word `text` is, however it is drawn out: "hahahaha", "lmaooo", "niceee".
    static func key(for text: String) -> String? {
        // The end of a run of them is all there is to look at.
        guard let last = text.split(whereSeparator: \.isWhitespace).last, last.utf8.count <= 64 else { return nil }
        let word = YapStyleText.normalized(String(last)).trimmingCharacters(in: .punctuationCharacters)
        guard !word.isEmpty else { return nil }
        if word.count >= 3, word.contains("h"),
           word.allSatisfy({ "ha".contains($0) }) || word.allSatisfy({ "he".contains($0) }),
           word.filter({ $0 == "h" }).count >= 2 {
            return "haha"
        }
        for form in [word, squeezed(word, runsOf: 3, to: 2), squeezed(word, runsOf: 2, to: 1)] {
            if words.contains(form) { return form }
            if let known = aliases[form] { return known }
        }
        return nil
    }

    private static func squeezed(_ word: String, runsOf length: Int, to kept: Int) -> String {
        var result = ""
        var run: [Character] = []
        func flush() { result += String(run.count >= length ? run.prefix(kept) : run[...]) }
        for character in word {
            if let last = run.last, last != character {
                flush()
                run = []
            }
            run.append(character)
        }
        flush()
        return result
    }

    /// One emoji, in the form that is drawn in color. `nil` for anything else, a digit
    /// among it.
    static func emoji(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count == 1, text.utf8.count <= 40, let first = text.unicodeScalars.first,
              first.properties.isEmoji, !first.isASCII
        else { return nil }
        if text.unicodeScalars.count == 1, !first.properties.isEmojiPresentation {
            return text + "\u{FE0F}"
        }
        return text
    }
}
