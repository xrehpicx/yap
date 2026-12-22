import Foundation

// Finds what was said about dividing a receipt: "split this three ways", "I got the ramen",
// "Maya and I shared the nachos", "the curry was Alex's". What it half understands it refuses:
// money is not divided by a guess about a "not" or a "sixty forty".

struct YapReceiptPeople: Equatable {
    var names: [String] = []
    var isEveryone = false
    /// Left out of everyone.
    var excluded: [String] = []
}

/// The words for one item: those that are on the receipt.
struct YapReceiptPhrase: Equatable {
    var words: Set<String>
    /// "Two beers".
    var count: Int?
    var isPlural = false
}

struct YapReceiptStatement: Equatable {
    enum Target: Equatable {
        case whole
        /// Whatever nobody else had.
        case rest
        case items([YapReceiptPhrase])
    }

    var target: Target
    /// `nil` when it was not said between whom.
    var people: YapReceiptPeople?
    var headcount: Int?
    /// "Maya had the beer" is one beer. "Split the beer" is all of it.
    var isClaim = false
    var isUnmatched = false
    var isGuessed = false
    var isCategory = false
    var segmentID: UUID
}

struct YapReceiptSpeechReader {
    let menu: YapReceiptMenu
    let knownParticipants: [String]

    private static let claimVerbs: Set<String> = [
        "got", "had", "ordered", "ate", "drank", "took", "gets", "get", "have", "has", "having", "take", "takes",
        "taking", "getting"
    ]
    private static let shareVerbs: Set<String> = ["shared", "share", "sharing", "split", "splitting", "splits"]
    private static let splitVerbs: Set<String> = ["split", "splitting", "divide", "share"]
    private static let negations: Set<String> = ["not", "never", "without", "nobody", "except", "excluding", "cannot"]
    private static let corrections: Set<String> = [
        "actually", "wait", "sorry", "scratch", "correction", "no", "nope", "rather", "instead", "mean", "meant"
    ]
    /// A question that asks what somebody had does not say it. "Can you split this" does.
    private static let askingWords: Set<String> = [
        "did", "do", "does", "who", "what", "was", "were", "is", "are", "should", "shall", "how", "which", "or"
    ]
    private static let wholeWords: Set<String> = ["this", "it", "that", "everything", "bill", "check", "cheque", "tab", "total", "receipt", "whole", "thing", "all", "dinner", "lunch", "breakfast", "brunch", "meal"]
    private static let restWords: Set<String> = ["rest", "remainder", "remaining", "else"]
    private static let categories: Set<String> = [
        "appetizer", "app", "starter", "side", "drink", "dessert", "snack", "small", "plate", "tapa", "beverage"
    ]
    private static let countNouns: Set<String> = ["way", "ways", "people", "persons", "friends"]
    private static let betweenWords: Set<String> = ["between", "among", "amongst"]
    private static let articles: Set<String> = ["the", "a", "an", "my", "our", "some", "that", "this", "those", "these", "his", "her", "their"]
    private static let adverbs: Set<String> = ["also", "just", "only", "both", "all", "each", "then", "will", "can", "should"]
    private static let unequal: Set<String> = ["percent", "third", "thirds", "quarter", "quarters", "double", "twice", "more", "less", "dollars", "euros", "bucks", "cents", "plus", "minus"]
    /// Nothing more may be said about an item without it being a guess.
    private static let harmless: Set<String> = ["please", "thank", "too", "though", "yeah", "ok", "okay", "one", "tonight", "today", "right", "delicious", "good"]
    /// A list of people, a phrase or a statement is never longer. Keeps the time linear.
    private static let maxPeople = 20
    /// Several times what can be said in forty seconds.
    private static let maxTokens = 800
    private static let maxPhraseWords = 8
    private static let maxPhrases = 12

    // MARK: Statements

