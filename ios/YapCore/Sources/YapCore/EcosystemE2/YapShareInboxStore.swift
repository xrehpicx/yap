import Foundation

/// What came of saving a shared item.
public struct YapShareSaveResult: Equatable, Sendable {
    /// As it is kept now. After a merge it has the id of the item that was there.
    public let item: YapShareInboxItem
    /// The same thing had just been shared, and this went into it.
    public let wasMerged: Bool
    /// Files nothing leads to any more: of an item that made room, or a second copy of a file
    /// that is already here. For `purgeFiles(_:)`.
    public let pathsToPurge: [String]
}

/// Keeps what is shared into Yap, in Yap's private container.
///
/// One JSON file an item, each written atomically. The share sheet and Yap are two processes:
/// with one file for everything, either would write over what the other had just added. It also
/// means that a file that cannot be read costs one item, and that before the first unlock,
/// when none of them can be, nothing is taken for empty and written over.
///
/// Every change is made under a lock file that both processes take, from reading an item to
/// writing it: otherwise one could delete an item between the two, and the other bring it back.
///
/// The inbox, its folders and the files in them are never symbolic links. Where one is, nothing
/// is read, written or deleted through it.
///
/// Whether Ambient Listening is on is never asked here.
public final class YapShareInboxStore: @unchecked Sendable {
    /// Nothing shared into Yap goes to Photos.
    public static let saveToPhotosByDefault = YapShareStoragePolicy.saveToPhotosLibraryByDefault
    public static let defaultItemLimit = 500
    /// The same thing shared again within this is the same item.
    public static let mergeWindow: TimeInterval = 60

    public let directory: URL
    public let itemLimit: Int
    private let lock = NSLock()

    private var itemsDirectory: URL { directory.appendingPathComponent("items", isDirectory: true) }
    /// What the relative paths of an item are relative to.
    public var mediaDirectory: URL { directory.appendingPathComponent("media", isDirectory: true) }

    public init(directory: URL, itemLimit: Int = YapShareInboxStore.defaultItemLimit) {
        self.directory = directory
        self.itemLimit = max(1, itemLimit)
    }

    /// The inbox in Yap's App Group container.
    public convenience init(sharedStore: YapSharedStore) {
        self.init(directory: sharedStore.containerURL.appendingPathComponent("ShareInbox", isDirectory: true))
    }

