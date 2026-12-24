import Foundation

/// The user's own short forms: those they wrote down in Settings, and those Yap learned from what
/// they had written out and kept.
///
/// Only words of the English list are learned, in lowercase: never a name, a number, an address or
/// anything that could be a password. It holds no more than `maximumLearned` of them and
/// `maximumWords` it is still counting.
public struct YapStubBook: Codable, Equatable, Sendable, YapRedactedDebugOutput {
    public struct Stub: Codable, Equatable, Identifiable, Sendable, YapRedactedDebugOutput {
        /// In lowercase.
        public let short: String
        public internal(set) var text: String
        /// The user wrote it down: nothing Yap learns changes it.
        public internal(set) var isOwn: Bool
        /// How often it was written out and kept.
        public internal(set) var uses: Int

        public var id: String { short }
        /// One that was only seen once is not relied on yet.
        public var isSettled: Bool { isOwn || uses >= YapStubBook.usesBeforeSettled }
        public var redactedSummary: String { "YapStub(\(isOwn ? "own" : "learned"), \(uses) uses)" }
    }

    /// Why the user cannot have a stub like this.
    public enum Problem: Error, Equatable, Sendable {
        case shortForm
        case text
        case isAWord
        case full
    }

    public static let maximumOwn = 200
    public static let maximumLearned = 120
    /// Words that are often written in full, and have no short form yet.
    public static let maximumWords = 60
    public static let usesBeforeSettled = 2
    /// Written in full this often, a long word gets a short form.
    static let usesBeforeStub = 3
    static let shortestLongWord = 7
    static let shortRange = 1...8
    static let maximumText = 80
    private static let maximumUses = 999

    /// By short form.
    private var stubs: [String: Stub] = [:]
    private var words: [String: Int] = [:]
    /// The last "Reset Keyboard Dictionary" that was heeded.
    public private(set) var resetGeneration = 0

    public init() {}

