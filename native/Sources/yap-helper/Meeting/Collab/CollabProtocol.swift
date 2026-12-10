import CryptoKit
import Darwin
import Foundation
import Network

// MARK: - Constants & Errors

/// Wire constants shared by every collaborative (nearby Mac) feature: Voice ID sync today, live
/// multi-mic rooms in later phases.
enum CollabProtocolConstants {
    /// Bumped whenever a control message changes incompatibly. Peers refuse other versions.
    /// v2: reversed room check (Yap Chime → spoken words → code shown on the joiner, typed on the host).
    static let version = 2
    /// Bonjour service type (also listed under `NSBonjourServices` in Info.plist).
    static let serviceType = "_yap-meeting._tcp"
    /// Bound into every Noise handshake so a Yap handshake can never be replayed into another protocol.
    static let prologue = Data("yap-collab-v1".utf8)
    /// Hard cap on one transport frame's payload, checked before any buffer is allocated.
    static let maxFramePayload = 8 * 1024 * 1024
    /// Tight payload cap for zero-pairing-barrier ambient privacy control frames (16 KB).
    static let maxAmbientPrivacyPayload = 16 * 1024
    /// Noise caps handshake messages at 65535 bytes.
    static let maxHandshakeMessage = 65_535
    /// How long a peer has to finish the Noise handshake before the socket is dropped.
    static let handshakeTimeout: TimeInterval = 10
}

enum CollabError: Error, Equatable, LocalizedError {
    case handshakeFailed(String)
    case decryptionFailed
    case frameTooLarge(Int)
    case malformedFrame
    case nonceExhausted
    case closed
    case timeout
    case unexpectedMessage(String)
    case unsupportedVersion(Int)
    case invalidHello(String)
    case commitmentMismatch
    case pinMismatch
    case pinLockedOut(retryAfter: TimeInterval)
    case notVerifiedInRoom
    case cancelled
    case denied(String?)
    case signatureInvalid
    case storage(String)

    var errorDescription: String? {
        switch self {
        case .handshakeFailed(let why): return "Secure connection failed (\(why))."
        case .decryptionFailed: return "A message failed authentication, so the connection was closed."
        case .frameTooLarge(let size): return "A peer sent an oversized message (\(size) bytes)."
        case .malformedFrame: return "A peer sent a malformed message."
        case .nonceExhausted: return "The secure session ran out of nonces."
        case .closed: return "The other Mac closed the connection."
        case .timeout: return "The other Mac did not respond in time."
        case .unexpectedMessage(let what): return "Unexpected message from the other Mac (\(what))."
        case .unsupportedVersion(let v):
            if v < CollabProtocolConstants.version {
                return "The other Mac runs an older Yap (pairing v\(v)). Update Yap on that Mac to connect."
            }
            return "The other Mac runs a newer Yap (pairing v\(v)). Update Yap on this Mac to connect."
        case .invalidHello(let why): return "The other Mac sent an invalid identity (\(why))."
        case .commitmentMismatch: return "The pairing code check failed. Someone may be interfering; try again."
        case .pinMismatch: return "That code doesn’t match the one shown on the other Mac."
        case .notVerifiedInRoom: return "The other Mac couldn’t confirm you’re in the same room."
        case .pinLockedOut(let after):
            return "Too many wrong codes. Try again in \(Int(after.rounded(.up))) seconds."
        case .cancelled: return "Pairing was cancelled."
        case .denied(let reason): return reason ?? "The other Mac declined."
        case .signatureInvalid: return "A signature did not verify."
        case .storage(let why): return why
        }
    }
}

// MARK: - Owner-only Storage

/// `~/Library/Application Support/yap/collab/` — 0700 directory, 0600 files written atomically.
enum CollabStorage {
    static var defaultDirectory: URL { Paths.support.appendingPathComponent("collab", isDirectory: true) }

    /// Creates (or tightens) the directory so only the owner can list or enter it.
    static func ensureDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// Atomic, owner-only write: the temp file is created with 0600 and renamed into place, so the
    /// secret never exists on disk with wider permissions.
    static func writeSecure(_ data: Data, to url: URL) throws {
        try ensureDirectory(url.deletingLastPathComponent())
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CollabError.storage("Could not write \(url.lastPathComponent).")
        }
        if rename(temp.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: temp)
            throw CollabError.storage("Could not save \(url.lastPathComponent).")
        }
    }

    static func isUUID(_ raw: String) -> Bool {
        UUID(uuidString: raw) != nil
    }

    /// A short, human-comparable fingerprint of a public key, e.g. `3F9A-1C07`.
    static func fingerprint(_ publicKey: Data) -> String {
        let digest = SHA256.hash(data: publicKey)
        let hex = digest.prefix(4).map { String(format: "%02X", $0) }.joined()
        return "\(hex.prefix(4))-\(hex.suffix(4))"
    }
}

// MARK: - Device Identity

/// This Mac's long-term collaborative identity: a random device id, a Curve25519 static key for
/// Noise, and an Ed25519 signing key for rosters and channel binding.
struct CollabIdentity: Sendable {
    let deviceId: String
    let staticKey: Curve25519.KeyAgreement.PrivateKey
    let signingKey: Curve25519.Signing.PrivateKey

    var staticPublicKey: Data { staticKey.publicKey.rawRepresentation }
    var signingPublicKey: Data { signingKey.publicKey.rawRepresentation }
    var fingerprint: String { CollabStorage.fingerprint(staticPublicKey) }

    static let fileName = "identity.json"

    private struct Stored: Codable {
        var deviceId: String
        var staticPrivateKey: Data
        var signingPrivateKey: Data
        var createdAt: String
    }

    static func generate() -> CollabIdentity {
        CollabIdentity(
            deviceId: UUID().uuidString.lowercased(),
            staticKey: Curve25519.KeyAgreement.PrivateKey(),
            signingKey: Curve25519.Signing.PrivateKey())
    }

