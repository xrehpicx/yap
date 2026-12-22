import Foundation

// Dictating into a terminal, an editor or a pull request: "snake case user profile id",
// "dash dash verbose", "slash users slash". Only the spoken idioms are rewritten; every
// other character comes out exactly as it went in, and outside a technical field nothing
// is touched at all.

/// What is known about the field and the app it is in.
public struct YapTechnicalFieldHints: Equatable, Sendable {
    /// Known on the Mac. iOS does not tell a keyboard which app it is in.
    public var bundleIdentifier: String?
    /// The field's placeholder, its label, the window's title or the channel's name.
    public var prompts: [String]
    public var textBeforeCursor: String
    public var textAfterCursor: String
    /// The app turned off both autocorrection and automatic capitals, as code fields do.
    /// So do login fields, so this never decides anything alone.
    public var disablesTextAssistance: Bool

    public init(
        bundleIdentifier: String? = nil,
        prompts: [String] = [],
        textBeforeCursor: String = "",
        textAfterCursor: String = "",
        disablesTextAssistance: Bool = false
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.prompts = prompts
        self.textBeforeCursor = textBeforeCursor
        self.textAfterCursor = textAfterCursor
        self.disablesTextAssistance = disablesTextAssistance
    }
}

public enum YapTechnicalFieldKind: String, Equatable, Sendable {
    /// Ordinary writing.
    case none
    /// Engineers talking: sentences with identifiers in them.
    case engineeringChat
    case code
    /// Commands: no capital at the start, no full stop at the end.
    case terminal
}

public struct YapTechnicalText: Equatable, Sendable {
    public var text: String
    /// The first word has to stay as it is: it is an identifier, a path, a flag or a command.
    public var keepsLeadingCase: Bool
    /// The text is a command or a single token, so a full stop would break it.
    public var omitsFinalPeriod: Bool
}

public enum YapTechnicalFieldFormatter {
    // MARK: - Detecting

