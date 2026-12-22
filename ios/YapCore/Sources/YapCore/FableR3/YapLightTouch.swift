import Foundation

// Light Touch: for a quick message or a note. The words stay as they were said, lowercase,
// fragments and all. Only what is clearly the recognizer's or the tongue's mistake goes: an
// "um", a word begun twice, a small word said twice, and a name it is known to mishear.
// Whatever could be meant is left alone.

/// A name the recognizer gets wrong, and how it is written.
public struct YapLightTouchName: Equatable, Sendable, YapFablePrivate {
    /// What the recognizer writes: "cloud code".
    public let heard: String
    /// What was said: "Claude Code".
    public let written: String

    public init(heard: String, written: String) {
        self.heard = heard
        self.written = written
    }
}

public struct YapLightTouchResult: Equatable, Sendable, YapFablePrivate {
    public let text: String
    public let removedStumbles: Int
    public let correctedNames: Int
}

/// The names, made ready to look up. Build it once and keep it while the names stay the same.
public struct YapLightTouch: Sendable, YapFablePrivate {
    static let maxNames = 5_000
    static let maxNameLength = 80
    static let maxNameWords = 5

    private var names: [String: String] = [:]
    private var longestName = 0

    /// - Parameter languageCode: the language that was spoken, such as "en" or "en-US". The
    ///   stumbles are English ones: "um" is a word in German and Portuguese. In any other
    ///   language, or when it is not known, only names are corrected.
    public init(names: [YapLightTouchName] = [], languageCode: String?) {
        let language = languageCode?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        fixesStumbles = language == "en"
        var ambiguous = Set<String>()
        for name in names.prefix(Self.maxNames) {
            guard name.heard.utf8.count <= Self.maxNameLength, name.written.utf8.count <= Self.maxNameLength,
                  !name.written.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
            else { continue }
            let heard = Self.words(name.heard), written = Self.words(name.written)
            let key = heard.joined(separator: " ")
            // A name that is only missing its capital was not misheard. Lowercase stays.
            guard !heard.isEmpty, heard.count <= Self.maxNameWords, !written.isEmpty, heard != written,
                  // No correction may add, drop or change a "not" or a number.
                  !(heard + written).contains(where: { Self.isNegation($0) || Self.isNumber($0) })
            else { continue }
            let value = name.written.trimmingCharacters(in: .whitespaces)
            if let known = self.names[key], known != value { ambiguous.insert(key) }
            self.names[key] = value
            longestName = max(longestName, heard.count)
        }
        // Heard one way, written two: there is no telling which one was meant.
        for key in ambiguous { self.names[key] = nil }
    }

    private let fixesStumbles: Bool

    /// Reads the text once. Untouched text comes back exactly as it was, spacing included.
    public func polish(_ text: String) -> YapLightTouchResult {
        let unchanged = YapLightTouchResult(text: text, removedStumbles: 0, correctedNames: 0)
        let (pieces, tail) = Self.pieces(of: text)
        guard !pieces.isEmpty else { return unchanged }

        let marked = markingCode(in: pieces)
        let (kept, removed) = fixesStumbles ? Self.withoutStumbles(marked) : (marked, 0)
        let (output, corrected) = correctingNames(in: kept)
        guard removed + corrected > 0, !output.isEmpty else { return unchanged }

        let polished = output.map { $0.space + $0.token }.joined() + tail
        // Every rule above already leaves these alone. If one ever does not, nothing is changed.
        guard Self.keepsMeaning(original: text, edited: polished) else { return unchanged }
        return YapLightTouchResult(text: polished, removedStumbles: removed, correctedNames: corrected)
    }

    /// Whether both say the same "no", "not" and "never", and the same numbers with the same
    /// signs, in the same order. Also the least to ask of a rewrite that comes from a model.
    public static func keepsMeaning(original: String, edited: String) -> Bool {
        func facts(_ text: String) -> [String] {
            pieces(of: text).0.compactMap { piece in
                if isNumber(piece.key) {
                    return piece.lead.filter("-−+<>~$€£".contains) + piece.key + piece.trail.filter("%°$€£".contains)
                }
                return isNegation(piece.key) ? piece.key : nil
            }
        }
        return facts(original) == facts(edited)
    }

    // MARK: - Stumbles

