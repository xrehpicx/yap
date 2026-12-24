import CryptoKit
import Foundation
#if canImport(YapCore)
import YapCore
#endif

// The Noise Protocol Framework, revision 34, for one pattern: XX, over X25519, ChaCha20-Poly1305 and
// SHA-256, with secrets that both sides have already mixed in where a "psk" modifier says.
//
//   -> psk, e
//   <- e, ee, s, es
//   -> s, se
//
// Chats talks `Noise_XXpsk0_…`: without the secret of the two, not even the first message can be opened.
// Plain XX is for two who are not contacts yet, and nothing listens for it so far.

/// ChaCha20-Poly1305 with a number that goes up.
struct YapMeshNoiseCipher: YapperSecret {
    private var key: SymmetricKey?
    private(set) var count: UInt64 = 0

    init(key: Data? = nil) { self.key = key.map { SymmetricKey(data: $0) } }

    private static func nonce(_ count: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: count.littleEndian) { bytes.append(contentsOf: $0) }
        // Twelve bytes always are one.
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    mutating func seal(_ plain: Data, _ associated: Data = Data()) throws -> Data {
        guard let key else { return plain }
        // The last number is for `rekey`.
        guard count < .max else { throw YapMesh.Failure.closed }
        let box = try ChaChaPoly.seal(plain, using: key, nonce: Self.nonce(count), authenticating: associated)
        count += 1
        return box.ciphertext.bytes + box.tag
    }

    mutating func open(_ sealed: Data, _ associated: Data = Data()) throws -> Data {
        guard let key else { return sealed }
        guard count < .max, sealed.count >= 16 else { throw YapMesh.Failure.notAuthentic }
        guard let box = try? ChaChaPoly.SealedBox(
            nonce: Self.nonce(count), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: associated)
        else { throw YapMesh.Failure.notAuthentic }
        count += 1
        return plain
    }

    /// Another key made from this one, which cannot be worked back.
    mutating func rekey() throws {
        guard let key else { return }
        let box = try ChaChaPoly.seal(Data(count: 32), using: key, nonce: Self.nonce(.max))
        self.key = SymmetricKey(data: box.ciphertext)
    }
}

/// One handshake. Used by one side, on one thread at a time.
final class YapMeshNoise {
    enum Role: Sendable { case initiator, responder }

    static let linkPrologue = Data("\(YapMesh.domain)/link".utf8)
    static let pairPrologue = Data("\(YapMesh.domain)/pair".utf8)

    private let role: Role
    /// By the number in "psk0" and so on.
    private let secrets: [Int: Data]
    private let staticPublic: Data
    private let agree: (Data) throws -> Data
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private var remoteEphemeral = Data()
    private(set) var remoteStatic = Data()
    private var chain: Data
    /// Unique to this handshake, and the same on both sides.
    private(set) var hash: Data
    private var cipher = YapMeshNoiseCipher()
    /// How many of the three messages there have been.
    private(set) var step = 0

    var isFinished: Bool { step == 3 }
    private var isMyTurn: Bool { step < 3 && (step % 2 == 0) == (role == .initiator) }

    /// - Parameters:
    ///   - agree: X25519 with the private half of `staticPublic`, wherever that is kept.
    ///   - ephemeral: another one only in a test.
    init(
        _ role: Role, secrets: [Int: Data] = [:], prologue: Data, staticPublic: Data, agree: @escaping (Data) throws -> Data,
        ephemeral: Curve25519.KeyAgreement.PrivateKey = .init()
    ) {
        self.role = role
        self.secrets = secrets
        self.staticPublic = staticPublic
        self.agree = agree
        self.ephemeral = ephemeral
        let modifiers = secrets.keys.sorted().map { "psk\($0)" }.joined(separator: "+")
        let name = Data("Noise_XX\(modifiers)_25519_ChaChaPoly_SHA256".utf8)
        hash = name.count <= 32 ? name + Data(count: 32 - name.count) : Data(SHA256.hash(data: name))
        chain = hash
        mixHash(prologue)
    }

    /// The first thing that is sent, which is not a secret.
    var ephemeralPublic: Data { ephemeral.publicKey.rawRepresentation }

    // MARK: The symmetric state

    private func mixHash(_ data: Data) { hash = Data(SHA256.hash(data: hash + data)) }

    private static func derive(_ chain: Data, _ input: Data, _ count: Int) -> [Data] {
        let key = SymmetricKey(data: YapMesh.mac(SymmetricKey(data: chain), input))
        var parts: [Data] = []
        for index in 1...count { parts.append(YapMesh.mac(key, (parts.last ?? Data()) + Data([UInt8(index)]))) }
        return parts
    }

    private func mixKey(_ input: Data) {
        let parts = Self.derive(chain, input, 2)
        chain = parts[0]
        cipher = YapMeshNoiseCipher(key: parts[1])
    }

    private func mixSecret(_ number: Int) {
        guard let secret = secrets[number] else { return }
        let parts = Self.derive(chain, secret, 3)
        chain = parts[0]
        mixHash(parts[1])
        cipher = YapMeshNoiseCipher(key: parts[2])
    }

    private func seal(_ plain: Data) throws -> Data {
        let sealed = try cipher.seal(plain, hash)
        mixHash(sealed)
        return sealed
    }

    private func open(_ sealed: Data) throws -> Data {
        let plain = try cipher.open(sealed, hash)
        mixHash(sealed)
        return plain
    }

    private func mixEphemeral(_ key: Data) {
        mixHash(key)
        if !secrets.isEmpty { mixKey(key) }
    }

    // MARK: Messages

    func write(_ payload: Data) throws -> Data {
        guard isMyTurn else { throw YapMesh.Failure.malformed }
        var message = Data()
        if step == 0 { mixSecret(0) }
        if step < 2 {
            message += ephemeralPublic
            mixEphemeral(ephemeralPublic)
        }
        if step == 1 { mixKey(try YapMesh.agree(ephemeral, remoteEphemeral)) }
        if step > 0 {
            message += try seal(staticPublic)
            // `es` for the responder, `se` for the initiator: one's own long-lived key either way.
            mixKey(try agree(remoteEphemeral))
        }
        mixSecret(step + 1)
        message += try seal(payload)
        step += 1
        return message
    }

    /// The payload. A handshake that threw is over.
    func read(_ message: Data) throws -> Data {
        guard step < 3, !isMyTurn else { throw YapMesh.Failure.malformed }
        var reader = YapMeshReader(message)
        if step == 0 { mixSecret(0) }
        if step < 2 {
            remoteEphemeral = try reader.take(32)
            mixEphemeral(remoteEphemeral)
        }
        if step == 1 { mixKey(try YapMesh.agree(ephemeral, remoteEphemeral)) }
        if step > 0 {
            remoteStatic = try open(try reader.take(48))
            mixKey(try YapMesh.agree(ephemeral, remoteStatic))
        }
        mixSecret(step + 1)
        let payload = try open(reader.remaining())
        step += 1
        return payload
    }

    /// The keys of the link: what this side sends with, and what it receives with.
    func split() throws -> (send: YapMeshNoiseCipher, receive: YapMeshNoiseCipher) {
        guard isFinished else { throw YapMesh.Failure.malformed }
        let parts = Self.derive(chain, Data(), 2)
        let first = YapMeshNoiseCipher(key: parts[0]), second = YapMeshNoiseCipher(key: parts[1])
        return role == .initiator ? (first, second) : (second, first)
    }
}
