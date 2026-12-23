import Foundation

/// Hears somebody calling the user, in three stages:
///
/// 1. **Aliases.** Every name gets the spellings a recognizer that has never met it writes instead
///    ("Raj" → "Rodge", "Raju"), worked out once per name.
/// 2. **Match.** Each word of a turn is compared by letters, by alias and by sound, weighed by how
///    sure the recognizer was of that word.
/// 3. **Address.** "Hey Raj" and "Raj, can you…" call somebody. "Tell Raj that…", "Raj said…" and
///    "Raj's laptop" talk about them.
enum AmbientNameCallout {
    /// What came of the words that looked like a name. Counts only, so they may be logged.
    struct Counters: Codable, Equatable, Sendable {
        var literalHit = 0
        var phoneticHit = 0
        /// A doubtful match that was called again within `retrySeconds`: people repeat a name that
        /// got no answer.
        var retryConfirmedHit = 0
        var rejectedThirdPerson = 0
        var cooldownSuppressed = 0
        var lowConfidenceCandidate = 0

        var summary: String {
            "literal=\(literalHit) phonetic=\(phoneticHit) retry=\(retryConfirmedHit) "
                + "third-person=\(rejectedThirdPerson) cooldown=\(cooldownSuppressed) unsure=\(lowConfidenceCandidate)"
        }
    }

    enum Match: Equatable, Sendable { case literal, phonetic, doubtful }
    enum Address: Equatable, Sendable { case called, mentioned, unclear }

    struct Hit: Equatable, Sendable {
        /// The name as the user configured it, lowercased.
        var name: String
        var match: Match
        var address: Address
        var score: Double
    }

    static let acceptScore = 0.72
    static let doubtfulScore = 0.55
    static let retrySeconds = 20.0

    // MARK: 1. Aliases

    struct Target: Equatable, Sendable {
        var name: String
        /// Whole spellings that count as the name itself: the name, and a given name on its own.
        var literals: Set<String>
        var aliases: Set<String>
        var sounds: Set<String>
        var key: [UInt8]
    }

    /// `others`: names of other enrolled people. Somebody else's name is never this one misheard.
    static func targets(for names: [String], others: Set<String> = []) -> [Target] {
        names.map { raw in
            let name = fold(raw)
            var literals: Set<String> = [name]
            let parts = name.split(separator: " ").map(String.init)
            let isPersonName = parts.count > 1 && parts.count <= 3 && parts.allSatisfy { $0.allSatisfy(\.isLetter) }
            if isPersonName, let given = parts.first, given.count >= 3, !Vocabulary.isEveryday(given) {
                literals.insert(given)
            }
            // Only a single word can be compared by sound.
            let spoken = isPersonName ? parts[0] : (parts.count == 1 ? name : "")
            guard spoken.count >= 3, spoken.allSatisfy({ $0.isASCII && $0.isLetter }), !Vocabulary.isEveryday(spoken) else {
                return Target(name: name, literals: literals, aliases: [], sounds: [], key: [])
            }
            let aliases = self.aliases(of: spoken).subtracting(others.map(fold))
            return Target(
                name: name, literals: literals, aliases: aliases, sounds: sounds(of: spoken),
                key: Array(spoken.utf8))
        }
    }

