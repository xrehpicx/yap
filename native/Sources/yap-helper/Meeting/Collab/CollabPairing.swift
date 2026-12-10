import CryptoKit
import Foundation

// MARK: - Watchdog

/// Fires `action` once after `seconds` unless cancelled first. Used to bound socket waits: the
/// action closes the transport, which fails whatever receive is pending.
final class CollabWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var cancelled = false

    init(after seconds: TimeInterval, action: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.markFired() else { return }
            action()
        }
    }

    private func markFired() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        fired = true
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var didFire: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}

// MARK: - Secure Channel

/// A Noise-encrypted, framed channel over any `CollabTransport`. One reader at a time; sends are
/// serialized so nonces always leave in order.
actor CollabSecureChannel {
    nonisolated let role: NoiseXXSession.Role
    nonisolated let handshakeHash: Data
    nonisolated let remoteStaticPublicKey: Data
    nonisolated let transport: CollabTransport
    private let session: NoiseXXSession
    private var reader: CollabFrameReader
    private var sendTail: Task<Void, Error>?
    private var isClosed = false

    private init(role: NoiseXXSession.Role, transport: CollabTransport, session: NoiseXXSession, reader: CollabFrameReader) {
        self.role = role
        self.transport = transport
        self.session = session
        self.reader = reader
        self.handshakeHash = session.handshakeHash
        self.remoteStaticPublicKey = session.remoteStaticPublicKey ?? Data()
    }

    /// Runs the Noise XX handshake. Drops the transport on any failure or after `timeout`.
    static func establish(
        role: NoiseXXSession.Role,
        transport: CollabTransport,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        timeout: TimeInterval = CollabProtocolConstants.handshakeTimeout
    ) async throws -> CollabSecureChannel {
        let watchdog = CollabWatchdog(after: timeout) { transport.close() }
        defer { watchdog.cancel() }
        let session = NoiseXXSession(role: role, staticKey: staticKey)
        var reader = CollabFrameReader(maxPayload: CollabProtocolConstants.maxHandshakeMessage)
        do {
            while !session.isHandshakeComplete {
                if session.isWriteTurn {
                    let message = try session.writeHandshakeMessage()
                    let frame = CollabFrame(type: CollabFrameType.handshake.rawValue, flags: 0, payload: message)
                    try await transport.send(frame.encoded())
                } else {
                    var frame = try reader.nextFrame()
                    while frame == nil {
                        reader.append(try await transport.receive())
                        frame = try reader.nextFrame()
                    }
                    guard let frame, frame.type == CollabFrameType.handshake.rawValue else {
                        throw CollabError.handshakeFailed("expected a handshake frame")
                    }
                    _ = try session.readHandshakeMessage(frame.payload)
                }
            }
        } catch {
            transport.close()
            if watchdog.didFire { throw CollabError.timeout }
            throw error
        }
        reader.maxPayload = CollabProtocolConstants.maxFramePayload
        return CollabSecureChannel(role: role, transport: transport, session: session, reader: reader)
    }

    func send(_ message: CollabMessage) async throws {
        try await sendFrame(type: .control, payload: try message.encoded())
    }

    func sendFrame(type: CollabFrameType, flags: UInt8 = 0, payload: Data) async throws {
        guard !isClosed else { throw CollabError.closed }
        // Encrypt synchronously so nonce order matches call order, then chain the socket writes.
        let bytes = try session.encryptFrame(type: type.rawValue, flags: flags, payload: payload)
        let previous = sendTail
        let transport = transport
        let task = Task {
            _ = await previous?.result
            try await transport.send(bytes)
        }
        sendTail = task
        try await task.value
    }

    /// Next decrypted frame. Authentication failures and oversized frames close the channel.
    func receiveFrame(timeout: TimeInterval? = nil) async throws -> (type: UInt8, flags: UInt8, payload: Data) {
        guard !isClosed else { throw CollabError.closed }
        let transport = transport
        let watchdog = timeout.map { CollabWatchdog(after: $0) { transport.close() } }
        defer { watchdog?.cancel() }
        do {
            while true {
                if let frame = try reader.nextFrame() {
                    let plaintext = try session.decryptFrame(frame)
                    return (frame.type, frame.flags, plaintext)
                }
                reader.append(try await transport.receive())
            }
        } catch {
            close()
            if watchdog?.didFire == true { throw CollabError.timeout }
            throw error
        }
    }

    func receiveMessage(timeout: TimeInterval? = nil) async throws -> CollabMessage {
        let frame = try await receiveFrame(timeout: timeout)
        guard frame.type == CollabFrameType.control.rawValue else {
            throw CollabError.unexpectedMessage("binary frame \(frame.type)")
        }
        return try CollabMessage.decode(frame.payload)
    }

    /// Tightens (or raises, up to `maxFramePayload`) the frame reader cap for this channel.
    func setMaxPayload(_ cap: Int) {
        reader.maxPayload = min(CollabProtocolConstants.maxFramePayload, max(64, cap))
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        transport.close()
    }
}

// MARK: - Hello

