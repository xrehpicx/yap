import Foundation

// What the user copied and chose to keep at hand. Nothing here watches the pasteboard: an
// item is added when the user asks for it, by `capture`, and what `YapClipboardSafety`
// turns away is never written down.

public struct YapClipboardItem: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    /// When it was copied last.
    public var capturedAt: Date
    public var isPinned: Bool

    public init(id: UUID = UUID(), text: String, capturedAt: Date = Date(), isPinned: Bool = false) {
        self.id = id
        self.text = text
        self.capturedAt = capturedAt
        self.isPinned = isPinned
    }

    /// For a link that carries tracking parameters, the link without them. `text` stays as
    /// it was copied.
    public var cleanedURL: URL? {
        YapPowerPackLinkCleaner.cleaned(text).flatMap(URL.init(string:))
    }

    /// The item on one line, cut to what a row shows.
    public var preview: String {
        YapDrawerPreview.make(text)
    }
}

/// What a copied text is never shown by when an item ends up in a log or an assertion.
extension YapClipboardItem: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "YapClipboardItem(\(id), \(isPinned ? "pinned" : "recent"), text hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["id": id, "isPinned": isPinned]) }
}

enum YapDrawerPreview {
    static let maximumCharacters = 120

    /// `text` on one line, with an ellipsis where it was cut. Looks no further into a long
    /// text than it has to.
    static func make(_ text: String, limit: Int = maximumCharacters) -> String {
        var preview = ""
        var count = 0
        var pendingSpace = false
        for character in text {
            if character.isWhitespace {
                pendingSpace = count > 0
                continue
            }
            let needed = pendingSpace ? 2 : 1
            guard count + needed <= limit else { return preview + "…" }
            if pendingSpace { preview.append(" ") }
            preview.append(character)
            count += needed
            pendingSpace = false
        }
        return preview
    }
}

public enum YapClipboardCapture: Equatable, Sendable {
    case saved(YapClipboardItem)
    case skipped(YapClipboardSkipReason)
    case privacyLocked
}

public enum YapClipboardHistoryError: Error, Equatable, Sendable {
    case privacyLocked
    /// `YapClipboardHistoryStore.maximumPinned` are pinned already.
    case tooManyPinned
    case storage(YapDrawerStorageError)
}

public struct YapClipboardHistoryStore: Sendable {
    /// Pinned and recent together.
    public static let maximumCount = 30
    /// So that there is always room for what was copied last.
    public static let maximumPinned = 20

    struct Archive: Codable, Equatable, Sendable {
        var items: [YapClipboardItem] = []
        /// Seconds an item that is not pinned is kept. `nil` keeps it until it is pushed out.
        var timeToLive: TimeInterval?

        mutating func removeExpired(now: Date) {
            guard let timeToLive else { return }
            // One from the future was copied before the clock was set back.
            items.removeAll { !$0.isPinned && abs(now.timeIntervalSince($0.capturedAt)) >= timeToLive }
        }

        /// Pinned first, and the newest first in each.
        mutating func arrange() {
            items.sort { $0.isPinned != $1.isPinned ? $0.isPinned : $0.capturedAt > $1.capturedAt }
            if items.count > YapClipboardHistoryStore.maximumCount {
                items.removeLast(items.count - YapClipboardHistoryStore.maximumCount)
            }
        }
    }

    private let file: YapProtectedJSONFile<Archive>
    private let isPrivacyLocked: @Sendable () -> Bool

    /// The clipboard history of a shared store, behind its Privacy Lock.
    public init(store: YapSharedStore) {
        self.init(containerURL: store.containerURL) { YapDrawerSharedFiles(store: store).isPrivacyLocked }
    }

    /// - Parameter isPrivacyLocked: asked again every time, so a lock that was just turned
    ///   on counts at once.
    public init(containerURL: URL, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        self.init(containerURL: containerURL, protector: .disk, isPrivacyLocked: isPrivacyLocked)
    }

    init(containerURL: URL, protector: YapDrawerProtector, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        // In a folder of its own, which is kept out of backups: what was copied stays here.
        file = YapProtectedJSONFile(
            folder: YapDrawerFolder(
                root: containerURL, name: "KeyboardClipboard", protector: protector, isExcludedFromBackup: true
            ),
            // Thirty of the longest texts, with every other character escaped.
            name: "history.json", maximumBytes: 4 * 1_024 * 1_024
        )
        self.isPrivacyLocked = isPrivacyLocked
    }

    var fileURL: URL { file.url }

    // MARK: Reading

    /// Pinned first, and the newest first in each. Empty with Privacy Lock on, and when they
    /// cannot be read.
    public func items(now: Date = Date()) -> [YapClipboardItem] {
        guard !isPrivacyLocked() else { return [] }
        let items = try? file.load { stored -> [YapClipboardItem] in
            guard !isPrivacyLocked() else { return [] }
            var archive = stored
            archive.removeExpired(now: now)
            archive.arrange()
            return archive.items
        }
        return (items ?? nil) ?? []
    }

