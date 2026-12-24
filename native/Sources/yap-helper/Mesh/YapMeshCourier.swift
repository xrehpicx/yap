import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

// Fetching files. Nobody sends one unasked: whoever has the message asks for it, piece by piece, and goes on where
// it stopped.
//
// A file is where its sender keeps it, and is only ever had from there: from the sender's own devices, or from
// another device of the person who got it. Nobody hands on what somebody else sent.
extension YapMeshMailroom {
    /// How many pieces are asked for at once. What is said meanwhile goes in between.
    static let window = 8
    /// Pieces of a large file are sixteen times as large.
    static let largeWindow = 4
    /// What stands in `wanted`: fetched when it is small, always, or only once somebody asks again.
    private enum Wanted: Int64 {
        case ifSmall = 0
        case yes = 1
        case no = 2
        case paused = 3
        case noRoom = 4
    }

    static var pausedMark: Int64 { Wanted.paused.rawValue }
    static var noRoomMark: Int64 { Wanted.noRoom.rawValue }

    static func isFetched(bytes: Int, kind: Int64, wanted: Int64) -> Bool {
        wanted == Wanted.yes.rawValue
            || wanted == Wanted.ifSmall.rawValue && (bytes <= YapMeshAttachment.autoBytes || kind == Int64(YapMeshAttachment.Kind.voice.rawValue))
    }

    private func attachment(_ message: Data) throws -> YapMeshAttachment? {
        guard let sealed = try db.first("SELECT body_sealed FROM messages WHERE id = ?1 AND removed = 0 AND kind = 2", [.blob(message)], {
            $0.isNull(0) ? nil : $0.blob(0)
        }) ?? nil else { return nil }
        return try YapMeshMediaBody(body: db.open(sealed, "messages", message)).attachment
    }

    private func have(_ message: Data) throws -> Int? {
        try db.first("SELECT have FROM attachments WHERE message = ?1", [.blob(message)]) { Int($0.int(0)) }
    }

    /// Of a small file those from the beginning on, of a large one whichever came.
    private func pieces(_ message: Data, _ attachment: YapMeshAttachment) throws -> YapMeshPieces? {
        try db.first("SELECT have, bits FROM attachments WHERE message = ?1", [.blob(message)]) { row in
            let have = Int(row.int(0))
            if attachment.isLarge, !row.isNull(1) { return YapMeshPieces(count: attachment.pieces, bits: row.blob(1)) }
            var pieces = YapMeshPieces(count: attachment.pieces)
            for index in 0..<min(have, attachment.pieces) { pieces[index] = true }
            return pieces
        }
    }

    private func keep(_ pieces: YapMeshPieces, _ have: Int, _ message: Data, _ attachment: YapMeshAttachment) throws {
        try db.run(
            "UPDATE attachments SET have = ?2, bits = ?3 WHERE message = ?1",
            [.blob(message), .int(Int64(have)), attachment.isLarge ? .blob(pieces.bits) : .null])
    }

    // MARK: Sending one

    private func checkOutgoing(_ attachment: YapMeshAttachment, caption: String) throws {
        guard caption.count <= YapMeshMediaBody.captionLimit, attachment.thumbnail.count <= YapMeshAttachment.maxThumbnail
        else { throw YapMesh.Failure.tooLarge }
        guard attachment.attribution.owner == me else { throw YapMesh.Failure.notAuthentic }
        guard attachment.expires.map({ $0 > now() }) ?? true else { throw YapMesh.Failure.gone }
    }

    /// `sealed` is what `YapMeshBlob.seal` made of the file. Kept in one go with the message.
    func send(_ attachment: YapMeshAttachment, _ sealed: [Data], caption: String, to identity: Data, replyTo: Data?) throws -> Data {
        guard attachment.bytes <= YapMeshAttachment.maxBytes, attachment.pieces == sealed.count else { throw YapMesh.Failure.tooLarge }
        return try send(attachment, caption: caption, to: identity, replyTo: replyTo) { id in
            for (index, piece) in sealed.enumerated() { try store.blobs.write(piece, index, id, isLast: index == sealed.count - 1) }
        }
    }

    /// The pieces are on the disk already, under the id of the attachment.
    ///
    /// - Parameter isLast: nobody else gets the same file, so that it need not stay there.
    func send(hosted attachment: YapMeshAttachment, caption: String, to identity: Data, replyTo: Data?, isLast: Bool = true) throws -> Data {
        try send(attachment, caption: caption, to: identity, replyTo: replyTo) {
            isLast ? try store.blobs.rename(attachment.id, $0) : try store.blobs.copy(attachment.id, $0)
        }
    }