/// A peer as proven by this connection: the Noise static key it holds and the signing key that
/// signed this channel's handshake hash.
struct CollabPeerInfo: Equatable, Sendable {
    var deviceId: String
    var displayName: String
    var appVersion: String
    var intent: CollabIntent
    var staticPublicKey: Data
    var signingPublicKey: Data

    var fingerprint: String { CollabStorage.fingerprint(staticPublicKey) }
    /// Key for attempt limiting: the proven static key, not a claimed id.
    var limiterKey: String { staticPublicKey.map { String(format: "%02x", $0) }.joined() }
}

extension CollabSecureChannel {
    static let helloTimeout: TimeInterval = 10

    /// Both sides send their hello, then validate the other's.
    func exchangeHello(
        identity: CollabIdentity,
        displayName: String,
        intent: CollabIntent,
        appVersion: String
    ) async throws -> CollabPeerInfo {
        let signature = try identity.signingKey.signature(for: CollabHello.signedPayload(handshakeHash: handshakeHash))
        let hello = CollabHello(
            protocolVersion: CollabProtocolConstants.version,
            deviceId: identity.deviceId,
            displayName: CollabNames.sanitize(displayName),
            appVersion: appVersion,
            intent: intent,
            signingPublicKey: identity.signingPublicKey,
            channelSignature: signature)
        try await send(.hello(hello))
        let message = try await receiveMessage(timeout: Self.helloTimeout)
        guard case .hello(let remote) = message else {
            close()
            throw CollabError.unexpectedMessage(message.kind)
        }
        do {
            return try Self.validate(remote, handshakeHash: handshakeHash, remoteStatic: remoteStaticPublicKey, localDeviceId: identity.deviceId)
        } catch {
            close()
            throw error
        }
    }

    nonisolated static func validate(
        _ hello: CollabHello, handshakeHash: Data, remoteStatic: Data, localDeviceId: String
    ) throws -> CollabPeerInfo {
        guard hello.protocolVersion == CollabProtocolConstants.version else {
            throw CollabError.unsupportedVersion(hello.protocolVersion)
        }
        let deviceId = hello.deviceId.lowercased()
        guard CollabStorage.isUUID(deviceId) else { throw CollabError.invalidHello("device id") }
        guard deviceId != localDeviceId.lowercased() else { throw CollabError.invalidHello("this Mac") }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: hello.signingPublicKey),
              key.isValidSignature(hello.channelSignature, for: CollabHello.signedPayload(handshakeHash: handshakeHash))
        else { throw CollabError.signatureInvalid }
        let name = CollabNames.sanitize(hello.displayName)
        return CollabPeerInfo(
            deviceId: deviceId,
            displayName: name.isEmpty ? "Nearby Mac" : name,
            appVersion: String(hello.appVersion.prefix(24)),
            intent: hello.intent,
            staticPublicKey: remoteStatic,
            signingPublicKey: hello.signingPublicKey)
    }
}

enum CollabNames {
    /// Strips control characters and newlines from a peer-supplied name and caps its length.
    static func sanitize(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        return String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces).prefixString(48)
    }

    /// The macOS user's first name, the default name other Macs see.
    static var defaultDisplayName: String {
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let first = full.split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty ? "Yap user" : first
    }
}

private extension String {
    func prefixString(_ n: Int) -> String { String(prefix(n)) }
}

// MARK: - Pairing

enum CollabApproval: Equatable, Sendable {
    case allow(trust: Bool)
    case deny
}

/// How the host knows a joining Mac is in the same room. Only the host's own mic (never system
/// audio), the code typed by the host's user, or pinned keys can verify a request.
enum CollabRoomVerification: String, Codable, Equatable, Sendable {
    case unverified
    /// The host's mic decoded this request's Yap Chime.
    case heardChime
    /// The host's mic heard this request's two words spoken aloud.
    case heardVoice
    /// The host's user typed the 4-digit code shown on the joining Mac.
    case typedCode
    /// Pinned keys from an earlier pairing.
    case trustedMac

    var isVerified: Bool { self != .unverified }

    var badge: String {
        switch self {
        case .heardChime, .heardVoice: return "Heard in this room ✓"
        case .typedCode: return "Code matched ✓"
        case .trustedMac: return "Trusted Mac"
        case .unverified: return "⚠️ Not verified in this room"
        }
    }
}

/// Session-bound short authentication strings, all from one hash of the finished Noise handshake and
/// the commit/reveal nonces. A machine in the middle holds two different channels, so it cannot make
/// any of these match on both sides; it would have to win a 1-in-2³² (chime), 1-in-65,536 (words)
/// or 1-in-10,000 (code) guess, and the spoken and typed paths sit behind `PinAttemptLimiter`.
struct CollabPairingSAS: Equatable, Sendable {
    /// 32-bit payload of the Yap Chime (sent with a CRC-8 by `CollabChimeModem`).
    var chimeToken: UInt32
    /// PGP word list indices: an even-position (two-syllable) word, then an odd-position (three-syllable) word.
    var evenWordIndex: UInt8
    var oddWordIndex: UInt8
    /// Last-resort code, shown on the joining Mac and typed on the host.
    var pin: String

