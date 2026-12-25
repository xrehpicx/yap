import Foundation

// The emoji drawer's data: what there is, by category, and how it is found. All of it is on
// this device; nothing here reads or writes a file. What the user picks is kept by
// `YapEmojiRecentsStore`.

// MARK: - Categories

/// The tabs of the emoji drawer, in order.
public enum YapEmojiCategory: String, CaseIterable, Codable, Identifiable, Sendable {
    /// What the user picked last. Not part of the catalog: see `YapEmojiRecents`.
    case recents
    case smileys
    case people
    case animals
    case food
    case activities
    case travel
    case objects
    case symbols
    case flags

    public var id: String { rawValue }

    /// The ones the catalog itself fills: all but `recents`.
    public static let catalogCases: [YapEmojiCategory] = allCases.filter { $0 != .recents }

    public var title: String {
        switch self {
        case .recents: return "Recent"
        case .smileys: return "Smileys & Emotion"
        case .people: return "People & Gestures"
        case .animals: return "Animals & Nature"
        case .food: return "Food & Drink"
        case .activities: return "Activities"
        case .travel: return "Travel & Places"
        case .objects: return "Objects"
        case .symbols: return "Symbols"
        case .flags: return "Flags"
        }
    }

    /// A filled SF Symbol for the native iOS-style category bar.
    public var filledSymbolName: String {
        switch self {
        case .recents: return "clock.fill"
        case .smileys: return "face.smiling.fill"
        case .people: return "hand.wave.fill"
        case .animals: return "pawprint.fill"
        case .food: return "fork.knife"
        case .activities: return "soccerball"
        case .travel: return "car.fill"
        case .objects: return "lightbulb.fill"
        case .symbols: return "heart.fill"
        case .flags: return "flag.fill"
        }
    }

    /// An SF Symbol for the tab.
    public var symbolName: String {
        switch self {
        case .recents: return "clock"
        case .smileys: return "face.smiling"
        case .people: return "hand.wave"
        case .animals: return "pawprint"
        case .food: return "fork.knife"
        case .activities: return "soccerball"
        case .travel: return "car"
        case .objects: return "lightbulb"
        case .symbols: return "heart"
        case .flags: return "flag"
        }
    }

    fileprivate var data: String {
        switch self {
        case .recents: return ""
        case .smileys: return YapEmojiCatalogData.smileys
        case .people: return YapEmojiCatalogData.people
        case .animals: return YapEmojiCatalogData.animals
        case .food: return YapEmojiCatalogData.food
        case .activities: return YapEmojiCatalogData.activities
        case .travel: return YapEmojiCatalogData.travel
        case .objects: return YapEmojiCatalogData.objects
        case .symbols: return YapEmojiCatalogData.symbols
        case .flags: return YapEmojiCatalogData.flags
        }
    }
}

// MARK: - Skin Tone

public enum YapEmojiSkinTone: String, CaseIterable, Codable, Identifiable, Sendable {
    /// The yellow an emoji has when no tone is asked for.
    case standard
    case light
    case mediumLight
    case medium
    case mediumDark
    case dark

    public var id: String { rawValue }

    /// The Fitzpatrick modifier that follows the person or hand. `nil` for `standard`.
    public var modifier: Unicode.Scalar? {
        switch self {
        case .standard: return nil
        case .light: return "\u{1F3FB}"
        case .mediumLight: return "\u{1F3FC}"
        case .medium: return "\u{1F3FD}"
        case .mediumDark: return "\u{1F3FE}"
        case .dark: return "\u{1F3FF}"
        }
    }

    public var title: String {
        switch self {
        case .standard: return "Standard"
        case .light: return "Light"
        case .mediumLight: return "Medium-Light"
        case .medium: return "Medium"
        case .mediumDark: return "Medium-Dark"
        case .dark: return "Dark"
        }
    }

    static func isModifier(_ scalar: Unicode.Scalar) -> Bool {
        (0x1F3FB...0x1F3FF).contains(scalar.value)
    }
}

