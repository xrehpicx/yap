import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// The file of an attachment, cut into pieces that are each sealed for themselves:
///
///   piece   ChaCha20-Poly1305(the attachment's key, nonce: index, AAD: attachment id ‖ index ‖ whether it is the last)
///
/// A piece can be looked at alone, so a transfer can stop and go on, also from another device. What lies on
/// the disk is the same as what travels: a device that does not have the message holds nothing it can read.
enum YapMeshBlob {
    static let pieceBytes = 65_536
    static let sealedBytes = pieceBytes + 16
    /// Of a file of any size: large enough to go fast, and small enough to be in memory.
    static let maxPiece = 1_024 * 1_024

    static func pieces(_ bytes: Int) -> Int { (bytes + pieceBytes - 1) / pieceBytes }

    private static func nonce(_ index: Int) throws -> ChaChaPoly.Nonce {
        var writer = YapMeshWriter()
        writer.number(UInt32(0))
        writer.number(UInt64(index))
        return try ChaChaPoly.Nonce(data: writer.data)
    }

    private static func associated(_ id: Data, _ index: Int, _ count: Int) -> Data {
        var writer = YapMeshWriter()
        writer.raw(YapMesh.label("blob"))
        writer.raw(id)
        writer.number(UInt32(index))
        writer.byte(index == count - 1 ? 1 : 0)
        return writer.data
    }

    static func seal(_ plain: Data, _ index: Int, of count: Int, id: Data, key: Data) throws -> Data {
        let box = try ChaChaPoly.seal(
            plain, using: SymmetricKey(data: key), nonce: nonce(index), authenticating: associated(id, index, count))
        return box.ciphertext + box.tag
    }

    /// All of it, and its digest.
    static func seal(_ file: Data, id: Data, key: Data) throws -> (pieces: [Data], digest: Data) {
        let count = pieces(file.count), file = file.bytes
        var hash = SHA256()
        let sealed = try (0..<count).map { index in
            let from = index * pieceBytes
            let piece = try seal(file.subdata(in: from..<min(from + pieceBytes, file.count)), index, of: count, id: id, key: key)
            hash.update(data: piece)
            return piece
        }
        return (sealed, Data(hash.finalize()))
    }

    /// Throws `.notAuthentic` for a piece that was changed, or that belongs somewhere else.
    static func open(_ sealed: Data, _ index: Int, of attachment: YapMeshAttachment) throws -> Data {
        let sealed = sealed.bytes, count = attachment.pieces
        let length = index == count - 1 ? attachment.bytes - (count - 1) * attachment.pieceBytes : attachment.pieceBytes
        guard (0..<count).contains(index), sealed.count == length + 16,
              let box = try? ChaChaPoly.SealedBox(nonce: nonce(index), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)),
              let plain = try? ChaChaPoly.open(
                  box, using: SymmetricKey(data: attachment.key), authenticating: associated(attachment.id, index, count))
        else { throw YapMesh.Failure.notAuthentic }
        return plain
    }
}

/// The files beside the store, each called by the id of its message. Used on the queue of the engine, and no
/// file is open between two calls.
final class YapMeshBlobs {
    private let folder: YapMeshFolderProviding

    init(folder: YapMeshFolderProviding) { self.folder = folder }

    private func path(_ name: Data, creating: Bool) throws -> String? {
        try folder.blobs(creating: creating)?.appendingPathComponent(name.hex).path
    }

    private static func call(_ body: () -> Int) throws -> Int {
        while true {
            let result = body()
            if result >= 0 { return result }
            if errno != EINTR { throw YapMesh.Failure.unreadable }
        }
    }

    /// Nil when there is none and it was not to be made. Never goes through a link.
    private func open<T>(_ name: Data, creating: Bool, _ body: (Int32) throws -> T) throws -> T? {
        guard let path = try path(name, creating: creating) else { return nil }
        let flags = (creating ? O_RDWR | O_CREAT : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let file = Darwin.open(path, flags, 0o600)
        guard file >= 0 else {
            if errno == ENOENT, !creating { return nil }
            throw YapMesh.Failure.unreadable
        }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw YapMesh.Failure.unreadable }
        if creating, info.st_size == 0 { try Self.protect(file) }
        return try body(file)
    }

    /// `FileProtectionType.completeUnlessOpen`, before there is anything in it.
    private static func protect(_ file: Int32) throws {
        let unlessOpen: Int32 = 2
        if fcntl(file, F_GETPROTECTIONCLASS) == unlessOpen || fcntl(file, F_SETPROTECTIONCLASS, unlessOpen) == 0 { return }
        #if os(iOS) && !targetEnvironment(simulator)
        throw YapMesh.Failure.unreadable
        #endif
        // A Mac's disk may have no protection classes, or refuse one.
    }

