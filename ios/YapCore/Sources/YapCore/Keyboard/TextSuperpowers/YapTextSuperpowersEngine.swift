import Foundation

/// Which of the conveniences are on. `YapTypingSessionCoordinator` starts with none, so a
/// keyboard that never asks for one types exactly as before.
public struct YapTextSuperpowers: OptionSet, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// A quote, bracket, backtick, `*`, `~` or `_` typed over a selection goes round it.
    public static let wrapsSelection = YapTextSuperpowers(rawValue: 1 << 0)
    /// An opening bracket or quote brings its closing one.
    public static let closesPairs = YapTextSuperpowers(rawValue: 1 << 1)
    /// `/today`, `;addr` and the like expand when the word is finished.
    public static let expandsTriggers = YapTextSuperpowers(rawValue: 1 << 2)
    /// The bar offers the answer to a sum that ends in `=`.
    public static let inlineMath = YapTextSuperpowers(rawValue: 1 << 3)
    /// `->` becomes `→` and `...` becomes `…` as they are typed.
    public static let typographer = YapTextSuperpowers(rawValue: 1 << 4)
    /// The bar offers an emoji for the word before the cursor.
    public static let predictsEmoji = YapTextSuperpowers(rawValue: 1 << 5)

    public static let all: YapTextSuperpowers = [
        .wrapsSelection, .closesPairs, .expandsTriggers, .inlineMath, .typographer, .predictsEmoji
    ]
}

/// What `YapTypingSessionCoordinator.handleSelectionEdit` can do to the selected text.
public enum YapSelectionEdit: Equatable, Sendable {
    /// `lowercase` → `Title Case` → `UPPERCASE`
    case cycleCase
    case wrap(Character)
    case bold
    case inlineCode
    case bulletList
    case checklist
    /// Takes the tracking parameters out of every link.
    case cleanLinks
    case typographer
}

/// Edits to selected text, and a few conveniences for writing. Pure functions: they say what
/// the text should become, and `YapTypingSessionCoordinator` puts it there.
public enum YapTextSuperpowersEngine {
    /// What `edit` makes of the selected text. `nil` when it changes nothing.
    public static func applying(
        _ edit: YapSelectionEdit, to selectedText: String, traits: YapTextFieldTraits = YapTextFieldTraits()
    ) -> String? {
        let result: String
        switch edit {
        case .cycleCase: result = cycledCase(selectedText)
        case .wrap(let trigger): result = wrapped(selectedText, with: trigger) ?? selectedText
        case .bold: result = bold(selectedText)
        case .inlineCode: result = inlineCode(selectedText)
        case .bulletList: result = bulletList(selectedText)
        case .checklist: result = checklist(selectedText)
        case .cleanLinks: result = YapLinkCleaner.clean(text: selectedText)
        case .typographer: result = typographed(selectedText, traits: traits)
        }
        return result == selectedText ? nil : result
    }

    // MARK: - Case

    public enum LetterCase: String, CaseIterable, Sendable {
        case lower
        case title
        case upper

        var next: LetterCase {
            switch self {
            case .lower: return .title
            case .title: return .upper
            case .upper: return .lower
            }
        }
    }

    /// The next step of `lowercase` → `Title Case` → `UPPERCASE` → `lowercase`. Text in any
    /// other mixture of capitals starts at lowercase. A step that would change nothing is
    /// skipped, and text with no letters that have a case comes back as it is.
    public static func cycledCase(_ text: String) -> String {
        var next: LetterCase
        if text == applying(.lower, to: text) {
            next = .title
        } else if text == applying(.title, to: text) {
            next = .upper
        } else {
            next = .lower
        }
        for _ in LetterCase.allCases {
            let result = applying(next, to: text)
            if result != text { return result }
            next = next.next
        }
        return text
    }

    public static func applying(_ letterCase: LetterCase, to text: String) -> String {
        switch letterCase {
        case .lower: return text.lowercased()
        case .upper: return text.uppercased()
        case .title: return titleCased(text)
        }
    }

    /// Every word with a capital first letter and the rest lowercase. An apostrophe is
    /// inside a word ("Don't"), a hyphen is between two ("Well-Known"), and a word that
    /// starts with a digit has no first letter to raise ("3rd").
    private static func titleCased(_ text: String) -> String {
        var result = ""
        var isInsideWord = false
        for character in text {
            if character.isLetter || character.isNumber {
                if isInsideWord {
                    result += character.lowercased()
                } else {
                    // "ß" at the start of a word is "Ss", not "SS".
                    let raised = character.uppercased()
                    result += raised.prefix(1) + raised.dropFirst().lowercased()
                }
                isInsideWord = true
            } else {
                result.append(character)
                if !YapTextClass.isApostrophe(character) { isInsideWord = false }
            }
        }
        return result
    }