    /// Spellings a recognizer writes for a name it does not know. Everyday words are left out:
    /// "rage" is far more often rage than Raj.
    static func aliases(of name: String) -> Set<String> {
        let rules: [(from: String, to: [String])] = [
            ("aa", ["a", "o"]), ("a", ["aa", "o", "u", "ah"]), ("ee", ["i", "ea"]), ("i", ["ee", "y"]),
            ("oo", ["u"]), ("u", ["oo"]), ("ph", ["f"]), ("bh", ["b"]), ("dh", ["d"]), ("th", ["t"]),
            ("kh", ["k"]), ("gh", ["g"]), ("sh", ["s", "sch"]), ("v", ["w", "b"]), ("w", ["v"]), ("j", ["g", "dg"]),
            ("k", ["c", "ck"]), ("c", ["k"]), ("q", ["k"]), ("z", ["s"]), ("x", ["ks"]), ("y", ["i"]),
        ]
        let endings: [(from: String, to: [String])] = [
            ("j", ["dge", "ge", "dj", "sh", "ch"]), ("sh", ["ch", "s"]), ("k", ["c", "ck"]), ("i", ["y", "ie", "ee"]),
            ("a", ["ah", "er", ""]), ("t", ["th", "d"]), ("d", ["t"]), ("v", ["f", "ve"]), ("n", ["ne", "nn"]),
        ]
        func respelled(_ word: String) -> Set<String> {
            var out: Set<String> = []
            for rule in rules {
                var at = word.startIndex
                while let range = word.range(of: rule.from, range: at..<word.endIndex) {
                    for to in rule.to { out.insert(word.replacingCharacters(in: range, with: to)) }
                    at = word.index(after: range.lowerBound)
                }
            }
            for rule in endings where word.hasSuffix(rule.from) {
                for to in rule.to { out.insert(word.dropLast(rule.from.count) + to) }
            }
            return out
        }
        let once = respelled(name)
        var all = once.union(once.flatMap(respelled))
        // What friends make of a name.
        if let last = name.last, !"aeiouy".contains(last) {
            for ending in ["u", "oo", "i", "y", "ie", "a", "o"] { all.insert(name + ending) }
        }
        return all.filter { $0.count >= 3 && $0 != name && $0.first == name.first && !Vocabulary.isEveryday($0) }
    }

    // MARK: 2. Match

    /// Consonant codes in the manner of Double Metaphone: a second code where English letters can
    /// be read two ways. Vowels count only in front.
    static func sounds(of word: String) -> Set<String> {
        let w = Array(fold(word).filter { $0.isASCII && $0.isLetter })
        guard !w.isEmpty else { return [] }
        var primary = "", alternate = ""
        func add(_ a: String, _ b: String? = nil) {
            if !primary.hasSuffix(a) || a.isEmpty { primary += a }
            let second = b ?? a
            if !alternate.hasSuffix(second) || second.isEmpty { alternate += second }
        }
        func at(_ i: Int) -> Character? { i < w.count ? w[i] : nil }
        var i = 0
        while i < w.count {
            let c = w[i], next = at(i + 1)
            var step = 1
            switch c {
            case "a", "e", "i", "o", "u": if i == 0 { add("A") }
            case "y": if i == 0 { add("Y") }
            case "b": add("P")
            case "c":
                if next == "h" { add("X", "K"); step = 2 }
                else if next == "k" { add("K"); step = 2 }
                else { add(next.map { "eiy".contains($0) } == true ? "S" : "K") }
            case "d":
                if next == "g", at(i + 2).map({ "eiy".contains($0) }) == true { add("J"); step = 2 }
                else if next == "j" { add("J"); step = 2 }
                else { add("T") }
            case "g":
                if next == "h" { step = 2; if i == 0 { add("K") } }
                else if next.map({ "eiy".contains($0) }) == true { add("J", "K") }
                else { add("K") }
            case "h": if i == 0 { add("H") }
            case "j": add("J")
            case "k", "q": add("K")
            case "p": if next == "h" { add("F"); step = 2 } else { add("P") }
            case "s":
                if next == "h" { add("X"); step = 2 }
                else if next == "c", at(i + 2) == "h" { add("X", "SK"); step = 3 }
                else { add("S") }
            case "t": if next == "h" { add("0", "T"); step = 2 } else { add("T") }
            case "v", "f": add("F")
            case "w": if i == 0 { add("W", "F") }
            case "x": add("KS")
            case "z": add("S")
            case "l", "m", "n", "r": add(String(c).uppercased())
            default: break
            }
            i += step
        }
        return Set([primary, alternate].filter { !$0.isEmpty })
    }