    /// Loads the identity, creating and persisting a fresh one on first use (or if the file is damaged).
    static func loadOrCreate(directory: URL = CollabStorage.defaultDirectory) throws -> CollabIdentity {
        let url = directory.appendingPathComponent(fileName)
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode(Stored.self, from: data),
           CollabStorage.isUUID(stored.deviceId),
           let s = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: stored.staticPrivateKey),
           let k = try? Curve25519.Signing.PrivateKey(rawRepresentation: stored.signingPrivateKey)
        {
            try? CollabStorage.ensureDirectory(directory)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return CollabIdentity(deviceId: stored.deviceId.lowercased(), staticKey: s, signingKey: k)
        }
        let identity = generate()
        try identity.save(directory: directory)
        return identity
    }

    func save(directory: URL = CollabStorage.defaultDirectory) throws {
        let stored = Stored(
            deviceId: deviceId,
            staticPrivateKey: staticKey.rawRepresentation,
            signingPrivateKey: signingKey.rawRepresentation,
            createdAt: ISO8601DateFormatter().string(from: Date()))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try CollabStorage.writeSecure(try encoder.encode(stored), to: directory.appendingPathComponent(Self.fileName))
    }
}

// MARK: - Trusted Macs

struct TrustedPeer: Codable, Equatable, Identifiable, Sendable {
    var deviceId: String
    var displayName: String
    var staticPublicKey: Data
    var signingPublicKey: Data
    var lastSeenAt: String
    var trustedAt: String

    var id: String { deviceId }
    var fingerprint: String { CollabStorage.fingerprint(staticPublicKey) }
}

/// Macs this Mac has paired with and chosen to trust (`trusted_peers.json`, mode 0600). A trusted
/// Mac skips the pairing code because its pinned keys are proven by the Noise handshake itself.
final class TrustedPeerStore: @unchecked Sendable {
    static let fileName = "trusted_peers.json"

    let url: URL
    private let lock = NSLock()
    private var peers: [TrustedPeer]

    init(directory: URL = CollabStorage.defaultDirectory) {
        url = directory.appendingPathComponent(Self.fileName)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([TrustedPeer].self, from: data)
        {
            peers = decoded.filter { CollabStorage.isUUID($0.deviceId) }
        } else {
            peers = []
        }
    }

    var all: [TrustedPeer] {
        lock.lock()
        defer { lock.unlock() }
        return peers.sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    func peer(deviceId: String) -> TrustedPeer? {
        lock.lock()
        defer { lock.unlock() }
        return peers.first { $0.deviceId == deviceId.lowercased() }
    }

    /// True only when both pinned keys match what the peer just proved on this connection.
    func isTrusted(deviceId: String, staticPublicKey: Data, signingPublicKey: Data) -> Bool {
        guard let pinned = peer(deviceId: deviceId) else { return false }
        return pinned.staticPublicKey == staticPublicKey && pinned.signingPublicKey == signingPublicKey
    }

    func trust(deviceId: String, displayName: String, staticPublicKey: Data, signingPublicKey: Data, now: Date = Date()) {
        let stamp = ISO8601DateFormatter().string(from: now)
        let id = deviceId.lowercased()
        guard CollabStorage.isUUID(id) else { return }
        lock.lock()
        if let idx = peers.firstIndex(where: { $0.deviceId == id }) {
            peers[idx].displayName = displayName
            peers[idx].staticPublicKey = staticPublicKey
            peers[idx].signingPublicKey = signingPublicKey
            peers[idx].lastSeenAt = stamp
        } else {
            peers.append(TrustedPeer(
                deviceId: id, displayName: displayName, staticPublicKey: staticPublicKey,
                signingPublicKey: signingPublicKey, lastSeenAt: stamp, trustedAt: stamp))
        }
        let snapshot = peers
        lock.unlock()
        persist(snapshot)
    }

    func touch(deviceId: String, displayName: String? = nil, now: Date = Date()) {
        lock.lock()
        guard let idx = peers.firstIndex(where: { $0.deviceId == deviceId.lowercased() }) else {
            lock.unlock()
            return
        }
        peers[idx].lastSeenAt = ISO8601DateFormatter().string(from: now)
        if let displayName, !displayName.isEmpty { peers[idx].displayName = displayName }
        let snapshot = peers
        lock.unlock()
        persist(snapshot)
    }

    func remove(deviceId: String) {
        lock.lock()
        peers.removeAll { $0.deviceId == deviceId.lowercased() }
        let snapshot = peers
        lock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: [TrustedPeer]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        do {
            try CollabStorage.writeSecure(data, to: url)
        } catch {
            Log.info("collab: could not save trusted Macs (\(error.localizedDescription))")
        }
    }
}

// MARK: - Noise XX_25519_ChaChaPoly_SHA256

/// Noise CipherState: ChaCha20-Poly1305 with a 64-bit counter nonce (32 zero bits + little-endian n).
struct NoiseCipherState {
    private(set) var key: SymmetricKey?
    private(set) var nonce: UInt64 = 0

    init(key: SymmetricKey? = nil) {
        self.key = key
    }

    var hasKey: Bool { key != nil }

    static func chachaNonce(_ n: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: n.littleEndian) { bytes.append(contentsOf: $0) }
        // 12 bytes is always a valid ChaChaPoly nonce.
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    mutating func encrypt(ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        guard nonce < UInt64.max else { throw CollabError.nonceExhausted }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: Self.chachaNonce(nonce), authenticating: ad)
        nonce += 1
        return box.ciphertext + box.tag
    }

    mutating func decrypt(ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce < UInt64.max else { throw CollabError.nonceExhausted }
        guard ciphertext.count >= 16 else { throw CollabError.decryptionFailed }
        let body = ciphertext.prefix(ciphertext.count - 16)
        let tag = ciphertext.suffix(16)
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.chachaNonce(nonce), ciphertext: body, tag: tag)
            let plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
            nonce += 1
            return plaintext
        } catch {
            throw CollabError.decryptionFailed
        }
    }
}