    func write(_ sealed: Data, _ index: Int, _ name: Data, pieceBytes: Int = YapMeshBlob.pieceBytes, isLast: Bool) throws {
        try open(name, creating: true) { file in
            var done = 0
            try sealed.withUnsafeBytes { bytes in
                while done < bytes.count {
                    done += try Self.call { pwrite(file, bytes.baseAddress! + done, bytes.count - done, off_t(index * (pieceBytes + 16) + done)) }
                }
            }
            // The store is about to say that all of it is here.
            if isLast { _ = try Self.call { Int(fsync(file)) } }
        }
    }

    /// Nil when it is not all there.
    func read(_ index: Int, _ name: Data, _ attachment: YapMeshAttachment) throws -> Data? {
        try read(Self.length(index, attachment), at: index * (attachment.pieceBytes + 16), name)
    }

    private func read(_ length: Int, at start: Int, _ name: Data) throws -> Data? {
        try open(name, creating: false) { file -> Data? in
            var data = Data(count: length), done = 0
            try data.withUnsafeMutableBytes { bytes in
                while done < length {
                    let count = try Self.call { pread(file, bytes.baseAddress! + done, length - done, off_t(start + done)) }
                    if count == 0 { break }
                    done += count
                }
            }
            return done == length ? data : nil
        } ?? nil
    }

    func digest(_ name: Data, _ attachment: YapMeshAttachment) throws -> Data? {
        var hash = SHA256()
        for index in 0..<attachment.pieces {
            // Of a large one the seals of its pieces: each stands for all of its piece, which was looked at as it came.
            let length = Self.length(index, attachment), start = index * (attachment.pieceBytes + 16)
            guard let piece = try attachment.isLarge ? read(16, at: start + length - 16, name) : read(length, at: start, name) else { return nil }
            hash.update(data: piece)
        }
        return Data(hash.finalize())
    }

    static func length(_ index: Int, _ attachment: YapMeshAttachment) -> Int {
        index == attachment.pieces - 1 ? attachment.bytes - index * attachment.pieceBytes + 16 : attachment.pieceBytes + 16
    }

    /// A file that was sealed before its message had an id.
    func rename(_ name: Data, _ new: Data) throws {
        guard let from = try path(name, creating: true), let to = try path(new, creating: true), Darwin.rename(from, to) == 0
        else { throw YapMesh.Failure.unreadable }
    }

    /// Another one with the same in it, which takes no room of its own where the disk can do that.
    func copy(_ name: Data, _ new: Data) throws {
        guard let from = try path(name, creating: true), let to = try path(new, creating: true) else { throw YapMesh.Failure.unreadable }
        if clonefile(from, to, UInt32(CLONE_NOFOLLOW)) != 0 {
            unlink(to)
            guard copyfile(from, to, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW)) == 0 else { throw YapMesh.Failure.unreadable }
        }
        // Closed like the first one, whatever became of its attributes.
        _ = try open(new, creating: true) { try Self.protect($0) }
    }

    /// What is free on the disk they are on. Asked of the disk itself: what the system calls free for something
    /// important reads as nothing on some Macs.
    func freeSpace() -> Int64? {
        guard let folder = (try? folder.blobs(creating: true)) ?? nil else { return nil }
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { return nil }
        return Int64(clamping: UInt64(info.f_bavail) * UInt64(info.f_bsize))
    }

    func remove(_ name: Data) {
        guard let path = (try? path(name, creating: false)) ?? nil else { return }
        unlink(path)
    }

    /// What is there and nobody knows of any more: Yap was stopped between the store and the file.
    func sweep(keeping known: Set<Data>) {
        guard let folder = (try? folder.blobs(creating: false)) ?? nil else { return }
        let kept = Set(known.map(\.hex))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !kept.contains(name) {
            unlink(folder.appendingPathComponent(name).path)
        }
    }
}

/// Which pieces of a file are here, a bit for each. They come in any order, and what is missing is fetched whenever
/// a device of the sender is near.
struct YapMeshPieces: Equatable, Sendable {
    let count: Int
    private(set) var bits: Data

    init(count: Int, bits: Data? = nil) {
        self.count = count
        let length = (count + 7) / 8
        self.bits = bits?.count == length ? bits!.bytes : Data(count: length)
    }

    subscript(index: Int) -> Bool {
        get { bits[index / 8] & (0x80 >> UInt8(index % 8)) != 0 }
        set {
            if newValue { bits[index / 8] |= 0x80 >> UInt8(index % 8) } else { bits[index / 8] &= ~(0x80 >> UInt8(index % 8)) }
        }
    }

    /// The first ones that are not here, below `limit`.
    func missing(_ most: Int, below limit: Int) -> [Int] {
        var found: [Int] = [], index = 0
        while index < min(count, limit), found.count < most {
            // Eight at once: a file of a terabyte has a million of them.
            if index % 8 == 0, bits[index / 8] == 0xFF { index += 8 } else {
                if !self[index] { found.append(index) }
                index += 1
            }
        }
        return found
    }

    static func all(_ count: Int) -> YapMeshPieces {
        var pieces = YapMeshPieces(count: count)
        for index in 0..<count { pieces[index] = true }
        return pieces
    }
}