    func statements(in segments: [YapReceiptSpokenSegment]) throws -> [YapReceiptStatement] {
        var found: [YapReceiptStatement] = []
        var wasCorrected = false
        var tokenCount = 0
        let knownKeys = Set(knownParticipants.map(YapTripName.key))
        for segment in segments {
            guard YapPY2SecretScrubber.fits(segment.text) else { throw YapReceiptSplitRefusal.unclear }
            let speaker = segment.speaker.map(YapTripName.display).flatMap { $0.isEmpty ? nil : $0 }
            let tokens = Self.spelledOut(YapSpokenLexer.tokens(YapPY2SecretScrubber.visible(segment.text)))
            tokenCount += tokens.count
            guard tokenCount <= Self.maxTokens else { throw YapReceiptSplitRefusal.unclear }
            for sentence in Self.sentences(tokens) {
                var reading = Sentence(
                    reader: YapExpensePeopleReader(tokens: sentence.tokens, knownParticipants: knownParticipants),
                    speaker: speaker, segmentID: segment.id, menu: menu, knownKeys: knownKeys
                )
                let isCorrection = sentence.tokens.contains { Self.corrections.contains($0.lower) }
                if sentence.isQuestion, sentence.tokens.contains(where: { Self.askingWords.contains($0.lower) }) { continue }
                let new = try reading.statements()
                let hasNumber = sentence.tokens.contains { $0.kind == .number || YapSpokenNumberReader.isNumberWord($0.lower) }
                let isAboutIt = !new.isEmpty || sentence.tokens.contains {
                    Self.splitVerbs.contains($0.lower) || $0.lower == "ways" || menu.vocabulary.contains(YapReceiptMenu.word($0.text))
                }
                // "Maya owes twenty" is a split as well, and not one this can do.
                if isAboutIt || hasNumber, sentence.tokens.contains(where: { ["owe", "owes"].contains($0.lower) }) {
                    throw YapReceiptSplitRefusal.unclear
                }
                if isAboutIt, sentence.tokens.contains(where: { Self.negations.contains($0.lower) || $0.lower.hasSuffix("n't") }),
                   !reading.usedExcept {
                    throw YapReceiptSplitRefusal.unclear
                }
                if new.isEmpty {
                    // "No wait." and then what it should be. Or "Actually, four", which is lost.
                    if isCorrection, !found.isEmpty {
                        if isAboutIt || hasNumber { throw YapReceiptSplitRefusal.unclear }
                        wasCorrected = true
                    }
                    continue
                }
                if isCorrection || wasCorrected { found = Self.withoutReplaced(found, by: new) }
                wasCorrected = false
                found += new
            }
        }
        // What is not on the receipt only matters next to something that is.
        let unmatched = found.filter(\.isUnmatched)
        found.removeAll(where: \.isUnmatched)
        guard !found.isEmpty else { return [] }
        if !unmatched.isEmpty { found[0].isUnmatched = true }
        return found
    }

    /// "Actually Maya had the curry": whoever had it before did not.
    private static func withoutReplaced(_ old: [YapReceiptStatement], by new: [YapReceiptStatement]) -> [YapReceiptStatement] {
        if new.contains(where: { $0.target == .whole }) { return [] }
        let phrases = new.flatMap { statement -> [Set<String>] in
            guard case .items(let phrases) = statement.target else { return [] }
            return phrases.map(\.words)
        }
        return old.compactMap { statement in
            switch statement.target {
            case .whole: return nil
            case .rest: return new.contains { $0.target == .rest } ? nil : statement
            case .items(let mine):
                let kept = mine.filter { !phrases.contains($0.words) }
                guard !kept.isEmpty else { return nil }
                var statement = statement
                statement.target = .items(kept)
                return statement
            }
        }
    }

    /// "I'll", "I've" and "we're" as "I" and "we".
    private static func spelledOut(_ tokens: [YapSpokenToken]) -> [YapSpokenToken] {
        tokens.map { token in
            guard let mark = token.lower.firstIndex(of: "'"), ["i", "we"].contains(String(token.lower[..<mark])),
                  !token.lower.hasSuffix("n't") else { return token }
            var token = token
            token.text = token.lower.hasPrefix("i") ? "I" : "we"
            token.lower = token.text.lowercased()
            return token
        }
    }

    private static func sentences(_ tokens: [YapSpokenToken]) -> [(tokens: [YapSpokenToken], isQuestion: Bool)] {
        var sentences: [(tokens: [YapSpokenToken], isQuestion: Bool)] = []
        var current: [YapSpokenToken] = []
        for token in tokens {
            if token.kind == .pause, token.text != ",", token.text != ":" {
                if !current.isEmpty { sentences.append((current, token.text == "?")) }
                current = []
            } else {
                current.append(token)
            }
        }
        if !current.isEmpty { sentences.append((current, false)) }
        return sentences
    }

    // MARK: One Sentence

