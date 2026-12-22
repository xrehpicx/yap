import CryptoKit
import Foundation

// Sealed iPhone Sync (E2EE v2): the envelope, its keys, and the replay window.
//
// This file exists twice, in YapCore for the iPhone and in yap-helper for the Mac, and the two
// must stay the same but for the prefix of the type below. A test on the Mac compares them, and
// both sides are held to the same golden vectors (`scripts/phone-sync-e2ee-vectors.mjs`).
//
//   root        SHA-256(bearer token): all a Mac keeps of the token, so both sides have it
//   keys        HKDF-SHA256(root, salt: domain, info: domain/<purpose> ‖ epoch)
//   record key  HKDF-SHA256(direction key, salt: the message's 16 random bytes, info: domain/record)
//   body        ChaCha20-Poly1305(record key, nonce: 0⁴ ‖ sequence, AAD: context)
//   header tag  HMAC-SHA256(direction's header key, context)
//   context     domain ‖ header fields ‖ method ‖ target ‖ salt of the request being answered
//
// The method, the path and the sizes stay readable on the network: the server decides how much
// it takes, and for how long, from them. Nothing else does, and the token is never sent.

enum YapPhoneSyncE2EE {
    static let version: UInt8 = 2
    /// Which generation of keys a pairing is on. A new pairing has a new token, so it is also 1.
    static let currentEpoch: UInt32 = 1
    static let domain = "yap.phone-sync.e2ee.v2"

    /// Every answer from a Mac that can do this carries `X-Yap-E2EE: 2`. It is a hint and no
    /// more: nothing depends on it until an answer sealed with the pairing's key has arrived.
    static let advertisementHeader = "X-Yap-E2EE"
    /// `Authorization: Yap-E2EE <Base64 header>` takes the place of `Bearer <token>`.
    static let scheme = "Yap-E2EE"
    /// Asked, sealed and empty, before anything else is: the answer proves the Mac holds the key
    /// and says what time it has and which `instance` it is. A Mac from before this answers 404.
    static let helloPath = "/v1/e2ee"

    static let maxSkewMilliseconds: UInt64 = 5 * 60 * 1000
    /// The most a sealed message may be. A full Studio Voice Isolation clip has to fit, both ways:
    /// 25 MiB of audio is 34,952,536 bytes of base64, over 32 MiB before anything is added. This is
    /// what `YapMacParityClient.maxAnswerBytes` allows as well. It opens nothing up: how much of a
    /// request a Mac reads is still decided route by route (`PhoneSyncEngine.contentsLimit`).
    static let maxEnvelopeBytes = 40 * 1024 * 1024
    static let saltBytes = 16
    static let tagBytes = 16

    enum Failure: Error, Equatable {
        case malformed
        case tooLarge
        case unsupportedVersion
        case wrongDirection
        case wrongEpoch
        case unknownKey
        /// The header or the body is not what the holder of the key sealed for this route.
        case notAuthentic
    }

    enum Direction: UInt8, Sendable {
        case toMac = 1
        case toPhone = 2

        fileprivate var name: String { self == .toMac ? "to-mac" : "to-phone" }
    }

    enum Kind: UInt8, Sendable {
        case message = 0
        /// The Mac did not look at the request: it was sealed for another run of Yap, or at
        /// another time. The header says which run this is and what time it has.
        case resync = 1
    }

    // MARK: Negotiation