// MARK: - Emoji

public struct YapEmoji: Identifiable, Hashable, Sendable {
    /// The emoji itself, without a skin tone.
    public let character: String
    /// "Thumbs up". Read out by VoiceOver, and shown over the emoji while it is held.
    public let name: String
    public let category: YapEmojiCategory
    public let supportsSkinTones: Bool
    /// Other words it is found by.
    public let aliases: [String]

    public var id: String { character }

    /// `:thumbs_up:`.
    public var shortname: String {
        let words = YapSearchText.fold(name).split(separator: " ")
        return ":" + words.joined(separator: "_") + ":"
    }

    /// The emoji in a skin tone. One that takes none, a family or a dog, comes back as it
    /// is. Where there are several people or hands, each gets the tone.
    public func applying(_ tone: YapEmojiSkinTone) -> String {
        guard supportsSkinTones, let modifier = tone.modifier else { return character }
        var scalars = String.UnicodeScalarView()
        var followsModifier = false
        for scalar in character.unicodeScalars {
            // "Draw this as an emoji" is said by the tone already, and would part the two.
            if followsModifier, scalar.value == 0xFE0F {
                followsModifier = false
                continue
            }
            scalars.append(scalar)
            followsModifier = scalar.properties.isEmojiModifierBase
            if followsModifier { scalars.append(modifier) }
        }
        return String(scalars)
    }

    /// What a long press offers: the standard one, then the five tones. Only itself for an
    /// emoji that takes none.
    public var skinToneVariants: [String] {
        supportsSkinTones ? YapEmojiSkinTone.allCases.map(applying) : [character]
    }
}

// MARK: - Search Text

