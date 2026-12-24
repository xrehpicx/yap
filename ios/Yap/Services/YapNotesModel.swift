import Combine
import Foundation
import YapCore

/// The dictation a note is being spoken into with: the note, and the one session of it that may
/// write there (`YapNoteEditing.beginDictation`).
struct YapNoteDictation: Equatable {
    let noteID: UUID
    let token: UUID
}

/// The note that is open. Apart from `YapNotesModel`, so that a letter typed in it draws the page
/// again and not the wall behind it.
@MainActor
final class YapNotePageModel: ObservableObject {
    /// `nil` while no note is open, and under Privacy Lock.
    @Published fileprivate(set) var editing: YapNoteEditing?
    @Published fileprivate(set) var dictation: YapNoteDictation?
    /// What to say about a dictation that did not work out.
    @Published var message: String?
}

/// Yap's notes, for the screens that show them: the desk they are written on (`YapNotesDesk`) and
/// the file they are kept in (`YapNotesStore`).
///
/// They stay in the App Group. No widget is told of them, Spotlight is not, and no Mac is sent
/// any. Under Privacy Lock the desk is sealed: there is nothing here to show, and nothing to save
/// over what is in the file.
@MainActor
final class YapNotesModel: ObservableObject {
    /// Pinned first, then the one touched last.
    @Published private(set) var notes: [YapNote] = []
    /// There is nothing to show: Privacy Lock is on, or the notes could not be read.
    @Published private(set) var isSealed = true
    @Published private(set) var isPrivacyLocked: Bool
    /// The sheet a new note is started on.
    @Published private(set) var cleanSheetID: UUID
    @Published private(set) var couldNotRead = false
    /// The notes that are not in the file as they are here: there is no room for them, or it
    /// cannot be written now.
    @Published private(set) var unsaved: Set<UUID> = []
    /// The note that was just deleted, for as long as it can be put back.
    @Published private(set) var removed: YapNote?

    /// The notes that are no Scratchpad drafts.
    var kept: [YapNote] { notes.filter { $0.draft == nil } }
    /// The drafts the keyboard offers, and those that are done and can still be had back.
    var drafts: [YapNote] { notes.filter(\.isDraftInHand) }
    var doneDrafts: [YapNote] { notes.filter { $0.draft?.state == .done && !$0.isExpiredDraft() } }

    let page = YapNotePageModel()
    /// What was being said has lost its place: somebody wrote in the middle of it, or undid it.
    /// The microphone is to close now, and not at the next word.
    var onDictationLost: (() -> Void)?

    /// A note was deleted, and can no longer be put back.
    var onForgotten: ((UUID) -> Void)?

    private var desk = YapNotesDesk()
    private let writer: YapNotesWriter
    /// Somebody has looked at the notes since Yap was opened. Before that they are not read.
    private var isWanted = false
    private var saveTask: Task<Void, Never>?
    private var forgetTask: Task<Void, Never>?

    /// Typing changes a note several times a second.
    private static let saveDelay: Duration = .milliseconds(400)
    private static let putBackTime: Duration = .seconds(10)

    init(store: YapSharedStore, isPrivacyLocked: Bool) {
        writer = YapNotesWriter(store: YapNotesStore(store: store))
        self.isPrivacyLocked = isPrivacyLocked
        cleanSheetID = desk.clean.id
    }

    // MARK: - Reading & Privacy Lock

    /// Reads the notes, unless they are out already or Privacy Lock is on.
    func open() {
        isWanted = true
        guard !isPrivacyLocked, desk.isSealed else { return }
        do {
            desk.unseal(try writer.load())
            couldNotRead = false
        } catch {
            // Never "no notes": the page says so, and nothing can be written meanwhile.
            couldNotRead = true
            yapLog(.app, "notes.not_read", ["error": String(describing: error)])
        }
        publish()
        showUnsaved()
    }

    /// In the turn the lock changes. Coming on: what was typed is saved, and then none of it
    /// stays here.
    func setPrivacyLocked(_ locked: Bool) {
        guard locked != isPrivacyLocked else { return }
        isPrivacyLocked = locked
        guard locked else {
            writer.unseal()
            if isWanted { open() }
            return
        }
        saveTask?.cancel()
        forgetTask?.cancel()
        let changes = desk.seal()
        removed = nil
        couldNotRead = false
        page.editing = nil
        page.dictation = nil
        page.message = nil
        publish()
        writer.seal(changes)
        showUnsaved()
    }

    private func publish() {
        if notes != desk.notes { notes = desk.notes }
        if isSealed != desk.isSealed { isSealed = desk.isSealed }
        if cleanSheetID != desk.clean.id { cleanSheetID = desk.clean.id }
    }

    /// Yap Keyboard may have written in the notes. What was typed here is saved first, and then
    /// they are as the file has them. Nothing is read that nobody has looked at yet.
    func refresh() {
        guard !isPrivacyLocked, !desk.isSealed else { return }
        flush()
        guard let stored = try? writer.load() else { return }
        let changed = desk.refresh(stored)
        if let id = page.editing?.id, changed.contains(id) { page.editing = desk.editing(id) }
        publish()
        endLostDictation()
    }

    /// Something is about to be said for a note from Yap Keyboard. `nil` under Privacy Lock.
    ///
    /// - Parameter isDraft: the note is begun as a Scratchpad draft when it is not there yet.
    func listen(for id: UUID, asDraft isDraft: Bool = false) -> YapNoteSpeech? {
        isPrivacyLocked ? nil : writer.listen(for: id, asDraft: isDraft)
    }

