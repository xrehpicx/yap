import Combine
import Foundation

/// The notes, on the keyboard: a list of them, the one that is open, and the line that is being
/// written for it.
///
/// It holds what is on the card and nothing else, and lets go of that when the card closes. The
/// notes themselves stay in their file (`YapNotesStore`), and every change is made there, off the
/// main thread, in the note as it is at that moment.
///
/// It is shut under Privacy Lock, and in every field that is not known to be an ordinary one: for
/// a password, a code or a card, or where the app does not say. Shut, it shows nothing, reads
/// nothing, writes nothing and hands nothing out. Privacy Lock also has it forget what was typed
/// and not written down yet. A field does not: that waits here, unseen, for an ordinary one.
///
/// Without Full Access there is no file. There is one note then, in memory, for as long as this
/// keyboard lives.
@MainActor
public final class YapNoteCardModel: ObservableObject {
    public enum Page: Equatable, Sendable {
        /// Shut, or not open.
        case closed
        case reading
        case list
        case note
        /// The file is there and cannot be read now. Never the same as no notes.
        case unreadable
    }

    /// The two sides of the list. What is on its way somewhere comes first.
    public enum Side: String, CaseIterable, Identifiable, Sendable {
        case drafts
        case notes

        public var id: String { rawValue }
        public var title: String { self == .drafts ? "Drafts" : "Notes" }
    }

    /// The line being written, on either side of the cursor. Not a Scratchpad draft, which is a note
    /// that has a `YapNoteDraft`.
    public struct Draft: Equatable, Sendable {
        public var before = ""
        public var after = ""
        /// Something to tick off.
        public var isBox = false
        public var text: String { before + after }
        public var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

        public init(before: String = "", after: String = "", isBox: Bool = false) {
            self.before = before
            self.after = after
            self.isBox = isBox
        }
    }

    /// The most notes on the list: the pinned ones and those touched last. The others are in Yap.
    public nonisolated static let maximumShelf = 100

    @Published public private(set) var page = Page.closed
    @Published public private(set) var shelf: [YapNoteSummary] = []
    /// The Scratchpad drafts that are not done, the one touched last first.
    @Published public private(set) var drafts: [YapNoteSummary] = []
    @Published public private(set) var side = Side.notes
    /// The user went to a side of their own accord, and is not taken to the other.
    private var hasChosenSide = false
    /// How many notes there are that the list has no room for.
    @Published public private(set) var unlisted = 0
    @Published public private(set) var card: YapNoteCard?
    /// The line that Insert is for. `nil` for the whole note.
    @Published public private(set) var selectedLine: Int?
    /// `nil` while nothing is being written.
    @Published public private(set) var draft: Draft?
    /// The note that is being spoken into.
    @Published public private(set) var dictating: UUID?
    /// One line about what was just done, or could not be.
    @Published public private(set) var message: String?
    @Published public private(set) var isPrivacyLocked = false
    /// The field is known to be one for anything. Off until somebody says so.
    @Published public private(set) var isFieldOrdinary = false
    /// The shared store can be read and written. Without Full Access it cannot.
    @Published public internal(set) var hasStorage: Bool

    /// Something was written in the file.
    public var onWrite: (() -> Void)?
    /// Looks at the field again. Not every app says at once that it has become another.
    public var lookAgain: (() -> Void)?

    private let store: YapSharedStore?
    private let work: YapKeyboardDrawerModel.Worker
    private let tickets = YapDrawerTickets()
    private let outbox = YapNoteOutbox()
    /// The note without Full Access.
    private var scratch = YapNote()
    private var messageTask: Task<Void, Never>?

    init(store: YapSharedStore?, worker: @escaping YapKeyboardDrawerModel.Worker) {
        self.store = store
        work = worker
        hasStorage = store != nil
        // Shut until the field is known.
        tickets.setLocked(true)
    }

    /// Notes may be shown, read, written and typed here.
    public var isOpenToNotes: Bool { !isPrivacyLocked && isFieldOrdinary }
    /// The one note there is, is in memory.
    public var isScratch: Bool { store?.isUsingFallbackContainer != false || !hasStorage }

