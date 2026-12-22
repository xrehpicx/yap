import Foundation

// Code-token grounding: "phone sync server" becomes `PhoneSyncServer` when that is a name in the
// workspace that is open. Names in, text out: what is open and what was said come from the
// caller, and nothing here reads the screen, logs or keeps anything.

/// A name from the workspace. It describes itself without the name.
struct CodeToken: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Kind: Hashable, Sendable { case symbol, file, branch }

    var text: String
    var kind: Kind

    init(_ text: String, kind: Kind = .symbol) {
        self.text = text
        self.kind = kind
    }

    var description: String { "CodeToken(\(kind))" }
    var debugDescription: String { description }
}

/// The names of a workspace by how they are said. Make it once and use it for many dictations.
struct CodeTokenIndex: Sendable {
    /// More names than this are left out. Put the likeliest first.
    static let maximumTokens = 2_000
    static let maximumTokenBytes = 96
    static let maximumWords = 8
    /// How many names that sound the same are told apart.
    private static let maximumAlike = 8

    struct Entry: Sendable {
        let token: CodeToken
        /// Lowercased: "URLSession" is "url", "session".
        let words: [String]
        let letters: [UInt8]
    }

    struct Match: Hashable, Sendable {
        let entry: Int
        /// Its "." or "/" was said too: "server dot swift".
        let isVerbal: Bool
    }

    private(set) var entries: [Entry] = []
    private(set) var byLetters: [String: [Match]] = [:]
    private(set) var bySound: [[UInt8]: [Int]] = [:]
    /// The most words and letters of anything in here, so that no longer span is looked up.
    private(set) var longestSpan = 0
    private(set) var longestKey = 0

    init(_ tokens: [CodeToken]) {
        var seen = Set<String>()
        for token in tokens.prefix(Self.maximumTokens) {
            for token in Self.forms(of: token) where seen.insert(token.text).inserted { add(token) }
        }
    }

    /// A file is also known by its name without the ending, if that looks like a type's.
    private static func forms(of token: CodeToken) -> [CodeToken] {
        guard token.text.utf8.count <= 4 * maximumTokenBytes else { return [] }
        guard token.kind == .file else { return [token] }
        guard let name = YapEditLearnPath.parts(token.text).last else { return [] }
        let file = CodeToken(name, kind: .file)
        guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")) else { return [file] }
        let stem = String(name[..<dot])
        let isName = stem.utf8.allSatisfy { CodeTokenBytes.isWordy($0) } && split(stem).count > 1
        return isName ? [file, CodeToken(stem)] : [file]
    }

    private mutating func add(_ token: CodeToken) {
        let bytes = Array(token.text.utf8)
        guard (2...Self.maximumTokenBytes).contains(bytes.count),
              bytes.allSatisfy({ CodeTokenBytes.isWordy($0) || "._-/+#$".utf8.contains($0) }),
              bytes.contains(where: CodeTokenBytes.isLetter),
              YapEditLearnSensitivity.scan(token.text).isDisjoint(with: .blocking) else { return }
        let words = Self.split(token.text)
        guard (1...Self.maximumWords).contains(words.count) else { return }
        let key = words.joined()
        // "main" is said the way it is written.
        guard words.count > 1 || key != token.text else { return }

        let number = entries.count
        entries.append(Entry(token: token, words: words, letters: Array(key.utf8)))
        var keys: [String: Bool] = [key: false]
        for names in [["dot", "slash", "dash", "underscore"], ["dot", "slash", "hyphen", "underscore"], ["dot", "slash", "", ""]] {
            let spoken = Self.spoken(bytes, names)
            if keys[spoken] == nil { keys[spoken] = true }
        }
        for (key, isVerbal) in keys {
            byLetters[key, default: []].append(Match(entry: number, isVerbal: isVerbal))
            longestKey = max(longestKey, key.utf8.count)
        }
        // A name may be heard as a few more words than it has, and each sign as one.
        longestSpan = max(longestSpan, min(2 * words.count + 1, 2 * Self.maximumWords))
        let sound = YapEditLearnSpelling.sound(words)
        if sound.count >= 3, bySound[sound, default: []].count < Self.maximumAlike { bySound[sound, default: []].append(number) }
    }

