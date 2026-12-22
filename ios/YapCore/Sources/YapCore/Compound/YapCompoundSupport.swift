import Foundation

// What the compound power-ups share: a protected file in the App Group, a lock two
// processes can hold in turn, a hash both devices agree on, and descriptions that never
// carry what was said. Foundation only, so the extensions can link all of it.

/// A type that holds spoken or written text. Printing one, or putting it in a log message,
/// shows its shape and never its words.
protocol YapRedactedDescription: CustomStringConvertible, CustomDebugStringConvertible {
    var redactedSummary: String { get }
}

extension YapRedactedDescription {
    public var description: String { "\(Self.self)(\(redactedSummary))" }
    public var debugDescription: String { description }
}

/// One JSON file, written whole or not at all and encrypted until the first unlock after
/// the device starts.
///
/// No symbolic link is ever followed, to the file, its lock, or any folder on the way to it.
/// A link in one of those places is refused, wherever it points and whether or not anything
/// is there.
struct YapCompoundFile: Sendable {
    /// What a read found. A file that is there and cannot be read (the iPhone has not been
    /// unlocked since it started) is not an empty one, and must not be written over.
    enum Contents {
        case missing
        case unreadable
        /// Larger than this app ever writes it, so not something it wrote. Not loaded.
        case oversized
        case data(Data)
    }

    /// `completeUntilFirstUserAuthentication`, as the kernel numbers it.
    static let protectionClass: Int32 = 3
    /// How long to wait for another process before giving up. Short on purpose: iOS ends an
    /// app that is suspended holding a lock in a shared container.
    static let lockTimeout: TimeInterval = 0.5

    let url: URL
    /// No more than this is ever written, or read into memory.
    let maxBytes: Int

    private var name: String { url.lastPathComponent }
    /// Where a write is prepared. Always the same name, so that one cut short leaves no more
    /// than this behind, and `remove` takes it along.
    private var temporaryName: String { name + ".tmp" }

    init(directory: URL, name: String, maxBytes: Int) {
        url = directory.appendingPathComponent(name, isDirectory: false)
        self.maxBytes = maxBytes
    }

    func read() -> Contents {
        let opened = withDirectory(creating: false) { directory -> Contents in
            let file = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { return errno == ENOENT ? .missing : .unreadable }
            defer { close(file) }
            guard Self.isRegularFile(file) else { return .unreadable }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            guard let data = try? handle.read(upToCount: maxBytes + 1) ?? Data() else { return .unreadable }
            return data.count > maxBytes ? .oversized : .data(data)
        }
        switch opened {
        case .success(let contents): return contents
        case .failure(let error): return error.code == .ENOENT ? .missing : .unreadable
        }
    }

