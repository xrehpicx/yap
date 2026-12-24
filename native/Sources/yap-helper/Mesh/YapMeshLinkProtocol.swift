import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

// What two devices say to each other once they are in reach.
//
//   dialler    hint (4) ‖ Noise 1      the token the other one shows now
//   listener   Noise 2                 who it is
//   dialler    Noise 3                 who it is
//
// The hint is made with a secret that only the two have. When it fits nobody the listener closes the
// connection and has not sent a single byte. The token is in the first message so that one that was
// recorded is of no use once the listener shows another.

/// Why there is no link.
public enum YapMeshLinkProblem: Error, Equatable, Sendable {
    /// Nobody this device knows, or something that is not Yap. Nothing was sent.
    case stranger
    /// A device that knows the secret of the two and is not signed by the contact's key.
    case wrongIdentity
    case expired
    case removed
    /// The two have no version in common.
    case versions
    case timedOut
    case locked
}

// MARK: - Saying who one is

struct YapMeshHello: Equatable, Sendable {
    static let tokenBytes = 8
    var versions: ClosedRange<UInt8>
    var certificate: YapperDeviceCert
    var roster: YapMeshRoster
    var cardRevision: UInt32
    /// What this device shows nearby now: it is not dialled again when that is seen.
    var token: Data
    var app: String

    /// The versions come first and stay there, so that a Yap that knows no more than this can tell.
    var data: Data {
        var writer = YapMeshWriter()
        writer.byte(versions.lowerBound)
        writer.byte(versions.upperBound)
        writer.raw(certificate.data)
        writer.long(roster.data)
        writer.number(cardRevision)
        writer.raw(token)
        writer.long(Data(app.utf8.prefix(32)))
        return writer.data
    }

    static func versions(in data: Data) throws -> ClosedRange<UInt8> {
        var reader = YapMeshReader(data)
        let low = try reader.byte(), high = try reader.byte()
        guard low <= high else { throw YapMesh.Failure.malformed }
        return low...high
    }

    init(
        versions: ClosedRange<UInt8> = YapMesh.versions, certificate: YapperDeviceCert, roster: YapMeshRoster,
        cardRevision: UInt32, token: Data, app: String
    ) {
        self.versions = versions
        self.certificate = certificate
        self.roster = roster
        self.cardRevision = cardRevision
        self.token = token
        self.app = app
    }

    init(data: Data) throws {
        versions = try Self.versions(in: data)
        var reader = YapMeshReader(data.dropFirst(2))
        certificate = try YapperDeviceCert(data: reader.take(YapMeshRoster.certificateBytes))
        roster = try YapMeshRoster(data: reader.long(limit: YapMeshRoster.maxBytes))
        cardRevision = try reader.number()
        token = try reader.take(Self.tokenBytes)
        app = String(decoding: try reader.long(limit: 32), as: UTF8.self)
        // What a later Yap puts after this is left alone.
    }
}

/// Somebody a link may be made with.
struct YapMeshCandidate: Sendable, YapperSecret {
    let identityKey: Data
    let secret: Data

    init(identityKey: Data, shared: SymmetricKey) {
        self.identityKey = identityKey
        secret = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: shared, salt: Data(YapMesh.domain.utf8), info: YapMesh.label("link-psk"), outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }

    func hint(_ ephemeral: Data) -> Data {
        YapMesh.mac(SymmetricKey(data: secret), YapMesh.label("link-hint") + ephemeral).prefix(YapMeshHandshake.hintBytes).bytes
    }
}

/// The other end of a link, once it has shown who it is.
struct YapMeshPeer: Equatable, Sendable {
    let identityKey: Data
    var hello: YapMeshHello
    var device: Data { hello.certificate.deviceID }
}

/// One handshake, from either side. Holds no channel: it takes and gives messages.
final class YapMeshHandshake {
    static let hintBytes = 4
    /// The hint, a key, and a token with its seal.
    static let firstBytes = hintBytes + 32 + YapMeshHello.tokenBytes + 16

