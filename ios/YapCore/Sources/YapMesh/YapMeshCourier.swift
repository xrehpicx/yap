import Foundation
#if canImport(YapCore)
import YapCore
#endif

// Fetching files. Nobody sends one unasked: whoever has the message asks for it, piece by piece and from
// where it stopped, whichever of the devices that have it is near.
extension YapMeshMailroom {
    /// How many pieces are asked for at once. What is said meanwhile goes in between.
    static let window = 8
    /// What stands in `wanted`: fetched when it is small, always, or only once somebody asks again.
    private enum Wanted: Int64 {
        case ifSmall = 0
        case yes = 1
        case no = 2
    }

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

    // MARK: Sending one

    /// `sealed` is what `YapMeshBlob.seal` made of the file. Kept in one go with the message.
    func send(_ attachment: YapMeshAttachment, _ sealed: [Data], caption: String, to identity: Data, replyTo: Data?) throws -> Data {
        guard caption.count <= YapMeshMediaBody.captionLimit, attachment.bytes <= YapMeshAttachment.maxBytes,
              attachment.thumbnail.count <= YapMeshAttachment.maxThumbnail, attachment.pieces == sealed.count
        else { throw YapMesh.Failure.tooLarge }
        guard attachment.attribution.owner == me else { throw YapMesh.Failure.notAuthentic }
        guard attachment.expires.map({ $0 > now() }) ?? true else { throw YapMesh.Failure.gone }
        var written: Data?
        do {
            return try say(.media, to: identity, body: { YapMeshMediaBody(attachment, caption: caption, replyTo: replyTo).body }) { id in
                written = id
                for (index, piece) in sealed.enumerated() { try store.blobs.write(piece, index, id, isLast: index == sealed.count - 1) }
                try db.run("UPDATE attachments SET have = pieces WHERE message = ?1", [.blob(id)])
            }
        } catch {
            if let written { store.blobs.remove(written) }
            throw error
        }
    }