    var evenWord: String { CollabPGPWords.even[Int(evenWordIndex)] }
    var oddWord: String { CollabPGPWords.odd[Int(oddWordIndex)] }
    /// "tactics · Pandora"
    var spokenWords: String { "\(evenWord) · \(oddWord)" }

    static func derive(handshakeHash: Data, hostNonce: Data, joinerNonce: Data) -> CollabPairingSAS {
        let digest = [UInt8](SHA256.hash(data: Data("yap-pair-sas-v2".utf8) + handshakeHash + hostNonce + joinerNonce))
        let token = digest[0..<4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return CollabPairingSAS(
            chimeToken: token,
            evenWordIndex: digest[4],
            oddWordIndex: digest[5],
            pin: CollabPairingCode.derive(handshakeHash: handshakeHash, hostNonce: hostNonce, joinerNonce: joinerNonce))
    }
}

/// The PGP word list (Juola & Zimmermann): 256 two-syllable words for even byte positions and 256
/// three-syllable words for odd positions, chosen to be hard to confuse when read aloud.
enum CollabPGPWords {
    static let even: [String] = [
        "aardvark", "absurd", "accrue", "acme", "adrift", "adult", "afflict", "ahead", "aimless", "Algol",
        "allow", "alone", "ammo", "ancient", "apple", "artist", "assume", "Athens", "atlas", "Aztec",
        "baboon", "backfield", "backward", "banjo", "beaming", "bedlamp", "beehive", "beeswax", "befriend",
        "Belfast", "berserk", "billiard", "bison", "blackjack", "blockade", "blowtorch", "bluebird",
        "bombast", "bookshelf", "brackish", "breadline", "breakup", "brickyard", "briefcase", "Burbank",
        "button", "buzzard", "cement", "chairlift", "chatter", "checkup", "chisel", "choking", "chopper",
        "Christmas", "clamshell", "classic", "classroom", "cleanup", "clockwork", "cobra", "commence",
        "concert", "cowbell", "crackdown", "cranky", "crowfoot", "crucial", "crumpled", "crusade", "cubic",
        "dashboard", "deadbolt", "deckhand", "dogsled", "dragnet", "drainage", "dreadful", "drifter",
        "dropper", "drumbeat", "drunken", "Dupont", "dwelling", "eating", "edict", "egghead", "eightball",
        "endorse", "endow", "enlist", "erase", "escape", "exceed", "eyeglass", "eyetooth", "facial",
        "fallout", "flagpole", "flatfoot", "flytrap", "fracture", "framework", "freedom", "frighten",
        "gazelle", "Geiger", "glitter", "glucose", "goggles", "goldfish", "gremlin", "guidance", "hamlet",
        "highchair", "hockey", "indoors", "indulge", "inverse", "involve", "island", "jawbone", "keyboard",
        "kickoff", "kiwi", "klaxon", "locale", "lockup", "merit", "minnow", "miser", "Mohawk", "mural",
        "music", "necklace", "Neptune", "newborn", "nightbird", "Oakland", "obtuse", "offload", "optic",
        "orca", "payday", "peachy", "pheasant", "physique", "playhouse", "Pluto", "preclude", "prefer",
        "preshrunk", "printer", "prowler", "pupil", "puppy", "python", "quadrant", "quiver", "quota",
        "ragtime", "ratchet", "rebirth", "reform", "regain", "reindeer", "rematch", "repay", "retouch",
        "revenge", "reward", "rhythm", "ribcage", "ringbolt", "robust", "rocker", "ruffled", "sailboat",
        "sawdust", "scallion", "scenic", "scorecard", "Scotland", "seabird", "select", "sentence", "shadow",
        "shamrock", "showgirl", "skullcap", "skydive", "slingshot", "slowdown", "snapline", "snapshot",
        "snowcap", "snowslide", "solo", "southward", "soybean", "spaniel", "spearhead", "spellbind",
        "spheroid", "spigot", "spindle", "spyglass", "stagehand", "stagnate", "stairway", "standard",
        "stapler", "steamship", "sterling", "stockman", "stopwatch", "stormy", "sugar", "surmount",
        "suspense", "sweatband", "swelter", "tactics", "talon", "tapeworm", "tempest", "tiger", "tissue",
        "tonic", "topmost", "tracker", "transit", "trauma", "treadmill", "Trojan", "trouble", "tumor",
        "tunnel", "tycoon", "uncut", "unearth", "unwind", "uproot", "upset", "upshot", "vapor", "village",
        "virus", "Vulcan", "waffle", "wallet", "watchword", "wayside", "willow", "woodlark", "Zulu"
    ]