    private let keys: YapperMeshKeys
    private let hello: YapMeshHello
    private let isRemoved: (Data) -> Bool
    private let now: Date
    private var noise: YapMeshNoise?
    private var candidate: YapMeshCandidate?

    /// Whose secret fitted.
    var identity: Data? { candidate?.identityKey }

    /// - Parameter isRemoved: whether this device was taken off its owner's list.
    init(keys: YapperMeshKeys, hello: YapMeshHello, now: Date, isRemoved: @escaping (Data) -> Bool) {
        self.keys = keys
        self.hello = hello
        self.now = now
        self.isRemoved = isRemoved
    }

    private func makeNoise(_ role: YapMeshNoise.Role, _ candidate: YapMeshCandidate) -> YapMeshNoise {
        YapMeshNoise(
            role, secrets: [0: candidate.secret], prologue: YapMeshNoise.linkPrologue, staticPublic: keys.certificate.boxPublicKey,
            agree: { [keys] in try YapMesh.bytes(keys.agree(with: $0)) })
    }

    // MARK: The one that dials

    func dial(_ candidate: YapMeshCandidate, token: Data) throws -> Data {
        let noise = makeNoise(.initiator, candidate)
        self.noise = noise
        self.candidate = candidate
        return candidate.hint(noise.ephemeralPublic) + (try noise.write(token))
    }

    /// The last message, and who it was. With no version in common the message is sent all the same, or
    /// the other side would not know why.
    func finish(_ answer: Data) throws -> (message: Data, peer: Result<YapMeshPeer, YapMeshLinkProblem>) {
        guard let noise else { throw YapMeshLinkProblem.stranger }
        guard let payload = try? noise.read(answer) else { throw YapMeshLinkProblem.stranger }
        let peer = checked(payload)
        switch peer {
        case .success, .failure(.versions): return (try noise.write(hello.data), peer)
        case .failure(let problem): throw problem
        }
    }

    // MARK: The one that listens

    /// Throws `.stranger`, and then nothing at all is to be sent.
    ///
    /// - Parameters:
    ///   - tokens: what this device shows, and what it showed before that.
    ///   - isNew: whether this key has not opened a connection already.
    func answer(
        _ first: Data, among candidates: [YapMeshCandidate], tokens: [Data], isNew: (Data) -> Bool
    ) throws -> Data {
        guard first.count == Self.firstBytes else { throw YapMeshLinkProblem.stranger }
        let hint = first.prefix(Self.hintBytes).bytes, message = first.dropFirst(Self.hintBytes).bytes
        let ephemeral = message.prefix(32).bytes
        // Four bytes can fit somebody by chance. The first message only opens for the one it is from.
        for candidate in candidates where candidate.hint(ephemeral) == hint {
            let noise = makeNoise(.responder, candidate)
            guard let token = try? noise.read(message) else { continue }
            guard tokens.contains(token), isNew(ephemeral) else { throw YapMeshLinkProblem.stranger }
            self.noise = noise
            self.candidate = candidate
            return try noise.write(hello.data)
        }
        throw YapMeshLinkProblem.stranger
    }

    func accept(_ last: Data) throws -> YapMeshPeer {
        guard let noise, let payload = try? noise.read(last) else { throw YapMeshLinkProblem.stranger }
        return try checked(payload).get()
    }

    // MARK: Both

    private func checked(_ payload: Data) -> Result<YapMeshPeer, YapMeshLinkProblem> {
        guard let candidate, let noise, let versions = try? YapMeshHello.versions(in: payload) else { return .failure(.wrongIdentity) }
        guard versions.overlaps(hello.versions) else { return .failure(.versions) }
        // The certificate by itself first: a roster that is not theirs either says less.
        guard let certificate = try? YapperDeviceCert(data: payload.dropFirst(2).prefix(YapMeshRoster.certificateBytes)) else {
            return .failure(.wrongIdentity)
        }
        do { try certificate.verify(identityKey: candidate.identityKey, now: now) } catch YapperID.Failure.expired {
            return .failure(.expired)
        } catch { return .failure(.wrongIdentity) }
        guard let theirs = try? YapMeshHello(data: payload), theirs.roster.identityKey == candidate.identityKey,
              noise.remoteStatic == certificate.boxPublicKey, certificate.deviceID != keys.deviceID
        else { return .failure(.wrongIdentity) }
        guard theirs.roster.entry(certificate.deviceID)?.state == .inUse, !isRemoved(certificate.deviceID) else {
            return .failure(.removed)
        }
        return .success(YapMeshPeer(identityKey: candidate.identityKey, hello: theirs))
    }