    private static let fillers: Set<String> = ["um", "uhm", "umm", "uh", "erm"]
    /// Next to one of these "uh" is part of an answer: "uh huh", "uh oh", and "uh uh" is a no.
    private static let answers: Set<String> = ["uh", "um", "huh", "oh", "hm", "hmm", "mm", "mhm", "ah", "nuh"]
    /// Said twice these are a stumble. "had had", "that that", "very very", "no no", "he he",
    /// "vitamin a a day" and "what I thought of of course" are not, so those words are not here.
    private static let neverDoubled: Set<String> = [
        "the", "an", "and", "your", "our", "their", "because", "if", "i", "we", "they",
    ]
    /// After one of these a pronoun can end a sentence: "so do I I think", "taller than we we".
    private static let beforePronoun: Set<String> = [
        "do", "did", "does", "am", "are", "was", "were", "have", "had", "can", "could", "will",
        "would", "shall", "should", "may", "might", "must", "than", "as", "and", "but", "or",
    ]

    private static func withoutStumbles(_ pieces: [Piece]) -> ([Piece], Int) {
        // Fillers first, so that "the um the" is seen for what it is.
        let words = removing(pieces) { isFiller($0, previous: $1, next: $2) }
        let result = removing(words) { piece, previous, next in
            guard let next else { return false }
            guard !piece.isVerbatim, !next.isVerbatim else { return false }
            return isFalseStart(piece, next: next) || isDoubled(piece, previous: previous, next: next)
        }
        return (result, pieces.count - result.count)
    }

    /// Drops the words `isStumble` picks, given each with the one before and the one after.
    private static func removing(_ pieces: [Piece], where isStumble: (Piece, Piece?, Piece?) -> Bool) -> [Piece] {
        var kept: [Piece] = []
        kept.reserveCapacity(pieces.count)
        var pending: Piece?   // The last piece that was dropped, whose space and capital move on.
        for index in pieces.indices {
            var piece = pieces[index]
            let next = index + 1 < pieces.count ? pieces[index + 1] : nil
            let previous = index > 0 ? pieces[index - 1] : nil
            if isStumble(piece, previous, next) {
                if let dropped = pending { piece.inherit(from: dropped, isFirst: kept.isEmpty, mayCapitalize: true) }
                pending = piece
                continue
            }
            if let dropped = pending {
                // "Um, foo --bar", "Um, x = 5" and "Um, if let x = y" are typed as they are.
                let isCommand = dropped.key != piece.key
                    && (pieces[index...].prefix(3).contains { isFlag($0) || isAssignment($0) }
                        || (beforeStatement.contains(piece.key) && next?.isCode == true))
                piece.inherit(from: dropped, isFirst: kept.isEmpty, mayCapitalize: isProse(piece) && !isCommand)
                pending = nil
            }
            kept.append(piece)
        }
        return kept
    }

    private static func isFiller(_ piece: Piece, previous: Piece?, next: Piece?) -> Bool {
        // "UM" is an abbreviation. "um." and "um?" are answers.
        guard !piece.isVerbatim, fillers.contains(piece.key), piece.lead.isEmpty, piece.trail.isEmpty || piece.trail == ",",
              !piece.core.dropFirst().contains(where: \.isUppercase) else { return false }
        return ![previous, next].contains { $0.map { answers.contains($0.key) } ?? false }
    }

    /// "wh- what", "I- I": a word broken off and begun again.
    private static func isFalseStart(_ piece: Piece, next: Piece) -> Bool {
        piece.trail == "-" && piece.lead.isEmpty && next.lead.isEmpty && next.space.allSatisfy { $0 == " " }
            && piece.core.count <= 3 && piece.core.allSatisfy(\.isLetter)
            // "an A- and a B" is a grade.
            && (piece.core.count > 1 || piece.key == "i" || piece.core == piece.key)
            && next.key.hasPrefix(piece.key) && !isNegation(piece.key) && !isNumber(piece.key)
    }

    private static func isDoubled(_ piece: Piece, previous: Piece?, next: Piece) -> Bool {
        guard neverDoubled.contains(piece.key), piece.key == next.key, piece.lead.isEmpty, piece.trail.isEmpty,
              next.lead.isEmpty, next.space.allSatisfy({ $0 == " " }) else { return false }
        if ["i", "we", "they"].contains(piece.key), let previous, beforePronoun.contains(previous.key) { return false }
        // "The The" is a band and "OF OF" is not a sentence. "The the" is a stumble.
        return piece.key == "i" || !next.core.contains(where: \.isUppercase)
    }

