import Foundation

/// The folder the trace is kept in, and the files one folder further down at most.
///
/// Everything is reached by descriptor, and no symbolic link is followed: not on the way to the
/// folder, not in it, and not in the place of a file. Files and folders are for this user alone, and
/// a file is replaced whole by a rename, protected before there is anything in it. One that others
/// may read, or that is protected less, is put right before a byte of it is read, or is not read.
///
/// A file here cannot be read while the iPhone is locked, and one can still be added then. It could be
/// replaced as well, which is for the store to refuse.
struct YapTraceFolder: Sendable {
    enum Contents: Equatable {
        case data(Data)
        case missing
        /// It is there and cannot be read: the iPhone is locked, it is no file of ours, or it cannot be
        /// kept from others. Never the same as there being nothing.
        case unreadable
    }

    struct Failure: Error { let code: Int32 }

    /// `FileProtectionType.completeUnlessOpen`, as the system numbers it.
    static let completeUnlessOpen: Int32 = 2

    let root: URL
    /// Sees to it that an open file has its protection class, and throws when it has not. Tests put
    /// one here that fails: a Mac's disk need not have classes at all.
    var protect: @Sendable (Int32) throws -> Void = { try Self.protect($0) }

    // MARK: Files

    func read(_ path: String) -> Contents {
        do {
            return try inFolder(of: path, creating: false) { folder, name in
                // Without O_NONBLOCK a pipe in the file's place would hold this up.
                let file = try Self.call { openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
                defer { close(file) }
                try Self.checkOwn(file)
                try Self.keepOthersOut(file, 0o600)
                try protect(file)
                let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
                return .data(try handle.readToEnd() ?? Data())
            }
        } catch {
            return (error as? Failure)?.code == ENOENT ? .missing : .unreadable
        }
    }

    func write(_ data: Data, to path: String) throws {
        try inFolder(of: path, creating: true) { folder, name in
            var info = stat()
            if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG else { throw Failure(code: ELOOP) }
            } else if errno != ENOENT {
                throw Failure(code: errno)
            }
            let draft = Self.draft(of: name)
            // What a write that was cut short left behind.
            unlinkat(folder, draft, 0)
            let file = try Self.call { openat(folder, draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
            defer { close(file) }
            do {
                _ = try Self.call { fchmod(file, 0o600) }
                try protect(file)
                try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
                _ = try Self.call { fsync(file) }
                _ = try Self.call { renameat(folder, draft, folder, name) }
            } catch {
                unlinkat(folder, draft, 0)
                throw error
            }
        }
    }

    /// Removes a file, or a folder with the files in it. Of a link only the link goes.
    func remove(_ path: String) {
        for name in names(in: path) { remove("\(path)/\(name)") }
        try? inFolder(of: path, creating: false) { folder, name in
            unlinkat(folder, Self.draft(of: name), 0)
            if unlinkat(folder, name, 0) != 0 { unlinkat(folder, name, AT_REMOVEDIR) }
        }
    }

    /// Removes a folder in it that nothing is in, and leaves any other.
    func removeIfEmpty(_ name: String) {
        try? inFolder(of: name, creating: false) { folder, name in _ = unlinkat(folder, name, AT_REMOVEDIR) }
    }

    // MARK: Marks

    /// Whether there is an empty file by this name, just as `write` makes one. Can be told also while
    /// the iPhone is locked, when no file can be opened. Anything else there, or a doubt, is a no, and
    /// so is one that is kept from being removed: it would still be there after `unmark`.
    func isMarked(_ path: String) -> Bool {
        (try? inFolder(of: path, creating: false) { folder, name in
            var info = stat()
            _ = try Self.call { fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) }
            guard info.st_flags & Self.staysPut == 0 else { return false }
            return info.st_mode == S_IFREG | 0o600 && info.st_uid == geteuid() && info.st_nlink == 1 && info.st_size == 0
        }) ?? false
    }

    /// The flags with which a file can be neither removed nor changed.
    private static let staysPut = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_NOUNLINK)

    /// Takes the mark away. One that cannot be removed is made to be none. Says whether there is none
    /// now, which is looked at and not taken from what the calls said.
    func unmark(_ path: String) -> Bool {
        try? inFolder(of: path, creating: false) { folder, name in
            unlinkat(folder, Self.draft(of: name), 0)
            if unlinkat(folder, name, 0) != 0, errno != ENOENT { fchmodat(folder, name, 0, AT_SYMLINK_NOFOLLOW) }
        }
        return !isMarked(path)
    }

