import Foundation

// The emoji to have at hand: the ones the user pinned, then those they use most. Kept beside the
// recent ones, behind Privacy Lock like them: with it on there is only what everyone gets, and
// nothing is written.

// MARK: - Favourites

public struct YapEmojiFavourites: Codable, Equatable, Sendable {
    /// What most people reach for, until there is something of the user's own.
    public static let starters = [
        "😂", "❤️", "👍", "😭", "🙏", "🔥", "🥰", "😅", "🎉", "👀", "😊", "💀", "🤔", "👏", "✨", "🙌"
    ]
    /// What each use leaves of the ones before it.
    static let fade = 0.985
    /// Used less than this is as good as not at all.
    static let faintest = 0.05

    /// In the order they were pinned.
    public private(set) var pinned: [String] = []
    /// How much each is used, older uses counting for less and less.
    public private(set) var uses: [String: Double] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case pinned, uses
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Not tolerated: the next change would be written over what could not be read.
        pinned = try c.decodeIfPresent([String].self, forKey: .pinned) ?? []
        uses = try c.decodeIfPresent([String: Double].self, forKey: .uses) ?? [:]
    }

    /// An emoji was typed, in whichever skin tone. Anything that is no emoji of the catalog is
    /// not kept.
    public mutating func used(_ text: String, catalog: YapEmojiCatalog = .shared) {
        guard let emoji = catalog.emoji(for: text) else { return }
        uses = uses.mapValues { $0 * Self.fade }.filter { $0.value > Self.faintest }
        uses[emoji.character, default: 0] += 1
    }

    /// Whether anything changed.
    @discardableResult
    public mutating func setPinned(_ isPinned: Bool, _ text: String, catalog: YapEmojiCatalog = .shared) -> Bool {
        guard let character = catalog.emoji(for: text)?.character, pinned.contains(character) != isPinned else { return false }
        if isPinned { pinned.append(character) } else { pinned.removeAll { $0 == character } }
        return true
    }

    /// The first `count` to have at hand: the pins, then what is used most, then what was picked
    /// last, then everyone's.
    public func favourites(_ count: Int, recents: [String] = [], catalog: YapEmojiCatalog = .shared) -> [YapEmoji] {
        Self.distinct(pinned + mostUsed + recents + Self.starters, count, catalog)
    }

    /// The one that is used most first. By the emoji as well: two used equally often keep their
    /// places from one time to the next.
    public var mostUsed: [String] { uses.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key) }

    /// The Recent section of the drawer: the pins, the latest, what is used most, and then the rest
    /// of all three. Nothing but the user's own: none before there is any.
    public func recentShelf(
        _ recents: [String], limit: Int = YapEmojiShelf.limit, catalog: YapEmojiCatalog = .shared
    ) -> [YapEmoji] {
        let most = mostUsed, part = limit / 3
        // However many are pinned, there is room for what was picked a moment ago.
        let first = Array(pinned.prefix(limit / 2)) + Array(recents.prefix(part)) + Array(most.prefix(part))
        return Self.distinct(first + recents + most + pinned, limit, catalog)
    }

    /// What a search shows before anything is typed: the pins, then the latest, and everyone's up
    /// to `count` in all.
    public func shelf(atLeast count: Int, recents: [String] = [], catalog: YapEmojiCatalog = .shared) -> [YapEmoji] {
        Self.distinct(pinned + recents + Self.starters, max(count, recents.count), catalog)
    }

    private static func distinct(_ texts: [String], _ count: Int, _ catalog: YapEmojiCatalog) -> [YapEmoji] {
        var seen: Set<String> = [], found: [YapEmoji] = []
        for text in texts where found.count < count {
            if let emoji = catalog.emoji(for: text), seen.insert(emoji.character).inserted { found.append(emoji) }
        }
        return found
    }
}

/// Keeps `YapEmojiFavourites` in the App Group, in a file that cannot be opened while the iPhone
/// is locked. With Privacy Lock on it is not read, not written and not made.
public struct YapEmojiFavouritesStore: Sendable {
    private struct Locked: Error {}

    private let file: YapProtectedJSONFile<YapEmojiFavourites>
    private let isPrivacyLocked: @Sendable () -> Bool

    public init(store: YapSharedStore) {
        self.init(containerURL: store.containerURL) { YapDrawerSharedFiles(store: store).isPrivacyLocked }
    }

    /// - Parameter isPrivacyLocked: asked again every time, so that a lock that was just turned on
    ///   counts at once.
    init(containerURL: URL, protector: YapDrawerProtector = .disk, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        file = YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: YapEmojiRecentsStore.folderName, protector: protector),
            name: "emoji-favourites.json", maximumBytes: 128 * 1_024
        )
        self.isPrivacyLocked = isPrivacyLocked
    }

    var fileURL: URL { file.url }

    /// None before there are any, when they cannot be read, and with Privacy Lock on.
    public func load() -> YapEmojiFavourites {
        guard !isPrivacyLocked(), let kept = (try? file.load()) ?? nil, !isPrivacyLocked() else { return YapEmojiFavourites() }
        return kept
    }

    /// Throws a `YapDrawerStorageError` when it was not kept.
    public func record(_ text: String) throws { try change { $0.used(text) } }

    public func setPinned(_ isPinned: Bool, _ text: String) throws { try change { $0.setPinned(isPinned, text) } }

    /// "Reset Keyboard Dictionary": the pins and the counts go, also from a file that cannot be
    /// read and with Privacy Lock on.
    public func clear() throws { try file.reset { $0 = YapEmojiFavourites() } }

    private func change(_ change: (inout YapEmojiFavourites) -> Void) throws {
        guard !isPrivacyLocked() else { return }
        do {
            try file.update(default: YapEmojiFavourites()) { favourites in
                // Again, for one that was turned on while this waited for its turn.
                guard !isPrivacyLocked() else { throw Locked() }
                change(&favourites)
            }
        } catch is Locked {}
    }
}

