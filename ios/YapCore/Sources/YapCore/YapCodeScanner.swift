import Foundation

/// Finds the code in a text, so that nothing in it is taken for words: `let tomorrow = 42`
/// is not about a day.
///
/// It looks for what code has and sentences do not: backticks, braces, the parentheses of a
/// call, an assignment, a keyword at the beginning of a line. A word that only looks like a
/// keyword is not enough ("I have class tomorrow", "let today be the day"), and neither is a
/// remark in parentheses ("(tomorrow)"). When it can be either, it is code: a word left as
/// it was said is still what was said, and changed code is broken.
///
/// Everything that has to look further than the nearest words is read once, when it is made.
/// Asking about a word then reads the spaces and the keywords next to it and no more, so a
/// text with thousands of days in one line takes thousands of times one, not millions.
struct YapCodeScanner {
    private let text: YapTextUnits
    /// Everything in these is code, spaces and all.
    private let code: YapTextRanges
    private let colons: [Int]
    private let lineBreaks: [Int]

    init(_ text: String) {
        self.init(text, units: YapTextUnits(text))
    }

    init(_ text: String, units: YapTextUnits) {
        self.text = units
        // Most texts have none of what these look for, and finding that out is quick.
        var ranges = Self.lines(in: text, units: units)
        if units.contains(anyOf: "`~") {
            let fences = Self.fences(in: text as NSString)
            ranges += fences + Self.spans(in: text, outside: YapTextRanges(fences))
        }
        if units.contains(anyOf: "})]") {
            ranges += Self.enclosed(in: units)
        }
        code = YapTextRanges(ranges)
        var colons: [Int] = []
        var lineBreaks: [Int] = []
        if units.contains(anyOf: "?"), units.contains(anyOf: ":") {
            for index in 0..<units.count {
                if units[index] == ":", units.isBlank(index - 1), units.isBlank(index + 1) {
                    colons.append(index)
                } else if units.isLineBreak(index) {
                    lineBreaks.append(index)
                }
            }
        }
        self.colons = colons
        self.lineBreaks = lineBreaks
    }

    /// Whether the word at `range` is code.
    func isCode(at range: NSRange) -> Bool {
        let end = NSMaxRange(range)
        return code.intersects(range)
            || isAfterOperator(range.location) || isBeforeOperator(end)
            || isNamed(at: range.location, end: end)
    }

    // MARK: Next to a word

    /// The two-character operators. The ones that end in "=" are read by that.
    private static func isOperator(_ first: Unicode.Scalar, _ second: Unicode.Scalar) -> Bool {
        switch (first, second) {
        case ("=", ">"), ("-", ">"), ("&", "&"), ("|", "|"), ("?", "?"): return true
        default: return false
        }
    }

    private static func isQuote(_ character: Unicode.Scalar) -> Bool {
        character == "\"" || character == "'"
    }

    private func isAfterOperator(_ location: Int) -> Bool {
        let end = text.skippingBlanks(before: Self.isQuote(text[location - 1]) ? location - 1 : location)
        return text[end - 1] == "=" || Self.isOperator(text[end - 2], text[end - 1])
    }

    private func isBeforeOperator(_ end: Int) -> Bool {
        var index = text.skippingBlanks(from: Self.isQuote(text[end]) ? end + 1 : end)
        let first = text[index]
        if Self.isOperator(first, text[index + 1]) || first == "+" && text[index + 1] == "+" { return true }
        if "-+*/%|&^!<>:".unicodeScalars.contains(first) { index += 1 }
        guard text[index] == "=" else { return false }
        // Not the eyes of a face: "see you tomorrow =)".
        let isFace = ")(][DPp3/|".unicodeScalars.contains(text[index + 1])
            && (index + 2 >= text.count || text.isSpace(index + 2))
        return !isFace
    }

    /// Words that are only ever followed by a name.
    private static let declarations: Set = ["var", "const", "func", "struct", "enum"]
    /// Words that sentences have too. They count in small letters at the beginning of a
    /// statement, with nothing after the name but what a statement goes on with.
    private static let statements: Set = [
        "let", "def", "class", "type", "interface", "protocol", "extension", "return", "import", "export", "default",
        "package", "module", "throw", "yield", "await", "delete", "new", "case", "typeof", "void", "using", "namespace"
    ]
    private static let modifiers: Set = [
        "export", "default", "public", "private", "internal", "static", "final", "abstract", "async", "declare"
    ]

    /// Whether it is the name that a declaration or a statement is about.
    private func isNamed(at location: Int, end: Int) -> Bool {
        let gap = text.skippingBlanks(before: location)
        guard gap < location, let keyword = text.smallWord(before: gap) else { return false }
        if Self.declarations.contains(keyword.word) { return !text.isNamePart(before: keyword.start) }
        guard Self.statements.contains(keyword.word) else { return false }
        if keyword.word == "let", !text.isNamePart(before: keyword.start) {
            // With a type or an end. Without, it may be "let today be the day".
            let next = text[text.skippingBlanks(from: end)]
            if next == ":" || next == ";" { return true }
        }
        return beginsStatement(with: keyword) && continuesStatement(from: end)
    }

