import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// What an op is. A kind that this Yap does not know keeps its place in the chat and is not shown.
struct YapMeshOpKind: RawRepresentable, Equatable, Hashable, Sendable {
    let rawValue: UInt8
    init(rawValue: UInt8) { self.rawValue = rawValue }

    static let text = YapMeshOpKind(rawValue: 1)
    static let media = YapMeshOpKind(rawValue: 2)
    static let edit = YapMeshOpKind(rawValue: 3)
    static let transcript = YapMeshOpKind(rawValue: 4)
    static let delete = YapMeshOpKind(rawValue: 5)
    static let revoke = YapMeshOpKind(rawValue: 6)
    static let reaction = YapMeshOpKind(rawValue: 7)
    static let read = YapMeshOpKind(rawValue: 8)
    static let privateState = YapMeshOpKind(rawValue: 9)
    /// Something that happened in the chat and is told in a line of it: see `YapMeshEvent`.
    static let event = YapMeshOpKind(rawValue: 10)
    /// The first of a log of a group: who is in it from here on.
    static let manifest = YapMeshOpKind(rawValue: 11)

    /// What a message says in a group as well as between two.
    var isOfAGroup: Bool { self != .privateState }

    /// Does something to the chat and is not a message in it.
    var isQuiet: Bool { [.edit, .transcript, .delete, .revoke, .reaction, .read, .privateState].contains(self) }
}

/// One thing that was said or done in a chat. Signed by the device it was written on, and never changed.
///
///   version 2 ‖ kind (1) ‖ conversation (16) ‖ author device (16) ‖ seq (8) ‖ hlc (8) ‖ depth (8)
///   ‖ how many (1) ‖ the ids of what it was written after (16 each) ‖ the mark of the body (32)
///   ‖ signature (64) ‖ what became of the body (1) ‖ salt (16) ‖ the body with its length (4)
///
/// `seq` is two numbers of 32 bits: when the chats on this device began, and 1, 2, 3… from there.
///
/// What is signed holds the mark of the body and not the body. So the body can be taken out for good, by
/// Delete, Take Back or because its time is over, and the op keeps its id, its place and its signature. The
/// salt goes with the body: without it nobody can try out what a short one may have said.
struct YapMeshOp: Equatable, Sendable, YapperSecret {
    enum Content: UInt8, Sendable {
        case gone = 0
        case here = 1
        /// Gone because its time was over. Only a hint for the words that are shown in its place.
        case expired = 2
        /// Only this device, or the one it came from, does not have it: its person deleted the message for
        /// themselves. Somebody else may have it.
        case withheld = 3
    }

    static let version: UInt8 = 2
    static let maxPrev = 8
    static let idBytes = 16
    static let saltBytes = 16
    static let maxBody = 60_000
    private static let purpose = "mesh-op"

    let kind: YapMeshOpKind
    let conversation: Data
    let author: Data
    let seq: UInt64
    let hlc: UInt64
    let depth: UInt64
    let prev: [Data]
    let content: Content
    /// Empty when it is gone.
    let body: Data
    /// All of it, as it is kept and sent.
    let data: Data
    let signed: Data

    /// Which beginning of its device's numbers this is from, and which one it is of those.
    var stream: YapMeshKnown.Stream { YapMeshKnown.Stream(device: author, epoch: UInt32(seq >> 32)) }
    var number: UInt32 { UInt32(truncatingIfNeeded: seq) }
    var isStripped: Bool { content != .here }
    var id: Data { Self.id(of: signed) }

    static func id(of signed: Data) -> Data { YapMesh.hash("op", signed).prefix(idBytes).bytes }
    static func mark(_ salt: Data, _ body: Data) -> Data { YapMesh.hash("body", salt, body) }

    static func unsigned(
        kind: YapMeshOpKind, conversation: Data, author: Data, seq: UInt64, hlc: UInt64, depth: UInt64, prev: [Data], mark: Data
    ) -> Data {
        var writer = YapMeshWriter()
        writer.byte(version)
        writer.byte(kind.rawValue)
        writer.raw(conversation)
        writer.raw(author)
        writer.number(seq)
        writer.number(hlc)
        writer.number(depth)
        writer.byte(UInt8(prev.count))
        prev.forEach { writer.raw($0) }
        writer.raw(mark)
        return writer.data
    }