    // MARK: - Code

    /// Before one of these a name follows, even if it reads "um": "let um", "return um".
    private static let keywords: Set<String> = codeWords.union(["let", "string", "for", "return", "import"])
    /// The ones that are not English words, and so never begin a sentence either.
    private static let codeWords: Set<String> = [
        "var", "const", "func", "fn", "def", "val", "int", "float", "bool", "char", "struct", "enum",
        "param", "mut",
    ]
    /// These declare what follows, if it also looks like it: "let um: Int", "case um:".
    private static let declarators: Set<String> = [
        "let", "case", "var", "const", "func", "fn", "def", "val", "param",
    ]
    private static let beforeStatement: Set<String> = [
        "if", "guard", "while", "static", "private", "public", "export", "async", "else",
    ]

    /// Programs whose names are not English words.
    private static let tools: Set<String> = [
        "git", "gh", "cd", "ls", "npm", "npx", "pnpm", "xcodebuild", "xcrun", "docker", "kubectl", "ssh",
        "scp", "rsync", "wget", "grep", "rg", "sed", "awk", "jq", "python3", "pip", "pip3", "rm", "cp",
        "mv", "mkdir", "rmdir", "chmod", "chown", "sudo", "pytest",
    ]
    /// Programs whose names are words too: "cat foo.txt" and "cat is asleep".
    private static let wordTools: Set<String> = [
        "yarn", "cargo", "curl", "python", "node", "ruby", "brew", "cat", "echo", "env", "export", "tar",
        "zip", "unzip", "jest",
    ]
    /// Programs that begin too many sentences to go by the name: "make sure", "go home".
    private static let verbTools: [String: Set<String>] = [
        "go": ["build", "test", "run", "mod", "fmt", "vet", "install", "generate", "version"],
        "make": ["build", "test", "clean", "install", "lint", "check", "release", "deploy", "run", "dev", "debug", "format", "fmt"],
        "swift": ["build", "test", "run", "package", "format"],
    ]
    /// After the name of a program these go on with a sentence about it: "git is slow".
    private static let sentenceWords: Set<String> = [
        "is", "are", "was", "were", "be", "been", "being", "has", "have", "had", "do", "does", "did", "can",
        "could", "will", "would", "shall", "should", "may", "might", "must", "cannot",
        "and", "or", "but", "so", "because", "if", "when", "while", "then", "than", "as", "like",
        "i", "you", "he", "she", "it", "we", "they", "me", "him", "her", "us", "them", "my", "your", "his",
        "its", "our", "their", "this", "that", "these", "those", "the", "an", "some", "any", "every", "all",
        "to", "of", "for", "from", "with", "without", "in", "into", "on", "onto", "at", "by", "about", "over",
        "not", "never", "no", "just", "really", "also", "still", "always", "only", "even", "too", "very",
        "what", "why", "how", "where", "who", "which", "again", "today", "here", "there", "sure",
        "keeps", "seems", "looks", "feels", "works", "worked", "says", "said", "broke", "breaks", "failed",
        "fails", "crashed", "crashes", "hangs", "hung", "stopped", "stops", "died", "needs", "wants", "got",
        "gets", "gave", "went", "came", "takes", "took", "thinks", "makes", "made",
    ]
    /// Before a command in a sentence: "then git add um".
    private static let beforeTool: Set<String> = [
        "then", "and", "or", "please", "just", "now", "ok", "okay", "so", "first", "next", "also", "to",
        "i", "you", "we", "can", "should", "could", "must", "will", "would", "did", "with",
    ]
    /// After one of these even "cat" is likely a program: "run cat um".
    private static let runWords: Set<String> = [
        "run", "ran", "running", "rerun", "type", "typed", "typing", "enter", "execute", "executed", "try",
        "tried", "do", "use", "used", "using", "command",
    ]
    /// Which programs may be named at a place in the text.
    private enum Cue { case none, tools, all }
    private static let emoticons: Set<String> = [
        ":)", ":-)", ":(", ":-(", ";)", ";-)", ":d", ":p", ":-p", ":o", ":/", ":|", ":'(", "=)", "=d", "<3",
    ]
    /// Words that begin with an apostrophe, which is not a quotation mark then.
    private static let elisions: Set<String> = ["cause", "cuz", "coz", "em", "til", "tis", "twas", "bout", "n", "round"]