    /// How a word compares with a name. `confidence`: how sure the recognizer was of the word.
    static func match(_ word: String, _ target: Target, confidence: Float? = nil) -> (match: Match, score: Double)? {
        if target.literals.contains(word) { return (.literal, 1) }
        guard !target.key.isEmpty, word.count >= 3, word.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        let key = Array(word.utf8)
        let likeness = Vocabulary.similarity(key, target.key)
        let soundsAlike = !sounds(of: word).isDisjoint(with: target.sounds) && key.first == target.key.first
        // A word the recognizer was sure of is probably that word. One it guessed at may be a name.
        let doubt = confidence.map { min(0.1, max(-0.1, (0.75 - Double($0)) * 0.4)) } ?? 0

        var score: Double
        if target.aliases.contains(word) {
            score = 0.85
        } else if Vocabulary.isEveryday(word) {
            // A real word is a name only when it sounds exactly like one and was barely made out.
            guard soundsAlike, let confidence, confidence < 0.55 else { return nil }
            score = 0.60
        } else if soundsAlike {
            score = 0.55 + 0.35 * likeness
        } else if target.key.count >= 5, key.first == target.key.first,
                  likeness >= 1 - 1.01 / Double(max(key.count, target.key.count)) {
            score = 0.74 // One letter off in a longer name.
        } else {
            return nil
        }
        score += doubt
        if score >= acceptScore { return (.phonetic, score) }
        return score >= doubtfulScore ? (.doubtful, score) : nil
    }

    // MARK: 3. Address

    private struct Token {
        var word: String
        /// Punctuation between this word and the next.
        var after: String
        var isPossessive = false
        var endsSentence: Bool { after.contains { ".!?;\n…".contains($0) } }
        var hasBreak: Bool { after.contains { !$0.isWhitespace } }
    }

    private static let greetings: Set<String> = [
        "hey", "hi", "hello", "yo", "oi", "ok", "okay", "psst", "ay", "ayy", "arre", "hiya", "morning", "listen",
        "please", "sorry", "thanks", "welcome", "bye", "goodbye", "wait", "look",
    ]
    /// Right before a name, with nothing in between, these make it somebody spoken about.
    static let leadWords: Set<String> = AmbientRoomAwareness.thirdPersonLeadWords.union([
        "by", "near", "like", "than", "between", "after", "before", "without", "against", "and", "or", "because",
        "that", "if", "when", "while", "where", "what", "who", "are", "were", "be", "been", "has", "had", "does", "did",
        "text", "texted", "email", "emailed", "message", "messaged", "ping", "pinged", "telling", "meet", "meeting",
        "know", "knows", "knew", "remind", "invite", "invited", "gave", "give", "show", "showed", "help", "helped",
        "say", "said", "says", "mean", "means", "named", "love", "loved", "hate", "miss", "my", "your", "our",
        "his", "her", "their", "the", "a", "this", "both", "even", "only", "maybe", "poor", "since", "until", "at",
    ]).union(objectVerbs)
    /// Verbs that do something to somebody: "I need Raj", "can you call Raj". Every form counts.
    private static let objectVerbs: Set<String> = [
        "need", "needs", "needed", "needing", "want", "wants", "wanted", "wanting", "call", "calls", "called", "calling",
        "ask", "asks", "asked", "asking", "tell", "tells", "told", "telling", "text", "texts", "texted", "texting",
        "ping", "pings", "pinged", "pinging", "email", "emails", "emailed", "emailing", "message", "messages", "messaged",
        "messaging", "dm", "slack", "slacked", "phone", "phoned", "see", "sees", "seeing", "find", "found", "finding",
        "get", "gets", "getting", "got", "grab", "grabbed", "bring", "brought", "bringing", "fetch", "hire", "hired",
        "hiring", "fire", "fired", "join", "joined", "pay", "paid", "thank", "thanked", "trust", "trusted", "blame",
        "blamed", "remember", "remembers", "contact", "contacted", "reach", "reached", "visit", "visited", "married",
        "marry", "introduce", "introduced", "include", "included", "cc", "add", "added", "assign", "assigned", "let",
        "lets", "make", "makes", "made", "send", "sent", "believe", "believes", "watch", "watched", "beat", "met",
        "reminded", "showing", "giving", "helping", "helps", "loves", "misses", "missed", "hates", "hated", "knowing",
        "involve", "involved", "consult", "consulted", "notify", "notified", "interrupt", "interrupted", "bother",
    ]
    /// Verbs whose object is the "what" of "what do you need Raj?".
    private static let whatVerbs: Set<String> = ["need", "want", "mean", "see", "find", "think", "say"]
    /// What a sentence can close on before the name it is said to: "come here Raj", "we're done Raj".
    private static let closers: Set<String> = [
        "here", "now", "up", "it", "that", "too", "yet", "again", "later", "man", "bro", "buddy", "dude", "right", "well",
        "yes", "yeah", "yep", "no", "nope", "sure", "done", "ready", "out", "over", "in", "back", "down", "soon", "today",
        "tonight", "tomorrow", "first", "then", "there", "congrats", "congratulations", "job", "one", "work", "night",
        "afternoon", "evening", "luck", "cheers", "much", "enough", "so", "coming", "me", "us", "true",
    ]
    /// Right after a name, with nothing in between, these say something about them.
    private static let thirdPersonVerbs: Set<String> = [
        "said", "says", "told", "tells", "thinks", "thought", "wants", "wanted", "needs", "needed", "likes", "liked",
        "went", "goes", "came", "comes", "got", "gets", "made", "makes", "took", "takes", "has", "had", "is", "was",
        "does", "did", "will", "would", "could", "should", "might", "asked", "asks", "knows", "knew", "loves", "hates",
        "works", "worked", "sent", "sends", "wrote", "writes", "called", "mentioned", "already", "also", "and", "or",
        "isn't", "wasn't", "doesn't", "didn't", "won't", "hasn't", "who", "whose", "himself", "herself", "just", "seems",
    ]
    private static let secondPerson: Set<String> = [
        "you", "your", "you're", "you've", "you'll", "you'd", "yours", "yourself", "u", "ya", "let's",
    ]
    private static let relative: Set<String> = ["who", "whose", "which", "he", "she", "they", "his", "her", "their"]

