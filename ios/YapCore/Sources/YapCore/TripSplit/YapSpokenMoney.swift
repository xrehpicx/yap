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
        /// A dash in front of an amount. Any other dash is a pause or left out.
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
    /// Everything that may be typed or dictated for a minus: hyphens, the minus sign, en and
    /// em dashes, and their small, wide and emoji forms.
    private static let dashes: Set<Character> = [
        "-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{2015}", "\u{207B}", "\u{2212}",
        "\u{2796}", "\u{FE58}", "\u{FE63}", "\u{FF0D}"
    ]
    private static let longDashes: Set<String> = ["\u{2013}", "\u{2014}", "\u{2015}"]

    static func isDash(_ text: String) -> Bool { text.count == 1 && text.allSatisfy(dashes.contains) }

    /// Digits, dashes and currency signs without what only changes how they look, such as the
    /// invisible selector in an emoji minus. Left in, they would not be recognized, and "➖️50"
    /// would lose its minus. Digits of other scripts become 0 to 9.
    private static func plain(_ character: Character) -> Character {
        guard let first = character.unicodeScalars.first else { return character }
        if first.properties.numericType == .decimal, let digit = Character(first).wholeNumberValue {
            return Character(String(digit))
        }
        if first == "\u{2019}" { return "'" }
        let base = Character(first)
        return dashes.contains(base) || first.properties.generalCategory == .currencySymbol ? base : character
    }

    static func tokens(_ sentence: String) -> [YapSpokenToken] {
        let characters = sentence.map(plain)
        var tokens: [YapSpokenToken] = []
        var index = 0
        var isAttached = false

        func add(_ kind: YapSpokenToken.Kind, _ text: String) {
            tokens.append(YapSpokenToken(kind: kind, text: text, lower: text.lowercased(), isAttached: isAttached))
            isAttached = true
        }
        /// Whether ".50" is a decimal here, and not the end of a sentence with "50" behind it.
        func mayStartWithPoint() -> Bool {
            guard isAttached, let last = tokens.last else { return true }
            return last.kind == .currencySymbol || last.kind == .minus || last.text == "("
                || YapCurrencyCatalog.resolve(spoken: last.text) != nil
        }
        func isDigit(_ position: Int) -> Bool {
            characters.indices.contains(position) && characters[position].isASCII && characters[position].isNumber
        }

        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace {
                isAttached = false
                index += 1
            } else if isDigit(index) || (character == "." && isDigit(index + 1) && mayStartWithPoint()) {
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
                } else if word.lowercased() == "u.s" {
                    // The last dot of "U.S. dollars" ends no sentence.
                    add(.word, "US")
                    index = end < characters.count && characters[end] == "." ? end + 1 : end
                } else {
                    add(.word, word)
                    index = end
                }
            } else if dashes.contains(character) {
                add(.minus, String(character))
                index += 1
            } else {
                switch character {
                case "%": add(.percent, "%")
                case "&", "+": add(.word, "and")
                case "¢": add(.word, "cents")
                case ",", ";", ":", ".", "!", "?", "(", ")": add(.pause, String(character))
                default:
                    if YapCurrencyCatalog.resolve(spoken: String(character)) != nil {
                        add(.currencySymbol, String(character))
                    } else if character.isNumber {
                        // "1½" is not 1. What cannot be read must not go missing.
                        add(.number, String(character))
                    } else if character.unicodeScalars.contains(where: { $0.properties.isEmoji }) {
                        add(.word, String(character))
                    }
                }
                index += 1
            }
        }
        return settlingDashes(in: tokens)
    }

    /// Decides what each dash is.
    ///
    /// In front of an amount it is a minus, whatever kind of dash it is and with or without
    /// a space or a currency in between: "-50", "- 50 dollars", "-KWD 50", "$-50". "Dinner -
    /// 50 dollars" may not have meant one, but refusing it is safer than guessing. There are
    /// two exceptions. Inside "eighty-four" or "10-20" it is a space, and what then stands
    /// next to each other is one number or an unclear one. And a long dash between two
    /// thoughts, "groceries — 40 for Alex", is a pause. `YapExpenseReading` still sees it, and
    /// accepts it in front of somebody's share only.
    private static func settlingDashes(in tokens: [YapSpokenToken]) -> [YapSpokenToken] {
        var settled: [YapSpokenToken] = []
        for (index, token) in tokens.enumerated() {
            guard token.kind == .minus else {
                settled.append(token)
                continue
            }
            if YapSpokenMoneyReader.isSign(at: index, in: tokens) {
                if index > 0, token.isAttached, isNumeric(tokens[index - 1]), isNumeric(tokens[index + 1]) { continue }
                var dash = token
                if longDashes.contains(token.text), isBetweenThoughts(index, in: tokens) { dash.kind = .pause }
                settled.append(dash)
            } else if !token.isAttached || longDashes.contains(token.text) {
                var pause = token
                pause.kind = .pause
                settled.append(pause)
            }
        }
        return settled
    }

    private static func isNumeric(_ token: YapSpokenToken) -> Bool {
        token.kind == .number || YapSpokenNumberReader.isNumberWord(token.lower)
    }

    /// Whether the dash has a space on both sides or on neither, and something in front that
    /// an amount does not belong to. "Paid – 50" and "€ – 50" are amounts.
    private static func isBetweenThoughts(_ index: Int, in tokens: [YapSpokenToken]) -> Bool {
        guard index > 0, tokens[index].isAttached == tokens[index + 1].isAttached else { return false }
        let before = tokens[index - 1]
        if before.kind == .minus || YapExpenseReading.verbs[before.lower] != nil { return false }
        // The "euros" of "84 euros — 40 for Alex" have their amount already.
        let isCurrency = YapCurrencyCatalog.resolve(spoken: before.text) != nil
        return !isCurrency || (index > 1 && isNumeric(tokens[index - 2]))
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
    /// More decimals than are kept, and than any currency has.
    var isTooPrecise = false

    /// In minor units with `exponent` decimals. Throws when it has more decimals than that,
    /// however many those are: "0.000000000000000000001".
    func minorUnits(exponent: Int) throws -> Int64 {
        guard !isTooLarge else { throw YapMoneyError.amountTooLarge }
        guard !isTooPrecise else { throw YapMoneyError.tooManyDecimals }
        guard digits != 0 else { throw YapMoneyError.zeroAmount }
        // Zeros at the end say nothing: 12.500 dollars are 12.50. Taken off one by one, as
        // the power of ten for any number of decimals would not fit.
        var (amount, left) = (digits, decimals)
        while left > exponent {
            guard amount % 10 == 0 else { throw YapMoneyError.tooManyDecimals }
            amount /= 10
            left -= 1
        }
        return try YapMoneyMath.validated(
            YapMoneyMath.multiply(amount, YapMoneyMath.powerOfTen(exponent - left))
        )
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
        readPoint(into: &number, tokens: tokens)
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

    /// The decimals of "twelve point five", "12 point 5", "twelve point twenty five".
    private static func readPoint(into number: inout YapSpokenNumber, tokens: [YapSpokenToken]) {
        let point = number.range.upperBound
        guard !number.isUnclear, !number.isTooLarge, !number.isTooPrecise,
              point < tokens.count, tokens[point].lower == "point" else { return }
        guard number.decimals == 0, number.digits < 1_000_000_000,
              let (fraction, end) = fraction(at: point + 1, in: tokens), fraction.count <= 6,
              let decimals = Int64(fraction), let scale = try? YapMoneyMath.powerOfTen(fraction.count) else {
            number.isUnclear = true
            return
        }
        number.digits = number.digits * scale + decimals
        number.decimals = fraction.count
        number.mayBeThousands = false
        number.range = number.range.lowerBound..<end
        // "One point five million" is not 1.5, nor is "one point five 20".
        number.isUnclear = end < tokens.count
            && (tokens[end].kind == .number || isNumberWord(tokens[end].lower) || tokens[end].lower == "point")
    }

    /// The digits said after "point": "five", "two five", "twenty five", "25".
    private static func fraction(at start: Int, in tokens: [YapSpokenToken]) -> (digits: String, end: Int)? {
        guard tokens.indices.contains(start) else { return nil }
        if tokens[start].kind == .number {
            let text = tokens[start].text
            return text.allSatisfy(\.isASCII) && text.allSatisfy(\.isNumber) ? (text, start + 1) : nil
        }
        var end = start
        var digits = ""
        while end < tokens.count, let digit = units[tokens[end].lower] ?? (tokens[end].lower == "oh" ? 0 : nil) {
            digits += String(digit)
            end += 1
        }
        if digits.isEmpty, let pair = cardinal(at: start, in: tokens), (10...99).contains(pair.value) {
            return (String(pair.value), pair.end)
        }
        return digits.isEmpty ? nil : (digits, end)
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
            // Too long: by the part before the decimals, or by those alone.
            number.isTooLarge = digits.count - decimals > 15
            number.isTooPrecise = !number.isTooLarge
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
        guard text.allSatisfy(\.isASCII) else { return nil }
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
        // More than three decimals can only end in zeros: "1.0000000000000000" is 1.
        while fraction.count > 3, fraction.last == "0" { fraction.removeLast() }
        let digits = groups.joined() + fraction
        // Leading zeros do not make a number large.
        let significant = digits.drop { $0 == "0" }
        return (significant.isEmpty ? "0" : String(significant), fraction.count, mayBeThousands)
    }

    // MARK: Words

    private static func spoken(at start: Int, in tokens: [YapSpokenToken]) -> YapSpokenNumber? {
        // "Point five", with nothing in front. Not "at this point five".
        if tokens[start].lower == "point", fraction(at: start + 1, in: tokens) != nil,
           start == 0 || !["this", "that", "the", "a", "some", "which"].contains(tokens[start - 1].lower) {
            return YapSpokenNumber(range: start..<start, digits: 0, decimals: 0)
        }
        guard let first = cardinal(at: start, in: tokens) else { return nil }
        var number = YapSpokenNumber(range: start..<first.end, digits: first.value, decimals: 0)
        func word(_ index: Int) -> String? {
            tokens.indices.contains(index) && tokens[index].kind == .word ? tokens[index].lower : nil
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

    static let signWords: Set<String> = ["minus", "negative", "less"]
    /// What may be said between a sign and its amount: "minus about 50 dollars".
    static let hedges: Set<String> = [
        "about", "around", "roughly", "approximately", "almost", "nearly", "like", "maybe", "just", "only", "another",
        "some", "the", "a", "an", "um", "uh"
    ]

    /// Whether the dash at `index` stands in front of an amount.
    static func isSign(at index: Int, in tokens: [YapSpokenToken]) -> Bool {
        YapSpokenNumberReader.number(at: lead(at: index, in: tokens).end, in: tokens) != nil
    }

    /// The sign and the currency in front of a number, in any order and number: "-$50", "$-50",
    /// "minus 50", "- KWD 50", "-US $50", "€ 84", "CAD $84". Once there is a sign, everything
    /// that can stand between it and a number is stepped over, so that it never gets lost.
    private static func lead(
        at start: Int, in tokens: [YapSpokenToken]
    ) -> (names: [String], isNegative: Bool, end: Int) {
        var names: [String] = []
        var isNegative = false
        var index = start
        while index < tokens.count, YapSpokenNumberReader.number(at: index, in: tokens) == nil {
            let token = tokens[index]
            if token.kind == .minus || signWords.contains(token.lower) {
                isNegative = true
                index += 1
                // " -Xyz $50": written as a sign, whatever the word may be.
                if token.kind == .minus, !token.isAttached, index + 1 < tokens.count, tokens[index].kind == .word,
                   tokens[index].isAttached, tokens[index + 1].kind == .currencySymbol { index += 1 }
            } else if let (name, end) = leadingCurrency(at: index, in: tokens),
                      isNegative || isPlainlyCurrency(index..<end, in: tokens) {
                names.append(name)
                index = end
            } else if isNegative, hedges.contains(token.lower) || ["(", "."].contains(token.text) {
                index += 1
            } else {
                break
            }
        }
        return (names, isNegative, index)
    }

    /// A symbol, or a code in capitals. Other words, such as the "won" of "won 50 dollars",
    /// are a currency behind a number only.
    private static func isPlainlyCurrency(_ range: Range<Int>, in tokens: [YapSpokenToken]) -> Bool {
        let token = tokens[range.lowerBound]
        return tokens[range].contains { $0.kind == .currencySymbol }
            || (token.text.count == 3 && token.text == token.text.uppercased()
                && YapCurrencyCatalog.currency(token.text) != nil)
    }

    /// A currency in front of its amount, along with the dot of "Rs. 50".
    private static func leadingCurrency(at start: Int, in tokens: [YapSpokenToken]) -> (String, Int)? {
        guard let (name, end) = currencyName(at: start, in: tokens) else { return nil }
        return (name, end < tokens.count && tokens[end].text == "." ? end + 1 : end)
    }

    private static func money(at start: Int, in tokens: [YapSpokenToken]) -> YapSpokenMoney? {
        let (names, isNegative, numberStart) = lead(at: start, in: tokens)
        guard let number = YapSpokenNumberReader.number(at: numberStart, in: tokens) else { return nil }
        var money = YapSpokenMoney(
            range: start..<number.range.upperBound, number: number, currencyNames: names, isNegative: isNegative
        )
        let next = number.range.upperBound
        if next < tokens.count, tokens[next].kind == .percent || ["percent", "pct"].contains(tokens[next].lower) {
            money.isPercent = true
            money.range = start..<(next + 1)
            return money
        }
        if next < tokens.count, let (name, end) = currencyName(at: next, in: tokens) {
            money.currencyNames.append(name)
            money.range = start..<end
            readCents(into: &money, tokens: tokens)
        } else if next < tokens.count, names.isEmpty, let minorCurrency = minorNames[tokens[next].lower] {
            money.isMinorUnits = true
            money.range = start..<(next + 1)
            if let minorCurrency { money.currencyNames.append(minorCurrency) }
        }
        if hasFraction(around: money, tokens: tokens) { money.number.isUnclear = true }
        return money
    }

    /// The longest currency name starting here: "Canadian dollars" rather than nothing.
    private static func currencyName(at start: Int, in tokens: [YapSpokenToken]) -> (String, Int)? {
        for length in [3, 2, 1] where start + length <= tokens.count {
            let words = tokens[start..<(start + length)]
            guard words.allSatisfy({ $0.kind == .word || $0.kind == .currencySymbol }) else { continue }
            let name = words.map(\.text).joined(separator: " ")
            if YapCurrencyCatalog.resolve(spoken: name) != nil { return (name, start + length) }
            // "US $", "AU $", "Australian $". Not the "us $" of "gave us $50".
            guard length > 1, words.last?.text == "$", words.first?.isCapitalized == true else { continue }
            let place = words.dropLast().map(\.text).joined(separator: " ")
            guard place.count > 1 else { continue }
            for name in [place + "$", place + " dollars"] where YapCurrencyCatalog.resolve(spoken: name) != nil {
                return (name, start + length)
            }
        }
        return nil
    }

    /// Whether the amount has more to it that is not read: "two dollars and a half", "half a
    /// million dollars", "half of 50 dollars", "a dollar fifty".
    private static func hasFraction(around money: YapSpokenMoney, tokens: [YapSpokenToken]) -> Bool {
        func word(_ index: Int) -> String { tokens.indices.contains(index) ? tokens[index].lower : "" }
        let (start, end) = (money.range.lowerBound, money.range.upperBound)
        if word(end) == "and", ["a", "one", "three"].contains(word(end + 1)),
           ["half", "quarter", "quarters", "third"].contains(word(end + 2)) { return true }
        if word(start - 1) == "half", ["a", "an"].contains(word(start)) { return true }
        if word(start - 2) == "half", ["a", "of", "the"].contains(word(start - 1)) { return true }
        return money.currencyNames.isEmpty && ["a", "an"].contains(word(start - 2))
            && YapCurrencyCatalog.resolve(spoken: word(start - 1)) != nil
    }

    /// "42 dollars and 50 cents", "42 euros 50".
    private static func readCents(into money: inout YapSpokenMoney, tokens: [YapSpokenToken]) {
        guard money.number.decimals == 0, !money.number.isUnclear, !money.number.isTooLarge,
              money.number.digits < 1_000_000_000_000 else { return }
        var start = money.range.upperBound
        let hasAnd = start < tokens.count && tokens[start].lower == "and"
        if hasAnd { start += 1 }
        guard let cents = YapSpokenNumberReader.number(at: start, in: tokens) else { return }
        // The digits say nothing when the number could not be read: they are 0 for one that
        // is too large.
        let isReadable = !cents.isTooLarge && !cents.isTooPrecise && !cents.isUnclear && cents.decimals == 0
            && (0...99).contains(cents.digits)
        var end = cents.range.upperBound
        if end < tokens.count, let minorCurrency = minorNames[tokens[end].lower] {
            end += 1
            if let minorCurrency { money.currencyNames.append(minorCurrency) }
            guard isReadable else {
                money.number.isTooLarge = cents.isTooLarge
                money.number.isUnclear = !cents.isTooLarge
                money.range = money.range.lowerBound..<end
                return
            }
        } else {
            guard isReadable else { return }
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
