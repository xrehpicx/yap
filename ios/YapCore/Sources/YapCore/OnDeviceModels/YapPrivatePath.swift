import Foundation

/// A path in Yap's container, written the way the kernel takes it when no link is allowed.
/// It is looked at by its bytes, like the kernel does. In Swift a "/" and a combining mark
/// after it are one `Character`, so searching the text for "/" would miss that one.
enum YapPrivatePath {
    /// The system's own two links, `/var` and `/tmp`, are written out: the paths it gives to
    /// apps begin with them. Nothing else is changed, not `/varfoo` and not `/data/var`. `nil`
    /// for a path that goes back up (".."), has a NUL in it or is not a whole one.
    static func resolved(_ path: String) -> String? {
        let parts = path.utf8.split(separator: slash, omittingEmptySubsequences: false)
        guard parts.count > 1, parts[0].isEmpty, !path.utf8.contains(0),
              !parts.contains(where: { $0.elementsEqual("..".utf8) }) else { return nil }
        let isLinked = ["var", "tmp"].contains { parts[1].elementsEqual($0.utf8) }
        return isLinked ? "/private" + path : path
    }

    /// The names in a path, from the top.
    static func names(in path: String) -> [String] {
        path.utf8.split(separator: slash).map { String(decoding: $0, as: UTF8.self) }
    }

    private static let slash = UInt8(ascii: "/")
}