/// Noise SymmetricState over SHA-256 (HASHLEN 32, HMAC-based HKDF).
struct NoiseSymmetricState {
    private(set) var chainingKey: Data
    private(set) var handshakeHash: Data
    private(set) var cipher = NoiseCipherState()

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        if name.count <= 32 {
            handshakeHash = name + Data(count: 32 - name.count)
        } else {
            handshakeHash = Data(SHA256.hash(data: name))
        }
        chainingKey = handshakeHash
    }

    mutating func mixHash(_ data: Data) {
        handshakeHash = Data(SHA256.hash(data: handshakeHash + data))
    }

    mutating func mixKey(_ inputKeyMaterial: Data) {
        let (ck, tempKey) = Self.hkdf2(chainingKey: chainingKey, inputKeyMaterial: inputKeyMaterial)
        chainingKey = ck
        cipher = NoiseCipherState(key: SymmetricKey(data: tempKey))
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ciphertext = try cipher.encrypt(ad: handshakeHash, plaintext: plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plaintext = try cipher.decrypt(ad: handshakeHash, ciphertext: ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    func split() -> (NoiseCipherState, NoiseCipherState) {
        let (k1, k2) = Self.hkdf2(chainingKey: chainingKey, inputKeyMaterial: Data())
        return (NoiseCipherState(key: SymmetricKey(data: k1)), NoiseCipherState(key: SymmetricKey(data: k2)))
    }

    static func hmac(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// Noise `HKDF(chaining_key, input_key_material, 2)`.
    static func hkdf2(chainingKey: Data, inputKeyMaterial: Data) -> (Data, Data) {
        let tempKey = hmac(key: chainingKey, data: inputKeyMaterial)
        let out1 = hmac(key: tempKey, data: Data([0x01]))
        let out2 = hmac(key: tempKey, data: out1 + Data([0x02]))
        return (out1, out2)
    }
}

/// A spec-faithful `Noise_XX_25519_ChaChaPoly_SHA256` handshake followed by a bidirectional
/// transport cipher. Not thread-safe: confine each session to one actor or queue.
///
///     XX:
///       -> e
///       <- e, ee, s, es
///       -> s, se
///
/// After the handshake every frame is sealed with ChaCha20-Poly1305; the 6-byte frame header is
/// the associated data, so a flipped type, flag, or length byte fails authentication exactly like
/// a flipped ciphertext byte.
final class NoiseXXSession {
    enum Role: Sendable { case initiator, responder }

    static let protocolName = "Noise_XX_25519_ChaChaPoly_SHA256"
    static let dhLength = 32
    static let tagLength = 16

    let role: Role
    private var symmetric: NoiseSymmetricState
    private let localStatic: Curve25519.KeyAgreement.PrivateKey
    private var localEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private let ephemeralOverride: Curve25519.KeyAgreement.PrivateKey?
    private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?
    private var remoteStatic: Curve25519.KeyAgreement.PublicKey?
    /// 0 = message 1 pending, 1 = message 2 pending, 2 = message 3 pending, 3 = transport.
    private var step = 0
    private var sendCipher = NoiseCipherState()
    private var receiveCipher = NoiseCipherState()
    private(set) var handshakeHash = Data()

    /// `ephemeralKey` is only for deterministic tests; production always draws a fresh one.
    init(
        role: Role,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        prologue: Data = CollabProtocolConstants.prologue,
        ephemeralKey: Curve25519.KeyAgreement.PrivateKey? = nil
    ) {
        self.role = role
        self.localStatic = staticKey
        self.ephemeralOverride = ephemeralKey
        var symmetric = NoiseSymmetricState(protocolName: Self.protocolName)
        symmetric.mixHash(prologue)
        self.symmetric = symmetric
    }

    var isHandshakeComplete: Bool { step == 3 }
    var remoteStaticPublicKey: Data? { remoteStatic?.rawRepresentation }

    /// Whether this side writes the next handshake message.
    var isWriteTurn: Bool {
        switch role {
        case .initiator: return step == 0 || step == 2
        case .responder: return step == 1
        }
    }

    func writeHandshakeMessage(payload: Data = Data()) throws -> Data {
        guard isWriteTurn, step < 3 else { throw CollabError.handshakeFailed("out-of-turn write") }
        var out = Data()
        switch step {
        case 0:  // -> e
            let e = ephemeralOverride ?? Curve25519.KeyAgreement.PrivateKey()
            localEphemeral = e
            out += e.publicKey.rawRepresentation
            symmetric.mixHash(e.publicKey.rawRepresentation)
        case 1:  // <- e, ee, s, es
            guard let re = remoteEphemeral else { throw CollabError.handshakeFailed("missing re") }
            let e = ephemeralOverride ?? Curve25519.KeyAgreement.PrivateKey()
            localEphemeral = e
            out += e.publicKey.rawRepresentation
            symmetric.mixHash(e.publicKey.rawRepresentation)
            symmetric.mixKey(try Self.dh(e, re))
            out += try symmetric.encryptAndHash(localStatic.publicKey.rawRepresentation)
            symmetric.mixKey(try Self.dh(localStatic, re))
        case 2:  // -> s, se
            guard let re = remoteEphemeral else { throw CollabError.handshakeFailed("missing re") }
            out += try symmetric.encryptAndHash(localStatic.publicKey.rawRepresentation)
            symmetric.mixKey(try Self.dh(localStatic, re))
        default:
            throw CollabError.handshakeFailed("handshake already complete")
        }
        out += try symmetric.encryptAndHash(payload)
        guard out.count <= CollabProtocolConstants.maxHandshakeMessage else {
            throw CollabError.frameTooLarge(out.count)
        }
        step += 1
        if step == 3 { finishHandshake() }
        return out
    }

    func readHandshakeMessage(_ message: Data) throws -> Data {
        guard !isWriteTurn, step < 3 else { throw CollabError.handshakeFailed("out-of-turn read") }
        guard message.count <= CollabProtocolConstants.maxHandshakeMessage else {
            throw CollabError.frameTooLarge(message.count)
        }
        var cursor = message.startIndex
        func take(_ n: Int) throws -> Data {
            guard message.endIndex - cursor >= n else { throw CollabError.handshakeFailed("short message") }
            let slice = Data(message[cursor..<(cursor + n)])
            cursor += n
            return slice
        }
        let staticLength = Self.dhLength + Self.tagLength
        do {
            switch step {
            case 0:  // responder reads -> e
                let reRaw = try take(Self.dhLength)
                remoteEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: reRaw)
                symmetric.mixHash(reRaw)
            case 1:  // initiator reads <- e, ee, s, es
                guard let e = localEphemeral else { throw CollabError.handshakeFailed("missing e") }
                let reRaw = try take(Self.dhLength)
                let re = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: reRaw)
                remoteEphemeral = re
                symmetric.mixHash(reRaw)
                symmetric.mixKey(try Self.dh(e, re))
                let rsRaw = try symmetric.decryptAndHash(try take(staticLength))
                let rs = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: rsRaw)
                remoteStatic = rs
                symmetric.mixKey(try Self.dh(e, rs))
            case 2:  // responder reads -> s, se
                guard let e = localEphemeral else { throw CollabError.handshakeFailed("missing e") }
                let rsRaw = try symmetric.decryptAndHash(try take(staticLength))
                let rs = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: rsRaw)
                remoteStatic = rs
                symmetric.mixKey(try Self.dh(e, rs))
            default:
                throw CollabError.handshakeFailed("handshake already complete")
            }
            let payload = try symmetric.decryptAndHash(Data(message[cursor..<message.endIndex]))
            step += 1
            if step == 3 { finishHandshake() }
            return payload
        } catch let error as CollabError {
            throw error
        } catch {
            throw CollabError.handshakeFailed("invalid key")
        }
    }

    private func finishHandshake() {
        let (c1, c2) = symmetric.split()
        switch role {
        case .initiator:
            sendCipher = c1
            receiveCipher = c2
        case .responder:
            sendCipher = c2
            receiveCipher = c1
        }
        handshakeHash = symmetric.handshakeHash
    }

    /// Seals one transport frame; returns header + ciphertext ready for the socket.
    func encryptFrame(type: UInt8, flags: UInt8 = 0, payload: Data) throws -> Data {
        guard isHandshakeComplete else { throw CollabError.handshakeFailed("handshake incomplete") }
        let sealedLength = payload.count + Self.tagLength
        guard sealedLength <= CollabProtocolConstants.maxFramePayload else {
            throw CollabError.frameTooLarge(sealedLength)
        }
        let header = CollabFrameHeader(type: type, flags: flags, length: UInt32(sealedLength))
        let headerBytes = header.encoded
        return headerBytes + (try sendCipher.encrypt(ad: headerBytes, plaintext: payload))
    }

    /// Opens one received transport frame. Any failure must drop the connection.
    func decryptFrame(_ frame: CollabFrame) throws -> Data {
        guard isHandshakeComplete else { throw CollabError.handshakeFailed("handshake incomplete") }
        guard frame.payload.count <= CollabProtocolConstants.maxFramePayload else {
            throw CollabError.frameTooLarge(frame.payload.count)
        }
        return try receiveCipher.decrypt(ad: frame.header.encoded, ciphertext: frame.payload)
    }

    private static func dh(
        _ privateKey: Curve25519.KeyAgreement.PrivateKey, _ publicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        return shared.withUnsafeBytes { Data($0) }
    }
}

