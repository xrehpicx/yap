import Foundation

// Finds the numbers and the money in a spoken sentence: "84 euros", "$1,250.50", "forty two
// fifty", "twelve thousand five hundred yen", "60%". Used by `YapVoiceExpenseParser`.

// MARK: - Tokens

struct YapSpokenToken: Equatable {
    enum Kind: Equatable {
        case word
        /// Digits with whatever separators were in them: `1,250.50`.
        case number
        /// `$`, `€`, `CA$`.
        case currencySymbol
        case percent
        case minus
        /// A comma, semicolon, colon or the end of a sentence.
        case pause
    }

    var kind: Kind
    /// As written.
    var text: String
    var lower: String
    /// No space between this token and the one before it: the `k` in `5k`.
    var isAttached: Bool

    var isCapitalized: Bool { text.first?.isUppercase == true }
}

enum YapSpokenLexer {
    static func tokens(_ sentence: String) -> [YapSpokenToken] {
        let characters = Array(
            sentence.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2212}", with: "-")
        )
        var tokens: [YapSpokenToken] = []
        var index = 0
        var isAttached = false

        func add(_ kind: YapSpokenToken.Kind, _ text: String) {
            tokens.append(YapSpokenToken(kind: kind, text: text, lower: text.lowercased(), isAttached: isAttached))
            isAttached = true
        }
        func isDigit(_ position: Int) -> Bool {
            characters.indices.contains(position) && characters[position].isASCII && characters[position].isNumber
        }

        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace {
                isAttached = false
                index += 1
            } else if isDigit(index) || (character == "." && isDigit(index + 1)
                && (!isAttached || tokens.last?.kind == .currencySymbol)) {
                var end = index + 1
                while isDigit(end) || (end < characters.count && ".,".contains(characters[end]) && isDigit(end + 1)) {
                    end += 1
                }
                add(.number, String(characters[index..<end]))
                index = end
            } else if character.isLetter {
                var end = index + 1
                while end < characters.count {
                    let next = characters[end]
                    let joinsLetters = "'.".contains(next) && end + 1 < characters.count && characters[end + 1].isLetter
                    guard next.isLetter || next.unicodeScalars.allSatisfy({ $0.properties.isJoinControl })
                        || joinsLetters else { break }
                    end += 1
                }
                let word = String(characters[index..<end])
                // "CA$", "US$", "R$".
                if end < characters.count, "$¥".contains(characters[end]), word.count <= 2 {
                    add(.currencySymbol, word + String(characters[end]))
                    index = end + 1
                } else {
                    add(.word, word)
                    index = end
                }
            } else {
                switch character {
                case "%": add(.percent, "%")
                case "&", "+": add(.word, "and")
                case ",", ";", ":", ".", "!", "?", "(", ")", "—", "–": add(.pause, String(character))
                case "-":
                    // A hyphen inside "eighty-four" is a space. In front of an amount it is
                    // a minus: "-50", "-$50".
                    let next = index + 1 < characters.count ? characters[index + 1] : " "
                    let isLeading = !isAttached || tokens.last?.kind == .currencySymbol
                    if isLeading, next.isNumber || next == "$" || next == "€" || next == "£" || next == "₹" || next == "¥" {
                        add(.minus, "-")
                    } else if !isAttached {
                        add(.pause, "-")
                    }
                default:
                    if YapCurrencyCatalog.resolve(spoken: String(character)) != nil {
                        add(.currencySymbol, String(character))
                    } else if character.unicodeScalars.contains(where: { $0.properties.isEmoji }) {
                        add(.word, String(character))
                    }
                }
                index += 1
            }
        }
        return tokens
    }
}

// MARK: - Numbers

/// A number read from the sentence, kept as digits and a count of decimals: 42.50 is 4250
/// with two.
struct YapSpokenNumber: Equatable {
    var range: Range<Int>
    var digits: Int64
    var decimals: Int
    /// The other way to hear it: "forty two fifty" is 42.50, but could be 4250.
    var alternative: Int64?
    /// "1.234" is one and a bit in a currency with three decimals, and could be over a
    /// thousand in any other.
    var mayBeThousands = false
    /// It cannot be told what number was meant: "five six seven".
    var isUnclear = false
    var isTooLarge = false

    /// In minor units with `exponent` decimals. Throws when it has more decimals than that.
    func minorUnits(exponent: Int) throws -> Int64 {
        guard !isTooLarge else { throw YapMoneyError.amountTooLarge }
        if decimals <= exponent {
            let (scaled, overflow) = digits.multipliedReportingOverflow(
                by: YapMoneyMath.powerOfTen(exponent - decimals)
            )
            guard !overflow else { throw YapMoneyError.amountTooLarge }
            return try YapMoneyMath.validated(scaled)
        }
        let divisor = YapMoneyMath.powerOfTen(decimals - exponent)
        guard digits % divisor == 0 else { throw YapMoneyError.tooManyDecimals }
        return try YapMoneyMath.validated(digits / divisor)
    }
}

