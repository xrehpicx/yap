import Foundation

/// One sentence being read. Takes the amounts first, then who paid, then who shares it and
/// what it was for; every step marks the words it used.
struct YapExpenseReading {
    enum Verb {
        case paid
        /// Hands money to someone rather than paying for something.
        case gave
        case owes
    }

    static let verbs: [String: Verb] = [
        "paid": .paid, "pays": .paid, "covered": .paid, "spent": .paid, "bought": .paid, "got": .paid, "received": .paid,
        "fronted": .paid, "dropped": .paid, "blew": .paid, "shelled": .paid, "splurged": .paid,
        "gave": .gave, "sent": .gave, "transferred": .gave, "venmoed": .gave, "venmo'd": .gave, "zelled": .gave,
        "paypaled": .gave, "wired": .gave, "handed": .gave, "repaid": .gave, "reimbursed": .gave,
        "returned": .gave, "refunded": .gave,
        "owes": .owes, "owe": .owes
    ]
    private static let fillers: Set<String> = [
        "so", "okay", "ok", "um", "uh", "hey", "and", "then", "just", "also", "actually", "yeah", "yes", "well",
        "have", "has", "had", "oh", "right", "today", "yesterday", "tonight", "earlier", "already", "i've",
        "that", "add", "log", "note", "yap"
    ]
    /// Words that end what an expense was for.
    private static let descriptionEnds: Set<String> = [
        "split", "splitting", "divided", "between", "among", "amongst", "yesterday", "today", "tonight",
        "equally", "evenly", "please", "using", "via", "except", "excluding", "each"
    ]
    /// What comes on top of a price.
    private static let extras: Set<String> = [
        "tip", "tax", "taxes", "service", "gratuity", "fee", "fees", "more", "extra"
    ]
    private static let articles: Set<String> = ["the", "a", "an", "some", "our", "my"]

    let parser: YapVoiceExpenseParser
    let tokens: [YapSpokenToken]
    private let reader: YapExpensePeopleReader
    private var used: [Bool]
    private var warnings: [YapExpenseParseWarning] = []

    init(parser: YapVoiceExpenseParser, tokens: [YapSpokenToken]) {
        self.parser = parser
        self.tokens = tokens
        reader = YapExpensePeopleReader(tokens: tokens, knownParticipants: parser.knownParticipants)
        used = tokens.map { _ in false }
    }

    private struct Share {
        var money: YapSpokenMoney?
        var person: YapExpensePerson
    }

    // MARK: The Draft