    func cipher(now: Date) throws -> YapMeshLinkCipher {
        guard let noise else { throw YapMeshLinkProblem.stranger }
        return YapMeshLinkCipher(try noise.split(), now: now)
    }
}

// MARK: - After it

/// Seals what goes over a link. A frame that is longer than one Noise message goes in several.
struct YapMeshLinkCipher: YapperSecret {
    static let chunk = 60_000
    /// Room for the largest piece of a file.
    static let maxFrame = 1_024 * 1_024 + 1_024
    static let rekeyCount: UInt64 = 1 << 20
    static let rekeyInterval: TimeInterval = 900
    private static let more: UInt8 = 1
    /// After this one the sender goes on with another key.
    private static let rekeys: UInt8 = 2

    private var send: YapMeshNoiseCipher
    private var receive: YapMeshNoiseCipher
    private var rekeyedAt: Date
    private var countAtRekey: UInt64 = 0
    private var part = Data()

    init(_ ciphers: (send: YapMeshNoiseCipher, receive: YapMeshNoiseCipher), now: Date) {
        send = ciphers.send
        receive = ciphers.receive
        rekeyedAt = now
    }

    mutating func seal(_ frame: Data, now: Date) throws -> [Data] {
        guard frame.count <= Self.maxFrame else { throw YapMesh.Failure.tooLarge }
        var rest = frame, sealed: [Data] = []
        repeat {
            let piece = rest.prefix(Self.chunk).bytes
            rest = rest.dropFirst(piece.count).bytes
            let isDue = send.count - countAtRekey >= Self.rekeyCount - 1
                || abs(now.timeIntervalSince(rekeyedAt)) >= Self.rekeyInterval
            sealed.append(try send.seal(Data([(rest.isEmpty ? 0 : Self.more) | (isDue ? Self.rekeys : 0)]) + piece))
            if isDue {
                try send.rekey()
                rekeyedAt = now
                countAtRekey = send.count
            }
        } while !rest.isEmpty
        return sealed
    }

    /// Nil when there is more of the frame to come.
    mutating func open(_ message: Data) throws -> Data? {
        let plain = try receive.open(message)
        guard let flags = plain.first else { throw YapMesh.Failure.malformed }
        if flags & Self.rekeys != 0 { try receive.rekey() }
        guard part.count + plain.count - 1 <= Self.maxFrame else { throw YapMesh.Failure.tooLarge }
        part += plain.dropFirst()
        guard flags & Self.more == 0 else { return nil }
        defer { part = Data() }
        return part
    }
}

/// How far one device has everything of a chat: for each device that wrote in it, up to which number.
/// Numbers begin again when a device has lost its chats, so each beginning (`epoch`) counts by itself.
struct YapMeshKnown: Equatable, Sendable, YapperSecret {
    struct Stream: Hashable, Sendable {
        let device: Data
        let epoch: UInt32
    }

    static let maxStreams = 1_000
    var conversation: Data
    var streams: [Stream: UInt32]
}

/// A receipt or a reset on its way to whoever sealed the envelope.
struct YapMeshSlip: Equatable, Sendable {
    enum Kind: UInt8, Sendable {
        case receipt = 1
        case reset = 2
    }

    let kind: Kind
    /// The identity key of whoever it is for.
    let toward: Data
    let data: Data
    var id: Data { YapMesh.hash("slip", data).prefix(YapMeshEnvelope.idBytes).bytes }
}