    // MARK: - Shut and Open

    func setPrivacyLocked(_ isLocked: Bool) {
        guard isPrivacyLocked != isLocked else { return }
        if isLocked {
            // First of all, for work that is about to start.
            tickets.setLocked(true)
            forget()
        }
        isPrivacyLocked = isLocked
        if !isLocked { mayHaveOpened() }
    }

    func setFieldOrdinary(_ isOrdinary: Bool) {
        guard isFieldOrdinary != isOrdinary else { return }
        isFieldOrdinary = isOrdinary
        guard !isOrdinary else { return mayHaveOpened() }
        tickets.setLocked(true)
        // What was typed was typed somewhere else. It is kept, and is not to be seen.
        keepDraft()
        letGo()
    }

    private func mayHaveOpened() {
        guard isOpenToNotes else { return }
        tickets.setLocked(false)
        // What had to wait.
        if !outbox.isEmpty { write() }
    }

    /// Privacy Lock: nothing of any note stays here.
    private func forget() {
        outbox.clear()
        scratch = YapNote()
        draftNote = nil
        isDraftNoteADraft = false
        if draft != nil { draft = nil }
        if dictating != nil { dictating = nil }
        letGo()
    }

    /// What is on the card goes, and a read that is on its way is not taken.
    private func letGo() {
        tickets.letGo()
        if page != .closed { page = .closed }
        if !shelf.isEmpty { shelf = [] }
        if !drafts.isEmpty { drafts = [] }
        hasChosenSide = false
        if unlisted != 0 { unlisted = 0 }
        if card != nil { card = nil }
        if selectedLine != nil { selectedLine = nil }
        messageTask?.cancel()
        if message != nil { message = nil }
    }

    /// Privacy Lock may have come on in Yap a moment ago, without this keyboard having heard, and
    /// the field may be another. Asked for whatever a tap does.
    private func mayGoOn() -> Bool {
        lookAgain?()
        guard isOpenToNotes else { return false }
        guard !isScratch, let store else { return true }
        guard !YapDrawerSharedFiles(store: store).isPrivacyLocked else {
            onLockFound?()
            return false
        }
        return true
    }

    /// The saved settings have Privacy Lock on. The drawers are to go, and not this one alone.
    var onLockFound: (() -> Void)?

    // MARK: - Looking

    /// The drawer opened, on the list.
    func open() {
        guard isOpenToNotes else { return }
        if isScratch {
            show(YapNoteCard(scratch))
        } else {
            page = .reading
            // What could not be written the last time comes first.
            write()
            read(nil)
        }
    }

    /// The drawer closed. A line that was being written is written down.
    func close() {
        keepDraft()
        letGo()
    }

    public func openNote(_ id: UUID) {
        guard page == .list, (shelf + drafts).contains(where: { $0.id == id }) else { return }
        read(id)
    }

    /// A note with nothing on it, or on the drafts' side a draft. It is in the file once there is.
    public func openNewNote() {
        guard isOpenToNotes, !isScratch, page == .list else { return }
        show(YapNoteCard(YapNote(draft: side == .drafts ? YapNoteDraft() : nil)))
    }

    public func show(_ side: Side) {
        guard page == .list else { return }
        hasChosenSide = true
        if self.side != side { self.side = side }
    }

    /// The pad: a draft that is being spoken into, or is about to be. It need not be there yet.
    func openPad(_ id: UUID) {
        guard isOpenToNotes, !isScratch else { return }
        // Not the list that is still being read.
        tickets.letGo()
        show(YapNoteCard(YapNote(id: id, draft: YapNoteDraft())))
        read(id)
    }

    public func backToList() {
        guard isOpenToNotes, !isScratch, page == .note else { return }
        read(nil)
    }

    public func tryAgain() {
        guard page == .unreadable else { return }
        open()
    }

    /// Yap wrote in them: what is on the card is read again.
    public func refresh() {
        guard isOpenToNotes, !isScratch, page == .list || page == .note else { return }
        read(card?.id)
    }