    private func beginsStatement(with keyword: (word: String, start: Int)) -> Bool {
        var word = keyword
        while true {
            let end = text.skippingBlanks(before: word.start)
            if text.isLineStart(end) { return true }
            switch text[end - 1] {
            case "{", "}": return true
            case ";": return text[end - 2] == ")"
            default: break
            }
            guard end < word.start, let earlier = text.smallWord(before: end),
                  Self.modifiers.contains(earlier.word) else { return false }
            word = earlier
        }
    }

    private func continuesStatement(from end: Int) -> Bool {
        let index = text.skippingBlanks(from: end)
        switch text[index] {
        case ";", "{":
            return true
        case "<":
            return text.isLetter(at: index + 1)
        case "-", "+", "*", "/", "%":
            return text.isDigit(at: text.skippingBlanks(from: index + 1))
        case "?":
            // … ? tomorrow : today, on the one line.
            guard text.isBlank(index + 1) else { return false }
            let colon = colons.partitionPoint(where: { $0 >= index + 3 })
            guard colon < colons.count else { return false }
            let lineBreak = lineBreaks.partitionPoint(where: { $0 > index })
            return lineBreak == lineBreaks.count || colons[colon] < lineBreaks[lineBreak]
        case "f":
            guard text[index + 1] == "r", text[index + 2] == "o", text[index + 3] == "m", text.isBlank(index + 4) else {
                return false
            }
            return Self.isQuote(text[text.skippingBlanks(from: index + 4)])
        default:
            return false
        }
    }

    // MARK: Backticks

    /// Blocks between lines of three or more backticks or tildes. One that is never closed
    /// goes on to the end, as it does in Markdown.
    private static func fences(in text: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var open: (start: Int, marker: String)?
        var location = 0
        while location < text.length {
            let line = text.lineRange(for: NSRange(location: location, length: 0))
            let content = text.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
            location = NSMaxRange(line)
            guard let character = content.first, character == "`" || character == "~" else { continue }
            let marker = String(content.prefix { $0 == character })
            let rest = content.dropFirst(marker.count)
            if let fence = open {
                guard rest.isEmpty, marker.hasPrefix(fence.marker) else { continue }
                result.append(NSRange(location: fence.start, length: location - fence.start))
                open = nil
            } else if marker.count >= 3, !rest.contains(character) {
                open = (line.location, marker)
            }
        }
        if let open {
            result.append(NSRange(location: open.start, length: text.length - open.start))
        }
        return result
    }

    /// `code`, ``code`` and so on: from a run of backticks to the next one as long.
    private static func spans(in text: String, outside fences: YapTextRanges) -> [NSRange] {
        let whole = NSRange(location: 0, length: (text as NSString).length)
        let runs = backticks.matches(in: text, range: whole).map(\.range).filter { !fences.intersects($0) }
        // The next run of the same length after each. Looked up from the end, so that a text
        // full of backticks takes no longer than any other.
        var next = [Int?](repeating: nil, count: runs.count)
        var latest: [Int: Int] = [:]
        for index in runs.indices.reversed() {
            next[index] = latest[runs[index].length]
            latest[runs[index].length] = index
        }
        var result: [NSRange] = []
        var index = 0
        while index < runs.count {
            if let end = next[index] {
                result.append(NSUnionRange(runs[index], runs[end]))
                index = end + 1
            } else {
                index += 1
            }
        }
        return result
    }

    // MARK: Brackets

    private struct Opening {
        var character: Unicode.Scalar
        var location: Int
        /// Where the list right after it ends, when there is one.
        var listEnd: Int?
    }

    /// What is inside braces, the parentheses of a call or a condition, an index, or a list.
    ///
    /// One pass. A list has no brackets in it, so each is read up to the next bracket only.
    private static func enclosed(in text: YapTextUnits) -> [NSRange] {
        var open: [Opening] = []
        var result: [NSRange] = []
        var lineStart = 0
        var lineHasBracket = false
        /// The last whole line that is a list, as in one that has a line for every few items.
        var lastListLine = -1
        for index in 0..<text.count {
            let character = text[index]
            let opening: Unicode.Scalar
            switch character {
            case "{", "(", "[":
                let listEnd = character == "[" ? endOfList(in: text, from: index + 1) : nil
                open.append(Opening(character: character, location: index, listEnd: listEnd))
                lineHasBracket = true
                continue
            case "}": opening = "{"
            case ")": opening = "("
            case "]": opening = "["
            default:
                if text.isLineBreak(index) {
                    if !lineHasBracket, !open.isEmpty, endOfList(in: text, from: lineStart) == index {
                        lastListLine = lineStart
                    }
                    lineStart = index + 1
                    lineHasBracket = false
                }
                continue
            }
            let isFirstInLine = !lineHasBracket
            lineHasBracket = true
            // Only so far back: a text can be nothing but opening brackets.
            guard let match = open.suffix(64).lastIndex(where: { $0.character == opening }) else { continue }
            let start = open[match]
            open.removeSubrange(match...)
            var isCode = opening == "{" || isCallBefore(start.location, in: text)
            if !isCode, opening == "[" {
                isCode = start.listEnd.map { $0 == index || text.isLineBreak($0) } ?? false
                    || lastListLine > start.location
                    || isFirstInLine && lineStart > start.location && endOfList(in: text, from: lineStart) == index
            }
            if isCode {
                result.append(NSRange(location: start.location + 1, length: index - start.location - 1))
            }
        }
        return result
    }

