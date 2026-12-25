import CryptoKit
import Foundation
import Security

// MARK: - Wire protocol (shared with the iPhone's `YapPeerSyncClient`)

enum PhoneSyncProtocol {
    /// Bonjour service type (also listed under `NSBonjourServices` in Info.plist).
    static let serviceType = "_yap-sync._tcp"
    static let defaultPort: UInt16 = 48391
    static let version = "1"
    static let maxBodyBytes = 2 * 1024 * 1024
    static let maxHeaderBytes = 16 * 1024
    static let pinLifetime: TimeInterval = 5 * 60
    static let maxPinAttempts = 5
    static let maxDictations = 100
    static let maxAmbientTurns = 100
    static let ambientWindow: TimeInterval = 30 * 60
    static let maxDevices = 12
    /// How many times a paste looks for an input in an app that is still describing itself.
    static let pasteSettleAttempts = 4
    /// Pastes remembered by identifier, so a request sent twice is typed once.
    static let rememberedPastes = 64
    /// The most diagnostic lines one request may add to `iphone.log`, and the most bytes.
    static let maxLogLines = 500
    static let maxLogBatchBytes = 128 * 1024
    static let maxLogLineLength = 1024
    /// `iphone.log` moves to `iphone.log.1` rather than grow past this.
    static let maxLogFileBytes: UInt64 = 5 * 1024 * 1024
    /// The most `POST /v1/compute/transcribe` may send, and only a paired iPhone may send it:
    /// every other request, and anyone unpaired, stays at `maxBodyBytes`.
    static let maxComputeBodyBytes = 16 * 1024 * 1024
    /// The most audio one transcription takes, once its base64 is decoded.
    static let maxComputeAudioBytes = 12 * 1024 * 1024
    static let maxComputeAudioSeconds: TimeInterval = 10 * 60
    /// The most text `POST /v1/compute/polish` takes, in UTF-8 bytes.
    static let maxComputeTextBytes = 100 * 1024
    /// The most transcript `POST /v1/compute/meeting-title` takes, in UTF-8 bytes. An iPhone sends
    /// an excerpt of about 3,200 characters.
    static let maxMeetingTitleTextBytes = 32 * 1024
    /// The most that request may send in all.
    static let maxMeetingTitleBodyBytes = 128 * 1024
    /// How long a compute request waits for this Mac to stop dictating before it hears `busy`.
    static let computeBusyWait: TimeInterval = 0.5
    /// How long the end of a dictation stream waits for the compute slot. The preview it has just
    /// called off lets go once the recognizer is through its few seconds of audio, and a take
    /// somebody is waiting for is not worth losing over that. A dictation on this Mac is still
    /// waited for no longer than `computeBusyWait`.
    static let streamFinishWait: TimeInterval = 2
    /// How long a compute request waits for the local LLM to warm up.
    static let computePolishWait: TimeInterval = 4
    /// The same for a meeting's title. Nobody is watching for it, and a wait too short for a cold
    /// start would end with the LLM let go of before it ever answered.
    static let computeTitleWait: TimeInterval = 12
    /// How many requests with a body over `maxBodyBytes` the server holds at once, from the
    /// first byte of the body to the end of the answer. With one, everything iPhones have
    /// sent this Mac is never more than a single large body (a Studio Voice Isolation clip is the
    /// largest, `PhoneSyncParityExtraRoute.maxBodyBytes`) and a few small ones.
    static let maxLargeBodies = 1
    /// The most one piece of a stream may send (`POST /v1/compute/stream/chunk`). No more than
    /// `maxBodyBytes`, so a piece never needs one of `maxLargeBodies` and is never held beside
    /// more than `maxConnections` others of its size.
    static let maxStreamChunkBodyBytes = 2 * 1024 * 1024
    /// How many streams this Mac holds at once, for every paired iPhone together.
    static let maxStreamSessions = 2
    /// The most audio a dictation stream holds until it is finished: as much as an iPhone keeps of
    /// one, and as much as one transcription takes. 38.4 MB of samples, for each of
    /// `maxStreamSessions`. Told to iPhones in `/v1/compute/capabilities`; one that hears nothing
    /// about it takes it to be the 60 seconds it once was.
    static let maxStreamDictationSeconds: TimeInterval = 600
    /// The most audio one piece of a stream may be once decoded. An Ambient or meeting stream
    /// holds no more than this at any moment: a piece is recognized and dropped.
    static let maxStreamChunkSeconds: TimeInterval = 30
    /// A stream nobody has added to, finished or cancelled for this long is dropped.
    static let streamIdleTimeout: TimeInterval = 45
    /// How much new audio a dictation stream gathers before its preview is recognized again.
    static let streamPreviewSeconds: TimeInterval = 0.5
    /// The most audio one preview reads, however long the take is.
    static let streamPreviewWindowSeconds: TimeInterval = 15
    static let maxStreamSessionIDLength = 64
}

struct YapSyncDictation: Codable, Equatable, Sendable {
    var id: String
    var text: String
    var rawText: String
    var createdAt: Double
    /// `keyboard`, `app` or `actionButton` on an iPhone, `mac` here.
    var source: String
    var wordCount: Int

    init(id: String, text: String, rawText: String, createdAt: Double, source: String, wordCount: Int) {
        self.id = id
        self.text = text
        self.rawText = rawText
        self.createdAt = createdAt
        self.source = source
        self.wordCount = wordCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        rawText = (try? c.decodeIfPresent(String.self, forKey: .rawText)) ?? text
        createdAt = try c.decode(Double.self, forKey: .createdAt)
        source = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? "app"
        wordCount = (try? c.decodeIfPresent(Int.self, forKey: .wordCount)) ?? PhoneSyncText.wordCount(text)
    }
}

struct YapSyncVocabularyEntry: Codable, Equatable, Sendable {
    var id: String
    var spoken: String
    var replacement: String
    var updatedAt: Double
    var deleted: Bool

    init(id: String, spoken: String, replacement: String, updatedAt: Double, deleted: Bool) {
        self.id = id
        self.spoken = spoken
        self.replacement = replacement
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        spoken = (try? c.decodeIfPresent(String.self, forKey: .spoken)) ?? ""
        replacement = (try? c.decodeIfPresent(String.self, forKey: .replacement)) ?? ""
        updatedAt = try c.decode(Double.self, forKey: .updatedAt)
        deleted = (try? c.decodeIfPresent(Bool.self, forKey: .deleted)) ?? false
    }
}

struct YapSyncSnippet: Codable, Equatable, Sendable {
    var id: String
    var trigger: String
    var expansion: String
    var updatedAt: Double
    var deleted: Bool

    init(id: String, trigger: String, expansion: String, updatedAt: Double, deleted: Bool) {
        self.id = id
        self.trigger = trigger
        self.expansion = expansion
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        trigger = (try? c.decodeIfPresent(String.self, forKey: .trigger)) ?? ""
        expansion = (try? c.decodeIfPresent(String.self, forKey: .expansion)) ?? ""
        updatedAt = try c.decode(Double.self, forKey: .updatedAt)
        deleted = (try? c.decodeIfPresent(Bool.self, forKey: .deleted)) ?? false
    }
}

struct YapSyncAmbientTurn: Codable, Equatable, Sendable {
    var id: String
    var speaker: String
    var text: String
    var timestamp: Double
    /// `ambient` or `meeting`.
    var source: String
}

/// One learned sound-alike correction ("this speaker says `heard` and means `intended`"), as
/// `/v1/sync` carries it in `learnedCorrections`. Only corrections a device trusts travel, plus
/// the removal of ones it stopped trusting.
struct PhoneSyncCorrectionHint: Codable, Equatable, Sendable {
    var id: String
    var heard: String
    var intended: String
    /// `spelling`, `term`, `termFromWord` or `confusion`. The last two involve an everyday word and
    /// are only safe to apply when the surrounding words support them. Left out of a removal.
    var kind: String?
    /// How sure this Mac is, 0…1. Left out of a removal.
    var confidence: Double?
    /// How many times the correction was seen.
    var count: Int?
    /// Lowercased words seen just before and just after the fix, for the two contextual kinds.
    var contextBefore: [String]?
    var contextAfter: [String]?
    var updatedAt: Double
    var deleted: Bool

    init(
        id: String, heard: String, intended: String, kind: String? = nil, confidence: Double? = nil,
        count: Int? = nil, contextBefore: [String]? = nil, contextAfter: [String]? = nil, updatedAt: Double,
        deleted: Bool = false
    ) {
        self.id = id
        self.heard = heard
        self.intended = intended
        self.kind = kind
        self.confidence = confidence
        self.count = count
        self.contextBefore = contextBefore
        self.contextAfter = contextAfter
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        heard = (try? c.decodeIfPresent(String.self, forKey: .heard)) ?? ""
        intended = (try? c.decodeIfPresent(String.self, forKey: .intended)) ?? ""
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        confidence = try? c.decodeIfPresent(Double.self, forKey: .confidence)
        count = try? c.decodeIfPresent(Int.self, forKey: .count)
        contextBefore = try? c.decodeIfPresent([String].self, forKey: .contextBefore)
        contextAfter = try? c.decodeIfPresent([String].self, forKey: .contextAfter)
        // An entry without a time is older than anything that has one.
        updatedAt = (try? c.decodeIfPresent(Double.self, forKey: .updatedAt)) ?? 0
        deleted = (try? c.decodeIfPresent(Bool.self, forKey: .deleted)) ?? false
    }
}

/// `POST /v1/sync` body. One malformed entry is dropped on its own, never the whole request.
struct YapSyncPayload: Codable, Equatable, Sendable {
    var deviceId: String = ""
    var deviceName: String = ""
    var since: Double = 0
    var dictations: [YapSyncDictation] = []
    var vocabulary: [YapSyncVocabularyEntry] = []
    var snippets: [YapSyncSnippet] = []
    var ambientTurns: [YapSyncAmbientTurn] = []
    /// The iPhone's own diagnostic lines, for `iphone.log`. Never anything that was said.
    var diagnosticLogs: [String]?
    /// Learned corrections the iPhone holds. Nil from a build that does not sync them.
    var learnedCorrections: [PhoneSyncCorrectionHint]?

    enum CodingKeys: String, CodingKey {
        case deviceId, deviceName, since, dictations, vocabulary, snippets, ambientTurns, diagnosticLogs
        case learnedCorrections
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = (try? c.decodeIfPresent(String.self, forKey: .deviceId)) ?? ""
        deviceName = (try? c.decodeIfPresent(String.self, forKey: .deviceName)) ?? ""
        let rawSince = (try? c.decodeIfPresent(Double.self, forKey: .since)) ?? 0
        since = rawSince.isFinite ? max(0, rawSince) : 0
        dictations = Self.lossy(c, .dictations)
        vocabulary = Self.lossy(c, .vocabulary)
        snippets = Self.lossy(c, .snippets)
        ambientTurns = Self.lossy(c, .ambientTurns)
        if c.contains(.diagnosticLogs) {
            let lines: [String] = Self.lossy(c, .diagnosticLogs)
            diagnosticLogs = lines
        }
        if c.contains(.learnedCorrections), (try? c.decodeNil(forKey: .learnedCorrections)) != true {
            let hints: [PhoneSyncCorrectionHint] = Self.lossy(c, .learnedCorrections)
            learnedCorrections = hints
        }
    }

    private static func lossy<Element: Decodable>(
        _ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys
    ) -> [Element] {
        ((try? container.decodeIfPresent([PhoneSyncLossy<Element>].self, forKey: key)) ?? []).compactMap(\.element)
    }
}

/// One entry of a list that decodes to nil instead of failing the list it is in.
private struct PhoneSyncLossy<Element: Decodable>: Decodable {
    let element: Element?
    init(from decoder: Decoder) throws {
        element = try? Element(from: decoder)
    }
}

struct YapSyncResponse: Codable, Equatable, Sendable {
    var dictations: [YapSyncDictation]
    var vocabulary: [YapSyncVocabularyEntry]
    var snippets: [YapSyncSnippet]
    var ambientTurns: [YapSyncAmbientTurn]
    var serverTime: Double
    var macName: String
    /// This Mac's Tailscale address without a port, left out when Tailscale is not connected.
    var tailscaleHost: String?
    /// What tells this Mac from another one with the same name, the same in `/v1/pair`,
    /// `/v1/sync` and `/v1/remote/status`. Left out by a Mac from before it said so.
    var macId: String?
    /// Every learned correction this Mac trusts, and the ones it stopped trusting as removals.
    /// Always there from a Mac that syncs them, empty when it has none.
    var learnedCorrections: [PhoneSyncCorrectionHint]?
    /// What this Mac can transcribe and polish for the iPhone right now, the same object as
    /// `GET /v1/compute/capabilities`. Left out by a Mac that cannot.
    var compute: PhoneSyncComputeCapabilities?
    /// Which Yap this is.
    var peer: YapSyncPeerInfo?
}

struct YapSyncPing: Codable, Equatable, Sendable {
    var app = "yap"
    var version = PhoneSyncProtocol.version
    var macName: String
    var pairingActive: Bool
    /// Compute offload is allowed, the speech model is loaded, and this Mac is neither
    /// dictating nor working for another iPhone: a request sent now would be taken. Anyone on
    /// the network can read a ping, so it says no more than that. Left out by a Mac that cannot.
    var computeAvailable: Bool?
    /// Which Yap this is, so that an iPhone can say who is too old before anything is synced.
    var peer: YapSyncPeerInfo?
}

struct YapSyncPairRequest: Codable, Equatable, Sendable {
    var pin: String
    var deviceName: String
    var deviceId: String
}

struct YapSyncPairResponse: Codable, Equatable, Sendable {
    var token: String
    var macName: String
    var host: String
    var port: Int
    /// This Mac's Tailscale address without a port, left out when Tailscale is not connected.
    var tailscaleHost: String?
    /// What tells this Mac from another one with the same name. Left out by a Mac from before
    /// it said so.
    var macId: String?
    /// This Mac's lasting key. Only in an answer to pairing v2, which is sealed.
    var macE2EEPubKey: Data?
    /// Which Yap this is.
    var peer: YapSyncPeerInfo?
}

/// `POST /v1/logs` body: diagnostic lines from a paired iPhone, for `iphone.log`.
struct PhoneSyncLogsRequest: Codable, Equatable, Sendable {
    var deviceId: String
    var deviceName: String
    var lines: [String]

    init(deviceId: String = "", deviceName: String = "", lines: [String]) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.lines = lines
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = (try? c.decodeIfPresent(String.self, forKey: .deviceId)) ?? ""
        deviceName = (try? c.decodeIfPresent(String.self, forKey: .deviceName)) ?? ""
        // `lines` has to be a list. An entry in it that is not text is dropped on its own.
        lines = try c.decode([PhoneSyncLossy<String>].self, forKey: .lines).compactMap(\.element)
    }
}

/// `POST /v1/logs` reply: how many lines went into `iphone.log`.
struct PhoneSyncLogsResponse: Codable, Equatable, Sendable {
    var written: Int
}

struct YapSyncError: Codable, Equatable, Sendable {
    var error: String
}

/// `POST /v1/telemetry`: how much memory and CPU Yap took on a paired iPhone, how warm the
/// iPhone was and what its battery did. Numbers and the name of an activity, never anything
/// that was said. See `PhoneResourceTelemetryStore`, which keeps them.
enum PhoneSyncTelemetry {
    static let path = "/v1/telemetry"
    /// The largest body the endpoint takes. An iPhone sends 400 samples at a time, about 30 KB.
    static let maxBodyBytes = 512 * 1024
    /// The most samples one request may add. More than that are not looked at.
    static let maxSamples = 2_000
    static let versionLength = 32
}

/// `POST /v1/telemetry` body. What the iPhone is called is not part of it: a body that
/// carries a name all the same has it left unread.
struct PhoneSyncTelemetryRequest: Decodable, Equatable, Sendable {
    var deviceId: String
    var appVersion: String
    var osVersion: String
    var samples: [PhoneSyncTelemetrySample]

    private enum CodingKeys: String, CodingKey {
        case deviceId, appVersion, osVersion, samples
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = (try? c.decodeIfPresent(String.self, forKey: .deviceId)) ?? ""
        appVersion = (try? c.decodeIfPresent(String.self, forKey: .appVersion)) ?? ""
        osVersion = (try? c.decodeIfPresent(String.self, forKey: .osVersion)) ?? ""
        // `samples` has to be a list. An entry in it that is not a sample is dropped on its own.
        samples = try c.decode([PhoneSyncLossy<PhoneSyncTelemetrySample>].self, forKey: .samples).compactMap(\.element)
    }
}

/// One sample as an iPhone sent it. Nothing here is trusted yet: a field of the wrong kind
/// reads as missing, and `PhoneResourceSample` decides whether what is left is a sample.
struct PhoneSyncTelemetrySample: Decodable, Equatable, Sendable {
    var t: Double?
    var m: Double?
    var c: Double?
    var a: String?
    var th: Int?
    var bl: Int?
    var bs: String?
    var lp: Bool?
    var bg: Bool?

    private enum CodingKeys: String, CodingKey {
        case t, m, c, a, th, bl, bs, lp, bg
    }