    // MARK: - Pairs

    /// What closes each character that wraps a selection.
    private static let wrappers: [Character: Character] = [
        "\"": "\"", "'": "'", "(": ")", "[": "]", "{": "}", "`": "`", "*": "*", "~": "~", "_": "_"
    ]
    private static let autoClosed: Set<Character> = ["(", "[", "{", "\""]

    public static func wrapsSelection(_ trigger: Character) -> Bool {
        wrappers[trigger] != nil
    }

    /// The selection between `trigger` and what closes it. `nil` when nothing is selected or
    /// the character wraps nothing: it then replaces the selection, as any key does.
    public static func wrapped(_ selectedText: String, with trigger: Character) -> String? {
        guard !selectedText.isEmpty, let closer = wrappers[trigger] else { return nil }
        return String(trigger) + selectedText + String(closer)
    }

    /// Two characters to insert, and how far to move the cursor afterwards.
    public struct PairInsertion: Equatable, Sendable {
        public var text: String
        public var cursorOffset: Int
        public var closer: Character
    }

    /// `()`, `[]`, `{}` or `""` with the cursor between the two. `nil` where a lone
    /// character is likelier wanted: just before a word, or a quotation mark just after one,
    /// which closes a quotation or means inches.
    public static func autoClosedPair(
        for trigger: Character, contextBefore: String, contextAfter: String
    ) -> PairInsertion? {
        guard autoClosed.contains(trigger), let closer = wrappers[trigger] else { return nil }
        if let next = contextAfter.first, next.isLetter || next.isNumber { return nil }
        if trigger == "\"", let previous = contextBefore.last,
           !previous.isWhitespace, !YapTextClass.openingDelimiters.contains(previous) {
            return nil
        }
        return PairInsertion(text: String([trigger, closer]), cursorOffset: -1, closer: closer)
    }

    // MARK: - Markdown

    /// `**text**`, with any space at the ends left outside, where Markdown needs it.
    public static func bold(_ text: String) -> String {
        surrounding(text) { "**\($0)**" }
    }

    /// Text as inline code. Backticks inside it are fenced with one more than their longest run.
    public static func inlineCode(_ text: String) -> String {
        surrounding(text) { body in
            var longest = 0
            var run = 0
            for character in body {
                run = character == "`" ? run + 1 : 0
                longest = max(longest, run)
            }
            guard longest > 0 else { return "`\(body)`" }
            let fence = String(repeating: "`", count: longest + 1)
            return "\(fence) \(body) \(fence)"
        }
    }

    /// Every line as an item in a list. Blank lines and lines that are items already stay.
    public static func bulletList(_ text: String) -> String {
        prefixingLines(of: text) { line in
            line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") ? line : "- " + line
        }
    }

    /// Every line as an item to tick off. A plain item gets its box, and a ticked one stays.
    public static func checklist(_ text: String) -> String {
        prefixingLines(of: text) { line in
            if ["- [ ] ", "- [x] ", "- [X] "].contains(where: line.hasPrefix) { return line }
            let isItem = line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ")
            return "- [ ] " + (isItem ? String(line.dropFirst(2)) : line)
        }
    }