// MARK: - The Ribbon

/// The favourites rolled out over the bar from under the held emoji key: which is where, which one
/// the finger is on and what letting go does. `YapEmojiRibbonView` draws it.
public struct YapEmojiRibbon: Equatable, Sendable {
    static let slotWidth: CGFloat = 44
    /// A finger this far over or under the bar has gone somewhere else.
    static let reach: CGFloat = 84
    /// Staying on one for this long starts to pin it, or to take its pin out, and that takes as
    /// long again.
    public static let pinAfter: TimeInterval = 0.600
    public static let pinTakes: TimeInterval = 0.650

    public enum Outcome: Equatable, Sendable {
        case type(YapEmoji)
        /// The finger never left the key it held, and this is how long it did.
        case key(held: TimeInterval)
        case nothing
    }

    /// The bar, in the keyboard's points.
    public let row: CGRect
    /// `nil` for the key itself, and where there are no more.
    public let emoji: [YapEmoji?]
    /// The held key's own.
    public let anchor: Int
    /// The one the finger is on.
    public private(set) var slot: Int?
    public private(set) var finger: CGFloat
    public private(set) var pinned: Set<String>
    /// Nothing can be pinned under Privacy Lock.
    private let canPin: Bool
    private let openedAt: TimeInterval
    private var hasLeftKey = false
    private var stayedSince: TimeInterval?
    /// The one that was just pinned, or let go of: whoever did that was after the pin, not after
    /// the emoji.
    private var justPinned: Int?

    public static func slotCount(width: CGFloat) -> Int { min(max(Int(width / slotWidth), 6), 16) }

    /// The first of `favourites` right beside the finger, the rest following on, and what is left
    /// over on the other side. The finger's own place is empty.
    static func slots<Value>(_ count: Int, anchor: Int, favourites: [Value]) -> [Value?] {
        var row = [Value?](repeating: nil, count: count)
        let order = Array(stride(from: anchor + 1, to: count, by: 1)) + Array(stride(from: anchor - 1, through: 0, by: -1))
        for (slot, value) in zip(order, favourites) { row[slot] = value }
        return row
    }

    /// - Parameter openedAt: when the finger landed on the key.
    public init(
        row: CGRect, key: CGFloat, favourites: [YapEmoji], pinned: [String], canPin: Bool, openedAt: TimeInterval
    ) {
        self.openedAt = openedAt
        let count = Self.slotCount(width: row.width)
        self.row = row
        anchor = Self.slot(at: key, in: row, of: count)
        emoji = Self.slots(count, anchor: anchor, favourites: favourites)
        slot = anchor
        finger = key
        self.pinned = Set(pinned)
        self.canPin = canPin
    }

    private static func slot(at x: CGFloat, in row: CGRect, of count: Int) -> Int {
        guard row.width > 0, x.isFinite else { return 0 }
        return min(max(Int((x - row.minX) / (row.width / CGFloat(count))), 0), count - 1)
    }

    /// Whether the finger is on another one now.
    public mutating func move(to point: CGPoint, at time: TimeInterval) -> Bool {
        finger = point.x
        let isOff = point.y < row.minY - Self.reach || point.y > row.maxY + Self.reach
        let now = isOff ? nil : Self.slot(at: point.x, in: row, of: emoji.count)
        guard now != slot else { return false }
        slot = now
        hasLeftKey = true
        justPinned = nil
        stayedSince = canPin && chosen != nil ? time : nil
        return true
    }

    private var chosen: YapEmoji? { slot.flatMap { emoji[$0] } }

    /// How far a pin has come down onto the one the finger stays on, or up off it, 0 to 1.
    public func pinning(at time: TimeInterval) -> Double {
        guard let stayedSince else { return 0 }
        return min(max((time - stayedSince - Self.pinAfter) / Self.pinTakes, 0), 1)
    }

    /// When a pin will be all the way there. `nil` when the finger stays on none.
    public var pinsAt: TimeInterval? { stayedSince.map { $0 + Self.pinAfter + Self.pinTakes } }

    /// The one whose pin has come all the way, once. `isPinned` is what it is from now on.
    public mutating func pin(at time: TimeInterval) -> (emoji: YapEmoji, isPinned: Bool)? {
        guard let pinsAt, time >= pinsAt, let chosen else { return nil }
        stayedSince = nil
        justPinned = slot
        let isPinned = pinned.insert(chosen.character).inserted
        if !isPinned { pinned.remove(chosen.character) }
        return (chosen, isPinned)
    }

    /// The finger lifted. One that came back to the key thought better of it.
    public func lifted(at time: TimeInterval) -> Outcome {
        if !hasLeftKey { return .key(held: time - openedAt) }
        guard let chosen, justPinned != slot else { return .nothing }
        return .type(chosen)
    }
}