    /// Writes down what was said for a note from Yap Keyboard. It may be any note, or a new one,
    /// and nobody need have looked at the notes. Returns what kept it out of the file, or `nil`.
    ///
    /// It goes into the file first, where Privacy Lock is asked, and only from there onto the
    /// desk: what a desk holds is saved even as the lock seals it, and this must not be. Nor may it
    /// be when the lock has been on since `listen`, and is off again.
    func add(_ text: String, for speech: YapNoteSpeech) -> YapNotesStoreError? {
        guard !isPrivacyLocked else { return .privacyLocked }
        flush()
        let error = writer.add(text, for: speech)
        if error == nil { refresh() }
        showUnsaved()
        return error
    }

    // MARK: - The Page

    /// Opens a note to write in. Returns `false` when there is no such note, or it may not be shown.
    @discardableResult
    func openPage(_ id: UUID) -> Bool {
        open()
        guard let editing = desk.editing(id) else {
            page.editing = nil
            return false
        }
        if editing.isBlank { desk.edit(id) { $0.startWithTitle() } }
        page.message = nil
        page.editing = desk.editing(id)
        return true
    }

    /// Puts the note away: an emptied one goes, the rest is written down now.
    func closePage(_ id: UUID) {
        if page.editing?.id == id {
            page.editing = nil
            page.dictation = nil
        }
        desk.putAway(id)
        publish()
        flush()
    }

    /// Writes in the open note. Returns it as it is then, or `nil` when it is not open any more.
    @discardableResult
    func edit(_ id: UUID, _ work: (inout YapNoteEditing) -> Void) -> YapNoteEditing? {
        guard page.editing?.id == id, desk.edit(id, work) != nil else { return nil }
        desk.keep(id)
        page.editing = desk.editing(id)
        if desk.hasChanges { saveSoon() }
        endLostDictation()
        return page.editing
    }

    private func endLostDictation() {
        guard page.dictation != nil, page.editing?.isSpeaking == false else { return }
        page.dictation = nil
        onDictationLost?()
    }

    // MARK: - The Wall

    func pin(_ id: UUID) {
        desk.pin(id)
        if page.editing?.id == id { page.editing = desk.editing(id) }
        publish()
        saveSoon()
    }

    /// Moves a Scratchpad draft along, or with `nil` keeps it as a note for good.
    func setDraft(_ id: UUID, _ state: YapNoteDraft.State?) {
        desk.setDraft(id, state.map { YapNoteDraft($0) })
        if page.editing?.id == id { page.editing = desk.editing(id) }
        publish()
        saveSoon()
    }

    func remove(_ id: UUID) {
        if page.editing?.id == id {
            page.editing = nil
            page.dictation = nil
        }
        guard let note = desk.remove(id) else { return publish() }
        // The one before it had its chance.
        if let before = removed { onForgotten?(before.id) }
        // Emptied first and then deleted: there is nothing to put back.
        removed = note.isBlank ? nil : note
        publish()
        saveSoon()
        forgetTask?.cancel()
        forgetTask = Task { [weak self] in
            try? await Task.sleep(for: Self.putBackTime)
            guard !Task.isCancelled else { return }
            self?.removed = nil
            self?.onForgotten?(id)
        }
    }

    func putBack() {
        guard let note = removed else { return }
        forgetTask?.cancel()
        removed = nil
        desk.putBack(note)
        publish()
        saveSoon()
    }

    // MARK: - Saving

    private func saveSoon() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled, let self else { return }
            self.publish()
            self.writer.save(self.desk.takeChanges()) { [weak self] _ in
                Task { @MainActor in self?.showUnsaved() }
            }
        }
    }

    /// Writes down what waits, before Yap goes away. Returns once it is written.
    func flush() {
        saveTask?.cancel()
        writer.saveNow(desk.takeChanges())
        showUnsaved()
    }

    private func showUnsaved() {
        let next = isPrivacyLocked ? [] : writer.unsaved
        if unsaved != next { unsaved = next }
    }

    // MARK: - Dictation

    /// Takes the words of a dictation in the open note, from here on. `nil` when it is not open.
    func beginDictation(in id: UUID) -> YapNoteDictation? {
        guard page.editing?.id == id, let token = desk.edit(id, { $0.beginDictation() }) else { return nil }
        let dictation = YapNoteDictation(noteID: id, token: token)
        page.editing = desk.editing(id)
        page.dictation = dictation
        page.message = nil
        return dictation
    }

    /// Everything heard so far. Returns `false`, with nothing written, when the session it is for
    /// is over: another note is open, this one was closed or sealed, or it is being spoken into
    /// again.
    @discardableResult
    func hear(_ text: String, in dictation: YapNoteDictation) -> Bool {
        guard page.dictation == dictation else { return false }
        var isHeard = false
        edit(dictation.noteID) { isHeard = $0.hear(text, token: dictation.token) }
        return isHeard
    }

    /// No more words will come. What was heard stays.
    func endDictation(_ dictation: YapNoteDictation, message: String? = nil) {
        guard page.dictation == dictation else { return }
        page.dictation = nil
        edit(dictation.noteID) { $0.endDictation(dictation.token) }
        page.message = message
    }
}