    /// Nothing between a name and its bracket: `send(`, `days[`.
    private static func isCallBefore(_ location: Int, in text: YapTextUnits) -> Bool {
        switch text[location - 1] {
        case "$", ")", "]": return true
        default: return text.isNamePart(before: location)
        }
    }

    /// `today`, `"today", 3`: names, numbers and strings, and never two words in a row. How
    /// far that goes in the line, or `nil` when it does not begin with one.
    private static func endOfList(in text: YapTextUnits, from start: Int) -> Int? {
        var index = text.skippingSpaces(from: start)
        var hasItem = false
        while true {
            let item = isQuote(text[index]) ? index + 1 : index
            var end = item
            while let next = text.listCharacter(at: end) { end = next }
            guard end > item else { return hasItem ? index : nil }
            hasItem = true
            index = text.skippingSpaces(from: isQuote(text[end]) ? end + 1 : end)
            guard text[index] == "," else { return index }
            index = text.skippingSpaces(from: index + 1)
        }
    }

    // MARK: Lines

    private static func lines(in text: String, units: YapTextUnits) -> [NSRange] {
        let whole = NSRange(location: 0, length: units.count)
        return codeLines.flatMap { line -> [NSRange] in
            guard line.marks.isEmpty || units.contains(anyOf: line.marks) else { return [] }
            return line.expression.matches(in: text, range: whole).map(\.range)
        }
    }

    // MARK: Patterns

    private static let backticks = NSRegularExpression(code: "`+")

    /// Lines that are code from one end to the other. In each, whatever can be found in many
    /// places is looked for once, from one side: a line can be 5,000 of anything.
    ///
    /// None can match without one of its marks. Most sentences have none of them, and then
    /// the pattern is not tried.
    private static let codeLines: [(marks: String, expression: NSRegularExpression)] = [
        // A block begins or ends here.
        ("{", "^.*\\{[ \\t]*$"),
        ("}", "^[ \\t]*\\}.*$"),
        // Comparing, combining, adding to.
        ("=&|", "^.*[^\\s=][ \\t]+(?:===?|!==?|&&|\\|\\||:=|[-+*/]=)[ \\t]+[^\\s=].*$"),
        // let day = …, const { day } = …, day = …, this.day = …
        ("=", "^[ \\t]*(?:(?:export|default|public|private|internal|static|final|lazy|declare)[ \\t]+)*"
            + "(?:let|var|const|val|type|auto)[ \\t]+(?:[\\w$]++(?:[ \\t]*+:[^=\\v]++)?+[ \\t]*+|[\\[{(][^=\\v]*+)=.*$"),
        ("=", "^[ \\t]*[a-z_$][\\w$]*(?:\\.[\\w$]+|\\[[^\\]\\v]*\\])*[ \\t]*=[^=\\v].*$"),
        ("=", "^(?>.*?[\\w$\\])][ \\t]*+=).*;[ \\t]*$"),
        (";", "^[ \\t]*[a-z_$][\\w$.]*;[ \\t]*$"),
        // return …; and the like. "return tomorrow" may be a sentence, unless that is all.
        (";", "^[ \\t]*(?:return|throw|import|export|yield|await|delete|case|class|type|using|package|typedef)"
            + "[ \\t].*;[ \\t]*$"),
        ("", "^[ \\t]*(?:let|def|class|type|return|import|export(?:[ \\t]+default)?|throw|yield|await|delete)"
            + "[ \\t]+[\\w$]+[ \\t]*$"),
        ("(", "^[ \\t]*return[ \\t]*\\(.*\\)[ \\t]*$"),
        ("\"'", "^[ \\t]*import[ \\t].*\\bfrom[ \\t]+[\"'].*$"),
        ("", "^[ \\t]*from[ \\t]+\\S+[ \\t]+import[ \\t].*$"),
        // if (…) …; and if …:
        ("(", "^(?>(?:.*?[;{}])??[ \\t]*+(?:else[ \\t]++)?+(?:if|while|for|foreach|switch|catch|guard|until)[ \\t]*+\\()"
            + "(?:.*\\)[ \\t]*$|[^)\\v]*+\\).*[;{}].*$)"),
        (":", "^[ \\t]*(?:if|elif|while)[ \\t]+(?:not[ \\t]+)?[\\w$.()]+[ \\t]*:[ \\t]*$"),
        // (a, b) => …
        (")", "^.*\\)[ \\t]*(?:=>|->)[ \\t]*\\S.*$")
    ].map { ($0, NSRegularExpression(code: $1)) }
}

private extension NSRegularExpression {
    /// The patterns are constants, and the tests run every one of them. Capitals matter:
    /// "Return today" begins a sentence.
    convenience init(code pattern: String) {
        try! self.init(pattern: pattern, options: [.anchorsMatchLines])
    }
}
