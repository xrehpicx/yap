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
              YapSensitiveText.scan(token.text).isDisjoint(with: .secrets) else { return }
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
/// So a name of ordinary words is only put in when it is long and no verb begins it, or when
/// a word next to it says that it is code ("the start date variable"). In doubt the text stays.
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
    /// long, and when there is a password or code in it.
    func ground(_ transcript: String, gate: YapEditLearnGate) -> String {
        guard gate.isOpen, !index.entries.isEmpty, !YapSensitiveText.isTooLong(transcript) else { return transcript }
        var pass = Pass(bytes: Array(transcript.utf8), index: index, isCommonWord: isCommonWord)
        guard let changed = pass.run(),
              // Last, because most dictations have no name in them.
              YapSensitiveText.scan(transcript).isDisjoint(with: .secrets) else { return transcript }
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
            if let last = words.indices.last {
                let gap = bytes[words[last].range.upperBound..<start]
                words[last].joinsNext = gap.count <= 3 && gap.allSatisfy { $0 == 0x20 } || gap.elementsEqual([UInt8(ascii: "-")])
            }
            let text = isLiteral ? "" : String(decoding: bytes[start..<end].map(CodeTokenBytes.lower), as: UTF8.self)
            words.append(Word(
                range: start..<end, text: text, sound: isLiteral ? [] : YapEditLearnSpelling.sound([text]), isLiteral: isLiteral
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
        guard !words[start].isLiteral, start == 0 || !Self.quoting.contains(words[start - 1].text) else { return nil }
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

    /// Whether the name was said, and not just the words it is made of.
    private mutating func isMeant(_ match: CodeTokenIndex.Match, _ span: Range<Int>, likeness: Double) -> Bool {
        // Nobody says "dot swift" otherwise.
        if match.isVerbal { return true }
        let entry = index.entries[match.entry], said = words[span].map(\.text)
        if hasCue(entry.token, span) { return true }
        let isOrdinary = said.allSatisfy { isCommon($0) }
        if said.count == 1 {
            // One word is only given its capitals back, or put right when it is hardly wrong.
            return !isOrdinary && (likeness == 1 || likeness >= 0.85 && said[0].utf8.count >= 6)
        }
        guard !said.contains(where: Vocabulary.isFunctionWord) else { return false }
        if !isOrdinary { return true }
        // "In use effect" is no English, and "we use effect" is.
        if said[0] == "use" {
            guard said.count == 2, !["case", "cases", "by"].contains(said[1]) else { return false }
            if span.count == words.count { return true }
            return span.lowerBound > 0 && words[span.lowerBound - 1].joinsNext
                && Self.beforeUse.contains(words[span.lowerBound - 1].text)
        }
        guard entry.words.count >= 3, said.count >= 3, !Self.verbs.contains(said[0]) else { return false }
        // What was only heard as something like it has to share most of its words.
        return likeness == 1 || 2 * Set(said).intersection(entry.words).count > said.count
    }

    /// Whether a word right beside it says that it is code.
    private func hasCue(_ token: CodeToken, _ span: Range<Int>) -> Bool {
        func isCue(_ word: String, _ cues: Set<String>) -> Bool {
            cues.contains(word) || word == "file" && token.kind == .file || word == "branch" && token.kind == .branch
        }
        if span.lowerBound > 0, words[span.lowerBound - 1].joinsNext,
           isCue(words[span.lowerBound - 1].text, Self.cuesBefore) { return true }
        return span.upperBound < words.count && words[span.upperBound - 1].joinsNext
            && isCue(words[span.upperBound].text, Self.cuesAfter)
    }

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
    private static let beforeUse: Set<String> = [
        "the", "a", "in", "inside", "our", "your", "this", "with", "call", "calls", "calling", "called", "from",
    ]
    /// "Open the settings window" is something to do, also when there is an `openSettingsWindow`.
    private static let verbs: Set<String> = Set("""
        use get set make open close load save start stop update delete create add remove show hide send fetch handle run
        check find render parse is has can should did will on reset clear select copy move build play pause read write
        validate refresh begin end cancel submit toggle enable disable register request resolve apply launch connect
        disconnect retry merge push pull log sign view edit change choose pick turn put keep let try test print search
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
