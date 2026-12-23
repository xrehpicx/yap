import Combine
import Foundation

// What the keyboard's drawers show and what a tap in one does. The views draw this and
// decide nothing: which drawers there are, what Privacy Lock takes away and what is held in
// memory are settled here, where it can be tested.

/// The drawers that open over the keys.
public enum YapKeyboardDrawer: String, CaseIterable, Identifiable, Sendable {
    case emoji
    case kaomoji
    case clipboard
    case stickers

    public var id: String { rawValue }

    /// Holds something the user copied or made. Privacy Lock takes these away.
    public var isPrivate: Bool { self == .clipboard || self == .stickers }

    public var title: String {
        switch self {
        case .emoji: return "Emoji"
        case .kaomoji: return "Kaomoji"
        case .clipboard: return "Clipboard"
        case .stickers: return "Stickers"
        }
    }

    public var symbolName: String {
        switch self {
        case .emoji: return "face.smiling"
        case .kaomoji: return "textformat"
        case .clipboard: return "doc.on.clipboard"
        case .stickers: return "star.square"
        }
    }

    /// The ones to offer. Under Privacy Lock those that are private are not there at all.
    public static func available(isPrivacyLocked: Bool) -> [YapKeyboardDrawer] {
        allCases.filter { !isPrivacyLocked || !$0.isPrivate }
    }

    /// Whether the drawers have a place in a field at all. Not in one for a password, a
    /// one-time code, a card or a user name, and not on a keypad: the fields the keyboard
    /// remembers nothing of.
    public static func isOffered(in field: YapTextFieldTraits) -> Bool { !field.policy.isRestricted }
}

/// What work that waits its turn off the main thread asks before it does anything: whether
/// what it was for is still wanted, and whether Privacy Lock went on since.
private final class YapDrawerTickets: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var lockCount = 0
    private var isLocked = false

    struct Ticket: Sendable {
        fileprivate let generation: Int
        fileprivate let lockCount: Int
    }

    var now: Ticket { lock.withLock { Ticket(generation: generation, lockCount: lockCount) } }

    func letGo() { lock.withLock { generation += 1 } }

    func setLocked(_ isLocked: Bool) {
        lock.withLock {
            self.isLocked = isLocked
            if isLocked { lockCount += 1 }
        }
    }

    /// Nothing was let go of since.
    func isCurrent(_ ticket: Ticket) -> Bool { lock.withLock { generation == ticket.generation } }

    /// Privacy Lock is off, and was all the time since: work from before it stays dropped when
    /// it is turned off again.
    func isUnlocked(since ticket: Ticket) -> Bool { lock.withLock { !isLocked && lockCount == ticket.lockCount } }
}

/// The state of the drawers of one keyboard.
///
/// Nothing is read until a drawer is opened, files are never read on the main thread, and
/// what was read is let go when the drawer closes. A read that comes back after the drawer
/// closed, or after Privacy Lock went on, is dropped.
@MainActor
public final class YapKeyboardDrawerModel: ObservableObject {
    /// The drawer over the keys. `nil` when the keys are showing.
    @Published public private(set) var open: YapKeyboardDrawer?
    @Published public private(set) var isPrivacyLocked = false
    @Published public private(set) var emojiCategory = YapEmojiCategory.smileys
    @Published public private(set) var recents = YapEmojiRecents()
    /// The user's pins and what they use most. Empty under Privacy Lock.
    @Published public private(set) var favourites = YapEmojiFavourites()
    /// What is typed to find an emoji, over the letters. `nil` when none is looked for. It is
    /// here and in the field that takes it, and nowhere else: never learned, saved or logged.
    @Published public private(set) var searchQuery: String?
    @Published public private(set) var searchResults: [YapEmoji] = []
    @Published public private(set) var glyphGroup = YapTextGlyphGroup.happy
    @Published public private(set) var clipboard: [YapClipboardItem] = []
    @Published public private(set) var stickers: [YapCustomSticker] = []
    /// One line about what was just done, or could not be.
    @Published public private(set) var note: String?
    /// The shared store can be read and written. Without Full Access it cannot.
    @Published public var hasStorage: Bool

    /// Runs work that touches the disk, off the main thread and one after another.
    public typealias Worker = @Sendable (@escaping @Sendable () -> Void) -> Void