enum YapSpokenNumberReader {
    private static let units: [String: Int64] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9
    ]
    private static let teens: [String: Int64] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19
    ]
    private static let tens: [String: Int64] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fourty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
        "eighty": 80, "ninety": 90
    ]
    private static let scales: [String: Int64] = [
        "hundred": 100, "thousand": 1_000, "k": 1_000, "grand": 1_000, "lakh": 100_000, "lakhs": 100_000,
        "million": 1_000_000
    ]

    static func isNumberWord(_ word: String) -> Bool {
        units[word] != nil || teens[word] != nil || tens[word] != nil || scales[word] != nil
    }

    /// The number that starts at `start`, if there is one.
    static func number(at start: Int, in tokens: [YapSpokenToken]) -> YapSpokenNumber? {
        guard tokens.indices.contains(start),
              var number = tokens[start].kind == .number ? written(at: start, in: tokens) : spoken(at: start, in: tokens)
        else { return nil }
        if number.isUnclear {
            // All the numbers in a row are one that is not understood. Left on its own, the
            // "34 dollars" of "12 34 dollars" would pass for the amount.
            var end = number.range.upperBound
            while end < tokens.count, tokens[end].kind == .number || isNumberWord(tokens[end].lower)
                || ["oh", "point"].contains(tokens[end].lower) { end += 1 }
            number.range = start..<end
        }
        return number
    }

    // MARK: Digits

    private static func written(at start: Int, in tokens: [YapSpokenToken]) -> YapSpokenNumber {
        var number = YapSpokenNumber(range: start..<(start + 1), digits: 0, decimals: 0)
        guard let (digits, decimals, mayBeThousands) = parts(of: tokens[start].text) else {
            // Digits that do not read as one number.
            number.isUnclear = true
            return number
        }
        number.decimals = decimals
        number.mayBeThousands = mayBeThousands
        guard digits.count <= 15, let value = Int64(digits) else {
            number.isTooLarge = true
            return number
        }
        number.digits = value
        // "5k", "1.5 million", "12 hundred".
        if start + 1 < tokens.count, let scale = scales[tokens[start + 1].lower],
           tokens[start + 1].lower != "k" || tokens[start + 1].isAttached {
            number.range = start..<(start + 2)
            let (scaled, overflow) = value.multipliedReportingOverflow(by: scale)
            number.digits = scaled
            number.isTooLarge = overflow
        }
        // "42 50" and "5 thousand 200" are two numbers in a row: not for guessing.
        if number.range.upperBound < tokens.count {
            let next = tokens[number.range.upperBound]
            if next.kind == .number || (next.kind == .word && isNumberWord(next.lower)) { number.isUnclear = true }
        }
        return number
    }

    /// `1,250.50`, `1.250,50`, `84,50`, `1,00,000` as digits and decimals. `nil` when the
    /// separators make no sense.
    private static func parts(of text: String) -> (digits: String, decimals: Int, mayBeThousands: Bool)? {
        let dots = text.filter { $0 == "." }.count
        let commas = text.filter { $0 == "," }.count
        var decimalSeparator: Character?
        var mayBeThousands = false
        if dots > 0, commas > 0 {
            // Whichever comes last is the decimal one, and there can only be one of those.
            guard let last = text.last(where: { $0 == "." || $0 == "," }) else { return nil }
            decimalSeparator = last
            guard (last == "." ? dots : commas) == 1 else { return nil }
        } else if dots == 1 {
            // "0.500" and "1234.500" can only be decimals.
            let sides = text.split(separator: ".", omittingEmptySubsequences: false)
            mayBeThousands = sides[1].count == 3 && (1...3).contains(sides[0].count) && sides[0] != "0"
            decimalSeparator = "."
        } else if commas == 1, let fraction = text.split(separator: ",").last, fraction.count != 3 {
            decimalSeparator = ","
        }

        var whole = Substring(text)
        var fraction = Substring()
        if let decimalSeparator, let position = text.lastIndex(of: decimalSeparator) {
            whole = text[..<position]
            fraction = text[text.index(after: position)...]
        }
        let groups = whole.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        if groups.count > 1 {
            // Groups of three, or the Indian way: a last one of three and twos before it.
            let middle = groups.dropFirst().dropLast()
            guard (1...3).contains(groups[0].count), groups.last?.count == 3,
                  middle.allSatisfy({ $0.count == 3 }) || middle.allSatisfy({ $0.count == 2 }) else { return nil }
        }
        let digits = groups.joined() + fraction
        // Leading zeros do not make a number large.
        let significant = digits.drop { $0 == "0" }
        return (significant.isEmpty ? "0" : String(significant), fraction.count, mayBeThousands)
    }

    // MARK: Words

    private static func spoken(at start: Int, in tokens: [YapSpokenToken]) -> YapSpokenNumber? {
        guard let first = cardinal(at: start, in: tokens) else { return nil }
        var number = YapSpokenNumber(range: start..<first.end, digits: first.value, decimals: 0)
        func word(_ index: Int) -> String? {
            tokens.indices.contains(index) && tokens[index].kind == .word ? tokens[index].lower : nil
        }

        if word(first.end) == "point" {
            // "twelve point five", "twelve point two five", "twelve point twenty five".
            var end = first.end + 1
            var fraction = ""
            while let digit = word(end).flatMap({ units[$0] ?? ($0 == "oh" ? 0 : nil) }) {
                fraction += String(digit)
                end += 1
            }
            if fraction.isEmpty, let pair = cardinal(at: end, in: tokens), (10...99).contains(pair.value) {
                fraction = String(pair.value)
                end = pair.end
            }
            guard !fraction.isEmpty, fraction.count <= 6, first.value < 1_000_000_000 else {
                number.isUnclear = true
                return number
            }
            number.digits = first.value * YapMoneyMath.powerOfTen(fraction.count) + (Int64(fraction) ?? 0)
            number.decimals = fraction.count
            number.range = start..<end
            return number
        }

        if let second = cardinal(at: first.end, in: tokens) {
            // "forty two fifty": a price without its "and". Anything else in a row, such as
            // "five six" or "forty two fifty ten", is not a number anybody can be sure of.
            number.range = start..<second.end
            if (10...99).contains(second.value), (1...999).contains(first.value), !first.hasScale,
               cardinal(at: second.end, in: tokens) == nil {
                number.digits = first.value * 100 + second.value
                number.decimals = 2
                number.alternative = number.digits
            } else {
                number.isUnclear = true
            }
        } else if word(first.end) == "oh" {
            // "one oh five" is 105, or 1.05.
            number.isUnclear = true
        } else if first.end < tokens.count, tokens[first.end].kind == .number {
            number.isUnclear = true
        }
        return number
    }

    /// One number in words, as far as it goes by the rules: "a hundred and twenty", "twelve
    /// thousand five hundred". Stops where a new number starts, as in "forty two | fifty".
    private static func cardinal(
        at start: Int, in tokens: [YapSpokenToken]
    ) -> (value: Int64, end: Int, hasScale: Bool)? {
        var total: Int64 = 0
        var current: Int64 = 0
        /// The size of what may still follow: after "forty" only a unit.
        var room: Int64 = 1_000
        var lastScale = Int64.max
        var hasScale = false
        var index = start
        var end = start

        func word(_ index: Int) -> String? {
            tokens.indices.contains(index) && tokens[index].kind == .word ? tokens[index].lower : nil
        }
        if let article = word(index), article == "a" || article == "an" {
            guard let next = word(index + 1), scales[next] != nil, next != "k" else { return nil }
            current = 1
            room = 0
            index += 1
        }
        while let token = word(index) {
            if let value = units[token] {
                guard room >= 10, value > 0 || index == start else { break }
                current += value
                room = 0
            } else if let value = teens[token] {
                guard room >= 100 else { break }
                current += value
                room = 0
            } else if let value = tens[token] {
                guard room >= 100 else { break }
                current += value
                room = 10
            } else if token == "hundred" {
                guard (1...99).contains(current) else { break }
                current *= 100
                room = 100
                hasScale = true
            } else if let scale = scales[token], token != "k" {
                guard (1...9_999).contains(current), scale < lastScale else { break }
                total += current * scale
                current = 0
                lastScale = scale
                room = 1_000
                hasScale = true
            } else if token == "and" {
                // Inside a number only: "a hundred and twenty". Not "a hundred and Alex".
                guard hasScale, room >= 100, let next = word(index + 1),
                      units[next] != nil || teens[next] != nil || tens[next] != nil else { break }
                index += 1
                continue
            } else {
                break
            }
            index += 1
            end = index
        }
        return end > start ? (total + current, end, hasScale) : nil
    }
}

