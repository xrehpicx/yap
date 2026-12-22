import Foundation

/// Finds the code in a text, so that nothing in it is taken for words: `let tomorrow = 42`
/// is not about a day.
///
/// It looks for what code has and sentences do not: backticks, braces, the parentheses of a
/// call, an assignment, a keyword at the beginning of a line. A word that only looks like a
/// keyword is not enough ("I have class tomorrow", "let today be the day"), and neither is a
/// remark in parentheses ("(tomorrow)"). When it can be either, it is code: a word left as
/// it was said is still what was said, and changed code is broken.
struct YapCodeScanner {
    private let text: NSString
    /// Everything between these is code, spaces and all.
    private let ranges: [NSRange]

    init(_ text: String) {
        self.text = text as NSString
        let fences = Self.fences(in: self.text)
        let spans = Self.spans(in: self.text, outside: fences)
        ranges = fences + spans + Self.enclosed(in: self.text) + Self.lines(in: text)
    }

    /// Whether the word at `range` is code.
    func isCode(at range: NSRange) -> Bool {
        if ranges.contains(where: { NSIntersectionRange($0, range).length > 0 }) { return true }
        let line = text.lineRange(for: range)
        let before = text.substring(with: NSRange(location: line.location, length: range.location - line.location))
        let after = text.substring(with: NSRange(location: NSMaxRange(range), length: NSMaxRange(line) - NSMaxRange(range)))
        return Self.operatorBefore.isMatch(before) || Self.operatorAfter.isMatch(after)
            || Self.declarationBefore.isMatch(before)
            || Self.letBefore.isMatch(before) && Self.letAfter.isMatch(after)
            || Self.statementBefore.isMatch(before) && Self.statementAfter.isMatch(after)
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
    private static func spans(in text: NSString, outside fences: [NSRange]) -> [NSRange] {
        let whole = NSRange(location: 0, length: text.length)
        let runs = backticks.matches(in: text as String, range: whole).map(\.range).filter { run in
            !fences.contains { NSLocationInRange(run.location, $0) }
        }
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

    /// What is inside braces, the parentheses of a call or a condition, an index, or a list.
    private static func enclosed(in text: NSString) -> [NSRange] {
        let whole = NSRange(location: 0, length: text.length)
        var open: [(character: String, location: Int)] = []
        var result: [NSRange] = []
        for match in brackets.matches(in: text as String, range: whole) {
            let character = text.substring(with: match.range)
            guard let opening = ["}": "{", ")": "(", "]": "["][character] else {
                open.append((character, match.range.location))
                continue
            }
            // Only so far back: a text can be nothing but opening brackets.
            guard let index = open.suffix(64).lastIndex(where: { $0.character == opening }) else { continue }
            let start = open[index].location
            open.removeSubrange(index...)
            let inside = NSRange(location: start + 1, length: match.range.location - start - 1)
            let line = text.lineRange(for: NSRange(location: start, length: 0)).location
            let before = text.substring(with: NSRange(location: line, length: start - line))
            let isCode: Bool
            switch opening {
            case "{": isCode = true
            case "(": isCode = callBefore.isMatch(before)
            default: isCode = callBefore.isMatch(before) || list.isMatch(text.substring(with: inside))
            }
            if isCode {
                result.append(inside)
            }
        }
        return result
    }

    // MARK: Lines

    private static func lines(in text: String) -> [NSRange] {
        let whole = NSRange(location: 0, length: (text as NSString).length)
        return codeLines.flatMap { $0.matches(in: text, range: whole).map(\.range) }
    }

    // MARK: Patterns

    private static let backticks = NSRegularExpression(code: "`+")
    private static let brackets = NSRegularExpression(code: "[\\[\\](){}]")
    /// Nothing between a name and its parenthesis: `send(`, `days[`.
    private static let callBefore = NSRegularExpression(code: "[\\p{L}\\p{N}_$)\\]]$")
    /// `today`, `"today", 3`: names, numbers and strings, and never two words in a row.
    private static let list = NSRegularExpression(
        code: "^\\s*[\"']?[\\p{L}\\p{N}_$.-]+[\"']?(?:\\s*,\\s*[\"']?[\\p{L}\\p{N}_$.-]+[\"']?)*\\s*,?\\s*$"
    )

    /// Not the eyes of a face: "see you tomorrow =)".
    private static let operators = "(?:=>|[-+*/%|&^!=<>:]?==?=?(?![)(\\]\\[DPp3/|](?:\\s|$))|->|&&|\\|\\||\\?\\?)"
    private static let operatorBefore = NSRegularExpression(code: "\(operators)[ \\t]*[\"']?$")
    private static let operatorAfter = NSRegularExpression(code: "^[\"']?[ \\t]*(?:\(operators)|\\+\\+)")

    /// Words that are only ever followed by a name.
    private static let declarationBefore = NSRegularExpression(
        code: "(?:^|[^\\p{L}\\p{N}_])(?:var|const|func|struct|enum)[ \\t]+$"
    )
    private static let letBefore = NSRegularExpression(code: "(?:^|[^\\p{L}\\p{N}_])let[ \\t]+$")
    private static let letAfter = NSRegularExpression(code: "^[ \\t]*[:;]")
    /// Words that sentences have too. They count in small letters at the beginning of a
    /// statement, with nothing after the name but what a statement goes on with.
    private static let statementBefore = NSRegularExpression(
        code: "(?:^|[{}]|\\);)[ \\t]*(?:(?:export|default|public|private|internal|static|final|abstract|async|declare)[ \\t]+)*"
            + "(?:let|def|class|type|interface|protocol|extension|return|import|export|default|package|module|"
            + "throw|yield|await|delete|new|case|typeof|void|using|namespace)[ \\t]+$"
    )
    private static let statementAfter = NSRegularExpression(
        code: "^[ \\t]*(?:;|\\{|<[\\p{L}]|[-+*/%][ \\t]*\\d|\\?[ \\t]+[^\\n]*[ \\t]:[ \\t]|from[ \\t]+[\"'])"
    )

    /// Lines that are code from one end to the other.
    private static let codeLines: [NSRegularExpression] = [
        // A block begins or ends here.
        "^.*\\{[ \\t]*$",
        "^[ \\t]*\\}.*$",
        // Comparing, combining, adding to.
        "^.*[^\\s=][ \\t]+(?:===?|!==?|&&|\\|\\||:=|[-+*/]=)[ \\t]+[^\\s=].*$",
        // let day = …, const { day } = …, day = …, this.day = …
        "^[ \\t]*(?:(?:export|default|public|private|internal|static|final|lazy|declare)[ \\t]+)*"
            + "(?:let|var|const|val|type|auto)[ \\t]+(?:[\\w$]+(?:[ \\t]*:[^=\\n]+)?|[\\[{(][^=\\n]*)[ \\t]*=.*$",
        "^[ \\t]*[a-z_$][\\w$]*(?:\\.[\\w$]+|\\[[^\\]\\n]*\\])*[ \\t]*=[^=\\n].*$",
        "^.*[\\w$\\])][ \\t]*=[^\\n]*;[ \\t]*$",
        "^[ \\t]*[a-z_$][\\w$.]*;[ \\t]*$",
        // return …; and the like. "return tomorrow" may be a sentence, unless that is all.
        "^[ \\t]*(?:return|throw|import|export|yield|await|delete|case|class|type|using|package|typedef)[ \\t][^\\n]*;[ \\t]*$",
        "^[ \\t]*(?:let|def|class|type|return|import|export(?:[ \\t]+default)?|throw|yield|await|delete)[ \\t]+[\\w$]+[ \\t]*$",
        "^[ \\t]*return[ \\t]*\\(.*\\)[ \\t]*$",
        "^[ \\t]*import[ \\t].*\\bfrom[ \\t]+[\"'].*$",
        "^[ \\t]*from[ \\t]+\\S+[ \\t]+import[ \\t].*$",
        // if (…) …; and if …:
        "^(?:.*[;{}])?[ \\t]*(?:else[ \\t]+)?(?:if|while|for|foreach|switch|catch|guard|until)[ \\t]*\\(.*\\)(?:[ \\t]*|.*[;{}].*)$",
        "^[ \\t]*(?:if|elif|while)[ \\t]+(?:not[ \\t]+)?[\\w$.()]+[ \\t]*:[ \\t]*$",
        // (a, b) => …
        "^.*\\)[ \\t]*(?:=>|->)[ \\t]*\\S.*$"
    ].map { NSRegularExpression(code: $0) }
}

private extension NSRegularExpression {
    /// The patterns are constants, and the tests run every one of them. Capitals matter:
    /// "Return today" begins a sentence.
    convenience init(code pattern: String) {
        try! self.init(pattern: pattern, options: [.anchorsMatchLines])
    }

    func isMatch(_ text: String) -> Bool {
        firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }
}
