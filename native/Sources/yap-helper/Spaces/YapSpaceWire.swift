import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

// Spaces, Dimensions and the Table Session.
//
//   Space       a room: its shape and where things are in it. Open: whoever is near may use it, keep it and pass
//               it on. It says nothing of who is in it or what hangs on its walls.
//   Dimension   what somebody put into a Space. This is where privacy begins: Personal, a Group or Public.
//   Table       people at one table who write down together what each of them says.
//
// The files in this folder exist twice, in YapSpaces for the iPhone and in yap-helper for the Mac, and are the
// same byte for byte. A test on the Mac compares them. Nothing here imports RealityKit or ARKit, and no
// extension of the app links it.

public enum YapSpaces {
    static let domain = "yap.spaces.v1"

    public enum Failure: Error, Equatable, Sendable {
        case malformed
        case notAuthentic
        case tooLarge
        /// Privacy Lock is on, or nobody can tell. Nothing was read, and nothing was changed.
        case locked
        case noIdentity
        /// Not a dimension this person may look into, or not theirs to change.
        case notAllowed
        case notHere
        case full
        /// The file or its key is there and cannot be used. It is left as it is.
        case unreadable
        case closed
    }

    static func label(_ purpose: String) -> Data { Data("\(domain)/\(purpose)".utf8) }

    static func hash(_ purpose: String, _ parts: Data...) -> Data {
        var hash = SHA256()
        hash.update(data: label(purpose))
        parts.forEach { hash.update(data: $0) }
        return Data(hash.finalize())
    }

    static func derive(_ key: SymmetricKey, _ purpose: String, _ context: Data = Data()) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(domain.utf8), info: label(purpose) + context, outputByteCount: 32)
    }

    static func seal(_ data: Data, _ key: SymmetricKey, _ context: Data) throws -> Data {
        try ChaChaPoly.seal(data, using: key, authenticating: context).combined
    }

    static func open(_ data: Data, _ key: SymmetricKey, _ context: Data) throws -> Data {
        guard let box = try? ChaChaPoly.SealedBox(combined: data), let plain = try? ChaChaPoly.open(box, using: key, authenticating: context)
        else { throw Failure.notAuthentic }
        return plain
    }

    static func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }
    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func bytes(_ id: UUID) -> Data { withUnsafeBytes(of: id.uuid) { Data($0) } }

    static func milliseconds(_ date: Date) -> Int64 {
        let value = (date.timeIntervalSince1970 * 1_000).rounded()
        return value > 0 && value < 253_402_300_800_000 ? Int64(value) : 0
    }

    /// As it is written, so that something is the same before and after.
    static func whole(_ date: Date) -> Date { Date(timeIntervalSince1970: TimeInterval(milliseconds(date)) / 1_000) }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var one = encoder.singleValueContainer()
            try one.encode(milliseconds(date))
        }
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(Int64.self)
            guard (0..<253_402_300_800_000).contains(value) else { throw Failure.malformed }
            return Date(timeIntervalSince1970: TimeInterval(value) / 1_000)
        }
        do { return try decoder.decode(type, from: data) } catch let failure as Failure { throw failure } catch { throw Failure.malformed }
    }
}

/// Privacy Lock for Spaces and the table, from any thread. Shut until somebody has said that it is open, and what
/// is saved is read anew every time.
public final class YapSpaceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var said = true
    private let isPrivacyLocked: @Sendable () -> Bool

    /// - Parameter isPrivacyLocked: what is saved. True when it cannot be told.
    public init(isPrivacyLocked: @escaping @Sendable () -> Bool) { self.isPrivacyLocked = isPrivacyLocked }

    public var isLocked: Bool { lock.withLock { said } || isPrivacyLocked() }
    /// What is saved, whatever the app has said.
    var isSavedLocked: Bool { isPrivacyLocked() }
    public func say(_ locked: Bool) { lock.withLock { said = locked } }

    func check() throws { if isLocked { throw YapSpaces.Failure.locked } }
}

/// Something that a device wrote for its person, with what proves it. The bytes that were signed are kept as they
/// are: there is no second way of writing them that would have to be the same.
struct YapSpaceSigned: Codable, Equatable, Sendable, YapperSecret {
    let card: YapperCard
    let certificate: Data
    let body: Data
    let signature: Data

    private static func message(_ body: Data, _ context: Data) -> Data { YapSpaces.hash("signed", context) + body }

    init<T: Encodable>(_ value: T, context: Data, keys: YapperMeshKeys) throws {
        card = keys.card
        certificate = keys.certificate.data
        body = try YapSpaces.encode(value)
        signature = try keys.sign(Self.message(body, context), for: "mesh-spaces")
    }

    /// Throws unless a device of the person on the card wrote exactly this, for this place.
    ///
    /// - Parameter date: when it was written. A certificate that has run out since still proves what it was good for.
    func read<T: Decodable>(_ type: T.Type, context: Data, writtenAt date: (T) -> Date) throws -> T {
        guard let certificate = try? YapperDeviceCert(data: certificate),
              YapperMeshKeys.isSigned(Self.message(body, context), signature, by: certificate.signPublicKey, for: "mesh-spaces")
        else { throw YapSpaces.Failure.notAuthentic }
        let value = try YapSpaces.decode(type, body)
        do { try certificate.verify(identityKey: card.identityKey, now: date(value)) } catch { throw YapSpaces.Failure.notAuthentic }
        return value
    }
}

/// Where the files are kept. Each platform has its own way of keeping a private folder.
public protocol YapSpaceFiling: Sendable {
    func read(_ name: String) throws -> Data?
    /// In one piece, or not at all.
    func write(_ data: Data, _ name: String) throws
    func remove(_ name: String) throws
    func names() throws -> [String]
}

/// For tests, and for what is only looked at.
public final class YapSpaceMemoryFiles: YapSpaceFiling, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]

    public init() {}
    public func read(_ name: String) throws -> Data? { lock.withLock { files[name] } }
    public func write(_ data: Data, _ name: String) throws { lock.withLock { files[name] = data } }
    public func remove(_ name: String) throws { lock.withLock { files[name] = nil } }
    public func names() throws -> [String] { lock.withLock { files.keys.sorted() } }
    public var bytes: Data { lock.withLock { files.sorted { $0.key < $1.key }.reduce(Data()) { $0 + $1.value } } }
}
