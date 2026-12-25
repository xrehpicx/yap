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
    case notes
    case stickers

    public var id: String { rawValue }

    /// Holds something the user copied, wrote or made. Privacy Lock takes these away.
    public var isPrivate: Bool { self == .clipboard || self == .notes || self == .stickers }

    public var title: String {
        switch self {
        case .emoji: return "Emoji"
        case .kaomoji: return "Kaomoji"
        case .clipboard: return "Clipboard"
        case .notes: return "Notes"
        case .stickers: return "Stickers"
        }
    }

    public var symbolName: String {
        switch self {
        case .emoji: return "face.smiling"
        case .kaomoji: return "textformat"
        case .clipboard: return "doc.on.clipboard"
        case .notes: return "note.text"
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
final class YapDrawerTickets: @unchecked Sendable {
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
/// closed, or after Privacy Lock went on, is dropped. Without Full Access there is nothing to
/// read, and the emoji that are picked are remembered for as long as the keyboard lives.
@MainActor
public final class YapKeyboardDrawerModel: ObservableObject {
    /// The drawer over the keys. `nil` when the keys are showing.
    @Published public private(set) var open: YapKeyboardDrawer?
    @Published public private(set) var isPrivacyLocked = false
    /// The section of the emoji grid that is looked at. Not published: scrolling changes it, and
    /// the keyboard is not drawn again for that. `emojiJump` says when the grid has to go there.
    public private(set) var emojiCategory = YapEmojiCategory.smileys
    @Published public private(set) var emojiJump = 0
    /// What the Recent section shows. Made when the emoji drawer opens.
    @Published public private(set) var emojiShelf = YapEmojiShelf()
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
    /// Most recent / newly added stickers shown alongside recent emoji inside the Emoji picker's
    /// `RECENT` section (mirroring native iOS). Always empty under Privacy Lock or without storage.
    @Published public private(set) var recentStickers: [YapCustomSticker] = []
    /// When the emoji drawer is open, whether the user tapped the inline Stickers tab on its
    /// category bar (matching native iOS's Emoji & Stickers picker). Always `false` under Privacy Lock.
    @Published public private(set) var showsStickersInEmoji = false
    /// One line about what was just done, or could not be.
    @Published public private(set) var note: String?
    /// The shared store can be read and written. Without Full Access it cannot.
    @Published public var hasStorage: Bool {
        didSet {
            if notes.hasStorage != hasStorage { notes.hasStorage = hasStorage }
            if !hasStorage, oldValue {
                if !clipboard.isEmpty { clipboard = [] }
                if !stickers.isEmpty { stickers = [] }
                if !recentStickers.isEmpty { recentStickers = [] }
                isRecentStickersOutdated = false
                if showsStickersInEmoji { showsStickersInEmoji = false }
                if open == .emoji { restock() }
            }
        }
    }
    /// What the notes drawer shows. It has the letters write a line, too, with no drawer open.
    public let notes: YapNoteCardModel
    /// The field is known to be one where notes may be shown: `setField`.
    @Published public private(set) var offersNotes = false
    /// The letters write a line for a note. Here as well as in `notes`, whose every letter is
    /// published: the keyboard is not drawn again for each.
    @Published public private(set) var isJotting = false
    private var jotting: AnyCancellable?

    /// Runs work that touches the disk, off the main thread and one after another.
    public typealias Worker = @Sendable (@escaping @Sendable () -> Void) -> Void

    private let store: YapSharedStore?
    private let work: Worker
    /// A new one is given out whenever what is held is let go, so that an older read is not
    /// made any more, or not taken.
    private let tickets = YapDrawerTickets()
    private var noteTask: Task<Void, Never>?
    private var lastDrawer = YapKeyboardDrawer.emoji

    /// The user went to a section of their own accord, and is not taken to another. A jump of the
    /// grid is one they asked for then, and may be seen.
    public private(set) var hasChosenCategory = false
    /// There are emoji of the user's own, or it is not known yet: the drawer opens on them, and
    /// does not show something else for the moment it takes to read them.
    private var expectsOwnEmoji = true
    /// Something was picked or pinned since the Recent section was put in order.
    private var isShelfOutdated = false
    /// A sticker was used while looking at Recent; defer re-sorting `recentStickers` until they leave.
    private var isRecentStickersOutdated = false
    /// What was picked and pinned while the kept emoji are being read: what comes back does not
    /// have it yet. `nil` when none are.
    private var changedWhileReading: [(inout YapEmojiRecents, inout YapEmojiFavourites) -> Void]?
    private var shelfReads = 0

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
        notes = YapNoteCardModel(store: store, worker: work)
        notes.onLockFound = { [weak self] in
            self?.setPrivacyLocked(true)
            // It may be over already. What was here went all the same.
            if let store, YapDrawerSharedFiles(store: store).unlockedGeneration() != nil { self?.setPrivacyLocked(false) }
        }
        notes.onWrite = { store?.postIfNotifying(.notesChanged) }
        jotting = notes.$draft.map { $0 != nil }.removeDuplicates().sink { [weak self] isJotting in
            if self?.isJotting != isJotting { self?.isJotting = isJotting }
        }
    }

    public var available: [YapKeyboardDrawer] {
        YapKeyboardDrawer.available(isPrivacyLocked: isPrivacyLocked).filter { $0 != .notes || offersNotes }
    }

    /// The tabs to show, as the user arranged them. There is always one.
    public func tabs(_ layout: YapDrawerTabLayout) -> [YapKeyboardDrawer] {
        let available = available
        let shown = layout.tabs(isPrivacyLocked: isPrivacyLocked).filter(available.contains)
        return shown.isEmpty ? Array(layout.all.filter(available.contains).prefix(1)) : shown
    }

    /// Which kind of field the cursor is in. Notes are the user's own words, and are only out where
    /// it is known to be an ordinary one: where an app does not say, it may be a password's.
    public func setField(_ sensitivity: YapFieldSensitivity) {
        let isOrdinary = sensitivity == .ordinary
        notes.setFieldOrdinary(isOrdinary)
        guard offersNotes != isOrdinary else { return }
        offersNotes = isOrdinary
        if !isOrdinary, open == .notes { close() }
    }

    /// Scratchpad drafts may be written and shown here: there is a file for them, Privacy Lock is
    /// off, and the field is known to be an ordinary one. Whoever does something asks again.
    public var offersDrafts: Bool { offersNotes && !isPrivacyLocked && hasStorage && !notes.isScratch }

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
        if drawer == .emoji { enterEmoji() }
        load(drawer)
    }

    /// The Scratchpad, open on one draft: what is said into it shows there. It need not be there yet.
    public func openDraft(_ id: UUID) {
        guard offersDrafts else { return }
        show(.notes)
        notes.openPad(id)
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
        notes.setPrivacyLocked(isLocked)
        isPrivacyLocked = isLocked
        if isLocked {
            letGo(ofEverything: true)
            if open?.isPrivate == true { open = nil }
            if lastDrawer.isPrivate { lastDrawer = .emoji }
        } else if let open {
            load(open)
        } else if searchQuery != nil {
            loadShelf()
        }
        if let searchQuery { search(for: searchQuery) }
    }

    /// - Parameter ofEverything: Privacy Lock went on, or the user asked for it to be forgotten.
    ///   Otherwise what can be read again goes, and without Full Access the emoji cannot.
    private func letGo(ofEverything: Bool = false) {
        tickets.letGo()
        notes.close()
        changedWhileReading = nil
        expectsOwnEmoji = !ofEverything && (expectsOwnEmoji || hasOwnRecents)
        if ofEverything || canStoreEmoji {
            // The tone stays for the next time it is opened, but not where all is to be forgotten.
            let none = YapEmojiRecents(preferredSkinTone: ofEverything ? .standard : recents.preferredSkinTone)
            if recents != none { recents = none }
            if favourites != YapEmojiFavourites() { favourites = YapEmojiFavourites() }
        }
        if !clipboard.isEmpty { clipboard = [] }
        if !stickers.isEmpty { stickers = [] }
        if !recentStickers.isEmpty { recentStickers = [] }
        isRecentStickersOutdated = false
        if showsStickersInEmoji { showsStickersInEmoji = false }
        if emojiCategory == .recents {
            emojiCategory = .smileys
            emojiJump += 1
        }
        if ofEverything, open == .emoji {
            restock()
        } else if !emojiShelf.emoji.isEmpty {
            emojiShelf.emoji = []
        }
        noteTask?.cancel()
        if note != nil { note = nil }
    }

    private func load(_ drawer: YapKeyboardDrawer) {
        // They have something to show without Full Access too.
        if drawer == .notes { return notes.open() }
        guard let store, hasStorage else { return }
        switch drawer {
        case .emoji:
            loadShelf()
        case .kaomoji, .notes:
            break
        case .clipboard:
            run(onlyWhileOpen: true, { YapClipboardHistoryStore(store: store).items() }) { model, items in model.clipboard = items }
        case .stickers:
            run(onlyWhileOpen: true, { YapCustomStickerStore(store: store).stickers() }) { model, stickers in
                guard !YapDrawerSharedFiles(store: store).isPrivacyLocked else {
                    model.setPrivacyLocked(true)
                    return
                }
                guard model.open == .stickers, !model.isPrivacyLocked, model.hasStorage else { return }
                model.stickers = stickers
            }
        }
    }

    /// The emoji of the user's own, plus saved stickers for the Emoji `RECENT` section (when unlocked).
    private func loadShelf() {
        guard let store, hasStorage else { return }
        shelfReads += 1
        changedWhileReading = []
        let read = shelfReads
        let loadStickers = open == .emoji && !isPrivacyLocked
        run(onlyWhileOpen: true, {
            (
                YapEmojiRecentsStore(store: store).load(),
                YapEmojiFavouritesStore(store: store).load(),
                loadStickers ? YapCustomStickerStore(store: store).stickers() : []
            )
        }) { model, kept in
            guard model.shelfReads == read else { return }
            if YapDrawerSharedFiles(store: store).isPrivacyLocked {
                model.setPrivacyLocked(true)
                return
            }
            (model.recents, model.favourites) = (kept.0, kept.1)
            for change in model.changedWhileReading ?? [] { change(&model.recents, &model.favourites) }
            model.changedWhileReading = nil
            let wasEmpty = model.emojiShelf.emoji.isEmpty && model.recentStickers.isEmpty
            if model.open == .emoji, !model.isPrivacyLocked, model.hasStorage {
                model.stickers = kept.2
                model.restockRecentStickers()
            } else {
                if !model.recentStickers.isEmpty { model.recentStickers = [] }
            }
            model.expectsOwnEmoji = model.hasOwnRecents
            if model.open == .emoji { model.showOwnEmoji(wasEmpty: wasEmpty) }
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

    /// Switches the inline Stickers panel inside the emoji picker on or off (fail-closed under
    /// Privacy Lock, re-checking persisted settings whenever storage is available).
    public func showStickersInEmoji(_ show: Bool) {
        let unlocked = hasStorage ? mayUsePrivateContent() : !isPrivacyLocked
        let allowed = show && open == .emoji && unlocked
        guard showsStickersInEmoji != allowed else { return }
        showsStickersInEmoji = allowed
        if allowed {
            guard let store, hasStorage else { return }
            run(onlyWhileOpen: true, { YapCustomStickerStore(store: store).stickers() }) { model, stickers in
                guard !YapDrawerSharedFiles(store: store).isPrivacyLocked else {
                    model.setPrivacyLocked(true)
                    return
                }
                guard model.open == .emoji, !model.isPrivacyLocked, model.hasStorage else { return }
                model.stickers = stickers
                if model.showsStickersInEmoji || model.emojiCategory != .recents {
                    model.restockRecentStickers()
                    model.restock()
                } else {
                    model.isRecentStickersOutdated = true
                }
            }
        } else if open != .emoji, !stickers.isEmpty {
            stickers = []
            recentStickers = []
        }
    }

    /// Takes the grid to a section.
    public func select(_ category: YapEmojiCategory) {
        if showsStickersInEmoji { showStickersInEmoji(false) }
        nowShowing(category)
        emojiJump += 1
    }

    /// The grid is at a section: it was scrolled there, or its tab was tapped. Once nobody looks at
    /// Recent any more, what was picked from it takes its place in it.
    public func nowShowing(_ category: YapEmojiCategory) {
        emojiCategory = category
        hasChosenCategory = true
        if category != .recents {
            if isShelfOutdated { restock() }
            if isRecentStickersOutdated { restockRecentStickers() }
        }
    }

    private var hasOwnEmoji: Bool {
        !recents.entries.isEmpty || !favourites.pinned.isEmpty || !favourites.uses.isEmpty
    }

    private var hasOwnRecents: Bool {
        hasOwnEmoji || (!isPrivacyLocked && !recentStickers.isEmpty)
    }

    private var canStoreEmoji: Bool { store != nil && hasStorage }

    /// The drawer opens on the user's own emoji (or recent stickers) where there are any.
    private func enterEmoji() {
        hasChosenCategory = false
        if !hasOwnRecents, expectsOwnEmoji, canStoreEmoji, !isPrivacyLocked {
            // They are being read. What everyone gets is not shown for that moment.
            emojiShelf.emoji = []
            emojiShelf.isOwn = true
            emojiCategory = .recents
            emojiJump += 1
        } else {
            showOwnEmoji()
        }
    }

    private func showOwnEmoji(wasEmpty: Bool? = nil) {
        let priorEmpty = wasEmpty ?? (emojiShelf.emoji.isEmpty && recentStickers.isEmpty)
        restock()
        let first = hasOwnRecents ? YapEmojiCategory.recents : .smileys
        guard !hasChosenCategory else { return }
        let hasNow = !emojiShelf.emoji.isEmpty || !recentStickers.isEmpty
        if emojiCategory != first || (first == .recents && priorEmpty && hasNow) {
            emojiCategory = first
            emojiJump += 1
        }
    }

    private func restockRecentStickers() {
        isRecentStickersOutdated = false
        let next = (!isPrivacyLocked && hasStorage) ? YapCustomStickerStore.orderedForRecents(stickers) : []
        if recentStickers != next { recentStickers = next }
    }

    /// Puts the Recent section in order.
    private func restock() {
        isShelfOutdated = false
        var shelf = YapEmojiShelf()
        let ownEmoji = favourites.recentShelf(recents.recent)
        let hasStickers = !isPrivacyLocked && hasStorage && !recentStickers.isEmpty
        shelf.isOwn = !ownEmoji.isEmpty || hasStickers
        shelf.emoji = ownEmoji.isEmpty
            ? YapEmojiFavourites.starters.compactMap { YapEmojiCatalog.shared.emoji(for: $0) }
            : ownEmoji
        if emojiShelf != shelf { emojiShelf = shelf }
    }

    /// What it shows is no longer in order. It is put right now, or when nobody looks at it.
    private func outdateShelf() {
        isShelfOutdated = true
        if open == .emoji, emojiCategory != .recents { restock() }
    }

    public func select(_ group: YapTextGlyphGroup) {
        if glyphGroup != group { glyphGroup = group }
    }

    /// The tabs of the emoji drawer, and the sections of its grid. Recent is always the first:
    /// with nothing of the user's own in it, it has what everyone gets.
    public var emojiCategories: [YapEmojiCategory] { YapEmojiCategory.allCases }

    /// The emoji of the section that is looked at, and of no other. The catalog is made the first
    /// time this is asked for.
    public var shownEmoji: [YapEmoji] {
        emojiCategory == .recents ? emojiShelf.emoji : YapEmojiCatalog.shared.emoji(in: emojiCategory)
    }

    /// The tones emoji are shown and typed in. Under Privacy Lock that is the standard one for all
    /// of them: the user's own says something of them.
    public var skinTones: YapEmojiSkinTones { isPrivacyLocked ? YapEmojiSkinTones() : recents.skinTones }

    /// What a tap on an emoji types: in the skin tone the user picks it in.
    public func text(for emoji: YapEmoji) -> String { skinTones.text(for: emoji) }

    /// An emoji was typed. It is remembered at once, and saved where that can be done. The Recent
    /// section stays as it is while it is looked at, so that nothing moves under the finger.
    /// Under Privacy Lock nothing is remembered.
    ///
    /// - Parameter tone: a skin tone that was picked for it, which it keeps.
    public func picked(_ character: String, tone: YapEmojiSkinTone? = nil) {
        guard !isPrivacyLocked else { return }
        remember { recents, favourites in
            recents.record(character)
            if let tone { recents.setSkinTone(tone, for: character) }
            favourites.used(character)
        }
        guard let store, hasStorage else { return }
        let (tickets, asked) = (tickets, tickets.now)
        work { [weak self] in
            _ = try? YapEmojiRecentsStore(store: store).record(character, tone: tone)
            try? YapEmojiFavouritesStore(store: store).record(character)
            // Neither kept it if Privacy Lock is on and this keyboard has not heard: it does now.
            guard YapDrawerSharedFiles(store: store).isPrivacyLocked else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, tickets.isUnlocked(since: asked) else { return }
                    self.setPrivacyLocked(true)
                    if YapDrawerSharedFiles(store: store).unlockedGeneration() != nil { self.setPrivacyLocked(false) }
                }
            }
        }
    }

    /// The user picked or pinned something. It counts from now on, and the grid stays where it is.
    private func remember(_ change: @escaping (inout YapEmojiRecents, inout YapEmojiFavourites) -> Void) {
        change(&recents, &favourites)
        expectsOwnEmoji = true
        changedWhileReading?.append(change)
        if open == .emoji { hasChosenCategory = true }
        outdateShelf()
    }

    // MARK: Writing in a Note

    /// From the notes drawer to the letters, which write a line for the open note now.
    public func beginJotting() {
        guard open == .notes, notes.beginDraft() else { return }
        open = nil
    }

    /// The line is written down, and the note is there again.
    public func endJotting() {
        guard notes.draft != nil else { return }
        notes.keepDraft()
        guard open == nil, available.contains(.notes) else { return }
        if notes.page == .note { open = .notes } else { show(.notes) }
    }

    // MARK: Looking for an Emoji

    /// From the emoji drawer to the letters, which look for one now.
    public func beginSearch() {
        guard open == .emoji else { return }
        open = nil
        search(for: "")
    }

    /// What was typed so far. With nothing typed there are the emoji to have at hand.
    public func search(for query: String) {
        let found = query.allSatisfy(\.isWhitespace)
            ? favourites.shelf(atLeast: Self.shelfCount, recents: recents.recent)
            // Of two that are found as well as each other, a pinned one is first, then the one
            // that was picked last, then the one that is used most.
            : YapEmojiCatalog.shared.search(query, recents: favourites.pinned + recents.recent + favourites.mostUsed)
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
        guard open == nil, searchQuery == nil, notes.draft == nil else { return }
        loadShelf()
    }

    /// The favourites over the bar, from the key at `key`. Under Privacy Lock those that everyone
    /// gets, and none can be pinned.
    public func ribbon(over row: CGRect, key: CGFloat, openedAt: TimeInterval) -> YapEmojiRibbon {
        // What was read a moment ago is not shown on the strength of that alone.
        // Without Full Access there is what was picked since this keyboard came up.
        let canPin = mayUsePrivateContent(), isOwn = canPin || (!isPrivacyLocked && !canStoreEmoji)
        let mine = isOwn ? favourites : YapEmojiFavourites()
        return YapEmojiRibbon(
            row: row, key: key,
            favourites: mine.favourites(YapEmojiRibbon.slotCount(width: row.width), recents: isOwn ? recents.recent : []),
            pinned: mine.pinned, canPin: canPin, openedAt: openedAt
        )
    }

    /// Whether emoji can be pinned: not under Privacy Lock, and not without Full Access.
    public var canPinEmoji: Bool { canStoreEmoji && !isPrivacyLocked }

    /// A pin came down onto an emoji, or off it. Returns whether that is so: Privacy Lock may
    /// have gone on.
    @discardableResult
    public func setPinned(_ isPinned: Bool, _ emoji: YapEmoji) -> Bool {
        guard mayUsePrivateContent(), let store else { return false }
        remember { _, favourites in favourites.setPinned(isPinned, emoji.character) }
        work { try? YapEmojiFavouritesStore(store: store).setPinned(isPinned, emoji.character) }
        return true
    }

    /// The ribbon is rolled up, and what was read for it is let go of.
    public func endRibbon() {
        if open == nil, searchQuery == nil, notes.draft == nil { letGo() }
    }

    /// "Reset Keyboard Dictionary": the pins, the counts, the recent ones and every skin tone go,
    /// here and from both files. A read from before is dropped, and what is on screen is read again.
    public func forgetFavourites() {
        letGo(ofEverything: true)
        if let store {
            work {
                try? YapEmojiFavouritesStore(store: store).clear()
                _ = try? YapEmojiRecentsStore(store: store).clear()
            }
        }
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
        guard (open == .stickers || (open == .emoji && showsStickersInEmoji)), mayUsePrivateContent(), let store else { return }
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
            model.restockRecentStickers()
            if model.open == .emoji { model.restock() }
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
        }) { model, stickers in
            guard !YapDrawerSharedFiles(store: store).isPrivacyLocked else {
                model.setPrivacyLocked(true)
                return
            }
            model.stickers = stickers
            model.restockRecentStickers()
            if model.open == .emoji { model.restock() }
        }
    }

    /// Records that a sticker was tapped so it moves to the front of Emoji `RECENT` (deferred
    /// while the user is actively looking at `RECENT`, so nothing shifts under their finger).
    /// Fail-closed under Privacy Lock.
    public func used(_ sticker: YapCustomSticker, now: Date = Date()) {
        guard mayUsePrivateContent(), let store,
              let index = stickers.firstIndex(where: { $0.id == sticker.id }) else { return }
        stickers[index].lastUsedAt = now
        expectsOwnEmoji = true
        if open == .emoji, emojiCategory == .recents, !showsStickersInEmoji {
            isRecentStickersOutdated = true
        } else {
            restockRecentStickers()
        }
        let (tickets, asked) = (tickets, tickets.now)
        work { [weak self] in
            try? YapCustomStickerStore(store: store).recordUsed(id: sticker.id, now: now)
            guard YapDrawerSharedFiles(store: store).isPrivacyLocked else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, tickets.isUnlocked(since: asked) else { return }
                    self.setPrivacyLocked(true)
                    if YapDrawerSharedFiles(store: store).unlockedGeneration() != nil { self.setPrivacyLocked(false) }
                }
            }
        }
    }

    /// A text sticker's text, to type. `nil` for a picture, and under Privacy Lock.
    public func textToInsert(_ sticker: YapCustomSticker) -> String? {
        guard mayUsePrivateContent(), stickers.contains(where: { $0.id == sticker.id }) else { return nil }
        return sticker.text
    }

    /// A sticker's picture, read and decoded off the main thread, one at a time, each time it
    /// is asked for: how many are kept is the view's to bound. Re-checks persisted Privacy Lock
    /// before reading, after decoding, and on delivery (fail-closed), and always calls `finish`
    /// (`nil` on cancellation or lock) so callers never leak pending decode state.
    public func loadImage<Value: Sendable>(
        _ sticker: YapCustomSticker, decode: @escaping @Sendable (Data) -> Value?,
        finish: @escaping @MainActor (Value?) -> Void
    ) {
        guard mayUsePrivateContent(), let store else {
            finish(nil)
            return
        }
        let settings = YapDrawerSharedFiles(store: store)
        guard let generation = settings.unlockedGeneration() else {
            setPrivacyLocked(true)
            finish(nil)
            return
        }
        let (tickets, asked) = (tickets, tickets.now)
        work { [weak self] in
            let isStillAllowed = {
                tickets.isCurrent(asked) && tickets.isUnlocked(since: asked) && settings.unlockedGeneration() == generation
            }
            guard isStillAllowed() else {
                let lockedNow = settings.unlockedGeneration() != generation
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        finish(nil)
                        if lockedNow, let self, tickets.isUnlocked(since: asked) {
                            self.setPrivacyLocked(true)
                            if settings.unlockedGeneration() != nil { self.setPrivacyLocked(false) }
                        }
                    }
                }
                return
            }
            let decoded = YapCustomStickerStore(store: store).imageData(for: sticker).flatMap(decode)
            let allowedAfter = isStillAllowed()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, allowedAfter, isStillAllowed(), !self.isPrivacyLocked, self.hasStorage else {
                        finish(nil)
                        if let self, settings.unlockedGeneration() != generation, tickets.isUnlocked(since: asked) {
                            self.setPrivacyLocked(true)
                            if settings.unlockedGeneration() != nil { self.setPrivacyLocked(false) }
                        }
                        return
                    }
                    finish(decoded)
                }
            }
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