    private static func tokens(_ text: String) -> [Token] {
        var out: [Token] = []
        var word = ""
        var gap = ""
        func push() {
            guard !word.isEmpty else { return }
            var bare = fold(word).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            let possessive = bare.hasSuffix("'s")
            if possessive { bare.removeLast(2) }
            if !bare.isEmpty { out.append(Token(word: bare, after: "", isPossessive: possessive)) }
            word = ""
        }
        for c in text {
            if c.isLetter || c.isNumber || c == "'" || c == "’" {
                if !gap.isEmpty {
                    if !out.isEmpty { out[out.count - 1].after = gap }
                    gap = ""
                }
                word.append(c == "’" ? "'" : c)
            } else {
                push()
                gap.append(c)
            }
        }
        push()
        if !gap.isEmpty, !out.isEmpty { out[out.count - 1].after = gap }
        return out
    }

    /// Whether the words at `range` call somebody or talk about them.
    private static func address(_ range: ClosedRange<Int>, in tokens: [Token]) -> Address {
        let name = tokens[range.upperBound]
        let previous = range.lowerBound > 0 ? tokens[range.lowerBound - 1] : nil
        let next = !name.endsSentence && range.upperBound + 1 < tokens.count ? tokens[range.upperBound + 1] : nil
        let startsSentence = previous?.endsSentence ?? true
        let startsClause = previous?.hasBreak ?? true
        if name.isPossessive { return .mentioned }

        if let previous, !previous.endsSentence {
            // "hey Raj", "hey, Raj" and "hey there Raj".
            if greetings.contains(previous.word) { return .called }
            if previous.word == "there", range.lowerBound > 1, greetings.contains(tokens[range.lowerBound - 2].word) {
                return .called
            }
            if !previous.hasBreak, leadWords.contains(previous.word) {
                // "What do you need Raj?" already has its object, so the name is who is asked.
                let asked = tokens[..<range.lowerBound].reversed().prefix { !$0.endsSentence }.map(\.word)
                let isWhat = whatVerbs.contains(previous.word) && asked.contains(where: secondPerson.contains)
                    && (asked.contains("what") || asked.contains("what's"))
                let endsClause = name.hasBreak || range.upperBound == tokens.count - 1
                return isWhat && endsClause ? .called : .mentioned
            }
        }

        func addressed(within count: Int) -> Bool {
            guard range.upperBound + 1 < tokens.count, !name.endsSentence else { return false }
            for token in tokens[(range.upperBound + 1)...].prefix(count) {
                if secondPerson.contains(token.word) { return true }
                if token.endsSentence { break }
            }
            return false
        }

        if name.hasBreak || range.upperBound == tokens.count - 1 {
            if let next {
                // A list of people, or "Raj, who runs…".
                if next.word == "and" || next.word == "or" || relative.contains(next.word) { return .mentioned }
                if startsSentence || startsClause { return .called }
            } else if startsClause {
                return .called // "Raj?", "…right, Raj."
            }
            // "can you help me Raj"
            var sentence: [Token] = []
            for token in tokens[..<range.lowerBound].reversed() {
                if token.endsSentence { break }
                sentence.append(token)
            }
            // "Pick up Raj" is an errand, "come on Raj" is not.
            let before = sentence.first?.word ?? "", earlier = sentence.dropFirst().first?.word ?? ""
            if before == "up", ["pick", "picks", "picked", "picking"].contains(earlier) { return .mentioned }
            if ["it", "that"].contains(before), ["is", "was", "isn't", "wasn't"].contains(earlier) { return .mentioned }
            if before == "on", ["come", "hold", "hang", "go", "carry"].contains(earlier) { return .called }
            if sentence.contains(where: { secondPerson.contains($0.word) }) { return .called }
            // With no pause before it, a name at the end is who the sentence is about unless the
            // sentence was complete without it, or was a question to somebody.
            return closers.contains(before) || name.after.contains("?") ? .unclear : .mentioned
        }

        if let next, thirdPersonVerbs.contains(next.word) {
            // "Raj did you see" asks him. "Raj did it" does not.
            return addressed(within: 2) && !["and", "or", "said", "says", "told"].contains(next.word) ? .called : .mentioned
        }
        if startsSentence || startsClause { return .called }
        return addressed(within: 4) ? .called : .mentioned
    }