    init(from decoder: Decoder) throws {
        let k = try decoder.container(keyedBy: CodingKeys.self)
        t = (try? k.decodeIfPresent(Double.self, forKey: .t)) ?? nil
        m = (try? k.decodeIfPresent(Double.self, forKey: .m)) ?? nil
        c = (try? k.decodeIfPresent(Double.self, forKey: .c)) ?? nil
        a = (try? k.decodeIfPresent(String.self, forKey: .a)) ?? nil
        th = (try? k.decodeIfPresent(Int.self, forKey: .th)) ?? nil
        bl = (try? k.decodeIfPresent(Int.self, forKey: .bl)) ?? nil
        bs = (try? k.decodeIfPresent(String.self, forKey: .bs)) ?? nil
        lp = (try? k.decodeIfPresent(Bool.self, forKey: .lp)) ?? nil
        bg = (try? k.decodeIfPresent(Bool.self, forKey: .bg)) ?? nil
    }

    func validated(now: Date) -> PhoneResourceSample? {
        PhoneResourceSample(
            epoch: t, memoryMB: m, cpuPercent: c, activity: a, thermalState: th, batteryLevel: bl,
            batteryState: bs, lowPowerMode: lp, isBackgrounded: bg, now: now)
    }
}

/// `POST /v1/telemetry` reply: how many of the samples this Mac now holds.
struct PhoneSyncTelemetryResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var accepted: Int
}

/// `POST /v1/paste` body: one Action Button dictation to type into this Mac.
struct PhoneSyncPasteRequest: Codable, Equatable, Sendable {
    var id: String
    var text: String
    var rawText: String?
    var source: String
    var deviceName: String

    init(id: String, text: String, rawText: String? = nil, source: String = "actionButton", deviceName: String = "") {
        self.id = id
        self.text = text
        self.rawText = rawText
        self.source = source
        self.deviceName = deviceName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        rawText = try? c.decodeIfPresent(String.self, forKey: .rawText)
        source = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? "actionButton"
        deviceName = (try? c.decodeIfPresent(String.self, forKey: .deviceName)) ?? ""
    }
}

/// Why a paste was not typed. The iPhone keeps the text on its clipboard instead.
enum PhoneSyncPasteDecline: String, Codable, CaseIterable, Sendable {
    /// "Allow iPhone Action Button auto-paste" is off.
    case disabled
    case screenLocked
    /// Yap has no Accessibility access, so it can neither look at the focused field nor type.
    case noAccessibility
    case passwordManager
    case secureField
    case noFocusedInput
    case insertFailed
}

/// `POST /v1/paste` reply, always 200: declining is an answer, not an error.
struct PhoneSyncPasteResponse: Codable, Equatable, Sendable {
    var pasted: Bool
    var reason: PhoneSyncPasteDecline?
    /// The app the text went into.
    var appName: String?
    var macName: String

    /// Writes `reason` and `appName` as `null` rather than leaving them out.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pasted, forKey: .pasted)
        try c.encode(reason, forKey: .reason)
        try c.encode(appName, forKey: .appName)
        try c.encode(macName, forKey: .macName)
    }
}

// MARK: - Small helpers

enum PhoneSyncText {
    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// One line, no control characters, at most `limit` characters.
    static func clean(_ raw: String, limit: Int) -> String {
        let scalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces).prefix(limit))
    }

    /// A stable UUID for content that has no identifier of its own, so sending it twice names the
    /// same thing twice. Uppercase like `UUID().uuidString`, in case the other side parses a UUID.
    static func stableID(_ namespace: String, _ parts: String...) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(namespace.utf8))
        for part in parts {
            hasher.update(data: Data([0x1F]))
            hasher.update(data: Data(part.utf8))
        }
        var bytes = Array(hasher.finalize().prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )).uuidString
    }

    /// At most `limit` UTF-8 bytes, never cutting a character in half (Bonjour names stop at 63).
    static func truncated(_ text: String, utf8Bytes limit: Int) -> String {
        var result = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            guard used + size <= limit else { break }
            result.append(character)
            used += size
        }
        return result
    }

    static func sameID(_ a: String, _ b: String) -> Bool {
        a.caseInsensitiveCompare(b) == .orderedSame
    }

    /// Text fit to type into another app: no control characters apart from newline and tab (an
    /// escape sequence must never reach a terminal), Unix line endings, no blank edges. A control
    /// character that is whitespace, such as a vertical tab, becomes a space: words stay apart.
    static func pasteable(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        var afterReturn = false
        for scalar in raw.unicodeScalars {
            let wasReturn = afterReturn
            afterReturn = scalar == "\r"
            if scalar == "\r" {
                scalars.append("\n")
            } else if scalar == "\n" {
                if !wasReturn { scalars.append(scalar) }
            } else if scalar == "\t" || scalar.properties.generalCategory != .control {
                scalars.append(scalar)
            } else if scalar.properties.isWhitespace {
                scalars.append(" ")
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum PhoneSyncCrypto {
    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        }
        return bytes
    }

    /// 32 random bytes as 64 hex characters.
    static func makeToken() -> String {
        randomBytes(32).map { String(format: "%02x", $0) }.joined()
    }

    /// Six digits, every value from `000000` to `999999` equally likely.
    static func makePIN() -> String {
        // Drop draws above the largest multiple of a million, so the remainder is not biased.
        let limit = UInt32.max - (UInt32.max % 1_000_000)
        while true {
            let draw = randomBytes(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            if draw < limit { return String(format: "%06u", draw % 1_000_000) }
        }
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Compares every byte whatever the outcome, so timing tells nothing about where they differ.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        var difference = UInt8(lhs.count == rhs.count ? 0 : 1)
        for index in 0..<max(lhs.count, rhs.count) {
            let x = index < lhs.count ? lhs[index] : 0
            let y = index < rhs.count ? rhs[index] : 0
            difference |= x ^ y
        }
        return difference == 0
    }
}

enum PhoneSyncFiles {
    /// Replaces `url` with `data`. The file is private (0600) from the moment it exists.
    @discardableResult
    static func writePrivate(_ data: Data, to url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            unlink(temporary.path)
            return false
        }
        guard rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            return false
        }
        return true
    }

    /// `url` could not be read, or is not a file of its own. Not the same as there being none.
    struct Unreadable: Error {}

    /// What `writePrivate` wrote, or nil when there is no such file. Never through a symlink, and
    /// never from anything but a regular file. One that others may read is made private first.
    static func readPrivate(_ url: URL, maxBytes: Int) throws -> Data? {
        // Without waiting: opening a named pipe would, for whoever holds its other end.
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw Unreadable()
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes,
              info.st_mode & 0o077 == 0 || fchmod(descriptor, 0o600) == 0,
              let data = try? handle.read(upToCount: maxBytes + 1) ?? Data(), data.count <= maxBytes
        else { throw Unreadable() }
        return data
    }
}

// MARK: - iPhone diagnostic log

/// `iphone.log`: diagnostic lines from paired iPhones, next to `yap.log`. Opened for each write
/// and closed again, so between syncs it holds nothing open and does no work.
final class PhoneSyncDiagnosticLog: @unchecked Sendable {
    let url: URL
    private let maxBytes: UInt64
    private let lock = NSLock()

    init(url: URL = Paths.phoneLog, maxBytes: UInt64 = PhoneSyncProtocol.maxLogFileBytes) {
        self.url = url
        self.maxBytes = maxBytes
    }

    /// Where the previous `iphone.log` goes when the file is full.
    var rotatedURL: URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".1")
    }

    /// Appends what is fit to keep of `lines` and returns how many lines that was.
    @discardableResult
    func append(_ lines: [String], deviceName: String, now: Date) -> Int {
        let batch = Self.render(lines, deviceName: deviceName, now: now)
        guard batch.count > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        return write(batch.data) ? batch.count : 0
    }

    private func write(_ data: Data) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Rotate before the write that would take the file past its limit.
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
           size.uint64Value > 0, size.uint64Value + UInt64(data.count) > maxBytes
        {
            guard rename(url.path, rotatedURL.path) == 0 else { return false }
        }
        // Never through a symlink, and private from the moment the file exists.
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, fchmod(descriptor, 0o600) == 0 else {
            return false
        }
        do {
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    // MARK: Lines

    /// The file's bytes for a batch: at most 500 lines and 128 KB, each ending in a newline.
    static func render(_ lines: [String], deviceName: String, now: Date) -> (data: Data, count: Int) {
        let stamp = PhoneSyncDictations.timestamp(now)
        let tag = deviceTag(deviceName)
        var data = Data()
        var count = 0
        for raw in lines.prefix(PhoneSyncProtocol.maxLogLines) {
            // An iPhone scrubs its own log. One that does not must not leave a secret here either.
            guard let line = sanitized(raw).map({ PrivacyScrubber.scrubDiagnostic($0) })
            else { continue }
            let entry = Data((prefixed(line, timestamp: stamp, tag: tag) + "\n").utf8)
            guard data.count + entry.count <= PhoneSyncProtocol.maxLogBatchBytes else { break }
            data.append(entry)
            count += 1
        }
        return (data, count)
    }

    /// One line of the iPhone's, made safe to keep: a line break inside it becomes a space, no
    /// control characters apart from tab (an escape sequence must never reach a terminal that
    /// shows the file), no blank edges, at most 1,024 characters. Nil when nothing is left.
    static func sanitized(_ raw: String) -> String? {
        var scalars = String.UnicodeScalarView()
        var pendingBreak = false
        // Reading stops here, so a character built from thousands of marks cannot make a line huge.
        for scalar in raw.unicodeScalars.prefix(PhoneSyncProtocol.maxLogLineLength * 8) {
            switch scalar {
            case "\n", "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}":
                pendingBreak = true
            case "\t":
                scalars.append(scalar)
            default:
                guard scalar.properties.generalCategory != .control else { continue }
                if pendingBreak {
                    scalars.append(" ")
                    pendingBreak = false
                }
                scalars.append(scalar)
            }
        }
        let line = String(String(scalars).trimmingCharacters(in: .whitespaces).prefix(PhoneSyncProtocol.maxLogLineLength))
            .trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    /// The name between the brackets: one line, no brackets of its own, "iPhone" when unnamed.
    static func deviceTag(_ deviceName: String) -> String {
        let name = PhoneSyncText.clean(deviceName, limit: PhoneSyncLimits.deviceName)
            .replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
        return name.isEmpty ? "iPhone" : name
    }

    private static let leadingTimestamp: NSRegularExpression? = {
        let stamp = #"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:[.,]\d{1,9})?(?:Z|[+-]\d{2}:?\d{2})?"#
        return try? NSRegularExpression(pattern: "^(?:\\[(\(stamp))\\]|(\(stamp))(?![0-9A-Za-z]))[ \\t]*")
    }()

    /// `[<timestamp>][<device>] <line>`. A line that already opens with its own timestamp, in
    /// brackets or not, keeps that one, so the time is the iPhone's and is never there twice.
    static func prefixed(_ line: String, timestamp: String, tag: String) -> String {
        var stamp = timestamp
        var rest = Substring(line)
        let whole = NSRange(line.startIndex..., in: line)
        if let match = leadingTimestamp?.firstMatch(in: line, range: whole), let end = Range(match.range, in: line) {
            let group = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            if let found = Range(group, in: line) {
                stamp = String(line[found])
                rest = line[end.upperBound...]
            }
        }
        // An iPhone that names itself the same way is not named twice.
        let own = "[\(tag)]"
        if rest.hasPrefix(own) {
            rest = rest.dropFirst(own.count).drop { $0 == " " || $0 == "\t" }
        }
        return rest.isEmpty ? "[\(stamp)]\(own)" : "[\(stamp)]\(own) \(rest)"
    }
}

// MARK: - Pairing code

struct PhoneSyncPairingCode: Equatable, Sendable {
    let pin: String
    let expiresAt: Date
}

/// The one pairing code that may be live: six digits, five minutes, one use, five tries.
final class PhoneSyncPairing: @unchecked Sendable {
    /// How many times pairing v2 may be started with one code. This Mac cannot see a PIN that
    /// was mistyped there, only that nothing came of it, so there is room for some.
    static let maxChallenges = 20
    /// How many of those may be waiting to be finished. The oldest makes room.
    static let maxSessions = 4

    private struct Active {
        let id = UUID()
        let pin: String
        let expiresAt: Date
        var failures = 0
        var challenges = 0
        var sessions: [PhoneSyncPairV2.MacSession] = []
    }

    private let lock = NSLock()
    private var active: Active?
    private let now: () -> Date
    private let makePIN: () -> String

    init(now: @escaping () -> Date = Date.init, makePIN: @escaping () -> String = PhoneSyncCrypto.makePIN) {
        self.now = now
        self.makePIN = makePIN
    }

    /// Starts a fresh code, replacing any earlier one.
    @discardableResult
    func begin() -> PhoneSyncPairingCode {
        lock.lock()
        defer { lock.unlock() }
        let code = Active(pin: makePIN(), expiresAt: now().addingTimeInterval(PhoneSyncProtocol.pinLifetime))
        active = code
        return PhoneSyncPairingCode(pin: code.pin, expiresAt: code.expiresAt)
    }

    func cancel() {
        lock.lock()
        active = nil
        lock.unlock()
    }

    /// The live code, or nil once it expired, was used, or ran out of tries.
    var current: PhoneSyncPairingCode? {
        lock.lock()
        defer { lock.unlock() }
        return liveLocked().map { PhoneSyncPairingCode(pin: $0.pin, expiresAt: $0.expiresAt) }
    }

    var isActive: Bool { current != nil }

    /// The live code, for one try at pairing v2. Nil when there is none, or it was tried too often.
    func beginChallenge() -> (id: UUID, pin: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard var code = liveLocked() else { return nil }
        code.challenges += 1
        active = code.challenges > Self.maxChallenges ? nil : code
        return active.map { ($0.id, $0.pin) }
    }

    /// False when the code ended while the session was being made.
    func keep(_ session: PhoneSyncPairV2.MacSession, for id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var code = liveLocked(), code.id == id else { return false }
        code.sessions = code.sessions.suffix(Self.maxSessions - 1) + [session]
        active = code
        return true
    }

    /// The session that `macNonce` names. It is gone after that: it can be finished once.
    func takeSession(_ macNonce: Data) -> (id: UUID, session: PhoneSyncPairV2.MacSession)? {
        lock.lock()
        defer { lock.unlock() }
        guard var code = liveLocked(),
              let index = code.sessions.firstIndex(where: { $0.response.macNonce == macNonce })
        else { return nil }
        let session = code.sessions.remove(at: index)
        active = code
        return (code.id, session)
    }

    /// Somebody finished a session of this code without knowing the PIN.
    func noteFailure(of id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let code = liveLocked(), code.id == id else { return }
        failLocked(code)
    }

    /// True once, for the code that is still on show.
    func redeem(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let code = liveLocked(), code.id == id else { return false }
        active = nil
        return true
    }

    /// The live code was tried over pairing v2. What this Mac answers there is enough to work the
    /// PIN out from, given time, so the PIN alone gets nobody in any more.
    var isSpentOnV2: Bool {
        lock.lock()
        defer { lock.unlock() }
        return (liveLocked()?.challenges ?? 0) > 0
    }

    private func failLocked(_ code: Active) {
        var code = code
        code.failures += 1
        active = code.failures >= PhoneSyncProtocol.maxPinAttempts ? nil : code
    }

    /// True once, for the right code. A wrong guess counts against the code; the fifth ends it.
    func redeem(_ candidate: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let code = liveLocked(), code.challenges == 0 else { return false }
        if PhoneSyncCrypto.constantTimeEquals(candidate, code.pin) {
            active = nil
            return true
        }
        failLocked(code)
        return false
    }

    private func liveLocked() -> Active? {
        guard let code = active else { return nil }
        guard now() < code.expiresAt else {
            active = nil
            return nil
        }
        return code
    }
}

// MARK: - Paired devices

struct PhoneSyncDevice: Codable, Equatable, Identifiable, Sendable {
    var deviceId: String
    var deviceName: String
    /// SHA-256 of the bearer token. The token itself is only ever held by the iPhone. What
    /// iPhone Sync is sealed with comes from this, so it is as secret as the token: never logged.
    var tokenHash: String
    var pairedAt: Double
    var lastSyncedAt: Double?
    /// The version of sealed sync this iPhone has used. From then on its token alone, sent in
    /// the clear, gets nobody in. Nil for one that never has: Build 12 and before. One paired
    /// over v2 has it from the start.
    var e2eeVersion: Int?
    /// The iPhone's lasting key, from pairing v2.
    var publicKey: Data?

    var id: String { deviceId }
}

/// Paired iPhones in `phone-sync-devices.json` (mode 0600).
///
/// A change counts once it is on disk, and not before: what this Mac holds an iPhone to must be
/// the same after it is restarted. A file that is there and cannot be read is an error, never an
/// empty list, and is not written over.
final class PhoneSyncDeviceStore: @unchecked Sendable {
    private struct File: Codable {
        var version = 1
        var devices: [PhoneSyncDevice] = []
    }

    enum Failure: Error, Equatable {
        case unreadable
        case notSaved
    }

    private static let maxFileBytes = 1024 * 1024

    private let url: URL
    private let lock = NSLock()
    private var loaded: [PhoneSyncDevice]?
    /// Token hashes of iPhones that sealed a request while that could not be written down. Their
    /// tokens are not taken in the clear either.
    private var sealedUnsaved: Set<String> = []

    init(url: URL = Paths.support.appendingPathComponent("phone-sync-devices.json")) {
        self.url = url
    }

    /// Empty when they cannot be read. See `isReadable`.
    var devices: [PhoneSyncDevice] {
        lock.lock()
        defer { lock.unlock() }
        return (try? loadLocked()) ?? []
    }

    /// False while the file cannot be read. Nobody can be told that they are not paired then.
    var isReadable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return (try? loadLocked()) != nil
    }

    /// Pairs a device and returns its new token. Pairing the same device again replaces its old
    /// token. Throws when that could not be saved, and then nothing has changed.
    /// `sealedOnly`: nothing is ever taken from it in the clear.
    func pair(
        deviceId: String, deviceName: String, sealedOnly: Bool = false, publicKey: Data? = nil, now: Date = Date()
    ) throws -> String {
        let token = PhoneSyncCrypto.makeToken()
        lock.lock()
        defer { lock.unlock() }
        var all = try loadLocked().filter { !PhoneSyncText.sameID($0.deviceId, deviceId) }
        all.append(PhoneSyncDevice(
            deviceId: deviceId, deviceName: deviceName, tokenHash: PhoneSyncCrypto.sha256Hex(token),
            pairedAt: now.timeIntervalSince1970, lastSyncedAt: nil,
            e2eeVersion: sealedOnly ? Int(PhoneSyncE2EE.version) : nil, publicKey: publicKey))
        if all.count > PhoneSyncProtocol.maxDevices {
            // Make room by dropping whichever device has been quiet the longest.
            all.sort { ($0.lastSyncedAt ?? $0.pairedAt) < ($1.lastSyncedAt ?? $1.pairedAt) }
            all.removeFirst(all.count - PhoneSyncProtocol.maxDevices)
        }
        all.sort { $0.pairedAt < $1.pairedAt }
        try saveLocked(all)
        return token
    }

    /// The device a bearer token belongs to. Every paired token is compared, in constant time.
    func authenticate(token: String) -> PhoneSyncDevice? {
        let candidate = PhoneSyncCrypto.sha256Hex(token)
        lock.lock()
        defer { lock.unlock() }
        var match: PhoneSyncDevice?
        for device in (try? loadLocked()) ?? [] where PhoneSyncCrypto.constantTimeEquals(device.tokenHash, candidate) {
            match = device
        }
        if let hash = match?.tokenHash, sealedUnsaved.contains(hash) { match?.e2eeVersion = Int(PhoneSyncE2EE.version) }
        return match
    }

    /// Whether it was paired and no longer is. False too when that could not be saved: it is
    /// still paired then, and still listed.
    @discardableResult
    func unpair(deviceId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let all = try? loadLocked() else { return false }
        let kept = all.filter { !PhoneSyncText.sameID($0.deviceId, deviceId) }
        guard kept.count != all.count else { return false }
        return (try? saveLocked(kept)) != nil
    }

    func markSynced(deviceId: String, deviceName: String?, at date: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard var all = try? loadLocked(),
              let index = all.firstIndex(where: { PhoneSyncText.sameID($0.deviceId, deviceId) })
        else { return }
        all[index].lastSyncedAt = date.timeIntervalSince1970
        if let deviceName, !deviceName.isEmpty { all[index].deviceName = deviceName }
        // Only what Settings shows. Not saving it is logged, and undoes nothing.
        try? saveLocked(all)
    }

    /// This iPhone seals what it sends now. There is no way back but pairing again. Returns false
    /// when the pairing `device` was read from is gone. Throws when it could not be saved: the
    /// request it came with must not be answered as if it had been.
    func markEncrypted(_ device: PhoneSyncDevice) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var all = try loadLocked()
        guard let index = all.firstIndex(where: { $0.tokenHash == device.tokenHash }) else { return false }
        guard all[index].e2eeVersion == nil else { return true }
        all[index].e2eeVersion = Int(PhoneSyncE2EE.version)
        sealedUnsaved.insert(device.tokenHash)
        try saveLocked(all)
        sealedUnsaved.remove(device.tokenHash)
        Log.info("phone sync: a paired iPhone now seals what it sends")
        return true
    }

    private func loadLocked() throws -> [PhoneSyncDevice] {
        if let loaded { return loaded }
        let data: Data?
        do {
            data = try PhoneSyncFiles.readPrivate(url, maxBytes: Self.maxFileBytes)
        } catch {
            Log.info("phone sync: could not read paired devices")
            throw Failure.unreadable
        }
        var devices: [PhoneSyncDevice] = []
        if let data {
            if let file = try? JSONDecoder().decode(File.self, from: data) {
                devices = file.devices
            } else {
                // Nobody is let in by it, and pairing again writes a new one.
                Log.info("phone sync: the paired devices file is damaged")
            }
        }
        loaded = devices
        return devices
    }

    private func saveLocked(_ devices: [PhoneSyncDevice]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(File(devices: devices)), PhoneSyncFiles.writePrivate(data, to: url) else {
            Log.info("phone sync: could not save paired devices")
            throw Failure.notSaved
        }
        loaded = devices
    }
}

