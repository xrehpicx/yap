import Foundation

public enum YapPocketError: Error, Equatable, Sendable {
    /// Privacy Lock is on, or there is no telling.
    case privacyLocked
    case empty
    /// `YapPocketStore.maximumDrafts` are in it. None is thrown out to make room.
    case full
    case storage(YapDrawerStorageError)
}

/// The Pocket, in a file of its own in the App Group.
///
/// It is written with nobody else's eyes on it: mode 0600, `completeUnlessOpen`, out of backups, and
/// never through a link (`YapDrawerFolder`). Nothing in it is read, added or changed unless Privacy
/// Lock is known to be off, which is asked before the file is opened and again before anything
/// leaves here. Throwing drafts away shows nothing, and always works.
public struct YapPocketStore: Sendable {
    public static let maximumDrafts = 20
    /// Twenty of the longest, escaped.
    static let maximumBytes = 1_024 * 1_024
    static let folderName = "Pocket"
    static let fileName = "drafts.v1.json"

    struct Archive: Codable, Equatable, Sendable {
        var drafts: [YapPocketDraft] = []

        mutating func removeExpired(keep: YapPocketKeep, now: Date) {
            drafts.removeAll { $0.isExpired(keep: keep, now: now) }
        }
    }

    private let file: YapProtectedJSONFile<Archive>
    private let unlockedGeneration: @Sendable () -> UInt64?

    /// - Parameter lockWait: how long to wait for the other process. Short on a main thread.
    public init(store: YapSharedStore, lockWait: TimeInterval = 2) {
        let lock = YapEyesFreeLock(store: store)
        self.init(containerURL: store.containerURL, lockWait: lockWait) { lock.generation }
    }

    /// - Parameter unlockedGeneration: `nil` with Privacy Lock on. Asked again every time.
    init(
        containerURL: URL, protector: YapDrawerProtector = .disk, lockWait: TimeInterval = 2,
        unlockedGeneration: @escaping @Sendable () -> UInt64?
    ) {
        file = YapProtectedJSONFile(
            folder: YapDrawerFolder(
                root: containerURL, name: Self.folderName, protector: protector, isExcludedFromBackup: true, lockWait: lockWait
            ),
            name: Self.fileName, maximumBytes: Self.maximumBytes
        )
        self.unlockedGeneration = unlockedGeneration
    }

    var fileURL: URL { file.url }

    // MARK: Reading

    /// Newest first. Those whose time is up are not among them.
    public func drafts(keep: YapPocketKeep, now: Date = Date()) throws -> [YapPocketDraft] {
        guard let generation = unlockedGeneration() else { throw YapPocketError.privacyLocked }
        var archive = try storage { try file.load() } ?? Archive()
        // The lock went on while this waited or read, or was on for a moment.
        guard unlockedGeneration() == generation else { throw YapPocketError.privacyLocked }
        archive.removeExpired(keep: keep, now: now)
        return archive.drafts.sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
    }

    /// What a keyboard goes by. Empty when it may not be read, or cannot.
    public func entries(keep: YapPocketKeep, now: Date = Date()) -> [YapPocketEntry] {
        ((try? drafts(keep: keep, now: now)) ?? []).map(\.entry)
    }

    /// The draft itself, for the tap that puts it in.
    public func draft(id: UUID, keep: YapPocketKeep, now: Date = Date()) -> YapPocketDraft? {
        (try? drafts(keep: keep, now: now))?.first { $0.id == id }
    }

    // MARK: Changing
    //
    // Every one of these throws a `YapPocketError` and nothing else.

    /// Puts a draft in, or in the place of the one with the same `id`.
    public func save(_ draft: YapPocketDraft, keep: YapPocketKeep, now: Date = Date()) throws {
        try requireUnlocked()
        try update { archive in
            // Again, for a lock that went on while this waited for its turn.
            try requireUnlocked()
            archive.removeExpired(keep: keep, now: now)
            if let place = archive.drafts.firstIndex(where: { $0.id == draft.id }) {
                archive.drafts[place] = draft
            } else {
                guard archive.drafts.count < Self.maximumDrafts else { throw YapPocketError.full }
                archive.drafts.append(draft)
            }
        }
    }

    /// With Privacy Lock on as well.
    public func remove(id: UUID) throws {
        try update { $0.drafts.removeAll { $0.id == id } }
    }

    /// Takes what is past its time off the disk. With Privacy Lock on as well.
    /// It only writes, and only makes a folder, when there is one that is.
    public func removeExpired(keep: YapPocketKeep, now: Date = Date()) throws {
        let hasExpired = try storage { try file.load { $0.drafts.contains { $0.isExpired(keep: keep, now: now) } } }
        guard hasExpired == true else { return }
        try update { $0.removeExpired(keep: keep, now: now) }
    }

    /// Everything goes, also from a file that cannot be read. With Privacy Lock on as well.
    public func empty() throws {
        try storage { try file.reset { $0.drafts.removeAll() } }
    }

    // MARK: Helpers

    private func requireUnlocked() throws {
        if unlockedGeneration() == nil { throw YapPocketError.privacyLocked }
    }

    private func update(_ change: (inout Archive) throws -> Void) throws {
        _ = try storage { try file.update(default: Archive(), change) }
    }

    private func storage<Result>(_ work: () throws -> Result) throws -> Result {
        do {
            return try work()
        } catch let error as YapDrawerStorageError {
            throw YapPocketError.storage(error)
        }
    }
}

public extension YapSharedStore {
    /// Yap changed the Pocket: a keyboard that is up reads it again.
    func announcePocketChange() { postIfNotifying(.keyboardPreferencesChanged) }
}
