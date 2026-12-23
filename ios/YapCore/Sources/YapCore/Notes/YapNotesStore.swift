import Foundation

public enum YapNotesStoreError: Error, Equatable, Sendable {
    /// Privacy Lock is on, or there is no telling whether it is. Nothing was read.
    case privacyLocked
    /// The file cannot be read or written now. Nothing in it was changed.
    case storage(YapDrawerStorageError)
}

/// The notes in the App Group, in one file that cannot be opened while the iPhone is locked.
///
/// They stay there. No widget reads them, Spotlight is not told of them, and nothing here is in
/// what is synced with a Mac.
///
/// Reading asks Privacy Lock first. Writing does not, because all there is to write is what
/// `YapNotesDesk` hands over, and a sealed desk hands over nothing: what was typed in the
/// moment before the lock came on still has to be saved after it did.
public struct YapNotesStore: Sendable {
    static let folderName = "Notes"
    static let fileName = "notes.json"
    static let setAsidePrefix = "notes-unreadable-"
    /// Thousands of pages, and little enough for the keyboard to hold.
    static let maximumBytes = 4 * 1_024 * 1_024

    let file: YapProtectedJSONFile<[YapNote]>
    private let isPrivacyLocked: @Sendable () -> Bool

    /// The notes of a shared store, behind its Privacy Lock.
    public init(store: YapSharedStore) {
        self.init(containerURL: store.containerURL) { YapDrawerSharedFiles(store: store).isPrivacyLocked }
    }

    /// - Parameter isPrivacyLocked: asked again every time, so a lock that was just turned on
    ///   counts at once.
    public init(containerURL: URL, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        self.init(containerURL: containerURL, protector: .disk, isPrivacyLocked: isPrivacyLocked)
    }

    init(containerURL: URL, protector: YapDrawerProtector, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        file = YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: Self.folderName, protector: protector),
            name: Self.fileName, maximumBytes: Self.maximumBytes
        )
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// Every note, pinned first, then the one touched last. An error is never "no notes".
    public func load() throws -> [YapNote] {
        guard !isPrivacyLocked() else { throw YapNotesStoreError.privacyLocked }
        let notes = try settingAsideWhatMakesNoSense {
            // Asked once more with the file open: it can have come on while this waited.
            try file.load { isPrivacyLocked() ? nil : $0 }
        }
        guard let notes else { return [] }
        guard let notes else { throw YapNotesStoreError.privacyLocked }
        return notes.sorted(by: YapNotesDesk.inOrder)
    }

    /// Writes down what happened to some of the notes. Every other note in the file is left as
    /// it is there, whoever wrote it.
    public func save(_ changes: [YapNoteChange]) throws {
        guard !changes.isEmpty else { return }
        try settingAsideWhatMakesNoSense {
            _ = try file.update(default: []) { notes in
                let changed = Set(changes.map(\.id))
                notes.removeAll { changed.contains($0.id) }
                for case .put(let note) in changes { notes.append(note) }
                notes.sort(by: YapNotesDesk.inOrder)
            }
        }
    }

    /// Changes some of the notes as they are in the file at this moment, in one step, and returns
    /// all of them. For the keyboard, which holds no note for long enough to write a whole one.
    ///
    /// Unlike `save` it asks Privacy Lock, before the file is touched and again with it open:
    /// nothing is read or written once the lock is on.
    ///
    /// - Parameter changes: what is to become of each note. It is handed an empty one for a note
    ///   that is not there, and that is only kept with something on it. `nil` leaves the note as
    ///   it is.
    @discardableResult
    func change(_ changes: [(id: UUID, work: @Sendable (YapNote) -> YapNote?)]) throws -> [YapNote] {
        guard !isPrivacyLocked() else { throw YapNotesStoreError.privacyLocked }
        let notes = try settingAsideWhatMakesNoSense {
            try file.update(default: []) { notes in
                guard !isPrivacyLocked() else { throw YapNotesStoreError.privacyLocked }
                for (id, work) in changes {
                    let place = notes.firstIndex { $0.id == id }
                    let note = place.map { notes[$0] } ?? YapNote(id: id, paper: YapNotesDesk.nextPaper(after: notes))
                    guard let next = work(note), next.id == id, place != nil || !next.isBlank else { continue }
                    if let place { notes[place] = next } else { notes.append(next) }
                }
                notes.sort(by: YapNotesDesk.inOrder)
                // It can have come on while the change was made.
                guard !isPrivacyLocked() else { throw YapNotesStoreError.privacyLocked }
            }
        }
        return notes
    }

    /// A file that can be read and makes no sense is moved out of the way, in one piece, and
    /// the work done again without it. Never written over: somebody may still get the words out.
    private func settingAsideWhatMakesNoSense<Result>(_ work: () throws -> Result) throws -> Result {
        do {
            do {
                return try work()
            } catch YapDrawerStorageError.corrupt {
                try setAside()
                return try work()
            }
        } catch let error as YapDrawerStorageError {
            throw YapNotesStoreError.storage(error)
        }
    }

    private func setAside() throws {
        _ = try file.folder.withLock(creating: true) { directory in
            // Looked at again now that nobody else can write it.
            do {
                _ = try file.value(in: directory)
            } catch YapDrawerStorageError.corrupt {
                guard let data = try directory.data(of: file.name, maximumBytes: file.maximumBytes) else { return }
                try directory.save(data, as: "\(Self.setAsidePrefix)\(YapNote.now())-\(UUID().uuidString.prefix(4)).json")
                try directory.remove(file.name)
                yapLog(.app, "notes.set_aside", ["bytes": data.count])
            }
        }
    }
}