enum YapMeshFrame: Equatable, Sendable {
    /// A signed list of devices: one's own, or to another device of one's own that of a contact.
    case roster(Data)
    /// The ids of what this side holds for the other, or for those it carries for.
    case offer([Data])
    case want([Data])
    /// `from`: whom it was taken from, only told to one's own devices. Thirty-two zeros otherwise.
    case envelope(from: Data, Data)
    case slip(YapMeshSlip)
    case bye
    /// All that was wanted has been sent.
    case done
    case known([YapMeshKnown])
    /// Ops of one's own that somebody has, for one's own devices.
    case delivered([Data])
    /// What this device shows nearby from now on.
    case token(Data)
    /// Pieces of the file of a message, from this one on.
    case blobWant(Data, from: UInt32)
    /// One piece, sealed as it lies on the disk. Empty when this side does not have it.
    case blob(Data, UInt32, Data)
    /// Files that were asked for in vain, and are here now.
    case blobHave([Data])
    /// Messages of which only the place is known here. Whoever has their words sends them once more.
    case lacking([Data])
    /// What somebody is doing in a chat now. Never kept and never carried.
    case live(YapMeshLive)
    /// One hash for every log of a group that the two share.
    case tips([YapMeshTip])
    /// How far this side has the logs whose hashes were not the same.
    case groupKnown([YapMeshKnown])
    /// A sender key, sealed for this one device.
    case groupKey(Data)
    /// An op of a group, sealed with a sender key.
    case post(Data)
    /// The key of a post is not here.
    case keyless(Data)
    /// The other person was taken out of a group.
    case parting(Data)
    /// These pieces of a large file, by their numbers.
    case pieceWant(Data, [UInt32])
    /// For something else than chats that goes over the same link (`YapMeshAside`): which one, and what it says.
    /// Never kept and never carried. A Yap from before there were any leaves it alone.
    case aside(UInt8, Data)
    /// From a later Yap, or for something that this one does not do yet. Left alone.
    case unknown(UInt8)

    static let maxIDs = 1_000
    static let maxPieces = 64
    /// In one frame. More than anybody has.
    static let maxKnownChats = 4_096
    static let nobody = Data(count: YapMesh.keyBytes)

    private var type: UInt8 {
        switch self {
        case .roster: return 1
        case .offer: return 2
        case .want: return 3
        case .envelope: return 4
        case .slip: return 5
        case .bye: return 9
        case .done: return 10
        case .known: return 11
        case .delivered: return 12
        case .token: return 13
        case .blobWant: return 6
        case .blob: return 7
        case .live: return 8
        case .blobHave: return 14
        case .lacking: return 15
        case .tips: return 16
        case .groupKnown: return 17
        case .groupKey: return 18
        case .post: return 19
        case .keyless: return 20
        case .parting: return 21
        case .pieceWant: return 22
        case .aside: return 32
        case .unknown(let type): return type
        }
    }

    var data: Data {
        var writer = YapMeshWriter()
        writer.byte(type)
        switch self {
        case .roster(let data), .token(let data), .groupKey(let data), .post(let data), .keyless(let data), .parting(let data): writer.raw(data)
        case .offer(let ids), .want(let ids), .delivered(let ids), .blobHave(let ids), .lacking(let ids):
            writer.number(UInt16(ids.count))
            ids.forEach { writer.raw($0) }
        case .envelope(let from, let data):
            writer.raw(from)
            writer.raw(data)
        case .slip(let slip):
            writer.byte(slip.kind.rawValue)
            writer.raw(slip.toward)
            writer.raw(slip.data)
        case .tips(let tips):
            for tip in tips {
                writer.raw(tip.log)
                writer.raw(tip.hash)
            }
        case .pieceWant(let id, let pieces):
            writer.raw(id)
            writer.number(UInt16(pieces.count))
            pieces.forEach { writer.number($0) }
        case .known(let chats), .groupKnown(let chats):
            for chat in chats {
                writer.raw(chat.conversation)
                writer.number(UInt16(chat.streams.count))
                for (stream, count) in chat.streams.sorted(by: { ($0.key.device.hex, $0.key.epoch) < ($1.key.device.hex, $1.key.epoch) }) {
                    writer.raw(stream.device)
                    writer.number(stream.epoch)
                    writer.number(count)
                }
            }
        case .blobWant(let id, let from):
            writer.raw(id)
            writer.number(from)
        case .blob(let id, let index, let piece):
            writer.raw(id)
            writer.number(index)
            writer.raw(piece)
        case .live(let live): writer.byte(live.rawValue)
        case .aside(let topic, let data):
            writer.byte(topic)
            writer.raw(data)
        case .bye, .done, .unknown: break
        }
        return writer.data
    }