    /// The name with its signs said out loud.
    private static func spoken(_ bytes: [UInt8], _ names: [String]) -> String {
        var key = ""
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "."): key += names[0]
            case UInt8(ascii: "/"): key += names[1]
            case UInt8(ascii: "-"): key += names[2]
            case UInt8(ascii: "_"): key += names[3]
            default: if CodeTokenBytes.isWordy(byte) { key.unicodeScalars.append(Unicode.Scalar(CodeTokenBytes.lower(byte))) }
            }
        }
        return key
    }

    /// The words in a name: at its signs, and where the capitals say so.
    static func split(_ name: String) -> [String] {
        let bytes = Array(name.utf8)
        var words: [String] = [], word: [UInt8] = []
        func isUpper(_ index: Int) -> Bool { bytes.indices.contains(index) && (0x41...0x5A).contains(bytes[index]) }
        func isLower(_ index: Int) -> Bool { bytes.indices.contains(index) && (0x61...0x7A).contains(bytes[index]) }
        for (index, byte) in bytes.enumerated() {
            let begins = isUpper(index) && (!isUpper(index - 1) || isLower(index + 1))
            if !CodeTokenBytes.isWordy(byte) || begins, !word.isEmpty {
                words.append(String(decoding: word, as: UTF8.self))
                word = []
            }
            if CodeTokenBytes.isWordy(byte) { word.append(CodeTokenBytes.lower(byte)) }
        }
        if !word.isEmpty { words.append(String(decoding: word, as: UTF8.self)) }
        return words
    }
}

enum CodeTokenBytes {
    static func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte | 0x20) }
    static func isWordy(_ byte: UInt8) -> Bool { isLetter(byte) || (0x30...0x39).contains(byte) }
    static func lower(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte | 0x20 : byte }
}

/// Puts names of the workspace into a transcript.
///
/// Most names are made of ordinary words, and "my phone number" must not become `phoneNumber`.
/// So a name of ordinary words is only put in when a word next to it says that it is code ("the
/// start date variable"). One with a word in it that only programmers or this project use
/// ("phone sync server") needs none. In doubt the text stays.
///
/// The time grows with the length of the text: at each word a fixed number of spans is looked up.
struct CodeTokenGroundingEngine {
    private let index: CodeTokenIndex
    private let isCommonWord: (String) -> Bool

    /// - Parameter isCommonWord: whether a lowercased word is ordinary English.
    init(index: CodeTokenIndex, isCommonWord: @escaping (String) -> Bool = Vocabulary.isEveryday) {
        self.index = index
        self.isCommonWord = isCommonWord
    }

    /// The transcript with the names put in. Unchanged while anything is locked, when it is too
    /// long, and when there is a password or code or something hidden in it.
    func ground(_ transcript: String, gate: YapEditLearnGate) -> String {
        guard gate.isOpen, !index.entries.isEmpty, !YapEditLearnSensitivity.isTooLong(transcript) else { return transcript }
        var pass = Pass(bytes: Array(transcript.utf8), index: index, isCommonWord: isCommonWord)
        guard let changed = pass.run(),
              // Last, because most dictations have no name in them.
              YapEditLearnSensitivity.scan(transcript).isDisjoint(with: .blocking) else { return transcript }
        return changed
    }
}

private struct Pass {
    private struct Word {
        var range: Range<Int>
        /// Lowercased, without a possessive "'s".
        var text: String
        var sound: [UInt8]
        /// In quotes, in an address or path, or with letters no name here has.
        var isLiteral: Bool
        /// Only a space or a hyphen stands between this and the next word.
        var joinsNext = false
        /// The first word of what this is in without a space: "abc" for each in "abc-def+ghi".
        var chunk = 0
    }

    private struct Replacement {
        var words: Int
        var text: String
    }

    let bytes: [UInt8]
    let index: CodeTokenIndex
    let isCommonWord: (String) -> Bool
    private var words: [Word] = []
    private var common: [String: Bool] = [:]
    private var afterLabel: [Int: Bool] = [:]

    init(bytes: [UInt8], index: CodeTokenIndex, isCommonWord: @escaping (String) -> Bool) {
        self.bytes = bytes
        self.index = index
        self.isCommonWord = isCommonWord
    }