// MARK: - Last-writer-wins tables (vocabulary, snippets)

/// One synced entry: `key` is how this Mac's config names it, `value` what it holds.
struct PhoneSyncRecord: Codable, Equatable, Sendable {
    var id: String
    var key: String
    var value: String
    var updatedAt: Double
    var deleted: Bool
}

/// Who changed what last, for entries the config stores without identifiers or timestamps. The
/// config stays the source of truth: `reconcile` notices local edits, `merge` takes remote ones.
struct PhoneSyncTable: Codable, Equatable, Sendable {
    enum Edit: Equatable, Sendable {
        case set(key: String, value: String)
        case remove(key: String)
    }

    static let tombstoneLifetime: TimeInterval = 180 * 24 * 3600
    static let maxTombstones = 2000

    var records: [PhoneSyncRecord] = []

    /// A local change is always newer than what it replaces, whatever the clocks say.
    private static func after(_ previous: Double, _ now: Double) -> Double {
        max(now, previous + 0.001)
    }

    private func liveIndex(forKey key: String) -> Int? {
        records.firstIndex { !$0.deleted && $0.key == key }
    }

    /// Records what changed on this Mac since last time: new entries, edits and removals.
    @discardableResult
    mutating func reconcile(
        with current: [(key: String, value: String)], now: Double,
        makeID: (String) -> String = { _ in UUID().uuidString }
    ) -> Bool {
        var changed = false
        var present = Set<String>()
        for item in current where !item.key.isEmpty && present.insert(item.key).inserted {
            if let index = liveIndex(forKey: item.key) {
                guard records[index].value != item.value else { continue }
                records[index].value = item.value
                records[index].updatedAt = Self.after(records[index].updatedAt, now)
            } else if let index = records.lastIndex(where: { $0.deleted && $0.key == item.key }) {
                // Added back after a removal: the same entry returns, rather than a twin.
                records[index].deleted = false
                records[index].value = item.value
                records[index].updatedAt = Self.after(records[index].updatedAt, now)
            } else {
                records.append(PhoneSyncRecord(
                    id: makeID(item.key), key: item.key, value: item.value, updatedAt: now, deleted: false))
            }
            changed = true
        }
        for index in records.indices where !records[index].deleted && !present.contains(records[index].key) {
            records[index].deleted = true
            records[index].updatedAt = Self.after(records[index].updatedAt, now)
            changed = true
        }
        return changed
    }

    /// Takes entries from the other device, newest edit winning, and returns the edits this
    /// Mac's config needs. An entry this Mac holds is only replaced by a newer one.
    mutating func merge(_ inbound: [PhoneSyncRecord], now: Double) -> [Edit] {
        var newest: [String: PhoneSyncRecord] = [:]
        var order: [String] = []
        for entry in inbound {
            let id = entry.id.lowercased()
            if let seen = newest[id] {
                if entry.updatedAt > seen.updatedAt { newest[id] = entry }
            } else {
                newest[id] = entry
                order.append(id)
            }
        }

        var edits: [Edit] = []
        for id in order {
            guard let entry = newest[id] else { continue }
            if let index = records.firstIndex(where: { $0.id.lowercased() == id }) {
                let existing = records[index]
                guard entry.updatedAt > existing.updatedAt else { continue }
                if entry.deleted {
                    records[index].deleted = true
                    records[index].updatedAt = entry.updatedAt
                    if !existing.deleted { edits.append(.remove(key: existing.key)) }
                    continue
                }
                if let rival = liveIndex(forKey: entry.key), rival != index {
                    if records[rival].updatedAt >= entry.updatedAt {
                        // Another entry already holds this phrase and is newer: this one folds into it.
                        if !existing.deleted { edits.append(.remove(key: existing.key)) }
                        records[index].deleted = true
                        records[index].updatedAt = Self.after(entry.updatedAt, now)
                        continue
                    }
                    records[rival].deleted = true
                    records[rival].updatedAt = Self.after(records[rival].updatedAt, now)
                }
                if !existing.deleted && existing.key != entry.key { edits.append(.remove(key: existing.key)) }
                records[index] = PhoneSyncRecord(
                    id: existing.id, key: entry.key, value: entry.value, updatedAt: entry.updatedAt, deleted: false)
                edits.append(.set(key: entry.key, value: entry.value))
            } else if entry.deleted {
                records.append(entry)
            } else {
                if let rival = liveIndex(forKey: entry.key) {
                    if records[rival].updatedAt >= entry.updatedAt {
                        // Both devices made this phrase on their own and this Mac's is newer. Keep
                        // one: the other device's copy is retired so the two never disagree.
                        var retired = entry
                        retired.deleted = true
                        retired.updatedAt = Self.after(entry.updatedAt, now)
                        records.append(retired)
                        continue
                    }
                    records[rival].deleted = true
                    records[rival].updatedAt = Self.after(records[rival].updatedAt, now)
                }
                records.append(entry)
                edits.append(.set(key: entry.key, value: entry.value))
            }
        }
        return edits
    }

    /// Removes entries this Mac turned down, so the device that sent them hears they are gone.
    mutating func retire(keys: Set<String>, now: Double) {
        for index in records.indices where !records[index].deleted && keys.contains(records[index].key) {
            records[index].deleted = true
            records[index].updatedAt = Self.after(records[index].updatedAt, now)
        }
    }

    func isLive(key: String) -> Bool {
        liveIndex(forKey: key) != nil
    }

    /// The identifier of the entry that holds `key` now.
    func liveID(forKey key: String) -> String? {
        liveIndex(forKey: key).map { records[$0].id }
    }

    func contains(id: String) -> Bool {
        records.contains { $0.id.lowercased() == id.lowercased() }
    }

    /// Forgets removals nobody can still be waiting to hear about.
    mutating func prune(now: Double) {
        records.removeAll { $0.deleted && now - $0.updatedAt > Self.tombstoneLifetime }
        let tombstones = records.filter(\.deleted)
        guard tombstones.count > Self.maxTombstones else { return }
        let cutoff = tombstones.map(\.updatedAt).sorted()[tombstones.count - Self.maxTombstones]
        records.removeAll { $0.deleted && $0.updatedAt < cutoff }
    }
}

/// Vocabulary on the wire is `spoken → replacement`. This Mac keeps two lists: words to listen
/// for (`vocabulary`), sent as a word that replaces itself, and `replacements`.
enum PhoneSyncVocabulary {
    private static let termPrefix = "t:"
    private static let replacementPrefix = "r:"

    static func items(in config: Config) -> [(key: String, value: String)] {
        var items: [(key: String, value: String)] = []
        for term in config.vocabulary {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed == term else { continue }
            items.append((termPrefix + term, term))
        }
        for (spoken, replacement) in config.replacements.sorted(by: { $0.key < $1.key })
        where !spoken.isEmpty && !replacement.isEmpty && spoken != replacement {
            items.append((replacementPrefix + spoken, replacement))
        }
        return items
    }

    static func record(from entry: YapSyncVocabularyEntry) -> PhoneSyncRecord? {
        guard let id = PhoneSyncLimits.identifier(entry.id), entry.updatedAt.isFinite, entry.updatedAt >= 0 else {
            return nil
        }
        let spoken = PhoneSyncText.clean(entry.spoken, limit: PhoneSyncLimits.phrase)
        let replacement = String(entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(PhoneSyncLimits.replacement))
        if spoken.isEmpty {
            guard entry.deleted else { return nil }
            return PhoneSyncRecord(id: id, key: "", value: "", updatedAt: entry.updatedAt, deleted: true)
        }
        let isTerm = replacement.isEmpty || replacement == spoken
        return PhoneSyncRecord(
            id: id, key: (isTerm ? termPrefix : replacementPrefix) + spoken, value: isTerm ? spoken : replacement,
            updatedAt: entry.updatedAt, deleted: entry.deleted)
    }

    static func entry(from record: PhoneSyncRecord) -> YapSyncVocabularyEntry {
        YapSyncVocabularyEntry(
            id: record.id, spoken: String(record.key.dropFirst(2)), replacement: record.value,
            updatedAt: record.updatedAt, deleted: record.deleted)
    }

    static func apply(_ edits: [PhoneSyncTable.Edit], to config: inout Config) {
        for edit in edits {
            switch edit {
            case .set(let key, let value):
                let name = String(key.dropFirst(2))
                if key.hasPrefix(termPrefix) {
                    if !config.vocabulary.contains(name) { config.vocabulary.append(name) }
                } else {
                    config.replacements[name] = value
                }
            case .remove(let key):
                let name = String(key.dropFirst(2))
                if key.hasPrefix(termPrefix) {
                    config.vocabulary.removeAll { $0 == name }
                } else {
                    config.replacements.removeValue(forKey: name)
                }
            }
        }
    }
}

enum PhoneSyncSnippets {
    static func items(in config: Config) -> [(key: String, value: String)] {
        config.snippets.sorted { $0.key < $1.key }
            .filter { !$0.key.isEmpty && !$0.value.isEmpty }
            .map { (key: $0.key, value: $0.value) }
    }

    static func record(from snippet: YapSyncSnippet) -> PhoneSyncRecord? {
        guard let id = PhoneSyncLimits.identifier(snippet.id), snippet.updatedAt.isFinite, snippet.updatedAt >= 0 else {
            return nil
        }
        let trigger = PhoneSyncText.clean(snippet.trigger, limit: PhoneSyncLimits.phrase)
        let expansion = String(snippet.expansion.prefix(PhoneSyncLimits.expansion))
        if trigger.isEmpty || expansion.isEmpty {
            guard snippet.deleted else { return nil }
            return PhoneSyncRecord(id: id, key: trigger, value: "", updatedAt: snippet.updatedAt, deleted: true)
        }
        return PhoneSyncRecord(
            id: id, key: trigger, value: expansion, updatedAt: snippet.updatedAt, deleted: snippet.deleted)
    }

    static func snippet(from record: PhoneSyncRecord) -> YapSyncSnippet {
        YapSyncSnippet(
            id: record.id, trigger: record.key, expansion: record.value, updatedAt: record.updatedAt,
            deleted: record.deleted)
    }

    static func apply(_ edits: [PhoneSyncTable.Edit], to config: inout Config) {
        for edit in edits {
            switch edit {
            case .set(let key, let value): config.snippets[key] = value
            case .remove(let key): config.snippets.removeValue(forKey: key)
            }
        }
    }
}

/// Learned corrections live in `learned.json`, which only the app writes. A sync tells the
/// iPhone which ones this Mac trusts, and takes the iPhone's as sightings of its own.
enum PhoneSyncCorrections {
    static let maxWords = 3
    static let maxSightings = 50
    static let maxContextWords = 8

    /// What an iPhone knows about a correction beyond the pair itself.
    struct Sighting: Equatable, Sendable {
        var count = 1
        var before: [String] = []
        var after: [String] = []

        init(_ hint: PhoneSyncCorrectionHint) {
            count = hint.count ?? 1
            before = PhoneSyncCorrections.words(hint.contextBefore ?? [])
            after = PhoneSyncCorrections.words(hint.contextAfter ?? [])
        }
    }

    /// Context words fit to keep: lowercased, one word each, no repeats, at most eight.
    static func words(_ raw: [String]) -> [String] {
        var kept: [String] = []
        for word in raw.prefix(64) {
            let clean = PhoneSyncText.clean(word, limit: 32).lowercased()
            guard !clean.isEmpty, !clean.contains(" "), !kept.contains(clean) else { continue }
            kept.append(clean)
            if kept.count == maxContextWords { break }
        }
        return kept
    }

    /// The words seen around a correction on this Mac, newest sighting first.
    static func context(of entry: LearnedEntry) -> (before: [String], after: [String]) {
        var before: [String] = []
        var after: [String] = []
        for context in entry.contexts.reversed() {
            for word in context.left where !before.contains(word) { before.append(word) }
            for word in context.right where !after.contains(word) { after.append(word) }
        }
        return (Array(before.prefix(maxContextWords)), Array(after.prefix(maxContextWords)))
    }

    /// An iPhone's context words as the sightings this Mac keeps: two words a side each.
    static func contexts(from sighting: Sighting, now: Date) -> [LearnedEntry.Context] {
        func pairs(_ words: [String]) -> [[String]] {
            stride(from: 0, to: words.count, by: 2).map { Array(words[$0..<min($0 + 2, words.count)]) }
        }
        let before = pairs(sighting.before)
        let after = pairs(sighting.after)
        return (0..<max(before.count, after.count)).map { index in
            LearnedEntry.Context(
                left: index < before.count ? before[index] : [], right: index < after.count ? after[index] : [],
                bundleID: nil, date: now)
        }
    }

