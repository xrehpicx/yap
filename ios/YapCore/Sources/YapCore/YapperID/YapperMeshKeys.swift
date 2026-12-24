import CryptoKit
import Foundation

// What Chats may do with the keys of a Yapper ID. The vault keeps them, and this is the narrow way
// in: it signs, agrees and derives, and never hands a private key out.

/// The keys of this device at work, for Chats. Held only while Privacy Lock is off, and let go of by
/// whoever holds it when the lock goes on.
public struct YapperMeshKeys: Sendable, YapperSecret {
    /// Everything Chats signs is for a purpose of its own: with this it cannot make a card, a device
    /// certificate or a move.
    private static let prefix = "mesh-"

    public let card: YapperCard
    public let certificate: YapperDeviceCert
    private let device: YapperDeviceKeys
    private let root: YapperRoot

    public var deviceID: Data { certificate.deviceID }

    /// Throws unless the certificate is that of these device keys, and the card that of this person.
    init(card: YapperCard, certificate: YapperDeviceCert, device: YapperDeviceKeys, root: YapperRoot) throws {
        guard card.isOf(root), certificate.deviceID == device.deviceID,
              certificate.signPublicKey == device.signKey.publicKey.rawRepresentation,
              certificate.boxPublicKey == device.boxKey.publicKey.rawRepresentation
        else { throw YapperID.Failure.notAuthentic }
        self.card = card
        self.certificate = certificate
        self.device = device
        self.root = root
    }

    // MARK: Signing

    private static func checked(_ purpose: String) throws -> String {
        guard purpose.hasPrefix(prefix) else { throw YapperID.Failure.malformed }
        return purpose
    }

    /// As this device.
    public func sign(_ message: Data, for purpose: String) throws -> Data {
        try YapperID.sign(message, with: device.signKey, for: Self.checked(purpose))
    }

    /// As this person, on whichever device. For the list of their devices, and nothing else.
    public func signAsIdentity(_ message: Data, for purpose: String) throws -> Data {
        try YapperID.sign(message, with: root.identityKey(), for: Self.checked(purpose))
    }

    public static func isSigned(_ message: Data, _ signature: Data, by key: Data, for purpose: String) -> Bool {
        purpose.hasPrefix(prefix) && YapperID.isSigned(message, signature, by: key, for: purpose)
    }

    // MARK: Agreeing

    /// X25519 between this device's box key and `publicKey`.
    public func agree(with publicKey: Data) throws -> SharedSecret {
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey),
              let secret = try? device.boxKey.sharedSecretFromKeyAgreement(with: theirs)
        else { throw YapperID.Failure.malformed }
        return secret
    }

    /// What only this person and the owner of `card` can work out.
    public func pairKey(with card: YapperCard) throws -> SymmetricKey { try YapperTag.pairKey(root, card.discoveryKey) }

    /// What only this person's own devices can work out.
    public func ownDevicesKey() -> SymmetricKey { root.ownDevicesKey() }

    // MARK: Being recognised

    public func tags(for contacts: [YapperCard], token: Data, now: Date) throws -> [Data] {
        try YapperTag.tags(root: root, contacts: contacts, token: token, now: now)
    }

    public func ownDeviceTag(token: Data, now: Date) -> Data { YapperTag.ownDeviceTag(root: root, token: token, now: now) }

    /// A hint and no more: only a handshake says who it is.
    public func matches(_ tags: [Data], among contacts: [YapperCard], token: Data, now: Date) -> [YapperCard] {
        YapperTag.matches(tags, root: root, contacts: contacts, token: token, now: now)
    }
}