    private static let terminalApps: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "org.alacritty", "com.github.wez.wezterm", "dev.warp.Warp-Stable",
    ]
    private static let terminalBundle = YapPsychicPattern(#"terminal|iterm|termius|blink|\bssh\b|ghostty|wezterm"#)
    private static let codeBundle = YapPsychicPattern(#"github|gitlab|linear|xcode|vscode|cursor|\bzed\b|jetbrains"#)

    private static let terminalPrompt = YapPsychicPattern(
        #"\bssh\b|\b(?:zsh|bash|iterm2?|shell)\b|^\s*terminal\b(?!\s*\d)|\bterminal\s*$|(?:^|\s)[\w.\-]+@[\w.\-]+:[~/]|^\s*[$%❯]\s*$"#
    )
    private static let codePrompt = YapPsychicPattern(
        #"\b(?:github|gitlab|xcode|vs\s?code|visual studio code|pull request)\b|^\s*(?:linear|cursor)\b(?!\s+(?:algebra|regression|position))|\b(?:linear|cursor)\s*$"#
    )
    private static let engineeringChannel = YapPsychicPattern(
        #"#[\w\-]*(?:\b|_)(?:eng|engineering|dev|devs|code|backend|frontend|infra|platform|ios|android|devops|sre|incidents?)(?:\b|_)"#
    )

    /// One of these in the text is enough.
    private static let strongTokens = YapPsychicPattern(
        #"```|`[^`\s][^`]*`|(?<![\w/@.])[a-z][a-z0-9]*_[a-z0-9_]+\b|(?<!\S)--[a-z][\w\-]+|\b[a-z_]\w*\(\)|=>|(?<=\s)(?:&&|\|\|)(?=\s)|(?<!\S)(?:~|\.{1,2})?/[\w.\-]+/[\w.\-/]*"#
    )
    /// Two different ones are.
    private static let weakTokens = YapPsychicPattern(
        #"\b[a-z]+[a-z0-9]*[A-Z][a-z]\w*\b|\b[\w\-]+\.(?:swift|ts|tsx|js|jsx|py|rb|go|rs|json|yml|yaml|toml|sh|kt|cpp|md)\b|(?<!\S)(?:git|npm|brew|cargo|kubectl|docker|sudo)(?=\s+[a-z])"#,
        caseSensitive: true
    )
    private static let brandNames: Set<String> = ["iPhone", "iPhones", "iPad", "iPads", "iCloud", "iMessage", "iMac", "iTunes", "eBay", "macOS"]
    private static let links = YapPsychicPattern(#"\b[a-z][a-z0-9+.\-]*://\S+|\S+@\S+"#)

    /// What kind of field this is. Always `.none` in a password field.
    public static func detect(_ hints: YapTechnicalFieldHints, context: YapPsychicFieldContext) -> YapTechnicalFieldKind {
        guard context.allowsTechnicalFormatting else { return .none }
        if let id = hints.bundleIdentifier, !id.isEmpty {
            if terminalApps.contains(id) || terminalBundle.matches(id) { return .terminal }
            // Chat apps for talking to an assistant count as technical there, not here.
            if codeBundle.matches(id) || YapDictationStyle.forApp(bundleIdentifier: id) == .technical { return .code }
        }
        if hints.prompts.contains(where: terminalPrompt.matches) { return .terminal }
        if hints.prompts.contains(where: codePrompt.matches) { return .code }
        if hints.prompts.contains(where: engineeringChannel.matches) { return .engineeringChat }

        let around = String(hints.textBeforeCursor.suffix(400)) + "\u{2028}" + String(hints.textAfterCursor.prefix(200))
        var text = around
        for link in links.all(in: around).reversed() { text.removeSubrange(link.range) }
        if strongTokens.matches(text) { return .code }
        var weak = Set(weakTokens.all(in: text).map { String(text[$0.range]) }).subtracting(brandNames).count
        if hints.disablesTextAssistance { weak += 1 }
        return weak >= 2 ? .code : .none
    }

    // MARK: - Formatting

    /// `spoken` with its technical idioms written out. Unchanged for `.none`.
    public static func format(_ spoken: String, kind: YapTechnicalFieldKind) -> YapTechnicalText {
        let words = split(spoken)
        guard kind != .none, !words.isEmpty else {
            return YapTechnicalText(text: spoken, keepsLeadingCase: false, omitsFinalPeriod: false)
        }
        var pieces: [Piece] = []
        var index = 0
        while index < words.count {
            let piece = identifier(words, at: index)
                ?? flag(words, at: index, kind: kind)
                ?? path(words, at: index, kind: kind)
                ?? symbol(words, at: index, kind: kind)
                ?? Piece(text: words[index].core, count: 1, isTechnical: false)
            pieces.append(piece)
            index += piece.count
        }

        let isOnlyToken = pieces.count == 1 && pieces[0].isTechnical
        var keepsLeadingCase = pieces[0].isTechnical
        var omitsFinalPeriod = isOnlyToken
        if kind == .terminal {
            // "Git status." is a sentence only to the recognizer.
            let first = pieces[0].text
            if !pieces[0].isTechnical, commands.contains(first.lowercased()) {
                pieces[0].text = first.lowercased()
                keepsLeadingCase = true
                omitsFinalPeriod = true
            } else if pieces.contains(where: \.isTechnical) {
                omitsFinalPeriod = true
            }
        }

        var text = ""
        index = 0
        for piece in pieces {
            let first = words[index], last = words[index + piece.count - 1]
            text += first.space + first.opening + piece.text
            index += piece.count
            let isLast = index == words.count
            text += isLast && omitsFinalPeriod && last.closing == "." ? "" : last.closing
        }
        text += String(spoken.reversed().prefix(while: \.isWhitespace).reversed())
        return YapTechnicalText(text: text, keepsLeadingCase: keepsLeadingCase, omitsFinalPeriod: omitsFinalPeriod)
    }

    /// One spoken word, with the space and punctuation around it kept apart.
    private struct Word {
        var space: String
        var opening: String
        var core: String
        var closing: String
        var key: String
        /// Punctuation ends whatever idiom is being spoken.
        var endsRun: Bool { !closing.isEmpty }
    }

    private struct Piece {
        var text: String
        /// How many words it stands for.
        var count: Int
        var isTechnical = true
    }

    private static func split(_ text: String) -> [Word] {
        var words: [Word] = []
        var rest = text[...]
        while true {
            let space = rest.prefix(while: \.isWhitespace)
            rest = rest[space.endIndex...]
            guard !rest.isEmpty else { return words }
            var core = rest.prefix { !$0.isWhitespace }
            rest = rest[core.endIndex...]
            let whole = core
            let opening = core.prefix { "([{\"“‘".contains($0) }
            core = core[opening.endIndex...]
            while let last = core.last, ".,;:!?)]}\"”’".contains(last) { core.removeLast() }
            guard !core.isEmpty else {
                words.append(Word(space: String(space), opening: "", core: String(whole), closing: "", key: String(whole)))
                continue
            }
            let closing = whole[core.endIndex...]
            // The recognizer sometimes joins the idiom itself: "dash-dash", "snake-case".
            let joined = core.lowercased()
            if let parts = joinedIdioms[joined] {
                for (offset, part) in parts.enumerated() {
                    words.append(Word(
                        space: offset == 0 ? String(space) : " ",
                        opening: offset == 0 ? String(opening) : "",
                        core: part,
                        closing: offset == parts.count - 1 ? String(closing) : "",
                        key: part
                    ))
                }
                continue
            }
            words.append(Word(
                space: String(space), opening: String(opening), core: String(core), closing: String(closing), key: joined
            ))
        }
    }

    private static let joinedIdioms: [String: [String]] = [
        "dash-dash": ["dash", "dash"],
    ]

    // MARK: Identifiers

    private enum Case { case snake, screamingSnake, camel, pascal, kebab }

    private static let caseCommands: [([String], Case)] = [
        (["screaming", "snake", "case"], .screamingSnake),
        (["upper", "snake", "case"], .screamingSnake),
        (["upper", "camel", "case"], .pascal),
        (["constant", "case"], .screamingSnake),
        (["snake", "case"], .snake),
        (["camel", "case"], .camel),
        (["pascal", "case"], .pascal),
        (["kebab", "case"], .kebab),
        (["snake-case"], .snake),
        (["camel-case"], .camel),
        (["pascal-case"], .pascal),
        (["kebab-case"], .kebab),
        (["camelcase"], .camel),
    ]
    private static let longestIdentifier = 6

    /// The sentence goes on: these end an identifier.
    private static let sentenceWords: Set<String> = [
        "and", "or", "but", "so", "then", "because", "in", "into", "to", "from", "for", "with", "without",
        "is", "are", "was", "were", "should", "will", "would", "can", "could", "must", "has", "have", "does",
        "the", "a", "an", "this", "that", "these", "those", "which", "where", "when", "if", "instead", "please",
        "equals", "returns", "slash", "dash", "dot", "not", "we", "i", "you", "it", "they",
    ]
    /// Part of a name ("number of items") unless the sentence goes on after them.
    private static let maybeSentenceWords: Set<String> = ["of", "by", "on", "at", "as", "per"]
    private static let articles: Set<String> = ["the", "a", "an", "this", "that", "our", "your", "my"]
    /// Someone talking about the style, not asking for it: "we use snake case everywhere".
    private static let styleTalk: Set<String> = [
        "naming", "convention", "conventions", "style", "names", "everywhere", "here", "identifiers",
        "identifier", "variables", "keys", "columns", "fields", "version", "only", "formatting", "rule", "rules",
    ]

    private static func identifier(_ words: [Word], at start: Int) -> Piece? {
        for (command, style) in caseCommands {
            let bodyStart = start + command.count
            guard bodyStart < words.count,
                  words[start..<bodyStart].map(\.key) == command,
                  // "snake case, user id": the pause is allowed, a full stop is not.
                  words[start..<(bodyStart - 1)].allSatisfy({ !$0.endsRun }),
                  ["", ",", ":"].contains(words[bodyStart - 1].closing) else { continue }
            var parts: [String] = []
            var index = bodyStart
            while index < words.count, parts.count < longestIdentifier {
                let word = words[index]
                // "is loading" and "has access" are names; "for columns" is not.
                let opensName = parts.isEmpty && ["is", "has", "should", "can", "does", "will", "on"].contains(word.key)
                if !opensName {
                    if sentenceWords.contains(word.key) { break }
                    if maybeSentenceWords.contains(word.key) {
                        guard index + 1 < words.count, !word.endsRun, !articles.contains(words[index + 1].key) else { break }
                    }
                }
                if parts.isEmpty, styleTalk.contains(word.key) { return nil }
                let letters = word.core.split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }
                    .map { $0.filter { $0.isLetter || $0.isNumber } }
                    .filter { !$0.isEmpty }
                guard !letters.isEmpty else { break }
                parts += letters
                index += 1
                if word.endsRun { break }
            }
            // One word in the middle of a sentence is more likely the sentence.
            guard !parts.isEmpty, parts.count > 1 || start == 0 else { return nil }
            return Piece(text: join(parts, style), count: index - start)
        }
        return nil
    }

    private static func join(_ parts: [String], _ style: Case) -> String {
        let lower = parts.map { $0.lowercased() }
        func capitalized(_ word: String) -> String { word.prefix(1).uppercased() + word.dropFirst() }
        switch style {
        case .snake: return lower.joined(separator: "_")
        case .screamingSnake: return lower.joined(separator: "_").uppercased()
        case .kebab: return lower.joined(separator: "-")
        case .pascal: return lower.map(capitalized).joined()
        case .camel: return lower[0] + lower.dropFirst().map(capitalized).joined()
        }
    }

    // MARK: Flags

    private static func isPlain(_ word: Word) -> Bool {
        word.opening.isEmpty && word.core.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// "dash dash dry dash run", "dash dash level equals debug", "dash v".
    private static func flag(_ words: [Word], at start: Int, kind: YapTechnicalFieldKind) -> Piece? {
        func key(_ index: Int) -> String? { index < words.count ? words[index].key : nil }
        var index = start
        let isLong: Bool
        if ["dash", "minus"].contains(words[start].key), key(start + 1) == words[start].key, !words[start].endsRun {
            isLong = true
            index += 2
        } else if words[start].key == "double", key(start + 1) == "dash", !words[start].endsRun {
            isLong = true
            index += 2
        } else if words[start].key == "dash" {
            isLong = false
            index += 1
        } else {
            return nil
        }
        guard index < words.count, !words[index - 1].endsRun, isPlain(words[index]) else { return nil }

        let name = words[index]
        guard isLong else {
            // "the hundred meter dash was fun"
            let isLetter = name.core.count == 1 && (kind == .terminal || !["a", "i"].contains(name.key))
            let isShort = kind == .terminal && (2...3).contains(name.core.count)
                && (name.key == "it" || !sentenceWords.contains(name.key) && !maybeSentenceWords.contains(name.key))
            guard isLetter || isShort else { return nil }
            return Piece(text: "-" + name.core, count: index + 1 - start)
        }
        var text = "--" + name.core
        index += 1
        while !words[index - 1].endsRun, key(index) == "dash", !words[index].endsRun,
              index + 1 < words.count, words[index + 1].key != "dash", words[index + 1].core.count > 1, isPlain(words[index + 1]) {
            text += "-" + words[index + 1].core
            index += 2
        }
        if !words[index - 1].endsRun, key(index) == "equals", !words[index].endsRun, index + 1 < words.count {
            text += "=" + words[index + 1].core
            index += 2
        }
        return Piece(text: text, count: index - start)
    }

    // MARK: Paths and file names

    private static let fileExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "py", "rb", "go", "rs", "c", "h", "cpp", "java", "kt", "json", "yml",
        "yaml", "toml", "sh", "md", "txt", "csv", "html", "css", "sql", "lock", "log", "plist", "xml", "env", "pbxproj",
    ]
    private static let dotNames: Set<String> = [
        "env", "ssh", "git", "github", "gitignore", "zshrc", "bashrc", "config", "claude", "vscode", "npmrc", "local", "cache",
    ]
    /// A path is expected after these, so one slash is enough.
    private static let pathVerbs: Set<String> = [
        "cd", "ls", "cat", "open", "mkdir", "rm", "cp", "mv", "vim", "nano", "path", "directory", "folder", "route", "endpoint", "command",
    ]

    private static func path(_ words: [Word], at start: Int, kind: YapTechnicalFieldKind) -> Piece? {
        var text = ""
        var index = start
        var slashes = 0
        var hasFileName = false
        var needsName = true
        let startsRooted = ["slash", "tilde", "dot"].contains(words[start].key)

        scan: while index < words.count {
            if index > start, words[index - 1].endsRun { break }
            let word = words[index]
            let next = index + 1 < words.count && !word.endsRun ? words[index + 1] : nil
            switch word.key {
            case "slash":
                // "slash slash" is a comment or a mistake, not a path.
                guard !text.hasSuffix("/") else { break scan }
                text += "/"
                slashes += 1
                needsName = true
            case "tilde":
                guard text.isEmpty, next?.key == "slash" else { break scan }
                text = "~"
            case "dot":
                if text == ".", next == nil || next?.key != "slash" && next?.key != "dot" {
                    // "cd dot dot"
                    text = ".."
                    index += 1
                    break scan
                }
                guard let next else { break scan }
                if text.isEmpty || text.hasSuffix("/") || text == "." {
                    // "./", "../" and ".env"
                    guard next.key == "slash" || (next.key == "dot" && text != ".") || dotNames.contains(next.key) else { break scan }
                    text += "."
                    needsName = next.key != "slash" && next.key != "dot"
                } else {
                    guard fileExtensions.contains(next.key) else { break scan }
                    text += "." + next.key
                    hasFileName = true
                    index += 1
                }
            case "dash", "underscore":
                guard !needsName, let next, isPlain(next), !["dash", "slash", "dot"].contains(next.key),
                      word.key == "underscore" || (next.core.count > 1 && slashes > 0) else { break scan }
                text += (word.key == "dash" ? "-" : "_") + next.core
                if word.key == "underscore" { hasFileName = true }
                index += 1
            default:
                guard needsName, isPlain(word) || word.core.contains(".") else { break scan }
                // "in slash users" is a path after a word, not a path from a folder "in".
                if text.isEmpty, sentenceWords.contains(word.key) || maybeSentenceWords.contains(word.key)
                    || pathVerbs.contains(word.key) || commands.contains(word.key) {
                    // "node dot js" is a file; "open dot env" is not.
                    guard next?.key == "dot", index + 2 < words.count,
                          fileExtensions.contains(words[index + 2].key), !dotNames.contains(words[index + 2].key) else { return nil }
                }
                if text.hasSuffix("/"), sentenceWords.contains(word.key) { break scan }
                text += text.hasSuffix(".") ? word.key : word.core
                if text == "." + word.key || text.hasSuffix("/." + word.key) { hasFileName = true }
                needsName = false
            }
            index += 1
        }

        guard index > start, text != "/", text != ".", text != "~" else { return nil }
        if text == ".." {
            let isPlace = kind == .terminal || start > 0 && pathVerbs.contains(words[start - 1].key)
            return isPlace ? Piece(text: text, count: index - start) : nil
        }
        // "either slash or": the sentence went on.
        if text.hasSuffix("/"), slashes == 1, !startsRooted, index < words.count { return nil }
        guard slashes > 0 else { return hasFileName ? Piece(text: text, count: index - start) : nil }
        // "we should slash prices", "and slash or": one bare slash in a sentence is a word.
        let before = start > 0 ? words[start - 1].key : nil
        let isExpected = before.map(pathVerbs.contains) ?? startsRooted
        guard kind == .terminal || slashes > 1 || hasFileName || isExpected || text.hasPrefix("~/") || text.hasPrefix("./")
        else { return nil }
        return Piece(text: text, count: index - start)
    }

    // MARK: Shell symbols

    private static func symbol(_ words: [Word], at start: Int, kind: YapTechnicalFieldKind) -> Piece? {
        guard kind == .terminal, start > 0, !words[start].endsRun, start + 1 < words.count else { return nil }
        if words[start].key == "pipe" { return Piece(text: "|", count: 1) }
        if ["ampersand", "double"].contains(words[start].key), words[start + 1].key == "ampersand" {
            return Piece(text: "&&", count: 2)
        }
        return nil
    }

    private static let commands: Set<String> = [
        "git", "npm", "npx", "pnpm", "yarn", "node", "bun", "brew", "swift", "xcodebuild", "xcrun", "cargo", "go",
        "python", "python3", "pip", "ruby", "docker", "kubectl", "terraform", "make", "ssh", "scp", "curl", "sudo",
        "cd", "ls", "cat", "echo", "grep", "rg", "find", "mkdir", "touch", "rm", "cp", "mv", "tail", "head", "vim",
        "nano", "open", "kill", "ps", "top", "chmod", "chown", "export", "source", "claude", "codex", "gh",
    ]
}
