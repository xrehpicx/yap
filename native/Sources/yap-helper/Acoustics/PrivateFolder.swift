import Foundation

/// A folder of Yap's own, held open. It was reached without following a link anywhere on the way, and
/// everything after that is done by bare name from the open folder, so what was checked is what is
/// used. Same rules as `YapPrivateFolder` in YapCore, which `native/` cannot import.
final class PrivateFolder {
    enum Problem: Error, Equatable {
        /// The address is not one that may be used at all.
        case badAddress
        /// There is a link, or something else that is not a plain file or folder, in the way.
        case notPlain
        /// Another process kept the lock for too long.
        case busy
        case tooLarge
        case system(Int32)
    }

    private let descriptor: Int32

    private init(_ descriptor: Int32) { self.descriptor = descriptor }

    deinit { close(descriptor) }

    // MARK: The address

    /// The names on the way to `url`, from the top of the disk.
    ///
    /// Looked at byte by byte, like the kernel does. To Swift a "/" with a combining mark after it is
    /// one character, so searching the text for "/" or ".." would miss some.
    static func names(of url: URL) throws -> [String] {
        // As it was given and what it is relative to, each on its own: making the address absolute can
        // take a ".." out of either.
        for part in sequence(first: url, next: \.baseURL) {
            guard part.isFileURL, part.query == nil, part.fragment == nil,
                  (part.host(percentEncoded: true) ?? "").isEmpty else { throw Problem.badAddress }
            _ = try pathNames(part.relativeString)
        }
        let absolute = url.absoluteURL
        guard absolute.path(percentEncoded: true).utf8.first == slash else { throw Problem.badAddress }
        var names = try pathNames(absolute.path(percentEncoded: true)).filter { $0 != "." }
        // Whatever else in Yap reads this address goes by `path`. It has to mean the same place.
        guard let first = names.first, names == absolute.path.utf8.split(separator: slash).map({ String(Substring($0)) })
        else { throw Problem.badAddress }
        // The system's own two links, which begin the paths it gives out. No other link is allowed.
        if first == "var" || first == "tmp" { names.insert("private", at: 0) }
        return names
    }

    private static let slash = UInt8(ascii: "/")

    /// The names in a percent-encoded path. Refuses "..", a NUL, a slash that was written as "%2F",
    /// bytes that are not UTF-8, and dots in disguise.
    private static func pathNames(_ encoded: String) throws -> [String] {
        let bytes = Array(encoded.utf8)
        var names: [[UInt8]] = [[]]
        var i = 0
        while i < bytes.count {
            var byte = bytes[i]
            i += 1
            if byte == slash {
                names.append([])
                continue
            }
            if byte == UInt8(ascii: "%") {
                guard i + 1 < bytes.count, let high = hexValue(bytes[i]), let low = hexValue(bytes[i + 1])
                else { throw Problem.badAddress }
                byte = high << 4 | low
                i += 2
            }
            guard byte != 0, byte != slash else { throw Problem.badAddress }
            names[names.count - 1].append(byte)
        }
        return try names.filter { !$0.isEmpty }.map {
            guard let name = String(bytes: $0, encoding: .utf8), !leadsUp(name) else { throw Problem.badAddress }
            return name
        }
    }

    /// Whether a name is "..", or "." or ".." with accents or invisible characters on it. The kernel
    /// takes those for ordinary names, but nobody names a folder so, and code that drops the marks
    /// would see the dots. A plain "." stays where it is and is allowed.
    private static func leadsUp(_ name: String) -> Bool {
        let bare = name.unicodeScalars.filter { !isMark($0) }
        return bare.elementsEqual("..".unicodeScalars) || (bare.elementsEqual(".".unicodeScalars) && name.utf8.count > 1)
    }

