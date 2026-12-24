import CryptoKit
import Foundation

// Yapper ID: one person's identity on every device of theirs, without an account.
//
// The files in this folder exist twice, in YapCore for the iPhone and in yap-helper for the Mac,
// and are the same byte for byte but for the ones that say otherwise. A test on the Mac compares
// them, and both sides are held to the same golden vectors (`scripts/yapper-id-vectors.mjs`).
//
//   seed    32 random bytes, in the Keychain of this device and nowhere else
//   IK      Ed25519, from HKDF-SHA256(seed, salt: domain, info: domain/identity-sign)
//   DK      X25519, the same with domain/discovery-agree
//   ODK     32 bytes, the same with domain/own-devices
//
// Whoever has the seed is that person. What a device signs and opens messages with is therefore not
// made from it: each device has keys of its own, and a certificate signed by IK that says whose
// they are. Two devices share an identity and never a message key.

public enum YapperID {
    public static let domain = "yap.yapper-id.v1"
    static let keyBytes = 32
    static let signatureBytes = 64

    public enum Failure: Error, Equatable, Sendable {
        case malformed
        /// Made by a newer Yap.
        case unsupportedVersion
        /// The signature is not that of the key it names.
        case notAuthentic
        case expired
    }

    static func label(_ purpose: String) -> Data { Data("\(domain)/\(purpose)".utf8) }

    static func derive(_ secret: SymmetricKey, _ purpose: String, context: Data = Data()) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: secret, salt: Data(domain.utf8), info: label(purpose) + context, outputByteCount: keyBytes)
    }

    static func hash(_ purpose: String, _ parts: Data...) -> Data {
        var hash = SHA256()
        hash.update(data: label(purpose))
        parts.forEach { hash.update(data: $0) }
        return Data(hash.finalize())
    }

    static func randomBytes(_ count: Int) -> Data {
        // The system's generator is the cryptographic one on Apple platforms.
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    static func seconds(_ date: Date) -> UInt64 {
        let value = date.timeIntervalSince1970.rounded(.down)
        return value > 0 && value < 253_402_300_800 ? UInt64(value) : 0
    }

    static func milliseconds(_ date: Date) -> UInt64 {
        let value = (date.timeIntervalSince1970 * 1_000).rounded(.down)
        return value > 0 && value < 253_402_300_800_000 ? UInt64(value) : 0
    }

    static func date(_ seconds: UInt64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

    /// What Yap calls somebody by: 32 hex digits made from their identity key.
    public static func id(of identityKey: Data) -> String {
        hash("id", identityKey).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether `signature` is that of `key` over `message`, for `purpose` and no other.
    static func isSigned(_ message: Data, _ signature: Data, by key: Data, for purpose: String) -> Bool {
        guard key.count == keyBytes, signature.count == signatureBytes,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
        return key.isValidSignature(signature, for: label(purpose) + message)
    }

    static func sign(_ message: Data, with key: Curve25519.Signing.PrivateKey, for purpose: String) throws -> Data {
        try key.signature(for: label(purpose) + message)
    }
}

/// Never printed, whatever prints it.
public protocol YapperSecret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

public extension YapperSecret {
    var description: String { "\(type(of: self))(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

// MARK: - The seed

/// All there is to being somebody.
public struct YapperRoot: Sendable, YapperSecret {
    private let seed: SymmetricKey

    /// A new person.
    public init() { seed = SymmetricKey(size: .bits256) }

    init(seed: Data) throws {
        guard seed.count == YapperID.keyBytes else { throw YapperID.Failure.malformed }
        self.seed = SymmetricKey(data: seed)
    }

    /// For the Keychain, a recovery kit and the handoff to a paired Mac, all of which encrypt it.
    var seedBytes: Data { seed.withUnsafeBytes { Data($0) } }

    private func bytes(_ purpose: String) -> Data {
        YapperID.derive(seed, purpose).withUnsafeBytes { Data($0) }
    }

    /// IK.
    func identityKey() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: bytes("identity-sign"))
    }

    /// DK.
    func discoveryKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes("discovery-agree"))
    }

    /// ODK.
    func ownDevicesKey() -> SymmetricKey { YapperID.derive(seed, "own-devices") }

    func identityPublicKey() throws -> Data { try identityKey().publicKey.rawRepresentation }
    func discoveryPublicKey() throws -> Data { try discoveryKey().publicKey.rawRepresentation }
}

