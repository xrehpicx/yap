import Foundation

/// What happened to one note, to be written down.
///
/// `base` is the note it happened to, as it was last read from the file or handed over to be
/// written there. The keyboard may have written in the file since, and by this it is known what
/// (`YapNotesStore.save`). Without one, the note in the file is replaced.
public enum YapNoteChange: Equatable, Sendable {
    case put(YapNote, base: YapNote? = nil)
    case remove(UUID, base: YapNote? = nil)

    public var id: UUID {
        switch self {
        case .put(let note, _): return note.id
        case .remove(let id, _): return id
        }
    }
}

/// The notes laid side by side: a clean sheet first, then yours, the last touched nearest. They
/// keep their places while they are out, so nothing jumps as you write.
///
/// It is where Privacy Lock holds. A sealed desk has no notes on it, opens none, takes nothing,
/// and has nothing to save, so an empty sheet can never be written over a note it was not
/// allowed to show.
public struct YapNotesDesk: Sendable {
    /// Privacy Lock is on, or the notes could not be read: they are in their file, not here.
    public private(set) var isSealed: Bool
    /// Pinned first, then the one you touched last.
    public private(set) var notes: [YapNote] = []
    public private(set) var pages: [UUID] = []
    /// The clean sheet. It is not one of the notes until there is something on it.
    public private(set) var clean = YapNote()

    private var open: [UUID: YapNoteEditing] = [:]
    /// What is not written down yet: the last thing that happened to each note.
    private var changes: [UUID: YapNoteChange] = [:]
    /// The notes as they were last read, or handed over to be written: what the next change is to.
    private var written: [UUID: YapNote] = [:]
    private let clock: @Sendable () -> Int64

    /// A desk with nothing on it, sealed until the notes are read.
    public init(clock: @escaping @Sendable () -> Int64 = { YapNote.now() }) {
        isSealed = true
        self.clock = clock
    }

    public static func inOrder(_ one: YapNote, _ other: YapNote) -> Bool {
        one.isPinned != other.isPinned ? one.isPinned : one.updatedAtMillis > other.updatedAtMillis
    }

    public func find(_ id: UUID) -> YapNote? { notes.first { $0.id == id } }

    // MARK: - Privacy Lock

    /// Clears the desk. Returns what was written on it and not saved yet, to be saved first.
    /// Nothing of it stays here.
    public mutating func seal() -> [YapNoteChange] {
        guard !isSealed else { return [] }
        for id in open.keys { keep(id) }
        let unsaved = takeChanges()
        isSealed = true
        notes = []
        pages = []
        open = [:]
        written = [:]
        clean = YapNote()
        return unsaved
    }

    /// The notes are out again, as they were read from their file.
    public mutating func unseal(_ stored: [YapNote]) {
        guard isSealed else { return }
        isSealed = false
        notes = stored.sorted(by: Self.inOrder)
        written = Dictionary(notes.map { ($0.id, $0) }) { first, _ in first }
        lay()
    }

    /// The file as it is now: the keyboard may have written in it since it was read. What was
    /// written here and is not in the file yet stays as it is here. Every note keeps its place.
    ///
    /// Returns the open notes that are not what they were.
    @discardableResult
    public mutating func refresh(_ stored: [YapNote]) -> Set<UUID> {
        guard !isSealed else { return [] }
        let there = Set(stored.map(\.id))
        // An open note that is gone from the file is still in somebody's hands.
        let mine = notes.filter { changes[$0.id] != nil || (open[$0.id] != nil && !there.contains($0.id)) }
        let kept = Set(mine.map(\.id)).union(changes.keys)
        notes = (stored.filter { !kept.contains($0.id) } + mine).sorted(by: Self.inOrder)
        written = written.filter { kept.contains($0.key) }
        for note in notes where !kept.contains(note.id) { written[note.id] = note }
        var changed: Set<UUID> = []
        for note in notes where !kept.contains(note.id) && open[note.id]?.adopt(note) == true { changed.insert(note.id) }
        let all = Set(notes.map(\.id)), laid = Set(pages)
        pages.removeAll { $0 != clean.id && !all.contains($0) && open[$0] == nil }
        pages.insert(contentsOf: notes.map(\.id).filter { !laid.contains($0) }, at: min(1, pages.count))
        return changed
    }

    // MARK: - Writing

    /// Opens a note to write in: one of yours, or the clean sheet. `nil` for any other, and
    /// while sealed.
    public mutating func editing(_ id: UUID) -> YapNoteEditing? {
        guard !isSealed else { return nil }
        if let editing = open[id] { return editing }
        guard let note = find(id) ?? (id == clean.id ? clean : nil) else { return nil }
        let editing = YapNoteEditing(note, clock: clock)
        open[id] = editing
        return editing
    }