/// Saves notes one after another, off the main thread, and never drops one: what could not be
/// saved is kept and goes with the next. A note there is no more room for keeps no other from
/// being saved, or read.
public final class YapNotesWriter: @unchecked Sendable {
    private let store: YapNotesStore
    private let queue = DispatchQueue(label: "com.yap-dictate.notes", qos: .userInitiated)
    /// Only touched on `queue`.
    private var waiting: [UUID: YapNoteChange] = [:]
    private let lock = NSLock()
    private var unsavedNotes: Set<UUID> = []

    public init(store: YapNotesStore) {
        self.store = store
    }

    /// The notes that are not in the file as they were last on screen, as of the last time they
    /// were to be saved. What is being written at this moment is not among them.
    public var unsaved: Set<UUID> { lock.withLock { unsavedNotes } }

    /// Reads the notes, after everything that was handed over here has been written. What there
    /// is no room for in the file is among them as it was last on screen, still to be saved.
    public func load() throws -> [YapNote] {
        try queue.sync {
            // Notes read without them would be older than what was last on screen.
            if let error = write([]), error != .storage(.oversized) { throw error }
            // This is what asks Privacy Lock, and it has the last word on a file that is too big.
            var notes = try store.load()
            guard !waiting.isEmpty else { return notes }
            notes.removeAll { waiting[$0.id] != nil }
            for case .put(let note) in waiting.values { notes.append(note) }
            return notes.sorted(by: YapNotesDesk.inOrder)
        }
    }

    /// - Parameter completion: with what went wrong, or `nil`. On a queue of the writer's own.
    public func save(
        _ changes: [YapNoteChange], completion: @escaping @Sendable (YapNotesStoreError?) -> Void = { _ in }
    ) {
        queue.async { completion(self.write(changes)) }
    }

    /// Returns when they are written, for when Yap is about to be suspended or Privacy Lock has
    /// come on.
    @discardableResult
    public func saveNow(_ changes: [YapNoteChange]) -> YapNotesStoreError? {
        queue.sync { write(changes) }
    }

    private func write(_ changes: [YapNoteChange]) -> YapNotesStoreError? {
        defer {
            let left = Set(waiting.keys)
            lock.withLock { unsavedNotes = left }
        }
        for change in changes { waiting[change.id] = change }
        guard !waiting.isEmpty else { return nil }
        var error = tryToSave(Array(waiting.values))
        if error == nil {
            waiting = [:]
        } else if error == .storage(.oversized), waiting.count > 1 {
            error = writeWhatFits()
        }
        if let error {
            yapLog(.app, "notes.not_saved", ["error": String(describing: error), "waiting": waiting.count])
        }
        return error
    }

    /// Together they are too much for the file. One at a time, those that fit are saved, first
    /// what was deleted, as that makes room. The rest waits until there is some.
    private func writeWhatFits() -> YapNotesStoreError? {
        func size(_ change: YapNoteChange) -> Int {
            if case .put(let note) = change { return note.text.utf8.count + 1 }
            return 0
        }
        var isAnySaved = true
        while isAnySaved, !waiting.isEmpty {
            isAnySaved = false
            for change in waiting.values.sorted(by: { size($0) < size($1) }) {
                switch tryToSave([change]) {
                case nil:
                    waiting[change.id] = nil
                    isAnySaved = true
                case .storage(.oversized)?:
                    continue
                case let error?:
                    return error
                }
            }
        }
        return waiting.isEmpty ? nil : .storage(.oversized)
    }

    private func tryToSave(_ changes: [YapNoteChange]) -> YapNotesStoreError? {
        do {
            try store.save(changes)
            return nil
        } catch {
            return error as? YapNotesStoreError ?? .storage(.notSaved)
        }
    }
}