    private struct Sentence {
        let reader: YapExpensePeopleReader
        let speaker: String?
        let segmentID: UUID
        let menu: YapReceiptMenu
        let knownKeys: Set<String>
        /// "Everyone except Sam" was understood, "except" and all.
        var usedExcept = false

        private var tokens: [YapSpokenToken] { reader.tokens }

        mutating func statements() throws -> [YapReceiptStatement] {
            var found: [YapReceiptStatement] = []
            var index = 0
            while index < tokens.count {
                if let (statement, end) = try statement(at: index) {
                    found += statement.map { [$0] } ?? []
                    index = max(end, index + 1)
                } else {
                    index += 1
                }
            }
            return found
        }

        /// A statement that starts here and where it ends. No statement, but an end, for
        /// something that looks like one and is not: "I got this".
        private mutating func statement(at start: Int) throws -> (YapReceiptStatement?, Int)? {
            if let subject = subject(at: start) { return try claim(by: subject.people, verb: subject.verb) }
            if startsSplit(at: start) { return try split(at: start) }
            if let headcount = headcount(at: start), word(headcount.end - 1) == "ways" || word(headcount.end - 1) == "way" {
                return (statement(.whole, headcount: headcount.count), headcount.end)
            }
            return try owned(at: start)
        }

        private func statement(_ target: YapReceiptStatement.Target, people: YapReceiptPeople? = nil, headcount: Int? = nil) -> YapReceiptStatement {
            YapReceiptStatement(target: target, people: people, headcount: headcount, segmentID: segmentID)
        }

        // MARK: Who

        /// People with a verb behind them: "Maya and I had", "we shared", "everyone gets".
        private func subject(at start: Int) -> (people: [YapExpensePerson], verb: Int)? {
            guard start < tokens.count, tokens[start].kind == .word else { return nil }
            var people: [YapExpensePerson], end: Int
            if word(start) == "we" {
                (people, end) = ([.everyone(except: [])], start + 1)
            } else {
                guard let list = list(at: start) else { return nil }
                (people, end) = list
            }
            while end < tokens.count, end - start < 64, YapReceiptSpeechReader.adverbs.contains(word(end))
                || (["is", "are", "am"].contains(word(end)) && word(end + 1).hasSuffix("ing")) { end += 1 }
            let verb = word(end)
            guard YapReceiptSpeechReader.claimVerbs.contains(verb) || YapReceiptSpeechReader.shareVerbs.contains(verb) else { return nil }
            // "Can you split this" asks for it, and says nothing about "you".
            if people == [.unclear], word(start) == "you", YapReceiptSpeechReader.shareVerbs.contains(verb) { return nil }
            return (people, end)
        }

        private func list(at start: Int) -> (people: [YapExpensePerson], end: Int)? {
            guard let first = person(at: start) else { return nil }
            var people = [first.person], end = first.end
            while people.count <= YapReceiptSpeechReader.maxPeople {
                var next = end
                while next < tokens.count, next < end + 2, tokens[next].text == "," || word(next) == "and" { next += 1 }
                guard next > end, let following = person(at: next) else { break }
                // "Between me and Maya, Alex had": he starts something new.
                let after = word(following.end)
                if YapReceiptSpeechReader.claimVerbs.contains(after), people.count > 0, tokens[next - 1].text == "," { break }
                people.append(following.person)
                end = following.end
            }
            return (people, end)
        }

        /// Only what is sure to be a person: a food with a capital is not.
        private func person(at start: Int) -> (person: YapExpensePerson, end: Int)? {
            guard start < tokens.count, !YapReceiptSpeechReader.corrections.contains(word(start)),
                  !YapReceiptSpeechReader.splitVerbs.contains(word(start)) else { return nil }
            // Whoever is spoken to, and not the "You" of the trip.
            if ["you", "y'all", "yourself"].contains(word(start)) { return (.unclear, start + 1) }
            guard let match = reader.person(at: start, allowsLowercase: false) else { return nil }
            if case .named(let name, _) = match.person, !knownKeys.contains(YapTripName.key(name)),
               YapReceiptMenu.words(name).contains(where: menu.vocabulary.contains) { return nil }
            return match
        }

        private mutating func group(_ people: [YapExpensePerson], withSpeaker: Bool = false) throws -> YapReceiptPeople {
            var group = YapReceiptPeople()
            if withSpeaker { group.names.append(try name(.speaker)) }
            for person in people {
                if case .everyone(let except) = person {
                    group.isEveryone = true
                    group.excluded += try except.map { try name($0) }
                    if !except.isEmpty { usedExcept = true }
                } else {
                    group.names.append(try name(person))
                }
            }
            return group
        }