// MARK: - Pairing Code & Attempt Limiter

/// The 4-digit last-resort pairing code. It is never used as a key: it is derived from the finished
/// Noise handshake plus a commit-then-reveal nonce exchange, so the code shown on the joiner can only
/// match the code computed by the host when both ends share the same encrypted channel. A machine in
/// the middle would have to guess it before seeing it (1 in 10,000), and the host checks what its
/// user types locally under `PinAttemptLimiter`, so nothing derived from it crosses the network.
enum CollabPairingCode {
    static let digits = 4
    static let nonceLength = 16

    static func randomNonce() -> Data {
        var bytes = [UInt8](repeating: 0, count: nonceLength)
        var rng = SystemRandomNumberGenerator()
        for i in bytes.indices { bytes[i] = UInt8.random(in: .min ... .max, using: &rng) }
        return Data(bytes)
    }

    static func commitment(for nonce: Data) -> Data {
        Data(SHA256.hash(data: Data("yap-pair-commit-v1".utf8) + nonce))
    }

    static func derive(handshakeHash: Data, hostNonce: Data, joinerNonce: Data) -> String {
        let digest = Data(SHA256.hash(data: Data("yap-pair-code-v1".utf8) + handshakeHash + hostNonce + joinerNonce))
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%04u", value % 10_000)
    }

    static func normalize(_ raw: String) -> String {
        String(raw.filter(\.isNumber).prefix(digits))
    }

    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

/// Online-only brute-force protection for pairing codes on the host: at most 5 wrong codes, with
/// 1 s, 2 s, 5 s and 15 s pauses between them and a 5-minute lockout after the fifth. Failures are
/// counted per peer key and across all peers, so rotating identities does not buy more guesses;
/// a lockout also bumps `codeGeneration`, so a fresh code is issued afterwards.
final class PinAttemptLimiter: @unchecked Sendable {
    enum Decision: Equatable, Sendable {
        case allowed(attemptsRemaining: Int)
        case tooSoon(retryAfter: TimeInterval)
        case lockedOut(retryAfter: TimeInterval)
    }

    static let maxAttempts = 5
    static let backoffSchedule: [TimeInterval] = [1, 2, 5, 15]
    static let lockoutDuration: TimeInterval = 300
    static let globalKey = "*"

    private struct Record {
        var failures = 0
        var nextAllowedAt = Date.distantPast
        var lockedUntil: Date?
    }