    /// Drawn on or joined to the character before it, or not drawn at all.
    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .format: true
        default:
            scalar.properties.isGraphemeExtend || scalar.properties.isEmojiModifier
                || scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    /// The name of a file in the folder: one name, which stays in it.
    private static func checked(_ name: String) throws -> String {
        guard !name.isEmpty, name != ".", !leadsUp(name), !name.utf8.contains(slash), !name.utf8.contains(0)
        else { throw Problem.badAddress }
        return name
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    // MARK: Opening

    /// Nil when there is no such folder and it was not to be made. The folder itself has to belong to
    /// this user, and is closed to everybody else.
    static func open(_ url: URL, creating: Bool) throws -> PrivateFolder? {
        let names = try names(of: url)
        var descriptor = try call { Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        // One step at a time: `openat` without following a link, and `mkdirat` where nothing is.
        for name in names {
            let parent = descriptor
            defer { close(parent) }
            let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            var next = try call(orNil: ENOENT) { openat(parent, name, flags) }
            if next == nil, creating {
                try call(orNil: EEXIST) { mkdirat(parent, name, 0o700) }
                next = try call { openat(parent, name, flags) }
            }
            guard let next else { return nil }
            descriptor = next
        }
        let folder = PrivateFolder(descriptor)
        var info = stat()
        try call { fstat(descriptor, &info) }
        guard info.st_uid == geteuid() else { throw Problem.notPlain }
        if info.st_mode & 0o7777 != 0o700 { try call { fchmod(descriptor, 0o700) } }
        return folder
    }

    /// A C call that gives -1 when it fails, made again when a signal cut it short.
    @discardableResult
    private static func call(_ body: () -> Int32) throws -> Int32 {
        while true {
            let result = body()
            if result >= 0 { return result }
            switch errno {
            case EINTR: continue
            // What `O_NOFOLLOW` and `O_DIRECTORY` say of a link.
            case ELOOP, ENOTDIR: throw Problem.notPlain
            case let code: throw Problem.system(code)
            }
        }
    }

    @discardableResult
    private static func call(orNil code: Int32, _ body: () -> Int32) throws -> Int32? {
        do { return try call(body) } catch Problem.system(code) { return nil }
    }

    // MARK: Files

    /// What is in a file, nil when there is none.
    func read(_ name: String, maxBytes: Int) throws -> Data? {
        let name = try Self.checked(name)
        for _ in 0..<10 {
            // Non-blocking: a pipe in its place would be waited for.
            guard let file = try Self.call(orNil: ENOENT, {
                openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }) else { return nil }
            defer { close(file) }
            // `write` gave the name to a new file in between: read that one.
            guard let info = try Self.plainInfo(file) else { continue }
            guard info.st_size <= maxBytes else { throw Problem.tooLarge }
            // It may have grown since.
            let data = try FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: maxBytes + 1) ?? Data()
            guard data.count <= maxBytes else { throw Problem.tooLarge }
            return data
        }
        throw Problem.busy
    }

    /// Writes a file in one piece: the new one takes the old one's place when it is complete. Call under
    /// the lock. `isWanted` is asked last, when all that is left is to give it its name.
    /// Returns whether it did.
    @discardableResult
    func write(_ data: Data, to name: String, isWanted: () -> Bool = { true }) throws -> Bool {
        let name = try Self.checked(name)
        var info = stat()
        if try Self.call(orNil: ENOENT, { fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) }) != nil {
            guard info.st_mode & S_IFMT == S_IFREG else { throw Problem.notPlain }
        }
        // The same name each time, so one that a crash left behind does not stay.
        let draft = name + ".tmp"
        try Self.call(orNil: ENOENT) { unlinkat(descriptor, draft, 0) }
        let file = try Self.call {
            openat(descriptor, draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        defer { close(file) }
        do {
            try Self.call { fchmod(file, 0o600) }
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
            try Self.call { fsync(file) }
            guard isWanted() else {
                unlinkat(descriptor, draft, 0)
                return false
            }
            try Self.call { renameat(descriptor, draft, descriptor, name) }
            return true
        } catch {
            unlinkat(descriptor, draft, 0)
            throw error
        }
    }

    /// Whether anything has that name, a link too.
    func contains(_ name: String) throws -> Bool {
        let name = try Self.checked(name)
        var info = stat()
        return try Self.call(orNil: ENOENT) { fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) } != nil
    }

    /// Removes a file, or a link and not what it leads to. Never a folder.
    func remove(_ name: String) throws {
        let name = try Self.checked(name)
        try Self.call(orNil: ENOENT) { unlinkat(descriptor, name, 0) }
    }

    /// The names of everything in it.
    func names() throws -> [String] {
        // Opened again: the place reached in the list belongs to the open folder.
        let opened = try Self.call { openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard let list = fdopendir(opened) else {
            let code = errno
            close(opened)
            throw Problem.system(code)
        }
        defer { closedir(list) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(list) else {
                guard errno == 0 else { throw Problem.system(errno) }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    /// Keeps the folder and all that is in it out of backups. What `URLResourceValues.isExcludedFromBackup`
    /// does, which only takes a path.
    func excludeFromBackup() throws {
        let mark = try PropertyListSerialization.data(fromPropertyList: "com.apple.backupd", format: .binary, options: 0)
        try Self.call {
            mark.withUnsafeBytes {
                fsetxattr(descriptor, "com.apple.metadata:com_apple_backup_excludeItem", $0.baseAddress, $0.count, 0, 0)
            }
        }
    }

    /// About an open file, which has to be a plain one of this user's with exactly one name. Nil when it
    /// has none any more, because it was replaced or deleted after it was opened.
    private static func plainInfo(_ file: Int32) throws -> stat? {
        var info = stat()
        try call { fstat(file, &info) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else { throw Problem.notPlain }
        guard info.st_nlink != 0 else { return nil }
        guard info.st_nlink == 1 else { throw Problem.notPlain }
        return info
    }

    // MARK: The lock

    /// Runs `body` while nobody else has the lock, in this process or another. Throws `busy` when it did
    /// not get it within `seconds`, even if it got it a moment later. `clock` only ever goes forward.
    func withLock<T>(
        _ name: String = ".lock", waiting seconds: TimeInterval,
        clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, _ body: () throws -> T
    ) throws -> T {
        let file = try lock(Self.checked(name), by: clock() + seconds, clock)
        // Closing it lets go of the lock.
        defer { close(file) }
        return try body()
    }

    /// The lock file, open and locked.
    private func lock(_ name: String, by end: TimeInterval, _ clock: () -> TimeInterval) throws -> Int32 {
        while true {
            let file = try openLock(name)
            var isLocked = false
            defer { if !isLocked { close(file) } }
            guard let opened = try Self.plainInfo(file) else {
                guard clock() <= end else { throw Problem.busy }
                continue
            }
            // Nothing is ever written to it, so one that holds something is another kind of file.
            guard opened.st_size == 0 else { throw Problem.notPlain }
            while flock(file, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                guard code == EWOULDBLOCK || code == EINTR else { throw Problem.system(code) }
                let left = end - clock()
                guard left > 0 else { throw Problem.busy }
                usleep(UInt32(min(0.01, left) * 1_000_000))
            }
            // Somebody may have put another file in its place, and others would lock that one.
            var current = stat()
            let isThere = try Self.call(orNil: ENOENT) { fstatat(descriptor, name, &current, AT_SYMLINK_NOFOLLOW) } != nil
            guard clock() <= end else { throw Problem.busy }
            if isThere, current.st_dev == opened.st_dev, current.st_ino == opened.st_ino {
                // Whoever had the lock may have written to the file or given it a second name, so what
                // was true before the wait is looked at again.
                guard let now = try Self.plainInfo(file), now.st_size == 0 else { throw Problem.notPlain }
                isLocked = true
                return file
            }
        }
    }

    private func openLock(_ name: String) throws -> Int32 {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        // Not `O_CREAT` alone: when several make it at the same moment, APFS tells some of them that it
        // does not exist. Nobody deletes it, so the next time round it is there.
        for _ in 0..<10 {
            if let file = try Self.call(orNil: ENOENT, { openat(descriptor, name, flags) }) { return file }
            if let file = try Self.call(orNil: EEXIST, {
                openat(descriptor, name, flags | O_CREAT | O_EXCL, 0o600)
            }) { return file }
        }
        throw Problem.system(ENOENT)
    }
}