// MARK: - One device

public enum YapperDeviceKind: UInt8, Codable, Sendable, CaseIterable {
    case iPhone = 1
    case mac = 2
    case iPad = 3
}

/// The keys of this one device. Made here, kept here, and never sent, not even to another device of
/// the same person.
public struct YapperDeviceKeys: Sendable, YapperSecret {
    static let bytes = 80

    public let deviceID: Data
    let signKey: Curve25519.Signing.PrivateKey
    let boxKey: Curve25519.KeyAgreement.PrivateKey

    public init() {
        deviceID = YapperID.randomBytes(16)
        signKey = Curve25519.Signing.PrivateKey()
        boxKey = Curve25519.KeyAgreement.PrivateKey()
    }

    init(data: Data) throws {
        var reader = YapperReader(data)
        guard data.count == Self.bytes else { throw YapperID.Failure.malformed }
        deviceID = try reader.take(16)
        signKey = try Curve25519.Signing.PrivateKey(rawRepresentation: reader.take(32))
        boxKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: reader.take(32))
    }

    var data: Data { deviceID + signKey.rawRepresentation + boxKey.rawRepresentation }

    /// Says that this device is that person's. Good for a year.
    func certificate(
        kind: YapperDeviceKind, signedBy root: YapperRoot, now: Date = Date(),
        lifetime: TimeInterval = YapperDeviceCert.lifetime
    ) throws -> YapperDeviceCert {
        try YapperDeviceCert(
            deviceID: deviceID, kind: kind, signPublicKey: signKey.publicKey.rawRepresentation,
            boxPublicKey: boxKey.publicKey.rawRepresentation, issuedAt: YapperID.seconds(now),
            expiresAt: YapperID.seconds(now.addingTimeInterval(lifetime)), signedBy: root.identityKey())
    }
}

/// 162 bytes, big-endian: version, kind, device id (16), signing key (32), box key (32), issued at
/// (8), expires at (8), and IK's signature (64) over IK itself and everything before.
public struct YapperDeviceCert: Equatable, Sendable {
    static let version: UInt8 = 1
    static let bytes = 162
    static let lifetime: TimeInterval = 365 * 86_400
    static let maxLifetime: UInt64 = 400 * 86_400
    /// Renewed when it has less than this left.
    static let renewal: TimeInterval = 60 * 86_400
    static let maxSkew: TimeInterval = 86_400

    public let deviceID: Data
    public let kind: YapperDeviceKind
    public let signPublicKey: Data
    public let boxPublicKey: Data
    public let issuedAt: UInt64
    public let expiresAt: UInt64
    public let signature: Data

    private var body: Data {
        var writer = YapperWriter()
        writer.byte(Self.version)
        writer.byte(kind.rawValue)
        writer.raw(deviceID)
        writer.raw(signPublicKey)
        writer.raw(boxPublicKey)
        writer.number(issuedAt)
        writer.number(expiresAt)
        return writer.data
    }

    public var data: Data { body + signature }

    init(
        deviceID: Data, kind: YapperDeviceKind, signPublicKey: Data, boxPublicKey: Data, issuedAt: UInt64, expiresAt: UInt64,
        signedBy key: Curve25519.Signing.PrivateKey
    ) throws {
        self.deviceID = deviceID
        self.kind = kind
        self.signPublicKey = signPublicKey
        self.boxPublicKey = boxPublicKey
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        // `body` needs every property, so it is written out once before there is a signature.
        let unsigned = YapperDeviceCert(unsigned: self.deviceID, kind, signPublicKey, boxPublicKey, issuedAt, expiresAt)
        signature = try YapperID.sign(key.publicKey.rawRepresentation + unsigned.body, with: key, for: "device-cert")
    }

