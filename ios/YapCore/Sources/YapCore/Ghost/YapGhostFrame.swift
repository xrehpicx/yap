import CryptoKit
import Foundation

// Ghost Mode, on the air: what a device that asks not to be recorded says to the ones around it.
//
// This file exists twice, in YapCore for the iPhone and in yap-helper for the Mac, as do the
// other files of the protocol in this folder. The two must stay the same but for the prefix of
// the types and `public`. A test on the Mac compares them, and both sides are held to the same
// golden vectors (`scripts/ghost-vectors.mjs`).
//
//   frame   ver(1) ‖ flags(1) ‖ nonce(16) ‖ 4 × tag(8), 50 bytes
//   nonce   random, and new for every frame that is served
//   K_i     HKDF-SHA256(root_i, salt "yap.ghost.v1", info "own-device")
//   tag_i   HMAC-SHA256(K_i, "yap.ghost.v1/own" ‖ nonce)[0..<8]
//   root_i  SHA-256(bearer token): what both ends of a pairing already have
//
// There are always four tags, and the ones there is no pairing for are random, so a frame does
// not say how many devices somebody has. Nothing in one says whose it is, and no two have
// anything in common.

/// One frame: Ghost Mode is on nearby, or is ending.
public struct YapGhostFrame: Equatable, Sendable {
    public static let version: UInt8 = 1
    public static let byteCount = 50
    public static let nonceBytes = 16
    public static let tagBytes = 8
    public static let slots = 4
    static let domain = "yap.ghost.v1"
    /// Bit 0 of the flags. Clear means that Ghost Mode is ending.
    private static let activeFlag: UInt8 = 1

    public let isActive: Bool
    public let nonce: Data
    /// Always `slots` of them.
    public let tags: [Data]

    /// A frame to be served once. `keys` beyond the fourth have no room in it.
    public init(isActive: Bool, keys: [SymmetricKey]) {
        self.init(isActive: isActive, keys: keys, nonce: Self.random(Self.nonceBytes), filler: { Self.random(Self.tagBytes) })
    }

    /// With the random parts given, for the golden vectors.
    init(isActive: Bool, keys: [SymmetricKey], nonce: Data, filler: () -> Data) {
        self.isActive = isActive
        self.nonce = nonce
        let own = keys.prefix(Self.slots).map { Self.tag(key: $0, nonce: nonce) }
        tags = own + (own.count..<Self.slots).map { _ in filler() }
    }

    /// Nil for anything that is not a frame of this version.
    public init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count == Self.byteCount, bytes[0] == Self.version else { return nil }
        isActive = bytes[1] & Self.activeFlag != 0
        nonce = Data(bytes[2..<(2 + Self.nonceBytes)])
        tags = (0..<Self.slots).map { slot in
            let start = 2 + Self.nonceBytes + slot * Self.tagBytes
            return Data(bytes[start..<(start + Self.tagBytes)])
        }
    }

    public var data: Data {
        var out = Data([Self.version, isActive ? Self.activeFlag : 0])
        out.append(nonce)
        for tag in tags { out.append(tag) }
        return out
    }

    static func tag(key: SymmetricKey, nonce: Data) -> Data {
        var code = HMAC<SHA256>(key: key)
        code.update(data: Data("\(domain)/own".utf8))
        code.update(data: nonce)
        return Data(code.finalize().prefix(tagBytes))
    }

    /// From the system's generator, which is a cryptographic one.
    private static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
