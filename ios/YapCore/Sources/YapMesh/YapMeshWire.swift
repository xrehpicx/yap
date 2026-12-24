import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

// Chats between devices that are near each other, without a server.
//
// The files in this folder exist twice, in the YapMesh target for the iPhone and in yap-helper for the
// Mac, and are the same byte for byte but for the one that says where the files are. A test on the Mac
// compares them, and both sides are held to the same golden vectors (`scripts/yap-mesh-vectors.mjs`).
//
//   op         what was said, by whom and after what: signed, and never changed
//   envelope   an op sealed for one device. Whoever carries it can read nothing of it
//   link       two devices that are in reach and have shown each other who they are

public enum YapMesh {
    static let domain = "yap.mesh.v1"
    /// The versions of all this that this Yap speaks. Compared before any envelope moves.
    /// 1 was only ever spoken by a Yap that was started to rehearse Chats.
    public static let versions: ClosedRange<UInt8> = 2...2

    static let keyBytes = 32
    static let deviceBytes = 16
    static let signatureBytes = 64
    /// The largest number kept: SQLite has a sign, and there is room above it for what comes after.
    static let maxNumber: UInt64 = 1 << 62

    public enum Failure: Error, Equatable, Sendable {
        case malformed
        /// Made by a newer Yap.
        case unsupportedVersion
        case notAuthentic
        case tooLarge
        /// Privacy Lock is on. Nothing was read, and nothing was changed.
        case locked
        case noIdentity
        /// The file or its key is there and cannot be used. It is left as it is.
        case unreadable
        /// The chats here are those of another Yapper ID that was on this device before.
        case notYours
        case notAContact
        /// A contact who was only added from a link: nobody has made sure who they are.
        case notMet
        case empty
        /// Ten thousand messages of one chat are waiting already.
        case tooManyWaiting
        /// Five chats are pinned already.
        case tooManyPinned
        /// It was deleted, taken back, or its time is over.
        case gone
        /// There is not enough room on the disk.
        case noRoom
        /// The person was taken out of the group, or left it.
        case notInGroup
        case tooManyMembers
        /// Not all of the file is on this device.
        case notHere
        case closed
    }

    static func label(_ purpose: String) -> Data { Data("\(domain)/\(purpose)".utf8) }

    static func hash(_ purpose: String, _ parts: Data...) -> Data {
        var hash = SHA256()
        hash.update(data: label(purpose))
        parts.forEach { hash.update(data: $0) }
        return Data(hash.finalize())
    }

    static func mac(_ key: SymmetricKey, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
    }

    static func randomBytes(_ count: Int) -> Data {
        // The system's generator is the cryptographic one on Apple platforms.
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// X25519 with a key made for one use. A secret that is all zeros is one anybody could have made.
    static func agree(_ key: Curve25519.KeyAgreement.PrivateKey, _ publicKey: Data) throws -> Data {
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey),
              let secret = try? key.sharedSecretFromKeyAgreement(with: theirs)
        else { throw Failure.malformed }
        return try bytes(secret)
    }

    static func bytes(_ secret: SharedSecret) throws -> Data {
        let bytes = secret.withUnsafeBytes { Data($0) }
        guard bytes.contains(where: { $0 != 0 }) else { throw Failure.malformed }
        return bytes
    }

    /// The chat of two people. The same on every device of both.
    public static func conversation(_ one: Data, _ other: Data) -> Data {
        let keys = [one, other].sorted { $0.lexicographicallyPrecedes($1) }
        return hash("direct", keys[0], keys[1]).prefix(16).bytes
    }

    /// Where a person keeps what is only for their own devices: what is pinned, muted, deleted for them, and drafts.
    static func privateLog(_ identity: Data) -> Data { hash("private", identity).prefix(16).bytes }

    static func milliseconds(_ date: Date) -> UInt64 {
        let value = (date.timeIntervalSince1970 * 1_000).rounded(.down)
        return value > 0 && value < 4_398_046_511_104 ? UInt64(value) : 0
    }

    static func date(_ milliseconds: UInt64) -> Date { Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000) }
}

extension Data {
    /// On its own, counted from zero.
    var bytes: Data { Data(self) }
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: - Bytes

/// Big-endian. The same things are always the same bytes.
struct YapMeshWriter {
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

    /// With its length, four bytes, in front.
    mutating func long(_ value: Data) {
        number(UInt32(value.count))
        raw(value)
    }
}

struct YapMeshReader {
    private let data: Data
    private var place = 0

    init(_ data: Data) { self.data = Data(data) }

    var left: Int { data.count - place }
    var isAtEnd: Bool { left == 0 }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, left >= count else { throw YapMesh.Failure.malformed }
        defer { place += count }
        return data.subdata(in: place..<place + count)
    }

    mutating func remaining() -> Data {
        defer { place = data.count }
        return data.subdata(in: place..<data.count)
    }

    mutating func byte() throws -> UInt8 { try take(1)[0] }

    mutating func number<Number: FixedWidthInteger>() throws -> Number {
        try take(MemoryLayout<Number>.size).reduce(0) { $0 << 8 | Number($1) }
    }

    /// One that fits where it is kept.
    mutating func bounded() throws -> UInt64 {
        let value: UInt64 = try number()
        guard value < YapMesh.maxNumber else { throw YapMesh.Failure.malformed }
        return value
    }

    mutating func long(limit: Int) throws -> Data {
        let count: UInt32 = try number()
        guard count <= limit else { throw YapMesh.Failure.tooLarge }
        return try take(Int(count))
    }

    mutating func short() throws -> String {
        let count = Int(try byte())
        guard let text = String(data: try take(count), encoding: .utf8) else { throw YapMesh.Failure.malformed }
        return text
    }

    func end() throws { guard isAtEnd else { throw YapMesh.Failure.malformed } }
}

// MARK: - Lengths

/// What is sealed is filled up to one of five sizes first, so that its length says little.
enum YapMeshPadding {
    static let sizes = [256, 1_024, 4_096, 16_384, 65_536]
    static let maxContent = sizes[sizes.count - 1] - 4

    static func pad(_ content: Data) throws -> Data {
        guard let size = sizes.first(where: { content.count + 4 <= $0 }) else { throw YapMesh.Failure.tooLarge }
        var writer = YapMeshWriter()
        writer.long(content)
        writer.raw(Data(count: size - content.count - 4))
        return writer.data
    }

    static func unpad(_ padded: Data) throws -> Data {
        guard sizes.contains(padded.count) else { throw YapMesh.Failure.malformed }
        var reader = YapMeshReader(padded)
        let content = try reader.long(limit: maxContent)
        guard try pad(content) == padded else { throw YapMesh.Failure.malformed }
        return content
    }
}
