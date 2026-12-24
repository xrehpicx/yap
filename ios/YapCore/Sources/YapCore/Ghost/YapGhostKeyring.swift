import CryptoKit
import Foundation

/// The user's own devices, as Ghost Mode knows them: one key for each pairing this device is in.
/// A frame made with any of them is from a device of theirs, and stops nothing here.
///
/// Playing somebody's frame back gains nobody anything. It is taken for an own device by the
/// devices of the one it came from, and by nobody else, and all it does there is nothing.
public struct YapGhostKeyring: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let keys: [SymmetricKey]

    /// From what both ends of a pairing hold: the SHA-256 of its bearer token. Anything that is
    /// not 32 bytes long is left out, and so is a pairing given twice: it would have the same
    /// tag twice in one frame, which nobody else's has.
    public init(roots: [Data]) {
        var seen = Set<Data>()
        keys = roots.filter { $0.count == SHA256.byteCount && seen.insert($0).inserted }.map(Self.key)
    }

    /// From the bearer tokens themselves, as an iPhone holds them.
    public init(tokens: [String]) {
        self.init(roots: tokens.map { Data(SHA256.hash(data: Data($0.utf8))) })
    }

    /// From their SHA-256 in hex, as a Mac holds it.
    public init(tokenHashes: [String]) {
        self.init(roots: tokenHashes.compactMap(Self.bytes))
    }

    public var isEmpty: Bool { keys.isEmpty }

    /// A frame nobody has seen before. Made anew every time one is asked for.
    public func frame(isActive: Bool) -> YapGhostFrame {
        YapGhostFrame(isActive: isActive, keys: keys)
    }

    func frame(isActive: Bool, nonce: Data, filler: () -> Data) -> YapGhostFrame {
        YapGhostFrame(isActive: isActive, keys: keys, nonce: nonce, filler: filler)
    }

    /// Whether `frame` is from a device paired with this one.
    public func recognises(_ frame: YapGhostFrame) -> Bool {
        var isOwn = false
        for key in keys {
            let own = YapGhostFrame.tag(key: key, nonce: frame.nonce)
            for tag in frame.tags where Self.areEqual(own, tag) { isOwn = true }
        }
        return isOwn
    }

    private static func key(root: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: root), salt: Data(YapGhostFrame.domain.utf8),
            info: Data("own-device".utf8), outputByteCount: 32)
    }

    /// Takes as long wherever the two differ.
    private static func areEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func bytes(hex: String) -> Data? {
        let digits = Array(hex.utf8)
        guard digits.count == SHA256.byteCount * 2 else { return nil }
        func nibble(_ digit: UInt8) -> UInt8? {
            switch digit {
            case 48...57: return digit - 48
            case 65...70: return digit - 55
            case 97...102: return digit - 87
            default: return nil
            }
        }
        var out = Data()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = nibble(digits[index]), let low = nibble(digits[index + 1]) else { return nil }
            out.append(high << 4 | low)
        }
        return out
    }

    // Never the keys.
    public var description: String { "YapGhostKeyring(\(keys.count))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
