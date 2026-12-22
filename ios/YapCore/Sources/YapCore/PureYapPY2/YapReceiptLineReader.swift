import Foundation

// Turns the lines text recognition found on a receipt into a `YapReceipt`: merchant, items,
// subtotal, tax, tip and total. A line it cannot read is left out, and an amount it is not
// sure of is missing rather than guessed: `YapReceiptSpokenSplitEngine` then refuses.

public enum YapReceiptLineReader {
    static let maxLines = 200
    static let maxLineBytes = 512

    private enum Kind { case item, subtotal, tax, tip, discount, total, skipped }

    /// - Parameters:
    ///   - lines: from top to bottom, the amount of an item in the same line as its name.
    ///   - currencyHint: the trip's currency. Settles what "$" is, and is used when the receipt
    ///     has no sign at all.
    ///   - gate: nothing is read while anything is locked or muted.
    public static func receipt(
        lines: [String], capturedAt: Date, currencyHint: String?, gate: YapPY2Gate, id: UUID = UUID()
    ) -> YapReceipt? {
        guard gate.isOpen, lines.count <= maxLines else { return nil }
        let short = lines.filter { $0.utf8.prefix(maxLineBytes + 1).count <= maxLineBytes }
        let currency = currency(of: short.map(YapPY2SecretScrubber.visible), hint: currencyHint)
        let exponent = currency?.minorUnitExponent ?? 2

        var receipt = YapReceipt(id: id, capturedAt: capturedAt, currencyCode: currency?.code, totalMinor: nil)
        var totals: [Int] = [], subtotals: [Int] = [], tips: [Int] = []
        var taxes = 0, discounts = 0, hasTax = false, isReadable = true, mayHaveName = true
        // Below "Wi-Fi password:" comes the password, also when there is an amount behind it.
        var trail = YapPY2HeaderTrail()
        for raw in lines {
            guard raw.utf8.prefix(maxLineBytes + 1).count <= maxLineBytes else {
                trail.passUnreadable()
                continue
            }
            let line = YapPY2SecretScrubber.visible(raw)
            guard line.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let priced = split(line, exponent: exponent)
            let passed = trail.pass(texts(of: raw, label: priced?.label), isPriced: priced != nil)
            if passed.isHeader { mayHaveName = false }
            // Judged as it was read: what `visible` takes out may be what broke a secret word up.
            let isSecret = passed.isSecret
                || (YapPY2SecretScrubber.hidesSomething(raw) && YapPY2SecretScrubber.hasSecret(raw, isSpoken: false))
            guard let (label, amount) = priced else {
                // The first line of words that is not an amount is the name of the place.
                if mayHaveName, receipt.merchant == nil, receipt.items.isEmpty, line.contains(where: \.isLetter), kind(of: line) == .item {
                    mayHaveName = !isSecret && !YapPY2SecretScrubber.hasSecret(line, isSpoken: false)
                    if mayHaveName { receipt.merchant = YapPY2SecretScrubber.label(line, limit: 60) }
                }
                continue
            }
            let kind = kind(of: label)
            switch kind {
            case .skipped: continue
            case .subtotal: subtotals.append(amount)
            case .total: totals.append(amount)
            case .tip: tips.append(amount)
            case .tax:
                hasTax = true
                taxes += amount
            case .discount: discounts += abs(amount)
            case .item:
                guard label.contains(where: \.isLetter) else { continue }
                if amount < 0 {
                    discounts += -amount
                } else {
                    let (name, quantity) = quantity(of: label)
                    // An item that must not be shown still counts.
                    receipt.items.append(.init(
                        name: isSecret ? "" : YapPY2SecretScrubber.label(name, limit: 80) ?? "", amountMinor: amount, quantity: quantity
                    ))
                }
            }
            if kind != .discount, kind != .item, amount < 0 { isReadable = false }
        }
        guard isReadable else { return nil }
        receipt.subtotalMinor = Set(subtotals).count == 1 ? subtotals[0] : nil
        receipt.taxMinor = hasTax ? taxes : nil
        // Several different ones are suggestions.
        receipt.tipMinor = Set(tips).count == 1 ? tips[0] : nil
        receipt.discountMinor = discounts > 0 ? discounts : nil
        // "Total" and "Grand total" may differ. Then only the one that adds up is sure.
        let different = Set(totals)
        if different.count == 1 {
            receipt.totalMinor = totals[0]
        } else {
            let fitting = different.filter(receipt.addsUp)
            receipt.totalMinor = fitting.count == 1 ? fitting.first : nil
        }
        return receipt
    }

    // MARK: Lines

