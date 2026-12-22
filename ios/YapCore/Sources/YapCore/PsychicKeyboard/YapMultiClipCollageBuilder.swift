import Foundation

// Quote Collage: tap several clips and Heard lines in the order they should appear, and
// paste them as one. Secrets never get in, and nothing comes out into a password field.

/// One thing that can go into a collage.
public struct YapCollageItem: Identifiable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Origin: String, Equatable, Sendable {
        case clipboard, heard
    }

    public var id: UUID
    public var text: String
    public var origin: Origin
    /// Who said it, for a Heard line.
    public var speaker: String?
    /// Where it was copied from, for a clip.
    public var source: String?
    /// The app that copied it marked it as secret (`org.nspasteboard.ConcealedType`).
    public var isConcealed: Bool

    public init(
        id: UUID = UUID(),
        text: String,
        origin: Origin,
        speaker: String? = nil,
        source: String? = nil,
        isConcealed: Bool = false
    ) {
        self.id = id
        self.text = text
        self.origin = origin
        self.speaker = speaker
        self.source = source
        self.isConcealed = isConcealed
    }

    /// The longest text a collage takes, in UTF-8 bytes. Nothing longer is read at all, so
    /// a huge clip costs neither time nor memory.
    public static let maximumBytes = 16 * 1_024

    public var isTooLong: Bool { Self.exceeds(Self.maximumBytes, text) }

    /// Takes the same time for any length. A Swift string knows its bytes; one that came from
    /// the pasteboard knows its UTF-16 length, and has at least that many bytes.
    static func exceeds(_ limit: Int, _ text: String) -> Bool {
        if !text.isContiguousUTF8, text.utf16.count > limit { return true }
        return text.utf8.count > limit
    }

    /// Marked as secret, or plainly one: iOS does not always pass the mark on. A clip that is
    /// too long to check counts as one.
    public var isSecret: Bool {
        isConcealed || Self.looksSecret(text)
    }

    /// Never the text: this may end up in a log.
    public var description: String { "YapCollageItem(\(origin.rawValue), \(text.utf8.count) bytes)" }
    public var debugDescription: String { description }

    private static let knownSecrets = YapPsychicPattern(
        #"-----BEGIN [A-Z ]*PRIVATE KEY|\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_\w{20,}|glpat-[\w-]{16,}|npm_[A-Za-z0-9]{30,}|sk-[\w-]{16,}|[sr]k_(?:live|test)_\w{16,}|(?:AKIA|ASIA)[A-Z0-9]{16}|xox[abposr]-[\w-]{10,}|AIza[\w-]{30,}|eyJ[\w-]{8,}\.[\w-]{8,}\.[\w-]*)"#,
        caseSensitive: true
    )
    /// "https://me:…@host", and a Bearer token without its header. A long run of plain
    /// letters is one too; "bearer of authentication-related news" has none.
    private static let unlabelledSecrets = YapPsychicPattern(
        #"\bbearer\s+(?:(?=\S*\d)[\w.~+/\-]{16,}|\w{22,})|://[^\s/:@]+:[^\s/@]+@"#
    )
    private static let passwordLabel = #"(?:password|passwd|passcode|passphrase|(?<![a-z])pwd)"#
    private static let keyLabel =
        #"(?:(?:api|access|secret|private|signing|encryption)[ _\-]?key|(?:access|auth|api|refresh|bearer|session|id)[ _\-]?token|client[ _\-]?secret|(?<![a-z])token)"#
    /// "Password:", "DB_PASSWORD=", "\"api_key\": \"", "Password for the wifi:", and the word
    /// after it. Any value of six characters counts: many passwords are plain words.
    private static let labelledSecrets = YapPsychicPattern(
        "(?:\(passwordLabel)(?: (?:for|to|of) [^\\n:=]{1,40}| ?\\([^)\\n]{1,40}\\))?|\(keyLabel)"
            + #"|(?<![a-z])(?:secret|cookie|session[ _\-]?(?:id|key))|(?<![a-z])authorization)(?: ?\d{1,2})?\\?["'”’*_`]{0,3}[ \t]*(?:=>|:=|[:=：])[ \t*_]*(?:\r?\n[ \t]*)?"#
            + #"(?:(?:bearer|basic|digest|token|now|changed to|set to)[ \t]+)?\\?["'“‘`]?([^\s"'“”‘’`,=}\])]\S{5,})"#
    )
    /// Words with spaces between them: "Passphrase: my dog is spot", and anything in quotes.
    private static let labelledPhrases = YapPsychicPattern(
        #"\b(?:pass ?phrase|(?:seed|recovery|secret) phrase)["'*]{0,2}[ \t]*[:=][ \t]*["'“]?(\w[^\n]{5,})"#
            + "|\(passwordLabel)[\"'*]{0,2}[ \\t]*[:=][ \\t]*[\"“]([^\"”\\n]{6,})[\"”]"
    )
    /// "The password is …". A sentence goes on like that too, so the word has to look like a
    /// password or be the last one, and not describe it.
    private static let statedSecrets = YapPsychicPattern(
        "(?:\(passwordLabel)|\(keyLabel))" + #"\s+is(?:\s+(?:now|still|currently|set to|changed to))?\s+["'“‘`]?([^\s"'“”‘’`,]{6,})["'”’`]?([ \t]+\w)?"#
    )
    /// Code that passes a key on without showing it: "token: ticket.token)", "token = makeToken()",
    /// "(token: userToken)", "$API_TOKEN". Not for passwords: "monkey" ends in "key".
    private static let reference = YapPsychicPattern(
        #"^(?:[A-Za-z_]\w*[?!]?\.)+\w*(?:[tT]oken|[kK]ey|[sS]ecret|[cC]ookie|[sS]ession|I[dD]|id)[?!,;)]*$|^[a-z]+(?:[A-Z][a-z]+)*(?:Token|Key|Secret|Cookie|Session|I[dD])[?!]*[,)][,;)]*$|^[A-Za-z_][A-Za-z_.]*\((?:\w+:|\S*\))?[,;)]*$|^\$\{?[A-Z_]+$|^\\\("#,
        caseSensitive: true
    )
    private static let passwordWord = YapPsychicPattern("^\(passwordLabel)")
    /// What people write after a label when they do not give the secret away.
    private static let notValues: Set<String> = Set("""
        required optional expired incorrect invalid missing changed updated hidden forgotten protected unknown disabled
        enabled removed deleted revoked redacted pending unchanged default minimum maximum please should always string
        string? boolean number undefined optional<string>
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    /// And after "the password is", where a sentence may go on.
    private static let descriptions: Set<String> = Set("""
        correct private public secret shared strong unique random secure simple different visible important necessary
        useless wrong stored somewhere case-sensitive case-insensitive short-lived long-lived auto-generated auto-filled
        one-time read-only write-only
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// The passwords iPhone makes up: "hubkiq-Pozsy5-tifxon".
    private static let keychainPassword = YapPsychicPattern(
        #"(?<![\w\-])(?=[\w\-]*[A-Z])(?=[\w\-]*[a-z])(?=[\w\-]*\d)[A-Za-z0-9]{6}-[A-Za-z0-9]{6}-[A-Za-z0-9]{6}(?![\w\-])"#,
        caseSensitive: true
    )
    private static let linkOrPath = YapPsychicPattern(
        #"^(?:[a-z][a-z0-9+.\-]*://|www\.|[~.]?/)|^[^@\s]+@[^@\s]+\.[a-z]+$|^[\w.+\-]+(?:/[\w.+\-]+)+\.[a-z]{1,6}$"#
    )
    /// A link inside a word, as in "[Docs](https://…)", and type names that hold a digit.
    private static let notPassword = YapPsychicPattern(#"[a-z][a-z0-9+.\-]{0,20}://\S*|\bU?Int(?:8|16|32|64)\b|\bFloat(?:16|32|64)\b"#)
    /// "XCTAssertNil(old[0].isSelf)", "{"version":1,…"
    private static let code = YapPsychicPattern(#"^[!#.]*[a-z_][\w.]*(?:\(\S*\)|\[\w*\])|^[{\[]+\\?"\w+\\?":"#)
    private static let tag = YapPsychicPattern(#"^[#@][a-z]\w*$"#)
    private static let wordInside = YapPsychicPattern(#"\p{Lu}\p{Ll}{2,}|\p{Ll}{3,}"#, caseSensitive: true)
    /// What a sentence or Markdown puts around a word.
    private static let wrapping = CharacterSet(charactersIn: "\"'“”‘’`()[]{}<>,.;:!?…*_~")

    /// A key or token in a known format, or a generated password anywhere in the text: on a
    /// line of its own, or between other words.
    static func looksSecret(_ text: String) -> Bool {
        // Before anything reads the text.
        if exceeds(maximumBytes, text) { return true }
        if knownSecrets.matches(text) || unlabelledSecrets.matches(text) || keychainPassword.matches(text) || isLabelled(text) {
            return true
        }
        return text.split(whereSeparator: \.isNewline).contains { line in
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            return words.contains { looksGenerated($0, isAlone: words.count == 1) }
        }
    }

    private static func isLabelled(_ text: String) -> Bool {
        func gives(_ value: String) -> Bool {
            // "••••••••"
            if value.allSatisfy({ "•*.…_-?".contains($0) }) { return false }
            let first = value.prefix { !$0.isWhitespace }.trimmingCharacters(in: wrapping).lowercased()
            return !notValues.contains(first)
        }
        for match in labelledSecrets.all(in: text) {
            guard let value = match[1], gives(value) else { continue }
            // The comma or bracket after a value in code is not part of it.
            let bare = value.trimmingCharacters(in: CharacterSet(charactersIn: ",;)"))
            if passwordWord.matches(String(text[match.range])) || bare.count >= 6 && !reference.matches(value) { return true }
        }
        if labelledPhrases.all(in: text).contains(where: { gives($0[1] ?? $0[2] ?? "") }) { return true }
        return statedSecrets.all(in: text).contains { match in
            guard let value = match[1], gives(value) else { return false }
            let bare = value.trimmingCharacters(in: wrapping)
            let isPlainWord = bare.dropFirst().allSatisfy { $0.isLowercase || $0 == "-" } && bare.filter { $0 == "-" }.count < 2
            if !isPlainWord { return true }
            // "Is rejected.", "is loading.", "is unavailable."
            let describes = descriptions.contains(bare.lowercased())
                || ["ed", "ing", "able", "ible"].contains(where: bare.lowercased().hasSuffix)
            let endsThere = match[2] == nil || value.last.map(".!?;".contains) == true
            return endsThere && !describes
        }
    }

    /// Alone on its line, any word of 12 to 128 characters that mixes capitals, small
    /// letters, digits and symbols counts. Among other words it has to look random too:
    /// "#LaunchDay2026" and "items[0].userName" mix them as well.
    private static func looksGenerated(_ word: String, isAlone: Bool) -> Bool {
        // Past that it is data, and looking for links in it would be slow.
        guard (12...2_048).contains(word.count) else { return false }
        let bare = word.trimmingCharacters(in: wrapping)
        guard !linkOrPath.matches(bare) else { return false }
        var rest = word
        for match in notPassword.all(in: word).reversed() { rest.removeSubrange(match.range) }
        guard mixesEverything(rest) else { return false }
        if isAlone, !tag.matches(rest), !code.matches(rest) { return true }
        // The "!" of "iPhone17ProMax!" belongs to the sentence, unless the rest is noise.
        let core = rest.trimmingCharacters(in: wrapping)
        return isRandom(rest) || mixesEverything(core) && isRandom(core)
    }

    private static func mixesEverything(_ word: String) -> Bool {
        (12...128).contains(word.count)
            && word.contains(where: \.isUppercase)
            && word.contains(where: \.isLowercase)
            && word.contains(where: \.isNumber)
            && word.contains { "!@#$%^&*+=?~|<>{}[]".contains($0) }
    }

    /// Hardly any of it reads as words, and the kind of character keeps changing.
    private static func isRandom(_ word: String) -> Bool {
        // "sqr" and "vvvp" are not words.
        let inWords = wordInside.all(in: word).map { word[$0.range] }
            .filter { $0.contains { "aeiouyAEIOUY".contains($0) } }
            .reduce(0) { $0 + $1.count }
        guard Double(inWords) <= Double(word.count) * 0.4 else { return false }
        let kinds = word.map { $0.isUppercase ? 0 : $0.isLowercase ? 1 : $0.isNumber ? 2 : 3 }
        let changes = zip(kinds, kinds.dropFirst()).filter { $0 != $1 }.count
        return Double(changes) >= Double(kinds.count - 1) * 0.4
    }
}

public enum YapCollageStyle: String, CaseIterable, Equatable, Sendable {
    case paragraphs, bullets, numbered, inlineSpace
}

/// Which items are picked, and in what order.
public struct YapMultiClipCollageBuilder: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumItems = 8
    /// All picked items together, in UTF-8 bytes. It bounds the paste and the checks before it.
    public static let maximumTotalBytes = 48 * 1_024

    public enum Block: String, Equatable, Sendable {
        case secureField, privacyLock, secretItem, emptyItem, full
        /// Longer than `YapCollageItem.maximumBytes`, or too much with what is already picked.
        case tooLong
        /// Picking has not been started.
        case notSelecting
    }

    public enum ToggleResult: Equatable, Sendable {
        /// Picked; the number for its badge, from 1.
        case selected(Int)
        case deselected
        case blocked(Block)
    }

    public private(set) var isSelecting = false
    /// In the order they were tapped.
    public private(set) var items: [YapCollageItem] = []

    public init() {}

    public var count: Int { items.count }
    public var isFull: Bool { items.count >= Self.maximumItems }

    /// Never the clips: this may end up in a log.
    public var description: String { "YapMultiClipCollageBuilder(\(items.count) items)" }
    public var debugDescription: String { description }

    /// Starts picking. Returns why not, if it cannot.
    @discardableResult
    public mutating func begin(context: YapPsychicFieldContext) -> Block? {
        cancel()
        if let block = Self.block(for: context) { return block }
        isSelecting = true
        return nil
    }

    public mutating func cancel() {
        isSelecting = false
        items.removeAll()
    }

    /// Picks an item, or puts it back. The ones after it move up.
    public mutating func toggle(_ item: YapCollageItem, context: YapPsychicFieldContext) -> ToggleResult {
        if let block = Self.block(for: context) {
            cancel()
            return .blocked(block)
        }
        guard isSelecting else { return .blocked(.notSelecting) }
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items.remove(at: index)
            return .deselected
        }
        guard !item.isConcealed else { return .blocked(.secretItem) }
        guard !item.isTooLong else { return .blocked(.tooLong) }
        guard !item.isSecret else { return .blocked(.secretItem) }
        guard !Self.lines(of: item).isEmpty else { return .blocked(.emptyItem) }
        guard !isFull else { return .blocked(.full) }
        guard Self.fitting(items + [item]).count > items.count else { return .blocked(.tooLong) }
        items.append(item)
        return .selected(items.count)
    }

    /// The number on an item's badge, from 1. `nil` when it is not picked.
    public func selectionIndex(of id: UUID) -> Int? {
        items.firstIndex { $0.id == id }.map { $0 + 1 }
    }

    /// Drops picked items that are no longer in the list: deleted, or expired.
    public mutating func retain(_ availableIDs: Set<UUID>) {
        items.removeAll { !availableIDs.contains($0.id) }
    }

    /// The cursor went to another field, or Privacy Lock changed.
    public mutating func contextDidChange(_ context: YapPsychicFieldContext) {
        if Self.block(for: context) != nil { cancel() }
    }

    /// The text to paste, or `nil` when there is nothing or it may not go in this field.
    /// Checked again here: the field can change between the last tap and the paste.
    public func pasteText(style: YapCollageStyle, context: YapPsychicFieldContext) -> String? {
        guard isSelecting, Self.block(for: context) == nil else { return nil }
        let text = Self.join(items, style: style)
        return text.isEmpty ? nil : text
    }

    private static func block(for context: YapPsychicFieldContext) -> Block? {
        if context.isSecureTextEntry { return .secureField }
        return context.allowsCollage ? nil : .privacyLock
    }

    // MARK: Joining

    /// The items from the first on that stay within the limits together.
    private static func fitting(_ items: [YapCollageItem]) -> ArraySlice<YapCollageItem> {
        var total = 0
        return items.prefix(maximumItems).prefix { item in
            guard !item.isTooLong else { return false }
            total += item.text.utf8.count
            return total <= maximumTotalBytes
        }
    }

    /// Secret and oversized items are left out here as well, whoever calls this.
    static func join(_ items: [YapCollageItem], style: YapCollageStyle) -> String {
        let blocks = fitting(items.filter { !$0.isConcealed && !$0.isTooLong }).filter { !$0.isSecret }.map(lines(of:)).filter { !$0.isEmpty }
        switch style {
        case .paragraphs:
            return blocks.map { $0.joined(separator: "\n") }.joined(separator: "\n\n")
        case .bullets:
            return blocks.map { list($0, marker: "• ") }.joined(separator: "\n")
        case .numbered:
            return blocks.enumerated().map { list($1, marker: "\($0 + 1). ") }.joined(separator: "\n")
        case .inlineSpace:
            return blocks.flatMap { $0 }
                .flatMap { $0.split(whereSeparator: \.isWhitespace) }
                .joined(separator: " ")
        }
    }

    private static let listMarker = YapPsychicPattern(#"^\s*(?:[•◦▪*\-–]|\d{1,2}[.)])\s+"#)

    private static func list(_ lines: [String], marker: String) -> String {
        var lines = lines.filter { !$0.isEmpty }
        // A clip that is itself one list entry keeps its words, not its old marker.
        if lines.count == 1, let old = listMarker.first(in: lines[0]) {
            lines[0].removeSubrange(old.range)
        }
        lines[0] = String(lines[0].drop(while: \.isWhitespace))
        let indent = String(repeating: " ", count: marker.count)
        return marker + lines.joined(separator: "\n" + indent)
    }

    /// The item's lines with its attribution in front, no space at the end of any of them
    /// and no blank ones at either end. Indentation is kept: it may be code.
    private static func lines(of item: YapCollageItem) -> [String] {
        var lines = item.text
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { line -> String in
                var line = line
                while line.last?.isWhitespace == true { line.removeLast() }
                return String(line)
            }
        while lines.last?.isEmpty == true { lines.removeLast() }
        while lines.first?.isEmpty == true { lines.removeFirst() }
        guard !lines.isEmpty, let name = attribution(of: item) else { return lines }
        let first = lines[0].drop(while: \.isWhitespace)
        if first.lowercased().hasPrefix(name.lowercased() + ":") { return lines }
        lines[0] = "\(name): \(first)"
        return lines
    }

    private static func attribution(of item: YapCollageItem) -> String? {
        for (label, isSpeaker) in [(item.speaker, true), (item.source, false)] {
            // A name, not a second way in for a long text.
            let name = String((label ?? "").unicodeScalars.prefix(80))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: ": "))
            guard !name.isEmpty else { continue }
            // Yap calls the owner "You". Whoever reads the paste would take that as them.
            return isSpeaker && name.lowercased() == "you" ? "Me" : name
        }
        return nil
    }
}