    public func select(_ line: YapNoteLine) {
        guard page == .note, card?.lines.contains(line) == true else { return }
        selectedLine = selectedLine == line.id ? nil : line.id
    }

    private func show(_ next: YapNoteCard?) {
        if card?.id != next?.id || !(next?.lines.contains { $0.id == selectedLine } ?? false) { selectedLine = nil }
        if card != next { card = next }
        let nextPage = next == nil ? Page.list : .note
        if page != nextPage { page = nextPage }
    }

    // MARK: - Typing It Into the Field

    /// The line that is selected, or the whole note, to type. `nil`, with the card gone, once it
    /// may not be.
    public func textToInsert() -> String? {
        guard page == .note, mayGoOn(), page == .note, let card else { return nil }
        if let selectedLine {
            guard let line = card.lines.first(where: { $0.id == selectedLine }), !line.text.isEmpty else { return nil }
            return line.text
        }
        guard let text = card.text else {
            say("Too long to type here. Tap a line, or open it in Yap.")
            return nil
        }
        return text.isEmpty ? nil : text
    }

    // MARK: - Boxes

    /// Ticks a box, or clears it.
    public func tick(_ line: YapNoteLine) {
        guard page == .note, let id = card?.id, mayGoOn() else { return }
        change(id) { $0.ticking(line) }
    }

    // MARK: - Writing a Line

    /// The letters write a line for the open note from here on. Returns `false` when they may not.
    @discardableResult
    func beginDraft() -> Bool {
        guard page == .note, draft == nil, let card, mayGoOn(), page == .note else { return false }
        draftNote = card.id
        isDraftNoteADraft = card.draft != nil
        draft = Draft(isBox: card.endsInBox)
        return true
    }

    /// The note the draft is for.
    private(set) var draftNote: UUID?
    private var isDraftNoteADraft = false

    /// What is typed so far.
    public func type(before: String, after: String) {
        guard var next = draft else { return }
        next.before = before
        next.after = after
        if next != draft { draft = next }
    }

    public func setDraftIsBox(_ isBox: Bool) {
        if draft != nil, draft?.isBox != isBox { draft?.isBox = isBox }
    }

    /// The line is done, and the next one begins.
    public func nextLine() {
        guard let done = draft else { return }
        put(done)
        draft = Draft(isBox: done.isBox)
    }

    /// The line is done, and so is the writing.
    func keepDraft() {
        guard let done = draft else { return }
        put(done)
        draft = nil
    }

    private func put(_ line: Draft) {
        guard let id = draftNote, !line.isBlank else { return }
        let (text, isBox, isDraft) = (line.text, line.isBox, isDraftNoteADraft)
        // Taken out of a list of boxes on purpose, it is a plain line. Otherwise the note goes on
        // as it was: with a bullet, or the next number.
        change(id) { note in
            if isDraft, note.isBlank, !isBox { return note.drafting(text) }
            var next = note.adding(text, isBox: isBox ? true : YapNoteCard(note).endsInBox ? false : nil)
            // Not where it was made a note in Yap meanwhile.
            if isDraft, note.isBlank || note.draft != nil { next?.draft = YapNoteDraft() }
            return next
        }
    }

    // MARK: - Scratchpad Drafts

    /// Keeps `text` as a draft. `done` is called once it is in the file, and only then may it go
    /// from wherever it was. Where Privacy Lock has come on it is not called at all.
    public func saveDraft(_ text: String, id: UUID, done: @escaping @MainActor (_ isSaved: Bool) -> Void) {
        guard mayGoOn(), !isScratch else { return done(false) }
        run({ store in _ = try store.change([(id, { @Sendable in $0.drafting(text) })]) }) { model, outcome in
            switch outcome {
            case .done:
                model.onWrite?()
                model.refresh()
                done(true)
            case .shut: break
            case .locked: model.onLockFound?()
            case .failed: done(false)
            }
        }
    }

