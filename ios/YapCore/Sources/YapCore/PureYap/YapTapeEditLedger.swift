import Foundation

// "The Tape Keeps the Sound": every edit Yap made to what it heard keeps the short stretch
// of audio it was made from. Tap an edit to see what was heard, hold it to hear it, say it
// again to replace it.
//
// The recording itself is never cut. A new take is a clip of its own that stands in for the
// span, and the span stays where it was, so no other edit's times move.

// MARK: - An Edit

/// One wording of an edit, and the audio it came from.
public struct YapTapeRevision: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// What Yap made of what it heard.
        case edit
        /// Said again over it.
        case punchIn
    }

    public let kind: Kind
    public let text: String
    public let clipID: String
    public let span: YapTapeSpan
    public let createdAt: Date
}

public struct YapTapeEdit: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sourceClipID: String
    /// Where the edit is on the source recording. No take changes it.
    public let span: YapTapeSpan
    public let rawHeardText: String
    /// Oldest first, never empty: Yap's own edit, then every take that is still in place.
    public internal(set) var revisionHistory: [YapTapeRevision]
    /// Takes that were undone, the next one to redo last.
    public internal(set) var undone: [YapTapeRevision]

    public var startSeconds: Double { span.startSeconds }
    public var endSeconds: Double { span.endSeconds }
    public var finalText: String { revisionHistory.last?.text ?? rawHeardText }
    public var createdAt: Date { revisionHistory.first?.createdAt ?? .distantPast }

    /// `nil` when a clip id, a text or the span is not one the ledger may hold.
    public init?(
        id: UUID = UUID(), sourceClipID: String, startSeconds: Double, endSeconds: Double,
        rawHeardText: String, finalText: String, createdAt: Date = Date()
    ) {
        guard let span = YapTapeSpan(
            startSeconds: startSeconds, endSeconds: endSeconds, maxLength: YapTapeEditLedger.maxSpanSeconds
        ), let first = YapTapeRevision(kind: .edit, checkedText: finalText, clipID: sourceClipID, span: span, createdAt: createdAt),
           rawHeardText.count <= YapTapeEditLedger.maxTextLength else { return nil }
        self.id = id
        self.sourceClipID = sourceClipID
        self.span = span
        self.rawHeardText = rawHeardText
        self.revisionHistory = [first]
        self.undone = []
    }

    /// Read back from disk it is checked again: a file can be damaged.
    var isSound: Bool {
        guard let first = revisionHistory.first, first.kind == .edit, first.clipID == sourceClipID, first.span == span,
              rawHeardText.count <= YapTapeEditLedger.maxTextLength,
              revisionHistory.count + undone.count <= YapTapeEditLedger.maxRevisions else { return false }
        return (revisionHistory + undone).allSatisfy {
            YapTapeRevision(kind: $0.kind, checkedText: $0.text, clipID: $0.clipID, span: $0.span, createdAt: $0.createdAt) != nil
        }
    }
}

/// Audio to play right away.
public struct YapTapeSlice: Equatable, Sendable {
    public let clipID: String
    public let span: YapTapeSpan
}

/// A span said again.
public struct YapTapeTake: Equatable, Sendable {
    public var clipID: String
    public var startSeconds: Double
    public var endSeconds: Double
    public var text: String

    public init(clipID: String, startSeconds: Double, endSeconds: Double, text: String) {
        self.clipID = clipID
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
    }
}

extension YapTapeRevision {
    fileprivate init?(kind: Kind, checkedText text: String, clipID: String, span: YapTapeSpan, createdAt: Date) {
        guard YapTapeEditLedger.isClipID(clipID), text.count <= YapTapeEditLedger.maxTextLength,
              span.durationSeconds <= YapTapeEditLedger.maxSpanSeconds,
              createdAt.timeIntervalSinceReferenceDate.isFinite else { return nil }
        // Yap may edit something away ("um"). A take of nothing is not a take.
        if kind == .punchIn, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        self.init(kind: kind, text: text, clipID: clipID, span: span, createdAt: createdAt)
    }
}

// MARK: - The Ledger

public enum YapTapeLedgerError: Error, Equatable, Sendable {
    /// Privacy Lock or the vault is on, or it is not known whether they are.
    case locked
    /// The ledger was reset, or this clip or edit deleted, after the work began.
    case superseded
    case notFound
    /// Times, text or a clip id the ledger does not take.
    case invalid
    /// Something else, such as a keyboard that was suspended, held the file for as long as this
    /// could wait. Nothing was read or changed: try again.
    case busy
    /// The file cannot be read or written now (the iPhone is locked, or the disk is full), or
    /// it is not one this store may touch: a symbolic link, on the way to it or in its place,
    /// or something larger than the store ever writes. What is on disk is left alone.
    case unavailable
}

