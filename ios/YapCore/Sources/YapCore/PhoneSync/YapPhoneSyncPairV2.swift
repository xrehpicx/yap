import CommonCrypto
import CryptoKit
import Foundation

// Pairing v2: how an iPhone and a Mac that know nothing of each other but a six-digit code agree
// on a token, with whoever is in between learning neither.
//
// This file exists twice, in YapCore for the iPhone and in yap-helper for the Mac, and the two
// must stay the same but for the prefix of the types below. A test on the Mac compares them.
//
//   1  iPhone → Mac   /v1/pair/challenge   ephemeral key, nonce, commitment to a second nonce
//      Mac → iPhone                        ephemeral key, nonce, its own lasting key, id, macProof
//   2  iPhone checks macProof. Wrong: it stops, having sent nothing that is secret.
//   3  iPhone → Mac   /v1/pair/finish      clientProof, and sealed: who it is, the second nonce
//      both show the match code, and a person says on both that it is the same
//      Mac → iPhone                        sealed: the token, and where this Mac is
//
//   transcript  domain ‖ everything in the two messages of step 1
//   secret      X25519(ephemeral, ephemeral) ‖ X25519(iPhone's ephemeral, Mac's lasting key)
//   pair key    PBKDF2-SHA256(secret ‖ PIN, salt: SHA256(transcript))
//   match code  HKDF(secret, salt: SHA256(transcript), info: label ‖ second nonce) mod 10,000
//
// Why the match code: the Mac proves it knows the PIN to anyone who asks, so somebody nearby can
// ask and try all million PINs against the answer at home. With the PIN they could stand in the
// middle, and then the two match codes differ. Why the commitment: without it they could try
// keys until the codes agree. The iPhone fixes the second nonce before it hears from the Mac and
// shows it only once nothing can be changed any more, so there is one try, at 1 in 10,000.

enum YapPhoneSyncPairV2 {
    static let domain = "yap.phone-sync.pair.v2"
    static let challengePath = "/v1/pair/challenge"
    static let finishPath = "/v1/pair/finish"
    static let nonceBytes = 32
    static let keyBytes = 32
    static let maxMacIDBytes = 256
    /// Slow on purpose: about a tenth of a second for whoever has the PIN.
    static let iterations: UInt32 = 200_000

    typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey
    typealias PublicKey = Curve25519.KeyAgreement.PublicKey

    enum Failure: Error, Equatable {
        case malformed
        /// The other side does not know the PIN, or is not who it says.
        case notAuthentic
    }

    // MARK: On the wire

    struct ChallengeRequest: Codable, Equatable, Sendable {
        var clientEphemeralPubKey: Data
        var clientNonce: Data
        /// Of the nonce that `Introduction` reveals.
        var clientCommitment: Data
    }

    struct ChallengeResponse: Codable, Equatable, Sendable {
        var macEphemeralPubKey: Data
        var macNonce: Data
        /// The Mac's lasting key, the same for every iPhone.
        var macE2EEPubKey: Data
        var macId: String
        var macProof: Data
    }

    struct FinishRequest: Codable, Equatable, Sendable {
        /// Which challenge this finishes.
        var macNonce: Data
        var clientProof: Data
        /// An `Introduction`.
        var sealed: Data
    }

    struct FinishResponse: Codable, Equatable, Sendable {
        /// The token and all that comes with it.
        var sealed: Data
    }

    /// Who the iPhone is. Only ever sent sealed.
    struct Introduction: Codable, Equatable, Sendable {
        var deviceId: String
        var deviceName: String
        var phoneE2EEPubKey: Data
        /// What `clientCommitment` was a commitment to.
        var clientReveal: Data
    }

    // MARK: Keys

    /// What both sides have after step 1. Never prints any of it.
    fileprivate struct Secrets: Sendable, CustomStringConvertible, CustomReflectable {
        let transcript: Data
        let secret: SymmetricKey
        let pairKey: SymmetricKey

        init(shared: SharedSecret, lasting: SharedSecret, pin: String, transcript: Data) throws {
            var secret = Data()
            for part in [shared, lasting] {
                let bytes = part.withUnsafeBytes { Data($0) }
                // What a key made to agree on nothing gives.
                guard bytes.contains(where: { $0 != 0 }) else { throw Failure.notAuthentic }
                secret.append(bytes)
            }
            self.transcript = transcript
            self.secret = SymmetricKey(data: secret)
            pairKey = try Self.stretch(secret + Data(pin.utf8), salt: Data(SHA256.hash(data: transcript)))
        }

        private static func stretch(_ password: Data, salt: Data) throws -> SymmetricKey {
            var key = [UInt8](repeating: 0, count: keyBytes)
            let status = password.withUnsafeBytes { password in
                salt.withUnsafeBytes { salt in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        password.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                        salt.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &key, key.count)
                }
            }
            guard status == kCCSuccess else { throw Failure.malformed }
            return SymmetricKey(data: key)
        }