    /// What a draft says, to type, and how far along it is. `nil` when it is gone or too long. It is
    /// read from the file at this moment, and not at all once Privacy Lock is on.
    public func readDraft(_ id: UUID, done: @escaping @MainActor (_ found: (text: String, state: YapNoteDraft.State)?) -> Void) {
        guard mayGoOn(), !isScratch else { return }
        run({ store -> (String, YapNoteDraft.State)? in
            try autoreleasepool {
                guard let note = try store.load().first(where: { $0.id == id }),
                      let text = YapNoteCard(note).text, !text.isEmpty else { return nil }
                // One that was made a note in Yap is still what was dictated here.
                return (text, note.draft?.state ?? .open)
            }
        }) { model, outcome in
            switch outcome {
            case .done(let found): done(found)
            case .shut: break
            case .locked: model.onLockFound?()
            case .failed: done(nil)
            }
        }
    }

    /// The draft was pasted, is done, or is neither after all.
    public func mark(_ id: UUID, as state: YapNoteDraft.State) {
        guard mayGoOn(), !isScratch else { return }
        change(id) { $0.marked(state) }
    }

    // MARK: - Speaking

    /// The open note, to be spoken into. Yap has the microphone, and writes what it hears in the
    /// note itself. `nil` when that may not be, or there is nowhere to write it.
    public func noteToDictateInto() -> UUID? {
        guard page == .note, !isScratch, mayGoOn(), page == .note else { return nil }
        return card?.id
    }

    /// Yap listens for `note`, or for none any more: it has written down what it heard.
    public func setDictating(_ note: UUID?) {
        guard dictating != note else { return }
        dictating = note
        if note == nil { refresh() }
    }

    // MARK: - The File

    /// What comes of the notes for the card. The notes themselves never leave the worker.
    private struct Shown: Sendable {
        var shelf: [YapNoteSummary] = []
        var drafts: [YapNoteSummary] = []
        var unlisted = 0
        var card: YapNoteCard?

        /// - Parameters:
        ///   - note: the one to open.
        ///   - isDraft: what it is to begin as when it is not there.
        init(_ notes: [YapNote], opening note: UUID?, isDraft: Bool) {
            if let note {
                card = notes.first { $0.id == note }.map(YapNoteCard.init)
                    // One that nothing is written on yet, or that was deleted in Yap.
                    ?? YapNoteCard(YapNote(id: note, draft: isDraft ? YapNoteDraft() : nil))
            } else {
                drafts = notes.lazy.filter(\.isDraftInHand).prefix(YapNoteCardModel.maximumShelf).map(YapNoteSummary.init)
                let notes = notes.filter { $0.draft == nil }
                shelf = notes.prefix(YapNoteCardModel.maximumShelf).map(YapNoteSummary.init)
                unlisted = max(notes.count - YapNoteCardModel.maximumShelf, 0)
            }
        }
    }

    private enum Outcome<Value: Sendable>: Sendable {
        case done(Value)
        /// It was not started, or not finished: the notes were shut.
        case shut
        case locked
        case failed
    }

    private func read(_ note: UUID?) {
        let isDraft = note != nil && card?.id == note && card?.draft != nil
        run(onlyWhileOpen: true, { store in
            try autoreleasepool { Shown(try store.load(), opening: note, isDraft: isDraft) }
        }) { model, outcome in
            switch outcome {
            case .done(let shown): model.take(shown)
            case .shut: break
            case .locked: model.onLockFound?()
            case .failed:
                model.show(nil)
                model.shelf = []
                model.drafts = []
                model.page = .unreadable
            }
        }
    }

    private func take(_ shown: Shown) {
        if shelf != shown.shelf { shelf = shown.shelf }
        if drafts != shown.drafts { drafts = shown.drafts }
        if shown.card == nil, !hasChosenSide {
            // Whoever has no drafts comes for their notes, as before there were any.
            let next: Side = shown.drafts.isEmpty ? .notes : .drafts
            if side != next { side = next }
        }
        if unlisted != shown.unlisted { unlisted = shown.unlisted }
        show(shown.card)
    }

    private func change(_ id: UUID, _ work: @escaping @Sendable (YapNote) -> YapNote?) {
        outbox.add(id, work)
        write()
    }

