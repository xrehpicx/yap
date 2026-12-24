import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

// Groups, without a server.
//
//   group      made by one person, who is its admin for good: the id is worked out from their key, so nobody
//              else can say who is in it
//   epoch      1, 2, 3… Another one with every change of who is in it. Each has a log of its own, a signed
//              graph of ops like that of a chat of two, and the first op of it is the manifest: who is in it
//   sender key a chain of keys that a device seals with for one log. It is told to the devices of members one
//              by one, each in its own sealed session, and to nobody else. Whoever comes later has no key of
//              what was before, and whoever is gone gets none of what comes after
//
// Two members who meet compare one hash for each log. Where it differs they say how far each has it, and whoever
// has more hands it over, whoever wrote it. What an op says, and by whom, is in its signature.

/// Somebody in a group.
public struct YapMeshMember: Identifiable, Equatable, Sendable, YapperSecret {
    public let card: YapperCard
    /// The first epoch they may read. One, when the admin chose to share what was before.
    public let since: UInt32
    public var id: String { card.yapperID }
    public var name: String { card.name }

    public init(card: YapperCard, since: UInt32) {
        self.card = card
        self.since = since
    }
}

/// Who is in a group, from one epoch on. The body of the first op of its log.
///
///   version 1 ‖ admin (32) ‖ salt (16) ‖ epoch (4) ‖ the log before (16) ‖ name ‖ whether screenshots are allowed (1) ‖ how many (1)
///   ‖ each: card with its length (4) ‖ since (4) ‖ how many are cut (2) ‖ each: device (16) ‖ epoch (4) ‖ number (4)
///   ‖ nonce (16)
struct YapMeshManifest: Equatable, Sendable, YapperSecret {
    static let version: UInt8 = 1
    static let maxMembers = 32
    static let saltBytes = 16

    let admin: Data
    let salt: Data
    let epoch: UInt32
    /// Sixteen zeros for the first.
    let before: Data
    let name: String
    /// Off, unless the admin said otherwise.
    let allowsScreenshots: Bool
    let members: [YapMeshMember]
    /// How far those who are gone wrote in the log before. What they put into it later counts for nothing.
    let cut: YapMeshReach
    let nonce: Data

    var group: Data { Self.group(admin, salt) }
    /// Two manifests of one epoch, from two devices of the admin, have two logs.
    var log: Data { YapMesh.hash("group-log", data).prefix(16).bytes }

    static func group(_ admin: Data, _ salt: Data) -> Data { YapMesh.hash("group", admin, salt).prefix(16).bytes }

    func member(_ identity: Data) -> YapMeshMember? { members.first { $0.card.identityKey == identity } }

    init(
        admin: Data, salt: Data, epoch: UInt32, before: Data, name: String, allowsScreenshots: Bool = false, members: [YapMeshMember],
        cut: YapMeshReach = YapMeshReach([:]), nonce: Data = YapMesh.randomBytes(16)
    ) throws {
        self.admin = admin
        self.salt = salt
        self.epoch = epoch
        self.before = before
        self.name = YapperName.name(name)
        self.allowsScreenshots = allowsScreenshots
        self.members = members.sorted { $0.card.identityKey.lexicographicallyPrecedes($1.card.identityKey) }
        self.cut = cut
        self.nonce = nonce
        try check()
    }

    private func check() throws {
        guard !name.isEmpty, epoch > 0, epoch < 1 << 24, (1...Self.maxMembers).contains(members.count), cut.streams.count <= 1_000,
              Set(members.map(\.card.identityKey)).count == members.count, let admin = member(admin), admin.since == 1,
              members.allSatisfy({ (1...epoch).contains($0.since) }), (epoch == 1) == (before == Data(count: 16))
        else { throw YapMesh.Failure.malformed }
    }

    var data: Data {
        var writer = YapMeshWriter()
        writer.byte(Self.version)
        writer.raw(admin)
        writer.raw(salt)
        writer.number(epoch)
        writer.raw(before)
        writer.short(name)
        writer.byte(allowsScreenshots ? 1 : 0)
        writer.byte(UInt8(members.count))
        for member in members {
            writer.long(member.card.data)
            writer.number(member.since)
        }
        writer.long(cut.data)
        writer.raw(nonce)
        return writer.data
    }

