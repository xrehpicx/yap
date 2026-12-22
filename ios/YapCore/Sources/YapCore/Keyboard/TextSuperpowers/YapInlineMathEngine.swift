import Foundation

/// Works out a sum typed into the text: `245*18=`, `(1400+320)/4=`, `15% of 240=`.
///
/// A small recursive-descent parser over `Double`. Its input is bounded in length and depth,
/// and anything that is not a finite, exactly shown number gives `nil`: a division by zero,
/// an overflow, a half-typed sum. Nothing the user types can make it trap.
public enum YapInlineMathEngine {
    public static let maximumLength = 120
    /// How deep brackets and signs may nest.
    public static let maximumDepth = 24
    /// An answer this large or larger cannot be shown to the last digit, so it is not shown.
    public static let maximumMagnitude = 1e15

    /// The value of an expression, with or without the `=` at its end.
    public static func evaluate(_ expression: String) -> Double? {
        guard expression.utf8.count <= maximumLength * 4, expression.count <= maximumLength else { return nil }
        var parser = Parser(expression)
        guard let value = parser.parse(), value.isFinite, abs(value) < maximumMagnitude else { return nil }
        return value
    }

    /// The answer to the sum that ends at the cursor, ready to go in after its `=`. `nil`
    /// unless the text ends in `=` after something to work out.
    public static func result(forTextBeforeCursor text: String) -> String? {
        var body = text[...]
        while body.last == " " { body.removeLast() }
        guard body.last == "=" else { return nil }
        body.removeLast()
        guard let expression = trailingExpression(in: body), let value = evaluate(expression) else { return nil }
        return format(value)
    }

    /// A number as it is typed: no exponent, no grouping, a point for the decimals, and no
    /// trace of binary rounding.
    public static func format(_ value: Double) -> String? {
        guard value.isFinite, abs(value) < maximumMagnitude else { return nil }
        if value == value.rounded() {
            return String(Int64(value))
        }
        // Twelve digits in all, of which those before the point come first.
        let whole = max(1, Int(log10(max(abs(value), 1))) + 1)
        let decimals = min(max(12 - whole, 0), 10)
        var text = String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.last == "0" { text.removeLast() }
            if text.last == "." { text.removeLast() }
        }
        // Too small to show: "0" would be wrong.
        if text == "0" || text == "-0" { return nil }
        return text
    }

    /// The longest run before the cursor that could be a sum. It has to stand by itself:
    /// the "5*3" in "x5*3" is part of something else.
    private static func trailingExpression(in text: Substring) -> String? {
        var start = text.endIndex
        var length = 0
        while start > text.startIndex, length <= maximumLength {
            let previous = text.index(before: start)
            let character = text[previous]
            if isExpressionCharacter(character) {
                start = previous
                length += 1
            } else if character == "f" || character == "F", text[start...].first == " ",
                      let word = ofBefore(previous, in: text) {
                length += text.distance(from: word, to: start)
                start = word
            } else {
                break
            }
        }
        guard length <= maximumLength else { return nil }
        if start > text.startIndex {
            let before = text[text.index(before: start)]
            // Words may lead up to it, a space apart, or a bracket, a colon or a comma.
            if (before.isLetter || before.isNumber || "_=.@#$".contains(before)), text[start...].first != " " { return nil }
        }
        var expression = text[start...]
        while expression.first == " " { expression.removeFirst() }
        // "- 2*3" at the start of a line is an item in a list. "-2*3" is minus six.
        if expression.hasPrefix("- ") || expression.hasPrefix("* ") || expression.hasPrefix("+ ") {
            expression = expression.dropFirst(2)
        }
        guard expression.dropFirst().contains(where: { "+-−*×/÷%".contains($0) }) else { return nil }
        return String(expression)
    }

    private static func isExpressionCharacter(_ character: Character) -> Bool {
        (character.isASCII && character.isNumber) || "+-−*×/÷%(). ,".contains(character)
    }

    /// Where the word "of" that ends at `last` starts, if there is a space before it.
    private static func ofBefore(_ last: Substring.Index, in text: Substring) -> Substring.Index? {
        guard last > text.startIndex else { return nil }
        let first = text.index(before: last)
        guard text[first] == "o" || text[first] == "O", first > text.startIndex,
              text[text.index(before: first)] == " "
        else { return nil }
        return first
    }

    // MARK: Parser

    /// ```
    /// sum     = product (("+" | "-") product)*
    /// product = factor (("*" | "/") factor)*
    /// factor  = ("-" | "+") factor | "(" sum ")" | number | number "%" "of" factor
    /// ```
    private struct Parser {
        private let characters: [Character]
        private var position = 0
        private var depth = 0

        init(_ text: String) {
            characters = Array(text)
        }

        mutating func parse() -> Double? {
            guard let value = sum() else { return nil }
            if peek() == "=" { position += 1 }
            return peek() == nil ? value : nil
        }

        private mutating func peek() -> Character? {
            while position < characters.count, characters[position].isWhitespace { position += 1 }
            return position < characters.count ? characters[position] : nil
        }

        private mutating func sum() -> Double? {
            guard var value = product() else { return nil }
            while let sign = peek(), sign == "+" || sign == "-" || sign == "−" {
                position += 1
                guard let next = product() else { return nil }
                value = sign == "+" ? value + next : value - next
                guard value.isFinite else { return nil }
            }
            return value
        }

        private mutating func product() -> Double? {
            guard var value = factor() else { return nil }
            while let sign = peek(), "*×/÷".contains(sign) {
                position += 1
                guard let next = factor() else { return nil }
                if sign == "*" || sign == "×" {
                    value *= next
                } else {
                    guard next != 0 else { return nil }
                    value /= next
                }
                guard value.isFinite else { return nil }
            }
            return value
        }

        private mutating func factor() -> Double? {
            depth += 1
            defer { depth -= 1 }
            guard depth <= YapInlineMathEngine.maximumDepth, let next = peek() else { return nil }
            switch next {
            case "-", "−":
                position += 1
                return factor().map { -$0 }
            case "+":
                position += 1
                return factor()
            case "(":
                position += 1
                guard let value = sum(), peek() == ")" else { return nil }
                position += 1
                return value
            default:
                guard let value = number() else { return nil }
                guard peek() == "%" else { return value }
                position += 1
                // "200 + 10%" means different things to different calculators: only
                // "10% of 200" is worked out.
                guard let o = peek(), o == "o" || o == "O", position + 1 < characters.count,
                      characters[position + 1] == "f" || characters[position + 1] == "F"
                else { return nil }
                position += 2
                guard let whole = factor() else { return nil }
                return value * whole / 100
            }
        }

        /// Digits with at most one point. A comma is a thousands separator, and only where
        /// one belongs: `1,400` is a number and `1,40` is not.
        private mutating func number() -> Double? {
            var digits = ""
            var group: Int?
            var hasPoint = false
            while position < characters.count {
                let character = characters[position]
                if character.isASCII, character.isNumber {
                    digits.append(character)
                    if let count = group { group = count + 1 }
                } else if character == ".", !hasPoint, group == nil || group == 3 {
                    hasPoint = true
                    group = nil
                    digits.append(character)
                } else if character == ",", !hasPoint, group == 3 || (group == nil && (1...3).contains(digits.count)) {
                    group = 0
                } else {
                    break
                }
                position += 1
            }
            guard group == nil || group == 3, digits.contains(where: \.isNumber) else { return nil }
            if digits.first == "." { digits = "0" + digits }
            if digits.last == "." { digits.append("0") }
            return Double(digits).flatMap { $0.isFinite ? $0 : nil }
        }
    }
}