    private let store: YapSharedStore?
    private let work: Worker
    /// A new one is given out whenever what is held is let go, so that an older read is not
    /// made any more, or not taken.
    private let tickets = YapDrawerTickets()
    private var noteTask: Task<Void, Never>?
    private var lastDrawer = YapKeyboardDrawer.emoji

    /// - Parameter store: `nil` for a keyboard that keeps nothing: it has the two catalogs.
    public init(store: YapSharedStore?, worker: Worker? = nil) {
        self.store = store
        hasStorage = store != nil
        if let worker {
            work = worker
        } else {
            let queue = DispatchQueue(label: "app.yap.keyboard.drawers", qos: .userInitiated)
            work = { queue.async(execute: $0) }
        }
    }

    public var available: [YapKeyboardDrawer] { YapKeyboardDrawer.available(isPrivacyLocked: isPrivacyLocked) }

    // MARK: Opening And Closing

    /// The button in the bar: opens the drawer used last, or puts the keys back.
    public func toggle() {
        if open == nil {
            show(available.contains(lastDrawer) ? lastDrawer : .emoji)
        } else {
            close()
        }
    }

    public func show(_ drawer: YapKeyboardDrawer) {
        guard available.contains(drawer), open != drawer else { return }
        letGo()
        lastDrawer = drawer
        open = drawer
        endSearch()
        load(drawer)
    }

    /// The keys are back, and nothing the drawer showed is held any more.
    public func close() {
        letGo()
        if open != nil { open = nil }
        endSearch()
    }

    /// Memory is short. The drawer goes, and what it showed is read again when it is opened.
    public func releaseMemory() { close() }

    /// Privacy Lock. Turning it on closes a clipboard or sticker drawer at once and forgets
    /// what every drawer had read, the recent emoji among them.
    public func setPrivacyLocked(_ isLocked: Bool) {
        guard isPrivacyLocked != isLocked else { return }
        // First of all, for work that is about to start.
        tickets.setLocked(isLocked)
        isPrivacyLocked = isLocked
        if isLocked {
            letGo()
            if open?.isPrivate == true { open = nil }
            if lastDrawer.isPrivate { lastDrawer = .emoji }
        } else if let open {
            load(open)
        } else if searchQuery != nil {
            loadShelf()
        }
        if let searchQuery { search(for: searchQuery) }
    }

    private func letGo() {
        tickets.letGo()
        if !recents.entries.isEmpty { recents = YapEmojiRecents(preferredSkinTone: recents.preferredSkinTone) }
        if favourites != YapEmojiFavourites() { favourites = YapEmojiFavourites() }
        if !clipboard.isEmpty { clipboard = [] }
        if !stickers.isEmpty { stickers = [] }
        if emojiCategory == .recents { emojiCategory = .smileys }
        noteTask?.cancel()
        if note != nil { note = nil }
    }

    private func load(_ drawer: YapKeyboardDrawer) {
        guard let store, hasStorage else { return }
        switch drawer {
        case .emoji:
            loadShelf()
        case .kaomoji:
            break
        case .clipboard:
            run(onlyWhileOpen: true, { YapClipboardHistoryStore(store: store).items() }) { model, items in model.clipboard = items }
        case .stickers:
            run(onlyWhileOpen: true, { YapCustomStickerStore(store: store).stickers() }) { model, stickers in model.stickers = stickers }
        }
    }

    /// The emoji of the user's own.
    private func loadShelf() {
        guard let store, hasStorage else { return }
        run(onlyWhileOpen: true, {
            (YapEmojiRecentsStore(store: store).load(), YapEmojiFavouritesStore(store: store).load())
        }) { model, kept in
            (model.recents, model.favourites) = kept
            if let query = model.searchQuery { model.search(for: query) }
        }
    }