    /// Finds the words that are part of code, a command or a quotation. One pass, whatever is open.
    private func markingCode(in pieces: [Piece]) -> [Piece] {
        var pieces = pieces
        var isTyped = false          // In a command or a statement, which goes on to the end of the sentence,
        var isTypedInside = false    // or of the quotation or brackets it is in.
        var isDeclared = false       // The next word is a name that is being declared.
        var cue = Cue.all
        var inBackticks = false, inQuotes = false, inSingleQuotes = false
        var brackets: [Bool] = []   // Those that are open, and whether each is code.
        var codeBrackets = 0

        for index in pieces.indices {
            let piece = pieces[index]
            let previous = index > 0 ? pieces[index - 1] : nil
            let startsLine = previous == nil || piece.space.contains(where: \.isNewline)
            if startsLine {   // Only a block in backticks goes on over lines.
                inQuotes = false
                inSingleQuotes = false
                brackets.removeAll(keepingCapacity: true)
                codeBrackets = 0
                isTyped = isTyped && previous?.token.hasSuffix("\\") == true
                isDeclared = false
                cue = .all
            }
            if !isTyped, isCommand(at: index, in: pieces, cue: cue) || Self.isStatement(at: index, in: pieces) {
                isTyped = true
                isTypedInside = !piece.lead.isEmpty
            }
            let isName = isDeclared
            func mark() {
                pieces[index].isCode = inBackticks || codeBrackets > 0 || isTyped || isName
                pieces[index].isVerbatim = pieces[index].isCode || inQuotes || inSingleQuotes
            }
            if piece.lead.isEmpty, piece.trail.isEmpty, piece.core.allSatisfy(\.isLetter) {
                mark()
            } else {
                let token = Array(piece.token), wordStart = piece.lead.count
                for (offset, character) in token.enumerated() {
                    if offset == wordStart { mark() }
                    let before = offset > 0 ? token[offset - 1] : nil
                    let after = offset + 1 < token.count ? token[offset + 1] : nil
                    switch character {
                    case "`": inBackticks.toggle()
                    // 6" is a length.
                    case "\"": if inQuotes || before?.isNumber != true { inQuotes.toggle() }
                    case "“": inQuotes = true
                    case "”": inQuotes = false
                    case "'", "‘", "’":
                        if inSingleQuotes {
                            if after?.isLetter != true { inSingleQuotes = false }
                        } else if character != "’", after?.isLetter == true, before.map(Piece.isWordCharacter) != true,
                                  offset >= wordStart || !Self.elisions.contains(piece.key) {
                            inSingleQuotes = true
                        }
                    case "(", "[", "{":
                        // "f(x" is a call, "so (well" is not.
                        let isCode = character != "(" || codeBrackets > 0
                            || before.map { Piece.isWordCharacter($0) || "_)]>".contains($0) } == true
                        brackets.append(isCode)
                        if isCode { codeBrackets += 1 }
                    case ")", "]", "}":
                        if brackets.popLast() == true { codeBrackets -= 1 }
                    default: break
                    }
                }
                if wordStart == token.count { mark() }
            }

            let next = index + 1 < pieces.count ? pieces[index + 1] : nil
            let isInside = inQuotes || inSingleQuotes || !brackets.isEmpty
            if isTyped, !isInside, isTypedInside || Self.endsSentence(piece) { isTyped = false }
            isDeclared = isName ? piece.trail == "," : Self.isBeforeDeclared(piece, next: next)
            cue = Self.cue(after: piece, was: cue)

            // The module in Python's "from cloud import".
            if previous?.key == "from", next?.key == "import" {
                pieces[index].isCode = true
                pieces[index].isVerbatim = true
            }
            guard Self.fillers.contains(piece.key), !pieces[index].isVerbatim else { continue }
            // The "-" of a list, at the start of a line, is not a minus.
            let startsItem = index < 2 || pieces[index - 1].space.contains(where: \.isNewline)
            pieces[index].isVerbatim = (!startsLine && previous.map { Self.isBeforeName($0, startsItem: startsItem) } == true)
                || (piece.trail.isEmpty && next.map(Self.isAfterName) == true)
        }
        return pieces
    }