/// Handed out when work begins, asked for when it ends. A reset in between makes it void.
public struct YapTapeTicket: Equatable, Sendable {
    let stamp: UUID
}

/// The edits themselves. Knows nothing of locks or files: `YapTapeEditLedgerStore` does.
struct YapTapeEditLedger: Codable, Equatable {
    static let maxEdits = 400
    static let maxAge: TimeInterval = 30 * 24 * 60 * 60
    static let maxSpanSeconds: Double = 30
    static let maxTextLength = 2_000
    /// Yap's own edit is always one of them.
    static let maxRevisions = 12
    static let maxTombstones = 512

    /// New after every reset.
    private(set) var stamp = UUID()
    /// Oldest first.
    private(set) var edits: [YapTapeEdit] = []
    /// Ids of what was deleted, so work that was under way cannot bring it back.
    private(set) var deletedClips: [String] = []
    private(set) var deletedEdits: [UUID] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stamp = try c.decode(UUID.self, forKey: .stamp)
        deletedClips = try c.decode([String].self, forKey: .deletedClips)
        deletedEdits = try c.decode([UUID].self, forKey: .deletedEdits)
        // One damaged edit costs that edit, not the ledger.
        edits = Array(try c.decode([Lossy].self, forKey: .edits).compactMap(\.edit).filter(\.isSound).suffix(Self.maxEdits))
        // More than the ledger ever writes. Letting some go voids every ticket.
        forgetOldestTombstones()
    }

    private struct Lossy: Decodable {
        let edit: YapTapeEdit?
        init(from decoder: Decoder) throws { edit = try? YapTapeEdit(from: decoder) }
    }

    /// A file name the app made up: never a path.
    static func isClipID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && !id.hasPrefix(".") && id.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "-_.".unicodeScalars.contains($0)
        }
    }

    // MARK: Writing

    mutating func record(_ edit: YapTapeEdit, ticket: YapTapeTicket) throws {
        guard ticket.stamp == stamp, !deletedClips.contains(edit.sourceClipID), !deletedEdits.contains(edit.id) else {
            throw YapTapeLedgerError.superseded
        }
        // Recorded twice, an edit is there once, with the takes made on it since.
        guard !edits.contains(where: { $0.id == edit.id }) else { return }
        edits.append(edit)
    }

    mutating func punchIn(_ take: YapTapeTake, on id: UUID, at date: Date) throws -> YapTapeEdit {
        guard let index = edits.firstIndex(where: { $0.id == id }) else {
            throw deletedEdits.contains(id) ? YapTapeLedgerError.superseded : .notFound
        }
        guard !deletedClips.contains(take.clipID) else { throw YapTapeLedgerError.superseded }
        guard let span = YapTapeSpan(startSeconds: take.startSeconds, endSeconds: take.endSeconds),
              let revision = YapTapeRevision(kind: .punchIn, checkedText: take.text, clipID: take.clipID, span: span, createdAt: date)
        else { throw YapTapeLedgerError.invalid }
        edits[index].revisionHistory.append(revision)
        edits[index].undone = []
        if edits[index].revisionHistory.count > Self.maxRevisions {
            edits[index].revisionHistory.remove(at: 1)
        }
        return edits[index]
    }

    mutating func undo(_ id: UUID) throws -> YapTapeEdit {
        guard let index = edits.firstIndex(where: { $0.id == id }) else { throw YapTapeLedgerError.notFound }
        if edits[index].revisionHistory.count > 1 {
            edits[index].undone.append(edits[index].revisionHistory.removeLast())
        }
        return edits[index]
    }

    mutating func redo(_ id: UUID) throws -> YapTapeEdit {
        guard let index = edits.firstIndex(where: { $0.id == id }) else { throw YapTapeLedgerError.notFound }
        if let next = edits[index].undone.popLast() {
            edits[index].revisionHistory.append(next)
        }
        return edits[index]
    }

    // MARK: Deleting

    mutating func delete(_ id: UUID) {
        edits.removeAll { $0.id == id }
        guard !deletedEdits.contains(id) else { return }
        deletedEdits.append(id)
        forgetOldestTombstones()
    }

    /// The audio is gone: so are the edits made from it, and the takes recorded in it.
    mutating func deleteClip(_ clipID: String) {
        edits.removeAll { $0.sourceClipID == clipID }
        for index in edits.indices {
            edits[index].revisionHistory.removeAll { $0.clipID == clipID }
            edits[index].undone.removeAll { $0.clipID == clipID }
        }
        guard !deletedClips.contains(clipID) else { return }
        deletedClips.append(clipID)
        forgetOldestTombstones()
    }

    /// A tombstone may only go once no work from before it can still arrive, so letting one
    /// go voids every ticket.
    private mutating func forgetOldestTombstones() {
        guard deletedClips.count > Self.maxTombstones || deletedEdits.count > Self.maxTombstones else { return }
        deletedClips = Array(deletedClips.suffix(Self.maxTombstones))
        deletedEdits = Array(deletedEdits.suffix(Self.maxTombstones))
        stamp = UUID()
    }

    /// Keeps the newest that fit. What a change in the clock put in the future counts as new.
    mutating func trim(now: Date) {
        edits.removeAll { now.timeIntervalSince($0.createdAt) > Self.maxAge }
        if edits.count > Self.maxEdits {
            edits.removeFirst(edits.count - Self.maxEdits)
        }
    }

    mutating func dropOldestHalf() {
        edits.removeFirst((edits.count + 1) / 2)
    }
}