    /// One name for each file: only one process has this folder, and one thread at a time.
    private static func draft(of name: String) -> String { ".\(name).tmp" }

    // MARK: Folders

    /// Makes the folder itself.
    func make() throws { close(try open(nil, creating: true)) }

    func names(in name: String) -> [String] {
        // `fdopendir` takes the descriptor over.
        guard let folder = try? open(name, creating: false) else { return [] }
        guard let stream = fdopendir(folder) else {
            close(folder)
            return []
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    // MARK: Getting there

    private func inFolder<T>(of path: String, creating: Bool, _ body: (Int32, String) throws -> T) throws -> T {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count), parts.allSatisfy(Self.isName), let name = parts.last else {
            throw Failure(code: EINVAL)
        }
        let folder = try open(parts.count == 2 ? parts[0] : nil, creating: creating)
        defer { close(folder) }
        return try body(folder, name)
    }

    private func open(_ name: String?, creating: Bool) throws -> Int32 {
        guard name.map(Self.isName) ?? true, let path = Self.path(of: root) else { throw Failure(code: EINVAL) }
        let top = try Self.openFolder(path, creating: creating)
        do { try Self.keepOthersOut(top, 0o700) } catch {
            close(top)
            throw error
        }
        guard let name else { return top }
        defer { close(top) }
        let folder = try Self.openFolder(name, in: top, creating: creating)
        do { try Self.keepOthersOut(folder, 0o700) } catch {
            close(folder)
            throw error
        }
        return folder
    }

    /// `O_NOFOLLOW_ANY` has the kernel refuse a link in any part of the path. Opening the folders
    /// above one after another would not do: an app may not open those that hold its container.
    private static func openFolder(_ path: [String], creating: Bool) throws -> Int32 {
        do {
            return try call { Darwin.open("/" + path.joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }
        } catch let failure as Failure where failure.code == ENOENT && creating && !path.isEmpty {
            let parent = try openFolder(Array(path.dropLast()), creating: true)
            defer { close(parent) }
            return try openFolder(path[path.count - 1], in: parent, creating: true)
        }
    }

    private static func openFolder(_ name: String, in parent: Int32, creating: Bool) throws -> Int32 {
        if creating, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw Failure(code: errno) }
        return try call { openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
    }

    /// Nil for a path with `..` or a zero in it, which none of ours has.
    private static func path(of url: URL) -> [String]? {
        let parts = url.path.split(separator: "/").map(String.init)
        guard url.isFileURL, !parts.isEmpty, parts.allSatisfy(isName) else { return nil }
        // The system's own links, by which an app's container and temporary folders are named.
        return ["var", "tmp"].contains(parts[0]) ? ["private"] + parts : parts
    }

    private static func isName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        return !bytes.isEmpty && !bytes.contains(0) && !bytes.contains(UInt8(ascii: "/")) && name != "." && name != ".."
    }

    // MARK: Calls

    /// A plain file of this user's with no other name: making it private changes nothing elsewhere.
    private static func checkOwn(_ file: Int32) throws {
        var info = stat()
        _ = try call { fstat(file, &info) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else { throw Failure(code: EPERM) }
    }

    /// Takes away every permission beyond `most`, and looks whether that worked.
    private static func keepOthersOut(_ file: Int32, _ most: mode_t) throws {
        func isPrivate() throws -> Bool {
            var info = stat()
            _ = try call { fstat(file, &info) }
            return info.st_mode & 0o7777 & ~most == 0
        }
        if try isPrivate() { return }
        _ = try call { fchmod(file, most) }
        guard try isPrivate() else { throw Failure(code: EPERM) }
    }

    private static func protect(_ file: Int32) throws {
        func isProtected() -> Bool { fcntl(file, F_GETPROTECTIONCLASS) == completeUnlessOpen }
        if isProtected() { return }
        let failure = fcntl(file, F_SETPROTECTIONCLASS, completeUnlessOpen) == 0 ? EPERM : errno
        if isProtected() { return }
        #if os(iOS) && !targetEnvironment(simulator)
        throw Failure(code: failure)
        #else
        // A Mac's disk, and so the Simulator's, need not have protection classes.
        _ = failure
        #endif
    }

    private static func call(_ body: () -> Int32) throws -> Int32 {
        while true {
            let result = body()
            if result != -1 { return result }
            if errno != EINTR { throw Failure(code: errno) }
        }
    }
}