    mutating func draft() throws -> YapParsedExpenseDraft {
        guard tokens.contains(where: { $0.kind != .pause }) else { throw YapExpenseParseError.emptyUtterance }
        let headcount = takeHeadcount()
        var amounts = YapSpokenMoneyReader.amounts(in: tokens)
        try refuseLostMinus(amounts)
        amounts.removeAll { used[$0.range].contains(true) || isAside($0) }
        let verb = tokens.indices.first { Self.verbs[tokens[$0].lower] != nil && !used[$0] }
        try refuseWhatWasNotPaid()

        let mainIndex = amounts.firstIndex { !$0.isPercent && (!$0.currencyNames.isEmpty || $0.isMinorUnits) }
            ?? amounts.firstIndex { !$0.isPercent && $0.range.lowerBound - 1 == verb }
            ?? amounts.firstIndex { !$0.isPercent }
        guard let mainIndex else { throw YapExpenseParseError.missingAmount }
        let main = amounts.remove(at: mainIndex)
        // "Dinner — 50 dollars" as well: the dash could be a minus.
        guard !main.isNegative, !isBehindDash(main) else { throw YapExpenseParseError.negativeAmount }
        let currency = try currency(of: main)
        let total = try amount(of: main, in: currency, isTotal: true)
        try refusePerPerson(after: main)
        try refuseSecondThoughts(amounts, after: main)
        use(main.range)

        if let verb, ["got", "received"].contains(tokens[verb].lower), let from = takeReturned(after: verb) {
            guard amounts.isEmpty else { throw YapExpenseParseError.multipleAmounts }
            let receiver = try takePayer(verb: verb)
            return try repayment(from: try certain(from), to: receiver, total: total, currency: currency)
        }
        let payer = try takePayer(verb: verb)
        if let verb, let settlement = try settlement(verb: verb, payer: payer) {
            // "For 2 beers" is fine. "30 dollars, 10" is not.
            guard amounts.allSatisfy({
                $0.currencyNames.isEmpty && !$0.isMinorUnits && !$0.isPercent && !isAdjustment($0, of: main)
                    && $0.range.lowerBound > 0 && tokens[$0.range.lowerBound - 1].kind != .pause
            }) else { throw YapExpenseParseError.multipleAmounts }
            return try repayment(from: settlement.from, to: settlement.to, total: total, currency: currency)
        }

        // "84 euros" or "paid 84" is the total whatever other numbers there are. "Room 12,
        // dinner 84" could be either.
        let isClearTotal = !main.currencyNames.isEmpty || main.isMinorUnits || main.range.lowerBound - 1 == verb
        let shares = try takeShares(amounts, of: main, currency: currency, isClearTotal: isClearTotal)
        var (people, isExact, objectNamed) = try takePeople(verb: verb)
        if tokens.indices.contains(where: { !used[$0] && ["except", "excluding"].contains(word($0)) }) {
            // Somebody was left out in a way that was not understood.
            throw YapExpenseParseError.unclearPerson
        }
        let description = takeDescription()

        if let verb, Self.verbs[tokens[verb].lower] == .owes {
            // "Alex owes me 20 for lunch": the other one paid, and it is all Alex's.
            guard case .some(let creditor) = objectNamed else { throw YapExpenseParseError.unclearPerson }
            let (creditorName, debtorName) = try twoPeople(creditor, payer)
            return try finish(
                payer: creditorName, participants: [debtorName], split: .equal,
                total: total, currency: currency, description: description
            )
        }

        let payerName = try name(payer)
        if !shares.isEmpty {
            let (names, split) = try self.split(shares, total: total, currency: currency)
            return try finish(
                payer: payerName, participants: names, split: split,
                total: total, currency: currency, description: description
            )
        }

        var names: [String] = []
        if people.isEmpty {
            objectNamed = nil
            if parser.knownParticipants.isEmpty {
                warnings.append(.participantsMissing)
                names = [payerName]
            } else {
                warnings.append(.everyoneAssumed)
                people = [.everyone(except: [])]
                isExact = true
            }
        }
        if !isExact { names.append(payerName) }
        names += try expand(people, payer: payerName)
        names = unique(names)
        guard !names.isEmpty else { throw YapExpenseParseError.unclearPerson }
        let keys = Set(names.map(YapTripName.key))
        if isExact, !keys.contains(YapTripName.key(payerName)), !people.contains(where: Self.isEveryone) {
            if parser.forExcludesPayer {
                warnings.append(.payerExcluded)
            } else {
                names.insert(payerName, at: 0)
            }
        }
        if payer != .speaker, !people.isEmpty, !names.map(YapTripName.key).contains(YapTripName.key(parser.speaker)) {
            warnings.append(.speakerNotIncluded)
        }
        if let headcount, !people.isEmpty, headcount != names.count {
            warnings.append(.headcountMismatch(said: headcount, named: names.count))
        }
        return try finish(
            payer: payerName, participants: names, split: .equal,
            total: total, currency: currency, description: description
        )
    }

    private mutating func finish(
        payer: String, participants: [String], split: YapTripSplit, total: Int64, currency: YapCurrency,
        description: String
    ) throws -> YapParsedExpenseDraft {
        if description.isEmpty { warnings.append(.descriptionMissing) }
        warnAboutNewPeople([payer] + participants)
        return YapParsedExpenseDraft(
            kind: .expense, payer: payer, recipient: nil, amountMinor: total, currencyCode: currency.code,
            description: description, participants: participants, split: split, warnings: warnings
        )
    }

    // MARK: Amounts

    /// "Three ways", "4 people", "split 50/50", "in half".
    private mutating func takeHeadcount() -> Int? {
        for index in tokens.indices {
            if tokens[index].lower == "half", index > 0, word(index - 1) == "in" {
                use((index - 1)..<(index + 1))
                return 2
            }
            if ["50", "fifty"].contains(tokens[index].lower), index + 1 < tokens.count,
               tokens[index + 1].lower == tokens[index].lower,
               index + 2 == tokens.count || tokens[index + 2].kind == .pause || word(index + 2) == "with" {
                use(index..<(index + 2))
                return 2
            }
            guard index == 0 || !YapSpokenNumberReader.isNumberWord(word(index - 1)),
                  let number = YapSpokenNumberReader.number(at: index, in: tokens), !number.isUnclear,
                  !number.isTooLarge, number.decimals == 0, (1...100).contains(number.digits) else { continue }
            let end = number.range.upperBound
            guard end < tokens.count else { continue }
            if ["way", "ways", "people", "persons", "person"].contains(word(end))
                || (word(end) == "of" && word(end + 1) == "us") {
                use(index..<(word(end) == "of" ? end + 2 : end + 1))
                return Int(number.digits)
            }
        }
        return nil
    }