// MARK: - On Disk

/// The ledger, behind the locks, in one protected file.
///
/// Every change reads the file, changes it and writes it back while holding a file lock, so
/// Yap, its extensions and two threads never write over each other. Nothing is kept in
/// memory in between: there is no old copy that could bring a deleted edit back.
///
/// The file lock is held for one small read and write, never across an `await`, and nobody
/// waits for it longer than `lockTimeout`.
///
/// No symbolic link is followed, to the folder, the ledger or its lock. With one in the way
/// every call throws `unavailable`, and what it points to is not read, written or deleted.
public final class YapTapeEditLedgerStore: @unchecked Sendable {
    static let maxFileBytes = 2 * 1024 * 1024
    private static let fileName = "tape-edits.json"
    private static let lockName = "tape-edits.lock"
    /// Always the same name, written holding the lock: a write that was cut short leaves no
    /// more than this behind, and a reset takes it along.
    private static let temporaryName = fileName + ".tmp"

    let directory: URL
    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    private let locks: @Sendable () -> YapTapeLocks
    /// Held no longer than one wait for the file lock and one small read and write.
    private let threadLock = NSLock()
    /// Set before the store is used.
    var lockTimeout = YapNoFollowFolder.lockTimeout

    /// - Parameter locks: asked before every read and write, and again when the file is held.
    public init(directory: URL, locks: @escaping @Sendable () -> YapTapeLocks) {
        self.directory = directory
        self.locks = locks
    }

    // MARK: Gestures

    /// Tap: what was heard, and what became of it.
    public func tap(_ id: UUID) throws -> YapTapeEdit {
        try find(id)
    }

    /// Hold: exactly the audio the edit was made from, cut to what the clip has.
    public func hold(_ id: UUID, clipDuration: Double) throws -> YapTapeSlice {
        let edit = try find(id)
        return try slice(clipID: edit.sourceClipID, span: edit.span, clipDuration: clipDuration)
    }

    /// The audio of the wording in place now: the last take, or the source when there is none.
    public func currentTake(_ id: UUID, clipDuration: Double) throws -> YapTapeSlice {
        guard let last = try find(id).revisionHistory.last else { throw YapTapeLedgerError.notFound }
        return try slice(clipID: last.clipID, span: last.span, clipDuration: clipDuration)
    }

    /// Re-say: the take's words replace the edit's. The edit stays where it is on the tape.
    @discardableResult
    public func punchIn(_ take: YapTapeTake, on id: UUID, now: Date = Date()) throws -> YapTapeEdit {
        try change(now: now) { try $0.punchIn(take, on: id, at: now) }
    }

    @discardableResult
    public func undo(_ id: UUID, now: Date = Date()) throws -> YapTapeEdit {
        try change(now: now) { try $0.undo(id) }
    }

    @discardableResult
    public func redo(_ id: UUID, now: Date = Date()) throws -> YapTapeEdit {
        try change(now: now) { try $0.redo(id) }
    }

    private func find(_ id: UUID) throws -> YapTapeEdit {
        guard let edit = try read().edits.first(where: { $0.id == id }) else { throw YapTapeLedgerError.notFound }
        return edit
    }

    private func slice(clipID: String, span: YapTapeSpan, clipDuration: Double) throws -> YapTapeSlice {
        guard let span = span.clamped(toDuration: clipDuration) else { throw YapTapeLedgerError.invalid }
        return YapTapeSlice(clipID: clipID, span: span)
    }