    // MARK: Together

    /// Every word of a turn that may be one of the names, in the order they were said.
    static func hits(in text: String, words: [MeetingWord] = [], targets: [Target]) -> [Hit] {
        let tokens = tokens(text)
        guard !tokens.isEmpty else { return [] }
        // The recognizer's words line up with the text only while nothing rewrote it.
        let timed = words.map { fold($0.text).filter { $0.isLetter || $0.isNumber } }
        let confidences: [Float?] = tokens.enumerated().map { index, token in
            let bare = token.word.filter { $0.isLetter || $0.isNumber }
            if timed.indices.contains(index), timed[index].hasPrefix(bare) { return words[index].confidence }
            return timed.firstIndex { $0.hasPrefix(bare) && !bare.isEmpty }.map { words[$0].confidence }
        }
        var out: [Hit] = []
        for target in targets {
            for index in tokens.indices {
                var found: (range: ClosedRange<Int>, match: Match, score: Double)?
                for literal in target.literals where literal.contains(" ") {
                    let parts = literal.split(separator: " ").map(String.init)
                    if index + parts.count <= tokens.count, zip(parts, tokens[index...]).allSatisfy({ $0 == $1.word }) {
                        found = (index...(index + parts.count - 1), .literal, 1)
                    }
                }
                if found == nil, let single = match(tokens[index].word, target, confidence: confidences[index]) {
                    found = (index...index, single.match, single.score)
                }
                if let found {
                    out.append(Hit(
                        name: target.name, match: found.match, address: address(found.range, in: tokens),
                        score: found.score))
                }
            }
        }
        return out
    }

    /// Whether a hit is worth an alert by itself. A name written right counts unless it is clearly
    /// about the person. One that only sounds right has to be clearly a call.
    static func isCall(_ hit: Hit) -> Bool {
        switch (hit.match, hit.address) {
        case (.literal, .called), (.literal, .unclear), (.phonetic, .called): true
        default: false
        }
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().replacingOccurrences(of: "’", with: "'")
    }
}
