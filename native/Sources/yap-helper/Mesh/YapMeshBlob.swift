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
        let length = index == count - 1 ? attachment.bytes - (count - 1) * pieceBytes : pieceBytes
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

    func write(_ sealed: Data, _ index: Int, _ name: Data, isLast: Bool) throws {
        try open(name, creating: true) { file in
            var done = 0
            try sealed.withUnsafeBytes { bytes in
                while done < bytes.count {
                    done += try Self.call { pwrite(file, bytes.baseAddress! + done, bytes.count - done, off_t(index * YapMeshBlob.sealedBytes + done)) }
                }
            }
            // The store is about to say that all of it is here.
            if isLast { _ = try Self.call { Int(fsync(file)) } }
        }
    }

    /// Nil when it is not all there.
    func read(_ index: Int, _ length: Int, _ name: Data) throws -> Data? {
        try open(name, creating: false) { file -> Data? in
            var data = Data(count: length), done = 0
            try data.withUnsafeMutableBytes { bytes in
                while done < length {
                    let count = try Self.call { pread(file, bytes.baseAddress! + done, length - done, off_t(index * YapMeshBlob.sealedBytes + done)) }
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
            guard let piece = try read(index, Self.length(index, attachment), name) else { return nil }
            hash.update(data: piece)
        }
        return Data(hash.finalize())
    }

    static func length(_ index: Int, _ attachment: YapMeshAttachment) -> Int {
        index == attachment.pieces - 1 ? attachment.bytes - index * YapMeshBlob.pieceBytes + 16 : YapMeshBlob.sealedBytes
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