    // MARK: Recording Edits

    /// Take one when a dictation starts, and give it back with each of its edits.
    public func ticket(now: Date = Date()) throws -> YapTapeTicket {
        // Written out: the stamp has to be on disk for a reset to be told from a new file.
        YapTapeTicket(stamp: try change(now: now) { $0.stamp })
    }

    public func record(_ edit: YapTapeEdit, ticket: YapTapeTicket, now: Date = Date()) throws {
        try change(now: now) { try $0.record(edit, ticket: ticket) }
    }

    /// Oldest first.
    public func edits(inClip clipID: String) throws -> [YapTapeEdit] {
        try read().edits.filter { $0.sourceClipID == clipID }
    }

    // MARK: Deleting

    // Deleting works with the locks on: they hide what was said, they do not protect it
    // from being deleted. While the iPhone itself is locked the file cannot be read, and
    // these throw `unavailable`: try again once it is unlocked. `reset()` does not need that.

    public func delete(_ id: UUID, now: Date = Date()) throws {
        try change(now: now, needsOpenLocks: false) { $0.delete(id) }
    }

    /// Call when a recording or a take is deleted.
    public func deleteClip(_ clipID: String, now: Date = Date()) throws {
        try change(now: now, needsOpenLocks: false) { $0.deleteClip(clipID) }
    }

    /// Everything goes. The next ledger gets a stamp of its own, so work under way is void.
    /// Works on a file that cannot be read, on a full disk and while the iPhone is locked.
    /// Throws when a link is in the file's place: the edits may be where it points, so it
    /// cannot be said that they are gone.
    public func reset() throws {
        try holdingFile { folder in
            try folder.remove(Self.temporaryName)
            try folder.remove(Self.fileName)
        }
    }

    // MARK: The File

    private func read() throws -> YapTapeEditLedger {
        guard locks().isOpen else { throw YapTapeLedgerError.locked }
        let ledger = try holdingFile { try load(from: $0) ?? YapTapeEditLedger() }
        guard locks().isOpen else { throw YapTapeLedgerError.locked }
        return ledger
    }

    @discardableResult
    private func change<T>(
        now: Date, needsOpenLocks: Bool = true, _ body: (inout YapTapeEditLedger) throws -> T
    ) throws -> T {
        guard !needsOpenLocks || locks().isOpen else { throw YapTapeLedgerError.locked }
        return try holdingFile { folder in
            let old = try load(from: folder)
            var ledger = old ?? YapTapeEditLedger()
            let result = try body(&ledger)
            ledger.trim(now: now)
            guard !needsOpenLocks || locks().isOpen else { throw YapTapeLedgerError.locked }
            if ledger != old { try write(ledger, to: folder) }
            return result
        }
    }

    /// `nil` when there is no ledger yet, or what is there is not one. Throws when it cannot
    /// be read. Unreadable is not empty: writing then would throw away what is there.
    private func load(from folder: YapNoFollowFolder) throws -> YapTapeEditLedger? {
        guard let data = try folder.contents(of: Self.fileName, maxBytes: Self.maxFileBytes) else { return nil }
        return try? JSONDecoder().decode(YapTapeEditLedger.self, from: data)
    }

    private func write(_ ledger: YapTapeEditLedger, to folder: YapNoFollowFolder) throws {
        var ledger = ledger
        guard var data = try? JSONEncoder().encode(ledger) else { throw YapTapeLedgerError.invalid }
        while data.count > Self.maxFileBytes, !ledger.edits.isEmpty {
            ledger.dropOldestHalf()
            guard let smaller = try? JSONEncoder().encode(ledger) else { throw YapTapeLedgerError.invalid }
            data = smaller
        }
        try folder.replace(
            Self.fileName, with: data, maxBytes: Self.maxFileBytes, temporaryName: Self.temporaryName,
            protectionClass: YapNoFollowFolder.completeUnlessOpen)
    }

    private func holdingFile<T>(_ body: (YapNoFollowFolder) throws -> T) throws -> T {
        threadLock.lock()
        defer { threadLock.unlock() }
        do {
            let folder = try YapNoFollowFolder(directory, creating: true)
            return try folder.holdingLock(Self.lockName, timeout: lockTimeout) { try body(folder) }
        } catch YapNoFollowFolder.Failure.lockTimeout {
            throw YapTapeLedgerError.busy
        } catch is YapNoFollowFolder.Failure {
            throw YapTapeLedgerError.unavailable
        }
    }
}