        private func name(_ person: YapExpensePerson) throws -> String {
            switch person {
            case .speaker:
                guard let speaker else { throw YapReceiptSplitRefusal.unknownSpeaker }
                return speaker
            case .named(let name, _):
                guard !YapPY2SecretScrubber.hasSecret(name, isSpoken: false) else { throw YapReceiptSplitRefusal.unclearPerson }
                return YapTripName.display(name)
            case .everyone, .unclear:
                throw YapReceiptSplitRefusal.unclearPerson
            }
        }

        // MARK: Had, Got, Shared

        private mutating func claim(by people: [YapExpensePerson], verb: Int) throws -> (YapReceiptStatement?, Int) {
            if YapReceiptSpeechReader.shareVerbs.contains(word(verb)) {
                var (shared, end) = try split(at: verb)
                if shared?.isUnmatched == true { return (shared, end) }
                guard shared?.people == nil else {
                    // "I split the nachos with Maya" names both. "Maya and I split it between
                    // Alex and Sam" does not say anything clear.
                    guard people == [.speaker] || people == [.everyone(except: [])] else { throw YapReceiptSplitRefusal.unclear }
                    return (shared, end)
                }
                if people != [.everyone(except: [])], people != [.speaker] { shared?.people = try group(people) }
                return (shared, end)
            }
            let (target, end) = try object(from: verb + 1)
            switch target.kind {
            // "I got this": that is about paying.
            case .whole, .none:
                return (nil, end)
            case .category:
                // Which ones are Maya's "drinks" is not known.
                throw YapReceiptSplitRefusal.ambiguousItem
            case .unmatched:
                var unmatched = statement(.rest)
                unmatched.isUnmatched = true
                return (unmatched, end)
            case .rest, .items:
                var claim = statement(target.kind == .rest ? .rest : .items(target.phrases), people: try group(people))
                claim.isClaim = true
                claim.isGuessed = target.isGuessed
                return (claim, end)
            }
        }

        /// "The ramen is mine", "the curry was Maya's", "the beer is for Alex".
        private mutating func owned(at start: Int) throws -> (YapReceiptStatement?, Int)? {
            guard let verb = verbOfOwned(at: start) else { return nil }
            var owner = verb + 1
            if ["for", "on"].contains(word(owner)) { owner += 1 }
            let phrase = try phrase(from: start, to: verb)
            guard phrase.phrase != nil || phrase.kind == .rest else { return nil }
            let people: [YapExpensePerson], end: Int
            if owner < tokens.count, tokens[owner].isCapitalized, word(owner).hasSuffix("'s") {
                let name = String(tokens[owner].text.dropLast(2))
                (people, end) = ([.named(name, isCertain: true)], owner + 1)
            } else if let list = list(at: owner), owner > verb + 1 || word(owner) == "mine" {
                (people, end) = list
            } else {
                // "The ramen was good" says nothing. "The rest is …" would have said who pays.
                guard phrase.kind != .rest else { throw YapReceiptSplitRefusal.unclear }
                return nil
            }
            var claim = statement(phrase.phrase.map { .items([$0]) } ?? .rest, people: try group(people))
            claim.isClaim = true
            claim.isGuessed = phrase.isGuessed
            return (claim, end)
        }

        /// Where the "is" of "the ramen is …" is.
        private func verbOfOwned(at start: Int) -> Int? {
            guard ["the", "that", "this"].contains(word(start)) else { return nil }
            var verb = start + 1
            while verb < tokens.count, verb - start <= YapReceiptSpeechReader.maxPhraseWords, tokens[verb].kind == .word,
                  !["is", "was", "are", "were"].contains(word(verb)) { verb += 1 }
            return ["is", "was", "are", "were"].contains(word(verb)) && verb > start + 1 ? verb : nil
        }

        // MARK: Split

        /// Not the "split" of a banana split.
        private func startsSplit(at index: Int) -> Bool {
            guard YapReceiptSpeechReader.splitVerbs.contains(word(index)) else { return false }
            if index + 1 >= tokens.count { return index == 0 || ["let's", "lets", "we", "just"].contains(word(index - 1)) }
            let next = word(index + 1)
            return YapReceiptSpeechReader.wholeWords.contains(next) || YapReceiptSpeechReader.articles.contains(next)
                || YapReceiptSpeechReader.betweenWords.contains(next) || headcount(at: index + 1) != nil
                || ["evenly", "equally", "with", "up", "in", "fifty", "50"].contains(next)
                || menu.vocabulary.contains(YapReceiptMenu.word(next))
        }