    private static let arrow: Character = "→"

    /// How `learned.json` names a pair, which both devices can work out for themselves.
    static func key(heard: String, intended: String) -> String {
        LearnedEntry.makeID(heard: heard, intended: intended)
    }

    /// A sync identifier any device derives from the pair, so two never disagree about it.
    static func stableID(forKey key: String) -> String {
        PhoneSyncText.stableID("yap.learned.v1", key)
    }

    /// Reverts outweigh sightings: the user keeps undoing this correction.
    static func isDemoted(_ entry: LearnedEntry) -> Bool {
        entry.reverts >= 2 || Double(entry.reverts) > Double(entry.count) / 3
    }

    /// What this Mac stands behind: every active correction, and one an iPhone sent that is still
    /// gathering sightings here. A forgotten or reverted one is left out, which removes it.
    static func items(in store: LearnedStore, table: PhoneSyncTable) -> [(key: String, value: String)] {
        store.entries.compactMap { entry in
            guard valid(heard: entry.heard, intended: entry.intended) else { return nil }
            switch entry.status {
            case .active: return (entry.id, entry.heard)
            case .pending: return !isDemoted(entry) && table.isLive(key: entry.id) ? (entry.id, entry.heard) : nil
            case .muted: return nil
            }
        }
    }

    /// One line without control characters. Anything too long stays too long and is turned
    /// down whole: half a correction is a different correction.
    static func cleaned(_ raw: String) -> String {
        PhoneSyncText.clean(raw, limit: PhoneSyncLimits.correction + 1)
    }

    private static func valid(heard: String, intended: String) -> Bool {
        !heard.isEmpty && !intended.isEmpty && heard != intended
            && heard.count <= PhoneSyncLimits.correction && intended.count <= PhoneSyncLimits.correction
            && !heard.contains(arrow) && !intended.contains(arrow)
    }

    /// How this Mac would use a pair, or nil when its own learner would never take it: a change
    /// of meaning, grammar, a stop-word, plain numbers, or words its matcher cannot find.
    static func kind(heard: String, intended: String) -> LearnedKind? {
        guard valid(heard: heard, intended: intended), heard.count >= 2, intended.count >= 2 else { return nil }
        let removed = EditDiff.tokens(in: heard).map(\.text)
        let inserted = EditDiff.tokens(in: intended).map(\.text)
        guard (1...maxWords).contains(removed.count), (1...maxWords).contains(inserted.count),
              removed.joined(separator: " ") == heard
        else { return nil }
        let numeric: (String) -> Bool = { $0.allSatisfy { $0.isNumber || $0 == "." } }
        guard !numeric(heard), !numeric(intended) else { return nil }
        let single = removed.count == 1 && inserted.count == 1
        if single, EditDiff.isMeaningReversal(heard, intended) || EditDiff.isInflectionOnly(heard, intended) {
            return nil
        }
        // A capital on an everyday word is grammar, not a mishearing.
        if heard.lowercased() == intended.lowercased(), EditDiff.isEverydayIntended(intended) { return nil }
        if inserted.count == 1, EditDiff.stopWords.contains(intended.lowercased()) { return nil }
        if removed.count == 1, EditDiff.stopWords.contains(heard.lowercased()),
           EditDiff.isEverydayIntended(intended) || intended.count < 3
        {
            return nil
        }
        guard EditDiff.isPlausibleCorrection(wrong: heard, right: intended) else { return nil }
        return EditDiff.classify(removed: removed, inserted: inserted)
    }

    static func record(from hint: PhoneSyncCorrectionHint) -> PhoneSyncRecord? {
        guard hint.updatedAt.isFinite, hint.updatedAt >= 0 else { return nil }
        let heard = cleaned(hint.heard)
        let intended = cleaned(hint.intended)
        let usable = valid(heard: heard, intended: intended)
        let pairKey = usable ? key(heard: heard, intended: intended) : ""
        let given = PhoneSyncLimits.identifier(hint.id)
        if hint.deleted {
            // A removal is known by its identifier, or failing that by the pair it names.
            guard let id = given ?? (usable ? stableID(forKey: pairKey) : nil) else { return nil }
            return PhoneSyncRecord(id: id, key: pairKey, value: heard, updatedAt: hint.updatedAt, deleted: true)
        }
        guard usable, kind(heard: heard, intended: intended) != nil else { return nil }
        return PhoneSyncRecord(
            id: given ?? stableID(forKey: pairKey), key: pairKey, value: heard, updatedAt: hint.updatedAt,
            deleted: false)
    }

    /// The two halves of a key: what was heard, lowercased, and what was meant.
    static func pair(forKey key: String) -> (heard: String, intended: String)? {
        guard let split = key.firstIndex(of: arrow) else { return nil }
        let heard = String(key[..<split])
        let intended = String(key[key.index(after: split)...])
        return heard.isEmpty || intended.isEmpty ? nil : (heard, intended)
    }

    /// 0…1: sightings count for a correction, reverts and untouched keeps against it.
    static func confidence(_ entry: LearnedEntry) -> Double {
        let evidence = Double(max(0, entry.count)) + (entry.userPromoted ? 3 : 0)
        let doubt = 1 + Double(entry.reverts) * 1.5 + (entry.kind.isContextual ? Double(entry.kept) * 0.25 : 0)
        var score = evidence / (evidence + doubt)
        if entry.status != .active { score *= 0.5 }
        return (min(1, max(0, score)) * 100).rounded() / 100
    }

    static func hint(from record: PhoneSyncRecord, entry: LearnedEntry?) -> PhoneSyncCorrectionHint {
        let named = pair(forKey: record.key)
        let heard = record.value.isEmpty ? (named?.heard ?? "") : record.value
        guard !record.deleted, let entry else {
            return PhoneSyncCorrectionHint(
                id: record.id, heard: heard, intended: named?.intended ?? "", updatedAt: record.updatedAt,
                deleted: true)
        }
        // A correction that is safe everywhere needs no context, so none is sent.
        let around: (before: [String], after: [String]) = entry.kind.isContextual ? context(of: entry) : ([], [])
        return PhoneSyncCorrectionHint(
            id: record.id, heard: entry.heard, intended: entry.intended, kind: entry.kind.rawValue,
            confidence: confidence(entry), count: entry.count,
            contextBefore: around.before.isEmpty ? nil : around.before,
            contextAfter: around.after.isEmpty ? nil : around.after, updatedAt: record.updatedAt, deleted: false)
    }

    /// Takes what an iPhone changed into `store`. Returns the keys this Mac turned down: a pair
    /// the user forgot here stays forgotten, and one they keep reverting stays off.
    static func apply(
        _ edits: [PhoneSyncTable.Edit], sightings: [String: Sighting], to store: inout LearnedStore, now: Date
    ) -> Set<String> {
        var declined = Set<String>()
        for edit in edits {
            switch edit {
            case .remove(let key):
                if let existing = store.entry(id: key), existing.status != .muted { store.forget(id: key) }
            case .set(let key, let value):
                guard let named = pair(forKey: key) else {
                    declined.insert(key)
                    continue
                }
                let sighting = sightings[key]
                let seen = min(maxSightings, max(1, sighting?.count ?? 1))
                if let index = store.entries.firstIndex(where: { $0.id == key }) {
                    var entry = store.entries[index]
                    guard entry.status != .muted, !isDemoted(entry) else {
                        declined.insert(key)
                        continue
                    }
                    guard entry.status == .pending else { continue }
                    entry.count = max(entry.count, seen)
                    entry.lastSeen = max(entry.lastSeen, now)
                    if entry.contexts.isEmpty, entry.kind.isContextual, let sighting {
                        entry.contexts = contexts(from: sighting, now: now)
                    }
                    if store.isEligible(entry, userVocabulary: []) { entry.status = .active }
                    store.entries[index] = entry
                } else {
                    let heard = value.lowercased() == named.heard ? value : named.heard
                    guard let kind = kind(heard: heard, intended: named.intended) else {
                        declined.insert(key)
                        continue
                    }
                    var entry = LearnedEntry(
                        heard: heard, intended: named.intended, kind: kind, count: seen,
                        contexts: kind.isContextual ? sighting.map { contexts(from: $0, now: now) } ?? [] : [],
                        firstSeen: now, lastSeen: now)
                    guard entry.id == key else {
                        declined.insert(key)
                        continue
                    }
                    if store.isEligible(entry, userVocabulary: []) { entry.status = .active }
                    store.entries.append(entry)
                }
            }
        }
        guard !edits.isEmpty else { return declined }
        // The store holds a fixed number of entries, so adding one may push another out.
        store.prune(now: now)
        for case .set(let key, _) in edits where store.entry(id: key) == nil { declined.insert(key) }
        return declined
    }
}

enum PhoneSyncLimits {
    static let identifierLength = 128
    /// The longest `heard` or `intended` of a learned correction, as in Settings.
    static let correction = 128
    static let phrase = 200
    static let replacement = 4000
    static let expansion = 20_000
    static let dictationText = 100_000
    static let deviceName = 64
    static let entriesPerList = 5000

    static func identifier(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= identifierLength,
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return trimmed
    }
}

/// The LWW tables, kept in `phone-sync-state.json` (mode 0600) next to the paired devices.
struct PhoneSyncState: Codable, Equatable, Sendable {
    var version = 1
    var vocabulary = PhoneSyncTable()
    var snippets = PhoneSyncTable()
    var learned = PhoneSyncTable()

    init() {}

    /// A file written before learned corrections were synced has no `learned` table.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        vocabulary = try c.decodeIfPresent(PhoneSyncTable.self, forKey: .vocabulary) ?? PhoneSyncTable()
        snippets = try c.decodeIfPresent(PhoneSyncTable.self, forKey: .snippets) ?? PhoneSyncTable()
        learned = try c.decodeIfPresent(PhoneSyncTable.self, forKey: .learned) ?? PhoneSyncTable()
    }

    static func load(from url: URL) -> PhoneSyncState {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PhoneSyncState.self, from: $0) }
            ?? PhoneSyncState()
    }

    func save(to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        PhoneSyncFiles.writePrivate(data, to: url)
    }
}

// MARK: - Dictations

enum PhoneSyncDictations {
    static let iPhoneSources: Set<String> = ["keyboard", "app", "actionButton"]
    /// How far back in `history.jsonl` a sync looks.
    static let historyScanLimit = 1000

    private static let formatterLock = NSLock()
    private static let formatter = ISO8601DateFormatter()

    static func timestamp(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return formatter.string(from: date)
    }

    /// The identifier this Mac gives one of its own dictations.
    static func localID(for entry: HistoryEntry) -> String {
        PhoneSyncText.stableID("yap.dictation.v1", entry.at, entry.text)
    }

    /// This Mac's newest dictations since `since`, oldest first, without the ones that came from
    /// `deviceId` in the first place.
    static func outbound(
        from history: [HistoryEntry], since: Double, excludingDevice deviceId: String,
        limit: Int = PhoneSyncProtocol.maxDictations
    ) -> [YapSyncDictation] {
        // History is stamped to the second, so a dictation made in the same second as the last
        // sync would otherwise be skipped for good. Sending one twice is harmless: same id.
        let threshold = since > 0 ? since.rounded(.down) - 1 : -Double.infinity
        var picked: [YapSyncDictation] = []
        for entry in history {
            guard let date = entry.date else { continue }
            let createdAt = date.timeIntervalSince1970
            guard createdAt >= threshold else { continue }
            if let origin = entry.syncDevice, PhoneSyncText.sameID(origin, deviceId) { continue }
            let text = entry.text
            guard !text.isEmpty else { continue }
            picked.append(YapSyncDictation(
                id: entry.syncId ?? localID(for: entry), text: text, rawText: entry.raw ?? text,
                createdAt: createdAt, source: entry.syncId == nil ? "mac" : (entry.syncSource ?? "app"),
                wordCount: PhoneSyncText.wordCount(text)))
        }
        picked.sort { $0.createdAt > $1.createdAt }
        return picked.prefix(max(0, limit)).reversed()
    }

    /// History lines for what an iPhone sent. Leaves out anything that started on this Mac.
    static func inbound(
        _ dictations: [YapSyncDictation], from device: PhoneSyncDevice, knownLocalIDs: Set<String>, now: Date
    ) -> [HistoryEntry] {
        var seen = Set<String>()
        var entries: [HistoryEntry] = []
        for dictation in dictations.prefix(PhoneSyncLimits.entriesPerList) {
            guard let id = PhoneSyncLimits.identifier(dictation.id), seen.insert(id.lowercased()).inserted,
                  dictation.source != "mac", !knownLocalIDs.contains(id.lowercased()),
                  dictation.createdAt.isFinite, dictation.createdAt > 0
            else { continue }
            let text = String(dictation.text.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(PhoneSyncLimits.dictationText))
            guard !text.isEmpty else { continue }
            let raw = String(dictation.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(PhoneSyncLimits.dictationText))
            // A phone whose clock runs ahead must not plant dictations in the future.
            let created = min(Date(timeIntervalSince1970: dictation.createdAt), now)
            entries.append(HistoryEntry(
                at: timestamp(created), text: text, raw: raw.isEmpty || raw == text ? nil : raw,
                audioSeconds: nil, transcribeMs: nil, delivery: "iPhone",
                syncId: id, syncDevice: device.deviceId,
                syncSource: iPhoneSources.contains(dictation.source) ? dictation.source : "app"))
        }
        return entries
    }

    /// The history line for a dictation that was pasted here the moment it was made. It carries
    /// the iPhone's identifier, so the same dictation arriving in a later sync is not added again.
    static func pasted(
        id: String, text: String, rawText: String?, source: String, from device: PhoneSyncDevice,
        deviceName: String, appBundleID: String?, now: Date
    ) -> HistoryEntry {
        let raw = rawText.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(PhoneSyncLimits.dictationText)) } ?? ""
        let cleaned = PhoneSyncText.clean(deviceName, limit: PhoneSyncLimits.deviceName)
        let name = cleaned.isEmpty ? device.deviceName : cleaned
        return HistoryEntry(
            at: timestamp(now), text: text, raw: raw.isEmpty || raw == text ? nil : raw,
            audioSeconds: nil, transcribeMs: nil, delivery: "Pasted from \(name.isEmpty ? "iPhone" : name)",
            appBundleID: appBundleID, syncId: id, syncDevice: device.deviceId,
            syncSource: iPhoneSources.contains(source) ? source : "actionButton")
    }
}

// MARK: - Recent turns

enum PhoneSyncTurns {
    /// The last half hour of Ambient and meeting turns, oldest first. With the Ambient Vault on
    /// nothing is returned at all, and a vault-encrypted session is never read.
    static func recent(
        now: Date = Date(),
        activeMeeting: LiveMeetingRecapInput? = nil,
        liveAmbient: LiveAmbientRecapInput? = nil,
        meetingsRoot: URL = MeetingStore.rootDirectory,
        ambientVaultEnabled: Bool,
        isSessionEncrypted: (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) }
    ) -> [YapSyncAmbientTurn] {
        guard !ambientVaultEnabled, liveAmbient?.isVaultLocked != true else { return [] }
        let collected = QuickRecapCollector.collectTurns(
            windowSeconds: PhoneSyncProtocol.ambientWindow, now: now, activeMeeting: activeMeeting,
            liveAmbient: liveAmbient, meetingsRoot: meetingsRoot, ambientVaultEnabled: false,
            isSessionEncrypted: isSessionEncrypted)
        return collected.turns.suffix(PhoneSyncProtocol.maxAmbientTurns).map { turn in
            let name = turn.id.hasPrefix("live-mtg-") ? String(turn.id.dropFirst("live-mtg-".count)) : turn.id
            return YapSyncAmbientTurn(
                id: PhoneSyncText.stableID("yap.turn.v1", name), speaker: turn.speakerLabel, text: turn.text,
                timestamp: turn.timestamp.timeIntervalSince1970, source: turn.isAmbient ? "ambient" : "meeting")
        }
    }
}

// MARK: - HTTP

struct PhoneSyncHTTPRequest: Equatable, Sendable {
    var method: String
    var path: String
    /// Header names lowercased.
    var headers: [String: String] = [:]
    var body = Data()
    /// What followed `?` in the request target, as it was sent. Nil when there was none.
    var query: String?
    /// The paired iPhone whose key opened this request. Set by `respondSealed` once it has, and
    /// by nothing that reads a socket.
    var openedFor: PhoneSyncDevice?
}

struct PhoneSyncHTTPResponse: Equatable, Sendable {
    static let jsonContentType = "application/json; charset=utf-8"

    var status: Int
    var body: Data
    var headers: [String: String] = [:]
    var contentType = PhoneSyncHTTPResponse.jsonContentType
    /// Everything is `no-store` except cover art, which the iPhone may keep and revalidate.
    var cacheControl = "no-store"

    /// Bytes that are not JSON: a cover image, with the validator the iPhone sends back later.
    static func binary(_ body: Data, contentType: String, etag: String, cacheControl: String) -> PhoneSyncHTTPResponse {
        PhoneSyncHTTPResponse(
            status: 200, body: body, headers: ["ETag": etag], contentType: contentType, cacheControl: cacheControl)
    }