    /// How long an item that is not pinned is kept. `nil`, the default, is until 30 newer
    /// ones have pushed it out.
    public var timeToLive: TimeInterval? {
        ((try? file.load()) ?? nil)?.timeToLive
    }

    // MARK: Changing
    //
    // Every one of these throws a `YapClipboardHistoryError` and nothing else.

    /// The user asked to keep what they copied. The same text again moves to the front, and
    /// stays pinned if it was.
    ///
    /// - Parameter pasteboardTypes: every type the pasteboard item has. They say when it is
    ///   a password.
    @discardableResult
    public func capture(
        _ text: String, pasteboardTypes: [String] = [], now: Date = Date()
    ) throws -> YapClipboardCapture {
        guard !isPrivacyLocked() else { return .privacyLocked }
        if let reason = YapClipboardSafety.skipReason(text: text, pasteboardTypes: pasteboardTypes) {
            return .skipped(reason)
        }
        var item = YapClipboardItem(text: text, capturedAt: now)
        do {
            try update(now: now) { archive in
                try requireUnlocked()
                Self.insert(&item, into: &archive, now: now)
            }
        } catch YapClipboardHistoryError.privacyLocked {
            return .privacyLocked
        }
        return .saved(item)
    }

    private static func insert(_ item: inout YapClipboardItem, into archive: inout Archive, now: Date) {
        if let index = archive.items.firstIndex(where: { $0.text == item.text }) {
            item = archive.items.remove(at: index)
            item.capturedAt = now
        }
        // Room is made here, so that a clock set back cannot push out the new one.
        while archive.items.count >= maximumCount,
              let oldest = archive.items.lastIndex(where: { !$0.isPinned }) {
            archive.items.remove(at: oldest)
        }
        archive.items.insert(item, at: 0)
    }

    public func pin(id: UUID, now: Date = Date()) throws {
        try setPinned(true, id: id, now: now)
    }

    /// The item goes back among the recent ones, as if it had just been copied: it is not
    /// lost at once for having been pinned for longer than those are kept.
    public func unpin(id: UUID, now: Date = Date()) throws {
        try setPinned(false, id: id, now: now)
    }

    public func delete(id: UUID, now: Date = Date()) throws {
        try requireUnlocked()
        try update(now: now) { archive in
            try requireUnlocked()
            archive.items.removeAll { $0.id == id }
        }
    }

    /// Deletes what is not pinned. This, `clearAll`, `removeExpired` and `setTimeToLive`
    /// work with Privacy Lock on as well: they show nothing.
    public func clearUnpinned() throws {
        try update(now: nil) { $0.items.removeAll { !$0.isPinned } }
    }

    /// Deletes everything, also from a file that cannot be read. How long items are kept
    /// stays as it was, where that can be read.
    public func clearAll() throws {
        do {
            try file.reset { $0.items.removeAll() }
        } catch let error as YapDrawerStorageError {
            throw YapClipboardHistoryError.storage(error)
        }
    }

    /// Takes what has expired off the disk. `items` leaves it out either way.
    public func removeExpired(now: Date = Date()) throws {
        try update(now: now) { _ in }
    }

    /// `nil` keeps items until newer ones push them out. A minute is the least.
    public func setTimeToLive(_ seconds: TimeInterval?, now: Date = Date()) throws {
        let seconds = seconds.flatMap { $0.isFinite ? max($0, 60) : nil }
        try update(now: now) { archive in
            archive.timeToLive = seconds
            archive.removeExpired(now: now)
        }
    }

    // MARK: Helpers

    private func requireUnlocked() throws {
        if isPrivacyLocked() { throw YapClipboardHistoryError.privacyLocked }
    }

    private func setPinned(_ isPinned: Bool, id: UUID, now: Date) throws {
        try requireUnlocked()
        try update(now: now) { archive in
            // Again, for one that was turned on while this waited for its turn.
            try requireUnlocked()
            guard let index = archive.items.firstIndex(where: { $0.id == id }),
                  archive.items[index].isPinned != isPinned else { return }
            if isPinned, archive.items.filter(\.isPinned).count >= Self.maximumPinned {
                throw YapClipboardHistoryError.tooManyPinned
            }
            archive.items[index].isPinned = isPinned
            if !isPinned { archive.items[index].capturedAt = now }
        }
    }

    private func update(now: Date?, _ change: (inout Archive) throws -> Void) throws {
        do {
            try file.update(default: Archive()) { archive in
                if let now { archive.removeExpired(now: now) }
                try change(&archive)
                archive.arrange()
            }
        } catch let error as YapDrawerStorageError {
            throw YapClipboardHistoryError.storage(error)
        }
    }
}
