import Foundation

// The answer to what was just typed, offered as a chip: "185 split 3 ways", "72f in c",
// "4pm Tokyo time". Worked out on the phone with arithmetic and Foundation's time zone
// data; there is no network call and no model. A wrong chip is worse than none, so anything
// that could also be a date, a phone number or a range is left alone.

/// One suggestion for the end of the draft.
public struct YapInlineSuggestion: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Kind: String, Equatable, Sendable {
        case math, split, unit, timezone
    }

    /// The part of the draft it stands in for. Valid for the draft it was resolved from.
    public var replaceRange: Range<String.Index>
    public var chipLabel: String
    public var replacementText: String
    public var kind: Kind

    public init(replaceRange: Range<String.Index>, chipLabel: String, replacementText: String, kind: Kind) {
        self.replaceRange = replaceRange
        self.chipLabel = chipLabel
        self.replacementText = replacementText
        self.kind = kind
    }

    public func applied(to draft: String) -> String {
        draft.replacingCharacters(in: replaceRange, with: replacementText)
    }

    /// The same change for a keyboard, which can only delete backward from the cursor and
    /// type: what follows the range ("?", a space) is deleted with it and typed again.
    public func keystrokes(in draft: String) -> (deleteCount: Int, insertion: String) {
        (
            draft.distance(from: replaceRange.lowerBound, to: draft.endIndex),
            replacementText + draft[replaceRange.upperBound...]
        )
    }

    /// Never the text: this may end up in a log.
    public var description: String { "YapInlineSuggestion(\(kind.rawValue))" }
    public var debugDescription: String { description }
}

public struct YapInlineUtilityResolver: Sendable {
    /// Only this much of the end of the draft is looked at, so it costs the same per key
    /// press in a long note as in an empty one.
    static let window = 120

    /// Where the user is: what times are converted to.
    public var timeZone: TimeZone
    public var uses24HourClock: Bool
    /// For a bill typed without a currency sign.
    public var currencySymbol: String

    public init(timeZone: TimeZone = .current, uses24HourClock: Bool = false, currencySymbol: String = "$") {
        self.timeZone = timeZone
        self.uses24HourClock = uses24HourClock
        self.currencySymbol = currencySymbol
    }

    /// The suggestion for the end of `draft` (the text before the cursor), if there is one.
    /// Always `nil` in a password field and under Privacy Lock.
    public func suggestion(for draft: String, context: YapPsychicFieldContext, now: Date = Date()) -> YapInlineSuggestion? {
        guard context.allowsInlineUtilities, let clause = Clause(endOf: draft) else { return nil }
        guard let found = timeSuggestion(clause.text, now: now)
            ?? Self.unitSuggestion(clause.text)
            ?? splitSuggestion(clause.text)
            ?? Self.mathSuggestion(clause.text) else { return nil }
        var range = clause.range(found.range, in: draft)
        // "125 * 4 = ?": the question mark is part of the question.
        if clause.text.hasSuffix("="), let mark = draft.lastIndex(where: { !$0.isWhitespace }), draft[mark] == "?" {
            range = range.lowerBound..<draft.index(after: mark)
        }
        return YapInlineSuggestion(
            replaceRange: range,
            chipLabel: found.label ?? found.text,
            replacementText: found.text,
            kind: found.kind
        )
    }

    private struct Found {
        var range: Range<String.Index>
        var text: String
        var label: String?
        var kind: YapInlineSuggestion.Kind
    }

    /// The end of the draft's last line, without the punctuation dictation puts after it.
    private struct Clause {
        let text: String
        private let start: String.Index

        init?(endOf draft: String) {
            var tail = draft.suffix(YapInlineUtilityResolver.window)
            let isCut = tail.startIndex > draft.startIndex
            if let newline = tail.lastIndex(where: \.isNewline) {
                tail = tail[tail.index(after: newline)...]
            } else if isCut {
                // Do not start in the middle of a number.
                guard let space = tail.firstIndex(where: \.isWhitespace) else { return nil }
                tail = tail[space...]
            }
            func trimSpaces() {
                while tail.last?.isWhitespace == true { tail.removeLast() }
            }
            trimSpaces()
            if let last = tail.last, ".?!".contains(last) {
                tail.removeLast()
                trimSpaces()
            }
            guard tail.contains(where: \.isNumber) || tail.count >= 4 else { return nil }
            text = String(tail)
            start = tail.startIndex
        }