    /// A number that is not money: "20% tip", "7 pm".
    private func isAside(_ money: YapSpokenMoney) -> Bool {
        let next = word(money.range.upperBound)
        // "Minus a 10% discount" was not taken off yet.
        guard !money.isNegative, !isBehindDash(money) else { return false }
        if money.isPercent {
            return ["tip", "tax", "off", "discount", "service", "vat", "gratuity"].contains(next)
        }
        return money.currencyNames.isEmpty && ["am", "pm", "o'clock", "a.m", "p.m"].contains(next)
    }

    private mutating func currency(of money: YapSpokenMoney) throws -> YapCurrency {
        let home = parser.defaultCurrency
        guard !money.currencyNames.isEmpty else {
            guard let home, let currency = YapCurrencyCatalog.currency(home) else {
                throw YapExpenseParseError.missingCurrency
            }
            warnings.append(.currencyAssumed(currency.code))
            return currency
        }
        // "$20 Canadian": the name that is more exact settles the others.
        let meanings = money.currencyNames.compactMap { YapCurrencyCatalog.resolve(spoken: $0, preferring: home) }
        guard meanings.count == money.currencyNames.count else { throw YapExpenseParseError.missingCurrency }
        guard let code = meanings.map(\.code).last(where: { code in
            money.currencyNames.allSatisfy { YapCurrencyCatalog.resolve(spoken: $0, preferring: code)?.code == code }
        }) else { throw YapExpenseParseError.conflictingCurrencies }
        guard let currency = YapCurrencyCatalog.currency(code) else { throw YapExpenseParseError.missingCurrency }
        if meanings.allSatisfy({ $0.isUncertain || $0.code != code }) {
            warnings.append(.ambiguousCurrency(currency.code))
        }
        return currency
    }

    private mutating func amount(
        of money: YapSpokenMoney, in currency: YapCurrency, isTotal: Bool
    ) throws -> Int64 {
        let number = money.number
        guard !money.isNegative else { throw YapExpenseParseError.negativeAmount }
        guard !number.isTooLarge else { throw YapExpenseParseError.amountTooLarge }
        guard !number.isUnclear, !(number.mayBeThousands && currency.minorUnitExponent != 3) else {
            throw YapExpenseParseError.ambiguousAmount
        }
        if money.isMinorUnits {
            guard currency.minorUnitExponent == 2 else { throw YapExpenseParseError.ambiguousAmount }
            return try number.minorUnits(exponent: 0)
        }
        guard let alternative = number.alternative else {
            return try number.minorUnits(exponent: currency.minorUnitExponent)
        }
        // "Forty two fifty": 42.50, but in yen it can only be 4250.
        guard currency.minorUnitExponent > 0 else { return try YapMoneyMath.validated(alternative) }
        if isTotal {
            warnings.append(.ambiguousAmount(alternativeMinor: alternative * currency.minorUnitsPerMajor))
        }
        return try number.minorUnits(exponent: currency.minorUnitExponent)
    }

    private func refusePerPerson(after money: YapSpokenMoney) throws {
        let end = money.range.upperBound
        let next = word(end)
        if ["each", "apiece"].contains(next) || (["per", "a"].contains(next) && ["person", "head"].contains(word(end + 1))) {
            throw YapExpenseParseError.amountPerPerson
        }
    }

    /// "84 euros, no wait, 94" and "84 euros plus a 10 tip": which total was meant, or
    /// what it comes to, is not for guessing.
    private func refuseSecondThoughts(_ others: [YapSpokenMoney], after main: YapSpokenMoney) throws {
        guard !others.isEmpty else { return }
        let corrections: Set<String> = ["wait", "actually", "sorry", "scratch", "correction", "mean", "meant", "rather"]
        if tokens.contains(where: { corrections.contains($0.lower) }) || word(main.range.upperBound) == "plus"
            || others.contains(where: { !$0.isPercent && Self.extras.contains(word($0.range.upperBound)) }) {
            throw YapExpenseParseError.multipleAmounts
        }
    }