    /// `304 Not Modified`: the copy the caller holds is still the one. Never has a body.
    static func notModified(etag: String, cacheControl: String) -> PhoneSyncHTTPResponse {
        PhoneSyncHTTPResponse(status: 304, body: Data(), headers: ["ETag": etag], cacheControl: cacheControl)
    }

    static func json<Value: Encodable>(_ status: Int, _ value: Value, headers: [String: String] = [:])
        -> PhoneSyncHTTPResponse
    {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return PhoneSyncHTTPResponse(status: status, body: body, headers: headers)
    }

    static func error(_ status: Int, _ message: String, headers: [String: String] = [:]) -> PhoneSyncHTTPResponse {
        json(status, YapSyncError(error: message), headers: headers)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 426: return "Upgrade Required"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        case 505: return "HTTP Version Not Supported"
        default: return "Error"
        }
    }

    /// The bytes to put on the wire. Every response closes its connection.
    func serialized() -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        // A 304 describes no body of its own, so it carries neither a type nor a length.
        let hasBody = status != 304
        if hasBody {
            head += "Content-Type: \(contentType)\r\n"
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "Cache-Control: \(cacheControl)\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
            head += "\(name): \(value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        if hasBody { data.append(body) }
        return data
    }
}

/// Collects one HTTP/1.1 request from a socket. Anything it does not fully understand is refused:
/// no chunked bodies, no folded headers, no conflicting lengths, nothing over the size limits.
struct PhoneSyncHTTPAccumulator {
    enum Result: Equatable {
        case incomplete
        case request(PhoneSyncHTTPRequest)
        case failure(status: Int, message: String)
        /// The request is turned down for who sent it, in the engine's own words.
        case refusal(PhoneSyncHTTPResponse)
    }

    /// The most body bytes a request may announce, asked once its request line and headers are
    /// read and before any of its body is.
    typealias BodyLimit = (PhoneSyncHTTPRequest) -> Int
    /// What a request would be told whatever its body held (a web page 403, an unpaired caller
    /// 401), nil when nothing. Asked of every request the moment its headers are read and before
    /// one byte of its body is waited for or kept, so who is asking is settled before how much
    /// they sent, or whether they send it at all.
    typealias SenderRefusal = (PhoneSyncHTTPRequest) -> PhoneSyncHTTPResponse?

    private struct Head {
        var request: PhoneSyncHTTPRequest
        var bodyStart: Int
        var contentLength: Int
    }

    /// Why a request is turned away as soon as its headers are read, before any of its body.
    struct Refusal: Equatable, Sendable {
        var status: Int
        var message: String
    }

    /// Asked once, when the headers of a request to `/v1/media` have arrived: nil when the
    /// caller is a paired iPhone, otherwise what to tell it. Only a caller let through here may
    /// send the 10 MB body photos are allowed. With nothing to ask, nobody may.
    typealias Admission = @Sendable (PhoneSyncHTTPRequest) -> Refusal?

    private var buffer = Data()
    private var head: Head?
    private var finished: Result?
    private let bodyLimit: BodyLimit?
    private let refusal: SenderRefusal?
    private let admission: Admission?

    /// Without `bodyLimit` every request is held to `PhoneSyncProtocol.maxBodyBytes`, but for a
    /// photo `admission` let through. Without `refusal` nobody is turned away for who they are
    /// until the whole request is in. Without `admission` a photo gets no more room than
    /// anything else.
    init(bodyLimit: BodyLimit? = nil, refusal: SenderRefusal? = nil, admission: Admission? = nil) {
        self.bodyLimit = bodyLimit
        self.refusal = refusal
        self.admission = admission
    }

    /// The body length the request announced, once its headers are read.
    var announcedBodyBytes: Int? { head?.contentLength }

    /// How many bytes are being held. Once a request is refused this stops growing.
    var bufferedBytes: Int { buffer.count }

    /// The request line and headers of a request answered 413 for the body it announced, and of
    /// no other. The server asks who sent it: only a paired iPhone is read from any longer.
    private(set) var oversized: PhoneSyncHTTPRequest?

    mutating func append(_ data: Data) -> Result {
        if let finished { return finished }
        buffer.append(data)
        let result = advance()
        if result != .incomplete {
            finished = result
            // The request holds its own copy of the body; up to 16 MB is not kept twice.
            buffer = Data()
        }
        return result
    }

    private mutating func advance() -> Result {
        if head == nil {
            let window = buffer.prefix(PhoneSyncProtocol.maxHeaderBytes + 4)
            guard let terminator = window.range(of: Data("\r\n\r\n".utf8)) else {
                return buffer.count > PhoneSyncProtocol.maxHeaderBytes
                    ? .failure(status: 431, message: "Request headers are too large") : .incomplete
            }
            let bytes = buffer.subdata(in: buffer.startIndex..<terminator.lowerBound)
            switch Self.parseHead(bytes, bodyLimit: bodyLimit, refusal: refusal, admission: admission) {
            case .failure(let status, let message):
                return .failure(status: status, message: message)
            case .refusal(let response):
                return .refusal(response)
            case .tooLarge(let request, let limit):
                oversized = request
                return .failure(status: 413, message: Self.tooLargeMessage(limit: limit))
            case .success(let request, let contentLength):
                head = Head(
                    request: request, bodyStart: terminator.upperBound - buffer.startIndex,
                    contentLength: contentLength)
            }
        }
        guard let head else { return .incomplete }
        let available = buffer.count - head.bodyStart
        guard available >= head.contentLength else { return .incomplete }
        var request = head.request
        let start = buffer.startIndex + head.bodyStart
        request.body = buffer.subdata(in: start..<(start + head.contentLength))
        return .request(request)
    }

    /// What a 413 says. A limit under a megabyte is given in KB: "0 MB" tells nobody anything.
    static func tooLargeMessage(limit: Int) -> String {
        limit >= 1024 * 1024
            ? "Request body is larger than \(limit / (1024 * 1024)) MB"
            : "Request body is larger than \(limit / 1024) KB"
    }

    private enum HeadResult {
        case success(PhoneSyncHTTPRequest, contentLength: Int)
        case failure(status: Int, message: String)
        case refusal(PhoneSyncHTTPResponse)
        /// The body it announced is over `limit`, and nothing else is wrong with who sent it.
        case tooLarge(PhoneSyncHTTPRequest, limit: Int)
    }

    private static let tokenCharacters = CharacterSet(
        charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    private static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy(tokenCharacters.contains)
    }

    private static func parseHead(
        _ data: Data, bodyLimit: BodyLimit?, refusal: SenderRefusal?, admission: Admission?
    ) -> HeadResult {
        guard let text = String(data: data, encoding: .utf8),
              text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F || $0 == "\r" || $0 == "\n" || $0 == "\t" })
        else { return .failure(status: 400, message: "Malformed request") }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.contains("\n"), !requestLine.contains("\r") else {
            return .failure(status: 400, message: "Malformed request")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, isToken(parts[0]) else {
            return .failure(status: 400, message: "Malformed request line")
        }
        guard parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else {
            return .failure(status: 505, message: "Unsupported HTTP version")
        }
        let target = parts[1]
        guard target.hasPrefix("/"), target.count <= 2048, !target.contains("\t") else {
            return .failure(status: 400, message: "Malformed request target")
        }
        let path = String(target.prefix { $0 != "?" && $0 != "#" })
        var query: String?
        if let mark = target.firstIndex(where: { $0 == "?" || $0 == "#" }), target[mark] == "?" {
            query = String(target[target.index(after: mark)...].prefix { $0 != "#" })
        }

        var headers: [String: String] = [:]
        guard lines.count - 1 <= 100 else {
            return .failure(status: 431, message: "Too many request headers")
        }
        for line in lines.dropFirst() {
            guard !line.contains("\n"), !line.contains("\r"), let colon = line.firstIndex(of: ":") else {
                return .failure(status: 400, message: "Malformed header")
            }
            let name = String(line[..<colon])
            // A name with spaces or a line that starts with one is a folded or smuggled header.
            guard isToken(name) else { return .failure(status: 400, message: "Malformed header") }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            let key = name.lowercased()
            if let existing = headers[key] {
                guard key != "content-length" && key != "authorization" && key != "host" else {
                    return .failure(status: 400, message: "Repeated \(name) header")
                }
                headers[key] = existing + ", " + value
            } else {
                headers[key] = value
            }
        }
        guard headers["transfer-encoding"] == nil else {
            return .failure(status: 501, message: "Chunked requests are not supported")
        }

        let method = parts[0]
        let request = PhoneSyncHTTPRequest(method: method, path: path, headers: headers, query: query)
        // Photos for `/v1/media` may be larger than everything else, but only from a paired
        // iPhone. Who is asking is settled here, from the headers alone, so a stranger is
        // answered at once and none of what it sends after them is kept.
        var admitted = false
        if path == PhoneSyncMedia.path, let admission {
            if let refusal = admission(request) {
                return .failure(status: refusal.status, message: refusal.message)
            }
            admitted = true
        }
        // The same for everything else only a paired iPhone may ask for, and for a web page
        // asking for anything: answered now, whatever length was announced. A caller that says
        // a megabyte is coming and sends none of it is not waited for, so it never has one of
        // the server's few places for longer than it takes to say no.
        if let response = refusal?(request) { return .refusal(response) }
        var contentLength = 0
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.count <= 10, raw.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }),
                  let length = Int(raw)
            else { return .failure(status: 400, message: "Malformed Content-Length") }
            // One limit for each route: a photo from a caller already let through, audio from
            // whoever `bodyLimit` knows as a paired iPhone, and 2 MB for everything else.
            let limit = admitted
                ? PhoneSyncMedia.bodyLimit(forPath: path, method: method, authorized: true)
                    + PhoneSyncEngine.sealedAllowance(for: request)
                : bodyLimit?(request) ?? PhoneSyncProtocol.maxBodyBytes
            // Only a caller `refusal` let through gets this far, so only it is told about size.
            guard length <= limit else { return .tooLarge(request, limit: limit) }
            contentLength = length
        } else if method == "POST" || method == "PUT" || method == "PATCH" {
            return .failure(status: 411, message: "Content-Length is required")
        }
        return .success(request, contentLength: contentLength)
    }
}

// MARK: - Engine

/// What reached the server: the address the iPhone dialed (so pairing can hand it back), and
/// this Mac's Tailscale address when it has one (pairing and syncing both report it).
struct PhoneSyncConnectionInfo: Equatable, Sendable {
    var localHost: String?
    var port: UInt16
    var tailscaleHost: String?
    /// Between two link-local addresses, as everything over peer-to-peer Wi-Fi is. Anyone close
    /// by can be at the other end.
    var isLinkLocal = false
    /// Over peer-to-peer Wi-Fi, or a link that cannot be told from it: on no network they share.
    var isPeerToPeer = false
    /// Both ends have an address on the same small local network, so they are in the same place.
    var isSameNetwork = false
}

/// Answers every endpoint. Knows nothing about sockets, so tests can drive it directly.
final class PhoneSyncEngine: @unchecked Sendable {
    struct Host {
        var readConfig: @MainActor () -> Config
        var applyConfig: @MainActor (Config) -> Void
        var historyURL: URL = Paths.history
        /// Dictations from an iPhone were added to history.
        var historyChanged: @MainActor () -> Void = {}
        /// Recent Ambient and meeting turns, already cleared against the Ambient Vault.
        var recentTurns: (Date) async -> [YapSyncAmbientTurn] = { _ in [] }
        var macName: () -> String = { PhoneSyncNetwork.macName }
        /// What tells this Mac from another one with the same name. Only a paired iPhone hears it.
        var macId: () -> String = { PhoneSyncNetwork.macID }
        var fallbackHost: () -> String? = { PhoneSyncNetwork.addresses().preferred }
        var now: () -> Date = Date.init
        /// What has keyboard focus on this Mac. Until the app supplies the real thing there is
        /// nowhere to paste, so an engine built without it can never type.
        var pasteEnvironment: PhoneSyncPasteEnvironment = .nowhere
        /// Types text into the focused input. True when it went in.
        var insertPaste: @MainActor (String, Config) -> Bool = { _, _ in false }
        /// The pause between looks at an app that is still describing itself.
        var pasteSettleDelay: TimeInterval = 0.15
        /// `learned.json` as the app holds it. Nil means learned corrections are not synced.
        var readLearned: (@MainActor () -> LearnedStore)? = nil
        /// Takes the store back after an iPhone changed it.
        var applyLearned: @MainActor (LearnedStore) -> Void = { _ in }
        /// Where Vibes and cover art are read from, and what the Ambient Vault withholds. Asked
        /// once per request; until the app supplies the real thing, all of Ambient is withheld.
        var vibesEnvironment: () async -> PhoneSyncVibesEnvironment = { PhoneSyncVibesEnvironment() }
        /// This Mac's speech models and local LLM, for compute offload.
        var compute = PhoneSyncComputeHost()
        /// What this Mac's other models do for a paired iPhone. Closed until the app says otherwise.
        var parity = PhoneSyncParityHost()
        /// Makima's computer control, for what an iPhone asks of her. Off and locked until the app says otherwise.
        var makima = PhoneSyncMakimaHost()
        /// The meeting or Ambient session on this Mac, for an iPhone to watch and steer.
        var remote = PhoneSyncRemoteHost()
        /// This Mac's saved meetings, to be listened to on an iPhone. Closed until the app says otherwise.
        var meetingAudio = PhoneSyncMeetingAudioHost()
        /// What is selected on this Mac, for Reach. Until the app supplies the real thing there
        /// is nothing to read.
        var selectionEnvironment: PhoneSyncSelectionEnvironment = .nowhere
        /// Ambient Trace. Nil answers as a Mac from before there was one.
        var trace: PhoneSyncTraceHost? = nil
        /// Who the user of this Mac is, for an iPhone to be too. Nil answers as a Mac from before that.
        var yapperID: YapperHandoffHost? = nil
        /// A paired iPhone's resource samples were just kept, so Settings → Models can
        /// show them.
        var phoneTelemetryReceived: @MainActor (PhoneResourceDeviceInfo) -> Void = { _ in }
        /// Take nothing in the clear from any paired iPhone, not even one that has never sealed
        /// anything. Off, since Build 12 cannot.
        var requireEncryption = false
        /// Whether an iPhone that knows the PIN may pair. Nil asks at this Mac, with the match
        /// code the iPhone shows as well: see `PhoneSyncPairingApprovals`.
        var approvePairing: (@Sendable (PhoneSyncPairingRequest) async -> Bool)?
        /// Who is too old to sync with this Mac. Lenient, one that says nothing about its version is
        /// let in, and this Mac says nothing about its own. The app is strict.
        var versionGate = YapSyncVersionGate.lenient
        /// Yap's own version, as an iPhone shows it.
        var appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        /// Yap's updater, for a paired iPhone to follow and to start. Nil: this Mac cannot be asked.
        var updates: PhoneSyncUpdateHost?
    }

    let pairing: PhoneSyncPairing
    let devices: PhoneSyncDeviceStore
    /// Photos an iPhone sends to `POST /v1/media`. See `PhoneSyncMedia.swift`.
    let media = PhoneSyncMediaStore()
    /// Called (on any thread) when the pairing code or the paired devices changed.
    var onChange: (() -> Void)?

    let host: Host
    private let stateURL: URL
    private let diagnosticLog: PhoneSyncDiagnosticLog
    /// Resource samples paired iPhones send to `POST /v1/telemetry`.
    let telemetry: PhoneResourceTelemetryStore
    /// Main thread only.
    private var state: PhoneSyncState?
    /// Pastes already typed, oldest first, with the app each went into. Main thread only.
    private var pasted: [(key: String, appName: String?)] = []
    /// Vibes and cover art, read when an iPhone asks and at no other time.
    let vibes = PhoneSyncVibesStore()
    /// Transcriptions and polishes in flight for paired iPhones.
    let computeJobs = PhoneSyncComputeJobs()
    /// Voice isolation and cover art. In the same slot as transcribing, so neither runs beside it.
    private(set) lazy var parity = PhoneSyncParityHandler(host: host.parity, jobs: computeJobs)
    /// Saved meetings, a piece at a time. See `PhoneSyncMeetingAudio.swift`.
    private(set) lazy var meetingAudio = PhoneSyncMeetingAudioHandler(host: host.meetingAudio)
    /// One command at a time, and none of them needs a model.
    private(set) lazy var remoteMakima = PhoneSyncRemoteMakimaHandler(host: host.makima, macName: macName)
    /// Audio paired iPhones are sending a piece at a time. See `PhoneSyncCompute.swift`.
    let streams: PhoneSyncStreamStore
    /// What paired iPhones changed on this Mac, and the way back. Beside the sync state.
    let ledger: SyncProvenanceLedger
    /// Which sealed requests have been taken already. See `PhoneSyncE2EEEngine.swift`.
    let sealedWindow = PhoneSyncE2EE.ReplayWindow()
    /// Which paired iPhones cannot sync until one of the two is updated. See `PhoneSyncUpdates.swift`.
    let versions = PhoneSyncVersionBook()
    let approvals = PhoneSyncPairingApprovals()
    let chatProgress = PhoneSyncChatProgress()
    let identity: PhoneSyncIdentity
    private let persistQueue = DispatchQueue(label: "yap.phone-sync.state", qos: .utility)