    /// `nil` when nothing changed.
    mutating func run() -> String? {
        words = Self.words(in: bytes)
        var output: [UInt8] = [], copied = 0, position = 0
        while position < words.count {
            guard let found = replacement(at: position) else { position += 1; continue }
            let range = words[position].range.lowerBound..<words[position + found.words - 1].range.upperBound
            if !bytes[range].elementsEqual(found.text.utf8) {
                output.append(contentsOf: bytes[copied..<range.lowerBound])
                output.append(contentsOf: found.text.utf8)
                copied = range.upperBound
            }
            position += found.words
        }
        guard copied > 0 else { return nil }
        output.append(contentsOf: bytes[copied...])
        return String(decoding: output, as: UTF8.self)
    }

    // MARK: Words

    private static func words(in bytes: [UInt8]) -> [Word] {
        let literal = literals(in: bytes)
        var words: [Word] = [], position = 0
        // Any byte of a longer character counts as part of a word: "café" is one.
        func isInWord(_ byte: UInt8) -> Bool { CodeTokenBytes.isWordy(byte) || byte >= 0x80 }
        while position < bytes.count {
            guard isInWord(bytes[position]) else { position += 1; continue }
            let start = position
            var isPlain = true
            while position < bytes.count, isInWord(bytes[position]) {
                if bytes[position] >= 0x80 { isPlain = false }
                position += 1
            }
            let end = position
            var isLiteral = !isPlain || literal[start] || end - start > CodeTokenIndex.maximumTokenBytes
            if start > 0, "/@\\_#$~&'".utf8.contains(bytes[start - 1]) { isLiteral = true }
            if start > 1, bytes[start - 1] == UInt8(ascii: "."), isInWord(bytes[start - 2]) { isLiteral = true }
            if end < bytes.count {
                let next = bytes[end], after = end + 1 < bytes.count ? bytes[end + 1] : 0x20
                if "/@\\_=(~&".utf8.contains(next) { isLiteral = true }
                if ".:".utf8.contains(next), isInWord(after) || after == UInt8(ascii: "/") { isLiteral = true }
                if next == UInt8(ascii: "'"), isInWord(after) {
                    // "The server's" is the server; "don't" is nothing.
                    let isPossessive = after | 0x20 == UInt8(ascii: "s") && (end + 2 >= bytes.count || !isInWord(bytes[end + 2]))
                    if !isPossessive { isLiteral = true }
                    position = end + 1
                    while position < bytes.count, isInWord(bytes[position]) { position += 1 }
                }
            }
            var chunk = words.count
            if let last = words.indices.last {
                let gap = bytes[words[last].range.upperBound..<start]
                words[last].joinsNext = gap.count <= 3 && gap.allSatisfy { $0 == 0x20 } || gap.elementsEqual([UInt8(ascii: "-")])
                if !gap.contains(where: { $0 == 0x20 || (0x09...0x0D).contains($0) }) { chunk = words[last].chunk }
            }
            let text = isLiteral ? "" : String(decoding: bytes[start..<end].map(CodeTokenBytes.lower), as: UTF8.self)
            words.append(Word(
                range: start..<end, text: text, sound: isLiteral ? [] : YapEditLearnSpelling.sound([text]), isLiteral: isLiteral,
                chunk: chunk
            ))
        }
        return words
    }

    /// Which bytes are inside quotes or backticks that are closed on the same line, or in a
    /// fenced block.
    private static func literals(in bytes: [UInt8]) -> [Bool] {
        var literal = [Bool](repeating: false, count: bytes.count)
        let fence = Array("```".utf8), curlyOpen: [UInt8] = [0xE2, 0x80, 0x9C], curlyClose: [UInt8] = [0xE2, 0x80, 0x9D]
        func has(_ mark: [UInt8], at position: Int) -> Bool {
            position + mark.count <= bytes.count && mark.indices.allSatisfy { bytes[position + $0] == mark[$0] }
        }
        /// Up to here there is no closing mark of that kind, so none is looked for twice.
        var none: [UInt8: Int] = [:]
        var position = 0
        while position < bytes.count {
            let byte = bytes[position]
            var close: [UInt8]?, isBlock = false
            switch byte {
            case UInt8(ascii: "`"):
                isBlock = has(fence, at: position)
                close = isBlock ? fence : [byte]
            case UInt8(ascii: "\""): close = [byte]
            case UInt8(ascii: "'"):
                // Not the one in "don't".
                let isOpening = position == 0 || !(CodeTokenBytes.isWordy(bytes[position - 1]) || bytes[position - 1] >= 0x80)
                close = isOpening ? [byte] : nil
            case 0xE2: close = has(curlyOpen, at: position) ? curlyClose : nil
            default: break
            }
            guard let close, position >= none[byte, default: 0] else { position += 1; continue }
            var end = position + close.count
            while end < bytes.count, isBlock || bytes[end] != 0x0A {
                if bytes[end] == close[0], has(close, at: end),
                   byte != UInt8(ascii: "'") || end + 1 >= bytes.count || !CodeTokenBytes.isWordy(bytes[end + 1]) { break }
                end += 1
            }
            let isClosed = end < bytes.count && has(close, at: end)
            guard isClosed || isBlock else {
                none[byte] = end
                position += 1
                continue
            }
            for inside in position..<end { literal[inside] = true }
            position = min(end + close.count, bytes.count)
        }
        return literal
    }