    static let odd: [String] = [
        "adroitness", "adviser", "aftermath", "aggregate", "alkali", "almighty", "amulet", "amusement",
        "antenna", "applicant", "Apollo", "armistice", "article", "asteroid", "Atlantic", "atmosphere",
        "autopsy", "Babylon", "backwater", "barbecue", "belowground", "bifocals", "bodyguard", "bookseller",
        "borderline", "bottomless", "Bradbury", "bravado", "Brazilian", "breakaway", "Burlington",
        "businessman", "butterfat", "Camelot", "candidate", "cannonball", "Capricorn", "caravan",
        "caretaker", "celebrate", "cellulose", "certify", "chambermaid", "Cherokee", "Chicago", "clergyman",
        "coherence", "combustion", "commando", "company", "component", "concurrent", "confidence",
        "conformist", "congregate", "consensus", "consulting", "corporate", "corrosion", "councilman",
        "crossover", "crucifix", "cumbersome", "customer", "Dakota", "decadence", "December", "decimal",
        "designing", "detector", "detergent", "determine", "dictator", "dinosaur", "direction", "disable",
        "disbelief", "disruptive", "distortion", "document", "embezzle", "enchanting", "enrollment",
        "enterprise", "equation", "equipment", "escapade", "Eskimo", "everyday", "examine", "existence",
        "exodus", "fascinate", "filament", "finicky", "forever", "fortitude", "frequency", "gadgetry",
        "Galveston", "getaway", "glossary", "gossamer", "graduate", "gravity", "guitarist", "hamburger",
        "Hamilton", "handiwork", "hazardous", "headwaters", "hemisphere", "hesitate", "hideaway", "holiness",
        "hurricane", "hydraulic", "impartial", "impetus", "inception", "indigo", "inertia", "infancy",
        "inferno", "informant", "insincere", "insurgent", "integrate", "intention", "inventive", "Istanbul",
        "Jamaica", "Jupiter", "leprosy", "letterhead", "liberty", "maritime", "matchmaker", "maverick",
        "Medusa", "megaton", "microscope", "microwave", "midsummer", "millionaire", "miracle", "misnomer",
        "molasses", "molecule", "Montana", "monument", "mosquito", "narrative", "nebula", "newsletter",
        "Norwegian", "October", "Ohio", "onlooker", "opulent", "Orlando", "outfielder", "Pacific",
        "pandemic", "Pandora", "paperweight", "paragon", "paragraph", "paramount", "passenger", "pedigree",
        "Pegasus", "penetrate", "perceptive", "performance", "pharmacy", "phonetic", "photograph", "pioneer",
        "pocketful", "politeness", "positive", "potato", "processor", "provincial", "proximate", "puberty",
        "publisher", "pyramid", "quantity", "racketeer", "rebellion", "recipe", "recover", "repellent",
        "replica", "reproduce", "resistor", "responsive", "retraction", "retrieval", "retrospect", "revenue",
        "revival", "revolver", "sandalwood", "sardonic", "Saturday", "savagery", "scavenger", "sensation",
        "sociable", "souvenir", "specialist", "speculate", "stethoscope", "stupendous", "supportive",
        "surrender", "suspicious", "sympathy", "tambourine", "telephone", "therapist", "tobacco",
        "tolerance", "tomorrow", "torpedo", "tradition", "travesty", "trombonist", "truncated", "typewriter",
        "ultimate", "undaunted", "underfoot", "unicorn", "unify", "universe", "unravel", "upcoming",
        "vacancy", "vagabond", "vertigo", "Virginia", "visitor", "vocalist", "voyager", "warranty",
        "Waterloo", "whimsical", "Wichita", "Wilmington", "Wyoming", "yesteryear", "Yucatan"
    ]

    static func words(even: UInt8, odd: UInt8) -> (String, String) {
        (self.even[Int(even)], self.odd[Int(odd)])
    }
}

/// Constrained matching of the two spoken words in live transcript text. Every candidate token (or
/// two tokens run together, for "pan dora") must resolve unambiguously to one PGP word, then an even
/// word must be followed by an odd word with at most one filler token between them.
enum CollabSpokenSAS {
    struct Pair: Equatable, Sendable {
        var even: UInt8
        var odd: UInt8
    }

    /// Minimum similarity (edit distance, raw or phonetic) to accept a heard token as a list word.
    static let minimumSimilarity = 0.74
    /// How much better the best list word must score than the runner-up.
    static let ambiguityMargin = 0.06
    /// Utterances naming more list words than this are a word spray, not a pairing attempt.
    static let maxListWordsPerAttempt = 6

    private static let evenKeys = CollabPGPWords.even.map { ($0.lowercased(), phonetic($0.lowercased())) }
    private static let oddKeys = CollabPGPWords.odd.map { ($0.lowercased(), phonetic($0.lowercased())) }

    static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .split { !($0.isASCII && $0.isLetter) }
            .map(String.init)
    }