    // MARK: Asking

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
            // Taken back or run out on its way.
            guard try have(asked.message) == nil else { return frames }
            exchange.asked = nil
        }
        let chats = Set(try shared(with: exchange)), others = askedElsewhere(than: exchange)
        for (message, chat, bytes, kind, wanted, have) in try db.all(
            """
            SELECT message, conversation, bytes, kind, wanted, have FROM attachments
            WHERE have < pieces ORDER BY kind <> \(YapMeshAttachment.Kind.voice.rawValue), wanted <> 1, bytes, message
            """, [], { ($0.blob(0), $0.blob(1), Int($0.int(2)), $0.int(3), $0.int(4), Int($0.int(5))) })
        where chats.contains(chat) && !exchange.lacks.contains(message) && !others.contains(message)
            && Self.isFetched(bytes: bytes, kind: kind, wanted: wanted) {
            guard let attachment = try attachment(message) else { continue }
            exchange.asked = (message, attachment, min(have + Self.window, attachment.pieces))
            asking.append(YapMeshAsking(exchange))
            frames.append(.blobWant(message, from: UInt32(have)))
            break
        }
        return frames
    }

    private func askedElsewhere(than exchange: YapMeshExchange) -> Set<Data> {
        asking.removeAll { $0.exchange?.asked == nil }
        return Set(asking.compactMap { $0.exchange === exchange ? nil : $0.exchange?.asked?.message })
    }

    func handOver(_ id: Data, from: Int, _ exchange: YapMeshExchange) throws -> [YapMeshFrame] {
        guard let attachment = try attachment(id), let have = try have(id), from >= 0, from < have,
              let chat = try db.first("SELECT conversation FROM attachments WHERE message = ?1", [.blob(id)], { $0.blob(0) }),
              try shared(with: exchange).contains(chat)
        else {
            if exchange.owed.count < YapMeshFrame.maxIDs { exchange.owed[id] = max(from, 0) }
            return [.blob(id, UInt32(clamping: from), Data())]
        }
        var frames: [YapMeshFrame] = []
        for index in from..<min(from + Self.window, have) {
            guard let piece = try store.blobs.read(index, YapMeshBlobs.length(index, attachment), id) else {
                // The file is not what the store says it is.
                try db.run("UPDATE attachments SET have = ?2 WHERE message = ?1", [.blob(id), .int(Int64(index))])
                break
            }
            frames.append(.blob(id, UInt32(index), piece))
        }
        return frames.isEmpty ? [.blob(id, UInt32(from), Data())] : frames
    }

    /// One piece. Whether the screen should know, and what to ask for next.
    func takePiece(_ piece: Data, _ index: Int, of id: Data, _ exchange: YapMeshExchange) throws -> (frames: [YapMeshFrame], hasChanged: Bool) {
        guard let asked = exchange.asked, asked.message == id else { return ([], false) }
        guard let have = try have(id) else {
            exchange.asked = nil
            return (try askForFiles(exchange), false)
        }
        guard index >= have else { return ([], false) }
        func giveUp() throws -> ([YapMeshFrame], Bool) {
            exchange.asked = nil
            exchange.lacks.insert(id)
            return (try askForFiles(exchange), true)
        }
        guard index == have, !piece.isEmpty, (try? YapMeshBlob.open(piece, index, of: asked.attachment)) != nil else { return try giveUp() }
        // No room on the disk, say. The link is as good as before.
        do { try store.blobs.write(piece, index, id, isLast: index + 1 == asked.attachment.pieces) } catch { return try giveUp() }
        let next = index + 1
        try db.run("UPDATE attachments SET have = ?2 WHERE message = ?1", [.blob(id), .int(Int64(next))])
        if next == asked.attachment.pieces {
            // Whoever has the message could have sealed other pieces with its key. Only the sender signed this.
            guard try store.blobs.digest(id, asked.attachment) == asked.attachment.digest else {
                try db.run("UPDATE attachments SET have = 0 WHERE message = ?1", [.blob(id)])
                doomed.insert(id)
                return try giveUp()
            }
            exchange.asked = nil
            try db.run("UPDATE attachments SET opened = ?2 WHERE message = ?1", [.blob(id), .date(now())])
            try trimFiles(keeping: id)
            return (try askForFiles(exchange), true)
        }
        guard next == asked.until else { return ([], false) }
        exchange.asked?.until = min(next + Self.window, asked.attachment.pieces)
        return ([.blobWant(id, from: UInt32(next))], true)
    }

    /// Lets go of the files of others that were not opened for the longest time. They can be had again as long
    /// as the sender shares them, once somebody asks.
    private func trimFiles(keeping new: Data) throws {
        var held = try db.int("SELECT SUM(MIN(bytes, have * \(YapMeshBlob.pieceBytes))) FROM attachments WHERE mine = 0 AND have > 0")
        for (id, bytes) in try db.all(
            "SELECT message, MIN(bytes, have * \(YapMeshBlob.pieceBytes)) FROM attachments WHERE mine = 0 AND have > 0 ORDER BY opened, message", [],
            { ($0.blob(0), $0.int(1)) }) where id != new {
            guard held > Int64(limits.cache) else { break }
            try db.run("UPDATE attachments SET have = 0, wanted = \(Wanted.no.rawValue) WHERE message = ?1", [.blob(id)])
            doomed.insert(id)
            held -= bytes
        }
    }

    // MARK: Opening one

    /// What is in the file, in memory and nowhere else.
    func file(of id: Data) throws -> Data {
        try expire()
        guard let attachment = try attachment(id), let have = try have(id) else { throw YapMesh.Failure.gone }
        guard have >= attachment.pieces else { throw YapMesh.Failure.notHere }
        var file = Data(capacity: attachment.bytes)
        for index in 0..<attachment.pieces {
            guard let sealed = try store.blobs.read(index, YapMeshBlobs.length(index, attachment), id),
                  let piece = try? YapMeshBlob.open(sealed, index, of: attachment) else {
                // Cut short or changed on the disk: it is of no use, and is fetched whole once more.
                try change {
                    try db.run("UPDATE attachments SET have = 0 WHERE message = ?1", [.blob(id)])
                    doomed.insert(id)
                }
                throw YapMesh.Failure.notHere
            }
            file += piece
        }
        try db.run("UPDATE attachments SET opened = ?2 WHERE message = ?1", [.blob(id), .date(now())])
        return file
    }

    func markPlayed(_ id: Data) throws { try db.run("UPDATE attachments SET played = 1 WHERE message = ?1", [.blob(id)]) }

    /// Somebody wants to see it, however large it is.
    func want(_ id: Data) throws {
        try db.run("UPDATE attachments SET wanted = \(Wanted.yes.rawValue) WHERE message = ?1", [.blob(id)])
    }
}

/// A link that was asked for a file. Gone with the link, and then somebody else is asked.
struct YapMeshAsking {
    weak var exchange: YapMeshExchange?
    init(_ exchange: YapMeshExchange) { self.exchange = exchange }
}