    private func send(
        _ attachment: YapMeshAttachment, caption: String, to identity: Data, replyTo: Data?, place: (Data) throws -> Void
    ) throws -> Data {
        try checkOutgoing(attachment, caption: caption)
        var written: Data?
        do {
            return try say(.media, to: identity, body: { YapMeshMediaBody(attachment, caption: caption, replyTo: replyTo).body }) { id in
                written = id
                if attachment.pieces > 0 { try place(id) }
                try keep(.all(attachment.pieces), attachment.pieces, id, attachment)
            }
        } catch {
            if let written { store.blobs.remove(written) }
            throw error
        }
    }

    /// Throws when a file of so many bytes would leave no room on the disk.
    func checkRoom(for bytes: Int64) throws {
        if let free = freeSpace(), free - bytes < limits.reserve { throw YapMesh.Failure.noRoom }
    }

    // MARK: Asking

    /// Whether it is to be had over this link: from its sender, or from another device of one's own.
    private func isSource(_ exchange: YapMeshExchange, of message: Data) throws -> Bool {
        try exchange.isOwn || db.first("SELECT author FROM messages WHERE id = ?1", [.blob(message)]) { $0.blob(0) } == exchange.identity
    }

    /// The next one to ask this side for, and news of those it asked for in vain.
    func askForFiles(_ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        guard exchange.kind != .bluetooth else { return [] }
        var frames: [YapMeshFrame] = []
        let here = try exchange.owed.filter { try have($0.key) ?? 0 > $0.value }.keys
        if !here.isEmpty {
            here.forEach { exchange.owed[$0] = nil }
            frames.append(.blobHave(Array(here.prefix(YapMeshFrame.maxIDs))))
        }
        if let asked = exchange.asked {
            // Taken back, run out, or stopped on its way.
            let isWanted = try db.first("SELECT wanted FROM attachments WHERE message = ?1", [.blob(asked.message)]) { $0.int(0) }
            if let isWanted, ![Self.pausedMark, Self.noRoomMark, Wanted.no.rawValue].contains(isWanted) { return frames }
            exchange.asked = nil
        }
        let others = askedElsewhere(than: exchange)
        for (message, bytes, kind, wanted, have, head) in try db.all(
            """
            SELECT message, bytes, kind, wanted, have, head FROM attachments
            WHERE have < pieces ORDER BY kind <> \(YapMeshAttachment.Kind.voice.rawValue), wanted <> 1, bytes, message
            """, [], { ($0.blob(0), Int($0.int(1)), $0.int(2), $0.int(3), Int($0.int(4)), Int($0.int(5))) })
        where !exchange.lacks.contains(message) && !others.contains(message) {
            let isAll = Self.isFetched(bytes: bytes, kind: kind, wanted: wanted)
            guard isAll || wanted == Wanted.ifSmall.rawValue && have < head, try isSource(exchange, of: message),
                  let attachment = try attachment(message), let pieces = try pieces(message, attachment) else { continue }
            let next = pieces.missing(attachment.isLarge ? Self.largeWindow : Self.window, below: isAll ? attachment.pieces : head)
            guard let first = next.first else { continue }
            // Before the first byte: a file that does not fit is not begun.
            if attachment.isLarge, (try? checkRoom(for: Int64((attachment.pieces - have) * attachment.pieceBytes))) == nil {
                try db.run("UPDATE attachments SET wanted = \(Self.noRoomMark) WHERE message = ?1", [.blob(message)])
                continue
            }
            exchange.asked = (message, attachment, Set(next))
            asking.append(YapMeshAsking(exchange))
            frames.append(attachment.isLarge ? .pieceWant(message, next.map { UInt32($0) }) : .blobWant(message, from: UInt32(first)))
            break
        }
        return frames
    }

    private func askedElsewhere(than exchange: YapMeshExchange) -> Set<Data> {
        asking.removeAll { $0.exchange?.asked == nil }
        return Set(asking.compactMap { $0.exchange === exchange ? nil : $0.exchange?.asked?.message })
    }

    /// Only of this person's own to somebody else, and only to somebody who may read the message.
    private func mayHandOver(_ id: Data, _ exchange: YapMeshExchange) throws -> Bool {
        guard let (log, isMine) = try db.first("SELECT log, mine FROM messages WHERE id = ?1", [.blob(id)], { ($0.blob(0), $0.int(1) == 1) }),
              isMine || exchange.isOwn else { return false }
        return try shared(with: exchange).contains(log) || sharedLogs(with: exchange).contains { $0.id == log }
    }