/// An open folder of Yap's own. It was reached without a link anywhere on the way, also far
/// above it, and everything after that is done by name in the open folder. A path could lead
/// to somebody else's files by then; the open folder stays the one that was checked.
package final class YapPrivateFolder {
    enum Problem: Error, Equatable, Sendable {
        /// There is a link where a folder or file of Yap's should be.
        case link
        /// Something else is there, or it cannot be used now.
        case unusable
    }

    struct File: Equatable, Sendable {
        var bytes: Int
        var modified: Date
    }

    /// When a file can be opened. The numbers are the kernel's.
    package enum Protection: Int32, Sendable {
        /// `FileProtectionType.complete`: neither read nor made while the iPhone is locked.
        case complete = 1
        /// `FileProtectionType.completeUnlessOpen`: not while the iPhone is locked, though a new one
        /// can be made then. For voices, and for what a sync changed.
        case unlessOpen = 2
        /// `FileProtectionType.completeUntilFirstUserAuthentication`: also in the background, once
        /// the iPhone has been unlocked since it was started.
        case untilFirstUnlock = 3
    }

    private static let draftSuffix = ".tmp"

    private let descriptor: Int32

    private init(_ descriptor: Int32) { self.descriptor = descriptor }

    deinit { close(descriptor) }

    // MARK: Opening

    /// `nil` when there is no such folder and it was not to be made.
    package static func open(_ url: URL, creating: Bool = false) throws -> YapPrivateFolder? {
        guard url.isFileURL, let path = YapPrivatePath.resolved(url.absoluteURL.path) else { throw Problem.unusable }
        var names = YapPrivatePath.names(in: path), missing: [String] = []
        while true {
            let path = "/" + names.joined(separator: "/")
            // The kernel refuses a link in any part of the path (`_ANY`), in one step. Opening
            // the folders one by one from the top would not do: an app may not open those
            // above its container.
            if let found = try call(orNil: ENOENT, { Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }) {
                return try missing.reversed().reduce(YapPrivateFolder(found)) { try $0.makeFolder($1) }
            }
            guard creating, let name = names.popLast() else { return nil }
            missing.append(name)
        }
    }

    /// Makes a folder in this one, unless it is there by now, and opens it.
    private func makeFolder(_ name: String) throws -> YapPrivateFolder {
        try Self.call(orNil: EEXIST) { mkdirat(descriptor, name, 0o700) }
        guard let made = try folder(name) else { throw Problem.unusable }
        return made
    }

    /// Opens a folder in this one. `nil` when there is none.
    func folder(_ name: String) throws -> YapPrivateFolder? {
        try Self.call(orNil: ENOENT) {
            openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }.map(YapPrivateFolder.init)
    }

    /// A C call that gives -1 when it fails, made again when a signal cut it short.
    @discardableResult
    private static func call(_ body: () -> Int32) throws -> Int32 {
        while true {
            let result = body()
            if result >= 0 { return result }
            if errno != EINTR { throw errno == ELOOP ? Problem.link : Problem.unusable }
        }
    }

    /// `nil` when it fails for that reason.
    @discardableResult
    private static func call(orNil reason: Int32, _ body: () -> Int32) throws -> Int32? {
        var isExpected = false
        do {
            return try call {
                let result = body()
                isExpected = result < 0 && errno == reason
                return result
            }
        } catch {
            if isExpected { return nil }
            throw error
        }
    }

    // MARK: Files

    /// The file of that name, `nil` when there is none. Throws when it is not a plain file.
    func file(_ name: String) throws -> File? {
        var info = stat()
        guard try Self.call(orNil: ENOENT, { fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) }) != nil else { return nil }
        return try Self.file(info)
    }

    private static func file(_ info: stat) throws -> File {
        switch info.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFLNK: throw Problem.link
        default: throw Problem.unusable
        }
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return File(bytes: Int(info.st_size), modified: Date(timeIntervalSince1970: modified))
    }

    /// What is in a file, `nil` when there is none.
    ///
    /// - Parameter protection: the least the file is to have. One that an earlier Yap wrote with less
    ///   is given it now. When that fails it is read all the same, and tried again the next time.
    package func read(_ name: String, protection: Protection? = nil) throws -> Data? {
        guard let opened = try openPlainFile(name) else { return nil }
        defer { close(opened) }
        let raised = protection.map { Self.raise(opened, to: $0) } ?? .notNeeded
        let data = try FileHandle(fileDescriptor: opened, closeOnDealloc: false).readToEnd() ?? Data()
        if raised != .notNeeded {
            // A new file in its place can have it from the start.
            if raised == .refused, let protection { try? write(data, to: name, protection: protection) }
            // Written by the same Yap, with as little.
            try? removeDrafts(of: name)
        }
        return data
    }

    /// Gives a file `protection` if it has less, without reading it.
    func protect(_ name: String, _ protection: Protection) throws {
        guard let opened = try openPlainFile(name) else { return }
        defer { close(opened) }
        if Self.raise(opened, to: protection) != .notNeeded { try? removeDrafts(of: name) }
    }

    /// Opens a file to read, `nil` when there is none. It is asked what it is once it is open, so it
    /// is that one everything after is about, and never what a link leads to.
    private func openPlainFile(_ name: String) throws -> Int32? {
        guard let opened = try Self.call(orNil: ENOENT, {
            openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }) else { return nil }
        do {
            var info = stat()
            try Self.call { fstat(opened, &info) }
            _ = try Self.file(info)
            return opened
        } catch {
            close(opened)
            throw error
        }
    }

    /// Writes a file in one piece: the new one takes the old one's place when it is complete.
    /// Throws when something that is not a plain file has the name.
    package func write(_ data: Data, to name: String, protection: Protection) throws {
        _ = try file(name)
        // A name of its own: the app and the keyboard may write at the same time.
        let draft = "\(name).\(UUID().uuidString)\(Self.draftSuffix)"
        let opened = try Self.call {
            openat(descriptor, draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        defer { close(opened) }
        do {
            // Before there is anything in it.
            try Self.protect(opened, protection)
            try FileHandle(fileDescriptor: opened, closeOnDealloc: false).write(contentsOf: data)
            try Self.call { fsync(opened) }
            _ = try file(name)
            try Self.call { renameat(descriptor, draft, descriptor, name) }
        } catch {
            try? remove(draft)
            throw error
        }
    }

    private static func protect(_ file: Int32, _ protection: Protection) throws {
        if fcntl(file, F_GETPROTECTIONCLASS) == protection.rawValue { return }
        guard fcntl(file, F_SETPROTECTIONCLASS, protection.rawValue) != 0 else { return }
        #if os(iOS) && !targetEnvironment(simulator)
        throw Problem.unusable
        #endif
        // A Mac's disk, and so the Simulator's, may have no protection classes or refuse one.
    }

    private enum Raise { case notNeeded, done, refused }

    /// Gives an open file `protection` unless it has that or more. The kernel's numbers go down as
    /// the protection goes up.
    private static func raise(_ file: Int32, to protection: Protection) -> Raise {
        let current = fcntl(file, F_GETPROTECTIONCLASS)
        // A disk without classes.
        guard current >= 0, !(1...protection.rawValue).contains(current) else { return .notNeeded }
        if fcntl(file, F_SETPROTECTIONCLASS, protection.rawValue) == 0 { return .done }
        return [ENOTSUP, EINVAL, ENOTTY].contains(errno) ? .notNeeded : .refused
    }

    /// Removes a file, or a link and not what it leads to. Never a folder.
    package func remove(_ name: String) throws {
        try Self.call(orNil: ENOENT) { unlinkat(descriptor, name, 0) }
    }

    /// Removes what writes of a file that were cut short left behind. One that is still under
    /// way elsewhere then fails, and changes nothing.
    func removeDrafts(of name: String) throws {
        for draft in try names() where draft.hasPrefix(name + ".") && draft.hasSuffix(Self.draftSuffix) {
            let id = draft.dropFirst(name.count + 1).dropLast(Self.draftSuffix.count)
            if UUID(uuidString: String(id)) != nil { try remove(draft) }
        }
    }

    // MARK: The folder

    /// The names of everything in it.
    package func names() throws -> [String] {
        // Opened again: the place reached in the list belongs to the open folder.
        let opened = try Self.call { openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard let list = fdopendir(opened) else {
            close(opened)
            throw Problem.unusable
        }
        defer { closedir(list) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(list) else {
                guard errno == 0 else { throw Problem.unusable }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    /// Removes a folder in this one, which has to be empty.
    func removeEmptyFolder(_ name: String) throws {
        try Self.call(orNil: ENOENT) { unlinkat(descriptor, name, AT_REMOVEDIR) }
    }

    /// Keeps the folder and all that is in it out of backups. What
    /// `URLResourceValues.isExcludedFromBackup` does, which only takes a path.
    package func excludeFromBackup() throws {
        let mark = try PropertyListSerialization.data(fromPropertyList: "com.apple.backupd", format: .binary, options: 0)
        try Self.call {
            mark.withUnsafeBytes {
                fsetxattr(descriptor, "com.apple.metadata:com_apple_backup_excludeItem", $0.baseAddress, $0.count, 0, 0)
            }
        }
    }
}