/// How names, aliases and what the user types are made comparable.
enum YapSearchText {
    /// Lowercased, without accents or punctuation, one space between words. `heart-eyes`,
    /// `:heart_eyes:` and `Heart Eyes` are all `heart eyes`. `+1`, `-1`, `#` and `*` stay.
    static func fold(_ text: String) -> String {
        let plain = text.utf8.allSatisfy { $0 < 0x80 }
            ? text
            : text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(plain.utf8.count)
        let source = Array(plain.utf8)
        var pendingSpace = false
        var index = 0
        while index < source.count {
            let byte = source[index]
            index += 1
            var kept: UInt8?
            switch byte {
            case 0x41...0x5A: kept = byte + 0x20
            case 0x61...0x7A, 0x30...0x39, 0x23, 0x2A, 0x2B: kept = byte
            case 0x2D where index < source.count && (0x30...0x39).contains(source[index])
                && (bytes.isEmpty || pendingSpace):
                kept = byte
            case 0x27, 0x2E:
                // An apostrophe or a full stop is inside a word: "o'clock", "U.S.".
                continue
            case 0xE2 where index + 1 < source.count && source[index] == 0x80
                && (0x98...0x9D).contains(source[index + 1]):
                // ‘ ’ “ ”, the same.
                index += 2
                continue
            case 0x80...: kept = byte
            default: break
            }
            guard let kept else {
                pendingSpace = !bytes.isEmpty
                continue
            }
            if pendingSpace {
                bytes.append(0x20)
                pendingSpace = false
            }
            bytes.append(kept)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Many short texts, each made of phrases, in one run of bytes that is searched whole.
///
/// `memmem` goes through all of the emoji's names and aliases in a few microseconds, where
/// asking 1,870 strings one at a time takes milliseconds.
struct YapPhraseIndex: Sendable {
    private static let phraseMark: UInt8 = 1
    private static let endMark: UInt8 = 0
    private static let space: UInt8 = 0x20
    private static let rankCount: UInt8 = 6
    /// Worse than any rank.
    private static let none: UInt8 = .max

    private var bytes: [UInt8] = []
    /// Where each entry starts, and one past the last.
    private var starts: [Int] = [0]
    /// Where each entry's names end and its other phrases begin.
    private var nameEnds: [Int] = []

    var count: Int { starts.count - 1 }

    /// Adds an entry: what it is called, and what else it is found by. Both are folded
    /// already.
    mutating func append(names: [String], others: [String]) {
        append(names)
        nameEnds.append(bytes.count)
        append(others)
        bytes.append(Self.endMark)
        starts.append(bytes.count)
    }

    private mutating func append(_ phrases: [String]) {
        for phrase in phrases where !phrase.isEmpty {
            bytes.append(Self.phraseMark)
            bytes.append(contentsOf: phrase.utf8)
        }
    }

    /// The entries `query` finds, best first, and in the order they were added where two
    /// are as good: the whole of one of its names, the whole of another phrase, a whole word, the start of a phrase, the
    /// start of a word, then anywhere. Every word of the query has to be found. A query of one letter
    /// only finds the start of a word.
    ///
    /// - Parameter first: entries that go before others as good as they are, by their place
    ///   among themselves.
    func matches(_ query: String, limit: Int, first: [Int: Int] = [:]) -> [Int] {
        guard limit > 0, count > 0 else { return [] }
        // Longer than any name: nothing can match, and nothing long is worth folding.
        let folded = YapSearchText.fold(String(query.prefix(64)))
        guard !folded.isEmpty else { return [] }
        let words = folded.split(separator: " ").map { Array($0.utf8) }

        var ranks = ranks(of: Array(folded.utf8))
        if words.count > 1 {
            var apart = self.ranks(of: words[0])
            for word in words.dropFirst() {
                let found = self.ranks(of: word)
                var entry = 0
                while entry < apart.count {
                    if apart[entry] != Self.none { apart[entry] = max(apart[entry], found[entry]) }
                    entry += 1
                }
            }
            // The words apart come after the words together.
            var entry = 0
            while entry < apart.count {
                if apart[entry] != Self.none { ranks[entry] = min(ranks[entry], apart[entry] + Self.rankCount) }
                entry += 1
            }
        }

        // `while` and not `for`: this is asked for on every key, and a debug build is slow
        // at the other.
        var buckets = [[Int]](repeating: [], count: 2 * Int(Self.rankCount))
        var entry = 0
        while entry < ranks.count {
            let rank = ranks[entry]
            if rank != Self.none { buckets[Int(rank)].append(entry) }
            entry += 1
        }
        if !first.isEmpty {
            buckets = buckets.map { bucket in
                let preferred = bucket.filter { first[$0] != nil }.sorted { first[$0, default: 0] < first[$1, default: 0] }
                return preferred.isEmpty ? bucket : preferred + bucket.filter { first[$0] == nil }
            }
        }
        return Array(buckets.joined().prefix(limit))
    }

    private func ranks(of word: [UInt8]) -> [UInt8] {
        var ranks = [UInt8](repeating: Self.none, count: count)
        if word.count == 1 {
            scan(for: [Self.phraseMark] + word, wordOffset: 1, into: &ranks)
            scan(for: [Self.space] + word, wordOffset: 1, into: &ranks)
        } else {
            scan(for: word, wordOffset: 0, into: &ranks)
        }
        return ranks
    }

    private func scan(for pattern: [UInt8], wordOffset: Int, into ranks: inout [UInt8]) {
        bytes.withUnsafeBytes { haystack in
            pattern.withUnsafeBytes { needle in
                guard let base = haystack.baseAddress, let wanted = needle.baseAddress else { return }
                var entry = 0
                var position = 0
                while position < haystack.count,
                      let hit = memmem(base + position, haystack.count - position, wanted, needle.count) {
                    let offset = base.distance(to: UnsafeRawPointer(hit))
                    while starts[entry + 1] <= offset { entry += 1 }
                    // A phrase mark is before every phrase and an end mark after the last,
                    // so there is a byte on either side.
                    let before = haystack[offset + wordOffset - 1]
                    let after = haystack[offset + needle.count]
                    let startsPhrase = before == Self.phraseMark
                    let endsPhrase = after == Self.phraseMark || after == Self.endMark
                    let rank: UInt8
                    if startsPhrase, endsPhrase {
                        rank = offset < nameEnds[entry] ? 0 : 1
                    } else if startsPhrase || before == Self.space {
                        rank = endsPhrase || after == Self.space ? 2 : (startsPhrase ? 3 : 4)
                    } else {
                        rank = 5
                    }
                    if rank < ranks[entry] { ranks[entry] = rank }
                    position = offset + 1
                }
            }
        }
    }
}

// MARK: - Catalog

/// Every emoji there is, and the search over them.
///
/// Made on first use of `shared`, in a few milliseconds. `warmUp()` does that ahead of the
/// drawer opening, off the main thread.
public final class YapEmojiCatalog: Sendable {
    public static let shared = YapEmojiCatalog()

    /// How many results a search gives unless asked for another number.
    public static let defaultSearchLimit = 60

    /// In the drawer's order: category after category.
    public let all: [YapEmoji]
    private let ranges: [YapEmojiCategory: Range<Int>]
    private let positions: [String: Int]
    private let index: YapPhraseIndex

    init() {
        var all: [YapEmoji] = []
        all.reserveCapacity(1_900)
        var ranges: [YapEmojiCategory: Range<Int>] = [:]
        var index = YapPhraseIndex()
        for category in YapEmojiCategory.catalogCases {
            let first = all.count
            for line in category.data.split(separator: "\n") {
                let fields = line.split(separator: "|", omittingEmptySubsequences: false)
                guard fields.count == 5 else { continue }
                let words = fields[3].split(separator: ",").map(String.init)
                let others = fields[4].split(separator: ",").map(String.init)
                let emoji = YapEmoji(
                    character: String(fields[0]),
                    name: String(fields[2]),
                    category: category,
                    supportsSkinTones: fields[1] == "t",
                    aliases: words + others
                )
                all.append(emoji)
                index.append(names: ([emoji.name] + words).map(YapSearchText.fold), others: others.map(YapSearchText.fold))
            }
            ranges[category] = first..<all.count
        }
        self.all = all
        self.ranges = ranges
        self.index = index
        var positions: [String: Int] = Dictionary(minimumCapacity: all.count)
        for (position, emoji) in all.enumerated() {
            positions[Self.key(emoji.character)] = position
        }
        self.positions = positions
    }

    /// Makes the catalog now, on the thread this is called from.
    public static func warmUp() {
        _ = shared.all.count
    }

    /// The emoji of a tab. For `.recents` those of `recents`, as they were picked last.
    public func emoji(in category: YapEmojiCategory, recents: YapEmojiRecents = YapEmojiRecents()) -> [YapEmoji] {
        if category == .recents {
            return recents.recent.compactMap { emoji(for: $0) }
        }
        return ranges[category].map { Array(all[$0]) } ?? []
    }

    /// How many a tab of the catalog's own has, and one of them by its place there: a grid with
    /// every emoji in it asks for the ones on screen, and copies none of the rest.
    public func count(in category: YapEmojiCategory) -> Int { ranges[category]?.count ?? 0 }

    public func emoji(at place: Int, in category: YapEmojiCategory) -> YapEmoji? {
        guard let range = ranges[category], place >= 0, place < range.count else { return nil }
        return all[range.lowerBound + place]
    }

    /// The entry for an emoji as it was typed: in any skin tone, and with or without the
    /// mark that asks for the emoji and not the text form.
    public func emoji(for text: String) -> YapEmoji? {
        positions[Self.key(text)].map { all[$0] }
    }

    /// What `query` finds, best first: `YapPhraseIndex.matches`. Shortnames work with their
    /// colons and underscores, and an emoji finds itself. An empty query finds nothing.
    ///
    /// - Parameter recents: what was picked last, the latest first: those go before others that
    ///   are found as well as they are.
    public func search(
        _ query: String, recents: [String] = [], limit: Int = YapEmojiCatalog.defaultSearchLimit
    ) -> [YapEmoji] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = emoji(for: trimmed) { return [exact] }
        var first: [Int: Int] = [:]
        for (place, text) in recents.enumerated() {
            if let position = positions[Self.key(text)], first[position] == nil { first[position] = place }
        }
        return index.matches(trimmed, limit: limit, first: first).map { all[$0] }
    }

    /// An emoji without its skin tones and variation selectors.
    private static func key(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where scalar.value != 0xFE0F && !YapEmojiSkinTone.isModifier(scalar) {
            scalars.append(scalar)
        }
        return String(scalars)
    }
}

// MARK: - Recents

/// The emoji the user picked, and the skin tones they pick them in.
public struct YapEmojiRecents: Codable, Equatable, Sendable {
    /// As many as the Recent section has room for.
    public static let limit = YapEmojiShelf.limit
    /// How many emoji keep a tone of their own.
    public static let maxEmojiSkinTones = 128

    public struct Entry: Codable, Equatable, Sendable {
        /// As it was typed, skin tone and all.
        public var character: String
        public var count: Int
        public var lastUsedAt: Date
    }

    /// Newest first.
    public private(set) var entries: [Entry]
    /// The tone emoji are offered in, where they take one and have none of their own.
    public var preferredSkinTone: YapEmojiSkinTone
    /// The tones that were picked for one emoji each, by the emoji without a tone. Never more than
    /// `maxEmojiSkinTones`, and never for anything but an emoji of the catalog that takes one.
    public private(set) var emojiSkinTones: [String: YapEmojiSkinTone] = [:]

    public init(preferredSkinTone: YapEmojiSkinTone = .standard) {
        self.entries = []
        self.preferredSkinTone = preferredSkinTone
    }

    private enum CodingKeys: String, CodingKey {
        case entries, preferredSkinTone, emojiSkinTones
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Not tolerated: the next emoji would be written over what could not be read.
        let stored = try c.decodeIfPresent([Entry].self, forKey: .entries) ?? []
        entries = Array(stored.prefix(Self.limit))
        preferredSkinTone = (try? c.decodeIfPresent(YapEmojiSkinTone.self, forKey: .preferredSkinTone)) ?? .standard
        // An older Yap kept none, and a newer one may know a tone that this one does not.
        let tones = (try? c.decodeIfPresent([String: String].self, forKey: .emojiSkinTones)) ?? [:]
        for (text, name) in tones {
            guard let tone = YapEmojiSkinTone(rawValue: name), let emoji = YapEmojiCatalog.shared.emoji(for: text),
                  emoji.supportsSkinTones, emoji.character == text else { continue }
            emojiSkinTones[emoji.character] = tone
        }
        limitSkinTones()
    }

    public var skinTones: YapEmojiSkinTones { YapEmojiSkinTones(preferred: preferredSkinTone, own: emojiSkinTones) }

    /// A tone was picked for an emoji: it keeps that one, and those that have none of their own
    /// are offered in it from now on.
    public mutating func setSkinTone(_ tone: YapEmojiSkinTone, for text: String, catalog: YapEmojiCatalog = .shared) {
        guard let emoji = catalog.emoji(for: text), emoji.supportsSkinTones else { return }
        emojiSkinTones[emoji.character] = tone
        preferredSkinTone = tone
        limitSkinTones(keeping: emoji.character, catalog: catalog)
    }

    /// Where there are too many, those of the emoji that were picked last stay. Of the others it is
    /// not known when they were picked: they stay in the order of their characters.
    private mutating func limitSkinTones(keeping newest: String? = nil, catalog: YapEmojiCatalog = .shared) {
        guard emojiSkinTones.count > Self.maxEmojiSkinTones else { return }
        let latest = [newest].compactMap { $0 } + entries.compactMap { catalog.emoji(for: $0.character)?.character }
        var kept: [String: YapEmojiSkinTone] = [:]
        for text in latest + emojiSkinTones.keys.sorted() where kept.count < Self.maxEmojiSkinTones {
            kept[text] = emojiSkinTones[text]
        }
        emojiSkinTones = kept
    }

    /// The emoji, the one picked last first.
    public var recent: [String] { entries.map(\.character) }

    /// The emoji, the one picked most often first; the later one where two are even.
    public var frequent: [String] {
        entries
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.lastUsedAt > $1.lastUsedAt }
            .map(\.character)
    }

    /// An emoji was picked. The same one in another skin tone takes its place. Anything
    /// that is not an emoji of the catalog is not kept: recents are never a copy of text.
    public mutating func record(
        _ character: String, now: Date = Date(), catalog: YapEmojiCatalog = .shared
    ) {
        guard let emoji = catalog.emoji(for: character) else { return }
        var entry = Entry(character: character, count: 0, lastUsedAt: now)
        if let index = entries.firstIndex(where: { catalog.emoji(for: $0.character) == emoji }) {
            entry.count = entries.remove(at: index).count
        }
        entry.count = min(max(entry.count, 0), 1_000_000) + 1
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
    }

    /// What was picked goes, and every skin tone with it: they say something of the user too.
    public mutating func removeAll() { self = YapEmojiRecents() }
}

/// Keeps `YapEmojiRecents` in the App Group, behind Privacy Lock: with it on nothing that is
/// picked is kept, and nothing that was is shown, the skin tones among it. They are there again
/// when it is off.
public struct YapEmojiRecentsStore: Sendable {
    static let folderName = "KeyboardDrawers"

