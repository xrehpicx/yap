import Foundation

// Finds the people in a spoken sentence: "Alex, Maya and me", "everyone except Sam".

enum YapExpensePerson: Equatable {
    case speaker
    /// Everybody on the trip, without those named after "except".
    case everyone(except: [YapExpensePerson])
    /// `isCertain` for someone on the trip, or a name with a capital.
    case named(String, isCertain: Bool)
    /// "Him", "them": someone, but the sentence does not say who.
    case unclear

    var isPronounOrGroup: Bool {
        if case .named = self { return false }
        return true
    }
}

struct YapExpensePeopleReader {
    var tokens: [YapSpokenToken]
    /// The people on the trip as the words of their names, longest name first.
    private var known: [(name: String, words: [String])]

    init(tokens: [YapSpokenToken], knownParticipants: [String]) {
        self.tokens = tokens
        known = knownParticipants
            .map { name in (YapTripName.display(name), YapSpokenLexer.tokens(name).map(\.lower)) }
            .filter { !$0.1.isEmpty }
            .sorted { $0.1.count > $1.1.count }
    }

    /// Words a name neither is nor contains.
    static let notNames: Set<String> = [
        "the", "a", "an", "it", "that", "this", "these", "those", "at", "on", "in", "from", "to", "by", "of",
        "off", "with", "for", "split", "splitting", "splits", "divided", "equally", "evenly", "each", "apiece",
        "using", "via", "but", "except", "excluding", "without", "who", "which", "because", "since", "then",
        "so", "please", "yesterday", "today", "tonight", "tomorrow", "last", "next", "cash", "card", "tip",
        "tax", "taxes", "is", "was", "were", "are", "and", "or", "only", "just", "rest", "remaining", "back",
        "total", "altogether", "between", "among", "amongst", "our", "your", "some", "no", "not", "extra",
        "about", "as", "per", "if", "when", "while", "after", "before", "there", "here", "okay", "ok", "um",
        "uh", "hey", "also", "actually", "half", "ways", "way", "people", "like", "add", "log", "note", "new",
        "paid", "pays", "covered", "spent", "bought", "got", "owes", "owe", "gave", "sent", "had", "has",
        "have", "i've", "am", "pm", "o'clock", "gets", "did", "do", "does", "total's", "comes", "came", "cost", "costs"
    ]
    private static let pronouns: Set<String> = [
        "him", "her", "them", "he", "she", "they", "himself", "herself", "themself", "themselves", "itself",
        "yourself", "ourselves"
    ]
    private static let paymentWords: Set<String> = [
        "card", "visa", "amex", "mastercard", "credit", "debit", "phone", "cash", "money", "wallet", "own", "bank"
    ]

    /// One person at `start`, and where the words after them begin.
    func person(at start: Int, allowsLowercase: Bool = true) -> (person: YapExpensePerson, end: Int)? {
        guard let word = word(start) else { return nil }
        if ["me", "i", "myself", "mine", "i'm"].contains(word) { return (.speaker, start + 1) }
        if word == "my", self.word(start + 1) == "self" { return (.speaker, start + 2) }
        if Self.pronouns.contains(word) { return (.unclear, start + 1) }
        if let end = everyone(at: start) {
            guard let except = self.word(end), ["except", "but", "excluding", "without"].contains(except) else {
                return (.everyone(except: []), end)
            }
            let from = self.word(end + 1) == "for" ? end + 2 : end + 1
            guard let left = list(at: from) else { return (.unclear, end + 1) }
            return (.everyone(except: left.people), left.end)
        }
        if let match = knownPerson(at: start) { return match }
        if word == "my", let relation = self.word(start + 1), !Self.notNames.contains(relation),
           !Self.paymentWords.contains(relation) {
            return (.named("My " + relation, isCertain: true), start + 2)
        }
        guard isNameWord(start) else { return nil }
        if tokens[start].isCapitalized {
            var end = start + 1
            while end < start + 3, isNameWord(end), tokens[end].isCapitalized, knownPerson(at: end) == nil {
                end += 1
            }
            return (.named(tokens[start..<end].map(\.text).joined(separator: " "), isCertain: true), end)
        }
        guard allowsLowercase else { return nil }
        return (.named(word.prefix(1).uppercased() + word.dropFirst(), isCertain: false), start + 1)
    }

    /// "Alex, Maya, and Sam" from `start`. Stops in front of anything that starts a new
    /// thought: a name with an amount or a "paid" behind it.
    func list(at start: Int, allowsLowercase: Bool = true) -> (people: [YapExpensePerson], end: Int)? {
        guard let first = person(at: start, allowsLowercase: allowsLowercase) else { return nil }
        var people = [first.person]
        var end = first.end
        while end < tokens.count {
            var next = end
            var hasPause = false
            var hasAnd = false
            while next < tokens.count {
                if tokens[next].kind == .pause, tokens[next].text == "," {
                    hasPause = true
                } else if ["and", "plus"].contains(tokens[next].lower) {
                    hasAnd = true
                } else {
                    break
                }
                next += 1
            }
            guard next < tokens.count else { break }
            // Right behind each other with nothing said in between: only people on the trip.
            guard next > end || knownPerson(at: next) != nil else { break }
            // "With Alex, great place": after a comma alone, only what is sure to be a name.
            let lowercase = allowsLowercase && (hasAnd || !first.person.isPronounOrGroup && !tokens[start].isCapitalized)
            guard let following = person(at: next, allowsLowercase: lowercase) else { break }
            if hasPause || hasAnd, startsNewThought(following.end) { break }
            people.append(following.person)
            end = following.end
        }
        return (people, end)
    }

    private func startsNewThought(_ index: Int) -> Bool {
        guard tokens.indices.contains(index) else { return false }
        let token = tokens[index]
        return token.kind == .number || token.kind == .currencySymbol
            || YapSpokenNumberReader.isNumberWord(token.lower) || YapExpenseReading.verbs[token.lower] != nil
    }

    private func everyone(at start: Int) -> Int? {
        let phrases = [
            ["the", "whole", "group"], ["all", "of", "us"], ["the", "group"], ["the", "rest", "of", "us"],
            ["the", "gang"], ["the", "crew"], ["the", "whole", "gang"], ["everyone"], ["everybody"], ["us", "all"],
            ["us"], ["all"]
        ]
        for phrase in phrases where phrase.indices.allSatisfy({ word(start + $0) == phrase[$0] }) {
            return start + phrase.count
        }
        return nil
    }

    private func knownPerson(at start: Int) -> (person: YapExpensePerson, end: Int)? {
        for (name, words) in known where words.indices.allSatisfy({
            tokens.indices.contains(start + $0) && tokens[start + $0].lower == words[$0]
        }) {
            return (.named(name, isCertain: true), start + words.count)
        }
        return nil
    }

    private func isNameWord(_ index: Int) -> Bool {
        guard let word = word(index) else { return false }
        return !Self.notNames.contains(word) && !Self.paymentWords.contains(word) && !word.hasSuffix("'s")
            && !YapSpokenNumberReader.isNumberWord(word)
    }

    private func word(_ index: Int) -> String? {
        tokens.indices.contains(index) && tokens[index].kind == .word ? tokens[index].lower : nil
    }
}