// MARK: - Money

/// A number in the sentence along with the currency said next to it.
struct YapSpokenMoney: Equatable {
    /// The tokens it takes up, its currency included.
    var range: Range<Int>
    var number: YapSpokenNumber
    /// The names said for the currency: "$" and "euros" in "$84 euros".
    var currencyNames: [String]
    /// Said in cents or pence only: "fifty cents".
    var isMinorUnits = false
    var isNegative = false
    var isPercent = false
}

enum YapSpokenMoneyReader {
    /// Everything that reads as a number, in the order it was said.
    static func amounts(in tokens: [YapSpokenToken]) -> [YapSpokenMoney] {
        var found: [YapSpokenMoney] = []
        var index = 0
        while index < tokens.count {
            guard let money = money(at: index, in: tokens) else {
                index += 1
                continue
            }
            found.append(money)
            index = money.range.upperBound
        }
        return found
    }

    private static let minorNames: [String: String?] = [
        "cent": nil, "cents": nil, "pence": "GBP", "penny": "GBP", "pennies": nil, "paise": "INR"
    ]

    private static func money(at start: Int, in tokens: [YapSpokenToken]) -> YapSpokenMoney? {
        var numberStart = start
        var isNegative = false
        var names: [String] = []
        // "-$50", "$-50", "minus 50", "€ 84", "EUR 84".
        while numberStart < tokens.count {
            let token = tokens[numberStart]
            if token.kind == .minus || ["minus", "negative"].contains(token.lower) {
                isNegative = true
            } else if token.kind == .currencySymbol, names.isEmpty {
                names.append(token.text)
            } else if token.kind == .word, token.text.count == 3, names.isEmpty,
                      YapCurrencyCatalog.currency(token.text) != nil, token.text == token.text.uppercased() {
                names.append(token.text)
            } else {
                break
            }
            numberStart += 1
        }
        guard let number = YapSpokenNumberReader.number(at: numberStart, in: tokens) else { return nil }
        var money = YapSpokenMoney(
            range: start..<number.range.upperBound, number: number, currencyNames: names, isNegative: isNegative
        )
        let next = number.range.upperBound
        guard next < tokens.count else { return money }

        if tokens[next].kind == .percent || ["percent", "pct"].contains(tokens[next].lower) {
            money.isPercent = true
            money.range = start..<(next + 1)
            return money
        }
        if let (name, end) = currencyName(at: next, in: tokens) {
            money.currencyNames.append(name)
            money.range = start..<end
            readCents(into: &money, tokens: tokens)
        } else if names.isEmpty, let minorCurrency = minorNames[tokens[next].lower] {
            money.isMinorUnits = true
            money.range = start..<(next + 1)
            if let minorCurrency { money.currencyNames.append(minorCurrency) }
        }
        return money
    }