        private mutating func split(at verb: Int) throws -> (YapReceiptStatement?, Int) {
            let (target, afterObject) = try object(from: verb + 1)
            var result: YapReceiptStatement
            switch target.kind {
            case .none, .whole: result = statement(.whole)
            case .rest: result = statement(.rest)
            case .category:
                result = statement(.rest)
                result.isCategory = true
            case .unmatched:
                result = statement(.rest)
                result.isUnmatched = true
            case .items:
                result = statement(.items(target.phrases))
                result.isGuessed = target.isGuessed
            }

            var index = afterObject
            while index < tokens.count {
                if let count = headcount(at: index) {
                    guard result.headcount == nil || result.headcount == count.count else { throw YapReceiptSplitRefusal.conflicting }
                    result.headcount = count.count
                    index = count.end
                } else if YapReceiptSpeechReader.betweenWords.contains(word(index)) || word(index) == "with" {
                    let from = word(index + 1) == "just" ? index + 2 : index + 1
                    if headcount(at: from) != nil {
                        index = from
                        continue
                    }
                    guard let list = list(at: from) else { throw YapReceiptSplitRefusal.unclearPerson }
                    guard result.people == nil else { throw YapReceiptSplitRefusal.unclear }
                    result.people = try group(list.people, withSpeaker: word(index) == "with")
                    index = list.end
                } else if startsStatement(at: index) {
                    break
                } else {
                    // "Sixty forty", "Maya pays double": not equal parts.
                    let token = tokens[index]
                    guard token.kind == .word || token.kind == .pause, !YapReceiptSpeechReader.unequal.contains(token.lower),
                          !YapSpokenNumberReader.isNumberWord(token.lower) else { throw YapReceiptSplitRefusal.unclear }
                    index += 1
                }
            }
            return (result, index)
        }

        /// "Three ways", "the three of us", "by three", "in half", "fifty fifty".
        private func headcount(at start: Int) -> (count: Int, end: Int)? {
            var index = start
            while index < start + 2, ["the", "by", "in", "into", "all"].contains(word(index)) { index += 1 }
            guard index < tokens.count else { return nil }
            if ["half", "halves"].contains(word(index)) { return (2, index + 1) }
            if isFifty(index), isFifty(index + 1) { return (2, index + 2) }
            guard let number = YapSpokenNumberReader.number(at: index, in: tokens), !number.isUnclear, !number.isTooLarge,
                  number.decimals == 0, (2...100).contains(number.digits) else { return nil }
            let end = number.range.upperBound, count = Int(number.digits)
            if YapReceiptSpeechReader.countNouns.contains(word(end)) { return (count, end + 1) }
            if word(end) == "of", word(end + 1) == "us" { return (count, end + 2) }
            return index > start && word(index - 1) == "by" ? (count, end) : nil
        }

        private func isFifty(_ index: Int) -> Bool {
            index < tokens.count && ["50", "fifty"].contains(tokens[index].lower)
        }

        // MARK: What

        private struct Object {
            enum Kind { case none, whole, rest, items, category, unmatched }
            var kind = Kind.none
            var phrases: [YapReceiptPhrase] = []
            var isGuessed = false
        }

        /// The things named from `start`, up to where something else is said.
        private func object(from start: Int) throws -> (Object, Int) {
            var object = Object()
            var index = start
            var kinds = Set<Object.Kind>()
            while index < tokens.count, object.phrases.count <= YapReceiptSpeechReader.maxPhrases {
                var end = index
                while end < tokens.count, end - index < 24, tokens[end].kind == .word || tokens[end].kind == .number,
                      word(end) != "and", !endsPhrase(end, start: index) { end += 1 }
                if end > index {
                    let read = try phrase(from: index, to: end)
                    if let phrase = read.phrase { object.phrases.append(phrase) }
                    if read.isGuessed { object.isGuessed = true }
                    kinds.insert(read.kind)
                }
                index = end
                // On to the next one, unless a new statement or the end comes first.
                var next = index
                while next < tokens.count, next < index + 2, tokens[next].text == "," || word(next) == "and" { next += 1 }
                guard next > index, next < tokens.count, !startsStatement(at: next), !endsPhrase(next, start: next) else { break }
                index = next
            }
            guard object.phrases.count <= YapReceiptSpeechReader.maxPhrases else { throw YapReceiptSplitRefusal.unclear }
            kinds.remove(.none)
            if kinds.contains(.items) {
                // "The ramen and the rest" is two things to keep apart.
                guard kinds.isDisjoint(with: [.rest, .category]) else { throw YapReceiptSplitRefusal.unclear }
                if kinds.contains(.unmatched) { object.isGuessed = true }
                object.kind = .items
            } else {
                object.kind = [.rest, .category, .whole, .unmatched].first(where: kinds.contains) ?? .none
            }
            return (object, index)
        }