    /// Whether a command begins here: "git add um", "cat foo.txt". Not "git is slow".
    private func isCommand(at index: Int, in pieces: [Piece], cue: Cue) -> Bool {
        let tool = pieces[index]
        guard cue != .none, tool.trail.isEmpty, tool.lead.allSatisfy({ "\"'“‘(".contains($0) }) else { return false }
        let isTool = Self.tools.contains(tool.key), verbs = Self.verbTools[tool.key]
        guard isTool || (cue == .all && (verbs != nil || Self.wordTools.contains(tool.key))) else { return false }
        // "git hub" and "swift ui" are names, if they are known as such.
        guard !startsName(at: index, in: pieces) else { return false }

        func isOver(_ at: Int) -> Bool { at >= pieces.count || pieces[at].space.contains(where: \.isNewline) }
        var next = index + 1
        guard !isOver(next) else { return false }
        while !isOver(next), Self.fillers.contains(pieces[next].key) { next += 1 }
        // "git add um" is one, and so is "rm um".
        guard !isOver(next) else { return true }
        let argument = pieces[next]
        if Self.isTechnical(argument) { return true }
        let isSentence = Self.sentenceWords.contains(argument.key) || argument.key.contains { $0 == "'" || $0 == "’" }
        if isTool, isSentence {
            // "grep the foo.txt": a few words are enough to tell.
            for at in next..<min(next + 6, pieces.count) {
                if isOver(at) || Self.endsSentence(pieces[at - 1]) { return false }
                if Self.isTechnical(pieces[at]) { return true }
            }
            return false
        }
        guard !isSentence else { return false }
        guard let verbs else { return true }
        guard !isOver(next + 1), !Self.endsSentence(argument) else { return verbs.contains(argument.key) }
        // "go test it" is said, "go test ./..." is typed.
        let object = pieces[next + 1]
        return Self.isTechnical(object) || (verbs.contains(argument.key) && !Self.sentenceWords.contains(object.key))
    }

    /// Whether a known name of two words or more begins here.
    private func startsName(at index: Int, in pieces: [Piece]) -> Bool {
        var key = pieces[index].key
        for offset in 1..<max(1, min(longestName, pieces.count - index)) {
            let piece = pieces[index + offset]
            guard pieces[index + offset - 1].trail.isEmpty, piece.lead.isEmpty,
                  key.utf8.count + piece.key.utf8.count < Self.maxNameLength else { return false }
            key += " " + piece.key
            if lookUp(key) != nil { return true }
        }
        return false
    }

    /// Whether a statement begins here: "let cloud: String = value", "func um(", "cloud: Int = 3".
    private static func isStatement(at index: Int, in pieces: [Piece]) -> Bool {
        guard index + 1 < pieces.count else { return false }
        let piece = pieces[index], next = pieces[index + 1]
        let after = index + 2 < pieces.count ? pieces[index + 2] : nil
        if piece.trail == ":", after.map(isAssignment) == true { return true }
        guard declarators.contains(piece.key), piece.trail.isEmpty, !emoticons.contains(next.token.lowercased()) else { return false }
        if let sign = next.trail.first { return ":=(".contains(sign) }
        if piece.key != "case", let sign = next.lead.first, "([{".contains(sign) { return true }
        return after.map { isAssignment($0) || $0.token == ":" } == true
    }

    /// "var", and "let" in "let cloud, um = pair".
    private static func isBeforeDeclared(_ piece: Piece, next: Piece?) -> Bool {
        guard piece.trail.isEmpty, let next else { return false }
        if codeWords.contains(piece.key) { return true }
        return declarators.contains(piece.key) && next.trail.first.map(":=,)".contains) == true
    }

    private static func cue(after piece: Piece, was cue: Cue) -> Cue {
        // "$", "|", "&&", or the "-" of a list.
        if piece.core.isEmpty { return .all }
        if let last = piece.trail.last, ",;:.!?…".contains(last) { return .all }
        if fillers.contains(piece.key) { return cue }
        if runWords.contains(piece.key) { return .all }
        return beforeTool.contains(piece.key) ? .tools : .none
    }