    init(
        host: Host,
        devices: PhoneSyncDeviceStore = PhoneSyncDeviceStore(),
        stateURL: URL = Paths.support.appendingPathComponent("phone-sync-state.json"),
        pairing: PhoneSyncPairing? = nil,
        diagnosticLog: PhoneSyncDiagnosticLog = PhoneSyncDiagnosticLog(),
        telemetry: PhoneResourceTelemetryStore = PhoneResourceTelemetryStore()
    ) {
        self.host = host
        self.devices = devices
        self.stateURL = stateURL
        self.diagnosticLog = diagnosticLog
        self.telemetry = telemetry
        ledger = SyncProvenanceLedger(
            directory: stateURL.deletingLastPathComponent().appendingPathComponent("sync-ledger", isDirectory: true),
            now: host.now)
        self.pairing = pairing ?? PhoneSyncPairing(now: host.now)
        streams = PhoneSyncStreamStore(now: host.now)
        identity = PhoneSyncIdentity(url: stateURL.deletingLastPathComponent().appendingPathComponent("phone-sync-identity"))
        approvals.onChange = { [weak self] in self?.onChange?() }
        media.onKept = { [ledger] id, device in
            // A photo that is here is kept whether or not the history could say so.
            _ = try? ledger.record(
                peer: SyncPeer(id: device.deviceId, name: device.deviceName, kind: .iPhone),
                items: [SyncLedgerDiff.moment(id: id)], protocolVersion: PhoneSyncProtocol.version)
        }
    }

    var macName: String { PhoneSyncText.clean(host.macName(), limit: 64) }
    var macId: String { PhoneSyncText.clean(host.macId(), limit: 64) }