        func proof(_ label: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8) + transcript, using: pairKey))
        }

        func isProof(_ proof: Data, _ label: String) -> Bool {
            HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data(label.utf8) + transcript, using: pairKey)
        }

        /// A key for one message each way. `extra` is only there for the Mac's answer, which
        /// takes the iPhone's lasting key to open as well.
        private func messageKey(_ purpose: String, extra: SharedSecret?) -> SymmetricKey {
            var material = pairKey.withUnsafeBytes { Data($0) }
            extra?.withUnsafeBytes { material.append(contentsOf: $0) }
            return HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: material), salt: Data(SHA256.hash(data: transcript)),
                info: Data("\(domain)/\(purpose)".utf8), outputByteCount: keyBytes)
        }

        func seal(_ plain: Data, _ purpose: String, extra: SharedSecret? = nil) throws -> Data {
            try ChaChaPoly.seal(plain, using: messageKey(purpose, extra: extra), authenticating: transcript).combined
        }

        func open(_ sealed: Data, _ purpose: String, extra: SharedSecret? = nil) throws -> Data {
            guard let box = try? ChaChaPoly.SealedBox(combined: sealed),
                  let plain = try? ChaChaPoly.open(
                    box, using: messageKey(purpose, extra: extra), authenticating: transcript)
            else { throw Failure.notAuthentic }
            return plain
        }

        func matchCode(reveal: Data) -> String {
            let bytes = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: secret, salt: Data(SHA256.hash(data: transcript)),
                info: Data(matchLabel.utf8) + reveal, outputByteCount: 8
            ).withUnsafeBytes { Data($0) }
            let number = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 10_000
            return String(format: "%04d", Int(number))
        }

        var description: String { "Secrets(redacted)" }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    private static let macLabel = "yap-pair-v2-mac"
    private static let clientLabel = "yap-pair-v2-client"
    private static let matchLabel = "yap-pair-v2-sas"

    private static func commitment(to reveal: Data) -> Data {
        Data(SHA256.hash(data: Data("\(domain)/commit".utf8) + reveal))
    }

    /// Every part with its length in front, so no two exchanges are written the same way.
    private static func transcript(_ request: ChallengeRequest, _ response: ChallengeResponse) -> Data {
        var data = Data(domain.utf8)
        for part in [
            request.clientEphemeralPubKey, request.clientNonce, request.clientCommitment,
            response.macEphemeralPubKey, response.macNonce, response.macE2EEPubKey, Data(response.macId.utf8)
        ] {
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(part)
        }
        return data
    }

    private static func publicKey(_ raw: Data) throws -> PublicKey {
        guard raw.count == keyBytes, let key = try? PublicKey(rawRepresentation: raw) else { throw Failure.malformed }
        return key
    }

    private static func agree(_ mine: PrivateKey, _ theirs: PublicKey) throws -> SharedSecret {
        guard let shared = try? mine.sharedSecretFromKeyAgreement(with: theirs) else { throw Failure.notAuthentic }
        return shared
    }

    // MARK: The iPhone

    /// The iPhone, before the Mac has answered.
    struct Phone: Sendable {
        let request: ChallengeRequest
        private let ephemeral: PrivateKey
        private let reveal: Data
        private let lasting: PrivateKey

        /// `lasting` is the iPhone's own key, the same for every Mac.
        init(lasting: PrivateKey) {
            self.lasting = lasting
            ephemeral = PrivateKey()
            reveal = YapPhoneSyncE2EE.randomBytes(nonceBytes)
            request = ChallengeRequest(
                clientEphemeralPubKey: ephemeral.publicKey.rawRepresentation,
                clientNonce: YapPhoneSyncE2EE.randomBytes(nonceBytes), clientCommitment: commitment(to: reveal))
        }

        /// Throws unless whoever answered knows the PIN and holds the key it names.
        func verify(_ response: ChallengeResponse, pin: String) throws -> VerifiedMac {
            guard response.macNonce.count == nonceBytes, response.macId.utf8.count <= maxMacIDBytes
            else { throw Failure.malformed }
            let macEphemeral = try publicKey(response.macEphemeralPubKey)
            let macLasting = try publicKey(response.macE2EEPubKey)
            let secrets = try Secrets(
                shared: agree(ephemeral, macEphemeral), lasting: agree(ephemeral, macLasting), pin: pin,
                transcript: transcript(request, response))
            guard secrets.isProof(response.macProof, macLabel) else { throw Failure.notAuthentic }
            return VerifiedMac(
                macId: response.macId, macE2EEPubKey: response.macE2EEPubKey,
                matchCode: secrets.matchCode(reveal: reveal), macNonce: response.macNonce, reveal: reveal,
                lasting: lasting, macLasting: macLasting, secrets: secrets)
        }
    }

    /// The Mac, once it has shown that it knows the PIN.
    struct VerifiedMac: Sendable {
        let macId: String
        let macE2EEPubKey: Data
        /// The Mac shows the same four digits, unless somebody is in between.
        let matchCode: String
        fileprivate let macNonce: Data
        fileprivate let reveal: Data
        fileprivate let lasting: PrivateKey
        fileprivate let macLasting: PublicKey
        fileprivate let secrets: Secrets

        func finish(deviceId: String, deviceName: String) throws -> FinishRequest {
            let introduction = Introduction(
                deviceId: deviceId, deviceName: deviceName,
                phoneE2EEPubKey: lasting.publicKey.rawRepresentation, clientReveal: reveal)
            return FinishRequest(
                macNonce: macNonce, clientProof: secrets.proof(clientLabel),
                sealed: try secrets.seal(JSONEncoder().encode(introduction), "to-mac"))
        }

        func open(_ response: FinishResponse) throws -> Data {
            try secrets.open(response.sealed, "to-phone", extra: agree(lasting, macLasting))
        }
    }

    // MARK: The Mac

    /// One iPhone's try, on the Mac, between its two requests.
    struct MacSession: Sendable {
        let response: ChallengeResponse
        private let commitment: Data
        private let lasting: PrivateKey
        private let secrets: Secrets

        /// `lasting` is this Mac's own key.
        init(answering request: ChallengeRequest, pin: String, macId: String, lasting: PrivateKey) throws {
            guard request.clientNonce.count == nonceBytes, request.clientCommitment.count == SHA256.byteCount
            else { throw Failure.malformed }
            let client = try publicKey(request.clientEphemeralPubKey)
            let ephemeral = PrivateKey()
            var response = ChallengeResponse(
                macEphemeralPubKey: ephemeral.publicKey.rawRepresentation,
                macNonce: YapPhoneSyncE2EE.randomBytes(nonceBytes),
                macE2EEPubKey: lasting.publicKey.rawRepresentation, macId: macId, macProof: Data())
            secrets = try Secrets(
                shared: agree(ephemeral, client), lasting: agree(lasting, client), pin: pin,
                transcript: transcript(request, response))
            response.macProof = secrets.proof(macLabel)
            self.response = response
            self.lasting = lasting
            commitment = request.clientCommitment
        }

        /// Throws unless the iPhone knows the PIN and reveals what it had committed to.
        func verify(_ request: FinishRequest) throws -> VerifiedPhone {
            guard secrets.isProof(request.clientProof, clientLabel) else { throw Failure.notAuthentic }
            guard let introduction = try? JSONDecoder().decode(
                Introduction.self, from: secrets.open(request.sealed, "to-mac")),
                introduction.clientReveal.count == nonceBytes,
                YapPhoneSyncE2EE.constantTimeEquals(
                    YapPhoneSyncPairV2.commitment(to: introduction.clientReveal), commitment)
            else { throw Failure.notAuthentic }
            return VerifiedPhone(
                introduction: introduction, matchCode: secrets.matchCode(reveal: introduction.clientReveal),
                shared: try agree(lasting, publicKey(introduction.phoneE2EEPubKey)), secrets: secrets)
        }
    }

    /// The iPhone, once it has shown that it knows the PIN.
    struct VerifiedPhone: Sendable {
        let introduction: Introduction
        /// The iPhone shows the same four digits, unless somebody is in between.
        let matchCode: String
        fileprivate let shared: SharedSecret
        fileprivate let secrets: Secrets

        func seal(_ answer: Data) throws -> FinishResponse {
            FinishResponse(sealed: try secrets.seal(answer, "to-phone", extra: shared))
        }
    }
}