        private func endsPhrase(_ index: Int, start: Int) -> Bool {
            let word = word(index)
            if YapReceiptSpeechReader.betweenWords.contains(word) || ["with", "for", "evenly", "equally", "but", "so", "because"].contains(word) { return true }
            if index == start, tokens[index].kind == .number || YapSpokenNumberReader.isNumberWord(word) { return headcount(at: index) != nil }
            return headcount(at: index) != nil || (index > start && startsStatement(at: index))
        }

        private func startsStatement(at index: Int) -> Bool {
            subject(at: index) != nil || startsSplit(at: index) || verbOfOwned(at: index) != nil
        }

        private func phrase(from start: Int, to end: Int) throws -> (phrase: YapReceiptPhrase?, kind: Object.Kind, isGuessed: Bool) {
            var index = start
            while index < end, YapReceiptSpeechReader.articles.contains(word(index)) { index += 1 }
            var count: Int?
            if index + 1 < end, let number = YapSpokenNumberReader.number(at: index, in: tokens), number.range.upperBound < end,
               !number.isUnclear, !number.isTooLarge, number.decimals == 0, (1...99).contains(number.digits) {
                count = Int(number.digits)
                index = number.range.upperBound
            }
            let spoken = tokens[index..<end].map { (raw: $0.lower, word: YapReceiptMenu.word($0.text)) }
                .filter { !$0.word.isEmpty && !YapReceiptMenu.loose.contains($0.word) }
            guard !spoken.isEmpty else {
                // "Split this": the only word was the "this".
                let isWhole = tokens[start..<end].contains { YapReceiptSpeechReader.wholeWords.contains($0.lower) }
                return (nil, isWhole ? .whole : .none, false)
            }
            let onReceipt = spoken.filter { menu.vocabulary.contains($0.word) }
            // "Split it sixty forty": a number that says how much is not one to pass over.
            let hasShare = spoken.contains { said in
                !menu.vocabulary.contains(said.word) && (said.raw.contains(where: \.isNumber)
                    || YapSpokenNumberReader.isNumberWord(said.raw) || YapReceiptSpeechReader.unequal.contains(said.raw))
            }
            let isNamed = !onReceipt.isEmpty || spoken.contains {
                YapReceiptSpeechReader.restWords.contains($0.raw) || YapReceiptSpeechReader.categories.contains($0.word)
            }
            let isWholeSaid = tokens[start..<end].contains { YapReceiptSpeechReader.wholeWords.contains($0.lower) }
            guard !(hasShare && (isNamed || isWholeSaid)) else { throw YapReceiptSplitRefusal.unclear }
            if let last = onReceipt.last {
                let other = spoken.filter { !menu.vocabulary.contains($0.word) && !YapReceiptSpeechReader.harmless.contains($0.word) }
                let phrase = YapReceiptPhrase(words: Set(onReceipt.map(\.word)), count: count, isPlural: last.raw != last.word && last.raw.hasSuffix("s"))
                return (phrase, .items, !other.isEmpty)
            }
            if spoken.contains(where: { YapReceiptSpeechReader.restWords.contains($0.raw) }) { return (nil, .rest, false) }
            if spoken.contains(where: { YapReceiptSpeechReader.categories.contains($0.word) }) { return (nil, .category, false) }
            if spoken.contains(where: { YapReceiptSpeechReader.wholeWords.contains($0.raw) }) { return (nil, .whole, false) }
            return (nil, .unmatched, false)
        }

        private func word(_ index: Int) -> String {
            tokens.indices.contains(index) && tokens[index].kind == .word ? tokens[index].lower : ""
        }
    }
}