    /// Runs `body` while no other store on this folder, here or in another process, changes it.
    /// The system lets go of the lock when a process ends, however it ends. The file stays: a
    /// new one in its place would be a second lock.
    private func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            try prepareDirectories()
            let path = directory.appendingPathComponent(".lock", isDirectory: false).path
            let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw Self.lastPOSIXError() }
            defer { close(descriptor) }
            while flock(descriptor, LOCK_EX) != 0 {
                guard errno == EINTR else { throw Self.lastPOSIXError() }
            }
            return try body()
        }
    }

    private static func lastPOSIXError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// Makes the folders, protected, so that a file made in one is from its first byte.
    /// Throws when something else is in the place of one, a link to a folder included.
    public func prepareDirectories() throws {
        let attributes: [FileAttributeKey: Any] = [
            .protectionKey: YapShareFileStorage.standard.protection.fileProtectionType,
        ]
        for folder in [directory, itemsDirectory, mediaDirectory] {
            guard Self.isFree(folder, orA: S_IFDIR) else { throw POSIXError(.ENOTDIR) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
        }
    }

    /// Whether there is nothing at `url`, or something of `kind`. Asks about a link itself, and
    /// not what it leads to. What cannot be told is a no.
    private static func isFree(_ url: URL, orA kind: mode_t) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT }
        return info.st_mode & S_IFMT == kind
    }

    /// Whether `folder` is in the inbox itself, and not somewhere a link leads.
    private func isInside(_ folder: URL) -> Bool {
        Self.isFree(directory, orA: S_IFDIR) && Self.isFree(folder, orA: S_IFDIR)
    }

    // MARK: - Reading

    /// Newest first.
    public func items() -> [YapShareInboxItem] {
        lock.withLock { readAll() }
    }

    public func item(id: UUID) -> YapShareInboxItem? {
        lock.withLock { read(url(for: id)) }
    }

    // MARK: - Writing

    /// Saves `item`, or adds it to the same thing shared less than a minute earlier or later.
    @discardableResult
    public func save(_ item: YapShareInboxItem) throws -> YapShareSaveResult {
        try withExclusiveAccess {
            var all = readAll()
            guard let index = all.firstIndex(where: { Self.isSame($0, item) }) else {
                try write(item)
                // The oldest make room, and never the one just saved: a clock set back would
                // otherwise lose it at once.
                let evicted = all.suffix(max(0, all.count + 1 - itemLimit))
                evicted.forEach { try? FileManager.default.removeItem(at: url(for: $0.id)) }
                let kept = all.dropLast(evicted.count) + [item]
                return YapShareSaveResult(
                    item: item, wasMerged: false, pathsToPurge: Self.orphans(of: Array(evicted), kept: Array(kept))
                )
            }
            let before = all[index]
            all[index].absorb(item)
            try write(all[index])
            return YapShareSaveResult(
                item: all[index], wasMerged: true, pathsToPurge: Self.orphans(of: [before, item], kept: all)
            )
        }
    }

    /// Changes an item as it is on disk now, so that a note added meanwhile is not lost.
    /// `nil` when it has been deleted: what was read from it late does not bring it back.
    ///
    /// `change` runs under the lock, so it must be quick and not use the store: transcribe
    /// first, then call this. iOS ends an app that is suspended while it holds the lock.
    @discardableResult
    public func update(id: UUID, _ change: (inout YapShareInboxItem) throws -> Void) throws -> YapShareInboxItem? {
        try withExclusiveAccess {
            guard var item = read(url(for: id)) else { return nil }
            try change(&item)
            try write(item)
            return item
        }
    }

    /// Deletes an item. Returns the relative paths of its files, for `purgeFiles(_:)`.
    @discardableResult
    public func delete(id: UUID) throws -> [String] {
        try withExclusiveAccess {
            guard let item = read(url(for: id)) else { return [] }
            try FileManager.default.removeItem(at: url(for: id))
            return Self.orphans(of: [item], kept: readAll())
        }
    }

    // MARK: - Files

    /// Where a file of an item is, or can be written. `nil` for a path that leads out of the
    /// media folder by its name, and when the file, the folder or the inbox is a symbolic link.
    public func mediaURL(forRelativePath path: String) -> URL? {
        guard let safe = YapShareRelativePath.validated(path), isInside(mediaDirectory) else { return nil }
        let url = mediaDirectory.appendingPathComponent(safe, isDirectory: false)
        return Self.isFree(url, orA: S_IFREG) ? url : nil
    }

    /// Deletes the files at `paths`. One that is not there, or not Yap's, is passed over.
    public func purgeFiles(_ paths: [String]) {
        for path in paths {
            guard let url = mediaURL(forRelativePath: path) else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Names a file by what is in it, to tell whether it has just been shared already. The
    /// size and both ends are enough for that, and a long video is not read through.
    public static func fingerprint(of data: Data) -> String {
        let end = 64 * 1_024
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in data.count > 2 * end ? data.prefix(end) + data.suffix(end) : data {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return "\(data.count)-" + String(hash, radix: 16)
    }

    // MARK: - Private

    private static func isSame(_ old: YapShareInboxItem, _ new: YapShareInboxItem) -> Bool {
        if old.id == new.id { return true }
        guard abs(new.createdAt.timeIntervalSince(old.createdAt)) <= mergeWindow else { return false }
        // Two pictures from one page are two pictures.
        if let was = old.contentFingerprint, let now = new.contentFingerprint, was != now { return false }
        if old.canonicalURL != nil || new.canonicalURL != nil { return old.canonicalURL == new.canonicalURL }
        if old.contentFingerprint != nil || new.contentFingerprint != nil {
            return old.contentFingerprint == new.contentFingerprint
        }
        // Two files nobody has named by their content may be two files.
        guard old.localRelativeMediaPath == nil, new.localRelativeMediaPath == nil else { return false }
        return old.mediaKind == new.mediaKind && old.transcriptText != nil
            && old.transcriptText == new.transcriptText && old.title == new.title
    }

    private static func orphans(of gone: [YapShareInboxItem], kept: [YapShareInboxItem]) -> [String] {
        var used = Set(kept.flatMap(\.localRelativePaths))
        return gone.flatMap(\.localRelativePaths).filter { used.insert($0).inserted }
    }

    private func url(for id: UUID) -> URL {
        itemsDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    private func readAll() -> [YapShareInboxItem] {
        guard isInside(itemsDirectory) else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: itemsDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap(read).sorted {
            $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id.uuidString < $1.id.uuidString
        }
    }

    private func read(_ url: URL) -> YapShareInboxItem? {
        guard url.pathExtension == "json", isInside(itemsDirectory), Self.isFree(url, orA: S_IFREG),
              let data = try? Data(contentsOf: url),
              let item = try? JSONDecoder().decode(YapShareInboxItem.self, from: data),
              // Under another name it could be neither changed nor deleted.
              item.id.uuidString == url.deletingPathExtension().lastPathComponent else { return nil }
        return item
    }

    private func write(_ item: YapShareInboxItem) throws {
        try prepareDirectories()
        let url = url(for: item.id)
        guard Self.isFree(url, orA: S_IFREG) else { throw POSIXError(.EEXIST) }
        try JSONEncoder().encode(item).write(
            to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }
}