    /// The longest currency name starting here: "Canadian dollars" rather than nothing.
    private static func currencyName(at start: Int, in tokens: [YapSpokenToken]) -> (String, Int)? {
        for length in [3, 2, 1] where start + length <= tokens.count {
            let words = tokens[start..<(start + length)]
            guard words.allSatisfy({ $0.kind == .word || $0.kind == .currencySymbol }) else { continue }
            let name = words.map(\.text).joined(separator: " ")
            guard YapCurrencyCatalog.resolve(spoken: name) != nil else { continue }
            return (name, start + length)
        }
        return nil
    }

    /// "42 dollars and 50 cents", "42 euros 50".
    private static func readCents(into money: inout YapSpokenMoney, tokens: [YapSpokenToken]) {
        guard money.number.decimals == 0, !money.number.isUnclear, !money.number.isTooLarge,
              money.number.digits < 1_000_000_000_000 else { return }
        var start = money.range.upperBound
        let hasAnd = start < tokens.count && tokens[start].lower == "and"
        if hasAnd { start += 1 }
        guard let cents = YapSpokenNumberReader.number(at: start, in: tokens),
              cents.decimals == 0, !cents.isUnclear, (0...99).contains(cents.digits) else { return }
        var end = cents.range.upperBound
        let isNamed = end < tokens.count && minorNames[tokens[end].lower] != nil
        if isNamed {
            end += 1
        } else {
            // Without "cents": two digits right behind, and not a share, as in "60 bucks 40
            // for Alex", nor something with a currency of its own.
            guard !hasAnd, cents.digits >= 10 else { return }
            if end < tokens.count {
                let next = tokens[end]
                guard next.kind != .percent, next.kind != .currencySymbol, next.lower != "percent",
                      currencyName(at: end, in: tokens) == nil else { return }
                if next.lower == "for", tokens[(end + 1)...].contains(where: {
                    $0.kind == .number || YapSpokenNumberReader.isNumberWord($0.lower)
                }) { return }
            }
        }
        money.number.digits = money.number.digits * 100 + cents.digits
        money.number.decimals = 2
        money.range = money.range.lowerBound..<end
    }
}