    /// "Alex hasn't paid", "Maya didn't pay", "a 20 dollar refund".
    private func refuseWhatWasNotPaid() throws {
        for index in tokens.indices {
            let isNegated = ["not", "never"].contains(word(index)) || word(index).hasSuffix("n't")
            if isNegated, ["pay", "paid", "owe", "spend", "cover", "buy"].contains(word(index + 1)) {
                throw YapExpenseParseError.notAnExpense
            }
            if ["refund", "refunds"].contains(word(index)) { throw YapExpenseParseError.notAnExpense }
        }
    }

    // MARK: Who Paid

    private mutating func takePayer(verb: Int?) throws -> YapExpensePerson {
        guard let verb else {
            warnings.append(.payerAssumed)
            return .speaker
        }
        use(verb..<(verb + 1))
        if word(verb + 1) == "by" {
            guard let by = reader.list(at: verb + 2) else { throw YapExpenseParseError.unclearPerson }
            guard by.people.count == 1 else { throw YapExpenseParseError.multiplePayers }
            use((verb + 1)..<by.end)
            return try certain(by.people[0])
        }
        var end = verb
        while end > 0, !used[end - 1], tokens[end - 1].kind == .word, Self.fillers.contains(word(end - 1)) {
            end -= 1
            use(end..<(end + 1))
        }
        guard end > 0, tokens[end - 1].kind == .word, !used[end - 1] else { return .speaker }
        if word(end - 1) == "we" {
            use((end - 1)..<end)
            warnings.append(.payerAssumed)
            return .speaker
        }
        // The longest name that ends right in front of the verb.
        for start in max(0, end - 4)..<end {
            guard !used[start..<end].contains(true), let match = reader.person(at: start), match.end == end else {
                continue
            }
            if case .named(_, let isCertain) = match.person, !isCertain, start > 0, tokens[start - 1].kind == .word {
                continue
            }
            if start > 1, ["and", "plus"].contains(word(start - 1)), isPartOfSubject(endingAt: start - 1) {
                throw YapExpenseParseError.multiplePayers
            }
            use(start..<end)
            return try certain(match.person)
        }
        // "Dinner was paid": by whom was not said.
        warnings.append(.payerAssumed)
        return .speaker
    }

    /// Whether the words in front of "and" are a name that starts the sentence, as in "Alex
    /// and I paid", and not the end of something else: "dinner with Alex and I paid".
    private func isPartOfSubject(endingAt end: Int) -> Bool {
        var start = end
        while start > 0, tokens[start - 1].kind == .word, !Self.fillers.contains(word(start - 1)) { start -= 1 }
        return start < end && reader.person(at: start)?.end == end
    }

    // MARK: Repayments

    /// Who gave it, in "got 30 dollars back from Maya" and "received 30 dollars from Maya".
    private mutating func takeReturned(after verb: Int) -> YapExpensePerson? {
        guard let from = tokens.indices.first(where: { $0 > verb && word($0) == "from" }),
              let match = reader.person(at: from + 1) else { return nil }
        if let back = tokens.indices.first(where: { $0 > verb && word($0) == "back" }) {
            use(back..<(back + 1))
        } else if word(verb) == "received" {
            warnings.append(.repaymentAssumed)
        } else {
            return nil
        }
        use(from..<match.end)
        return match.person
    }

    private mutating func settlement(
        verb: Int, payer: YapExpensePerson
    ) throws -> (from: YapExpensePerson, to: YapExpensePerson)? {
        let kind = Self.verbs[tokens[verb].lower]
        guard kind == .gave || ["paid", "pays"].contains(tokens[verb].lower) else { return nil }
        var index = verb + 1
        var hasBack = false
        var recipient: YapExpensePerson?
        while index < tokens.count {
            if word(index) == "back", !used[index] {
                hasBack = true
                use(index..<(index + 1))
                index += 1
            } else if recipient == nil, !used[index], let match = reader.person(at: index, allowsLowercase: hasBack || kind == .gave) {
                recipient = match.person
                use(index..<match.end)
                index = match.end
            } else if used[index] {
                index += 1
            } else {
                break
            }
        }
        if recipient == nil, let to = tokens.indices.first(where: { $0 > verb && word($0) == "to" && !used[$0] }),
           let match = reader.person(at: to + 1) {
            recipient = match.person
            use(to..<match.end)
        }
        guard recipient != nil || hasBack else { return nil }
        // "Alex paid back 30 dollars": to whoever is telling it.
        let to = try certain(recipient ?? .speaker)
        if case .everyone = to { throw YapExpenseParseError.unclearPerson }
        if !hasBack, !["repaid", "reimbursed", "returned", "refunded"].contains(tokens[verb].lower) {
            warnings.append(.repaymentAssumed)
        }
        return (payer, to)
    }

