import Darwin
import Foundation

/// Small files read and replaced by descriptor, with no symbolic link followed anywhere on the
/// way, so what was checked is what is used.
enum NoFollowFile {
    enum Contents: Equatable {
        case data(Data)
        case missing
        /// Something else stands there: a link, a pipe, a folder, or more bytes than allowed.
        case refused
        /// It could not be read just now, which says nothing about what it holds.
        case failed
    }

    private static let slash = UInt8(ascii: "/")

    /// The path to open, or nil for one that must not be: relative, with a NUL that would cut it
    /// short, or with a `..` anywhere, plain or under accents. Nothing is resolved first, since that would hide the `..`.
    ///
    /// Judged by its bytes, as the kernel will. To Swift a slash and a combining mark after it
    /// are one character that is not a slash, and `..` next to one would go unseen.
    static func canonicalPath(_ path: String) -> String? {
        let bytes = Array(path.utf8)
        guard bytes.first == slash, !bytes.contains(0), !hasParentPart(bytes) else { return nil }
        // Links on every Mac, so they are written as what they point at.
        for link in ["/var", "/tmp"] where bytes.starts(with: link.utf8) {
            if bytes.count == link.utf8.count || bytes[link.utf8.count] == slash { return "/private" + path }
        }
        return path
    }

    /// The path a file URL names, held to the same rule. Nil too for one whose escapes hide
    /// something: a NUL or a slash inside a name, or bytes that are not text.
    ///
    /// `path` cannot be trusted with these. It leaves an encoded NUL or slash as the text "%00"
    /// or "%2F", and is empty for bytes that are not UTF-8. A relative URL has its `..` resolved
    /// against the base before `path` shows it, so each URL is checked as it was written.
    static func canonicalPath(_ url: URL) -> String? {
        guard url.isFileURL else { return nil }
        var written: URL? = url
        while let link = written {
            guard let path = decodedPath(link, resolved: false), !hasParentPart(path.utf8) else { return nil }
            written = link.baseURL
        }
        // What was checked must also be what Foundation makes of it, for callers that go on with the URL.
        guard let path = decodedPath(url, resolved: true), path.utf8.elementsEqual(url.path(percentEncoded: false).utf8) else { return nil }
        return canonicalPath(path)
    }

    /// The path of `url` with its escapes decoded once, byte by byte, so "%2500" is the name "%00".
    private static func decodedPath(_ url: URL, resolved: Bool) -> String? {
        guard let encoded = URLComponents(url: url, resolvingAgainstBaseURL: resolved)?.percentEncodedPath else { return nil }
        var bytes: [UInt8] = []
        var rest = Array(encoded.utf8)[...]
        while let byte = rest.popFirst() {
            guard byte == UInt8(ascii: "%") else {
                bytes.append(byte)
                continue
            }
            guard let high = rest.popFirst().flatMap(hexDigit), let low = rest.popFirst().flatMap(hexDigit) else { return nil }
            let decoded = high << 4 | low
            guard decoded != 0, decoded != slash else { return nil }
            bytes.append(decoded)
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init)
    }

    /// A `..` between slashes, or one that only looks like something else: dots with accents or
    /// invisible characters on them. The kernel takes those for a name, but nobody names a folder
    /// so, and code that compares by character, or drops the marks, would see the dots.
    private static func hasParentPart(_ bytes: some Collection<UInt8>) -> Bool {
        bytes.split(separator: slash).contains { part in
            if part.elementsEqual("..".utf8) { return true }
            guard part.contains(where: { $0 >= 0x80 }) else { return false }
            let bare = String(decoding: part, as: UTF8.self).unicodeScalars.filter { !isMark($0) }
            return bare.elementsEqual("..".unicodeScalars) || bare.elementsEqual(".".unicodeScalars)
        }
    }

    /// Drawn on or joined to the character before it, or not drawn at all.
    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .format: true
        default: scalar.properties.isGraphemeExtend || scalar.properties.isEmojiModifier || scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    /// The canonical folder and the name in it. Nil for a path that must not be opened.
    static func split(_ path: String) -> (folder: String, name: String)? {
        guard let path = canonicalPath(path) else { return nil }
        var bytes = Array(path.utf8)
        while bytes.last == slash { bytes.removeLast() }
        guard let cut = bytes.lastIndex(of: slash) else { return nil }
        let name = String(decoding: bytes[(cut + 1)...], as: UTF8.self)
        guard name != "." else { return nil }
        return (cut == 0 ? "/" : String(decoding: bytes[..<cut], as: UTF8.self), name)
    }

    /// A descriptor on the folder at `path`, for the caller to close. With `create`, missing
    /// folders are made one at a time inside their opened parent, for this user alone.
    /// When nil, `errno` says why.
    static func openFolder(_ path: String, create: Bool = false) -> Int32? {
        guard let path = canonicalPath(path) else {
            errno = EINVAL
            return nil
        }
        let folder = retrying { open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }
        if folder >= 0 { return folder }
        guard create, errno == ENOENT, let (above, name) = split(path),
              let parent = openFolder(above, create: true) else { return nil }
        defer { close(parent) }
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { return nil }
        let made = retrying { openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        return made >= 0 ? made : nil
    }

    /// A descriptor on the plain file `name`, for the caller to close. Nil for anything else.
    static func openRegular(_ name: String, in folder: Int32) -> Int32? {
        regular(retrying { openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) })
    }