    private func vain(_ id: Data, _ index: Int, _ exchange: YapMeshExchange) -> [YapMeshFrame] {
        if exchange.owed.count < YapMeshFrame.maxIDs { exchange.owed[id] = max(index, 0) }
        return [.blob(id, UInt32(clamping: index), Data())]
    }

    func handOver(_ id: Data, from: Int, _ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        guard let attachment = try attachment(id), !attachment.isLarge, let have = try have(id), from >= 0, from < have, try mayHandOver(id, exchange)
        else { return vain(id, from, exchange) }
        return try handOver(id, Array(from..<min(from + Self.window, have)), attachment, exchange)
    }

    func handOver(_ id: Data, _ wanted: [Int], _ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        guard let first = wanted.first else { return [] }
        guard let attachment = try attachment(id), attachment.isLarge, let pieces = try pieces(id, attachment), try mayHandOver(id, exchange),
              wanted.count <= Self.largeWindow, wanted.allSatisfy({ (0..<attachment.pieces).contains($0) && pieces[$0] })
        else { return vain(id, first, exchange) }
        return try handOver(id, wanted, attachment, exchange)
    }

    private func handOver(_ id: Data, _ wanted: [Int], _ attachment: YapMeshAttachment, _ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        var frames: [YapMeshFrame] = []
        for index in wanted {
            guard let piece = try store.blobs.read(index, id, attachment) else {
                // The file is not what the store says it is.
                try lose(index, of: id, attachment)
                break
            }
            frames.append(.blob(id, UInt32(index), piece))
        }
        return frames.isEmpty ? [.blob(id, UInt32(wanted[0]), Data())] : frames
    }

    /// A piece that is not here after all. Of a small file nothing after it counts either.
    private func lose(_ index: Int, of id: Data, _ attachment: YapMeshAttachment) throws {
        guard attachment.isLarge, var pieces = try pieces(id, attachment), let have = try have(id) else {
            return try db.run("UPDATE attachments SET have = ?2 WHERE message = ?1", [.blob(id), .int(Int64(index))])
        }
        guard pieces[index] else { return }
        pieces[index] = false
        try keep(pieces, have - 1, id, attachment)
    }

    /// One piece. Whether the screen should know, and what to ask for next.
    func takePiece(_ piece: Data, _ index: Int, of id: Data, _ exchange: YapMeshExchange) throws -> (frames: [YapMeshFrame], hasChanged: Bool) {
        guard let asked = exchange.asked, asked.message == id else { return ([], false) }
        guard let have = try have(id), var pieces = try pieces(id, asked.attachment) else {
            exchange.asked = nil
            return (try askForFiles(exchange), false)
        }
        guard !(0..<asked.attachment.pieces).contains(index) || !pieces[index] else { return ([], false) }
        func giveUp() throws -> ([YapMeshFrame], Bool) {
            exchange.asked = nil
            exchange.lacks.insert(id)
            return (try askForFiles(exchange), true)
        }
        guard asked.pieces.contains(index) || (!asked.attachment.isLarge && index == have), !piece.isEmpty,
              (try? YapMeshBlob.open(piece, index, of: asked.attachment)) != nil else { return try giveUp() }
        // No room on the disk, say. The link is as good as before.
        do {
            try store.blobs.write(piece, index, id, pieceBytes: asked.attachment.pieceBytes, isLast: have + 1 == asked.attachment.pieces)
        } catch { return try giveUp() }
        pieces[index] = true
        try keep(pieces, have + 1, id, asked.attachment)
        exchange.asked?.pieces.remove(index)
        if have + 1 == asked.attachment.pieces {
            // Whoever has the message could have sealed other pieces with its key. Only the sender signed this.
            guard try store.blobs.digest(id, asked.attachment) == asked.attachment.digest else {
                try db.run("UPDATE attachments SET have = 0, bits = NULL WHERE message = ?1", [.blob(id)])
                doomed.insert(id)
                return try giveUp()
            }
            exchange.asked = nil
            try db.run("UPDATE attachments SET opened = ?2 WHERE message = ?1", [.blob(id), .date(now())])
            try trimFiles(keeping: id)
            return (try askForFiles(exchange), true)
        }
        guard exchange.asked?.pieces.isEmpty == true else { return ([], false) }
        exchange.asked = nil
        return (try askForFiles(exchange), true)
    }