    private mutating func repayment(
        from: YapExpensePerson, to: YapExpensePerson, total: Int64, currency: YapCurrency
    ) throws -> YapParsedExpenseDraft {
        let description = takeDescription()
        let (payer, recipient) = try twoPeople(from, to)
        warnAboutNewPeople([payer, recipient])
        return YapParsedExpenseDraft(
            kind: .settlement, payer: payer, recipient: recipient, amountMinor: total, currencyCode: currency.code,
            description: description, participants: [recipient], split: .equal, warnings: warnings
        )
    }

    /// The names of two people money goes between. Refuses one person in two spellings, or
    /// as "me" and by name.
    private mutating func twoPeople(
        _ one: YapExpensePerson, _ other: YapExpensePerson
    ) throws -> (String, String) {
        let names = (try name(one), try name(other))
        guard YapTripName.key(names.0) != YapTripName.key(names.1) else { throw YapExpenseParseError.unclearPerson }
        return names
    }

    // MARK: Shares

    /// The amounts besides the total, each with the person it belongs to.
    private mutating func takeShares(
        _ amounts: [YapSpokenMoney], of main: YapSpokenMoney, currency: YapCurrency, isClearTotal: Bool
    ) throws -> [Share] {
        guard !amounts.isEmpty else { return [] }
        let after = amounts.map { shareOwner(after: $0) }
        let before = amounts.map { shareOwner(before: $0) }
        func isComplete(_ owners: [(YapExpensePerson, Range<Int>)?]) -> Bool {
            let people = owners.compactMap { $0?.0 }
            return people.count == amounts.count
                && !people.indices.contains { people[..<$0].contains(people[$0]) }
        }
        let owners: [(YapExpensePerson, Range<Int>)?]
        switch (isComplete(after), isComplete(before)) {
        case (true, true): throw YapExpenseParseError.unclearShares
        case (true, false): owners = after
        case (false, true): owners = before
        case (false, false):
            if amounts.contains(where: \.isPercent) { throw YapExpenseParseError.unclearShares }
            // "Tip 10", "plus 10": belongs to the total, and was not added up.
            // So does "minus 10". The dash in "COVID-19" takes nothing off.
            let hasExtra = tokens.contains { Self.extras.contains($0.lower) || $0.lower == "plus" }
                || amounts.contains { isAdjustment($0, of: main) || $0.isMinorUnits || !$0.currencyNames.isEmpty }
            if hasExtra || !isClearTotal { throw YapExpenseParseError.multipleAmounts }
            // "2 beers", "room 12": numbers in passing, unless one was given to somebody.
            guard zip(after, before).allSatisfy({ $0 == nil && $1 == nil }) else {
                throw YapExpenseParseError.unclearShares
            }
            return []
        }
        var shares: [Share] = []
        for (money, owner) in zip(amounts, owners) {
            guard let owner else { continue }
            use(money.range)
            use(owner.1)
            shares.append(Share(money: money, person: try certain(owner.0)))
        }
        // "20 for Maya and the rest for me".
        if let rest = tokens.indices.first(where: { word($0) == "rest" && !used[$0] }) {
            var next = rest + 1
            while ["for", "is", "on", "goes", "to"].contains(word(next)) { next += 1 }
            guard let match = reader.person(at: next) else { throw YapExpenseParseError.unclearShares }
            use((rest > 0 && word(rest - 1) == "the" ? rest - 1 : rest)..<match.end)
            shares.append(Share(money: nil, person: try certain(match.person)))
        }
        return shares
    }

    /// Whether a number may change the total, and is not one in passing: "30 dollars – 10",
    /// "84 euros minus 10", "12 dinars and 500 fils".
    private func isAdjustment(_ money: YapSpokenMoney, of main: YapSpokenMoney) -> Bool {
        if money.number.isTooLarge || isBehindDash(money) { return true }
        if money.isNegative { return !isInsideWord(money.range.lowerBound) }
        return startOfLead(money) == main.range.upperBound
    }