    /// Makes one, signed by this device.
    init(
        kind: YapMeshOpKind, conversation: Data, seq: UInt64, hlc: UInt64, depth: UInt64, prev: [Data], body: Data,
        keys: YapperMeshKeys, salt: Data = YapMesh.randomBytes(saltBytes)
    ) throws {
        guard prev.count <= Self.maxPrev, body.count <= Self.maxBody else { throw YapMesh.Failure.tooLarge }
        let signed = Self.unsigned(
            kind: kind, conversation: conversation, author: keys.deviceID, seq: seq, hlc: hlc, depth: depth,
            prev: prev.sorted { $0.lexicographicallyPrecedes($1) }, mark: Self.mark(salt, body))
        var writer = YapMeshWriter()
        writer.raw(signed)
        writer.raw(try keys.sign(signed, for: Self.purpose))
        writer.byte(Content.here.rawValue)
        writer.raw(salt)
        writer.long(body)
        try self.init(data: writer.data)
    }

    /// Reads one without believing it: see `isSigned`. That the body is the one with the mark is looked at here.
    init(data raw: Data) throws {
        let data = raw.bytes
        guard let version = data.first else { throw YapMesh.Failure.malformed }
        guard version == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        var reader = YapMeshReader(data.dropFirst())
        kind = YapMeshOpKind(rawValue: try reader.byte())
        conversation = try reader.take(16)
        author = try reader.take(YapMesh.deviceBytes)
        seq = try reader.bounded()
        hlc = try reader.bounded()
        depth = try reader.bounded()
        let count = Int(try reader.byte())
        guard count <= Self.maxPrev, seq & 0xFFFF_FFFF != 0, depth > 0 else { throw YapMesh.Failure.malformed }
        prev = try (0..<count).map { _ in try reader.take(Self.idBytes) }
        let mark = try reader.take(32)
        signed = data.prefix(data.count - reader.left).bytes
        _ = try reader.take(YapMesh.signatureBytes)
        guard let content = Content(rawValue: try reader.byte()) else { throw YapMesh.Failure.malformed }
        self.content = content
        if content == .here {
            let salt = try reader.take(Self.saltBytes)
            body = try reader.long(limit: Self.maxBody)
            guard Self.mark(salt, body) == mark else { throw YapMesh.Failure.notAuthentic }
        } else { body = Data() }
        try reader.end()
        // One way to write it, and nothing twice.
        guard zip(prev, prev.dropFirst()).allSatisfy({ $0.lexicographicallyPrecedes($1) }) else { throw YapMesh.Failure.malformed }
        self.data = data
    }

    /// The same one without its body, which nothing that is left tells anything of.
    func stripped(_ content: Content = .gone) throws -> YapMeshOp {
        guard content != .here else { throw YapMesh.Failure.malformed }
        return try YapMeshOp(data: data.prefix(signed.count + YapMesh.signatureBytes) + [content.rawValue])
    }

    func isSigned(by certificate: YapperDeviceCert) -> Bool {
        certificate.deviceID == author
            && YapperMeshKeys.isSigned(
                signed, data.dropFirst(signed.count).prefix(YapMesh.signatureBytes).bytes, by: certificate.signPublicKey, for: Self.purpose)
    }
}

/// The body of a text: what it answers, or sixteen zeros, and the words.
struct YapMeshText: Equatable, Sendable, YapperSecret {
    static let limit = 16_000
    let text: String
    let replyTo: Data?

    init(_ text: String, replyTo: Data? = nil) {
        self.text = text
        self.replyTo = replyTo
    }

    init(body: Data) throws {
        var reader = YapMeshReader(body)
        let reply = try reader.take(YapMeshOp.idBytes)
        guard let text = String(data: reader.remaining(), encoding: .utf8), !text.isEmpty else { throw YapMesh.Failure.malformed }
        self.text = text
        replyTo = reply.contains { $0 != 0 } ? reply : nil
    }

    var body: Data { (replyTo ?? Data(count: YapMeshOp.idBytes)) + Data(text.utf8) }
}