    init(data: Data) throws {
        var reader = YapMeshReader(data)
        func ids(_ size: Int) throws -> [Data] {
            let count: UInt16 = try reader.number()
            guard count <= Self.maxIDs else { throw YapMesh.Failure.tooLarge }
            let ids = try (0..<count).map { _ in try reader.take(size) }
            try reader.end()
            return ids
        }
        let type = try reader.byte()
        switch type {
        case 1: self = .roster(reader.remaining())
        case 2: self = .offer(try ids(YapMeshEnvelope.idBytes))
        case 3: self = .want(try ids(YapMeshEnvelope.idBytes))
        case 4: self = .envelope(from: try reader.take(YapMesh.keyBytes), reader.remaining())
        case 5:
            let kind = YapMeshSlip.Kind(rawValue: try reader.byte()), toward = try reader.take(YapMesh.keyBytes)
            self = kind.map { .slip(YapMeshSlip(kind: $0, toward: toward, data: reader.remaining())) } ?? .unknown(5)
        case 9: self = .bye
        case 10: self = .done
        case 11, 17:
            var chats: [YapMeshKnown] = []
            while !reader.isAtEnd {
                guard chats.count < Self.maxKnownChats else { throw YapMesh.Failure.tooLarge }
                var chat = YapMeshKnown(conversation: try reader.take(16), streams: [:])
                let count: UInt16 = try reader.number()
                guard count <= YapMeshKnown.maxStreams else { throw YapMesh.Failure.tooLarge }
                for _ in 0..<count {
                    let stream = YapMeshKnown.Stream(device: try reader.take(YapMesh.deviceBytes), epoch: try reader.number())
                    chat.streams[stream] = try reader.number()
                }
                chats.append(chat)
            }
            self = type == 11 ? .known(chats) : .groupKnown(chats)
        case 12: self = .delivered(try ids(YapMeshOp.idBytes))
        case 13:
            self = .token(try reader.take(YapMeshHello.tokenBytes))
            try reader.end()
        case 6:
            self = .blobWant(try reader.take(YapMeshOp.idBytes), from: try reader.number())
            try reader.end()
        case 7:
            let id = try reader.take(YapMeshOp.idBytes), index: UInt32 = try reader.number()
            guard reader.left <= YapMeshBlob.maxPiece + 16 else { throw YapMesh.Failure.tooLarge }
            self = .blob(id, index, reader.remaining())
        case 8: self = YapMeshLive(rawValue: try reader.byte()).map { .live($0) } ?? .unknown(8)
        case 14: self = .blobHave(try ids(YapMeshOp.idBytes))
        case 15: self = .lacking(try ids(YapMeshOp.idBytes))
        case 16:
            var tips: [YapMeshTip] = []
            while !reader.isAtEnd {
                guard tips.count < Self.maxIDs else { throw YapMesh.Failure.tooLarge }
                tips.append(YapMeshTip(log: try reader.take(16), hash: try reader.take(16)))
            }
            self = .tips(tips)
        case 18: self = .groupKey(reader.remaining())
        case 19: self = .post(reader.remaining())
        case 20:
            self = .keyless(try reader.take(YapMeshSenderKey.idBytes))
            try reader.end()
        case 21: self = .parting(reader.remaining())
        case 22:
            let id = try reader.take(YapMeshOp.idBytes), count: UInt16 = try reader.number()
            guard count <= Self.maxPieces else { throw YapMesh.Failure.tooLarge }
            self = .pieceWant(id, try (0..<count).map { _ in try reader.number() })
            try reader.end()
        case 32: self = .aside(try reader.byte(), reader.remaining())
        default: self = .unknown(type)
        }
    }
}