    /// Where the words that only lead up to an amount begin: the "and then" of "and then 10".
    private func startOfLead(_ money: YapSpokenMoney) -> Int {
        var start = money.range.lowerBound
        while start > 0, YapSpokenMoneyReader.hedges.contains(word(start - 1))
            || ["and", "plus", "then"].contains(word(start - 1)) || ["(", "."].contains(tokens[start - 1].text) {
            start -= 1
        }
        return start
    }

    /// Whether a dash that was taken for a pause stands in front of the amount.
    private func isBehindDash(_ money: YapSpokenMoney) -> Bool {
        let index = startOfLead(money) - 1
        return index >= 0 && tokens[index].kind == .pause && YapSpokenLexer.isDash(tokens[index].text)
    }

    /// "Minus" takes something off. When it is not part of an amount, what it takes off was
    /// not understood.
    private func refuseLostMinus(_ amounts: [YapSpokenMoney]) throws {
        guard let minus = tokens.indices.first(where: { index in
            word(index) == "minus" && !amounts.contains { $0.range.contains(index) }
        }) else { return }
        throw amounts.contains { $0.range.lowerBound > minus }
            ? YapExpenseParseError.negativeAmount : YapExpenseParseError.unclearPerson
    }

    /// The dash in "COVID-19", but not the one in "84 euros-10" or "dinner−10".
    private func isInsideWord(_ dash: Int) -> Bool {
        tokens[dash].isAttached && ["-", "\u{2010}", "\u{2011}"].contains(tokens[dash].text) && !word(dash - 1).isEmpty
            && YapCurrencyCatalog.resolve(spoken: word(dash - 1)) == nil
    }

    /// "40 for Alex", "40% Alex".
    private func shareOwner(after money: YapSpokenMoney) -> (YapExpensePerson, Range<Int>)? {
        var index = money.range.upperBound
        while ["for", "is", "on", "from", "to", "of", "it"].contains(word(index)) { index += 1 }
        guard let match = reader.person(at: index), !Self.isEveryone(match.person) else { return nil }
        // "40 beers": a thing. "40 for alex" may be in small letters, "40 alex" may not.
        if case .named(_, let isCertain) = match.person, !isCertain, index == money.range.upperBound { return nil }
        return (match.person, index..<match.end)
    }

    /// "Alex 40", "Alex owes 40", "me: 60%".
    private func shareOwner(before money: YapSpokenMoney) -> (YapExpensePerson, Range<Int>)? {
        var end = money.range.lowerBound
        while end > 0, tokens[end - 1].text == ":" || ["owes", "owe", "had", "pays", "gets", "is", "has"].contains(word(end - 1)) {
            end -= 1
        }
        guard end > 0 else { return nil }
        for start in max(0, end - 4)..<end {
            guard !used[start..<end].contains(true), let match = reader.person(at: start, allowsLowercase: false),
                  match.end == end, !Self.isEveryone(match.person) else { continue }
            return (match.person, start..<money.range.lowerBound)
        }
        return nil
    }

    private mutating func split(
        _ shares: [Share], total: Int64, currency: YapCurrency
    ) throws -> ([String], YapTripSplit) {
        let names = try shares.map { try name($0.person) }
        guard Set(names.map(YapTripName.key)).count == names.count else { throw YapExpenseParseError.unclearShares }
        let isPercent = shares.contains { $0.money?.isPercent == true }
        guard shares.allSatisfy({ $0.money == nil || $0.money?.isPercent == isPercent }) else {
            throw YapExpenseParseError.unclearShares
        }
        let whole = isPercent ? 10_000 : total
        let failure: YapExpenseParseError = isPercent ? .percentagesDoNotAddUp : .sharesDoNotAddUp
        var parts: [Int64] = []
        for share in shares {
            guard let money = share.money else { continue }
            if isPercent {
                guard !money.isNegative else { throw YapExpenseParseError.negativeAmount }
                guard !money.number.isUnclear else { throw YapExpenseParseError.ambiguousAmount }
                parts.append(try money.number.minorUnits(exponent: 2))
            } else {
                // "$" on a trip in Canada is whatever the total was in.
                guard money.currencyNames.allSatisfy({
                    YapCurrencyCatalog.resolve(spoken: $0, preferring: currency.code)?.code == currency.code
                }) else { throw YapExpenseParseError.conflictingCurrencies }
                parts.append(try amount(of: money, in: currency, isTotal: false))
            }
        }
        let sum = try parts.reduce(Int64(0), YapMoneyMath.add)
        if parts.count < shares.count {
            guard sum < whole else { throw failure }
            parts.append(whole - sum)
        } else if sum != whole {
            throw failure
        }
        let byName = Dictionary(uniqueKeysWithValues: zip(names, parts))
        return (names, isPercent ? .percentages(byName.mapValues { Int($0) }) : .exactMinorUnits(byName))
    }