    init(data: Data) throws {
        var reader = YapMeshReader(data)
        guard try reader.byte() == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        admin = try reader.take(YapMesh.keyBytes)
        salt = try reader.take(Self.saltBytes)
        epoch = try reader.number()
        before = try reader.take(16)
        name = try reader.short()
        allowsScreenshots = try reader.byte() == 1
        let count = try reader.byte()
        members = try (0..<count).map { _ in YapMeshMember(card: try YapperCard(data: reader.long(limit: 400)), since: try reader.number()) }
        cut = try YapMeshReach(data: reader.long(limit: 24_000))
        nonce = try reader.take(16)
        try reader.end()
        try check()
        // One way to write it: the log is called by its hash.
        guard self.data == data, name == YapperName.name(name) else { throw YapMesh.Failure.malformed }
    }
}

/// A group as the screen has it.
public struct YapMeshGroup: Identifiable, Equatable, Sendable, YapperSecret {
    public let id: Data
    public let name: String
    public let epoch: Int
    /// A Yapper ID.
    public let admin: String
    public let isAdmin: Bool
    public let members: [YapMeshMember]
    /// This person said yes to it, or wrote in it. Before that nobody in it who is no contact can tell that they are near.
    public let hasJoined: Bool
    /// Taken out of it, or left: what was said is still here, and nothing more is.
    public let isOver: Bool

    public var key: String { Self.key(id) }
    /// In the place of a Yapper ID.
    public static func key(_ id: Data) -> String { "group-\(id.hex)" }
    public static func isKey(_ text: String) -> Bool { text.hasPrefix("group-") }
    public func member(_ id: String) -> YapMeshMember? { members.first { $0.id == id } }
}

/// Where something goes: to one person, or to a group.
public enum YapMeshAddress: Equatable, Sendable, YapperSecret {
    case person(YapperCard)
    /// By its id.
    case group(Data)

    public var key: String {
        switch self {
        case .person(let card): return card.yapperID
        case .group(let id): return YapMeshGroup.key(id)
        }
    }

    /// What the mailroom calls it by: an identity key, or the id of a group.
    var identity: Data {
        switch self {
        case .person(let card): return card.identityKey
        case .group(let id): return id
        }
    }

    public var card: YapperCard? { if case .person(let card) = self { return card } else { return nil } }
}

/// "You are not in this group any more", signed by a device of its admin. It says nothing of who still is.
///
///   version 1 ‖ admin (32) ‖ salt (16) ‖ epoch (4) ‖ whom it is for (32) ‖ device (16) ‖ signature (64)
struct YapMeshParting: Equatable, Sendable {
    static let version: UInt8 = 1
    private static let purpose = "mesh-parting"

    let admin: Data
    let salt: Data
    /// The first one without them.
    let epoch: UInt32
    let identity: Data
    let device: Data
    let data: Data

    var group: Data { YapMeshManifest.group(admin, salt) }

    init(_ manifest: YapMeshManifest, for identity: Data, keys: YapperMeshKeys) throws {
        var writer = YapMeshWriter()
        writer.byte(Self.version)
        writer.raw(manifest.admin)
        writer.raw(manifest.salt)
        writer.number(manifest.epoch)
        writer.raw(identity)
        writer.raw(keys.deviceID)
        try self.init(data: writer.data + keys.sign(writer.data, for: Self.purpose))
    }

    init(data raw: Data) throws {
        let data = raw.bytes
        var reader = YapMeshReader(data)
        guard try reader.byte() == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        admin = try reader.take(YapMesh.keyBytes)
        salt = try reader.take(YapMeshManifest.saltBytes)
        epoch = try reader.number()
        identity = try reader.take(YapMesh.keyBytes)
        device = try reader.take(YapMesh.deviceBytes)
        _ = try reader.take(YapMesh.signatureBytes)
        try reader.end()
        self.data = data
    }

    func isSigned(by certificate: YapperDeviceCert) -> Bool {
        certificate.deviceID == device
            && YapperMeshKeys.isSigned(
                data.dropLast(YapMesh.signatureBytes).bytes, data.suffix(YapMesh.signatureBytes).bytes, by: certificate.signPublicKey,
                for: Self.purpose)
    }
}

// MARK: - Sender keys

/// A chain of keys for one log. Whoever seals with it moves on with every message, and so does whoever opens:
/// what was used cannot be worked out from what is kept.
struct YapMeshSenderKey: Equatable, Sendable, YapperSecret {
    static let idBytes = 8
    /// How many may be passed over at once, and how often one is used before there is another.
    static let maxAhead: UInt32 = 20_000
    static let maxUses: UInt32 = 10_000