    /// What `YapPY2HeaderTrail` is to look at.
    ///
    /// - Parameter label: the line without its amount, when it has one.
    private static func texts(of raw: String, label: String?) -> [String] {
        // An amount by itself, "USD 0.00" as much as "$0.00".
        guard !YapPY2SecretScrubber.isAmountOnly(raw) else { return [raw] }
        guard let label else { return [raw] }
        guard label.contains(where: { $0.isLetter || $0.isNumber }) else { return [] }
        // The label has lost its tabs, and the colon of "PIN : $0.00".
        guard let digit = raw.lastIndex(where: \.isNumber), let gap = raw[..<digit].lastIndex(where: \.isWhitespace) else { return [label] }
        return [label, String(raw[..<gap])]
    }

    /// The same for the name of an item, which should have no amount in it but may.
    static func texts(ofItem name: String, exponent: Int) -> [String] {
        guard YapPY2SecretScrubber.fits(name) else { return [name] }
        return texts(of: name, label: split(YapPY2SecretScrubber.visible(name), exponent: exponent)?.label)
    }

    private static let skippedWords: Set<String> = [
        "visa", "mastercard", "amex", "maestro", "debit", "credit", "card", "auth", "approval", "approved", "change",
        "cash", "tendered", "paid", "payment", "suggested", "suggestion", "balance", "iban", "savings", "points", "contactless", "pan"
    ]
    private static let taxWords: Set<String> = ["tax", "vat", "gst", "hst", "pst", "qst", "cgst", "sgst", "mwst", "tva", "iva", "ust"]
    private static let tipWords: Set<String> = ["tip", "gratuity", "service"]
    private static let discountWords: Set<String> = ["discount", "coupon", "promo", "rabatt"]
    private static let totalWords: Set<String> = ["total", "totale", "gesamt", "summe"]

    private static func kind(of label: String) -> Kind {
        let words = label.lowercased().split { !$0.isLetter }.map(String.init)
        let all = Set(words)
        // "Balance due" and "amount due" are the total.
        let isDue = all.contains("due") && !all.isDisjoint(with: ["amount", "balance", "total"])
        if !isDue, !all.isDisjoint(with: skippedWords) { return .skipped }
        if all.contains("subtotal") || (all.contains("sub") && all.contains("total")) || (all.contains("net") && all.contains("total")) { return .subtotal }
        if !all.isDisjoint(with: discountWords) { return .discount }
        if !all.isDisjoint(with: taxWords) { return .tax }
        if !all.isDisjoint(with: tipWords) { return .tip }
        return isDue || !all.isDisjoint(with: totalWords) ? .total : .item
    }

    /// The line without the amount at its end, and the amount.
    private static func split(_ line: String, exponent: Int) -> (label: String, amount: Int)? {
        var words = line.split(separator: " ").map(String.init)
        // "12.50 A", "12.50 EUR", "12.50 € TX": a tax letter or the currency.
        for _ in 0..<2 {
            guard words.count > 1, let last = words.last, !last.contains(where: \.isNumber),
                  last.count == 1 || YapPY2SecretScrubber.isTaxFlag(last) || YapCurrencyCatalog.resolve(spoken: last) != nil else { break }
            words.removeLast()
        }
        guard let last = words.popLast(), let amount = amount(last, exponent: exponent) else { return nil }
        // "Tea - 3.00", "Tea $ 3.00", "Discount -$ 3.00", "Tea USD 3.00".
        var isNegative = false
        while let mark = words.last, isCurrencyMark(mark, isAlone: words.count == 1) {
            isNegative = isNegative || (mark.count > 1 && YapPY2SecretScrubber.plainNumbers(mark).contains("-"))
            words.removeLast()
        }
        return (words.joined(separator: " "), isNegative ? -abs(amount) : amount)
    }

    /// Whether a word in front of an amount belongs to the amount.
    ///
    /// - Parameter isAlone: nothing else is left of the line. "USD 3.00" has no name then, but
    ///   "Crown 3.00" has.
    private static func isCurrencyMark(_ word: String, isAlone: Bool) -> Bool {
        guard word.contains(where: { $0.isLetter || $0.isNumber }) else { return true }
        let name = word.trimmingCharacters(in: CharacterSet(charactersIn: "-−–—+():*"))
        guard let found = YapCurrencyCatalog.resolve(spoken: name) else { return false }
        return !isAlone || [found.code, found.code.lowercased()].contains(name) || name.unicodeScalars.contains { $0.properties.generalCategory == .currencySymbol }
    }

