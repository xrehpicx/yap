import Foundation
#if canImport(YapCore)
import YapCore
#endif

/// What an op is. A kind that this Yap does not know keeps its place in the chat and is not shown.
struct YapMeshOpKind: RawRepresentable, Equatable, Hashable, Sendable {
    let rawValue: UInt8
    init(rawValue: UInt8) { self.rawValue = rawValue }

    static let text = YapMeshOpKind(rawValue: 1)
}

/// One thing that was said or done in a chat. Signed by the device it was written on, and never changed.
///
///   version 1 ‖ kind (1) ‖ conversation (16) ‖ author device (16) ‖ seq (8) ‖ hlc (8) ‖ depth (8)
///   ‖ how many (1) ‖ the ids of what it was written after (16 each) ‖ the body with its length (4)
///   ‖ signature (64)
///
/// `seq` is two numbers of 32 bits: when the chats on this device began, and 1, 2, 3… from there.
struct YapMeshOp: Equatable, Sendable, YapperSecret {
    static let version: UInt8 = 1
    static let maxPrev = 8
    static let idBytes = 16
    static let maxBody = 60_000
    private static let purpose = "mesh-op"

    let kind: YapMeshOpKind
    let conversation: Data
    let author: Data
    let seq: UInt64
    let hlc: UInt64
    let depth: UInt64
    let prev: [Data]
    let body: Data
    /// As it was signed.
    let data: Data

    /// Which beginning of its device's numbers this is from, and which one it is of those.
    var stream: YapMeshKnown.Stream { YapMeshKnown.Stream(device: author, epoch: UInt32(seq >> 32)) }
    var number: UInt32 { UInt32(truncatingIfNeeded: seq) }

    var signed: Data { data.dropLast(YapMesh.signatureBytes).bytes }
    var id: Data { Self.id(of: signed) }

    static func id(of signed: Data) -> Data { YapMesh.hash("op", signed).prefix(idBytes).bytes }

    static func unsigned(
        kind: YapMeshOpKind, conversation: Data, author: Data, seq: UInt64, hlc: UInt64, depth: UInt64, prev: [Data], body: Data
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
        writer.long(body)
        return writer.data
    }

    /// Makes one, signed by this device.
    init(
        kind: YapMeshOpKind, conversation: Data, seq: UInt64, hlc: UInt64, depth: UInt64, prev: [Data], body: Data,
        keys: YapperMeshKeys
    ) throws {
        guard prev.count <= Self.maxPrev, body.count <= Self.maxBody else { throw YapMesh.Failure.tooLarge }
        let signed = Self.unsigned(
            kind: kind, conversation: conversation, author: keys.deviceID, seq: seq, hlc: hlc, depth: depth,
            prev: prev.sorted { $0.lexicographicallyPrecedes($1) }, body: body)
        try self.init(data: signed + keys.sign(signed, for: Self.purpose))
    }

    /// Reads one without believing it: see `isSigned`.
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
        body = try reader.long(limit: Self.maxBody)
        _ = try reader.take(YapMesh.signatureBytes)
        try reader.end()
        // One way to write it, and nothing twice.
        guard zip(prev, prev.dropFirst()).allSatisfy({ $0.lexicographicallyPrecedes($1) }) else { throw YapMesh.Failure.malformed }
        self.data = data
    }

    func isSigned(by certificate: YapperDeviceCert) -> Bool {
        certificate.deviceID == author
            && YapperMeshKeys.isSigned(
                signed, data.suffix(YapMesh.signatureBytes).bytes, by: certificate.signPublicKey, for: Self.purpose)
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