    /// Whether the headers of an answer say the Mac takes v2: `2` in a comma-separated list.
    static func isAdvertised(in headers: [String: String]) -> Bool {
        guard let value = headers.first(where: { $0.key.caseInsensitiveCompare(advertisementHeader) == .orderedSame })?.value
        else { return false }
        return value.utf8.count <= 64
            && value.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == String(version) }
    }

    enum Route: Equatable, Sendable {
        /// Sealed, and nothing but a sealed answer is believed.
        case sealed
        /// Ask with a sealed hello. A Mac that turns out not to know it gets plaintext.
        case offer
        /// Exactly what Build 12 sends.
        case plaintext
    }

    /// `pinned`: this pairing has been sealed before, so it is never again anything else.
    static func route(pinned: Bool, advertised: Bool, requireEncryption: Bool = false) -> Route {
        if pinned || requireEncryption { return .sealed }
        return advertised ? .offer : .plaintext
    }

    // MARK: Keys

    /// What both sides work out from the pairing. Never prints any of it.
    struct Keys: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        /// Names the pairing on the wire. Says nothing about the token.
        let id: Data
        let epoch: UInt32
        private let root: SymmetricKey

        init(root: SymmetricKey, epoch: UInt32 = YapPhoneSyncE2EE.currentEpoch) {
            self.root = root
            self.epoch = epoch
            id = Self.derive(from: root, "key-id", epoch: epoch, bytes: 16).withUnsafeBytes { Data($0) }
        }

        /// From the bearer token, as an iPhone holds it.
        init(token: String) {
            self.init(root: SymmetricKey(data: SHA256.hash(data: Data(token.utf8))))
        }

        /// From the token's SHA-256 in hex, as a Mac holds it. Nil when it is not one.
        init?(tokenHash: String) {
            let digits = Array(tokenHash.utf8)
            guard digits.count == 64 else { return nil }
            var bytes = [UInt8]()
            bytes.reserveCapacity(32)
            defer { for index in bytes.indices { bytes[index] = 0 } }
            for index in stride(from: 0, to: 64, by: 2) {
                guard let high = Self.nibble(digits[index]), let low = Self.nibble(digits[index + 1]) else { return nil }
                bytes.append(high << 4 | low)
            }
            self.init(root: SymmetricKey(data: bytes))
        }

        fileprivate func header(_ direction: Direction) -> SymmetricKey {
            Self.derive(from: root, "header/\(direction.name)", epoch: epoch, bytes: 32)
        }

        fileprivate func record(_ direction: Direction, salt: Data) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: Self.derive(from: root, "body/\(direction.name)", epoch: epoch, bytes: 32),
                salt: salt, info: Data("\(domain)/record".utf8), outputByteCount: 32)
        }

        private static func derive(from root: SymmetricKey, _ purpose: String, epoch: UInt32, bytes: Int) -> SymmetricKey {
            var info = Data("\(domain)/\(purpose)".utf8)
            info.appendBigEndian(epoch)
            return HKDF<SHA256>.deriveKey(
                inputKeyMaterial: root, salt: Data(domain.utf8), info: info, outputByteCount: bytes)
        }

        private static func nibble(_ digit: UInt8) -> UInt8? {
            switch digit {
            case 0x30...0x39: return digit - 0x30
            case 0x61...0x66: return digit - 0x61 + 10
            default: return nil
            }
        }

        var description: String { "Keys(redacted)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    /// Compares every byte whatever the outcome.
    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: Header

    /// 104 bytes, big-endian: version, direction, kind, 0, epoch (4), key id (16), salt (16),
    /// instance (16), sequence (8), milliseconds since 1970 (8), then the HMAC-SHA256 tag (32).
    struct Header: Equatable, Sendable {
        static let fieldBytes = 72
        static let bytes = 104
        static let unknownInstance = Data(count: 16)

        var direction: Direction
        var kind = Kind.message
        var epoch: UInt32
        var keyID: Data
        /// Random for every message: its key comes from it, and the Mac takes it once.
        var salt: Data
        /// The run of Yap on the Mac this message is for, or from. Zeros when not known yet.
        var instance: Data
        var sequence: UInt64
        var timestamp: UInt64

        fileprivate var fields: Data {
            var data = Data([YapPhoneSyncE2EE.version, direction.rawValue, kind.rawValue, 0])
            data.appendBigEndian(epoch)
            data.append(keyID)
            data.append(salt)
            data.append(instance)
            data.appendBigEndian(sequence)
            data.appendBigEndian(timestamp)
            return data
        }

        /// Reads the fields without believing them: see `authenticate`.
        init(parsing raw: Data) throws {
            let bytes = [UInt8](raw)
            guard bytes.count == Self.bytes else { throw Failure.malformed }
            guard bytes[0] == YapPhoneSyncE2EE.version else { throw Failure.unsupportedVersion }
            guard let direction = Direction(rawValue: bytes[1]), let kind = Kind(rawValue: bytes[2]), bytes[3] == 0
            else { throw Failure.malformed }
            func number(_ range: Range<Int>) -> UInt64 { bytes[range].reduce(0) { $0 << 8 | UInt64($1) } }
            self.direction = direction
            self.kind = kind
            epoch = UInt32(number(4..<8))
            keyID = Data(bytes[8..<24])
            salt = Data(bytes[24..<40])
            instance = Data(bytes[40..<56])
            sequence = number(56..<64)
            timestamp = number(64..<72)
        }

        init(
            direction: Direction, kind: Kind = .message, keys: Keys, salt: Data = YapPhoneSyncE2EE.randomBytes(saltBytes),
            instance: Data, sequence: UInt64, timestamp: UInt64
        ) {
            self.direction = direction
            self.kind = kind
            epoch = keys.epoch
            keyID = keys.id
            self.salt = salt
            self.instance = instance
            self.sequence = sequence
            self.timestamp = timestamp
        }

        /// What `Authorization` holds.
        static func authorization(_ raw: Data) -> String { "\(scheme) \(raw.base64EncodedString())" }

        /// The header in an `Authorization` value. Nil when the value is of another scheme, and
        /// empty, which nothing accepts, when it is of this one and holds no header.
        static func raw(inAuthorization value: String?) -> Data? {
            guard let value else { return nil }
            let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let first = parts.first, first.caseInsensitiveCompare(scheme) == .orderedSame else { return nil }
            guard parts.count == 2, parts[1].utf8.count == (bytes + 2) / 3 * 4 else { return Data() }
            return Data(base64Encoded: String(parts[1])) ?? Data()
        }
    }

    static func randomBytes(_ count: Int) -> Data {
        // The system's generator is the cryptographic one on Apple platforms.
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    static func milliseconds(_ date: Date) -> UInt64 {
        let value = (date.timeIntervalSince1970 * 1000).rounded()
        return value > 0 && value < 9_007_199_254_740_992 ? UInt64(value) : 0
    }

    // MARK: Contents

    /// What is inside: the status of an answer (0 in a request), the headers and the body.
    ///
    ///   status (2) ‖ header count (2) ‖ { name length (2) ‖ name ‖ value length (2) ‖ value } ‖ body
    ///
    /// Names are lowercase and in order, so the same contents are always the same bytes.
    struct Frame: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        static let maxHeaders = 32
        static let maxNameBytes = 64
        static let maxValueBytes = 4096

        var status = 0
        var headers: [String: String] = [:]
        var body = Data()

        fileprivate func encoded() throws -> Data {
            guard (0...999).contains(status), headers.count <= Self.maxHeaders else { throw Failure.malformed }
            guard body.count <= maxEnvelopeBytes else { throw Failure.tooLarge }
            var data = Data()
            data.reserveCapacity(body.count + 512)
            data.appendBigEndian(UInt16(status))
            data.appendBigEndian(UInt16(headers.count))
            for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
                let (name, value) = (Array(name.utf8), Array(value.utf8))
                guard Self.isName(name), Self.isValue(value) else { throw Failure.malformed }
                data.appendBigEndian(UInt16(name.count))
                data.append(contentsOf: name)
                data.appendBigEndian(UInt16(value.count))
                data.append(contentsOf: value)
            }
            data.append(body)
            return data
        }

        init(status: Int = 0, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        fileprivate init(decoding data: Data) throws {
            var rest = data[...]
            func take(_ count: Int) throws -> Data {
                guard rest.count >= count else { throw Failure.malformed }
                defer { rest = rest.dropFirst(count) }
                return rest.prefix(count)
            }
            func number() throws -> Int { try take(2).reduce(0) { $0 << 8 | Int($1) } }
            status = try number()
            let count = try number()
            guard status <= 999, count <= Self.maxHeaders else { throw Failure.malformed }
            for _ in 0..<count {
                let name = Array(try take(try number()))
                let value = Array(try take(try number()))
                guard Self.isName(name), Self.isValue(value), let text = String(bytes: value, encoding: .utf8),
                      headers.updateValue(text, forKey: String(decoding: name, as: UTF8.self)) == nil
                else { throw Failure.malformed }
            }
            body = Data(rest)
        }

        private static func isName(_ bytes: [UInt8]) -> Bool {
            !bytes.isEmpty && bytes.count <= maxNameBytes
                && bytes.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
        }

        /// No line break, nor any other control character, can get into a header this way.
        private static func isValue(_ bytes: [UInt8]) -> Bool {
            bytes.count <= maxValueBytes && bytes.allSatisfy { $0 >= 0x20 && $0 != 0x7F }
        }

        var description: String { "Frame(status: \(status), \(body.count) bytes)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    // MARK: Sealing and opening

    /// What a message is about. An answer is also tied to the one request it answers, by that
    /// request's salt, so an answer to any other request, or to an earlier one, does not open.
    struct Context: Equatable, Sendable {
        var method: String
        /// The path with its query, as it is in the request line.
        var target: String
        var requestSalt = Data()

        fileprivate func bytes(_ header: Header) -> Data {
            var data = Data(domain.utf8)
            data.append(header.fields)
            for part in [Data(method.utf8), Data(target.utf8), requestSalt] {
                data.appendBigEndian(UInt32(part.count))
                data.append(part)
            }
            return data
        }
    }

    struct Envelope: Equatable, Sendable {
        /// Goes in `Authorization` with a request, and in front of `body` in an answer.
        var header: Data
        /// The encrypted contents and their 16-byte tag.
        var body: Data
    }

    static func seal(_ frame: Frame, header: Header, context: Context, keys: Keys) throws -> Envelope {
        guard header.keyID.count == 16, header.salt.count == saltBytes, header.instance.count == 16
        else { throw Failure.malformed }
        let plain = try frame.encoded()
        guard plain.count <= maxEnvelopeBytes - tagBytes - Header.bytes else { throw Failure.tooLarge }
        let bytes = context.bytes(header)
        let tag = HMAC<SHA256>.authenticationCode(for: bytes, using: keys.header(header.direction))
        let box = try ChaChaPoly.seal(
            plain, using: keys.record(header.direction, salt: header.salt), nonce: nonce(header), authenticating: bytes)
        // CryptoKit hands out a slice, whose first index is not 0.
        return Envelope(header: header.fields + Data(tag), body: Data(box.ciphertext) + box.tag)
    }

    /// Whether the holder of the key made this header for this route: all there is to go by
    /// before the body has arrived.
    static func authenticate(_ raw: Data, direction: Direction, context: Context, keys: Keys) throws -> Header {
        let header = try Header(parsing: raw)
        guard header.direction == direction else { throw Failure.wrongDirection }
        guard header.epoch == keys.epoch else { throw Failure.wrongEpoch }
        guard constantTimeEquals(header.keyID, keys.id) else { throw Failure.unknownKey }
        guard HMAC<SHA256>.isValidAuthenticationCode(
            raw.suffix(Header.bytes - Header.fieldBytes), authenticating: context.bytes(header),
            using: keys.header(direction))
        else { throw Failure.notAuthentic }
        return header
    }

    /// Says nothing about when the message was sealed, or whether it was seen before: for a
    /// request, ask a `ReplayWindow` next.
    static func open(
        _ envelope: Envelope, direction: Direction, context: Context, keys: Keys
    ) throws -> (header: Header, frame: Frame) {
        guard envelope.body.count <= maxEnvelopeBytes - Header.bytes else { throw Failure.tooLarge }
        guard envelope.body.count >= tagBytes else { throw Failure.malformed }
        let header = try authenticate(envelope.header, direction: direction, context: context, keys: keys)
        guard let box = try? ChaChaPoly.SealedBox(
            nonce: nonce(header), ciphertext: envelope.body.dropLast(tagBytes), tag: envelope.body.suffix(tagBytes)),
            let plain = try? ChaChaPoly.open(
                box, using: keys.record(direction, salt: header.salt), authenticating: context.bytes(header))
        else { throw Failure.notAuthentic }
        return (header, try Frame(decoding: plain))
    }

    /// Splits an answer's bytes into its header and its body.
    static func envelope(inAnswer data: Data) throws -> Envelope {
        guard data.count <= maxEnvelopeBytes else { throw Failure.tooLarge }
        guard data.count >= Header.bytes + tagBytes else { throw Failure.malformed }
        return Envelope(header: Data(data.prefix(Header.bytes)), body: Data(data.dropFirst(Header.bytes)))
    }

    private static func nonce(_ header: Header) throws -> ChaChaPoly.Nonce {
        var data = Data(count: 4)
        data.appendBigEndian(header.sequence)
        return try ChaChaPoly.Nonce(data: data)
    }

    // MARK: Replay

    /// Takes each message once, and only near the time it was sealed. Any thread.
    ///
    /// It remembers a bounded number of messages for each pairing. When there are more, the
    /// oldest are forgotten together with every message as old as they are, so one that was
    /// taken is never taken again. What it remembers goes when Yap quits, and so does `instance`,
    /// which every message names: one sealed for an earlier run is not for this one.
    ///
    /// Only for messages that opened: what a stranger sends must never take up room here.
    final class ReplayWindow: @unchecked Sendable {
        enum Verdict: Equatable, Sendable {
            case accepted
            case replayed
            /// Sealed for another run of Yap, or too long ago, or too far ahead.
            case stale
        }

        private struct Seen {
            var salts: [Data: UInt64] = [:]
            /// Nothing sealed at this time or before is taken.
            var floor: UInt64 = 0
        }

        private let lock = NSLock()
        private let capacity: Int
        private let maxKeys: Int
        private var seen: [Data: Seen] = [:]
        private var current = YapPhoneSyncE2EE.randomBytes(16)

        init(capacity: Int = 4096, maxKeys: Int = 64) {
            self.capacity = max(1, capacity)
            self.maxKeys = max(1, maxKeys)
        }

        var instance: Data {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        /// How many messages are remembered for one pairing.
        func count(keyID: Data) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return seen[keyID]?.salts.count ?? 0
        }

        func contains(_ header: Header) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return header.instance == current && seen[header.keyID]?.salts[header.salt] != nil
        }

        func admit(_ header: Header, now: UInt64) -> Verdict {
            lock.lock()
            defer { lock.unlock() }
            guard header.instance == current else { return .stale }
            var mine = seen[header.keyID] ?? Seen()
            guard mine.salts[header.salt] == nil else { return .replayed }
            if mine.floor > now, mine.floor - now > maxSkewMilliseconds {
                // This clock went back past what has been forgotten. Start over as another
                // instance, so nothing taken until now is ever taken again.
                restart()
                return .stale
            }
            let distance = header.timestamp > now ? header.timestamp - now : now - header.timestamp
            guard distance <= maxSkewMilliseconds, header.timestamp > mine.floor else { return .stale }
            if seen[header.keyID] == nil, seen.count >= maxKeys {
                restart()
                return .stale
            }
            if mine.salts.count >= capacity {
                // A quarter at a time, so a full window is not sorted again for every message.
                let times = mine.salts.values.sorted()
                let floor = times[(times.count - 1) / 4]
                mine.floor = floor
                mine.salts = mine.salts.filter { $0.value > floor }
                guard header.timestamp > floor else {
                    seen[header.keyID] = mine
                    return .stale
                }
            }
            mine.salts[header.salt] = header.timestamp
            seen[header.keyID] = mine
            return .accepted
        }

        private func restart() {
            seen = [:]
            current = YapPhoneSyncE2EE.randomBytes(16)
        }
    }
}

private extension Data {
    mutating func appendBigEndian<Number: FixedWidthInteger>(_ number: Number) {
        Swift.withUnsafeBytes(of: number.bigEndian) { append(contentsOf: $0) }
    }
}