    // MARK: Names

    private mutating func replacement(at start: Int) -> Replacement? {
        guard !words[start].isLiteral, start == 0 || !Self.quoting.contains(words[start - 1].text), !mayBeKey(start) else {
            return nil
        }
        // Every span that starts here, by its letters.
        var keys: [String] = [], key = ""
        for position in start..<min(words.count, start + index.longestSpan) {
            guard !words[position].isLiteral else { break }
            key += words[position].text
            guard key.utf8.count <= index.longestKey + 4 else { break }
            keys.append(key)
            guard words[position].joinsNext else { break }
        }
        // The same letters first, the longest span first.
        for count in stride(from: keys.count, to: 0, by: -1) {
            guard let matches = index.byLetters[keys[count - 1]] else { continue }
            let span = start..<(start + count)
            if let match = choose(matches, span), isMeant(match, span, likeness: 1) {
                return Replacement(words: count, text: index.entries[match.entry].token.text)
            }
            // The words are a name's, and it is not clear which or whether: nothing that only
            // sounds like it is any better.
            return nil
        }
        for count in stride(from: keys.count, to: 0, by: -1) {
            let span = start..<(start + count)
            var sound: [UInt8] = []
            for word in words[span] { for letter in word.sound where sound.last != letter { sound.append(letter) } }
            guard sound.count >= 3, let alike = index.bySound[sound] else { continue }
            let letters = Array(keys[count - 1].utf8)
            let ranked = alike.map { ($0, YapEditLearnSpelling.similarity(letters, index.entries[$0].letters)) }
                .filter { $0.1 >= 0.75 }.sorted { $0.1 > $1.1 }
            guard let best = ranked.first else { continue }
            // Two that are about as close: it cannot be told which one was said.
            let close = ranked.filter { best.1 - $0.1 < 0.08 }.map { CodeTokenIndex.Match(entry: $0.0, isVerbal: false) }
            guard let match = choose(close, span), !hasExtraWord(span, index.entries[match.entry], likeness: best.1),
                  isMeant(match, span, likeness: best.1) else { continue }
            return Replacement(words: count, text: index.entries[match.entry].token.text)
        }
        return nil
    }

    /// Whether the name is as much like the span without its first or last word: "a use effect"
    /// sounds like `useEffect`, and the "a" is not part of it.
    private func hasExtraWord(_ span: Range<Int>, _ entry: CodeTokenIndex.Entry, likeness: Double) -> Bool {
        guard span.count > 1 else { return false }
        return [span.dropFirst(), span.dropLast()].contains { shorter in
            YapEditLearnSpelling.similarity(words[shorter].flatMap { Array($0.text.utf8) }, entry.letters) >= likeness
        }
    }

    /// The one name, or the one that the word beside it asks for: "the user store class" is
    /// `UserStore` and not `userStore`. `nil` when there are several.
    private func choose(_ matches: [CodeTokenIndex.Match], _ span: Range<Int>) -> CodeTokenIndex.Match? {
        if matches.count == 1 { return matches[0] }
        let beside = [span.lowerBound - 1, span.upperBound].filter(words.indices.contains).map { words[$0].text }
        let asked = matches.filter { match in
            let token = index.entries[match.entry].token
            let isType = token.text.utf8.first.map { (0x41...0x5A).contains($0) } ?? false
            return beside.contains { word in
                switch word {
                case "file": return token.kind == .file
                case "branch": return token.kind == .branch
                case "class", "struct", "enum", "protocol", "component", "interface", "actor", "type":
                    return token.kind == .symbol && isType
                case "function", "func", "method", "hook", "variable", "constant", "property":
                    return token.kind == .symbol && !isType
                default: return false
                }
            }
        }
        return asked.count == 1 ? asked[0] : nil
    }