    private let lock = NSLock()
    private let now: () -> Date
    private var records: [String: Record] = [:]
    private(set) var codeGeneration = 0

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    func check(peer: String) -> Decision {
        lock.lock()
        defer { lock.unlock() }
        return decisionLocked(for: [peer, Self.globalKey])
    }

    /// Records a wrong code and returns what the peer may do next.
    @discardableResult
    func recordFailure(peer: String) -> Decision {
        lock.lock()
        defer { lock.unlock() }
        let t = now()
        var lockedOut = false
        for key in [peer, Self.globalKey] {
            var record = activeRecordLocked(key, at: t)
            record.failures += 1
            if record.failures >= Self.maxAttempts {
                record.lockedUntil = t.addingTimeInterval(Self.lockoutDuration)
                lockedOut = true
            } else {
                let delay = Self.backoffSchedule[min(record.failures - 1, Self.backoffSchedule.count - 1)]
                record.nextAllowedAt = t.addingTimeInterval(delay)
            }
            records[key] = record
        }
        if lockedOut { codeGeneration += 1 }
        return decisionLocked(for: [peer, Self.globalKey])
    }

    /// Wrong codes this peer may still send before the lockout (the stricter of per-peer and global).
    func attemptsRemaining(peer: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let t = now()
        let used = [peer, Self.globalKey].map { activeRecordLocked($0, at: t).failures }.max() ?? 0
        return max(0, Self.maxAttempts - used)
    }

    func recordSuccess(peer: String) {
        lock.lock()
        defer { lock.unlock() }
        records[peer] = nil
        records[Self.globalKey] = nil
    }

    private func activeRecordLocked(_ key: String, at t: Date) -> Record {
        guard let record = records[key] else { return Record() }
        if let until = record.lockedUntil, until <= t { return Record() }
        return record
    }

    private func decisionLocked(for keys: [String]) -> Decision {
        let t = now()
        var lockRemaining: TimeInterval = 0
        var waitRemaining: TimeInterval = 0
        var remaining = Self.maxAttempts
        for key in keys {
            let record = activeRecordLocked(key, at: t)
            if let until = record.lockedUntil {
                lockRemaining = max(lockRemaining, until.timeIntervalSince(t))
            }
            waitRemaining = max(waitRemaining, record.nextAllowedAt.timeIntervalSince(t))
            remaining = min(remaining, Self.maxAttempts - record.failures)
        }
        if lockRemaining > 0 { return .lockedOut(retryAfter: lockRemaining) }
        if waitRemaining > 0 { return .tooSoon(retryAfter: waitRemaining) }
        return .allowed(attemptsRemaining: max(0, remaining))
    }
}

// MARK: - Binary Frames

enum CollabFrameType: UInt8, Sendable {
    /// Plaintext Noise handshake message (only before the session is established).
    case handshake = 0x01
    /// Encrypted JSON `CollabMessage`.
    case control = 0x02
    /// Encrypted PCM/Opus audio (Phase 2).
    case audio = 0x10
    /// Encrypted level/VAD telemetry (Phase 2).
    case telemetry = 0x11
}

/// `type: UInt8 | flags: UInt8 | length: UInt32 (big-endian)`.
struct CollabFrameHeader: Equatable, Sendable {
    static let byteCount = 6

    var type: UInt8
    var flags: UInt8
    var length: UInt32