    // MARK: Who Shares It

    /// The people the sentence names. `isExact` when they are the whole list ("for", "split
    /// between"), and not when they are the company of whoever paid ("with").
    private mutating func takePeople(
        verb: Int?
    ) throws -> (people: [YapExpensePerson], isExact: Bool, object: YapExpensePerson?) {
        var people: [YapExpensePerson] = []
        var hasWith = false
        var object: YapExpensePerson?

        // "Bought me lunch", "owes Maya 20".
        if let verb, verb + 1 < tokens.count, !used[verb + 1], let match = reader.person(at: verb + 1, allowsLowercase: false),
           Self.verbs[tokens[verb].lower] == .owes || match.person == .speaker || isKnown(match.person) {
            object = try certain(match.person)
            people.append(match.person)
            use((verb + 1)..<match.end)
        } else if let verb, Self.verbs[tokens[verb].lower] == .owes,
                  let to = tokens.indices.first(where: { $0 > verb && word($0) == "to" }),
                  let match = reader.person(at: to + 1) {
            object = try certain(match.person)
            use(to..<match.end)
        }

        var index = 0
        while index < tokens.count {
            defer { index += 1 }
            guard !used[index] else { continue }
            let isIntroduced = ["with", "between", "among", "amongst", "for", "including"].contains(word(index))
            if isIntroduced, let list = reader.list(at: index + 1), !used[index + 1] {
                let isWith = ["with", "including"].contains(word(index))
                guard word(index) != "for" || isListOfPeople(list, for: index) else { continue }
                for person in list.people { _ = try certain(person) }
                people += list.people
                if isWith { hasWith = true }
                use(index..<list.end)
            } else if index > 0, tokens[index - 1].kind == .pause, let list = reader.list(at: index, allowsLowercase: false),
                      list.end == tokens.count || tokens[list.end].kind == .pause || word(list.end) == "split",
                      list.people.allSatisfy({ $0 == .speaker || isKnown($0) }) {
                // "Paid 40 bucks for gas. Me, Alex and Sam."
                people += list.people
                use(index..<list.end)
            }
        }
        return (people, !hasWith, object)
    }

    /// Whether "for ..." names people or what the money was for.
    private mutating func isListOfPeople(_ list: (people: [YapExpensePerson], end: Int), for index: Int) -> Bool {
        // "For Alex's birthday", "for sushi rolls": more words belong to it.
        if list.end < tokens.count, tokens[list.end].kind == .word, !used[list.end],
           !YapExpensePeopleReader.notNames.contains(word(list.end)) { return false }
        if list.people.allSatisfy({ $0.isPronounOrGroup || isKnown($0) }) { return true }
        let hasPurpose = tokens.indices.contains { other in
            other < index && !used[other] && ["for", "on"].contains(word(other))
        } || tokens[..<index].indices.contains { !used[$0] && isContent($0) }
        let areCapitalized = list.people.allSatisfy {
            if case .named(_, let isCertain) = $0 { return isCertain }
            return true
        }
        if hasPurpose, areCapitalized || list.people.count > 1 { return true }
        let hasPeopleLater = tokens.indices.contains { other in
            other >= list.end && !used[other] && ["for", "with", "between", "among"].contains(word(other))
        }
        if areCapitalized, list.people.count > 1, !hasPeopleLater { return true }
        if areCapitalized, !hasPeopleLater, case .named(let name, _)? = list.people.first {
            // "For Disneyland" or "for Priya": taken for a thing, which moves no debt.
            warnings.append(.uncertainName(name))
        }
        return false
    }

    private func isContent(_ index: Int) -> Bool {
        tokens[index].kind == .word && !Self.fillers.contains(word(index))
            && !YapExpensePeopleReader.notNames.contains(word(index))
    }