    private init(unsigned id: Data, _ kind: YapperDeviceKind, _ sign: Data, _ box: Data, _ issued: UInt64, _ expires: UInt64) {
        deviceID = id
        self.kind = kind
        signPublicKey = sign
        boxPublicKey = box
        issuedAt = issued
        expiresAt = expires
        signature = Data()
    }

    /// Reads it without believing it: see `verify`.
    public init(data: Data) throws {
        guard data.first == Self.version else { throw data.isEmpty ? YapperID.Failure.malformed : .unsupportedVersion }
        guard data.count == Self.bytes else { throw YapperID.Failure.malformed }
        var reader = YapperReader(data.dropFirst())
        guard let kind = YapperDeviceKind(rawValue: try reader.byte()) else { throw YapperID.Failure.malformed }
        self.kind = kind
        deviceID = try reader.take(16)
        signPublicKey = try reader.take(32)
        boxPublicKey = try reader.take(32)
        issuedAt = try reader.number()
        expiresAt = try reader.number()
        signature = try reader.take(YapperID.signatureBytes)
    }

    /// Throws unless the person with this identity key says that this device is theirs, now.
    public func verify(identityKey: Data, now: Date = Date()) throws {
        guard YapperID.isSigned(identityKey + body, signature, by: identityKey, for: "device-cert")
        else { throw YapperID.Failure.notAuthentic }
        guard expiresAt > issuedAt, expiresAt - issuedAt <= Self.maxLifetime else { throw YapperID.Failure.malformed }
        guard now >= YapperID.date(issuedAt).addingTimeInterval(-Self.maxSkew), now < YapperID.date(expiresAt)
        else { throw YapperID.Failure.expired }
    }

    func needsRenewal(now: Date) -> Bool {
        now > YapperID.date(expiresAt).addingTimeInterval(-Self.renewal) || now < YapperID.date(issuedAt)
    }
}

// MARK: - Bytes

/// The same things are always the same bytes.
struct YapperWriter {
    private(set) var data = Data()

    mutating func byte(_ value: UInt8) { data.append(value) }
    mutating func raw(_ value: Data) { data.append(value) }
    mutating func number<Number: FixedWidthInteger>(_ value: Number) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    /// With its length, one byte, in front.
    mutating func short(_ text: String) {
        let bytes = Data(text.utf8.prefix(255))
        byte(UInt8(bytes.count))
        raw(bytes)
    }
}

struct YapperReader {
    private var rest: Data

    init(_ data: Data) { rest = Data(data) }

    var isAtEnd: Bool { rest.isEmpty }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, rest.count >= count else { throw YapperID.Failure.malformed }
        defer { rest = Data(rest.dropFirst(count)) }
        return Data(rest.prefix(count))
    }

    mutating func remaining() -> Data {
        defer { rest = Data() }
        return rest
    }

    mutating func byte() throws -> UInt8 { try take(1)[0] }

    mutating func number<Number: FixedWidthInteger>() throws -> Number {
        try take(MemoryLayout<Number>.size).reduce(0) { $0 << 8 | Number($1) }
    }

    mutating func short() throws -> String {
        guard let text = String(data: try take(Int(try byte())), encoding: .utf8) else { throw YapperID.Failure.malformed }
        return text
    }
}

enum YapperBase64 {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Only the one way of writing it: no padding, no spaces, and no bits left over.
    static func decode(_ text: String) -> Data? {
        guard !text.isEmpty, text.utf8.allSatisfy({
            (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D || $0 == 0x5F
        }) else { return nil }
        var padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        padded += String(repeating: "=", count: (4 - padded.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), encode(data) == text else { return nil }
        return data
    }
}