    /// "12.50", "$1,234.50", "12,50€", "-3.00", "3.00-", "(3.00)", "$3.00A", "٣٫٥٠". Only with exactly the
    /// decimals the currency has: a "12" may be a table or a house number.
    static func amount(_ word: String, exponent: Int) -> Int? {
        guard word.utf8.count <= 32 else { return nil }
        let characters = Array(YapPY2SecretScrubber.plainNumbers(word))
        guard let first = characters.firstIndex(where: \.isNumber), let last = characters.lastIndex(where: \.isNumber) else { return nil }
        let (before, after) = (characters[..<first], characters[(last + 1)...])
        guard let (sign, hasFlag) = sign(before: before, after: after) else { return nil }
        // Without decimals and a currency, "12A" is a seat.
        guard !hasFlag || exponent > 0 || !sign.isEmpty else { return nil }
        let isNegative = (before + after).contains { "-(".contains($0) }

        var groups: [[Character]] = [[]]
        var separators: [Character] = []
        for character in characters[first...last] {
            if character.isASCII, character.isNumber {
                groups[groups.count - 1].append(character)
            } else if ".,'".contains(character) {
                separators.append(character)
                groups.append([])
            } else {
                return nil
            }
        }
        var whole = groups
        var decimals: [Character] = []
        if exponent > 0 {
            guard let point = separators.popLast(), ".,".contains(point), groups.last?.count == exponent else { return nil }
            decimals = whole.removeLast()
            // "1.234.50" has one sign for two things.
            guard !separators.contains(point) else { return nil }
        }
        guard Set(separators).count <= 1, let lead = whole.first, !lead.isEmpty,
              whole.count == 1 || lead.count <= 3, whole.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
        let digits = String(whole.joined() + decimals)
        guard digits.count <= 12, let amount = Int(digits), amount <= Int(YapMoneyLimits.maximumMinorUnits) else { return nil }
        return isNegative ? -amount : amount
    }

    /// Tax letters that are units when they are small.
    private static let units: Set<String> = ["g", "h", "ft"]

    /// The currency in what is around the digits of an amount, empty when there is none, and
    /// whether a tax letter is behind them. `nil` when there is something else.
    private static func sign(before: ArraySlice<Character>, after: ArraySlice<Character>) -> (currency: String, hasFlag: Bool)? {
        let front = before.filter { !"-()*".contains($0) }
        let back = after.filter { !"-()*#".contains($0) }
        for length in 0...min(3, back.count) where length == 0 || YapPY2SecretScrubber.isTaxFlag(String(back.suffix(length))) {
            let currency = String(front + back.dropLast(length))
            // "19.30h" is a time and "1.50g" a weight, but "$1.50g" is a price.
            if currency.isEmpty, units.contains(String(back)) { return nil }
            if currency.isEmpty || (currency.count <= 3 && YapCurrencyCatalog.resolve(spoken: currency) != nil) { return (currency, length > 0) }
        }
        return nil
    }

    /// "2 x Beer", "2x Beer", "2 Beer" and "Beer x2".
    private static func quantity(of label: String) -> (name: String, quantity: Int) {
        var words = label.split(separator: " ").map(String.init)
        func count(_ word: String) -> Int? {
            let bare = word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "x×"))
            guard bare.count <= 2, let count = Int(bare), (1...99).contains(count) else { return nil }
            return count
        }
        if words.count > 1, let number = count(words[0]) {
            words.removeFirst()
            if words.count > 1, ["x", "×"].contains(words[0].lowercased()) { words.removeFirst() }
            return (words.joined(separator: " "), number)
        }
        if words.count > 1, let last = words.last, "x×".contains(last.lowercased().prefix(1)), let number = count(last) {
            return (words.dropLast().joined(separator: " "), number)
        }
        return (label, 1)
    }

    /// The one currency the amounts are in. `nil` when there are two, or none and no hint.
    private static func currency(of lines: [String], hint: String?) -> YapCurrency? {
        let home = hint.flatMap(YapCurrencyCatalog.currency)
        var codes = Set<String>()
        for line in lines {
            for word in line.split(separator: " ") where word.utf8.count <= 32 {
                let characters = Array(YapPY2SecretScrubber.plainNumbers(String(word)))
                var sign = characters.filter { !$0.isNumber && !".,-()':*".contains($0) }
                // "$3.00A" is in "$".
                if let first = characters.firstIndex(where: \.isNumber), let last = characters.lastIndex(where: \.isNumber),
                   let found = Self.sign(before: characters[..<first], after: characters[(last + 1)...]) { sign = Array(found.currency) }
                let isCode = sign.count == 3 && sign.allSatisfy { $0.isASCII && $0.isUppercase }
                let isSign = sign.count <= 3 && String(sign).unicodeScalars.contains { $0.properties.generalCategory == .currencySymbol }
                guard isCode || isSign, line.contains(where: \.isNumber),
                      let found = YapCurrencyCatalog.resolve(spoken: String(sign), preferring: home?.code) else { continue }
                codes.insert(found.code)
            }
        }
        // "$" and "CAD" on one receipt are both Canadian.
        if codes.count == 2, codes.contains("USD"), let other = codes.first(where: { $0 != "USD" }),
           YapCurrencyCatalog.resolve(spoken: "$", preferring: other)?.code == other { codes = [other] }
        guard codes.count <= 1 else { return nil }
        return codes.first.flatMap(YapCurrencyCatalog.currency) ?? home
    }
}
