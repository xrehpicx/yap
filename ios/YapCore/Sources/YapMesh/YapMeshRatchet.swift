import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

// The Double Ratchet between two devices, as Signal published it, begun without a server: whoever writes
// first needs only the certificate of the other device.
//
//   E     a key pair made for this session
//   SK    HKDF(X25519(my box key, theirs) ‖ X25519(E, theirs), salt: domain,
//              info: domain/session ‖ IK_a ‖ IK_b ‖ device_a ‖ device_b ‖ E)
//
// The other device's first ratchet key is its box key. Until it has answered, whoever takes that key and
// has recorded the envelopes can open them: there is no server to hand out keys for one use.

/// The two ends of a session, the one that began it first.
struct YapMeshEnds: Equatable, Sendable {
    let identity: Data
    let device: Data
    let otherIdentity: Data
    let otherDevice: Data

    /// From whoever sends to whoever receives.
    var data: Data { identity + otherIdentity + device + otherDevice }
    var reversed: YapMeshEnds {
        YapMeshEnds(identity: otherIdentity, device: otherDevice, otherIdentity: identity, otherDevice: device)
    }
}

struct YapMeshRatchetHeader: Equatable, Sendable {
    static let bytes = 48
    let session: Data
    let key: Data
    /// How many there were in the chain before this one.
    let previous: UInt32
    let number: UInt32

    var data: Data {
        var writer = YapMeshWriter()
        writer.raw(session)
        writer.raw(key)
        writer.number(previous)
        writer.number(number)
        return writer.data
    }

    init(session: Data, key: Data, previous: UInt32, number: UInt32) {
        self.session = session
        self.key = key
        self.previous = previous
        self.number = number
    }

    init(_ reader: inout YapMeshReader) throws {
        session = try reader.take(YapMeshRatchet.idBytes)
        key = try reader.take(YapMesh.keyBytes)
        previous = try reader.number()
        number = try reader.number()
    }
}

/// The key of a message that has not come yet.
struct YapMeshSkippedKey: Equatable, Sendable, YapperSecret {
    let ratchet: Data
    let number: UInt32
    let key: Data
}

/// One session, as it is kept. A value: nothing of it changes when a message cannot be opened.
struct YapMeshRatchet: Equatable, Sendable, YapperSecret {
    static let idBytes = 8
    /// How many message keys one step may leave out, and how many are kept of a session.
    static let maxSkipped = 1_000
    static let skippedLifetime: TimeInterval = 30 * 86_400
    private static let version: UInt8 = 1

    let id: Data
    /// The public half of `E`, for as long as the other side has not answered. Nil on its side.
    private(set) var opening: Data?
    private var root: Data
    /// Nil is the box key of this device.
    private var mine: Data?
    private var minePublic: Data
    private var theirs: Data?
    private var sending: Data?
    private var receiving: Data?
    private var sent: UInt32 = 0
    private var received: UInt32 = 0
    private var previous: UInt32 = 0

    /// What one's own box key does, without being here.
    typealias Agree = (Data) throws -> Data

    // MARK: Beginning