    /// Does `job` off the main thread and hands what it returns to `finish`, unless the
    /// drawer it was for has gone or Privacy Lock went on meanwhile.
    ///
    /// - Parameter onlyWhileOpen: `job` only reads. It is not even started once the drawer has
    ///   gone, where a change the user asked for is still made.
    private func run<Value: Sendable>(
        onlyWhileOpen: Bool = false, _ job: @escaping @Sendable () -> Value,
        finish: @escaping @MainActor (YapKeyboardDrawerModel, Value) -> Void
    ) {
        let (tickets, asked) = (tickets, tickets.now)
        work { [weak self] in
            guard !onlyWhileOpen || tickets.isCurrent(asked) else { return }
            let value = job()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, tickets.isCurrent(asked) else { return }
                    finish(self, value)
                }
            }
        }
    }

    /// Takes something from the pasteboard. `job` waits its turn, and Privacy Lock may go on
    /// while it does: it is not started then, so nothing is read, and what it returns is
    /// dropped when the lock went on while it ran. The saved settings are asked, and this
    /// keyboard, whichever hears of it first. Both count how often it went on, so that a lock
    /// that is off again by the time anyone asks is not missed.
    ///
    /// - Parameter job: is given the same question, to ask once it has read and at every step
    ///   of saving. `nil` from it means that the answer was no.
    private func runUnlocked<Value: Sendable>(
        in store: YapSharedStore, _ job: @escaping @Sendable (_ isAllowed: @escaping @Sendable () -> Bool) -> Value?,
        finish: @escaping @MainActor (YapKeyboardDrawerModel, Value) -> Void
    ) {
        let (tickets, asked) = (tickets, tickets.now)
        let settings = YapDrawerSharedFiles(store: store)
        guard let generation = settings.unlockedGeneration() else { return setPrivacyLocked(true) }
        let isAllowed: @Sendable () -> Bool = {
            tickets.isUnlocked(since: asked) && settings.unlockedGeneration() == generation
        }
        run({ () -> Value? in
            guard isAllowed(), let value = job(isAllowed), isAllowed() else { return nil }
            return value
        }) { model, value in
            if let value { return finish(model, value) }
            // As if this keyboard had heard of it: the drawer goes. It may be over already.
            model.setPrivacyLocked(true)
            if settings.unlockedGeneration() != nil { model.setPrivacyLocked(false) }
        }
    }

    /// Whether what is on screen may still be handed out. The settings themselves are read:
    /// Privacy Lock may have gone on in Yap a moment ago, without this keyboard having heard.
    private func mayUsePrivateContent() -> Bool {
        guard !isPrivacyLocked, let store, hasStorage else { return false }
        guard !YapDrawerSharedFiles(store: store).isPrivacyLocked else {
            setPrivacyLocked(true)
            return false
        }
        return true
    }

    // MARK: Emoji And Kaomoji

    public func select(_ category: YapEmojiCategory) {
        guard category != .recents || !recents.entries.isEmpty else { return }
        if emojiCategory != category { emojiCategory = category }
    }

    public func select(_ group: YapTextGlyphGroup) {
        if glyphGroup != group { glyphGroup = group }
    }

    /// The tabs of the emoji drawer: Recent is only there once there are some.
    public var emojiCategories: [YapEmojiCategory] {
        recents.entries.isEmpty ? YapEmojiCategory.catalogCases : YapEmojiCategory.allCases
    }

    /// The emoji of the tab that is open, and of no other. The catalog is made the first time
    /// this is asked for.
    public var shownEmoji: [YapEmoji] {
        YapEmojiCatalog.shared.emoji(in: emojiCategory, recents: recents)
    }

    /// What a tap on an emoji types: in the skin tone the user picks them in.
    public func text(for emoji: YapEmoji) -> String { emoji.applying(recents.preferredSkinTone) }

    /// An emoji was typed. The list on screen stays as it is, so that nothing moves under the
    /// finger; the new order is there the next time the drawer opens.
    ///
    /// - Parameter tone: a skin tone that was picked for it, and is kept for the next ones.
    public func picked(_ character: String, tone: YapEmojiSkinTone? = nil) {
        if let tone, recents.preferredSkinTone != tone { recents.preferredSkinTone = tone }
        guard let store, hasStorage, !isPrivacyLocked else { return }
        work {
            let kept = YapEmojiRecentsStore(store: store)
            if let tone { _ = try? kept.setPreferredSkinTone(tone) }
            _ = try? kept.record(character)
            try? YapEmojiFavouritesStore(store: store).record(character)
        }
    }

    // MARK: Looking for an Emoji

    /// From the emoji drawer to the letters, which look for one now.
    public func beginSearch() {
        guard open == .emoji else { return }
        if emojiCategory == .recents { emojiCategory = .smileys }
        open = nil
        search(for: "")
    }

    /// What was typed so far. With nothing typed there are the emoji to have at hand.
    public func search(for query: String) {
        let found = query.allSatisfy(\.isWhitespace)
            ? favourites.shelf(atLeast: Self.shelfCount, recents: recents.recent)
            : YapEmojiCatalog.shared.search(query, recents: recents.recent)
        if searchResults != found { searchResults = found }
        if searchQuery != query { searchQuery = query }
    }

    private static let shelfCount = 16

    private func endSearch() {
        if searchQuery != nil { searchQuery = nil }
        if !searchResults.isEmpty { searchResults = [] }
    }

    // MARK: The Ribbon

    /// A finger landed on the emoji key, and may stay: what the ribbon shows is read meanwhile.
    public func prepareRibbon() {
        guard open == nil, searchQuery == nil else { return }
        loadShelf()
    }

    /// The favourites over the bar, from the key at `key`. Under Privacy Lock those that everyone
    /// gets, and none can be pinned.
    public func ribbon(over row: CGRect, key: CGFloat, openedAt: TimeInterval) -> YapEmojiRibbon {
        // What was read a moment ago is not shown on the strength of that alone.
        let isOwn = mayUsePrivateContent(), mine = isOwn ? favourites : YapEmojiFavourites()
        return YapEmojiRibbon(
            row: row, key: key,
            favourites: mine.favourites(YapEmojiRibbon.slotCount(width: row.width), recents: isOwn ? recents.recent : []),
            pinned: mine.pinned, canPin: isOwn, openedAt: openedAt
        )
    }

    /// A pin came down onto an emoji, or off it. Returns whether that is so: Privacy Lock may
    /// have gone on.
    @discardableResult
    public func setPinned(_ isPinned: Bool, _ emoji: YapEmoji) -> Bool {
        guard mayUsePrivateContent(), let store else { return false }
        favourites.setPinned(isPinned, emoji.character)
        work { try? YapEmojiFavouritesStore(store: store).setPinned(isPinned, emoji.character) }
        return true
    }

    /// The ribbon is rolled up, and what was read for it is let go of.
    public func endRibbon() {
        if open == nil, searchQuery == nil { letGo() }
    }

    /// "Reset Keyboard Dictionary": the pins and the counts go, here and from the file. A read
    /// from before is dropped, and what is on screen is read again.
    public func forgetFavourites() {
        letGo()
        if let store { work { try? YapEmojiFavouritesStore(store: store).clear() } }
        if let open {
            load(open)
        } else if searchQuery != nil {
            loadShelf()
        }
        if let searchQuery { search(for: searchQuery) }
    }

    // MARK: Clipboard

    /// "Save Copied Text". Nothing is read from the pasteboard for a text that an app marked
    /// as a password: `read` is only called once its types say that it may be.
    public func saveCopied(types: [String], read: @escaping @Sendable () -> String?) {
        guard open == .clipboard, mayUsePrivateContent(), let store else { return }
        guard !types.contains(where: YapClipboardSafety.isConcealed) else {
            say(Self.explain(.concealed))
            return
        }
        runUnlocked(in: store, { isAllowed -> (String, [YapClipboardItem])? in
            let copied = read()
            // iOS may have asked the user first, which takes as long as it takes.
            guard isAllowed() else { return nil }
            let history = YapClipboardHistoryStore(containerURL: store.containerURL) { !isAllowed() }
            guard let text = copied else { return ("No text to save", history.items()) }
            let message: String
            switch try? history.capture(text, pasteboardTypes: types) {
            case .saved: message = "Saved"
            case .skipped(let reason): message = Self.explain(reason)
            case .privacyLocked: return nil
            case nil: message = "Couldn’t save it"
            }
            return (message, history.items())
        }) { model, result in
            model.clipboard = result.1
            model.say(result.0)
        }
    }

    /// The text a tap on a row types. `nil`, with the drawer closed, once Privacy Lock is on.
    public func textToInsert(_ item: YapClipboardItem) -> String? {
        guard mayUsePrivateContent(), clipboard.contains(where: { $0.id == item.id }) else { return nil }
        return item.text
    }

    public func setPinned(_ isPinned: Bool, _ item: YapClipboardItem) {
        changeClipboard { history in
            try isPinned ? history.pin(id: item.id) : history.unpin(id: item.id)
        }
    }

    public func delete(_ item: YapClipboardItem) {
        changeClipboard { try $0.delete(id: item.id) }
    }

    private func changeClipboard(_ change: @escaping @Sendable (YapClipboardHistoryStore) throws -> Void) {
        guard mayUsePrivateContent(), let store else { return }
        run({ () -> (String?, [YapClipboardItem]) in
            let history = YapClipboardHistoryStore(store: store)
            var message: String?
            do {
                try change(history)
            } catch YapClipboardHistoryError.tooManyPinned {
                message = "\(YapClipboardHistoryStore.maximumPinned) are pinned already"
            } catch {
                message = "Couldn’t change it"
            }
            return (message, history.items())
        }) { model, result in
            model.clipboard = result.1
            if let message = result.0 { model.say(message) }
        }
    }

    nonisolated static func explain(_ reason: YapClipboardSkipReason) -> String {
        switch reason {
        case .empty: return "No text to save"
        case .tooLong: return "Too long to keep here"
        case .concealed, .secret: return "Passwords and keys aren’t kept"
        case .oneTimeCode: return "Codes and short numbers aren’t kept"
        case .cardNumber: return "Card numbers aren’t kept"
        }
    }

    // MARK: Stickers

    /// What can be made into a sticker from what was copied.
    public enum CopiedSticker: Sendable {
        case image(Data)
        case text(String)
        case tooLarge
    }

    /// "Add Copied": a picture, or a line of text, becomes a sticker. Text goes through the
    /// same checks as the clipboard's.
    public func addSticker(types: [String], read: @escaping @Sendable () -> CopiedSticker?) {
        guard open == .stickers, mayUsePrivateContent(), let store else { return }
        guard !types.contains(where: YapClipboardSafety.isConcealed) else {
            say(Self.explain(.concealed))
            return
        }
        runUnlocked(in: store, { isAllowed -> (String, [YapCustomSticker])? in
            let copied = read()
            guard isAllowed() else { return nil }
            let kept = YapCustomStickerStore(containerURL: store.containerURL) { !isAllowed() }
            let message: String
            do {
                switch copied {
                case .image(let data):
                    try kept.addImage(data)
                    message = "Added"
                case .text(let text):
                    if let reason = YapClipboardSafety.skipReason(text: text, pasteboardTypes: types) {
                        message = Self.explain(reason)
                    } else {
                        try kept.addText(text)
                        message = "Added"
                    }
                case .tooLarge: message = "Too large here. Add it in Yap’s Keyboard Sandbox."
                case nil: message = "Copy a picture or some text first"
                }
            } catch YapCustomStickerError.privacyLocked {
                return nil
            } catch let error as YapCustomStickerError {
                message = Self.explain(error)
            } catch {
                message = "Couldn’t add it"
            }
            return (message, kept.stickers())
        }) { model, result in
            model.stickers = result.1
            model.say(result.0)
        }
    }

    nonisolated static func explain(_ error: YapCustomStickerError) -> String {
        switch error {
        case .emptyText: return "Copy a picture or some text first"
        case .textTooLong: return "Too long for a sticker"
        case .unsupportedImage: return "That picture can’t be a sticker"
        case .imageTooLarge, .imageDimensionsTooLarge: return "That picture is too large"
        case .full: return "There are \(YapCustomStickerStore.maximumCount) stickers already"
        case .storageFull: return "No room for more pictures"
        case .privacyLocked, .storage: return "Couldn’t add it"
        }
    }

    public func delete(_ sticker: YapCustomSticker) {
        guard mayUsePrivateContent(), let store else { return }
        run({ () -> [YapCustomSticker] in
            let kept = YapCustomStickerStore(store: store)
            try? kept.delete(id: sticker.id)
            return kept.stickers()
        }) { model, stickers in model.stickers = stickers }
    }

    /// A text sticker's text, to type. `nil` for a picture, and under Privacy Lock.
    public func textToInsert(_ sticker: YapCustomSticker) -> String? {
        guard mayUsePrivateContent(), stickers.contains(where: { $0.id == sticker.id }) else { return nil }
        return sticker.text
    }

    /// A sticker's picture, read and decoded off the main thread, one at a time, each time it
    /// is asked for: how many are kept is the view's to bound. Once the drawer has gone, one
    /// that is still waiting is not read, and `finish` is not called.
    public func loadImage<Value: Sendable>(
        _ sticker: YapCustomSticker, decode: @escaping @Sendable (Data) -> Value?,
        finish: @escaping @MainActor (Value?) -> Void
    ) {
        guard !isPrivacyLocked, let store, hasStorage else { return }
        run(onlyWhileOpen: true, { YapCustomStickerStore(store: store).imageData(for: sticker).flatMap(decode) }) { _, value in
            finish(value)
        }
    }

    // MARK: Notes

    public func say(_ message: String) {
        note = message
        noteTask?.cancel()
        noteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            self?.note = nil
        }
    }
}