    /// The same for a file the user named, with no link anywhere on the way to it.
    static func openRegular(at url: URL) -> Int32? {
        guard let path = canonicalPath(url) else { return nil }
        return regular(retrying { open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) })
    }

    private static func regular(_ file: Int32) -> Int32? {
        guard file >= 0 else { return nil }
        var info = stat()
        if fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG { return file }
        close(file)
        return nil
    }

    /// Where an open file or folder is, as the file system has it: one spelling, however it was named.
    static func path(of descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH_NOFIRMLINK, &buffer) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    static func read(_ name: String, in folder: Int32, maxBytes: Int) -> Contents {
        // Non-blocking, so a pipe left under the name cannot hang the caller.
        let file = retrying { openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard file >= 0 else {
            switch errno {
            case ENOENT: return .missing
            case ELOOP, ENXIO, EOPNOTSUPP: return .refused
            default: return .failed
            }
        }
        defer { close(file) }
        return read(file, maxBytes: maxBytes)
    }

    /// Everything in the open file, or nothing of one that is larger than `maxBytes`, even if it
    /// grew after its size was looked at.
    static func read(_ file: Int32, maxBytes: Int) -> Contents {
        var info = stat()
        guard fstat(file, &info) == 0 else { return .failed }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes else { return .refused }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(maxBytes + 1, 64 * 1024))
        while true {
            let room = min(buffer.count, maxBytes + 1 - data.count)
            let count = retrying { Darwin.read(file, &buffer, room) }
            guard count >= 0 else { return .failed }
            if count == 0 { return .data(data) }
            data.append(contentsOf: buffer[..<count])
            guard data.count <= maxBytes else { return .refused }
        }
    }

    /// Puts `data` in place of `name` in one step, readable by this user alone. A link under that
    /// name is replaced, never written through. The caller holds the lock for `name`: the
    /// temporary name is fixed, so one left by a crash is cleared here.
    static func replace(_ name: String, in folder: Int32, with data: Data) -> Bool {
        let temporary = temporaryName(for: name)
        unlinkat(folder, temporary, 0)
        let file = retrying { openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        guard file >= 0 else { return false }
        let written = fchmod(file, 0o600) == 0 && write(data, to: file) && fsync(file) == 0
        close(file)
        guard written, renameat(folder, temporary, folder, name) == 0 else {
            unlinkat(folder, temporary, 0)
            return false
        }
        return true
    }

    /// The names of everything in the open folder, or nil when they cannot all be read.
    static func names(in folder: Int32) -> [String]? {
        // Opened again: how far the list has been read belongs to the open folder.
        let copy = retrying { openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard copy >= 0 else { return nil }
        guard let list = fdopendir(copy) else {
            close(copy)
            return nil
        }
        defer { closedir(list) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(list) else { return errno == 0 ? names : nil }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    /// Takes `name` away, with anything a crash left half written beside it. The caller holds the
    /// lock for `name`, or a write under way elsewhere could put it straight back.
    static func remove(_ name: String, in folder: Int32) -> Bool {
        // Typed, for Swift 6.2: it takes the two for C strings otherwise.
        let names: [String] = [temporaryName(for: name), name]
        return names.allSatisfy { unlinkat(folder, $0, 0) == 0 || errno == ENOENT }
    }

    private static func temporaryName(for name: String) -> String { ".\(name).tmp" }

    private static func write(_ data: Data, to file: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = retrying { Darwin.write(file, bytes.baseAddress! + offset, bytes.count - offset) }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    /// Runs `body` while holding `flock` on `name`, a file that is never removed, so every process
    /// locks the same one. Nil when the lock cannot be opened, or is not free within `patience`.
    static func withLock<T>(
        _ name: String, in folder: Int32, patience: TimeInterval = 10, _ body: () -> T
    ) -> T? {
        guard let file = openLock(name, in: folder) else { return nil }
        // Closing the descriptor lets the lock go.
        defer { close(file) }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(patience * 1_000_000_000)
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, DispatchTime.now().uptimeNanoseconds < deadline else { return nil }
            usleep(10_000)
        }
        return body()
    }

    /// APFS can answer ENOENT when several openers create one file at once without `O_EXCL`. So:
    /// open what is there, else make it exclusively, and go round again if someone else was first.
    private static func openLock(_ name: String, in folder: Int32) -> Int32? {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        for _ in 0..<100 {
            var file = openat(folder, name, flags)
            if file < 0, errno == ENOENT { file = openat(folder, name, flags | O_CREAT | O_EXCL, 0o600) }
            if file >= 0 {
                var info = stat()
                if fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() { return file }
                close(file)
                return nil
            }
            guard errno == EEXIST || errno == ENOENT || errno == EINTR else { return nil }
        }
        return nil
    }

    private static func retrying<T: SignedInteger>(_ call: () -> T) -> T {
        while true {
            let result = call()
            if result != -1 || errno != EINTR { return result }
        }
    }
}