    private enum CodingKeys: String, CodingKey { case stubs, words, resetGeneration }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Not tolerated: the next change would be written over what could not be read.
        let list = try c.decodeIfPresent([Stub].self, forKey: .stubs) ?? []
        stubs = Dictionary(list.map { ($0.short, $0) }) { first, _ in first }
        words = try c.decodeIfPresent([String: Int].self, forKey: .words) ?? [:]
        resetGeneration = try c.decodeIfPresent(Int.self, forKey: .resetGeneration) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(stubs.values.sorted { $0.short < $1.short }, forKey: .stubs)
        try c.encode(words, forKey: .words)
        try c.encode(resetGeneration, forKey: .resetGeneration)
    }

    public var redactedSummary: String { "YapStubBook(\(stubs.count) stubs, \(words.count) words)" }

    // MARK: Asking

    /// What the user means by `short`, once that is settled.
    public func text(for short: String) -> String? {
        stubs[short.lowercased()].flatMap { $0.isSettled ? $0.text : nil }
    }

    /// What the user wrote down for `short`.
    func own(_ short: String) -> String? { stubs[short.lowercased()].flatMap { $0.isOwn ? $0.text : nil } }

    public var isEmpty: Bool { stubs.isEmpty && words.isEmpty }
    /// Those the user wrote, by their short form.
    public var own: [Stub] { stubs.values.filter(\.isOwn).sorted { $0.short < $1.short } }
    /// Those Yap learned and goes by, the most used first.
    public var learned: [Stub] {
        stubs.values.filter { !$0.isOwn && $0.isSettled }.sorted { ($1.uses, $0.short) < ($0.uses, $1.short) }
    }

    // MARK: By hand

    /// Writes one down, in the place of what `short` stood for.
    public mutating func set(_ short: String, to text: String) throws {
        let short = Self.trimmed(short).lowercased(), text = Self.trimmed(text)
        guard Self.shortRange.contains(short.count), !short.contains(where: \.isWhitespace),
              short.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "/" }), short.contains(where: \.isLetter)
        else { throw Problem.shortForm }
        guard !text.isEmpty, text.count <= Self.maximumText, !text.contains(where: \.isNewline), text.lowercased() != short
        else { throw Problem.text }
        // "Is" would be written out wherever it stands.
        guard !Self.isWord(short) else { throw Problem.isAWord }
        guard stubs[short]?.isOwn == true || own.count < Self.maximumOwn else { throw Problem.full }
        stubs[short] = Stub(short: short, text: text, isOwn: true, uses: stubs[short]?.uses ?? 0)
        words[text.lowercased()] = nil
    }

    public mutating func remove(_ short: String) { stubs[short.lowercased()] = nil }

    /// What Yap learned goes. What the user wrote stays.
    public mutating func forgetLearned() {
        stubs = stubs.filter(\.value.isOwn)
        words = [:]
    }

    /// "Reset Keyboard Dictionary" was used since: what was learned before it is not to be known.
    public mutating func honorReset(generation: Int) {
        guard generation > resetGeneration else { return }
        resetGeneration = generation
        forgetLearned()
    }

    // MARK: Learning

    /// What an expansion that was kept, or taken back, says about the user.
    public struct Lesson: Equatable, Sendable, YapRedactedDebugOutput {
        public struct Pair: Equatable, Sendable, YapRedactedDebugOutput {
            public var short: String
            public var text: String
            /// The user picked it themselves.
            public var isChosen: Bool
            public var redactedSummary: String { "Pair" }
        }

        public private(set) var pairs: [Pair] = []
        /// Long words that were typed in full.
        public private(set) var written: [String] = []

        public var isEmpty: Bool { pairs.isEmpty && written.isEmpty }
        public var redactedSummary: String { "Lesson(\(pairs.count) pairs, \(written.count) words)" }

        /// - Parameter chosen: the places in `words` where the user picked another word.
        public init(words: [YapSilentDecoding.Word], chosen: Set<Int> = []) {
            for (place, word) in words.enumerated() {
                guard let typed = word.typed else { continue }
                let short = YapShorthandToken(typed).core.lowercased(), text = YapShorthandToken(word.text).core
                guard let plain = YapStubBook.learnable(text) else { continue }
                if short == plain {
                    if plain.count >= YapStubBook.shortestLongWord, !written.contains(plain) { written.append(plain) }
                } else if (2...6).contains(short.count), short.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }), short.count < plain.count,
                          !pairs.contains(where: { $0.short == short }) {
                    pairs.append(Pair(short: short, text: plain, isChosen: chosen.contains(place)))
                }
            }
        }
    }

    /// The expansion stayed in the text.
    public mutating func learn(_ lesson: Lesson) {
        for pair in lesson.pairs {
            // Yap knew that already.
            if !pair.isChosen, YapStubTable.expansions(of: pair.short).first == pair.text, stubs[pair.short] == nil { continue }
            let gain = pair.isChosen ? Self.usesBeforeSettled : 1
            if var stub = stubs[pair.short] {
                if stub.text == pair.text {
                    stub.uses = min(stub.uses + gain, Self.maximumUses)
                } else if !stub.isOwn {
                    stub.uses -= gain
                    if stub.uses <= 0 { stub = Stub(short: pair.short, text: pair.text, isOwn: false, uses: gain) }
                }
                stubs[pair.short] = stub
            } else {
                stubs[pair.short] = Stub(short: pair.short, text: pair.text, isOwn: false, uses: gain)
            }
        }
        for word in lesson.written { countWritten(word) }
        trim()
    }

    /// Delete took the expansion back out: what was learned and used in it was wrong this time.
    public mutating func unlearn(_ lesson: Lesson) {
        for pair in lesson.pairs {
            guard var stub = stubs[pair.short], !stub.isOwn, stub.text == pair.text else { continue }
            stub.uses -= 1
            stubs[pair.short] = stub.uses > 0 ? stub : nil
        }
    }

    private mutating func countWritten(_ word: String) {
        guard !YapStubTable.texts.contains(word), !stubs.values.contains(where: { $0.text == word }) else { return }
        words[word, default: 0] += 1
        guard words[word, default: 0] >= Self.usesBeforeStub, let short = freeShortForm(of: word) else { return }
        words[word] = nil
        stubs[short] = Stub(short: short, text: word, isOwn: false, uses: Self.usesBeforeSettled)
    }

    /// Two letters of the word that stand for nothing else: the first, and a consonant after it.
    private func freeShortForm(of word: String) -> String? {
        guard let first = word.first else { return nil }
        for next in word.dropFirst() where next != first && !"aeiou".contains(next) {
            let short = String([first, next])
            if stubs[short] == nil, !YapStubTable.contains(short), !YapStubTable.keptAsTyped.contains(short),
               !YapStubTable.units.contains(short), !Self.isWord(short) { return short }
        }
        return nil
    }

    private mutating func trim() {
        let learned = stubs.values.filter { !$0.isOwn }
        if learned.count > Self.maximumLearned {
            // Fewest uses first; by name after that, so two copies agree.
            for stub in learned.sorted(by: { ($0.uses, $0.short) < ($1.uses, $1.short) }).prefix(learned.count - Self.maximumLearned) {
                stubs[stub.short] = nil
            }
        }
        if words.count > Self.maximumWords {
            for word in words.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }).prefix(words.count - Self.maximumWords) {
                words[word.key] = nil
            }
        }
    }

    /// The word in lowercase, when it is an everyday one: in the list, and written small there.
    static func learnable(_ word: String) -> String? {
        guard let known = YapSkeletonIndex.english.entry(for: word), !known.word.contains(where: { $0.isUppercase || $0 == "'" }),
              !YapShorthandSafety.isCoarse(known.word) else { return nil }
        return known.word
    }

    /// Whether it is a word that is written like this in full.
    static func isWord(_ text: String) -> Bool {
        if ["a", "i"].contains(text) { return true }
        return !YapStubTable.contains(text) && text.contains { "aeiouy".contains($0) }
            && YapSkeletonIndex.english.entry(for: text) != nil
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Keeps `YapStubBook` in the App Group, in a file that cannot be opened while the iPhone is
/// locked. Unless every saved copy of the settings says that Privacy Lock is off, it is not read,
/// not written and not made.
public struct YapStubStore: Sendable {
    private struct Locked: Error {}

    static let folderName = "Shorthand"

    private let file: YapProtectedJSONFile<YapStubBook>
    private let isPrivacyLocked: @Sendable () -> Bool
    private let resetGeneration: @Sendable () -> Int

    public init(store: YapSharedStore) {
        self.init(
            containerURL: store.containerURL, isPrivacyLocked: { !store.isPrivacyLockConfirmedOff() },
            resetGeneration: { store.loadKeyboardPreferences().dictionaryResetGeneration })
    }

    /// - Parameter isPrivacyLocked: asked again every time.
    init(
        containerURL: URL, protector: YapDrawerProtector = .disk, isPrivacyLocked: @escaping @Sendable () -> Bool,
        resetGeneration: @escaping @Sendable () -> Int = { 0 }
    ) {
        file = YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: Self.folderName, protector: protector, isExcludedFromBackup: true),
            name: "stubs.json", maximumBytes: 256 * 1_024)
        self.isPrivacyLocked = isPrivacyLocked
        self.resetGeneration = resetGeneration
    }

    var fileURL: URL { file.url }

    /// Whether the user's stubs may be read and changed just now.
    public var isOpen: Bool { !isPrivacyLocked() }

    /// `nil` with Privacy Lock on, and when they cannot be read. Empty before there are any.
    public func load() -> YapStubBook? {
        guard !isPrivacyLocked() else { return nil }
        do {
            var book = try file.load() ?? YapStubBook()
            let known = book.resetGeneration
            book.honorReset(generation: resetGeneration())
            // What the reset is about goes from the disk as well, and not only from here.
            if book.resetGeneration != known, !book.isEmpty || known > 0 { book = try change { _ in } ?? book }
            return isPrivacyLocked() ? nil : book
        } catch {
            return nil
        }
    }

    /// Reads, changes and writes in one step. `nil`, with nothing done, under Privacy Lock.
    ///
    /// Throws a `YapDrawerStorageError` when it was not kept, and what `change` throws.
    @discardableResult
    public func change(_ change: (inout YapStubBook) throws -> Void) throws -> YapStubBook? {
        guard !isPrivacyLocked() else { return nil }
        do {
            return try file.update(default: YapStubBook()) { book in
                // Again, for one that was turned on while this waited for its turn.
                guard !isPrivacyLocked() else { throw Locked() }
                book.honorReset(generation: resetGeneration())
                try change(&book)
            }
        } catch is Locked {
            return nil
        }
    }

    /// Everything Yap learned goes, also from a file that cannot be read and with Privacy Lock on.
    public func forgetLearned() throws { try file.reset { $0.forgetLearned() } }

    /// Every stub goes, the user's own as well.
    public func clear() throws { try file.reset { $0 = YapStubBook() } }
}