    /// "Token supabase", "my api key is supabase", and all of "API-Key abc-supabase+abc".
    private mutating func mayBeKey(_ start: Int) -> Bool {
        isAfterLabel(start) || words[start].chunk < start && isAfterLabel(words[start].chunk)
    }

    /// Found out once for each word. All of "x+x+x+…" asks it of the same one, and the words
    /// before that can be as long as the text.
    private mutating func isAfterLabel(_ index: Int) -> Bool {
        if let known = afterLabel[index] { return known }
        let answer = YapEditLearnScanner.announcesKey(index - 1) { place in
            place < 0 ? "" : YapEditLearnPlainText.folded(String(decoding: bytes[words[place].range], as: UTF8.self))
        }
        afterLabel[index] = answer
        return answer
    }

    /// Whether the name was said, and not just the words it is made of.
    private mutating func isMeant(_ match: CodeTokenIndex.Match, _ span: Range<Int>, likeness: Double) -> Bool {
        // Nobody says "dot swift" otherwise.
        if match.isVerbal { return true }
        let entry = index.entries[match.entry], said = words[span].map(\.text)
        // Without a list of English, no word can be told to be out of the ordinary.
        let isUnusual = isCommon("the") && said.contains { !Self.technical.contains($0) && !isCommon($0) }
        if hasCue(entry, span, isUnusual: isUnusual, likeness: likeness) { return true }
        if said.count == 1 {
            // One word is only given its capitals back, or put right when it is hardly wrong.
            return isUnusual && (likeness == 1 || likeness >= 0.85 && said[0].utf8.count >= 6)
        }
        guard !said.contains(where: Vocabulary.isFunctionWord) else { return false }
        // "In use effect" is no English, and "we use effect" and "the use policy" are.
        if said[0] == "use" {
            guard entry.words.count == 2, said.count == 2, Self.hooks.contains(entry.words[1]) else { return false }
            return span.count == words.count || before(span).map(Self.beforeUse.contains) == true
        }
        guard !Self.verbs.contains(said[0]) else { return false }
        if isUnusual { return true }
        guard entry.words.count >= 3, said.count >= 3, entry.words.contains(where: Self.technical.contains) else { return false }
        // What was only heard as something like it has to share most of its words.
        return likeness == 1 || 2 * Set(said).intersection(entry.words).count > said.count
    }

    // MARK: Words beside a name

    /// The word a space before, or `nil`.
    private func before(_ span: Range<Int>) -> String? {
        span.lowerBound > 0 && words[span.lowerBound - 1].joinsNext ? words[span.lowerBound - 1].text : nil
    }

    private func after(_ span: Range<Int>) -> String? {
        span.upperBound < words.count && words[span.upperBound - 1].joinsNext ? words[span.upperBound].text : nil
    }

    /// Whether the words beside it say that it is code.
    private func hasCue(_ entry: CodeTokenIndex.Entry, _ span: Range<Int>, isUnusual: Bool, likeness: Double) -> Bool {
        let token = entry.token, before = before(span) ?? "", after = after(span) ?? ""
        if token.kind == .file, before == "file" || after == "file" { return true }
        if token.kind == .branch, before == "branch" || after == "branch" { return true }
        if Self.declaring.contains(before) || Self.declaring.contains(after) { return true }
        if isUnusual || entry.words.contains(where: Self.technical.contains) || entry.words.contains("use") {
            return Self.cuesBefore.contains(before) || Self.cuesAfter.contains(after)
        }

        // From here on it is all ordinary English: "a world class health care system".
        let isType = token.text.utf8.first.map { (0x41...0x5A).contains($0) } == true
            && token.text.utf8.contains { (0x61...0x7A).contains($0) }
        if after == "dot", span.upperBound + 1 < words.count, words[span.upperBound].joinsNext,
           CodeWorkspaceScanner.endings.contains(words[span.upperBound + 1].text) { return true }
        // A few words back, in the same sentence.
        var isRefactored = false, isHandled = false, position = span.lowerBound - 1
        while position >= 0, span.lowerBound - position <= 3, words[position].joinsNext {
            if Self.codeVerbs.contains(words[position].text) { isRefactored = true }
            if Self.handling.contains(words[position].text) { isHandled = true }
            position -= 1
        }
        if isType {
            // "I took a health care class"
            let isPlain = span.count > 2 && ["", "the", "in", "inside", "from"].contains(before)
            if after == "class", isPlain || isRefactored || isHandled { return true }
            if Self.typeCues.contains(after), isRefactored || isHandled { return true }
        } else if Self.valueCues.contains(after) {
            // "How does the health care system function"
            if !["function", "method", "property"].contains(after) || isRefactored || isHandled { return true }
        }
        guard span.count > 1, likeness == 1, endsClause(span) else { return false }
        if isRefactored || before == "import" { return true }
        guard span.lowerBound > 1, words[span.lowerBound - 2].joinsNext else { return before == "class" && isType }
        let introducing = words[span.lowerBound - 2].text
        if before == "dot" { return introducing != "dot" }
        guard ["the", "new"].contains(introducing) else { return false }
        return isType ? before == "class" || Self.typeCues.contains(before) : Self.valueCues.contains(before)
    }