    var encoded: Data {
        var data = Data([type, flags])
        withUnsafeBytes(of: length.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    init(type: UInt8, flags: UInt8, length: UInt32) {
        self.type = type
        self.flags = flags
        self.length = length
    }

    init?(bytes: Data) {
        guard bytes.count >= Self.byteCount else { return nil }
        let b = Array(bytes.prefix(Self.byteCount))
        type = b[0]
        flags = b[1]
        length = (UInt32(b[2]) << 24) | (UInt32(b[3]) << 16) | (UInt32(b[4]) << 8) | UInt32(b[5])
    }
}

struct CollabFrame: Equatable, Sendable {
    var type: UInt8
    var flags: UInt8
    var payload: Data

    var header: CollabFrameHeader {
        CollabFrameHeader(type: type, flags: flags, length: UInt32(payload.count))
    }

    func encoded() -> Data {
        header.encoded + payload
    }
}

/// Reassembles frames from a byte stream. Rejects any declared length above `maxPayload` as soon
/// as the header arrives, before buffering or allocating for the body.
struct CollabFrameReader {
    /// Raised from the handshake cap to the transport cap once the session is established.
    var maxPayload: Int
    private var buffer = Data()

    init(maxPayload: Int = CollabProtocolConstants.maxFramePayload) {
        self.maxPayload = maxPayload
    }

    var bufferedByteCount: Int { buffer.count }

    mutating func append(_ data: Data) {
        buffer.append(data)
    }

    mutating func nextFrame() throws -> CollabFrame? {
        guard let header = CollabFrameHeader(bytes: buffer) else { return nil }
        let length = Int(header.length)
        guard length <= maxPayload else { throw CollabError.frameTooLarge(length) }
        let total = CollabFrameHeader.byteCount + length
        guard buffer.count >= total else { return nil }
        let start = buffer.startIndex
        let payload = Data(buffer[(start + CollabFrameHeader.byteCount)..<(start + total)])
        buffer = Data(buffer[(start + total)...])
        return CollabFrame(type: header.type, flags: header.flags, payload: payload)
    }
}

// MARK: - Control Messages

enum CollabIntent: String, Codable, Sendable {
    case voiceprintSync
    case joinRoom
    /// Background delivery of a finished room's final package (7-day catch-up).
    case catchUp
    /// Zero-pairing-barrier one-way privacy signal (self-mute / erase / VAD span) to a nearby Ambient listener.
    case ambientPrivacy
}

/// Sent by both sides right after the handshake. `channelSignature` is an Ed25519 signature over
/// the Noise handshake hash, binding the signing key to this exact encrypted channel (and through
/// it to the Noise static key).
struct CollabHello: Codable, Equatable, Sendable {
    var protocolVersion: Int
    var deviceId: String
    var displayName: String
    var appVersion: String
    var intent: CollabIntent
    var signingPublicKey: Data
    var channelSignature: Data

    static func signedPayload(handshakeHash: Data) -> Data {
        Data("yap-hello-v1".utf8) + handshakeHash
    }
}

/// Host → joiner during the room check: whether the host's mic is live (so the Yap Chime and spoken
/// words can be heard) and what it has verified so far.
struct CollabRoomCheckSignal: Codable, Equatable, Sendable {
    var hostListening: Bool
    var verification: CollabRoomVerification
}

struct CollabHostDecision: Codable, Equatable, Sendable {
    var allowed: Bool
    var trusted: Bool
    var reason: String?
}

// Phase 2/3 placeholders: defined now so the wire enum stays stable.

struct CollabClockPing: Codable, Equatable, Sendable {
    var sequence: UInt32
    /// Sender's monotonic clock in nanoseconds.
    var t0: UInt64
}

struct CollabClockPong: Codable, Equatable, Sendable {
    var sequence: UInt32
    var t0: UInt64
    /// Receiver's monotonic clock when the ping arrived / when the pong left.
    var t1: UInt64
    var t2: UInt64
}

struct CollabAudioFrameHeader: Codable, Equatable, Sendable {
    var sequence: UInt32
    var captureHostTime: UInt64
    var sampleRate: Double
    var channelCount: UInt8
    var codec: String
}

struct CollabTelemetry: Codable, Equatable, Sendable {
    var level: Float
    var voiceActive: Bool
    var muted: Bool
}

struct CollabLiveCaption: Codable, Equatable, Sendable {
    var segmentId: String
    var speakerId: String
    var text: String
    var start: Double
    var end: Double
    var isFinal: Bool
}

struct CollabMergeRequest: Codable, Equatable, Sendable {
    var roomId: String
    var hostEpoch: UInt64
}

struct CollabCatchUpRequest: Codable, Equatable, Sendable {
    var roomId: String
    var fromSessionSeconds: Double
}

// MARK: - Nearby Ambient Presence & Self-Mute Messages

enum AmbientMuteScope: String, Codable, Equatable, CaseIterable, Sendable {
    case session
    case oneHour
    case today
    case always

    /// Resolves the concrete expiry date for this scope relative to `now`.
    func resolvedExpiry(requested: Date?, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch self {
        case .session, .always:
            return nil
        case .oneHour:
            let cap = now.addingTimeInterval(3600)
            if let requested, requested > now { return min(requested, cap) }
            return cap
        case .today:
            let nextDay = calendar.nextDate(
                after: now,
                matching: DateComponents(hour: 0, minute: 0, second: 0),
                matchingPolicy: .nextTime
            ) ?? now.addingTimeInterval(24 * 3600)
            if let requested, requested > now { return min(requested, nextDay) }
            return nextDay
        }
    }
}

/// One-way self-mute / recent-erase request sent from a nearby Yapper to an Ambient listener.
/// Strictly privacy-reducing: can only suppress or erase the sender's own voiceprint/VAD spans.
struct AmbientMuteRequest: Codable, Equatable, Sendable {
    static let maxEmbeddingDimensions = 512
    static let maxEraseLastSeconds: Double = 900.0 // 15 min hard cap
    static let maxPeerIdLength = 80

    var peerId: String
    var displayName: String
    var active: Bool
    var scope: AmbientMuteScope
    var expiresAt: Date?
    var voiceprintEmbedding: [Float]?
    var voiceprintDim: Int?
    var eraseLastSeconds: Double?

    init(
        peerId: String,
        displayName: String,
        active: Bool,
        scope: AmbientMuteScope = .session,
        expiresAt: Date? = nil,
        voiceprintEmbedding: [Float]? = nil,
        voiceprintDim: Int? = nil,
        eraseLastSeconds: Double? = nil
    ) {
        self.peerId = peerId
        self.displayName = displayName
        self.active = active
        self.scope = scope
        self.expiresAt = expiresAt
        self.voiceprintEmbedding = voiceprintEmbedding
        self.voiceprintDim = voiceprintDim
        self.eraseLastSeconds = eraseLastSeconds
    }

    /// Validates, caps, and normalizes an untrusted peer payload. Binds `peerId` to
    /// `authenticatedPeerId` (when supplied) so a peer can never spoof another peer's mute state.
    func sanitized(authenticatedPeerId: String? = nil, now: Date = Date()) -> AmbientMuteRequest? {
        let resolvedPeerId = (authenticatedPeerId ?? peerId).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedPeerId.isEmpty, resolvedPeerId.count <= Self.maxPeerIdLength else { return nil }

        let cleanName = CollabNames.sanitize(displayName)
        let finalName = cleanName.isEmpty ? "Nearby Mac" : cleanName

        var cleanEmbedding: [Float]? = nil
        var cleanDim: Int? = nil
        if let rawEmbedding = voiceprintEmbedding {
            guard !rawEmbedding.isEmpty,
                  rawEmbedding.count <= Self.maxEmbeddingDimensions,
                  rawEmbedding.allSatisfy(\.isFinite)
            else { return nil }
            if let declaredDim = voiceprintDim, declaredDim != rawEmbedding.count {
                return nil
            }
            let normalized = SpeakerVoiceprintStore.normalize(rawEmbedding)
            guard !normalized.isEmpty else { return nil }
            cleanEmbedding = normalized
            cleanDim = normalized.count
        } else if let declaredDim = voiceprintDim, declaredDim != 0 {
            return nil
        }

        var cleanErase: Double? = nil
        if let rawErase = eraseLastSeconds {
            guard rawErase.isFinite, rawErase >= 0 else { return nil }
            if rawErase > 0 {
                cleanErase = min(Self.maxEraseLastSeconds, rawErase)
            }
        }

        let resolvedExpiry = active ? scope.resolvedExpiry(requested: expiresAt, now: now) : nil
        return AmbientMuteRequest(
            peerId: resolvedPeerId,
            displayName: finalName,
            active: active,
            scope: scope,
            expiresAt: resolvedExpiry,
            voiceprintEmbedding: cleanEmbedding,
            voiceprintDim: cleanDim,
            eraseLastSeconds: cleanErase
        )
    }
}

/// Listener acknowledgment confirming active mute state and optional retroactive erase count.
struct AmbientMuteAck: Codable, Equatable, Sendable {
    var listenerPeerId: String
    var sessionToken: String
    var active: Bool
    var expiresAt: Date?
    var erasedSegmentsCount: Int?

    init(
        listenerPeerId: String,
        sessionToken: String,
        active: Bool,
        expiresAt: Date? = nil,
        erasedSegmentsCount: Int? = nil
    ) {
        self.listenerPeerId = listenerPeerId
        self.sessionToken = sessionToken
        self.active = active
        self.expiresAt = expiresAt
        self.erasedSegmentsCount = erasedSegmentsCount
    }
}

/// Real-time speech window fallback sent by a muted peer that has not enrolled a Voice ID yet.
struct AmbientVadSpan: Codable, Equatable, Sendable {
    static let maxDurationSeconds: Double = 60.0
    static let maxClockSkewWindowSeconds: Double = 900.0
    static let maxPeerIdLength = 80

    var peerId: String
    var startWallClock: Double
    var endWallClock: Double

    init(peerId: String, startWallClock: Double, endWallClock: Double) {
        self.peerId = peerId
        self.startWallClock = startWallClock
        self.endWallClock = endWallClock
    }

    /// Validates bounds, applies `clockOffsetSeconds` (`t_listener = t_peer + offset`), and binds
    /// `peerId` to the authenticated channel peer.
    func sanitized(
        authenticatedPeerId: String? = nil,
        clockOffsetSeconds: Double = 0,
        nowWallClock: Double = Date().timeIntervalSince1970
    ) -> AmbientVadSpan? {
        let resolvedPeerId = (authenticatedPeerId ?? peerId).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedPeerId.isEmpty, resolvedPeerId.count <= Self.maxPeerIdLength else { return nil }
        guard startWallClock.isFinite, endWallClock.isFinite, clockOffsetSeconds.isFinite else { return nil }
        guard endWallClock >= startWallClock else { return nil }
        let shiftedStart = startWallClock + clockOffsetSeconds
        let shiftedEnd = min(endWallClock + clockOffsetSeconds, shiftedStart + Self.maxDurationSeconds)
        guard abs(nowWallClock - shiftedEnd) <= Self.maxClockSkewWindowSeconds,
              abs(nowWallClock - shiftedStart) <= Self.maxClockSkewWindowSeconds + Self.maxDurationSeconds
        else { return nil }
        return AmbientVadSpan(peerId: resolvedPeerId, startWallClock: shiftedStart, endWallClock: shiftedEnd)
    }
}

/// Every encrypted control message. JSON-encoded inside `CollabFrameType.control` frames.
enum CollabMessage: Codable, Equatable, Sendable {
    case hello(CollabHello)
    case pairingCommit(commitment: Data)
    case pairingNonce(nonce: Data)
    case pairingReveal(nonce: Data)
    /// v2 room check status (replaces v1's joiner-side `pinVerify` / `pinResult`).
    case roomCheck(CollabRoomCheckSignal)
    case awaitingApproval
    case hostDecision(CollabHostDecision)
    case roster(SignedCollabRoster)
    case voiceprintRequest(VoiceprintSyncRequest)
    case voiceprintResponse(VoiceprintSyncResponse)
    case clockPing(CollabClockPing)
    case clockPong(CollabClockPong)
    case telemetry(CollabTelemetry)
    case caption(CollabLiveCaption)
    case mergeRequest(CollabMergeRequest)
    case catchUpRequest(CollabCatchUpRequest)
    case ambientMuteRequest(AmbientMuteRequest)
    case ambientMuteAck(AmbientMuteAck)
    case ambientVadSpan(AmbientVadSpan)
    case bye(reason: String?)
    /// Live room traffic (Phase 3).
    case room(CollabRoomMessage)

    var kind: String {
        switch self {
        case .hello: return "hello"
        case .pairingCommit: return "pairingCommit"
        case .pairingNonce: return "pairingNonce"
        case .pairingReveal: return "pairingReveal"
        case .roomCheck: return "roomCheck"
        case .awaitingApproval: return "awaitingApproval"
        case .hostDecision: return "hostDecision"
        case .roster: return "roster"
        case .voiceprintRequest: return "voiceprintRequest"
        case .voiceprintResponse: return "voiceprintResponse"
        case .clockPing: return "clockPing"
        case .clockPong: return "clockPong"
        case .telemetry: return "telemetry"
        case .caption: return "caption"
        case .mergeRequest: return "mergeRequest"
        case .catchUpRequest: return "catchUpRequest"
        case .ambientMuteRequest: return "ambientMuteRequest"
        case .ambientMuteAck: return "ambientMuteAck"
        case .ambientVadSpan: return "ambientVadSpan"
        case .bye: return "bye"
        case .room(let m): return "room.\(m.kind)"
        }
    }

    func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    static func decode(_ data: Data) throws -> CollabMessage {
        do {
            return try JSONDecoder().decode(CollabMessage.self, from: data)
        } catch {
            throw CollabError.malformedFrame
        }
    }
}

// MARK: - Signed Room Roster

enum CollabRole: String, Codable, Sendable {
    case host
    case standbyHost
    case peer
}

struct CollabRosterEntry: Codable, Equatable, Sendable {
    var deviceId: String
    var displayName: String
    var staticPublicKey: Data
    var signingPublicKey: Data
    var role: CollabRole
    /// The Bonjour name this Mac advertises while in the room (frozen for the room's lifetime), so
    /// members can dial the standby directly.
    var serviceToken: String? = nil
}

/// Who is in a room for one `hostEpoch`. Signed by the host so peers can trust each other during
/// standby failover and catch-up without re-pairing.
struct CollabRoster: Codable, Equatable, Sendable {
    var roomId: String
    var hostDeviceId: String
    var hostEpoch: UInt64
    var issuedAt: String
    var participants: [CollabRosterEntry]

    var host: CollabRosterEntry? { participants.first { $0.deviceId == hostDeviceId } }
}

/// Carries the exact signed bytes so verification never depends on re-encoding being canonical.
struct SignedCollabRoster: Codable, Equatable, Sendable {
    var payload: Data
    var signature: Data

    static func sign(_ roster: CollabRoster, with key: Curve25519.Signing.PrivateKey) throws -> SignedCollabRoster {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(roster)
        let signature = try key.signature(for: Data("yap-roster-v1".utf8) + payload)
        return SignedCollabRoster(payload: payload, signature: signature)
    }

    /// Verifies the signature against the roster's own host entry (and, when known, the host key the
    /// caller already pinned), then returns the roster.
    func verify(expectedHostSigningKey: Data? = nil) throws -> CollabRoster {
        guard let roster = try? JSONDecoder().decode(CollabRoster.self, from: payload),
              let host = roster.host, host.role == .host
        else { throw CollabError.signatureInvalid }
        if let expectedHostSigningKey, expectedHostSigningKey != host.signingPublicKey {
            throw CollabError.signatureInvalid
        }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: host.signingPublicKey),
              key.isValidSignature(signature, for: Data("yap-roster-v1".utf8) + payload)
        else { throw CollabError.signatureInvalid }
        return roster
    }
}

// MARK: - Transports

/// A reliable, ordered byte stream between two Macs. Implemented over `NWConnection` in the app and
/// in memory for deterministic tests.
protocol CollabTransport: AnyObject, Sendable {
    func send(_ data: Data) async throws
    /// The next chunk of bytes (any size). Throws `CollabError.closed` at end of stream.
    func receive() async throws -> Data
    /// Closes both directions; pending and future `receive()` calls fail.
    func close()
}

/// One direction of an in-memory pipe.
actor CollabByteMailbox {
    private var chunks: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false

    func push(_ data: Data) {
        guard !closed else { return }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            chunks.append(data)
        }
    }