    private static func surrounding(_ text: String, _ mark: (String) -> String) -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let range = text.range(of: body) else { return text }
        return text[..<range.lowerBound] + mark(body) + text[range.upperBound...]
    }

    private static func prefixingLines(of text: String, _ mark: (String) -> String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            let indent = line.prefix(while: YapTextClass.isInlineSpace)
            let body = String(line[indent.endIndex...])
            return body.isEmpty ? String(line) : indent + mark(body)
        }.joined(separator: "\n")
    }

    // MARK: - Typographer

    /// `--` as `—`, `->` as `→` and `...` as `…` in prose. Code, addresses and command-line
    /// options are left as they are, and so is every field that takes no smart punctuation.
    public static func typographed(_ text: String, traits: YapTextFieldTraits = YapTextFieldTraits()) -> String {
        guard traits.policy.allowsSmartPunctuation,
              text.contains("--") || text.contains("->") || text.contains("...")
        else { return text }
        var result = ""
        var isFenced = false
        var isFirst = true
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if !isFirst { result += "\n" }
            isFirst = false
            if line.drop(while: YapTextClass.isInlineSpace).hasPrefix("```") {
                isFenced.toggle()
                result += line
            } else {
                result += isFenced ? String(line) : typographedLine(line, allowsDashes: traits.policy.allowsSmartDashes)
            }
        }
        return result
    }

    /// The mark that `character` completes as it is typed: `->` or `...`. `--` is not here:
    /// `YapSmartPunctuationEngine` makes that dash.
    static func typographerEdit(
        forCharacter character: Character, contextBefore: String, traits: YapTextFieldTraits
    ) -> (original: String, replacement: String)? {
        guard character == ">" || character == ".", traits.policy.allowsSmartPunctuation else { return nil }
        let typed = character == ">" ? "-" : ".."
        guard contextBefore.hasSuffix(typed),
              !YapSmartPunctuationEngine.isCodeLike(contextBefore: contextBefore, traits: traits)
        else { return nil }
        let previous = contextBefore.dropLast(typed.count).last
        if character == ">" {
            // An arrow stands by itself: "a->b" is code.
            return previous.map(\.isWhitespace) ?? true ? ("->", "→") : nil
        }
        return previous == "." || previous?.isNumber == true ? nil : ("...", "…")
    }

    private static func typographedLine(_ line: Substring, allowsDashes: Bool) -> String {
        // Between backticks is code. A backtick that is never closed opens some to the end.
        line.split(separator: "`", omittingEmptySubsequences: false).enumerated().map { index, part in
            guard index.isMultiple(of: 2) else { return String(part) }
            var words: [String] = []
            for word in part.split(separator: " ", omittingEmptySubsequences: false) {
                words.append(typographedWord(word, allowsDashes: allowsDashes))
            }
            return words.joined(separator: " ")
        }.joined(separator: "`")
    }

    private static func typographedWord(_ word: Substring, allowsDashes: Bool) -> String {
        let text = String(word)
        guard !YapSmartPunctuationEngine.isCodeLike(contextBefore: text, traits: YapTextFieldTraits()),
              !text.contains("/"), !text.contains("@")
        else { return text }
        var result = text
        if allowsDashes {
            // Not "a->b", which is code, nor "-->", which closes a comment.
            if text == "->" { result = "→" }
            // Not "--force", which is an option, nor "---", which is a rule.
            if !text.hasPrefix("--") || text == "--" { result = replacingExact("--", in: result, with: "—", mark: "-") }
        }
        // Not "0...9", which is a range.
        let betweenDigits = text.range(of: "[0-9]\\.\\.\\.[0-9]", options: .regularExpression) != nil
        return betweenDigits ? result : replacingExact("...", in: result, with: "…", mark: ".")
    }

    /// Replaces `run` where it stands by itself: neither longer nor part of an arrow.
    private static func replacingExact(_ run: String, in text: String, with new: String, mark: Character) -> String {
        guard text.contains(run) else { return text }
        var result = ""
        var rest = text[...]
        while let start = rest.firstIndex(of: mark) {
            result += rest[..<start]
            let length = rest[start...].prefix { $0 == mark }.count
            let end = rest.index(start, offsetBy: length)
            let isArrow = result.hasSuffix("<") || result.hasSuffix("<!") || (end < rest.endIndex && rest[end] == ">")
            result += length == run.count && !isArrow ? new : String(rest[start..<end])
            rest = rest[end...]
        }
        return result + rest
    }

    // MARK: - Counting

    public struct TextCount: Equatable, Sendable {
        public var words: Int
        /// What a person would count: an emoji is one, whatever it is made of.
        public var characters: Int
        public var charactersWithoutSpaces: Int

        public static let zero = TextCount(words: 0, characters: 0, charactersWithoutSpaces: 0)
    }

    /// Counts the text the host shows, such as `documentContextBeforeInput`. iOS may show
    /// only the part nearest the cursor, so in a long document this is not the whole.
    ///
    /// A word is a run with a letter or digit in it, so "well-known" is one and "–" is none.
    /// Chinese and Japanese put no spaces between words: each character counts as one.
    public static func count(_ text: String?) -> TextCount {
        guard let text else { return .zero }
        var count = TextCount.zero
        var isInsideWord = false
        for character in text {
            count.characters += 1
            if character.isWhitespace {
                isInsideWord = false
                continue
            }
            count.charactersWithoutSpaces += 1
            if isIdeographic(character) {
                count.words += 1
                isInsideWord = false
            } else if !isInsideWord, character.isLetter || character.isNumber {
                count.words += 1
                isInsideWord = true
            }
        }
        return count
    }

    private static func isIdeographic(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value, scalar >= 0x3040 else { return false }
        return (0x3040...0x30FF).contains(scalar) || (0x3400...0x4DBF).contains(scalar)
            || (0x4E00...0x9FFF).contains(scalar) || (0xF900...0xFAFF).contains(scalar)
            || (0x20000...0x323AF).contains(scalar)
    }
}
