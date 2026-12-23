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
        try lock.withLock { try YapShareFolder.withLock(in: directory, preparing: prepareDirectories, body) }
    }

    /// Makes the folders, protected, so that a file made in one is from its first byte.
    /// Throws when something else is in the place of one, a link to a folder included.
    public func prepareDirectories() throws {
        for folder in [directory, itemsDirectory, mediaDirectory] {
            try YapShareFolder.make(folder)
        }
    }

    private static func isFree(_ url: URL, orA kind: mode_t) -> Bool {
        YapShareFolder.isFree(url, orA: kind)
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
    ///
    /// - Parameter beforeWriting: called with the id it will be kept under, which after a merge is
    ///   that of the item that was there, before anything of it is written. When it throws, nothing
    ///   is saved. Runs under the lock, so it must be quick and not use this store.
    @discardableResult
    public func save(
        _ item: YapShareInboxItem, beforeWriting: (UUID) throws -> Void = { _ in }
    ) throws -> YapShareSaveResult {
        try withExclusiveAccess {
            var all = readAll()
            guard let index = all.firstIndex(where: { Self.isSame($0, item) }) else {
                try beforeWriting(item.id)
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
            try beforeWriting(before.id)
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

    /// Deletes an item with its files and what was kept of the words around it.
    public func deleteCompletely(id: UUID, rationales: YapShareRationaleStore) throws {
        purgeFiles(try delete(id: id))
        try rationales.remove(id: id)
    }

    /// Deletes the inbox and all that is in it: items, media, thumbnails and rationales.
    ///
    /// It is moved out of the way first, in one step, so that something shared at the same moment
    /// goes into a new inbox and not into one that is half gone.
    public func eraseAll() throws {
        try lock.withLock {
            var info = stat()
            guard lstat(directory.path, &info) == 0 else {
                guard errno == ENOENT else { throw YapShareFolder.lastPOSIXError() }
                return try removeErased()
            }
            if info.st_mode & S_IFMT == S_IFDIR {
                let gone = directory.deletingLastPathComponent()
                    .appendingPathComponent(erasingPrefix + UUID().uuidString, isDirectory: true)
                try YapShareFolder.withLock(in: directory, preparing: { try YapShareFolder.make(directory) }) {
                    try FileManager.default.moveItem(at: directory, to: gone)
                }
            } else {
                // A link in its place goes, and what it leads to is left alone.
                try FileManager.default.removeItem(at: directory)
            }
            try removeErased()
        }
    }

    private var erasingPrefix: String { directory.lastPathComponent + ".erasing-" }

    /// What an erase that was cut short left behind goes too.
    private func removeErased() throws {
        let parent = directory.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix(erasingPrefix) {
            try FileManager.default.removeItem(at: parent.appendingPathComponent(name))
        }
    }

    /// Deletes what nothing leads to any more: files of a share sheet that was closed or ended
    /// before it saved, and rationales of items that made room. Nothing at all while there is an
    /// item that cannot be read, as before the first unlock: its files would be taken for nobody's.
    ///
    /// - Parameter abandonedAfter: a share sheet that is still open has files here and no item yet.
    public func tidy(rationales: YapShareRationaleStore, now: Date = Date(), abandonedAfter: TimeInterval = 24 * 60 * 60) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return try lock.withLock { try removeErased() } }
        try withExclusiveAccess {
            try removeErased()
            let kept = readAll()
            guard kept.count == itemFiles().filter({ $0.pathExtension == "json" }).count else { return }
            let used = Set(kept.flatMap(\.localRelativePaths))
            let files = try FileManager.default.contentsOfDirectory(
                at: mediaDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
            )
            for file in files where !used.contains(file.lastPathComponent) {
                let changed = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                guard let changed, now.timeIntervalSince(changed) > abandonedAfter else { continue }
                purgeFiles([file.lastPathComponent])
            }
            try rationales.prune(keeping: Set(kept.map(\.id)))
        }
    }

    /// When an item was last added, changed or deleted, by either process. `nil` with no inbox.
    public var lastChange: Date? {
        try? itemsDirectory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    // MARK: - Files

    /// Copies a shared file into the media folder under `name`, a piece at a time: it is never in
    /// memory whole. `false` when it is larger than `maximumBytes`, and then nothing of it is here.
    ///
    /// What it says of its size is asked before anything is copied, and what is copied is counted.
    public func importMedia(from source: URL, as name: String, maximumBytes: Int) throws -> Bool {
        let input = open(source.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw YapShareFolder.lastPOSIXError() }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { throw POSIXError(.EINVAL) }
        guard info.st_size <= maximumBytes else { return false }
        return try writeNewMedia(as: name) { output in
            var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
            var total = 0
            while true {
                let count = Darwin.read(input, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw YapShareFolder.lastPOSIXError() }
                guard count > 0 else { return true }
                total += count
                // It grew while it was being read.
                guard total <= maximumBytes else { return false }
                try YapShareFolder.write(buffer[..<count], to: output)
            }
        }
    }

    /// Keeps a small file, a thumbnail, in the media folder under `name`.
    public func writeMedia(_ data: Data, as name: String) throws {
        _ = try writeNewMedia(as: name) { output in
            try YapShareFolder.write(Array(data), to: output)
            return true
        }
    }

    /// Makes a file that was not there. Only what `fill` is done with, and says is to be kept,
    /// stays.
    private func writeNewMedia(as name: String, _ fill: (Int32) throws -> Bool) throws -> Bool {
        try prepareDirectories()
        guard let url = mediaURL(forRelativePath: name) else { throw YapShareInboxError.unsafeRelativePath }
        let output = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw YapShareFolder.lastPOSIXError() }
        defer { close(output) }
        do {
            try? FileManager.default.setAttributes(
                [.protectionKey: YapShareFileStorage.standard.protection.fileProtectionType], ofItemAtPath: url.path
            )
            if try fill(output) { return true }
        } catch {
            unlink(url.path)
            throw error
        }
        unlink(url.path)
        return false
    }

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
        itemFiles().compactMap(read).sorted {
            $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id.uuidString < $1.id.uuidString
        }
    }

    private func itemFiles() -> [URL] {
        guard isInside(itemsDirectory) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(at: itemsDirectory, includingPropertiesForKeys: nil)) ?? []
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

// MARK: - Folders and Locks

/// What the inbox and the rationales beside it do with the disk alike.
enum YapShareFolder {
    /// Whether there is nothing at `url`, or something of `kind`. Asks about a link itself, and
    /// not what it leads to. What cannot be told is a no.
    static func isFree(_ url: URL, orA kind: mode_t) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT }
        return info.st_mode & S_IFMT == kind
    }

    /// Makes a folder, protected. Throws when something else is in its place, a link included.
    static func make(_ folder: URL) throws {
        guard isFree(folder, orA: S_IFDIR) else { throw POSIXError(.ENOTDIR) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [
            .protectionKey: YapShareFileStorage.standard.protection.fileProtectionType,
        ])
    }

    /// Runs `body` with the lock file in `folder` held. The folder can be erased while this waits
    /// for it, and the lock with it: a lock that is not the one in the folder now keeps nobody
    /// out, and is asked for again.
    static func withLock<T>(in folder: URL, preparing prepare: () throws -> Void, _ body: () throws -> T) throws -> T {
        let path = folder.appendingPathComponent(".lock", isDirectory: false).path
        for _ in 0..<50 {
            try prepare()
            let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else {
                // Erased just now, or made by the other process at the same time.
                if errno == ENOENT { continue }
                throw lastPOSIXError()
            }
            defer { close(descriptor) }
            while flock(descriptor, LOCK_EX) != 0 {
                guard errno == EINTR else { throw lastPOSIXError() }
            }
            var held = stat(), named = stat()
            guard fstat(descriptor, &held) == 0, lstat(path, &named) == 0,
                  held.st_ino == named.st_ino, held.st_dev == named.st_dev else { continue }
            return try body()
        }
        throw POSIXError(.EAGAIN)
    }

    static func write<Bytes: Collection>(_ bytes: Bytes, to descriptor: Int32) throws where Bytes.Element == UInt8 {
        let bytes = Array(bytes)
        var done = 0
        while done < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + done, bytes.count - done) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw lastPOSIXError() }
            done += count
        }
    }

    static func lastPOSIXError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