    private static func endsSentence(_ piece: Piece) -> Bool {
        !piece.core.isEmpty && piece.trail.contains(where: ".!?…".contains)
            && piece.trail.allSatisfy { ".!?…\"'”’)".contains($0) }
    }

    /// A flag, a path, a file, a variable or a sign: never a word in a sentence.
    private static func isTechnical(_ piece: Piece) -> Bool {
        if piece.core.isEmpty { return isAssignment(piece) || ["|", ".", "..", "~", "/", "*", ">", ">>"].contains(piece.lead) }
        if isFlag(piece) || ["/", "./", "../", "~/", "$", "${", "*."].contains(piece.lead) { return true }
        return piece.core.contains(where: \.isLetter) && piece.core.contains { "/_.@=\\:".contains($0) }
    }

    private static func isBeforeName(_ piece: Piece, startsItem: Bool) -> Bool {
        if piece.core.isEmpty { return isAssignment(piece) || (!startsItem && isOperator(piece)) }
        return isFlag(piece) || piece.trail.contains("=")
            || (piece.lead.isEmpty && piece.trail.isEmpty && keywords.contains(piece.key))
    }

    private static func isAfterName(_ piece: Piece) -> Bool {
        guard !piece.core.isEmpty else { return isOperator(piece) }
        guard let first = piece.lead.first, !emoticons.contains(piece.token.lowercased()) else { return false }
        // "um ./run" and "um ...so" go on with something else, "um .count" does not.
        if first == "." { return piece.lead == "." }
        return "=:([{+*<>&|;".contains(first)
    }

    /// A sign that stands alone: "=", "+=", "(". Not "...", a long dash, ":)" or an emoji.
    private static func isOperator(_ piece: Piece) -> Bool {
        piece.core.isEmpty && !emoticons.contains(piece.lead) && !(piece.lead.count > 1 && piece.lead.allSatisfy { $0 == "." })
            && piece.lead.first.map("=:([{+*<>&|;./%^!?-)]}\\".contains) == true
    }

    /// One that stands alone and is never found in a sentence.
    private static func isAssignment(_ piece: Piece) -> Bool {
        piece.core.isEmpty && !emoticons.contains(piece.lead)
            && (piece.lead.contains("=") || ["->", "::", "&&", "||"].contains(piece.lead))
    }

    /// "-m" and "--amend", not "-5".
    private static func isFlag(_ piece: Piece) -> Bool {
        (piece.lead == "-" || piece.lead == "--") && piece.core.first?.isLetter == true
    }

    /// A plain lowercase word, that may begin a sentence. Not a link, a path, a flag, an address,
    /// a name in code, or anything else that has to stay as it is typed.
    private static func isProse(_ piece: Piece) -> Bool {
        !piece.isVerbatim && piece.lead.isEmpty && !piece.core.isEmpty && piece.core == piece.key
            && piece.core.allSatisfy { $0.isLetter || $0 == "'" || $0 == "’" }
            && piece.trail.allSatisfy { ".,;:!?…\"'”’)-–—".contains($0) }
            && !codeWords.contains(piece.key) && !tools.contains(piece.key)
    }

    // MARK: - Names

    private func correctingNames(in pieces: [Piece]) -> ([Piece], Int) {
        guard longestName > 0 else { return (pieces, 0) }
        var output: [Piece] = []
        output.reserveCapacity(pieces.count)
        var corrected = 0
        var index = 0
        scan: while index < pieces.count {
            // The longest name first: "cloud code" before "cloud".
            var candidates: [(count: Int, key: String)] = []
            var key = ""
            let previous = index > 0 ? pieces[index - 1] : nil
            let isValue = previous.map { Self.isFlag($0) || Self.isAssignment($0) } == true
            let isInProse = !isValue && pieces[index].lead.allSatisfy { "\"'“”‘’([".contains($0) }
            for offset in 0..<(isInProse ? min(longestName, pieces.count - index) : 0) {
                let piece = pieces[index + offset]
                guard !piece.isCode else { break }
                if offset > 0 {
                    guard pieces[index + offset - 1].trail.isEmpty, piece.lead.isEmpty,
                          piece.space.allSatisfy({ $0 == " " }) else { break }
                    key += " "
                }
                guard key.utf8.count + piece.key.utf8.count <= Self.maxNameLength else { break }
                key += piece.key
                // "#cloud", "--cloud" and "cloud/" are not a name in a sentence.
                if piece.trail.allSatisfy({ ".,;:!?…\"'”’)]-–—".contains($0) }) { candidates.append((offset + 1, key)) }
            }
            for candidate in candidates.reversed() {
                guard let match = lookUp(candidate.key) else { continue }
                // "cloud = 3" is a name in code.
                let after = index + candidate.count
                if after < pieces.count, Self.isAssignment(pieces[after]) { continue }
                var piece = pieces[index]
                piece.setCore(match)
                piece.trail = pieces[index + candidate.count - 1].trail
                output.append(piece)
                corrected += 1
                index += candidate.count
                continue scan
            }
            output.append(pieces[index])
            index += 1
        }
        return (output, corrected)
    }