    /// Writes in an open note. `nil`, with nothing done, when it is not open.
    @discardableResult
    public mutating func edit<Result>(_ id: UUID, _ work: (inout YapNoteEditing) -> Result) -> Result? {
        // Through the subscript, so that it is changed where it is: it can hold a hundred undos.
        guard !isSealed, open[id] != nil else { return nil }
        return work(&open[id]!)
    }

    /// Keeps what is on page `id`. Once the clean sheet has something on it, another takes its
    /// place.
    public mutating func keep(_ id: UUID) {
        guard !isSealed, let note = open[id]?.current() else { return }
        put(note)
        if id == clean.id, !note.isBlank {
            clean = YapNote(paper: nextPaper, createdAtMillis: clock())
            pages.insert(clean.id, at: 0)
        }
    }

    /// Puts one note away: what was emptied goes, the rest is kept.
    public mutating func putAway(_ id: UUID) {
        guard !isSealed, let editing = open[id] else { return }
        if editing.isBlank { take(id) } else { keep(id) }
        open[id] = nil
    }

    /// All put away.
    public mutating func clear() {
        for id in Array(open.keys) { putAway(id) }
    }

    // MARK: - The Notes

    /// Lays them out afresh. Returns the page to start on: the last note touched, or the clean
    /// sheet.
    @discardableResult
    public mutating func lay() -> Int {
        guard !isSealed else { return 0 }
        clear()
        clean = YapNote(paper: nextPaper, createdAtMillis: clock())
        pages = [clean.id] + notes.map(\.id)
        guard let last = notes.max(by: { $0.updatedAtMillis < $1.updatedAtMillis }) else { return 0 }
        return pages.firstIndex(of: last.id) ?? 0
    }

    public mutating func pin(_ id: UUID) {
        guard !isSealed else { return }
        if open[id] != nil {
            open[id]?.isPinned.toggle()
            keep(id)
        } else if var note = find(id) {
            note.isPinned.toggle()
            put(note)
        }
    }

    /// Moves a draft along: done, open again, or `nil` to keep it as a note for good.
    public mutating func setDraft(_ id: UUID, _ draft: YapNoteDraft?) {
        guard !isSealed else { return }
        if open[id] != nil {
            open[id]?.draft = draft
            keep(id)
        } else if var note = find(id) {
            note.draft = draft
            put(note)
        }
    }

    /// Takes a note away. `putBack` undoes it.
    public mutating func remove(_ id: UUID) -> YapNote? {
        guard !isSealed else { return nil }
        // With the last of what was written on it.
        keep(id)
        open[id] = nil
        pages.removeAll { $0 == id && $0 != clean.id }
        return take(id)
    }

    public mutating func putBack(_ note: YapNote) {
        // It can be back already, with a line the keyboard wrote before it was gone from the file.
        guard !isSealed, find(note.id) == nil else { return }
        put(note)
        if !pages.contains(note.id) { pages.insert(note.id, at: min(1, pages.count)) }
    }

    /// The paper for the next note: one of the theme's, and not the same as the last one's.
    private var nextPaper: Int { Self.nextPaper(after: notes) }

    static func nextPaper(after notes: [YapNote]) -> Int {
        let last = notes.max { $0.createdAtMillis < $1.createdAtMillis }?.paper ?? -1
        return (last + 1) % YapNotePaper.themeCount
    }

    /// Keeps `note` as it is now. An empty one that was never kept is not worth it.
    private mutating func put(_ note: YapNote) {
        let old = find(note.id)
        if old == note || (old == nil && note.isBlank) { return }
        notes.removeAll { $0.id == note.id }
        let place = notes.firstIndex { Self.inOrder(note, $0) } ?? notes.count
        notes.insert(note, at: place)
        changes[note.id] = .put(note, base: written[note.id])
    }

    @discardableResult
    private mutating func take(_ id: UUID) -> YapNote? {
        guard let note = find(id) else { return nil }
        notes.removeAll { $0.id == id }
        changes[id] = .remove(id, base: written[id])
        return note
    }

    // MARK: - Saving

    public var hasChanges: Bool { !changes.isEmpty }

    /// What has to be written down, handed over once. Never anything while sealed.
    public mutating func takeChanges() -> [YapNoteChange] {
        guard !isSealed else { return [] }
        defer { changes = [:] }
        for case .put(let note, _) in changes.values { written[note.id] = note }
        return Array(changes.values)
    }
}