    let id: Data
    let log: Data
    /// Whose it is.
    let device: Data
    private(set) var number: UInt32
    private(set) var chain: Data

    init(log: Data, device: Data, id: Data = YapMesh.randomBytes(idBytes), chain: Data = YapMesh.randomBytes(32), number: UInt32 = 0) {
        self.id = id
        self.log = log
        self.device = device
        self.chain = chain
        self.number = number
    }

    private static let nonce = try! ChaChaPoly.Nonce(data: Data(count: 12))

    private mutating func next() -> SymmetricKey {
        let key = SymmetricKey(data: chain)
        chain = YapMesh.mac(key, Data([2]))
        number += 1
        return SymmetricKey(data: YapMesh.mac(key, Data([1])))
    }

    var isWornOut: Bool { number >= Self.maxUses }

    /// An op as it goes to everybody who has this key.
    mutating func seal(_ content: Data) throws -> YapMeshPost {
        guard number < Self.maxUses else { throw YapMesh.Failure.closed }
        let front = YapMeshPost.front(log: log, key: id, number: number)
        let box = try ChaChaPoly.seal(YapMeshPadding.pad(content), using: next(), nonce: Self.nonce, authenticating: front + device)
        return try YapMeshPost(data: front + box.ciphertext + box.tag)
    }

    /// Moves on only when it could be opened. One that was used already does not open again.
    mutating func open(_ post: YapMeshPost) throws -> Data {
        guard post.key == id, post.log == log, post.number >= number, post.number - number <= Self.maxAhead else { throw YapMesh.Failure.notAuthentic }
        var ahead = self
        while ahead.number < post.number { _ = ahead.next() }
        let key = ahead.next()
        guard let box = try? ChaChaPoly.SealedBox(nonce: Self.nonce, ciphertext: post.body.dropLast(16), tag: post.body.suffix(16)),
              let plain = try? ChaChaPoly.open(
                  box, using: key, authenticating: YapMeshPost.front(log: log, key: id, number: post.number) + device)
        else { throw YapMesh.Failure.notAuthentic }
        self = ahead
        return try YapMeshPadding.unpad(plain)
    }

    /// Only ever sealed, on the disk and on its way.
    var data: Data {
        var writer = YapMeshWriter()
        writer.raw(id)
        writer.raw(log)
        writer.raw(device)
        writer.number(number)
        writer.raw(chain)
        return writer.data
    }

    init(data: Data) throws {
        var reader = YapMeshReader(data)
        id = try reader.take(Self.idBytes)
        log = try reader.take(16)
        device = try reader.take(YapMesh.deviceBytes)
        number = try reader.number()
        chain = try reader.take(32)
        try reader.end()
    }
}

/// An op of a group, sealed once for every member.
///
///   version 1 ‖ 2 ‖ log (16) ‖ sender key (8) ‖ number (4) ‖ ciphertext
struct YapMeshPost: Equatable, Sendable {
    let log: Data
    let key: Data
    let number: UInt32
    let body: Data
    let data: Data

    static func front(log: Data, key: Data, number: UInt32) -> Data {
        var writer = YapMeshWriter()
        writer.byte(YapMeshEnvelope.version)
        writer.byte(2)
        writer.raw(log)
        writer.raw(key)
        writer.number(number)
        return writer.data
    }

    init(data raw: Data) throws {
        let data = raw.bytes
        var reader = YapMeshReader(data)
        guard try reader.byte() == YapMeshEnvelope.version, try reader.byte() == 2 else { throw YapMesh.Failure.unsupportedVersion }
        log = try reader.take(16)
        key = try reader.take(YapMeshSenderKey.idBytes)
        number = try reader.number()
        body = reader.remaining()
        guard YapMeshPadding.sizes.contains(body.count - 16) else { throw YapMesh.Failure.malformed }
        self.data = data
    }
}

/// One log in a hash: the same when two devices have the same ops, whatever way they came.
struct YapMeshTip: Equatable, Sendable {
    let log: Data
    let hash: Data

    /// What nothing was written after yet is enough: everything else is before it.
    static func hash(_ heads: [Data]) -> Data {
        YapMesh.hash("tips", heads.sorted { $0.lexicographicallyPrecedes($1) }.reduce(Data(), +)).prefix(16).bytes
    }
}