    /// A small English sound-alike key: enough to forgive "tacktics" / "pandorra" style ASR spellings.
    static func phonetic(_ word: String) -> String {
        var s = word.lowercased()
        for (a, b) in [("ph", "f"), ("ck", "k"), ("qu", "kw"), ("x", "ks"), ("c", "k"), ("z", "s"), ("y", "i"), ("gh", "g")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        var out = ""
        for ch in s where out.last != ch { out.append(ch) }
        if out.count > 3, out.hasSuffix("e") { out.removeLast() }
        return out
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let raw = ratio(a, b)
        return raw == 1 ? 1 : max(raw, ratio(phonetic(a), phonetic(b)))
    }

    private static func ratio(_ a: String, _ b: String) -> Double {
        let x = Array(a.utf8), y = Array(b.utf8)
        let longest = max(x.count, y.count)
        guard longest > 0 else { return 1 }
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var previous = Array(0...y.count)
        var current = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            current[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return 1 - Double(previous[y.count]) / Double(longest)
    }

    /// The single list word `candidate` resolves to, or nil when nothing is close or two words are.
    static func resolve(_ candidate: String, even: Bool) -> UInt8? {
        let keys = even ? evenKeys : oddKeys
        if let exact = keys.firstIndex(where: { $0.0 == candidate }) { return UInt8(exact) }
        let phoneticCandidate = phonetic(candidate)
        var best = (index: -1, score: 0.0)
        var second = 0.0
        for (index, key) in keys.enumerated() {
            let raw = ratio(candidate, key.0)
            let score = raw == 1 ? 1 : max(raw, ratio(phoneticCandidate, key.1))
            if score > best.score {
                second = best.score
                best = (index, score)
            } else if score > second {
                second = score
            }
        }
        guard best.index >= 0, best.score >= minimumSimilarity, best.score - second >= ambiguityMargin else { return nil }
        return UInt8(best.index)
    }

    /// Every even→odd word pair heard in `text`, and how many tokens resolved to list words at all.
    static func pairs(in text: String) -> (pairs: [Pair], listWordCount: Int) {
        let toks = tokens(text)
        guard !toks.isEmpty else { return ([], 0) }
        struct Hit { var start: Int; var end: Int; var index: UInt8 }
        var evenHits: [Hit] = []
        var oddHits: [Hit] = []
        var starts = Set<Int>()
        for i in toks.indices {
            for length in 1...2 where i + length <= toks.count {
                let candidate = toks[i..<(i + length)].joined()
                guard candidate.count >= 3 else { continue }
                if let e = resolve(candidate, even: true) {
                    evenHits.append(Hit(start: i, end: i + length, index: e))
                    starts.insert(i)
                }
                if let o = resolve(candidate, even: false) {
                    oddHits.append(Hit(start: i, end: i + length, index: o))
                    starts.insert(i)
                }
            }
        }
        var result: [Pair] = []
        for e in evenHits {
            for o in oddHits where o.start >= e.end && o.start <= e.end + 1 {
                let pair = Pair(even: e.index, odd: o.index)
                if !result.contains(pair) { result.append(pair) }
            }
        }
        return (result, starts.count)
    }
}

// MARK: - Pending Requests (host)

/// One Mac asking this one to connect, while it waits for the host's Allow / Deny.
struct CollabPendingPairing: Identifiable, Equatable, Sendable {
    var id: String
    var peerName: String
    var fingerprint: String
    var intent: CollabIntent
    var isTrusted: Bool
    var limiterKey: String
    /// Nil for Trusted Macs (no room check).
    var sas: CollabPairingSAS?
    /// True when this Mac's mic is live, so the chime and spoken words can be heard.
    var hostListening: Bool
    var verification: CollabRoomVerification
    /// Soft Voice ID guess from the spoken words ("Sounds like Mayank"). Informational only, never a gate.
    var voiceHint: String?
    var receivedAt: Date
    var pinAttemptsRemaining: Int = PinAttemptLimiter.maxAttempts
    var lastPinWrong = false
    var lockedOut = false
}

enum CollabHostPinResult: Equatable, Sendable {
    case verified
    case wrong(attemptsRemaining: Int, retryAfter: TimeInterval)
    case tooSoon(retryAfter: TimeInterval)
    case lockedOut(retryAfter: TimeInterval)
    case notFound
}

enum CollabSpokenMatch: Equatable, Sendable {
    /// Nothing that looks like a pairing attempt (or nothing is waiting for one).
    case none
    case matched(requestId: String)
    /// A word pair that belongs to no waiting Mac. Counted by `PinAttemptLimiter`.
    case wrongWords
    /// Word spray, locked out, or too soon after a wrong attempt.
    case rejected(String)
}

/// Thread-safe, ordered list of pending pairing requests on the host. Every acoustic, spoken and
/// typed verification binds to exactly one request by its own session-bound secret.
final class CollabPendingPairings: @unchecked Sendable {
    static let spokenLimiterKey = "spoken-words"

    let limiter: PinAttemptLimiter
    private let lock = NSLock()
    private var requests: [CollabPendingPairing] = []
    private var streams: [String: AsyncStream<CollabRoomVerification>.Continuation] = [:]
    private let onChange: (@Sendable ([CollabPendingPairing]) -> Void)?

    init(limiter: PinAttemptLimiter, onChange: (@Sendable ([CollabPendingPairing]) -> Void)? = nil) {
        self.limiter = limiter
        self.onChange = onChange
    }

    var all: [CollabPendingPairing] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    func request(id: String) -> CollabPendingPairing? {
        lock.lock(); defer { lock.unlock() }
        return requests.first { $0.id == id }
    }

    /// True while some request still needs the room check and the mic can hear it.
    var needsListening: Bool {
        lock.lock(); defer { lock.unlock() }
        return requests.contains { $0.sas != nil && !$0.verification.isVerified && !$0.lockedOut && $0.hostListening }
    }

    /// Chime tokens of requests still waiting for the room check, oldest first.
    var chimeCandidates: [CollabChimeCandidate] {
        lock.lock(); defer { lock.unlock() }
        return requests.compactMap { r in
            guard let sas = r.sas, !r.verification.isVerified, !r.lockedOut else { return nil }
            return CollabChimeCandidate(id: r.id, token: sas.chimeToken)
        }
    }

    /// Adds a request in arrival order. The stream yields each verification change for the host's
    /// pairing task to forward to the joining Mac.
    func register(_ request: CollabPendingPairing) -> AsyncStream<CollabRoomVerification> {
        let (stream, continuation) = AsyncStream<CollabRoomVerification>.makeStream()
        lock.lock()
        requests.removeAll { $0.id == request.id }
        streams[request.id]?.finish()
        requests.append(request)
        requests.sort { $0.receivedAt < $1.receivedAt }
        streams[request.id] = continuation
        let snapshot = requests
        lock.unlock()
        onChange?(snapshot)
        return stream
    }

    func finishUpdates(id: String) {
        lock.lock()
        let continuation = streams.removeValue(forKey: id)
        lock.unlock()
        continuation?.finish()
    }

    func remove(id: String) {
        lock.lock()
        let continuation = streams.removeValue(forKey: id)
        let before = requests.count
        requests.removeAll { $0.id == id }
        let changed = requests.count != before
        let snapshot = requests
        lock.unlock()
        continuation?.finish()
        if changed { onChange?(snapshot) }
    }

    func isLockedOut(id: String) -> Bool {
        request(id: id)?.lockedOut ?? false
    }

    /// Marks one request verified. Returns false when it is gone or already verified.
    @discardableResult
    func markVerified(id: String, as verification: CollabRoomVerification) -> Bool {
        guard verification.isVerified else { return false }
        lock.lock()
        guard let index = requests.firstIndex(where: { $0.id == id }),
              !requests[index].verification.isVerified, !requests[index].lockedOut
        else {
            lock.unlock()
            return false
        }
        requests[index].verification = verification
        let continuation = streams[id]
        let snapshot = requests
        lock.unlock()
        continuation?.yield(verification)
        onChange?(snapshot)
        return true
    }

    func setVoiceHint(id: String, name: String?) {
        mutate(id: id) { $0.voiceHint = name }
    }

    private func mutate(id: String, _ change: (inout CollabPendingPairing) -> Void) {
        lock.lock()
        guard let index = requests.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let before = requests[index]
        change(&requests[index])
        let changed = requests[index] != before
        let snapshot = requests
        lock.unlock()
        if changed { onChange?(snapshot) }
    }

    /// The exact-token chime path (the modem's soft matcher resolves noisy decodes to a candidate id).
    func matchChime(token: UInt32) -> String? {
        guard let id = chimeCandidates.first(where: { $0.token == token })?.id else { return nil }
        return markVerified(id: id, as: .heardChime) ? id : nil
    }

    /// Spoken fallback: matches the host mic's live transcript against every waiting request's two
    /// words. Wrong pairs and word sprays count against `PinAttemptLimiter`.
    func matchSpoken(text: String) -> CollabSpokenMatch {
        let waiting: [CollabPendingPairing] = {
            lock.lock(); defer { lock.unlock() }
            return requests.filter { $0.sas != nil && !$0.verification.isVerified && !$0.lockedOut }
        }()
        guard !waiting.isEmpty else { return .none }
        let heard = CollabSpokenSAS.pairs(in: text)
        guard !heard.pairs.isEmpty else { return .none }
        if case .lockedOut = limiter.check(peer: Self.spokenLimiterKey) { return .rejected("locked out") }
        if heard.listWordCount > CollabSpokenSAS.maxListWordsPerAttempt {
            limiter.recordFailure(peer: Self.spokenLimiterKey)
            return .rejected("too many words")
        }
        if case .tooSoon = limiter.check(peer: Self.spokenLimiterKey) { return .rejected("too soon") }
        for pair in heard.pairs {
            guard let request = waiting.first(where: { $0.sas?.evenWordIndex == pair.even && $0.sas?.oddWordIndex == pair.odd })
            else { continue }
            if case .lockedOut = limiter.check(peer: request.limiterKey) { return .rejected("locked out") }
            return markVerified(id: request.id, as: .heardVoice) ? .matched(requestId: request.id) : .none
        }
        limiter.recordFailure(peer: Self.spokenLimiterKey)
        return .wrongWords
    }

    /// Last resort: the host's user types the code shown on the joining Mac. Checked here, on the
    /// host, under `PinAttemptLimiter` (per joining key and across all joiners).
    func verifyTypedPin(id: String, pin: String) -> CollabHostPinResult {
        guard let request = request(id: id), let sas = request.sas, !request.verification.isVerified else { return .notFound }
        if request.lockedOut { return .lockedOut(retryAfter: PinAttemptLimiter.lockoutDuration) }
        switch limiter.check(peer: request.limiterKey) {
        case .lockedOut(let after):
            mutate(id: id) { $0.lockedOut = true; $0.pinAttemptsRemaining = 0 }
            return .lockedOut(retryAfter: after)
        case .tooSoon(let after):
            return .tooSoon(retryAfter: after)
        case .allowed:
            break
        }
        let typed = CollabPairingCode.normalize(pin)
        if CollabPairingCode.constantTimeEquals(Data(typed.utf8), Data(sas.pin.utf8)) {
            limiter.recordSuccess(peer: request.limiterKey)
            return markVerified(id: id, as: .typedCode) ? .verified : .notFound
        }
        switch limiter.recordFailure(peer: request.limiterKey) {
        case .lockedOut(let after):
            mutate(id: id) { $0.lockedOut = true; $0.pinAttemptsRemaining = 0; $0.lastPinWrong = true }
            return .lockedOut(retryAfter: after)
        case .tooSoon(let after):
            let remaining = limiter.attemptsRemaining(peer: request.limiterKey)
            mutate(id: id) { $0.pinAttemptsRemaining = remaining; $0.lastPinWrong = true }
            return .wrong(attemptsRemaining: remaining, retryAfter: after)
        case .allowed(let remaining):
            mutate(id: id) { $0.pinAttemptsRemaining = remaining; $0.lastPinWrong = true }
            return .wrong(attemptsRemaining: remaining, retryAfter: 0)
        }
    }
}

// MARK: - Pairing Conversation

/// What the joining Mac shows during the room check.
struct CollabRoomCheckPrompt: Equatable, Sendable {
    var peerName: String
    var sas: CollabPairingSAS
    var hostListening: Bool
    var verification: CollabRoomVerification
}

struct CollabPairingOutcome: Equatable, Sendable {
    var peer: CollabPeerInfo
    /// True when the peer is (now) a Trusted Mac on this side.
    var trusted: Bool
    /// False when pinned keys let the peer skip the room check.
    var usedCode: Bool
    var verification: CollabRoomVerification
}

/// The v2 pairing conversation, inside the encrypted channel after hello:
///
///     host   → pairingCommit(H(nonceHost))          (untrusted joiners only)
///     joiner → pairingNonce(nonceJoiner)
///     host   → pairingReveal(nonceHost)             both sides derive `CollabPairingSAS`
///     host   → roomCheck(listening, .unverified)    joiner plays the Yap Chime, then shows two
///                                                   words to say, and a code for the host to type
///     host   → awaitingApproval                     host card: Allow / Deny (+ Trust this Mac)
///     host   → roomCheck(…, .heardChime | .heardVoice | .typedCode)
///     host   → hostDecision
///
/// The host verifies; the joiner never sends anything derived from the secrets. With "Require same
/// room to join" on, Allow only takes effect for a verified request. Trusted Macs skip the room check,
/// and the prompt too when the host enabled auto-accept.
enum CollabPairing {
    static let nonceTimeout: TimeInterval = 30
    static let decisionTimeout: TimeInterval = 180

    static func host(
        channel: CollabSecureChannel,
        peer: CollabPeerInfo,
        requestId: String,
        trustedPeers: TrustedPeerStore,
        pairings: CollabPendingPairings,
        autoAcceptTrusted: Bool,
        requireSameRoom: Bool,
        hostListening: Bool,
        now: Date = Date(),
        approve: @escaping @Sendable (_ isTrusted: Bool) async -> CollabApproval
    ) async throws -> CollabPairingOutcome {
        let isTrusted = trustedPeers.isTrusted(
            deviceId: peer.deviceId, staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)

        var approval: CollabApproval
        var verification: CollabRoomVerification = isTrusted ? .trustedMac : .unverified
        var lockedOut = false
        if isTrusted && autoAcceptTrusted {
            approval = .allow(trust: true)
        } else {
            var sas: CollabPairingSAS?
            if !isTrusted {
                if case .lockedOut(let after) = pairings.limiter.check(peer: peer.limiterKey) {
                    try? await channel.send(.hostDecision(CollabHostDecision(
                        allowed: false, trusted: false, reason: CollabError.pinLockedOut(retryAfter: after).errorDescription)))
                    await channel.close()
                    throw CollabError.pinLockedOut(retryAfter: after)
                }
                sas = try await exchangeNonces(channel: channel)
            }
            let updates = pairings.register(CollabPendingPairing(
                id: requestId, peerName: peer.displayName, fingerprint: peer.fingerprint, intent: peer.intent,
                isTrusted: isTrusted, limiterKey: peer.limiterKey, sas: sas, hostListening: hostListening,
                verification: verification, voiceHint: nil, receivedAt: now))
            defer { pairings.remove(id: requestId) }
            do {
                if sas != nil {
                    try await channel.send(.roomCheck(CollabRoomCheckSignal(hostListening: hostListening, verification: .unverified)))
                }
                try await channel.send(.awaitingApproval)
            } catch {
                await channel.close()
                throw error
            }
            approval = await withTaskGroup(of: CollabApproval?.self) { group in
                // Forwards verification changes in order, and finishes before the decision is sent.
                group.addTask {
                    for await v in updates {
                        try? await channel.send(.roomCheck(CollabRoomCheckSignal(hostListening: hostListening, verification: v)))
                    }
                    return nil
                }
                group.addTask { await approve(isTrusted) }
                var result = CollabApproval.deny
                for await r in group {
                    if let r {
                        result = r
                        pairings.finishUpdates(id: requestId)
                    }
                }
                return result
            }
            if let current = pairings.request(id: requestId) {
                verification = current.verification
                lockedOut = current.lockedOut
            }
        }

        var reason = "The other Mac declined."
        if lockedOut {
            approval = .deny
            reason = CollabError.pinLockedOut(retryAfter: PinAttemptLimiter.lockoutDuration).errorDescription ?? reason
        } else if case .allow = approval, requireSameRoom, !verification.isVerified {
            approval = .deny
            reason = CollabError.notVerifiedInRoom.errorDescription ?? reason
        }

        switch approval {
        case .allow(let trust):
            let trustedNow = isTrusted || trust
            try await channel.send(.hostDecision(CollabHostDecision(allowed: true, trusted: trustedNow, reason: nil)))
            if trustedNow {
                trustedPeers.trust(
                    deviceId: peer.deviceId, displayName: peer.displayName,
                    staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
            }
            return CollabPairingOutcome(peer: peer, trusted: trustedNow, usedCode: !isTrusted, verification: verification)
        case .deny:
            try? await channel.send(.hostDecision(CollabHostDecision(allowed: false, trusted: false, reason: reason)))
            await channel.close()
            if lockedOut { throw CollabError.pinLockedOut(retryAfter: PinAttemptLimiter.lockoutDuration) }
            throw CollabError.denied(nil)
        }
    }

    private static func exchangeNonces(channel: CollabSecureChannel) async throws -> CollabPairingSAS {
        let hostNonce = CollabPairingCode.randomNonce()
        try await channel.send(.pairingCommit(commitment: CollabPairingCode.commitment(for: hostNonce)))
        let nonceMessage = try await channel.receiveMessage(timeout: nonceTimeout)
        guard case .pairingNonce(let joinerNonce) = nonceMessage, joinerNonce.count == CollabPairingCode.nonceLength else {
            await channel.close()
            if case .bye = nonceMessage { throw CollabError.cancelled }
            throw CollabError.unexpectedMessage(nonceMessage.kind)
        }
        try await channel.send(.pairingReveal(nonce: hostNonce))
        return CollabPairingSAS.derive(handshakeHash: channel.handshakeHash, hostNonce: hostNonce, joinerNonce: joinerNonce)
    }

    /// `roomCheck` returns false to cancel (background links never run a room check).
    static func join(
        channel: CollabSecureChannel,
        peer: CollabPeerInfo,
        trustedPeers: TrustedPeerStore,
        roomCheck: @escaping @Sendable (CollabRoomCheckPrompt) async -> Bool,
        awaitingApproval: @escaping @Sendable () async -> Void
    ) async throws -> CollabPairingOutcome {
        let hostWasTrusted = trustedPeers.isTrusted(
            deviceId: peer.deviceId, staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
        var commitment: Data?
        var joinerNonce: Data?
        var sas: CollabPairingSAS?
        var verification: CollabRoomVerification = .trustedMac

        while true {
            let message = try await channel.receiveMessage(timeout: decisionTimeout)
            switch message {
            case .pairingCommit(let c):
                guard c.count == 32, commitment == nil else {
                    await channel.close()
                    throw CollabError.unexpectedMessage("pairingCommit")
                }
                commitment = c
                let nonce = CollabPairingCode.randomNonce()
                joinerNonce = nonce
                try await channel.send(.pairingNonce(nonce: nonce))

            case .pairingReveal(let hostNonce):
                guard sas == nil, let commitment, let joinerNonce,
                      CollabPairingCode.constantTimeEquals(CollabPairingCode.commitment(for: hostNonce), commitment)
                else {
                    await channel.close()
                    throw CollabError.commitmentMismatch
                }
                sas = CollabPairingSAS.derive(handshakeHash: channel.handshakeHash, hostNonce: hostNonce, joinerNonce: joinerNonce)
                verification = .unverified

            case .roomCheck(let signal):
                guard let sas else {
                    await channel.close()
                    throw CollabError.unexpectedMessage("roomCheck")
                }
                verification = signal.verification
                let proceed = await roomCheck(CollabRoomCheckPrompt(
                    peerName: peer.displayName, sas: sas, hostListening: signal.hostListening, verification: signal.verification))
                guard proceed else {
                    try? await channel.send(.bye(reason: "cancelled"))
                    await channel.close()
                    throw CollabError.cancelled
                }

            case .awaitingApproval:
                await awaitingApproval()

            case .hostDecision(let decision):
                guard decision.allowed else {
                    await channel.close()
                    throw CollabError.denied(decision.reason)
                }
                let trustedNow = decision.trusted || hostWasTrusted
                if trustedNow {
                    trustedPeers.trust(
                        deviceId: peer.deviceId, displayName: peer.displayName,
                        staticPublicKey: peer.staticPublicKey, signingPublicKey: peer.signingPublicKey)
                }
                return CollabPairingOutcome(peer: peer, trusted: trustedNow, usedCode: sas != nil, verification: verification)

            case .bye(let reason):
                await channel.close()
                throw CollabError.denied(reason)

            default:
                await channel.close()
                throw CollabError.unexpectedMessage(message.kind)
            }
        }
    }
}