    /// Call it holding the lock: two writes at once would prepare the same file.
    @discardableResult
    func write(_ data: Data) -> Bool {
        guard data.count <= maxBytes else { return false }
        let written = withDirectory(creating: true) { directory -> Bool in
            var existing = stat()
            if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                guard existing.st_mode & S_IFMT == S_IFREG else { return false }
            } else if errno != ENOENT {
                return false
            }
            // What a write that was cut short left, or a link put there. Never written into.
            guard Self.unlink(temporaryName, in: directory) else { return false }
            let file = openat(
                directory, temporaryName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600
            )
            guard file >= 0 else { return false }
            defer { close(file) }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            // Protected before there is anything in it.
            guard Self.protect(file), (try? handle.write(contentsOf: data)) != nil, fsync(file) == 0,
                  renameat(directory, temporaryName, directory, name) == 0 else {
                Self.unlink(temporaryName, in: directory)
                return false
            }
            return true
        }
        return (try? written.get()) ?? false
    }

    /// Whether the file is gone, including when it was never there. A link in its place is
    /// deleted itself, and what it points to is left alone.
    @discardableResult
    func remove() -> Bool {
        let removed = withDirectory(creating: false) { directory -> Bool in
            let isPreparedGone = Self.unlink(temporaryName, in: directory)
            return Self.unlink(name, in: directory) && isPreparedGone
        }
        switch removed {
        case .success(let isGone): return isGone
        case .failure(let error): return error.code == .ENOENT
        }
    }

    /// Runs `body` while no other process, and no other store in this one, is in here for the
    /// same file. `nil` when the lock could not be had in time; `body` has then not run.
    func withLock<T>(_ body: () -> T) -> T? {
        let opened = withDirectory(creating: true) { directory in
            openat(directory, name + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        }
        guard case .success(let descriptor) = opened, descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard Self.isRegularFile(descriptor) else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + Self.lockTimeout
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR,
                  ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            usleep(2_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return body()
    }

    // MARK: - Without Following Links

    /// Opens the folder and hands it to `body`, which names files inside it. The folder is
    /// then the one that was checked, whatever its path leads to by that time.
    private func withDirectory<T>(creating: Bool, _ body: (Int32) -> T) -> Result<T, POSIXError> {
        var path = url.deletingLastPathComponent().path
        // The system's own links, and the only ones there may be: temporary folders, and
        // some containers, are named by way of them.
        for alias in ["/var", "/tmp"] where path == alias || path.hasPrefix(alias + "/") {
            path = "/private" + path
        }
        let directory = Self.openDirectory(path, creating: creating)
        guard directory >= 0 else { return .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        defer { close(directory) }
        return .success(body(directory))
    }

    /// -1 with `errno` when it cannot be had. `O_NOFOLLOW_ANY` has the kernel refuse a link
    /// in any part of the path, in one step. Opening the folders above one after another
    /// would not do: an app may not open those that hold its container.
    private static func openDirectory(_ path: String, creating: Bool) -> Int32 {
        let found = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard found < 0, errno == ENOENT, creating else { return found }
        let name = (path as NSString).lastPathComponent
        let parentPath = (path as NSString).deletingLastPathComponent
        guard !parentPath.isEmpty, parentPath != path else {
            errno = ENOENT
            return -1
        }
        let parent = openDirectory(parentPath, creating: true)
        guard parent >= 0 else { return -1 }
        var directory: Int32 = -1
        if mkdirat(parent, name, 0o700) == 0 || errno == EEXIST {
            directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        let code = errno
        close(parent)
        errno = code
        return directory
    }

    private static func isRegularFile(_ descriptor: Int32) -> Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// Whether nothing has that name any more. Deletes a link and not what it points to, and
    /// never a folder.
    @discardableResult
    private static func unlink(_ name: String, in directory: Int32) -> Bool {
        unlinkat(directory, name, 0) == 0 || errno == ENOENT
    }

    /// `true` as well on a disk that has no protection classes, as a Mac's may not.
    private static func protect(_ descriptor: Int32) -> Bool {
        fcntl(descriptor, F_SETPROTECTIONCLASS, protectionClass) == 0 || errno == ENOTSUP || errno == ENOTTY
    }
}

/// SHA-256 without CryptoKit, for the short strings two devices have to agree on.
enum YapCompoundHash {
    static func sha256Hex(_ text: String) -> String {
        sha256(Array(text.utf8)).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    static func sha256(_ message: [UInt8]) -> [UInt8] {
        var state: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        var padded = message
        padded.append(0x80)
        while padded.count % 64 != 56 { padded.append(0) }
        let bits = UInt64(message.count) &* 8
        for shift in stride(from: UInt64(56), through: 0, by: -8) {
            padded.append(UInt8(truncatingIfNeeded: bits >> shift))
        }

        var w = [UInt32](repeating: 0, count: 64)
        for block in stride(from: 0, to: padded.count, by: 64) {
            for i in 0..<16 {
                let at = block + i * 4
                w[i] = UInt32(padded[at]) << 24 | UInt32(padded[at + 1]) << 16
                    | UInt32(padded[at + 2]) << 8 | UInt32(padded[at + 3])
            }
            for i in 16..<64 {
                let s0 = rotate(w[i - 15], 7) ^ rotate(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotate(w[i - 2], 17) ^ rotate(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var v = state
            for i in 0..<64 {
                let s1 = rotate(v[4], 6) ^ rotate(v[4], 11) ^ rotate(v[4], 25)
                let choice = (v[4] & v[5]) ^ (~v[4] & v[6])
                let t1 = v[7] &+ s1 &+ choice &+ constants[i] &+ w[i]
                let s0 = rotate(v[0], 2) ^ rotate(v[0], 13) ^ rotate(v[0], 22)
                let majority = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2])
                let t2 = s0 &+ majority
                v = [t1 &+ t2, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
            }
            for i in 0..<8 { state[i] = state[i] &+ v[i] }
        }
        return state.flatMap { word in
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> UInt32($0)) }
        }
    }

    private static func rotate(_ value: UInt32, _ by: UInt32) -> UInt32 {
        value >> by | value << (32 - by)
    }

    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
}