        func range(_ range: Range<String.Index>, in draft: String) -> Range<String.Index> {
            let lower = draft.index(start, offsetBy: text.distance(from: text.startIndex, to: range.lowerBound))
            let upper = draft.index(lower, offsetBy: text.distance(from: range.lowerBound, to: range.upperBound))
            return lower..<upper
        }
    }

    /// "5 to 10 km" and "2-4pm" are ranges: converting only the second half would leave the
    /// two ends in different units.
    private static let rangeBefore = YapPsychicPattern(#"(?:\d|\d\s*[ap]\.?m\.?|noon|midnight)\s*(?:to|or|and|until|till|through|-|–|—)\s*$"#)

    private static func endsRange(_ text: String, at index: String.Index) -> Bool {
        rangeBefore.matches(String(text[..<index]))
    }

    // MARK: - Numbers

    private static let number = #"(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?"#
    private static let currency = #"[$€£¥₹]"#
    /// Nothing that would make the number after it part of something longer.
    private static let numberStart = #"(?<![\w.,/:$€£¥₹\-–])"#

    private static func decimal(_ text: String) -> Decimal? {
        let digits = text.replacingOccurrences(of: ",", with: "")
        guard digits.filter(\.isNumber).count <= 15 else { return nil }
        return Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func rounded(_ value: Decimal, _ places: Int) -> Decimal {
        var source = value, result = Decimal()
        NSDecimalRound(&result, &source, places, .plain)
        return result
    }

    private static func format(_ value: Decimal, places: Int, padded: Bool = false, grouped: Bool = false) -> String {
        let result = rounded(value, places)
        let parts = NSDecimalNumber(decimal: result.magnitude).stringValue.split(separator: ".")
        var whole = String(parts[0])
        var fraction = parts.count > 1 ? String(parts[1]) : ""
        if padded, !fraction.isEmpty {
            fraction += String(repeating: "0", count: max(0, places - fraction.count))
        }
        if grouped {
            var out = ""
            for (index, digit) in whole.enumerated() {
                if index > 0, (whole.count - index) % 3 == 0 { out.append(",") }
                out.append(digit)
            }
            whole = out
        }
        return (result < 0 ? "-" : "") + whole + (fraction.isEmpty ? "" : "." + fraction)
    }

    private static func money(_ value: Decimal, symbol: String, grouped: Bool) -> String {
        let amount = format(value.magnitude, places: symbol == "¥" ? 0 : 2, padded: true, grouped: grouped)
        return (value < 0 ? "-" : "") + symbol + amount
    }

    // MARK: - Splitting a bill

    private static let countWords = [
        "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
    ]
    private static let billPattern = "(\(currency))?\\s?(\(number))"
    private static let tipPattern = #"(?:\s*(?:\+|plus|with|and)\s*(?:an?\s+)?(\d+(?:\.\d+)?)\s*(?:%|percent)(?:\s+tip)?)?"#
    private static let countPattern = "(\\d{1,3}|\(countWords.keys.sorted().joined(separator: "|")))"
    private static let sharersPattern = #"(\s+(?:ways?|people|persons|friends|of us))?"#
    /// "185 split 3 ways", "$185 + 20% tip split between 4".
    private static let billFirst = YapPsychicPattern(
        "\(numberStart)\(billPattern)\(tipPattern)\\s+split\\s+(by\\s+|between\\s+|among\\s+|into\\s+)?\(countPattern)\(sharersPattern)\(tipPattern)$"
    )
    /// "split 185 3 ways", "split $90 between 4 people with 20% tip".
    private static let splitFirst = YapPsychicPattern(
        "\\bsplit\\s+(?:the\\s+)?\(billPattern)\(tipPattern)\\s+(by\\s+|between\\s+|among\\s+|into\\s+)?\(countPattern)\(sharersPattern)\(tipPattern)$"
    )

    private func splitSuggestion(_ text: String) -> Found? {
        guard let match = Self.billFirst.first(in: text) ?? Self.splitFirst.first(in: text),
              match[4] != nil || match[6] != nil,
              let amountText = match[2], let bill = Self.decimal(amountText), bill > 0,
              let countText = match[5]?.lowercased(),
              let count = Self.countWords[countText] ?? Int(countText), (2...100).contains(count) else { return nil }
        var total = bill
        if let tip = (match[3] ?? match[7]).flatMap(Self.decimal) {
            total += bill * tip / 100
        }
        let share = Self.money(total / Decimal(count), symbol: match[1] ?? currencySymbol, grouped: amountText.contains(","))
        return Found(range: match.range, text: "\(share) each", kind: .split)
    }

    // MARK: - Arithmetic

    private enum Operator { case add, subtract, multiply, divide }

    private struct Token {
        enum Kind: Equatable {
            case number(Decimal), percent, open, close, op(Operator)
        }
        var kind: Kind
        var range: Range<String.Index>
        var currency: String?
        var isGrouped = false
        /// An operator that can only mean arithmetic. "24/7", "9-5" and "4x4" do not.
        var isUnmistakable = false
        /// "minus", not "-".
        var isWord = false
    }

    private static let tokenPattern = YapPsychicPattern(
        "(\(currency))?\\s?(\(number)|\\.\\d+)"
            + #"|(%|\bpercent\b)|(\()|(\))|(\+|\bplus\b)|(-|−|\bminus\b)"#
            + #"|(\*|×|\btimes\b|\bmultiplied by\b|(?<![a-z])x(?![a-z]))|(/|÷|\bdivided by\b)"#
    )
    /// "18% of 240".
    private static let percentOf = YapPsychicPattern(
        "\(numberStart)(\\d+(?:\\.\\d+)?)\\s*(?:%|percent)\\s+of\\s+(\(currency))?(\(number))(?:\\s*=)?$"
    )
    private static let dateLike = YapPsychicPattern(#"\d+[/\-]\d+[/\-]\d+|\b(?:19|20)\d\d\s*[/\-]\s*\d{1,2}\s*[/\-]\s*\d{1,2}\b"#)
    private static let trailingEquals = YapPsychicPattern(#"\s*=$"#)
    private static let trailingTip = YapPsychicPattern(#"(?<=%|percent)\s+tip$"#)

    private static func mathSuggestion(_ text: String) -> Found? {
        if let match = percentOf.first(in: text), let percent = match[1].flatMap(decimal), let base = match[3].flatMap(decimal) {
            let value = base * percent / 100
            let grouped = match[3]?.contains(",") == true
            let result = match[2].map { money(value, symbol: $0, grouped: grouped) }
                ?? format(value, places: 2, padded: true, grouped: grouped)
            return Found(range: match.range, text: result, kind: .math)
        }

        var end = text.endIndex
        let asked = trailingEquals.first(in: text)
        if let asked { end = asked.range.lowerBound }
        let body = String(text[..<end])
        if let tip = trailingTip.first(in: body) { end = tip.range.lowerBound }

        // Every token from the end backward with nothing but spaces in between.
        var run: [Token] = []
        var edge = end
        for token in tokens(in: String(text[..<end])).reversed() {
            guard text[token.range.upperBound..<edge].allSatisfy(\.isWhitespace) else { break }
            run.append(token)
            edge = token.range.lowerBound
        }
        run.reverse()
        guard run.count >= 3 else { return nil }

        // The longest stretch that is a whole calculation.
        for start in run.indices where isClean(start: start, of: run, in: text) {
            let candidate = Array(run[start...])
            guard candidate.count >= 3 else { return nil }
            var parser = Parser(tokens: candidate)
            guard let value = parser.result() else { continue }
            let hasCurrency = candidate.contains { $0.currency != nil }
            let range = candidate[0].range.lowerBound..<text.endIndex
            if asked == nil {
                // "pages 10 - 12" counts up: a range, not a sum.
                let onlySubtracts = !candidate.contains { token in
                    if case .op(let sign) = token.kind { return sign != .subtract || token.isWord }
                    return token.kind == .percent
                }
                guard value.amount >= 0 || !onlySubtracts, hasCurrency || candidate.contains(where: \.isUnmistakable),
                      !dateLike.matches(String(text[range])) else { return nil }
            }
            guard let result = describe(value, tokens: candidate) else { return nil }
            return Found(range: range, text: result, label: "= \(result)", kind: .math)
        }
        return nil
    }

    private static func tokens(in text: String) -> [Token] {
        tokenPattern.all(in: text).compactMap { match in
            func op(_ value: Operator, alwaysClear: Bool) -> Token {
                let before = match.range.lowerBound > text.startIndex
                    && text[text.index(before: match.range.lowerBound)].isWhitespace
                let after = match.range.upperBound < text.endIndex && text[match.range.upperBound].isWhitespace
                return Token(
                    kind: .op(value),
                    range: match.range,
                    isUnmistakable: alwaysClear || (before && after),
                    isWord: text[match.range].first?.isLetter == true
                )
            }
            if let digits = match[2] {
                guard let value = decimal(digits) else { return nil }
                // The pattern may have taken a space in front of the number with it.
                let lower = (match.groups[1] ?? match.groups[2]!).lowerBound
                return Token(
                    kind: .number(value),
                    range: lower..<match.range.upperBound,
                    currency: match[1],
                    isGrouped: digits.contains(",")
                )
            }
            if match[3] != nil { return Token(kind: .percent, range: match.range) }
            if match[4] != nil { return Token(kind: .open, range: match.range) }
            if match[5] != nil { return Token(kind: .close, range: match.range) }
            if match[6] != nil { return op(.add, alwaysClear: true) }
            if match[7] != nil { return op(.subtract, alwaysClear: false) }
            if let sign = match[8] { return op(.multiply, alwaysClear: sign.lowercased() != "x") }
            if let sign = match[9] { return op(.divide, alwaysClear: sign != "/") }
            return nil
        }
    }

    /// Whether a calculation may begin at `start`: not halfway through a number, a word or a
    /// longer calculation that did not parse.
    private static func isClean(start: Int, of run: [Token], in text: String) -> Bool {
        let lower = run[start].range.lowerBound
        if start > 0 {
            switch run[start - 1].kind {
            case .open:
                return true
            case .op(.subtract), .op(.multiply), .op(.add):
                // A bullet at the start of the line.
                let previous = run[start - 1].range
                return text[..<previous.lowerBound].allSatisfy(\.isWhitespace) && previous.upperBound < lower
            default:
                return false
            }
        }
        guard lower > text.startIndex else { return true }
        let previous = text[text.index(before: lower)]
        guard previous.isWhitespace || previous == "=" || previous == "(" else { return false }
        return text[..<lower].last { !$0.isWhitespace }?.isNumber != true
    }

    private static func describe(_ value: Parser.Value, tokens: [Token]) -> String? {
        guard !value.amount.isNaN, value.amount.magnitude < Decimal(sign: .plus, exponent: 15, significand: 1) else { return nil }
        let grouped = tokens.contains(where: \.isGrouped)
        if value.isPercent { return format(value.amount, places: 2, grouped: grouped) + "%" }
        if let symbol = tokens.lazy.compactMap(\.currency).first {
            return money(value.amount, symbol: symbol, grouped: grouped)
        }
        // A percentage is nearly always of a price: two decimals, like one.
        let isPrice = tokens.contains { $0.kind == .percent }
        let places = isPrice ? 2 : 4
        guard value.amount == 0 || rounded(value.amount, places) != 0 else { return nil }
        return format(value.amount, places: places, padded: isPrice, grouped: grouped)
    }

    /// The usual precedence. "240 + 18%" adds 18% of the 240, like a pocket calculator.
    private struct Parser {
        struct Value {
            var amount: Decimal
            var isPercent = false
            var plain: Decimal { isPercent ? amount / 100 : amount }
        }

        let tokens: [Token]
        private var index = 0
        private var hasOperator = false

        init(tokens: [Token]) {
            self.tokens = tokens
        }

        mutating func result() -> Value? {
            guard let value = sum(), index == tokens.count, hasOperator else { return nil }
            return value
        }

        private mutating func take(_ wanted: Operator...) -> Operator? {
            guard index < tokens.count, case .op(let found) = tokens[index].kind, wanted.contains(found) else { return nil }
            index += 1
            hasOperator = true
            return found
        }

        private mutating func sum() -> Value? {
            guard var left = product() else { return nil }
            while let sign = take(.add, .subtract) {
                // "100% + 5" could mean anything.
                guard var right = product(), right.isPercent || !left.isPercent else { return nil }
                if right.isPercent, !left.isPercent {
                    right = Value(amount: left.amount * right.amount / 100)
                }
                let isPercent = left.isPercent && right.isPercent
                let first = isPercent ? left.amount : left.plain
                let second = isPercent ? right.amount : right.plain
                left = Value(amount: sign == .add ? first + second : first - second, isPercent: isPercent)
            }
            return left
        }

        private mutating func product() -> Value? {
            guard var left = factor() else { return nil }
            while let sign = take(.multiply, .divide) {
                guard let right = factor() else { return nil }
                if sign == .divide {
                    guard right.plain != 0 else { return nil }
                    left = Value(amount: left.plain / right.plain)
                } else {
                    left = Value(amount: left.plain * right.plain)
                }
            }
            return left
        }

        private mutating func factor() -> Value? {
            guard index < tokens.count else { return nil }
            var value: Value
            switch tokens[index].kind {
            case .number(let amount):
                index += 1
                value = Value(amount: amount)
            case .open:
                index += 1
                guard let inner = sum(), index < tokens.count, tokens[index].kind == .close else { return nil }
                index += 1
                value = inner
            case .op(.subtract):
                // A minus sign has to touch its number.
                guard index + 1 < tokens.count, case .number(let amount) = tokens[index + 1].kind,
                      tokens[index].range.upperBound == tokens[index + 1].range.lowerBound else { return nil }
                index += 2
                value = Value(amount: -amount)
            default:
                return nil
            }
            if index < tokens.count, tokens[index].kind == .percent {
                guard !value.isPercent else { return nil }
                index += 1
                value.isPercent = true
            }
            return value
        }
    }

    // MARK: - Units

    private enum Dimension { case temperature, length, mass, volume, speed }

    private struct Unit {
        var dimension: Dimension
        var symbol: String
        /// How many of the dimension's base unit one of these is. For temperature, unused.
        var factor: Double
        var isMetric: Bool
        var names: [String]
    }

    private static let units: [Unit] = [
        Unit(dimension: .temperature, symbol: "°C", factor: 1, isMetric: true, names: temperatureNames("c", "celsius", "centigrade")),
        Unit(dimension: .temperature, symbol: "°F", factor: 1, isMetric: false, names: temperatureNames("f", "fahrenheit")),
        Unit(dimension: .temperature, symbol: "K", factor: 1, isMetric: true, names: ["k", "kelvin"]),

        Unit(dimension: .length, symbol: "mm", factor: 0.001, isMetric: true, names: ["mm", "millimeter", "millimeters", "millimetre", "millimetres"]),
        Unit(dimension: .length, symbol: "cm", factor: 0.01, isMetric: true, names: ["cm", "cms", "centimeter", "centimeters", "centimetre", "centimetres"]),
        Unit(dimension: .length, symbol: "m", factor: 1, isMetric: true, names: ["m", "meter", "meters", "metre", "metres"]),
        Unit(dimension: .length, symbol: "km", factor: 1_000, isMetric: true, names: ["km", "kms", "kilometer", "kilometers", "kilometre", "kilometres"]),
        Unit(dimension: .length, symbol: "in", factor: 0.0254, isMetric: false, names: ["in", "inch", "inches", "\"", "”", "″"]),
        Unit(dimension: .length, symbol: "ft", factor: 0.3048, isMetric: false, names: ["ft", "foot", "feet", "'", "’", "′"]),
        Unit(dimension: .length, symbol: "yd", factor: 0.9144, isMetric: false, names: ["yd", "yds", "yard", "yards"]),
        Unit(dimension: .length, symbol: "mi", factor: 1_609.344, isMetric: false, names: ["mi", "mile", "miles"]),

        Unit(dimension: .mass, symbol: "g", factor: 0.001, isMetric: true, names: ["g", "gram", "grams"]),
        Unit(dimension: .mass, symbol: "kg", factor: 1, isMetric: true, names: ["kg", "kgs", "kilo", "kilos", "kilogram", "kilograms"]),
        Unit(dimension: .mass, symbol: "oz", factor: 0.028349523125, isMetric: false, names: ["oz", "ounce", "ounces"]),
        Unit(dimension: .mass, symbol: "lb", factor: 0.45359237, isMetric: false, names: ["lb", "lbs", "pound", "pounds"]),
        Unit(dimension: .mass, symbol: "st", factor: 6.35029318, isMetric: false, names: ["stone", "stones"]),

        Unit(dimension: .volume, symbol: "ml", factor: 0.001, isMetric: true, names: ["ml", "milliliter", "milliliters", "millilitre", "millilitres"]),
        Unit(dimension: .volume, symbol: "L", factor: 1, isMetric: true, names: ["l", "liter", "liters", "litre", "litres"]),
        Unit(dimension: .volume, symbol: "tsp", factor: 0.00492892159375, isMetric: false, names: ["tsp", "teaspoon", "teaspoons"]),
        Unit(dimension: .volume, symbol: "tbsp", factor: 0.01478676478125, isMetric: false, names: ["tbsp", "tablespoon", "tablespoons"]),
        Unit(dimension: .volume, symbol: "fl oz", factor: 0.0295735295625, isMetric: false, names: ["fl oz", "fluid ounce", "fluid ounces"]),
        Unit(dimension: .volume, symbol: "cups", factor: 0.2365882365, isMetric: false, names: ["cup", "cups"]),
        Unit(dimension: .volume, symbol: "pt", factor: 0.473176473, isMetric: false, names: ["pint", "pints"]),
        Unit(dimension: .volume, symbol: "qt", factor: 0.946352946, isMetric: false, names: ["quart", "quarts"]),
        Unit(dimension: .volume, symbol: "gal", factor: 3.785411784, isMetric: false, names: ["gal", "gallon", "gallons"]),

        Unit(dimension: .speed, symbol: "km/h", factor: 1 / 3.6, isMetric: true, names: ["km/h", "kmh", "kph", "kilometers per hour", "kilometres per hour"]),
        Unit(dimension: .speed, symbol: "mph", factor: 0.44704, isMetric: false, names: ["mph", "miles per hour"]),
        Unit(dimension: .speed, symbol: "m/s", factor: 1, isMetric: true, names: ["m/s", "meters per second", "metres per second"]),
        Unit(dimension: .speed, symbol: "knots", factor: 1_852.0 / 3_600, isMetric: false, names: ["knot", "knots"]),
    ]

    private static func temperatureNames(_ letter: String, _ words: String...) -> [String] {
        ([letter] + words).flatMap { name in
            [name, "°\(name)", "° \(name)", "º\(name)", "º \(name)", "deg \(name)", "degree \(name)", "degrees \(name)"]
        }
    }

    private static let unitsByName: [String: Unit] = Dictionary(
        units.flatMap { unit in unit.names.map { ($0, unit) } },
        uniquingKeysWith: { first, _ in first }
    )
    private static let unitNames = YapPsychicPattern.alternation(unitsByName.keys)
    private static let unitPattern = YapPsychicPattern(
        "\(numberStart)([-−]?\(number))\\s*(\(unitNames))\\s+(?:in|to|into|as)\\s+(\(unitNames))$"
    )
    /// A height: "5'11 in cm", "5 ft 11 in to cm".
    private static let feetAndInches = YapPsychicPattern(
        "\(numberStart)(\\d{1,2})\\s*(?:'|’|′|ft|feet|foot)\\s*(\\d{1,2}(?:\\.\\d+)?)\\s*"
            + "(?:\"|”|″|''|’’|inches|inch|in)?\\s+(?:in|to|into|as)\\s+(\(unitNames))$"
    )

    private static func unitSuggestion(_ text: String) -> Found? {
        if let match = feetAndInches.first(in: text) {
            guard let feet = match[1].flatMap(Double.init), let inches = match[2].flatMap(Double.init), inches < 12,
                  let target = match[3].flatMap({ unitsByName[$0.lowercased()] }), target.dimension == .length,
                  !endsRange(text, at: match.range.lowerBound) else { return nil }
            let meters = (feet * 12 + inches) * 0.0254
            return Found(range: match.range, text: "\(measure(meters / target.factor)) \(target.symbol)", kind: .unit)
        }
        guard let match = unitPattern.first(in: text),
              let amount = match[1].flatMap({ Double($0.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "−", with: "-")) }),
              let source = match[2].flatMap({ unitsByName[$0.lowercased()] }),
              let target = match[3].flatMap({ unitsByName[$0.lowercased()] }),
              source.dimension == target.dimension, source.symbol != target.symbol,
              !endsRange(text, at: match.range.lowerBound) else { return nil }
        if source.dimension == .temperature {
            guard let value = convertTemperature(amount, from: source.symbol, to: target.symbol) else { return nil }
            let shown = trimmed(value, places: 1)
            return Found(range: match.range, text: target.symbol == "K" ? "\(shown) K" : shown + target.symbol, kind: .unit)
        }
        guard amount >= 0 else { return nil }
        let value = amount * source.factor / target.factor
        // Between metric units nothing is approximate, so nothing is rounded away.
        let shown = source.isMetric && target.isMetric ? trimmed(value, places: 6) : measure(value)
        guard amount == 0 || Double(shown) != 0 else { return nil }
        return Found(range: match.range, text: "\(shown) \(target.symbol)", kind: .unit)
    }

    private static func convertTemperature(_ value: Double, from source: String, to target: String) -> Double? {
        let celsius: Double
        switch source {
        case "°F": celsius = (value - 32) * 5 / 9
        case "K": celsius = value - 273.15
        default: celsius = value
        }
        guard celsius >= -273.15 else { return nil }
        switch target {
        case "°F": return celsius * 9 / 5 + 32
        case "K": return celsius + 273.15
        default: return celsius
        }
    }

    /// Three significant digits, and never fewer than all the whole ones: "6.21", "81.6", "180".
    private static func measure(_ value: Double) -> String {
        guard value > 0 else { return "0" }
        let magnitude = Int(floor(log10(value)))
        return trimmed(value, places: min(6, max(0, 2 - magnitude)))
    }

    private static func trimmed(_ value: Double, places: Int) -> String {
        var text = String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.last == "0" { text.removeLast() }
            if text.last == "." { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }

    // MARK: - Time zones

    /// What people type, and the zone they mean. "EST" is taken as Eastern time, summer or
    /// winter, which is how nearly everyone uses it: a "9:30am EST" call in July is at 9:30
    /// on New York's clocks. Only UTC and GMT are fixed.
    private static let zones: [String: String] = {
        let groups: [(String, String)] = [
            ("UTC", "utc|gmt|zulu"),
            ("America/New_York", "et|est|edt|eastern|new york|nyc|boston|miami|atlanta|washington dc"),
            ("America/Chicago", "ct|cst|cdt|central|chicago|dallas|houston|austin"),
            ("America/Denver", "mt|mst|mdt|mountain|denver"),
            ("America/Phoenix", "phoenix|arizona"),
            ("America/Los_Angeles", "pt|pst|pdt|pacific|los angeles|la|san francisco|sf|seattle|california"),
            ("America/Anchorage", "akst|akdt|alaska"),
            ("Pacific/Honolulu", "hst|hawaii|honolulu"),
            ("America/Toronto", "toronto"),
            ("America/Vancouver", "vancouver"),
            ("America/Mexico_City", "mexico city"),
            ("America/Sao_Paulo", "brt|sao paulo|são paulo"),
            ("America/Argentina/Buenos_Aires", "buenos aires"),
            ("Europe/London", "bst|london|uk"),
            ("Europe/Dublin", "dublin"),
            ("Europe/Lisbon", "lisbon"),
            ("Europe/Paris", "cet|cest|paris"),
            ("Europe/Berlin", "berlin|munich|germany"),
            ("Europe/Amsterdam", "amsterdam"),
            ("Europe/Madrid", "madrid|barcelona"),
            ("Europe/Rome", "rome|milan"),
            ("Europe/Zurich", "zurich"),
            ("Europe/Stockholm", "stockholm"),
            ("Europe/Athens", "eet|eest|athens"),
            ("Europe/Istanbul", "istanbul"),
            ("Europe/Moscow", "msk|moscow"),
            ("Africa/Cairo", "cairo"),
            ("Africa/Lagos", "lagos"),
            ("Africa/Nairobi", "nairobi"),
            ("Africa/Johannesburg", "sast|johannesburg|cape town"),
            ("Asia/Jerusalem", "tel aviv|israel"),
            ("Asia/Dubai", "dubai"),
            ("Asia/Karachi", "karachi"),
            ("Asia/Kolkata", "ist|india|mumbai|delhi|new delhi|bangalore|bengaluru|chennai|hyderabad|kolkata|pune"),
            ("Asia/Dhaka", "dhaka"),
            ("Asia/Bangkok", "bangkok"),
            ("Asia/Jakarta", "jakarta"),
            ("Asia/Singapore", "sgt|singapore"),
            ("Asia/Hong_Kong", "hkt|hong kong"),
            ("Asia/Shanghai", "shanghai|beijing|china|shenzhen"),
            ("Asia/Taipei", "taipei"),
            ("Asia/Manila", "manila"),
            ("Asia/Seoul", "kst|seoul|korea"),
            ("Asia/Tokyo", "jst|tokyo|japan|osaka"),
            ("Australia/Perth", "awst|perth"),
            ("Australia/Brisbane", "brisbane"),
            ("Australia/Sydney", "aest|aedt|sydney|melbourne"),
            ("Pacific/Auckland", "nzst|nzdt|auckland|new zealand"),
        ]
        var zones: [String: String] = [:]
        for (identifier, names) in groups {
            for name in names.split(separator: "|") { zones[String(name)] = identifier }
        }
        return zones
    }()

    private static let zoneNames = YapPsychicPattern.alternation(zones.keys)
    private static let timePattern = YapPsychicPattern(
        "\(numberStart)(?:(\\d{1,2})(?::(\\d{2}))?\\s*([ap])\\.?m\\.?|(\\d{1,2}):(\\d{2})|\\b(noon|midnight))"
            + "\\s+(\(zoneNames))(?:\\s+time)?(?:\\s+(?:in|to)\\s+(\(zoneNames))(?:\\s+time)?)?$"
    )

    private func timeSuggestion(_ text: String, now: Date) -> Found? {
        guard let match = Self.timePattern.first(in: text),
              !Self.endsRange(text, at: match.range.lowerBound),
              let source = Self.zone(match[7]) else { return nil }
        var target = timeZone
        if let name = match[8] {
            guard let zone = Self.zone(name) else { return nil }
            target = zone
        }

        var hour: Int
        let minute = (match[2] ?? match[5]).flatMap(Int.init) ?? 0
        if let word = match[6] {
            hour = word.lowercased() == "noon" ? 12 : 0
        } else if let half = match[3], let clock = match[1].flatMap(Int.init), (1...12).contains(clock) {
            hour = clock % 12 + (half.lowercased() == "p" ? 12 : 0)
        } else if let clock = match[4].flatMap(Int.init), clock < 24 {
            hour = clock
        } else {
            return nil
        }
        guard minute < 60 else { return nil }

        // On the source's own date today, so that its daylight saving rules decide, not ours.
        var there = Calendar(identifier: .gregorian)
        there.timeZone = source
        var parts = there.dateComponents([.year, .month, .day], from: now)
        parts.hour = hour
        parts.minute = minute
        guard let moment = there.date(from: parts),
              source.secondsFromGMT(for: moment) != target.secondsFromGMT(for: moment) else { return nil }

        var here = Calendar(identifier: .gregorian)
        here.timeZone = target
        let local = here.dateComponents([.year, .month, .day, .hour, .minute], from: moment)
        guard let localHour = local.hour, let localMinute = local.minute else { return nil }
        let clock = uses24HourClock
            ? String(format: "%02d:%02d", localHour, localMinute)
            : String(format: "%d:%02d %@", (localHour + 11) % 12 + 1, localMinute, localHour < 12 ? "AM" : "PM")
        // "Friday 9am Tokyo time" is Thursday in California. Say so, or the chip would move
        // the call by a day.
        var note = ""
        let days = [parts, local].compactMap { Self.dayNumber($0) }
        if days.count == 2, days[0] != days[1] {
            note = days[1] < days[0] ? " (day before)" : " (day after)"
        }
        return Found(range: match.range, text: "\(clock) \(Self.label(of: target, at: moment))\(note)", kind: .timezone)
    }

    private static func zone(_ name: String?) -> TimeZone? {
        name.flatMap { zones[$0.lowercased()] }.flatMap(TimeZone.init(identifier:))
    }

    private static func dayNumber(_ parts: DateComponents) -> Int? {
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        return (year * 100 + month) * 100 + day
    }

    /// Standard and daylight names where Foundation's English ones are only "GMT+9".
    private static let zoneLabels: [String: (standard: String, daylight: String)] = [
        "UTC": ("UTC", "UTC"),
        "GMT": ("GMT", "GMT"),
        "Europe/London": ("GMT", "BST"),
        "Europe/Lisbon": ("WET", "WEST"),
        "Europe/Paris": ("CET", "CEST"),
        "Europe/Berlin": ("CET", "CEST"),
        "Europe/Amsterdam": ("CET", "CEST"),
        "Europe/Madrid": ("CET", "CEST"),
        "Europe/Rome": ("CET", "CEST"),
        "Europe/Zurich": ("CET", "CEST"),
        "Europe/Stockholm": ("CET", "CEST"),
        "Europe/Athens": ("EET", "EEST"),
        "Europe/Moscow": ("MSK", "MSK"),
        "Africa/Johannesburg": ("SAST", "SAST"),
        "Asia/Kolkata": ("IST", "IST"),
        "Asia/Calcutta": ("IST", "IST"),
        "Asia/Singapore": ("SGT", "SGT"),
        "Asia/Hong_Kong": ("HKT", "HKT"),
        "Asia/Seoul": ("KST", "KST"),
        "Asia/Tokyo": ("JST", "JST"),
        "Australia/Perth": ("AWST", "AWST"),
        "Australia/Brisbane": ("AEST", "AEST"),
        "Australia/Sydney": ("AEST", "AEDT"),
        "Pacific/Auckland": ("NZST", "NZDT"),
    ]

    static func label(of zone: TimeZone, at date: Date) -> String {
        if let names = zoneLabels[zone.identifier] {
            return zone.isDaylightSavingTime(for: date) ? names.daylight : names.standard
        }
        // "PT", "ET": the same in summer and winter, for every city that keeps that time.
        if let generic = zone.localizedName(for: .shortGeneric, locale: Locale(identifier: "en_US")),
           (2...4).contains(generic.count), generic.allSatisfy({ $0.isASCII && $0.isUppercase }) {
            return generic
        }
        return zone.abbreviation(for: date) ?? zone.identifier
    }
}