    /// Whether the name is the end of what is said of it: "import health care system data" is
    /// about data.
    private func endsClause(_ span: Range<Int>) -> Bool { after(span).map(Self.continuing.contains) ?? true }

    private mutating func isCommon(_ word: String) -> Bool {
        if let known = common[word] { return known }
        let answer = isCommonWord(word)
        common[word] = answer
        return answer
    }

    /// After these the words themselves are meant.
    private static let quoting: Set<String> = ["quote", "literally", "word", "words", "phrase", "spelled"]
    private static let cuesBefore: Set<String> = [
        "struct", "enum", "protocol", "function", "func", "method", "hook", "variable", "constant", "symbol", "identifier",
    ]
    private static let cuesAfter: Set<String> = [
        "struct", "enum", "protocol", "function", "func", "method", "hook", "variable", "constant", "class", "component",
        "property", "callback", "module", "interface", "actor", "prop", "symbol", "identifier",
    ]
    /// No English sentence has these beside a noun.
    private static let declaring: Set<String> = ["struct", "enum", "func", "typealias"]
    private static let typeCues: Set<String> = ["component", "module", "interface", "protocol", "actor", "type", "file"]
    private static let valueCues: Set<String> = [
        "function", "method", "hook", "variable", "constant", "property", "callback", "prop",
    ]
    /// Done to code and to little else.
    private static let codeVerbs: Set<String> = [
        "refactor", "refactoring", "instantiate", "subclass", "debug",
    ]
    /// Done to code as well: these count with another word that says so.
    private static let handling: Set<String> = [
        "import", "rename", "open", "call", "calls", "calling", "implement", "implements", "override", "extend", "extends",
    ]
    private static let continuing: Set<String> = [
        "and", "or", "to", "so", "then", "into", "first", "again", "now", "before", "after", "because", "since", "using", "please",
        "instead", "next",
    ]
    /// In the dictionary or not, these are about software: a long name with one in it is a name.
    private static let technical: Set<String> = Set("""
        yap sync async api url uri json xml html css sql http https auth oauth config param params args enum struct func
        callback middleware websocket webhook mutex regex backend frontend repo git npm cli sdk ui ux dom gpu cpu tcp udp
        dns tls ssl ssh ide ios macos retry
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// What comes after "use" in the names of hooks and not in a sentence.
    private static let hooks: Set<String> = [
        "effect", "state", "memo", "callback", "ref", "reducer", "context", "query", "mutation", "selector", "dispatch", "router",
    ]
    private static let beforeUse: Set<String> = [
        "the", "a", "in", "inside", "our", "your", "this", "with", "call", "calls", "calling", "called", "from",
    ]
    /// "Open the settings window" is something to do, also when there is an `openSettingsWindow`.
    private static let verbs: Set<String> = Set("""
        use get set make open close load save start stop update delete create add remove show hide send fetch handle run
        check find render parse is has can should did will on reset clear select copy move build play pause read write
        validate refresh begin end cancel submit toggle enable disable register request resolve apply launch connect
        disconnect retry sync merge push pull log sign view edit change choose pick turn put keep let try test print search
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