    private func lookUp(_ key: String) -> String? {
        if let written = names[key] { return written }
        for possessive in ["'s", "’s"] where key.hasSuffix(possessive) {
            return names[String(key.dropLast(2))].map { $0 + key.suffix(2) }
        }
        return nil
    }

    // MARK: - Words

    /// One word: the space in front of it, and the punctuation around it.
    private struct Piece {
        var space: String
        var lead: String
        private(set) var core: String
        var trail: String
        private(set) var key: String
        /// In code: nothing about it changes.
        var isCode = false
        /// In code or a quotation, or the name of something in code: it is not a stumble.
        var isVerbatim = false

        var token: String { lead + core + trail }

        init(space: String, token: Substring) {
            self.space = space
            let start = token.firstIndex(where: Self.isWordCharacter) ?? token.endIndex
            let end = token.lastIndex(where: Self.isWordCharacter).map(token.index(after:)) ?? start
            lead = String(token[..<start])
            core = String(token[start..<end])
            trail = String(token[end...])
            key = core.lowercased()
        }

        mutating func setCore(_ new: String) {
            core = new
            key = new.lowercased()
        }

        /// Takes over from a word that was dropped in front of this one: its line break, and
        /// its capital if this word would have had none ("Um, hello" is "Hello").
        mutating func inherit(from dropped: Piece, isFirst: Bool, mayCapitalize: Bool) {
            func breaks(_ space: String) -> Int { space.reduce(0) { $0 + ($1.isNewline ? 1 : 0) } }
            if isFirst || breaks(dropped.space) > breaks(space) { space = dropped.space }
            if mayCapitalize, dropped.core.first?.isUppercase == true, dropped.key != "i", core == key, let first = core.first {
                core = first.uppercased() + core.dropFirst()
            }
        }

        static func isWordCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber
        }
    }

    /// The words of `text`, and the space after the last one. Together they are all of it.
    private static func pieces(of text: String) -> ([Piece], String) {
        var pieces: [Piece] = []
        var index = text.startIndex
        while true {
            let spaceStart = index
            while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
            let space = String(text[spaceStart..<index])
            guard index < text.endIndex else { return (pieces, space) }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
            pieces.append(Piece(space: space, token: text[start..<index]))
        }
    }

    private static func words(_ text: String) -> [String] {
        pieces(of: text).0.map(\.key).filter { !$0.isEmpty }
    }

    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nobody", "nothing", "nowhere", "neither", "nor", "nope", "nah",
        "without", "cannot", "cant", "dont", "wont", "didnt", "doesnt", "isnt", "arent", "wasnt",
        "werent", "wouldnt", "couldnt", "shouldnt", "hasnt", "havent", "hadnt", "aint", "mustnt",
        "hardly", "barely", "scarcely", "nuh",
    ]
    private static let numbers: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred",
        "thousand", "million", "billion", "trillion", "half", "quarter", "dozen", "double", "triple",
        "once", "twice", "first", "second", "third", "minus", "point",
    ]

    private static func isNegation(_ word: String) -> Bool {
        word.hasSuffix("n't") || word.hasSuffix("n’t") || parts(word).contains(where: negations.contains)
    }

    private static func isNumber(_ word: String) -> Bool {
        word.contains(where: \.isNumber) || parts(word).contains(where: numbers.contains)
    }

    /// "twenty-five" and "no-one" are looked at in halves.
    private static func parts(_ word: String) -> [String] {
        word.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }).map(String.init)
    }
}