    /// Lets go of the files of others that were not opened for the longest time. They can be had again as long
    /// as the sender shares them, once somebody asks. A large one was asked for, and stays until it is let go of.
    private func trimFiles(keeping new: Data) throws {
        let size = "MIN(bytes, have * \(YapMeshBlob.pieceBytes))"
        var held = try db.int("SELECT SUM(\(size)) FROM attachments WHERE mine = 0 AND have > 0 AND large = 0")
        for (id, bytes) in try db.all(
            "SELECT message, \(size) FROM attachments WHERE mine = 0 AND have > 0 AND large = 0 ORDER BY opened, message", [],
            { ($0.blob(0), $0.int(1)) }) where id != new {
            guard held > Int64(limits.cache) else { break }
            try db.run("UPDATE attachments SET have = 0, wanted = \(Wanted.no.rawValue) WHERE message = ?1", [.blob(id)])
            doomed.insert(id)
            held -= bytes
        }
    }

    // MARK: Opening one

    /// For opening it piece by piece. Throws unless all of it is here.
    func opening(_ id: Data) throws -> YapMeshAttachment {
        try expire()
        guard let attachment = try attachment(id), let have = try have(id) else { throw YapMesh.Failure.gone }
        guard have >= attachment.pieces else { throw YapMesh.Failure.notHere }
        return attachment
    }

    func piece(_ index: Int, of id: Data, _ attachment: YapMeshAttachment) throws -> Data {
        if let sealed = try store.blobs.read(index, id, attachment), let piece = try? YapMeshBlob.open(sealed, index, of: attachment) { return piece }
        try change {
            if attachment.isLarge { try lose(index, of: id, attachment) } else {
                // Cut short or changed on the disk: it is of no use, and is fetched whole once more.
                try db.run("UPDATE attachments SET have = 0 WHERE message = ?1", [.blob(id)])
                doomed.insert(id)
            }
        }
        throw YapMesh.Failure.notHere
    }

    /// What is in the file, in memory and nowhere else. Not for one that is too large for it.
    func file(of id: Data) throws -> Data {
        let attachment = try opening(id)
        guard attachment.bytes <= YapMeshAttachment.maxBytes else { throw YapMesh.Failure.tooLarge }
        var file = Data(capacity: attachment.bytes)
        for index in 0..<attachment.pieces { file += try piece(index, of: id, attachment) }
        try db.run("UPDATE attachments SET opened = ?2 WHERE message = ?1", [.blob(id), .date(now())])
        return file
    }

    /// The beginning of a file, as soon as so much of it is here.
    func head(of id: Data) throws -> Data {
        try expire()
        guard let attachment = try attachment(id), let pieces = try pieces(id, attachment) else { throw YapMesh.Failure.gone }
        guard attachment.headBytes <= YapMeshAttachment.maxBytes else { throw YapMesh.Failure.tooLarge }
        guard pieces.missing(1, below: attachment.headPieces).isEmpty else { throw YapMesh.Failure.notHere }
        var head = Data()
        for index in 0..<attachment.headPieces { head += try piece(index, of: id, attachment) }
        return head.prefix(attachment.headBytes).bytes
    }

    func markPlayed(_ id: Data) throws { try db.run("UPDATE attachments SET played = 1 WHERE message = ?1", [.blob(id)]) }

    /// Somebody wants to see it, however large it is. Also what goes on after a pause.
    func want(_ id: Data) throws {
        guard let attachment = try attachment(id), let have = try have(id) else { throw YapMesh.Failure.gone }
        if attachment.isLarge { try checkRoom(for: Int64((attachment.pieces - have) * attachment.pieceBytes)) }
        try db.run("UPDATE attachments SET wanted = \(Wanted.yes.rawValue) WHERE message = ?1", [.blob(id)])
        for one in asking { one.exchange?.lacks.remove(id) }
    }

    /// What is here of it stays, and is where it goes on.
    func pause(_ id: Data) throws {
        try db.run("UPDATE attachments SET wanted = \(Wanted.paused.rawValue) WHERE message = ?1 AND have < pieces", [.blob(id)])
    }

    /// Makes room: the file goes, and the message stays. It can be had again from its sender.
    func letGo(_ id: Data) throws {
        try change {
            try db.run("UPDATE attachments SET have = 0, bits = NULL, wanted = \(Wanted.no.rawValue) WHERE message = ?1 AND mine = 0", [.blob(id)])
            if try db.int("SELECT changes()") > 0 { doomed.insert(id) }
        }
    }
}

/// A link that was asked for a file. Gone with the link, and then somebody else is asked.
struct YapMeshAsking {
    weak var exchange: YapMeshExchange?
    init(_ exchange: YapMeshExchange) { self.exchange = exchange }
}
