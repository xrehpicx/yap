import CryptoKit
import Foundation

// One Yapper ID on an iPhone and its paired Mac. `POST /v1/sync/yapper-id`, asked by the iPhone.
//
// The seed is total impersonation, so three things have to hold at once:
//
//   1  the route is sealed with the key of a pairing that is pinned to encryption (`.sealed`), never
//      offered and never in the clear
//   2  what is in it is sealed once more, HPKE in its authenticated mode, from the lasting key of one
//      device to that of the other, as pairing v2 proved them. The pairing's token does not open it
//   3  a person says yes on both devices, with the same four digits in front of them

public enum YapperHandoff {
    public static let path = "/v1/sync/yapper-id"
    /// A thousand contacts, twice written as base64.
    public static let maxBodyBytes = 2 * 1024 * 1024
    static let nonceBytes = 16
    /// How many photos are asked for at once. Each is 44 letters here.
    static let maxWants = 64
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly

    public typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey

    enum Direction: UInt8, Sendable {
        case toMac = 1
        case toPhone = 2
    }

    public enum Operation: String, Codable, Sendable {
        /// Who the Mac is, if anybody.
        case status
        /// Here is who I am.
        case send
        /// Who are you?
        case fetch
        /// We are the same person already: here are my contacts and photos, give me yours. The one thing that
        /// nobody is asked about, since it takes the seed that somebody has said yes to.
        case merge
    }

    struct Envelope: Codable, Equatable, Sendable {
        var encapsulatedKey: Data
        var ciphertext: Data
    }

    struct Request: Codable, Equatable, Sendable {
        var operation: Operation
        /// New for every request. The four digits come from it.
        var nonce: Data
        var envelope: Envelope?
    }

    struct Answer: Codable, Equatable, Sendable {
        /// The Mac's own card, so that the iPhone can say whose ID it is.
        var card: YapperCard?
        var envelope: Envelope?
        /// `YapperVault.stamp()`, and that whoever says so has the seed. An older Yap has neither.
        var stamp: Data?
        var proof: Data?
    }

    /// What a proof is about: this request, between these two devices.
    static func question(nonce: Data, phone: Data, mac: Data) -> Data { YapperID.hash("handoff-question", phone, mac, nonce) }

    /// How many bytes of photos fit into one request next to `count` bytes of everything else. A photo is
    /// written as base64 in the bundle, and the sealed bundle once more, each with some slashes escaped.
    static func photoRoom(beside count: Int) -> Int {
        let growth = 4.0 / 3 * 1.03
        return max(0, Int((Double(maxBodyBytes) * 0.95 / growth - Double(count)) / growth))
    }

    /// Bound into the envelope: which way it goes, between which two devices, and for which request.
    private static func info(_ direction: Direction, phone: Data, mac: Data, nonce: Data) -> Data {
        YapperID.label("handoff") + Data([direction.rawValue]) + phone + mac + nonce
    }

    static func seal(
        _ bundle: YapperBundle, _ direction: Direction, from mine: PrivateKey, to theirs: Data, nonce: Data
    ) throws -> Envelope {
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs)
        let own = mine.publicKey.rawRepresentation
        let isToMac = direction == .toMac
        var sender = try HPKE.Sender(
            recipientKey: recipient, ciphersuite: suite,
            info: info(direction, phone: isToMac ? own : theirs, mac: isToMac ? theirs : own, nonce: nonce),
            authenticatedBy: mine)
        return Envelope(encapsulatedKey: sender.encapsulatedKey, ciphertext: try sender.seal(JSONEncoder().encode(bundle)))
    }

    /// Throws unless the other device sealed it for this one, this way and for this request, and the
    /// seed in it is that of the card in it.
    static func open(
        _ envelope: Envelope, _ direction: Direction, with mine: PrivateKey, from theirs: Data, nonce: Data
    ) throws -> YapperBundle {
        let own = mine.publicKey.rawRepresentation
        let isToMac = direction == .toMac
        guard nonce.count == nonceBytes,
              let sender = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs),
              var recipient = try? HPKE.Recipient(
                privateKey: mine, ciphersuite: suite,
                info: info(direction, phone: isToMac ? theirs : own, mac: isToMac ? own : theirs, nonce: nonce),
                encapsulatedKey: envelope.encapsulatedKey, authenticatedBy: sender),
              let plain = try? recipient.open(envelope.ciphertext)
        else { throw YapperID.Failure.notAuthentic }
        let bundle = try JSONDecoder().decode(YapperBundle.self, from: plain)
        _ = try bundle.root()
        return bundle
    }

    /// The four digits both devices show, so that a yes is about this request and no other.
    static func matchCode(nonce: Data, phone: Data, mac: Data) -> String {
        let bytes = YapperID.hash("handoff-code", phone, mac, nonce).prefix(8)
        return String(format: "%04d", Int(bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 10_000))
    }
}