    private struct Locked: Error {}

    private let file: YapProtectedJSONFile<YapEmojiRecents>
    private let isPrivacyLocked: @Sendable () -> Bool

    /// The recents of a shared store, behind its Privacy Lock.
    public init(store: YapSharedStore) {
        self.init(containerURL: store.containerURL) { YapDrawerSharedFiles(store: store).isPrivacyLocked }
    }

    /// - Parameter isPrivacyLocked: asked again every time, so a lock that was just turned
    ///   on counts at once.
    public init(containerURL: URL, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        self.init(containerURL: containerURL, protector: .disk, isPrivacyLocked: isPrivacyLocked)
    }

    init(containerURL: URL, protector: YapDrawerProtector, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        file = YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: Self.folderName, protector: protector),
            name: "emoji-recents.json", maximumBytes: 64 * 1_024
        )
        self.isPrivacyLocked = isPrivacyLocked
    }

    var fileURL: URL { file.url }

    /// Without entries before any was picked, when they cannot be read, and with Privacy
    /// Lock on.
    public func load() -> YapEmojiRecents {
        ((try? file.load(visible)) ?? nil) ?? YapEmojiRecents()
    }

    /// An emoji was picked. Returns the recents as they are now. With Privacy Lock on it
    /// does nothing, and returns none. Throws a `YapDrawerStorageError` when it was not kept.
    ///
    /// - Parameter tone: a skin tone that was picked for it.
    @discardableResult
    public func record(_ character: String, tone: YapEmojiSkinTone? = nil, now: Date = Date()) throws -> YapEmojiRecents {
        guard !isPrivacyLocked() else { return YapEmojiRecents() }
        do {
            return try file.update(default: YapEmojiRecents()) { recents in
                // Again, for one that was turned on while this waited for its turn.
                guard !isPrivacyLocked() else { throw Locked() }
                recents.record(character, now: now)
                if let tone { recents.setSkinTone(tone, for: character) }
            }
        } catch is Locked {
            return YapEmojiRecents()
        }
    }

    @discardableResult
    public func setPreferredSkinTone(_ tone: YapEmojiSkinTone) throws -> YapEmojiRecents {
        visible(try file.update(default: YapEmojiRecents()) { $0.preferredSkinTone = tone })
    }

    /// Forgets what was picked and every skin tone, also from a file that cannot be read and with
    /// Privacy Lock on.
    @discardableResult
    public func clear() throws -> YapEmojiRecents {
        try file.reset { $0.removeAll() }
        return load()
    }

    private func visible(_ recents: YapEmojiRecents) -> YapEmojiRecents {
        isPrivacyLocked() ? YapEmojiRecents() : recents
    }
}
