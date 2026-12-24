import CommonCrypto
import CryptoKit
import Foundation

// The recovery kit: the only way back when every device is gone. Nobody else can reset an identity,
// since there is nobody else.
//
//   version 1 ‖ iterations (4) ‖ salt (16) ‖ nonce (12) ‖ ChaCha20-Poly1305 (seed ‖ share) ‖ tag (16)
//
//   key  PBKDF2-SHA256(passphrase, salt, iterations), then HKDF for domain/recovery-kit
//   AAD  domain/recovery-kit ‖ everything before the nonce

public enum YapperRecovery {
    public enum Failure: Error, Equatable, Sendable {
        case weakPassphrase
        /// The passphrase is another one, or the kit is damaged: the two cannot be told apart.
        case wrongPassphrase
        case malformed
    }

    static let version: UInt8 = 1
    /// Slow on purpose, for whoever finds the paper and tries passphrases.
    static let iterations: UInt32 = 600_000
    /// A kit that asks for less is not one of Yap's, and one that asks for much more would hang.
    static let allowedIterations: ClosedRange<UInt32> = 100_000...5_000_000
    public static let minPassphraseLength = 12
    static let maxBytes = 1_200
    private static let prefix = "yap-recovery-1:"
    private static let headerBytes = 21

    /// The same for every keyboard it is typed on.
    static func normalized(_ passphrase: String) -> String {
        passphrase.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping
    }

    public static func isStrong(_ passphrase: String) -> Bool {
        let text = normalized(passphrase)
        return text.count >= minPassphraseLength && Set(text).count >= 6
    }

    /// "k7mf-2xqd-…": 100 bits, without letters that look like others.
    public static func suggestedPassphrase() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz023456789")
        let letters = YapperID.randomBytes(20).map { alphabet[Int($0) % alphabet.count] }
        return stride(from: 0, to: 20, by: 4).map { String(letters[$0..<$0 + 4]) }.joined(separator: "-")
    }

    private static func key(_ passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        let password = Array(normalized(passphrase).utf8)
        var key = [UInt8](repeating: 0, count: YapperID.keyBytes)
        defer { for index in key.indices { key[index] = 0 } }
        let status = salt.withUnsafeBytes { salt in
            password.withUnsafeBytes { password in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), password.bindMemory(to: CChar.self).baseAddress, password.count,
                    salt.bindMemory(to: UInt8.self).baseAddress, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations, &key, key.count)
            }
        }
        guard status == kCCSuccess else { throw Failure.malformed }
        return YapperID.derive(SymmetricKey(data: key), "recovery-kit")
    }

    /// Takes a moment: not for the main thread.
    static func seal(
        _ root: YapperRoot, _ share: YapperShare, passphrase: String, salt: Data = YapperID.randomBytes(16),
        nonce: Data = YapperID.randomBytes(12), iterations: UInt32 = iterations
    ) throws -> Data {
        guard isStrong(passphrase) else { throw Failure.weakPassphrase }
        var header = YapperWriter()
        header.byte(version)
        header.number(iterations)
        header.raw(salt)
        let box = try ChaChaPoly.seal(
            root.seedBytes + share.data, using: key(passphrase, salt: salt, iterations: iterations),
            nonce: ChaChaPoly.Nonce(data: nonce), authenticating: YapperID.label("recovery-kit") + header.data)
        return header.data + box.combined
    }

    /// Takes a moment: not for the main thread.
    static func open(_ raw: Data, passphrase: String) throws -> (root: YapperRoot, share: YapperShare) {
        let data = Data(raw)
        guard data.count > headerBytes + 28 + YapperID.keyBytes, data.count <= maxBytes else { throw Failure.malformed }
        var reader = YapperReader(data)
        guard try reader.byte() == version else { throw YapperID.Failure.unsupportedVersion }
        let iterations: UInt32 = try reader.number()
        guard allowedIterations.contains(iterations) else { throw Failure.malformed }
        let salt = try reader.take(16)
        let key = try key(passphrase, salt: salt, iterations: iterations)
        guard let box = try? ChaChaPoly.SealedBox(combined: reader.remaining()),
              let plain = try? ChaChaPoly.open(
                box, using: key, authenticating: YapperID.label("recovery-kit") + data.prefix(headerBytes))
        else { throw Failure.wrongPassphrase }
        let root = try YapperRoot(seed: Data(plain.prefix(YapperID.keyBytes)))
        let share = try YapperShare(data: plain.dropFirst(YapperID.keyBytes))
        guard share.card.isOf(root) else { throw Failure.malformed }
        return (root, share)
    }

    /// For a QR code, a file or paper. Not a link: opening one must never lead to replacing an identity.
    public static func text(_ kit: Data) -> String { prefix + YapperBase64.encode(kit) }

    /// Spaces and line breaks do not matter: it may have been copied from a page.
    public static func kit(inText text: String) -> Data? {
        guard text.utf8.count <= 16_384 else { return nil }
        let joined = String(text.filter { !$0.isWhitespace })
        guard let start = joined.range(of: prefix) else { return nil }
        let code = joined[start.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return YapperBase64.decode(String(code)).flatMap { $0.count <= maxBytes ? $0 : nil }
    }
}