    func respond(to request: PhoneSyncHTTPRequest, connection: PhoneSyncConnectionInfo) async -> PhoneSyncHTTPResponse {
        // Yap on iPhone never sends `Origin`; a web page does. That keeps a page open in some
        // browser on this network from guessing codes or probing the server.
        guard request.headers["origin"] == nil else { return .error(403, "Forbidden") }
        if Self.needsPairedDevice(request.path) || Self.isSealed(request), !devices.isReadable { return Self.devicesUnreadable }
        // Opened, answered by this same function, and the answer sealed.
        if Self.isSealed(request) { return await respondSealed(to: request, connection: connection) }
        if connection.isPeerToPeer, request.openedFor == nil, Self.needsPairedDevice(request.path) {
            return Self.needsEncryption
        }
        if let refusal = versionRefusal(request) { return refusal }
        switch request.path {
        case "/v1/ping":
            guard request.method == "GET" else { return .error(405, "Method not allowed", headers: ["Allow": "GET"]) }
            let ready = await MainActor.run {
                host.readConfig().phoneSyncComputeEnabled && host.compute.isReady()
            }
            // Busy counts as unavailable, so an iPhone goes straight to another Mac or works on
            // the device rather than send its audio here to hear `busy`.
            let computeAvailable = ready ? !(await computeIsBusy()) : false
            return .json(200, YapSyncPing(
                macName: macName, pairingActive: pairing.isActive, computeAvailable: computeAvailable, peer: reportedPeer))
        case YapMacUpdateReport.statusPath, YapMacUpdateReport.triggerPath:
            return await respondToUpdate(request)
        case "/v1/pair":
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            return pair(request, connection: connection)
        case PhoneSyncPairV2.challengePath:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            return pairChallenge(request)
        case PhoneSyncPairV2.finishPath:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            return await pairFinish(request, connection: connection)
        case "/v1/sync":
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard let device = authenticate(request) else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            guard let payload = try? JSONDecoder().decode(YapSyncPayload.self, from: request.body) else {
                return .error(400, "Invalid JSON body")
            }
            do {
                return .json(200, try await sync(payload, device: device, connection: connection))
            } catch {
                Log.info("phone sync: nothing was synced, as no receipt could be kept (\(error.localizedDescription))")
                return .error(500, "Could not keep a record of this sync, so nothing was changed")
            }
        case "/v1/logs":
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard let device = authenticate(request) else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            guard let body = try? JSONDecoder().decode(PhoneSyncLogsRequest.self, from: request.body) else {
                return .error(400, "Invalid JSON body")
            }
            return .json(200, PhoneSyncLogsResponse(
                written: keepDiagnosticLogs(body.lines, deviceName: body.deviceName, device: device)))
        case PhoneSyncTelemetry.path:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard let device = authenticate(request) else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            // The socket holds a request to this before any of its body is read. Here once
            // more, for whoever hands the engine a request of its own making.
            guard request.body.count <= PhoneSyncTelemetry.maxBodyBytes else {
                return .error(413, PhoneSyncHTTPAccumulator.tooLargeMessage(limit: PhoneSyncTelemetry.maxBodyBytes))
            }
            guard let body = try? JSONDecoder().decode(PhoneSyncTelemetryRequest.self, from: request.body) else {
                return .error(400, "Invalid JSON body")
            }
            return await keepTelemetry(body, device: device)
        case AmbientTraceSyncRequest.path:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard let device = authenticate(request) else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await trace(request, device: device, connection: connection)
        case YapperHandoff.path:
            return await respondToHandoff(request)
        case let path where PhoneSyncParityExtraRoute.isServed(path):
            return await parity.respond(to: request, device: authenticate(request))
        case PhoneSyncMeetingAudio.playbackPath, PhoneSyncMeetingAudio.audioPath:
            return await meetingAudio.respond(to: request, device: authenticate(request))
        case PhoneSyncMedia.path:
            return await media.respond(to: request, device: authenticate(request), now: host.now())
        case "/v1/paste":
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard let device = authenticate(request) else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await paste(request, device: device)
        case "/v1/vibes":
            guard request.method == "GET" else { return .error(405, "Method not allowed", headers: ["Allow": "GET"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return .json(200, await vibes.manifest(
                environment: await host.vibesEnvironment(), macName: macName, now: host.now()))
        case PhoneSyncComputeRoute.capabilities:
            guard request.method == "GET" else { return .error(405, "Method not allowed", headers: ["Allow": "GET"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            let enabled = await MainActor.run { host.readConfig().phoneSyncComputeEnabled }
            return .json(200, await computeCapabilities(enabled: enabled))
        case PhoneSyncComputeRoute.transcribe:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await computeTranscribe(request)
        case PhoneSyncComputeRoute.polish:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await computePolish(request)
        case PhoneSyncComputeRoute.meetingTitle:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await computeMeetingTitle(request)
        case PhoneSyncComputeRoute.chat:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            // What Ambient heard is in it. An old pairing is no excuse: a Yap that can ask this can seal it.
            guard request.openedFor != nil else { return Self.needsEncryption }
            return await computeChat(request)
        case PhoneSyncComputeRoute.chatProgress:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            guard let device = request.openedFor else { return Self.needsEncryption }
            return await computeChatProgress(request, device: device)
        case PhoneSyncMakimaSearch.path:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            // What this Mac heard is in the answer.
            guard request.openedFor != nil else { return Self.needsEncryption }
            return await PhoneSyncMakimaSearch.respond(to: request, host: host.makima)
        case PhoneSyncParityRoute.makima:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            // Whoever listens on the network could read a token in the clear, and command this Mac with it.
            guard let device = request.openedFor else { return Self.needsEncryption }
            return await remoteMakima.respond(to: request, device: device)
        case PhoneSyncComputeRoute.streamChunk, PhoneSyncComputeRoute.streamFinish, PhoneSyncComputeRoute.streamCancel:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard let device = authenticate(request) else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await computeStream(request, device: device)
        case PhoneSyncRemoteRoute.status:
            guard request.method == "GET" else { return .error(405, "Method not allowed", headers: ["Allow": "GET"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await remoteStatus(request)
        case PhoneSyncRemoteRoute.action:
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await remoteAction(request)
        case PhoneSyncRemoteRoute.selection:
            guard request.method == "GET" else { return .error(405, "Method not allowed", headers: ["Allow": "GET"]) }
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            return await remoteSelection()
        default:
            // `DELETE /v1/media/<id>`: a photo taken back after Undo or Delete on the iPhone.
            if PhoneSyncMedia.isItemPath(request.path) {
                return await media.respondToDelete(request, device: authenticate(request))
            }
            guard request.path.hasPrefix(PhoneSyncArtwork.pathPrefix) else { return .error(404, "Not found") }
            guard request.method == "GET" else { return .error(405, "Method not allowed", headers: ["Allow": "GET"]) }
            // Nothing about an identifier is said to a caller that is not a paired iPhone.
            guard authenticate(request) != nil else {
                return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
            }
            let id = String(request.path.dropFirst(PhoneSyncArtwork.pathPrefix.count))
            guard PhoneSyncArtwork.isWellFormed(id) else { return .error(400, "Invalid artwork id") }
            return await vibes.artwork(
                id: id, ifNoneMatch: request.headers["if-none-match"],
                environment: await host.vibesEnvironment(), now: host.now())
        }
    }

    /// What the socket asks when the headers of a `/v1/media` request have arrived and none of
    /// its body has been kept: nil for a paired iPhone, otherwise the refusal to send at once.
    /// The same two checks `respond` makes, made early enough that an unpaired caller cannot
    /// have this Mac hold megabytes for it. Any thread.
    func mediaAdmission(of request: PhoneSyncHTTPRequest) -> PhoneSyncHTTPAccumulator.Refusal? {
        guard request.headers["origin"] == nil else { return .init(status: 403, message: "Forbidden") }
        guard authenticateHead(request) != nil else { return .init(status: 401, message: "Unauthorized") }
        return nil
    }

    /// The paired iPhone a whole request is from: the one whose key opened it, or the one whose
    /// token it carries, unless that iPhone seals what it sends.
    func authenticate(_ request: PhoneSyncHTTPRequest) -> PhoneSyncDevice? {
        if let device = request.openedFor { return device }
        guard !host.requireEncryption, let device = bearerDevice(request), device.e2eeVersion == nil else { return nil }
        return device
    }

    private func bearerDevice(_ request: PhoneSyncHTTPRequest) -> PhoneSyncDevice? {
        guard let header = request.headers["authorization"] else { return nil }
        let parts = header.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else { return nil }
        let token = String(parts[1])
        guard token.utf8.count == 64, token.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        else { return nil }
        return devices.authenticate(token: token)
    }

    /// Pairing as Build 12 and Android do it: the PIN and the token in the clear. For a network
    /// they are both on, and never for whoever happens to be close by.
    private func pair(_ request: PhoneSyncHTTPRequest, connection: PhoneSyncConnectionInfo) -> PhoneSyncHTTPResponse {
        guard !connection.isLinkLocal else { return Self.needsPairingV2 }
        let refusal = PhoneSyncHTTPResponse.error(403, "Invalid or expired pairing code")
        guard pairing.isActive else { return refusal }
        guard !pairing.isSpentOnV2 else { return Self.codeSpentOnV2 }
        guard let body = try? JSONDecoder().decode(YapSyncPairRequest.self, from: request.body),
              let deviceId = PhoneSyncLimits.identifier(body.deviceId)
        else { return .error(400, "Invalid JSON body") }
        guard pairing.redeem(body.pin) else {
            onChange?()
            return refusal
        }
        let cleaned = PhoneSyncText.clean(body.deviceName, limit: PhoneSyncLimits.deviceName)
        guard let token = try? devices.pair(
            deviceId: deviceId, deviceName: cleaned.isEmpty ? "iPhone" : cleaned, now: host.now())
        else {
            onChange?()
            return .error(500, "Could not save the pairing")
        }
        Log.info("phone sync: paired a new device")
        onChange?()
        return .json(200, pairResponse(token: token, connection: connection))
    }

    func pairResponse(token: String, connection: PhoneSyncConnectionInfo) -> YapSyncPairResponse {
        YapSyncPairResponse(
            token: token, macName: macName, host: connection.localHost ?? host.fallbackHost() ?? "",
            port: Int(connection.port), tailscaleHost: Self.tailscaleHost(connection), macId: macId, peer: reportedPeer)
    }

    /// The Tailscale address to report, and only ever a bare `100.64.0.0/10` address.
    private static func tailscaleHost(_ connection: PhoneSyncConnectionInfo) -> String? {
        connection.tailscaleHost.flatMap { PhoneSyncNetwork.isTailscaleIPv4($0) ? $0 : nil }
    }

    /// Keeps an iPhone's resource samples under `telemetry/iphone/<deviceId>`.
    ///
    /// The folder is named after the iPhone this Mac paired with, the one the bearer token
    /// belongs to, never after what the body says: one iPhone cannot file samples as another.
    /// An identifier that could not safely name a folder is refused outright, the body's as
    /// much as the paired one, and nothing is written anywhere for it. A sample that cannot
    /// be one is dropped on its own; the rest of the batch is kept.
    ///
    /// The iPhone's name is not filed with them, neither the one it paired under nor one a
    /// body might carry: `device.json` says which iPhone, which Yap and which iOS, and when.
    private func keepTelemetry(_ body: PhoneSyncTelemetryRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        // As it was sent, with nothing trimmed off: an identifier with a line break in it is
        // not one this Mac tidies up, it is one it refuses.
        guard body.deviceId.isEmpty || PhoneResourceTelemetryStore.safeDeviceID(body.deviceId) != nil,
              let deviceId = PhoneResourceTelemetryStore.safeDeviceID(device.deviceId)
        else { return .error(400, "Invalid device id") }
        let now = host.now()
        let samples = body.samples.prefix(PhoneSyncTelemetry.maxSamples).compactMap { $0.validated(now: now) }
        let info = PhoneResourceDeviceInfo(
            deviceId: deviceId,
            appVersion: PhoneSyncText.clean(body.appVersion, limit: PhoneSyncTelemetry.versionLength),
            osVersion: PhoneSyncText.clean(body.osVersion, limit: PhoneSyncTelemetry.versionLength),
            lastReceivedAt: now)
        guard let kept = telemetry.ingest(samples, from: info, now: now) else {
            return .error(500, "Could not store telemetry")
        }
        if kept.stored > 0 {
            Log.info("phone sync: kept \(kept.stored) iPhone resource samples")
            await MainActor.run { host.phoneTelemetryReceived(info) }
        }
        return .json(200, PhoneSyncTelemetryResponse(ok: true, accepted: kept.accepted))
    }

    /// Adds an iPhone's diagnostic lines to `iphone.log`, under the name it gave or the one it
    /// paired with. `yap.log` only ever hears how many there were.
    private func keepDiagnosticLogs(_ lines: [String], deviceName: String, device: PhoneSyncDevice) -> Int {
        guard !lines.isEmpty else { return 0 }
        let given = PhoneSyncText.clean(deviceName, limit: PhoneSyncLimits.deviceName)
        let written = diagnosticLog.append(
            lines, deviceName: given.isEmpty ? device.deviceName : given, now: host.now())
        if written > 0 { Log.info("phone sync: kept \(written) iPhone log lines") }
        return written
    }

    /// Throws, with nothing changed, when no receipt could be written for what would change, or while
    /// an old copy in Sync History cannot be deleted.
    private func sync(
        _ payload: YapSyncPayload, device: PhoneSyncDevice, connection: PhoneSyncConnectionInfo
    ) async throws -> YapSyncResponse {
        // Also for a sync that turns out to change nothing, which `record` has no reason to look at.
        try ledger.requireNoLeftovers()

        let now = host.now()
        let stamp = now.timeIntervalSince1970

        // Dictations: file work, off the main thread. History off means nothing in and nothing out.
        var history: [HistoryEntry] = [], incoming: [HistoryEntry] = [], newDictations: [SyncLedgerItem] = []
        if await MainActor.run(body: { host.readConfig().history }) {
            history = History.entries(limit: PhoneSyncDictations.historyScanLimit, from: host.historyURL)
            let localIDs = Set(history.filter { $0.syncId == nil }.map { PhoneSyncDictations.localID(for: $0).lowercased() })
            incoming = PhoneSyncDictations.inbound(payload.dictations, from: device, knownLocalIDs: localIDs, now: now)
            let kept = Set(history.compactMap { $0.syncId?.lowercased() })
            newDictations = SyncLedgerDiff.dictations(incoming.filter { !kept.contains($0.syncId?.lowercased() ?? "") })
        }

        // Vocabulary and snippets: one uninterrupted pass on the main thread, where the config lives.
        // First what would change, then its receipt, and only then the change itself.
        let shared: (
            config: Config, vocabulary: [YapSyncVocabularyEntry], snippets: [YapSyncSnippet],
            learned: [PhoneSyncCorrectionHint]?
        ) =
            try await MainActor.run {
                var config = host.readConfig()
                let configBefore = config
                var state = self.state ?? PhoneSyncState.load(from: stateURL)
                let before = state
                state.vocabulary.reconcile(with: PhoneSyncVocabulary.items(in: config), now: stamp)
                state.snippets.reconcile(with: PhoneSyncSnippets.items(in: config), now: stamp)
                let vocabularyEdits = state.vocabulary.merge(
                    payload.vocabulary.prefix(PhoneSyncLimits.entriesPerList).compactMap(PhoneSyncVocabulary.record),
                    now: stamp)
                let snippetEdits = state.snippets.merge(
                    payload.snippets.prefix(PhoneSyncLimits.entriesPerList).compactMap(PhoneSyncSnippets.record),
                    now: stamp)
                state.vocabulary.prune(now: stamp)
                state.snippets.prune(now: stamp)
                if !vocabularyEdits.isEmpty { PhoneSyncVocabulary.apply(vocabularyEdits, to: &config) }
                if !snippetEdits.isEmpty { PhoneSyncSnippets.apply(snippetEdits, to: &config) }
                let learnedBefore = host.readLearned?()
                var learnedAfter = learnedBefore
                let learned = learnedBefore.map { store in
                    let (hints, after) = mergeLearned(
                        payload.learnedCorrections ?? [], store: store, config: config, state: &state, now: now)
                    learnedAfter = after
                    return hints
                }
                var changes = SyncLedgerDiff.config(
                    from: configBefore, to: config,
                    vocabulary: Self.sources(payload.vocabulary, record: PhoneSyncVocabulary.record),
                    snippets: Self.sources(payload.snippets, record: PhoneSyncSnippets.record))
                if let learnedBefore, let learnedAfter {
                    changes += SyncLedgerDiff.learned(
                        from: learnedBefore, to: learnedAfter,
                        sources: Self.sources(payload.learnedCorrections ?? [], record: PhoneSyncCorrections.record))
                }
                if config.history { changes += newDictations }
                try ledger.record(
                    peer: SyncPeer(id: device.deviceId, name: device.deviceName, kind: .iPhone), items: changes,
                    direction: .bidirectional, protocolVersion: PhoneSyncProtocol.version, deviceId: macId,
                    deviceName: macName, patience: 1)
                if config != configBefore { host.applyConfig(config) }
                if let learnedAfter, learnedAfter != learnedBefore { host.applyLearned(learnedAfter) }
                self.state = state
                if state != before {
                    let url = stateURL
                    persistQueue.async { state.save(to: url) }
                }
                return (
                    config, state.vocabulary.records.map(PhoneSyncVocabulary.entry),
                    state.snippets.records.map(PhoneSyncSnippets.snippet), learned
                )
            }

        var outbound: [YapSyncDictation] = []
        if shared.config.history {
            if History.importSynced(incoming, to: host.historyURL) > 0 {
                await MainActor.run { host.historyChanged() }
            }
            outbound = PhoneSyncDictations.outbound(
                from: history, since: payload.since, excludingDevice: device.deviceId)
        }

        let turns = await host.recentTurns(now)
        let name = PhoneSyncText.clean(payload.deviceName, limit: PhoneSyncLimits.deviceName)
        devices.markSynced(deviceId: device.deviceId, deviceName: name.isEmpty ? nil : name, at: now)
        if let lines = payload.diagnosticLogs {
            _ = keepDiagnosticLogs(lines, deviceName: payload.deviceName, device: device)
        }
        onChange?()
        return YapSyncResponse(
            dictations: outbound, vocabulary: shared.vocabulary, snippets: shared.snippets,
            ambientTurns: Array(turns.suffix(PhoneSyncProtocol.maxAmbientTurns)), serverTime: stamp,
            macName: macName, tailscaleHost: Self.tailscaleHost(connection), macId: macId,
            learnedCorrections: shared.learned,
            compute: await computeCapabilities(enabled: shared.config.phoneSyncComputeEnabled), peer: reportedPeer)
    }

    /// Identifier and hash of each entry as the iPhone sent it, by the key it has here.
    private static func sources<Entry: Encodable>(
        _ entries: [Entry], record: (Entry) -> PhoneSyncRecord?
    ) -> SyncLedgerDiff.Sources {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var out: SyncLedgerDiff.Sources = [:]
        for entry in entries.prefix(PhoneSyncLimits.entriesPerList) {
            guard let record = record(entry), !record.key.isEmpty, let data = try? encoder.encode(entry) else { continue }
            out[record.key] = (record.id, SyncProvenanceLedger.hash(String(decoding: data, as: UTF8.self)))
        }
        return out
    }

    /// Learned corrections, in the same turn of the main thread as vocabulary and snippets: what
    /// this Mac trusts goes out, what the iPhone trusts comes in as sightings of its own. Nothing is
    /// applied: the store as it should be is returned beside the answer.
    @MainActor
    private func mergeLearned(
        _ inbound: [PhoneSyncCorrectionHint], store current: LearnedStore, config: Config,
        state: inout PhoneSyncState, now: Date
    ) -> (hints: [PhoneSyncCorrectionHint], store: LearnedStore) {
        let stamp = now.timeIntervalSince1970
        var store = current
        state.learned.reconcile(
            with: PhoneSyncCorrections.items(in: store, table: state.learned), now: stamp,
            makeID: PhoneSyncCorrections.stableID(forKey:))
        // With "Learn from my edits" off this Mac takes no new corrections, only removals.
        let accepted = inbound.prefix(PhoneSyncLimits.entriesPerList)
            .filter { config.learnFromEdits || $0.deleted }
        var sightings: [String: PhoneSyncCorrections.Sighting] = [:]
        for hint in accepted where !hint.deleted {
            let key = PhoneSyncCorrections.key(
                heard: PhoneSyncCorrections.cleaned(hint.heard), intended: PhoneSyncCorrections.cleaned(hint.intended))
            let sighting = PhoneSyncCorrections.Sighting(hint)
            if sightings[key].map({ sighting.count > $0.count }) ?? true { sightings[key] = sighting }
        }
        let table = state.learned
        let records = accepted.compactMap(PhoneSyncCorrections.record).map { record -> PhoneSyncRecord in
            // A removal that names a pair under an identifier this Mac never heard of means the
            // pair, whatever it is called here.
            guard record.deleted, !record.key.isEmpty, !table.contains(id: record.id),
                  let known = table.liveID(forKey: record.key)
            else { return record }
            var addressed = record
            addressed.id = known
            return addressed
        }
        let edits = state.learned.merge(records, now: stamp)
        if !edits.isEmpty {
            let declined = PhoneSyncCorrections.apply(edits, sightings: sightings, to: &store, now: now)
            state.learned.retire(keys: declined, now: stamp)
        }
        state.learned.prune(now: stamp)
        var entries: [String: LearnedEntry] = [:]
        for entry in store.entries where entry.status != .muted { entries[entry.id] = entry }
        return (state.learned.records.map { PhoneSyncCorrections.hint(from: $0, entry: entries[$0.key]) }, store)
    }

    private enum PasteOutcome {
        case pasted(PhoneSyncPasteApp, keepHistory: Bool)
        /// The same request came twice: typed the first time, not again.
        case repeated(appName: String?)
        case declined(PhoneSyncPasteDecline)
        case settling
    }

    /// Types an Action Button dictation into the input that has keyboard focus, or says why not.
    private func paste(_ request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        guard let body = try? JSONDecoder().decode(PhoneSyncPasteRequest.self, from: request.body) else {
            return .error(400, "Invalid JSON body")
        }
        guard let id = PhoneSyncLimits.identifier(body.id) else { return .error(400, "Invalid id") }
        guard body.text.count <= PhoneSyncLimits.dictationText else { return .error(400, "Text is too long") }
        let text = PhoneSyncText.pasteable(body.text)
        guard !text.isEmpty else { return .error(400, "Text is empty") }

        let key = device.deviceId.lowercased() + "\u{1F}" + id.lowercased()
        var outcome = PasteOutcome.settling
        for attempt in 1...PhoneSyncProtocol.pasteSettleAttempts {
            // Looking and typing happen in one turn of the main thread, so focus cannot move
            // to another field in between.
            outcome = await MainActor.run {
                if let earlier = pasted.first(where: { $0.key == key }) { return .repeated(appName: earlier.appName) }
                let config = host.readConfig()
                switch PhoneSyncPasteTarget.verdict(
                    enabled: config.phoneSyncAutoPasteEnabled, environment: host.pasteEnvironment)
                {
                case .decline(let reason): return .declined(reason)
                case .settling: return .settling
                case .paste(let app):
                    guard host.insertPaste(text, config) else { return .declined(.insertFailed) }
                    pasted.append((key, app.name))
                    if pasted.count > PhoneSyncProtocol.rememberedPastes { pasted.removeFirst() }
                    return .pasted(app, keepHistory: config.history)
                }
            }
            guard case .settling = outcome, attempt < PhoneSyncProtocol.pasteSettleAttempts else { break }
            try? await Task.sleep(nanoseconds: UInt64(max(0, host.pasteSettleDelay) * 1_000_000_000))
        }

        switch outcome {
        case .pasted(let app, let keepHistory):
            Log.info("phone sync: pasted \(text.count) chars from an iPhone into \(app.bundleID ?? "an app")")
            if keepHistory {
                let entry = PhoneSyncDictations.pasted(
                    id: id, text: text, rawText: body.rawText, source: body.source, from: device,
                    deviceName: body.deviceName, appBundleID: app.bundleID, now: host.now())
                if History.importSynced([entry], to: host.historyURL) > 0 {
                    await MainActor.run { host.historyChanged() }
                }
            }
            return .json(200, PhoneSyncPasteResponse(pasted: true, reason: nil, appName: app.name, macName: macName))
        case .repeated(let appName):
            return .json(200, PhoneSyncPasteResponse(pasted: true, reason: nil, appName: appName, macName: macName))
        case .declined(let reason):
            Log.info("phone sync: paste declined (\(reason.rawValue))")
            return .json(200, PhoneSyncPasteResponse(pasted: false, reason: reason, appName: nil, macName: macName))
        case .settling:
            Log.info("phone sync: paste declined (\(PhoneSyncPasteDecline.noFocusedInput.rawValue))")
            return .json(200, PhoneSyncPasteResponse(
                pasted: false, reason: .noFocusedInput, appName: nil, macName: macName))
        }
    }

    // MARK: Compute offload

    /// The most body bytes a request may announce. Only a paired iPhone gets more than
    /// `maxBodyBytes`, and only for audio to be transcribed (16 MB), a recording to be cleaned up
    /// (25 MB, as base64) or a photo (10 MB), so nobody
    /// else can make this Mac hold either. A piece of a stream gets no more than anything else
    /// (2 MB), whoever sends it. Called on the server's queue, before any of the body is read.
    func bodyLimit(for head: PhoneSyncHTTPRequest) -> Int {
        contentsLimit(for: head) + Self.sealedAllowance(for: head)
    }

    /// The same for what is inside a sealed request, once it is open.
    func contentsLimit(for head: PhoneSyncHTTPRequest) -> Int {
        let larger: Int
        switch head.path {
        case PhoneSyncComputeRoute.transcribe: larger = PhoneSyncProtocol.maxComputeBodyBytes
        case PhoneSyncMedia.path: larger = PhoneSyncMedia.maxBodyBytes
        case let path where PhoneSyncParityExtraRoute.isServed(path):
            let limit = PhoneSyncParityExtraRoute(rawValue: path)?.maxBodyBytes ?? 0
            guard limit > PhoneSyncProtocol.maxBodyBytes else { return limit }
            larger = limit
        case PhoneSyncComputeRoute.streamChunk:
            return min(PhoneSyncProtocol.maxStreamChunkBodyBytes, PhoneSyncProtocol.maxBodyBytes)
        case PhoneSyncComputeRoute.meetingTitle: return PhoneSyncProtocol.maxMeetingTitleBodyBytes
        case PhoneSyncComputeRoute.chat: return PhoneSyncChatRequest.maxBodyBytes
        case PhoneSyncComputeRoute.chatProgress: return PhoneSyncChatProgressRequest.maxBodyBytes
        case PhoneSyncMakimaSearch.path: return PhoneSyncMakimaSearch.maxBodyBytes
        case PhoneSyncParityRoute.makima: return PhoneSyncParityRoute.maxBodyBytes(head.path)
        // Neither has anything to say in its body.
        case YapMacUpdateReport.statusPath, YapMacUpdateReport.triggerPath: return PhoneSyncUpdateHost.maxBodyBytes
        // Resource samples are small. Nobody gets more than half a megabyte for them.
        case PhoneSyncTelemetry.path:
            return min(PhoneSyncTelemetry.maxBodyBytes, PhoneSyncProtocol.maxBodyBytes)
        case AmbientTraceSyncRequest.path: return AmbientTraceSyncRequest.maxBodyBytes
        case YapperHandoff.path: return min(YapperHandoff.maxBodyBytes, PhoneSyncProtocol.maxBodyBytes)
        case PhoneSyncMeetingAudio.playbackPath, PhoneSyncMeetingAudio.audioPath: return PhoneSyncMeetingAudio.maxBodyBytes
        default: return PhoneSyncProtocol.maxBodyBytes
        }
        guard head.method == "POST", head.headers["origin"] == nil, authenticateHead(head) != nil
        else { return PhoneSyncProtocol.maxBodyBytes }
        return larger
    }

    /// What a request is told whatever its body holds: a web page is refused, and so is anyone
    /// unpaired asking for what only a paired iPhone gets. Nil when it would get further than
    /// that. Called on the server's queue for every request, as soon as its headers are read and
    /// before any of its body is: the caller is answered and hung up on without being read from
    /// again, however much it said it would send.
    func refusalBeforeBody(for head: PhoneSyncHTTPRequest) -> PhoneSyncHTTPResponse? {
        guard head.headers["origin"] == nil else { return .error(403, "Forbidden") }
        guard Self.needsPairedDevice(head.path) || Self.isSealed(head) else { return nil }
        guard devices.isReadable else { return Self.devicesUnreadable }
        guard authenticateHead(head) == nil else { return nil }
        return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
    }

    /// Not a 401: an iPhone told that forgets this Mac, and nobody knows that it should.
    private static let devicesUnreadable = PhoneSyncHTTPResponse.error(503, "Could not read the paired devices")

    /// Whether these headers are a paired iPhone's own: its token or key, and no web page's `Origin`.
    /// What the server asks before it reads on from a caller it has refused. Any thread.
    func isPairedCaller(_ head: PhoneSyncHTTPRequest) -> Bool {
        head.headers["origin"] == nil && authenticateHead(head) != nil
    }

    /// The endpoints `respond` answers only for a paired iPhone.
    static func needsPairedDevice(_ path: String) -> Bool {
        switch path {
        case "/v1/sync", "/v1/logs", "/v1/paste", "/v1/vibes", PhoneSyncMedia.path, PhoneSyncTelemetry.path,
             AmbientTraceSyncRequest.path, YapperHandoff.path,
             PhoneSyncMeetingAudio.playbackPath, PhoneSyncMeetingAudio.audioPath,
             PhoneSyncComputeRoute.capabilities, PhoneSyncComputeRoute.transcribe, PhoneSyncComputeRoute.polish,
             PhoneSyncComputeRoute.meetingTitle, PhoneSyncComputeRoute.chat, PhoneSyncComputeRoute.chatProgress, PhoneSyncMakimaSearch.path, PhoneSyncParityRoute.makima, PhoneSyncComputeRoute.streamChunk, PhoneSyncComputeRoute.streamFinish, PhoneSyncComputeRoute.streamCancel,
             PhoneSyncRemoteRoute.status, PhoneSyncRemoteRoute.action, PhoneSyncRemoteRoute.selection,
             YapMacUpdateReport.statusPath, YapMacUpdateReport.triggerPath:
            return true
        default:
            return path.hasPrefix(PhoneSyncArtwork.pathPrefix) || PhoneSyncMedia.isItemPath(path)
                || PhoneSyncParityExtraRoute.isServed(path)
        }
    }

    /// A dictation started on this Mac: it gets the recognizer and the LLM to itself, and any
    /// iPhone that was being served hears `busy`: one sending a whole take, one streaming a
    /// piece, one asking for a catch-up. Any thread.
    func interactiveDictationBegan() {
        let stopped = computeJobs.cancelAll()
        if stopped > 0 { Log.info("phone sync: compute stopped for a dictation on this Mac (\(stopped))") }
    }

    /// This Mac is dictating, or an iPhone's job holds the recognizer or the LLM: a compute
    /// request sent now would hear `busy`.
    private func computeIsBusy() async -> Bool {
        // A preview makes way for anything, so it keeps nobody out.
        if let running = computeJobs.current, running != .preview { return true }
        return await MainActor.run { host.compute.isInteractiveDictationActive() }
    }

    private func computeCapabilities(enabled: Bool) async -> PhoneSyncComputeCapabilities {
        var capabilities = PhoneSyncComputeCapabilities(
            enabled: enabled, macName: macName, status: await host.compute.status(), busy: await computeIsBusy())
        var idle = await host.makima.state()
        idle.dictating = false
        let why = PhoneSyncParityPolicy.control.refusal(idle)?.rawValue
        capabilities.__KEEP_MAKIMA_REMOTE__ = .init(available: why == nil, reason: why)
        return capabilities
    }

    private static let computeDisabled = PhoneSyncHTTPResponse.computeError(
        403, "Compute offload is disabled on this Mac", code: "disabled")
    static let computeBusy = PhoneSyncHTTPResponse.computeError(503, "Mac is busy dictating", code: "busy")

    /// Takes the one slot there is, waiting briefly for a dictation on this Mac to end and for
    /// an earlier job to finish. Nil when this Mac is still busy after that. The slot is taken
    /// before this Mac is asked whether it is dictating: a dictation that starts in between
    /// finds the job in the slot and stops it, rather than finding nothing and missing it.
    /// `wait` zero asks once: the slot is taken if it is free this instant, or not at all.
    /// `slotWait` is a longer wait for the slot alone, never for a dictation on this Mac. A
    /// preview in the slot is called off for any other kind of job.
    func admitCompute(
        _ kind: PhoneSyncComputeJobs.Kind, wait: TimeInterval? = nil, slotWait: TimeInterval = 0
    ) async -> UUID? {
        let started = Date()
        let patience = max(0, wait ?? host.compute.busyWait)
        while true {
            if kind != .preview { computeJobs.cancelPreview() }
            var limit = max(patience, slotWait)
            if let id = computeJobs.begin(kind) {
                let dictating = await MainActor.run { host.compute.isInteractiveDictationActive() }
                if !dictating, !computeJobs.isStopped(id) { return id }
                computeJobs.end(id)
                limit = patience
            }
            guard Date().timeIntervalSince(started) < limit, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(25), tolerance: .milliseconds(5))
        }
    }

    enum ComputeOutcome<Output> {
        case finished(Output)
        /// Stopped for a dictation on this Mac.
        case interrupted
        case failed(Error)
    }

    /// The answer to one job, from whichever comes first: its work, or whatever stopped it.
    private final class ComputeReply<Output>: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: ComputeOutcome<Output>?
        private var waiter: CheckedContinuation<ComputeOutcome<Output>, Never>?

        /// The first outcome wins; later ones are dropped.
        func resolve(_ next: ComputeOutcome<Output>) {
            lock.lock()
            guard outcome == nil else {
                lock.unlock()
                return
            }
            outcome = next
            let waiting = waiter
            waiter = nil
            lock.unlock()
            waiting?.resume(returning: next)
        }

        func wait() async -> ComputeOutcome<Output> {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let outcome {
                    lock.unlock()
                    continuation.resume(returning: outcome)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        }
    }

    /// What a job asks before each step that takes the recognizer or the LLM. Throws when the
    /// job was stopped, its request ended, or a dictation is under way on this Mac.
    private func computeCheckpoint(_ id: UUID) -> @Sendable () async throws -> Void {
        { [self] in
            try Task.checkCancellation()
            guard !computeJobs.isStopped(id) else { throw PhoneSyncComputeFailure.busy }
            let dictating = await MainActor.run { host.compute.isInteractiveDictationActive() }
            guard !dictating else { throw PhoneSyncComputeFailure.busy }
        }
    }

    /// Runs one admitted job to its end, or until a dictation on this Mac or the end of its
    /// request stops it. Being stopped is answered at once, without waiting for a step that
    /// cannot be cut short to notice; the slot is given back only when the work has really let
    /// go of the recognizer and the LLM, so the next job never runs beside the last one.
    func runCompute<Output: Sendable>(
        _ id: UUID, priority: TaskPriority = .userInitiated,
        _ work: @escaping (_ checkpoint: @escaping @Sendable () async throws -> Void) async throws -> Output
    ) async -> ComputeOutcome<Output> {
        let jobs = computeJobs
        let checkpoint = computeCheckpoint(id)
        let reply = ComputeReply<Output>()
        // Not at the server's background priority: an iPhone is waiting for the text. Only a
        // preview nobody waits on runs lower.
        let task = Task.detached(priority: priority) {
            let result: Result<Output, Error>
            do {
                try await checkpoint()
                result = .success(try await work(checkpoint))
            } catch {
                result = .failure(error)
            }
            let stopped = jobs.end(id)
            switch result {
            case .success(let output):
                reply.resolve(.finished(output))
            case .failure(let error):
                let gaveWay = stopped || error is CancellationError || error as? PhoneSyncComputeFailure == .busy
                reply.resolve(gaveWay ? .interrupted : .failed(error))
            }
        }
        let stop = {
            task.cancel()
            reply.resolve(.interrupted)
        }
        jobs.attach(id, cancel: stop)
        return await withTaskCancellationHandler {
            await reply.wait()
        } onCancel: {
            stop()
        }
    }

    /// Why a job stopped short, for the log: the request itself was dropped (its iPhone went
    /// away, or iPhone Sync was turned off), or a dictation on this Mac took over.
    static func interruption() -> String {
        Task.isCancelled ? "stopped (the request ended first)" : "declined (busy)"
    }

    private struct Transcribed {
        var output: PhoneSyncTranscribeOutput
        var audioSeconds: Double
        var decodeMs: Int
    }

    /// The audio of one request, as it was sent. The job takes it and nothing else keeps it,
    /// so it is gone once it is decoded, even from a job that outlives its request.
    private final class ComputeAudio: @unchecked Sendable {
        private let lock = NSLock()
        private var base64: String?

        init(_ base64: String) {
            self.base64 = base64
        }

        func take() -> String? {
            lock.lock()
            defer { lock.unlock() }
            let taken = base64
            base64 = nil
            return taken
        }
    }

    /// Runs an iPhone's audio through this Mac's dictation pipeline. The audio is only ever in
    /// memory, and the log hears how long it was and how long it took, never what was said.
    private func computeTranscribe(_ request: PhoneSyncHTTPRequest) async -> PhoneSyncHTTPResponse {
        let started = Date()
        guard request.body.count <= PhoneSyncProtocol.maxComputeBodyBytes else {
            return .computeError(413, "Request body is larger than 16 MB", code: "too_large")
        }
        let allowed = await MainActor.run {
            (enabled: host.readConfig().phoneSyncComputeEnabled, ready: host.compute.isReady())
        }
        guard allowed.enabled else { return Self.computeDisabled }
        guard var body = try? JSONDecoder().decode(PhoneSyncTranscribeRequest.self, from: request.body) else {
            return .computeError(400, "Invalid JSON body", code: "invalid_request")
        }
        guard let format = PhoneSyncAudioFormat(rawValue: body.format.lowercased()) else {
            return .computeError(400, "Unsupported audio format", code: "unsupported_format")
        }
        if format == .pcm16k, body.sampleRate != PhoneSyncAudioDecoder.sampleRate {
            return .computeError(400, "pcm16k audio needs sampleRate 16000", code: "invalid_request")
        }
        guard !body.audioBase64.isEmpty else {
            return .computeError(400, "audioBase64 is empty", code: "invalid_audio")
        }
        guard allowed.ready else {
            return .computeError(503, "The speech model is not ready on this Mac", code: "unavailable")
        }
        guard let id = await admitCompute(.transcribe) else {
            Log.info("phone sync: compute transcribe declined (busy)")
            return Self.computeBusy
        }

        let compute = host.compute
        let options = body.options
        let answerBy = PhoneSyncComputePipeline.answerBy(budgetMs: body.budgetMs, from: started)
        let upload = ComputeAudio(body.audioBase64)
        body.audioBase64 = ""
        let outcome = await runCompute(id) { checkpoint async throws -> Transcribed in
            let decodeStarted = Date()
            let samples: [Float]
            do {
                guard let encoded = upload.take(),
                      let audio = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), !audio.isEmpty
                else { throw PhoneSyncAudioDecoder.Failure.invalid }
                guard audio.count <= PhoneSyncProtocol.maxComputeAudioBytes else { throw ComputeAudioTooLarge() }
                samples = try PhoneSyncAudioDecoder.decode(
                    audio, format: format, temporaryDirectory: compute.temporaryDirectory)
            }
            let decodeMs = PhoneSyncComputePipeline.milliseconds(since: decodeStarted)
            // Decoded, and a dictation may have started on this Mac meanwhile: ask again
            // before the recognizer, and let the pipeline ask before each step after it.
            try await checkpoint()
            let output = try await compute.transcribe(
                PhoneSyncTranscribeJob(
                    samples: samples, options: options, answerBy: answerBy, checkpoint: checkpoint))
            return Transcribed(
                output: output, audioSeconds: Double(samples.count) / PhoneSyncAudioDecoder.sampleRate,
                decodeMs: decodeMs)
        }

        switch outcome {
        case .finished(let done):
            let output = done.output
            let total = PhoneSyncComputePipeline.milliseconds(since: started)
            let seconds = (done.audioSeconds * 100).rounded() / 100
            Log.info(PhoneSyncComputePipeline.transcribeLogLine(
                audioSeconds: seconds, words: PhoneSyncText.wordCount(output.formattedText), totalMs: total,
                decodeMs: done.decodeMs, asrMs: output.asrMs, neuralMs: output.neuralMs, polishMs: output.polishMs))
            return .json(200, PhoneSyncTranscribeResponse(
                requestId: body.requestId.flatMap(PhoneSyncLimits.identifier), rawText: output.rawText,
                formattedText: output.formattedText, macName: macName, asrModel: output.asrModel,
                llmModel: output.llmModel, polishApplied: output.polishApplied, audioSeconds: seconds,
                timingsMs: PhoneSyncTranscribeResponse.Timings(
                    decode: done.decodeMs, asr: output.asrMs, neural: output.neuralMs, polish: output.polishMs,
                    total: total)))
        case .interrupted:
            Log.info("phone sync: compute transcribe \(Self.interruption())")
            return Self.computeBusy
        case .failed(let error):
            return Self.transcribeFailure(error)
        }
    }

    private struct ComputeAudioTooLarge: Error {}

    static func transcribeFailure(_ error: Error) -> PhoneSyncHTTPResponse {
        switch error {
        case is ComputeAudioTooLarge:
            return .computeError(413, "Audio is larger than 12 MB", code: "too_large")
        case PhoneSyncAudioDecoder.Failure.invalid:
            return .computeError(400, "The audio could not be read", code: "invalid_audio")
        case PhoneSyncAudioDecoder.Failure.tooShort:
            return .computeError(400, "Audio is shorter than 0.05 seconds", code: "audio_too_short")
        case PhoneSyncAudioDecoder.Failure.tooLong:
            return .computeError(400, "Audio is longer than 10 minutes", code: "audio_too_long")
        case PhoneSyncComputeFailure.unavailable:
            return .computeError(503, "The speech model is not ready on this Mac", code: "unavailable")
        default:
            // The kind of error and nothing else: a message could quote what was said.
            Log.info("phone sync: compute transcribe failed (\(type(of: error)))")
            return .computeError(500, "Transcription failed on this Mac", code: "failed")
        }
    }

    /// Polishes text an iPhone already has with this Mac's local LLM. `polished` false means
    /// the text came back as it was sent: no LLM here, or its edit did not pass the checks.
    private func computePolish(_ request: PhoneSyncHTTPRequest) async -> PhoneSyncHTTPResponse {
        let started = Date()
        guard await MainActor.run(body: { host.readConfig().phoneSyncComputeEnabled }) else {
            return Self.computeDisabled
        }
        guard let body = try? JSONDecoder().decode(PhoneSyncPolishRequest.self, from: request.body) else {
            return .computeError(400, "Invalid JSON body", code: "invalid_request")
        }
        guard body.text.utf8.count <= PhoneSyncProtocol.maxComputeTextBytes else {
            return .computeError(400, "Text is longer than 100 KB", code: "text_too_long")
        }
        guard body.text.contains(where: { !$0.isWhitespace }) else {
            return .computeError(400, "Text is empty", code: "empty_text")
        }
        guard let id = await admitCompute(.polish) else {
            Log.info("phone sync: compute polish declined (busy)")
            return Self.computeBusy
        }

        let compute = host.compute
        let job = PhoneSyncPolishJob(
            text: body.text, style: body.style.flatMap { DictationStyle(rawValue: $0.lowercased()) } ?? .standard)
        switch await runCompute(id, { _ in try await compute.polish(job) }) {
        case .finished(let output):
            let ms = PhoneSyncComputePipeline.milliseconds(since: started)
            Log.info(PhoneSyncComputePipeline.polishLogLine(
                words: PhoneSyncText.wordCount(body.text), ms: ms, polished: output.polished))
            return .json(200, PhoneSyncPolishResponse(
                formattedText: output.text, polished: output.polished, macName: macName, llmModel: output.llmModel,
                ms: ms))
        case .interrupted:
            Log.info("phone sync: compute polish \(Self.interruption())")
            return Self.computeBusy
        case .failed(let error):
            Log.info("phone sync: compute polish failed (\(type(of: error)))")
            return .computeError(500, "Polish failed on this Mac", code: "failed")
        }
    }

    /// Names a meeting an iPhone recorded, from its transcript, with this Mac's own title
    /// generator. Nothing of it is kept, and the log hears how long it was, never what it said or
    /// what it was called.
    private func computeMeetingTitle(_ request: PhoneSyncHTTPRequest) async -> PhoneSyncHTTPResponse {
        let started = Date()
        guard await MainActor.run(body: { host.readConfig().phoneSyncComputeEnabled }) else {
            return Self.computeDisabled
        }
        guard request.body.count <= PhoneSyncProtocol.maxMeetingTitleBodyBytes else {
            return .computeError(413, "Request body is larger than 128 KB", code: "too_large")
        }
        guard let body = try? JSONDecoder().decode(PhoneSyncMeetingTitleRequest.self, from: request.body) else {
            return .computeError(400, "Invalid JSON body", code: "invalid_request")
        }
        guard body.transcript.utf8.count <= PhoneSyncProtocol.maxMeetingTitleTextBytes else {
            return .computeError(400, "Transcript is longer than 32 KB", code: "text_too_long")
        }
        guard body.transcript.contains(where: { !$0.isWhitespace }) else {
            return .computeError(400, "Transcript is empty", code: "empty_text")
        }
        guard let id = await admitCompute(.meetingTitle) else {
            Log.info("phone sync: compute meeting title declined (busy)")
            return Self.computeBusy
        }

        let compute = host.compute
        let job = PhoneSyncMeetingTitleJob(transcript: body.transcript)
        switch await runCompute(id, { _ in try await compute.meetingTitle(job) }) {
        case .finished(let output):
            let ms = PhoneSyncComputePipeline.milliseconds(since: started)
            // Whatever made it, only a title that passes this Mac's own checks goes out.
            let title = output.title.flatMap(MeetingTitleGenerator.sanitizeTitle)
            Log.info(PhoneSyncComputePipeline.meetingTitleLogLine(
                words: PhoneSyncText.wordCount(body.transcript), ms: ms, titled: title != nil))
            return .json(200, PhoneSyncMeetingTitleResponse(
                title: title, macName: macName, llmModel: output.llmModel, ms: ms))
        case .interrupted:
            Log.info("phone sync: compute meeting title \(Self.interruption())")
            return Self.computeBusy
        case .failed(PhoneSyncComputeFailure.unavailable):
            return .computeError(503, "No language model is ready on this Mac", code: "unavailable")
        case .failed(let error):
            Log.info("phone sync: compute meeting title failed (\(type(of: error)))")
            return .computeError(500, "Titling failed on this Mac", code: "failed")
        }
    }

    /// Writes an answer of Makima's for an iPhone, from the lines the iPhone sent and nothing else: no archive of this
    /// Mac's is opened for it. Nothing of it is kept, and the log hears how long it took.
    ///
    /// Held to E2EE and `phoneSyncComputeEnabled` alone, like transcribe and polish: only `/v1/remote/makima/search` reads this Mac's archive, and so only that one asks `PhoneSyncParityPolicy`.
    private func computeChat(_ request: PhoneSyncHTTPRequest) async -> PhoneSyncHTTPResponse {
        let started = Date()
        guard await MainActor.run(body: { host.readConfig().phoneSyncComputeEnabled }) else { return Self.computeDisabled }
        guard request.body.count <= PhoneSyncChatRequest.maxBodyBytes else {
            return .computeError(413, "Request body is larger than 128 KB", code: "too_large")
        }
        guard let asked = try? JSONDecoder().decode(PhoneSyncChatRequest.self, from: request.body), let job = asked.job else {
            return .computeError(400, "Invalid request", code: "invalid_request")
        }
        let (progress, device, stream) = (chatProgress, request.openedFor, asked.streamId)
        if let device, let stream { progress.begin(stream, for: device) }
        defer { if let device, let stream { progress.end(stream, for: device) } }
        guard let id = await admitCompute(.chat) else {
            Log.info("phone sync: compute chat declined (busy)")
            return Self.computeBusy
        }
        let compute = host.compute
        switch await runCompute(id, { _ in
            let (text, model) = try await compute.chat(job) { text in
                if let device, let stream { progress.write(text, stream, for: device) }
            }
            return PhoneSyncChatResponse(content: text, llmModel: model, ms: PhoneSyncComputePipeline.milliseconds(since: started))
        }) {
        case .finished(let answer):
            Log.info("phone sync: compute chat in \(answer.ms)ms")
            return .json(200, answer)
        case .interrupted:
            Log.info("phone sync: compute chat \(Self.interruption())")
            return Self.computeBusy
        case .failed(PhoneSyncComputeFailure.unavailable):
            return .computeError(503, "No language model is ready on this Mac", code: "unavailable")
        case .failed(let error):
            Log.info("phone sync: compute chat failed (\(type(of: error)))")
            return .computeError(500, "That did not work on this Mac", code: "failed")
        }
    }

    /// How far the answer is that this iPhone waits for. Shut as soon as the iPhone may not use this Mac.
    private func computeChatProgress(_ request: PhoneSyncHTTPRequest, device: PhoneSyncDevice) async -> PhoneSyncHTTPResponse {
        guard await MainActor.run(body: { host.readConfig().phoneSyncComputeEnabled }) else { return Self.computeDisabled }
        guard request.body.count <= PhoneSyncChatProgressRequest.maxBodyBytes,
              let asked = try? JSONDecoder().decode(PhoneSyncChatProgressRequest.self, from: request.body), asked.have >= 0
        else { return .computeError(400, "Invalid request", code: "invalid_request") }
        return .json(200, await chatProgress.next(asked.streamId, for: device, past: asked.have))
    }

    /// Waits for pending state writes. Tests only.
    func flush() {
        persistQueue.sync {}
    }
}