    /// Writes down whatever waits.
    private func write() {
        guard isOpenToNotes, !outbox.isEmpty else { return }
        if isScratch {
            for change in outbox.take() { scratch = change.work(scratch) ?? scratch }
            outbox.settle()
            if page == .note { show(YapNoteCard(scratch)) }
            return
        }
        let outbox = outbox
        // Not only while the card is open: a line is written down as it closes.
        run({ store in
            let waiting = outbox.take()
            do {
                try store.change(waiting.map { ($0.id, $0.work) })
                outbox.settle()
            } catch {
                // With the notes shut, what is to become of it is up to what shut them.
                outbox.putBack(waiting)
                throw error
            }
        }, isStale: { !outbox.hasWaiting }) { model, outcome in
            switch outcome {
            case .done:
                model.onWrite?()
                model.refresh()
            case .shut: break
            case .locked: model.onLockFound?()
            case .failed: if model.page != .closed { model.say("Not saved yet") }
            }
        }
    }

    /// Does `job` with the notes' store, off the main thread, for as long as nobody shuts them.
    private func run<Value: Sendable>(
        onlyWhileOpen: Bool = false, _ job: @escaping @Sendable (YapNotesStore) throws -> Value,
        isStale: @escaping @Sendable () -> Bool = { false },
        finish: @escaping @MainActor (YapNoteCardModel, Outcome<Value>) -> Void
    ) {
        guard let store else { return }
        let (tickets, asked) = (tickets, tickets.now)
        work { [weak self] in
            guard !onlyWhileOpen || tickets.isCurrent(asked), !isStale() else { return }
            let settings = YapDrawerSharedFiles(store: store)
            let generation = settings.unlockedGeneration()
            // From here to the end of the job it may not have been on, not even for a moment.
            let isAllowed: @Sendable () -> Bool = {
                tickets.isUnlocked(since: asked) && generation != nil && settings.unlockedGeneration() == generation
            }
            let outcome: Outcome<Value>
            do {
                outcome = .done(try job(YapNotesStore(containerURL: store.containerURL) { !isAllowed() }))
            } catch YapNotesStoreError.privacyLocked {
                outcome = tickets.isUnlocked(since: asked) ? .locked : .shut
            } catch {
                outcome = .failed
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, tickets.isUnlocked(since: asked), !onlyWhileOpen || tickets.isCurrent(asked) else { return }
                    finish(self, outcome)
                }
            }
        }
    }

    // MARK: - Messages

    func say(_ text: String) {
        message = text
        messageTask?.cancel()
        messageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            self?.message = nil
        }
    }
}

/// What was done to the notes and is not in the file yet, in the order it was done. What cannot be
/// written stays and goes with the next, and Privacy Lock empties it.
private final class YapNoteOutbox: @unchecked Sendable {
    struct Change: Sendable {
        let id: UUID
        let work: @Sendable (YapNote) -> YapNote?
    }

    private let lock = NSLock()
    private var waiting: [Change] = []
    /// Goes up when it is emptied: what was taken out before that does not come back.
    private var emptied = 0
    private var takenAt = 0

    /// Somebody has them in hand.
    private var isOut = false

    var isEmpty: Bool { lock.withLock { waiting.isEmpty && !isOut } }
    var hasWaiting: Bool { lock.withLock { !waiting.isEmpty } }

    func add(_ id: UUID, _ work: @escaping @Sendable (YapNote) -> YapNote?) {
        lock.withLock { waiting.append(Change(id: id, work: work)) }
    }

    func take() -> [Change] {
        lock.withLock {
            defer { waiting = [] }
            takenAt = emptied
            isOut = true
            return waiting
        }
    }

    /// They are in the file.
    func settle() { lock.withLock { isOut = false } }

    func putBack(_ changes: [Change]) {
        lock.withLock {
            isOut = false
            if takenAt == emptied { waiting = changes + waiting }
        }
    }

    func clear() {
        lock.withLock {
            waiting = []
            emptied += 1
        }
    }
}