    func pop() async throws -> Data {
        if !chunks.isEmpty { return chunks.removeFirst() }
        if closed { throw CollabError.closed }
        return try await withCheckedThrowingContinuation { continuation in
            if waiter != nil {
                // Only one reader is supported; fail the newcomer rather than strand the old one.
                continuation.resume(throwing: CollabError.unexpectedMessage("concurrent receive"))
            } else {
                waiter = continuation
            }
        }
    }

    func close() {
        closed = true
        waiter?.resume(throwing: CollabError.closed)
        waiter = nil
    }
}

/// Loopback transport for unit tests: no sockets, fully deterministic ordering.
final class InMemoryCollabTransport: CollabTransport, @unchecked Sendable {
    private let inbox: CollabByteMailbox
    private let outbox: CollabByteMailbox
    private let lock = NSLock()
    private var tamper: (@Sendable (Data) -> Data)?

    private init(inbox: CollabByteMailbox, outbox: CollabByteMailbox) {
        self.inbox = inbox
        self.outbox = outbox
    }

    static func makePair() -> (InMemoryCollabTransport, InMemoryCollabTransport) {
        let aToB = CollabByteMailbox()
        let bToA = CollabByteMailbox()
        return (
            InMemoryCollabTransport(inbox: bToA, outbox: aToB),
            InMemoryCollabTransport(inbox: aToB, outbox: bToA)
        )
    }