    private func isKnown(_ person: YapExpensePerson) -> Bool {
        guard case .named(let name, _) = person else { return false }
        let key = YapTripName.key(name)
        return parser.knownParticipants.contains { YapTripName.key($0) == key }
    }

    static func isEveryone(_ person: YapExpensePerson) -> Bool {
        if case .everyone = person { return true }
        return false
    }

    private func certain(_ person: YapExpensePerson) throws -> YapExpensePerson {
        guard person != .unclear else { throw YapExpenseParseError.unclearPerson }
        return person
    }

    private mutating func name(_ person: YapExpensePerson) throws -> String {
        switch person {
        case .speaker: return parser.speaker
        case .named(let name, let isCertain):
            if !isCertain, !warnings.contains(.uncertainName(name)) { warnings.append(.uncertainName(name)) }
            return name
        case .everyone, .unclear: throw YapExpenseParseError.unclearPerson
        }
    }

    private mutating func expand(_ people: [YapExpensePerson], payer: String) throws -> [String] {
        var names: [String] = []
        for person in people {
            guard case .everyone(let except) = person else {
                names.append(try name(person))
                continue
            }
            if parser.knownParticipants.isEmpty, !warnings.contains(.participantsMissing) {
                warnings.append(.participantsMissing)
            }
            let left = Set(try except.map { YapTripName.key(try name($0)) })
            names += ([parser.speaker] + parser.knownParticipants + [payer]).filter { !left.contains(YapTripName.key($0)) }
        }
        return names
    }

    private func unique(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert(YapTripName.key($0)).inserted }
    }

    private mutating func warnAboutNewPeople(_ names: [String]) {
        guard !parser.knownParticipants.isEmpty else { return }
        let known = Set((parser.knownParticipants + [parser.speaker]).map(YapTripName.key))
        for name in unique(names) where !known.contains(YapTripName.key(name)) {
            warnings.append(.newParticipant(name))
        }
    }

    // MARK: What It Was For

    /// What follows "for" or "on"; failing that, the words left over next to the amount:
    /// "dinner was 84 euros", "84 euros dinner with Alex".
    private mutating func takeDescription() -> String {
        for index in tokens.indices where !used[index] && ["for", "on"].contains(word(index)) {
            let text = descriptionText(from: index + 1)
            if !text.isEmpty, !["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
                .contains(text.lowercased()) { return text }
        }
        for index in tokens.indices where !used[index] && isContent(index) {
            let text = descriptionText(from: index)
            if !text.isEmpty { return text }
        }
        return ""
    }

    private func descriptionText(from start: Int) -> String {
        var index = start
        while Self.articles.contains(word(index)) { index += 1 }
        var words: [String] = []
        while index < tokens.count, !used[index] {
            let token = tokens[index]
            if token.kind == .pause {
                // "Wine, cheese and bread" goes on; the end of a sentence does not.
                guard token.text == ",", index + 1 < tokens.count, !used[index + 1], isContent(index + 1),
                      !words.isEmpty else { break }
                words[words.count - 1] += ","
            } else if token.kind == .minus {
                // Part of a name, as in "COVID-19", or the end of it.
                guard token.isAttached, let last = words.last, index + 1 < tokens.count, !used[index + 1],
                      tokens[index + 1].isAttached else { break }
                index += 1
                words[words.count - 1] = last + token.text + tokens[index].text
            } else {
                if Self.descriptionEnds.contains(token.lower) { break }
                if ["last", "this"].contains(token.lower),
                   ["night", "morning", "afternoon", "evening", "week", "weekend"].contains(word(index + 1)) { break }
                words.append(token.text)
            }
            index += 1
        }
        let loose: Set<String> = [
            "and", "with", "for", "was", "were", "is", "it", "that", "cost", "costs", "came", "to", "the", "a", "of",
            "at", "on", "in", "total", "so", "then", "out"
        ]
        while let last = words.last, loose.contains(last.lowercased().trimmingCharacters(in: .punctuationCharacters)) {
            words.removeLast()
        }
        if let last = words.last, last.hasSuffix(",") { words[words.count - 1] = String(last.dropLast()) }
        return words.joined(separator: " ")
    }

    // MARK: Words

    private func word(_ index: Int) -> String {
        tokens.indices.contains(index) && tokens[index].kind == .word ? tokens[index].lower : ""
    }

    private mutating func use(_ range: Range<Int>) {
        for index in range where used.indices.contains(index) { used[index] = true }
    }
}