    private static func secret(_ one: Data, _ two: Data, ends: YapMeshEnds, opening: Data) -> Data {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: one + two), salt: Data(YapMesh.domain.utf8),
            info: YapMesh.label("session") + ends.data + opening, outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }

    static func id(ends: YapMeshEnds, opening: Data) -> Data {
        YapMesh.hash("session-id", ends.data, opening).prefix(idBytes).bytes
    }

    /// Begins one with a device that has not been heard of. `ends` begins with this device.
    init(
        ends: YapMeshEnds, theirBox: Data, agree: Agree, opening key: Curve25519.KeyAgreement.PrivateKey = .init(),
        ratchet: Curve25519.KeyAgreement.PrivateKey = .init()
    ) throws {
        let opening = key.publicKey.rawRepresentation
        id = Self.id(ends: ends, opening: opening)
        self.opening = opening
        root = try Self.secret(agree(theirBox), YapMesh.agree(key, theirBox), ends: ends, opening: opening)
        minePublic = ratchet.publicKey.rawRepresentation
        mine = ratchet.rawRepresentation
        theirs = theirBox
        sending = step(try YapMesh.agree(ratchet, theirBox))
    }

    /// The other half of one that was begun by another device. `ends` begins with that one.
    init(answering ends: YapMeshEnds, opening: Data, theirBox: Data, myBox: Data, agree: Agree) throws {
        id = Self.id(ends: ends, opening: opening)
        root = try Self.secret(agree(theirBox), agree(opening), ends: ends, opening: opening)
        minePublic = myBox
    }

    // MARK: The chains

    private mutating func step(_ secret: Data) -> Data {
        let bytes = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret), salt: root, info: YapMesh.label("ratchet"), outputByteCount: 64
        ).withUnsafeBytes { Data($0) }
        root = bytes.prefix(32).bytes
        return bytes.suffix(32).bytes
    }

    private static func next(_ chain: inout Data) -> Data {
        let key = SymmetricKey(data: chain)
        chain = YapMesh.mac(key, Data([2]))
        return YapMesh.mac(key, Data([1]))
    }

    private static let nonce = try! ChaChaPoly.Nonce(data: Data(count: 12))

    // MARK: Sending

    var canSend: Bool { sending != nil }

    /// - Parameter associated: what goes in front of the header, and who it is from and for.
    mutating func seal(_ plain: Data, associated: (Data) -> Data) throws -> (header: YapMeshRatchetHeader, body: Data) {
        guard var chain = sending, sent < .max else { throw YapMesh.Failure.closed }
        let key = Self.next(&chain)
        let header = YapMeshRatchetHeader(session: id, key: minePublic, previous: previous, number: sent)
        // A key is used once, so there is nothing for a nonce to tell apart.
        let box = try ChaChaPoly.seal(plain, using: SymmetricKey(data: key), nonce: Self.nonce, authenticating: associated(header.data))
        sending = chain
        sent += 1
        return (header, box.ciphertext.bytes + box.tag)
    }

    // MARK: Receiving

    struct Opened {
        var plain: Data
        /// One of those that were kept has been used.
        var used: YapMeshSkippedKey?
        /// To be kept, for what has not come yet.
        var skipped: [YapMeshSkippedKey] = []
    }

    private static func open(_ body: Data, _ key: Data, _ associated: Data) throws -> Data {
        guard body.count >= 16,
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: body.dropLast(16), tag: body.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: associated)
        else { throw YapMesh.Failure.notAuthentic }
        return plain
    }

    /// Moves on only when it could be opened.
    mutating func open(
        _ header: YapMeshRatchetHeader, _ body: Data, associated: Data, agree: Agree,
        kept: (_ ratchet: Data, _ number: UInt32) throws -> Data?
    ) throws -> Opened {
        guard header.session == id else { throw YapMesh.Failure.malformed }
        if let key = try kept(header.key, header.number) {
            return Opened(
                plain: try Self.open(body, key, associated),
                used: YapMeshSkippedKey(ratchet: header.key, number: header.number, key: key))
        }
        var next = self, skipped: [YapMeshSkippedKey] = []
        if header.key != next.theirs || next.receiving == nil {
            try next.skip(to: header.previous, &skipped)
            try next.turn(header.key, agree)
        }
        try next.skip(to: header.number, &skipped)
        guard var chain = next.receiving, next.received == header.number else { throw YapMesh.Failure.notAuthentic }
        guard next.received < .max else { throw YapMesh.Failure.closed }
        let key = Self.next(&chain)
        let plain = try Self.open(body, key, associated)
        next.receiving = chain
        next.received += 1
        // They have the session, or they could not have answered in it.
        next.opening = nil
        self = next
        return Opened(plain: plain, skipped: skipped)
    }

    private mutating func skip(to number: UInt32, _ skipped: inout [YapMeshSkippedKey]) throws {
        guard var chain = receiving, let theirs, number > received else { return }
        guard Int(number - received) + skipped.count <= Self.maxSkipped else { throw YapMesh.Failure.tooLarge }
        while received < number {
            skipped.append(YapMeshSkippedKey(ratchet: theirs, number: received, key: Self.next(&chain)))
            received += 1
        }
        receiving = chain
    }

    /// The other side has made a new key: so does this one.
    private mutating func turn(_ key: Data, _ agree: Agree) throws {
        let shared: Data
        if let mine { shared = try YapMesh.agree(.init(rawRepresentation: mine), key) } else { shared = try agree(key) }
        theirs = key
        receiving = step(shared)
        received = 0
        previous = sent
        sent = 0
        let new = Curve25519.KeyAgreement.PrivateKey()
        mine = new.rawRepresentation
        minePublic = new.publicKey.rawRepresentation
        sending = step(try YapMesh.agree(new, key))
    }

    // MARK: Keeping it

    /// Only ever sealed.
    var data: Data {
        var writer = YapMeshWriter()
        writer.byte(Self.version)
        writer.raw(id)
        writer.raw(root)
        writer.raw(minePublic)
        for part in [opening, mine, theirs, sending, receiving] { writer.long(part ?? Data()) }
        for number in [sent, received, previous] { writer.number(number) }
        return writer.data
    }

    init(data: Data) throws {
        var reader = YapMeshReader(data)
        guard try reader.byte() == Self.version else { throw YapMesh.Failure.unsupportedVersion }
        id = try reader.take(Self.idBytes)
        root = try reader.take(32)
        minePublic = try reader.take(32)
        func part() throws -> Data? {
            let part = try reader.long(limit: 32)
            return part.isEmpty ? nil : part
        }
        opening = try part()
        mine = try part()
        theirs = try part()
        sending = try part()
        receiving = try part()
        sent = try reader.number()
        received = try reader.number()
        previous = try reader.number()
        try reader.end()
    }
}