    /// Test hook: rewrites every outgoing chunk (e.g. flips a byte) before the peer sees it.
    func setOutboundTamper(_ transform: (@Sendable (Data) -> Data)?) {
        lock.lock()
        tamper = transform
        lock.unlock()
    }

    private func currentTamper() -> (@Sendable (Data) -> Data)? {
        lock.lock()
        defer { lock.unlock() }
        return tamper
    }

    func send(_ data: Data) async throws {
        let transform = currentTamper()
        await outbox.push(transform?(data) ?? data)
    }

    func receive() async throws -> Data {
        try await inbox.pop()
    }

    func close() {
        let (inbox, outbox) = (inbox, outbox)
        Task {
            await inbox.close()
            await outbox.close()
        }
    }
}

/// A thread-safe "first caller wins" flag for resuming a continuation exactly once.
final class CollabResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// `CollabTransport` over a plain TCP `NWConnection` (Noise provides the security, not TLS).
final class NWCollabConnection: CollabTransport, @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue

    init(connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "yap.collab.connection", qos: .userInitiated)) {
        self.connection = connection
        self.queue = queue
    }

    /// Plain TCP with no Nagle delay and keepalives; peer-to-peer (AWDL) only when asked for.
    static func parameters(peerToPeer: Bool) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 8
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = peerToPeer
        params.serviceClass = .responsiveData
        return params
    }

    /// Starts the connection and waits until it is ready (or fails).
    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = CollabResumeOnce()
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    guard once.claim() else { return }
                    connection.cancel()
                    continuation.resume(throwing: CollabDiscovery.isPolicyDenied(error)
                        ? CollabError.handshakeFailed("Local Network access is off for Yap")
                        : CollabError.handshakeFailed(error.localizedDescription))
                case .cancelled:
                    if once.claim() { continuation.resume(throwing: CollabError.closed) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if error != nil {
                    continuation.resume(throwing: CollabError.closed)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, _, _ in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    // An error, a finished stream, or an empty read all end the session.
                    continuation.resume(throwing: CollabError.closed)
                }
            }
        }
    }

    func close() {
        connection.cancel()
    }
}
