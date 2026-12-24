import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(Security)
import Security
#endif

// Yap Sync: the iPhone side of the Mac ↔ iPhone protocol.
//
//   Discovery   Bonjour `_yap-sync._tcp`, or a manual Tailscale / LAN host (port 48391)
//   Transport   HTTP/1.1 with JSON bodies over plain TCP
//   GET  /v1/ping   → YapSyncPing
//   POST /v1/pair/challenge, /v1/pair/finish   pairing; see `PhoneSync/YapPhoneSyncPairV2.swift`
//   POST /v1/pair   YapSyncPairRequest → YapSyncPairResponse, for a Mac from before those
//   POST /v1/sync   YapSyncPayload, `Authorization: Bearer <token>` → YapSyncResponse
//   POST /v1/paste  YapMacPasteRequest, `Authorization: Bearer <token>` → YapMacPasteResponse
//   GET  /v1/vibes  `Authorization: Bearer <token>` → YapVibesSnapshot
//   GET  /v1/artwork/<id>  `Authorization: Bearer <token>`, `If-None-Match` → image bytes or 304
//   GET  /v1/update/status, POST /v1/update/trigger   → YapMacUpdateReport; see `PhoneSync/YapMacUpdates.swift`
//   /v1/compute/…   Paired Mac Compute; see `YapComputeModels.swift`
//
// Every `Authorization: Bearer` request goes sealed to a Mac that can open it, and never carries
// the token there: see `PhoneSync/YapPhoneSyncE2EETransport.swift`.
//
// All timestamps on the wire are seconds since 1970 as doubles. Merging is idempotent:
// dictations and ambient turns are unioned by id; vocabulary, snippets and learned
// corrections are last-write-wins by `updatedAt`, with `deleted` tombstones. Ambient turns
// go one way, from the Mac to this iPhone.

public enum YapPeerSyncConstants {
    public static let bonjourServiceType = "_yap-sync._tcp"
    public static let defaultPort = 48391
    public static let protocolVersion = "1"
    public static let appIdentifier = "yap"
}

// MARK: - Wire Models

public struct YapSyncPing: Codable, Equatable, Sendable {
    public var app: String
    public var version: String
    public var macName: String
    public var pairingActive: Bool
    /// The Mac offers Paired Mac Compute. `nil` from a Mac that does not know about it.
    public var computeAvailable: Bool?
    /// Which Yap the Mac runs. `nil` from one from before it said so.
    public var peer: YapSyncPeerInfo?
    /// A Linux server that only computes says so. Anybody can say anything here: what counts is
    /// what the sealed pairing says.
    public var kind: YapComputeNodeKind = .mac

    public init(
        app: String = YapPeerSyncConstants.appIdentifier,
        version: String = "1",
        macName: String,
        pairingActive: Bool,
        computeAvailable: Bool? = nil
    ) {
        self.app = app
        self.version = version
        self.macName = macName
        self.pairingActive = pairingActive
        self.computeAvailable = computeAvailable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        app = try c.decodeIfPresent(String.self, forKey: .app) ?? ""
        // Tolerate a numeric version.
        if let text = try? c.decode(String.self, forKey: .version) {
            version = text
        } else if let number = try? c.decode(Int.self, forKey: .version) {
            version = String(number)
        } else {
            version = ""
        }
        macName = try c.decodeIfPresent(String.self, forKey: .macName) ?? "Mac"
        pairingActive = try c.decodeIfPresent(Bool.self, forKey: .pairingActive) ?? false
        computeAvailable = try? c.decodeIfPresent(Bool.self, forKey: .computeAvailable)
        peer = try? c.decodeIfPresent(YapSyncPeerInfo.self, forKey: .peer)
        kind = try YapComputeNodeKind.said(in: c, forKey: .kind)
    }

    public var isYap: Bool {
        app.lowercased() == YapPeerSyncConstants.appIdentifier
    }
}

public struct YapSyncPairRequest: Codable, Equatable, Sendable {
    public var pin: String
    public var deviceName: String
    public var deviceId: String

    public init(pin: String, deviceName: String, deviceId: String) {
        self.pin = pin
        self.deviceName = deviceName
        self.deviceId = deviceId
    }
}

public struct YapSyncPairResponse: Codable, Equatable, Sendable {
    public var token: String
    public var macName: String
    public var host: String?
    public var port: Int?
    /// The Mac's Tailscale address, when it has one. Reaches the Mac away from its Wi-Fi.
    public var tailscaleHost: String?
    /// The Mac's own id for itself. `nil` from a Mac that does not say.
    public var macId: String?
    /// The Mac's lasting key. Only from pairing v2, and then the pairing is always encrypted.
    public var macE2EEPubKey: Data?
    /// Which Yap the Mac runs. `nil` from one from before it said so.
    public var peer: YapSyncPeerInfo?
    /// What was paired with. Only a Mac is ever synced with.
    public var kind: YapComputeNodeKind = .mac

    public init(
        token: String,
        macName: String,
        host: String? = nil,
        port: Int? = nil,
        tailscaleHost: String? = nil,
        macId: String? = nil
    ) {
        self.token = token
        self.macName = macName
        self.host = host
        self.port = port
        self.tailscaleHost = tailscaleHost
        self.macId = macId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decode(String.self, forKey: .token)
        macName = try c.decodeIfPresent(String.self, forKey: .macName) ?? "Mac"
        host = try c.decodeIfPresent(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        tailscaleHost = try c.decodeIfPresent(String.self, forKey: .tailscaleHost)
        macId = try? c.decodeIfPresent(String.self, forKey: .macId)
        macE2EEPubKey = try? c.decodeIfPresent(Data.self, forKey: .macE2EEPubKey)
        peer = try? c.decodeIfPresent(YapSyncPeerInfo.self, forKey: .peer)
        kind = try YapComputeNodeKind.said(in: c, forKey: .kind)
    }
}

public struct YapSyncDictation: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var rawText: String
    public var createdAt: Double
    /// `keyboard`, `app`, `actionButton` or `mac`.
    public var source: String
    public var wordCount: Int

    public init(id: String, text: String, rawText: String, createdAt: Double, source: String, wordCount: Int) {
        self.id = id
        self.text = text
        self.rawText = rawText
        self.createdAt = createdAt
        self.source = source
        self.wordCount = wordCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        rawText = try c.decodeIfPresent(String.self, forKey: .rawText) ?? text
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "mac"
        wordCount = try c.decodeIfPresent(Int.self, forKey: .wordCount) ?? 0
    }
}

public struct YapSyncVocabularyEntry: Codable, Equatable, Sendable {
    public var id: String
    public var spoken: String
    public var replacement: String
    public var updatedAt: Double
    public var deleted: Bool

    public init(id: String, spoken: String, replacement: String, updatedAt: Double, deleted: Bool = false) {
        self.id = id
        self.spoken = spoken
        self.replacement = replacement
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        spoken = try c.decodeIfPresent(String.self, forKey: .spoken) ?? ""
        replacement = try c.decodeIfPresent(String.self, forKey: .replacement) ?? ""
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }
}

public struct YapSyncSnippet: Codable, Equatable, Sendable {
    public var id: String
    public var trigger: String
    public var expansion: String
    public var updatedAt: Double
    public var deleted: Bool

    public init(id: String, trigger: String, expansion: String, updatedAt: Double, deleted: Bool = false) {
        self.id = id
        self.trigger = trigger
        self.expansion = expansion
        self.updatedAt = updatedAt
        self.deleted = deleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        trigger = try c.decodeIfPresent(String.self, forKey: .trigger) ?? ""
        expansion = try c.decodeIfPresent(String.self, forKey: .expansion) ?? ""
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }
}

public struct YapSyncAmbientTurn: Codable, Equatable, Sendable {
    public var id: String
    public var speaker: String
    public var text: String
    public var timestamp: Double
    /// `ambient` or `meeting`.
    public var source: String

    public init(id: String, speaker: String, text: String, timestamp: Double, source: String) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.timestamp = timestamp
        self.source = source
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        speaker = try c.decodeIfPresent(String.self, forKey: .speaker) ?? "Speaker"
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        timestamp = try c.decodeIfPresent(Double.self, forKey: .timestamp) ?? 0
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "ambient"
    }
}

/// One learned sound-alike correction as `/v1/sync` carries it in `learnedCorrections`.
/// A removal has `deleted` set and leaves out the kind, the confidence and the count.
public struct YapSyncLearnedCorrection: Codable, Equatable, Sendable {
    public var id: String
    public var heard: String
    public var intended: String
    /// `spelling`, `term`, `termFromWord` or `confusion`.
    public var kind: String?
    /// 0 to 1.
    public var confidence: Double?
    public var count: Int?
    /// Lowercased words seen just before and just after the fix, for the contextual kinds.
    public var contextBefore: [String]?
    public var contextAfter: [String]?
    public var updatedAt: Double
    public var deleted: Bool

    public init(
        id: String,
        heard: String,
        intended: String,
        kind: String? = nil,
        confidence: Double? = nil,
        count: Int? = nil,
        contextBefore: [String]? = nil,
        contextAfter: [String]? = nil,
        updatedAt: Double,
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

    private enum CodingKeys: String, CodingKey {
        case id, heard, intended, kind, confidence, count, contextBefore, contextAfter, updatedAt, deleted
    }

    /// One malformed field costs that field, never the entry.
    public init(from decoder: Decoder) throws {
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

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(heard, forKey: .heard)
        try c.encode(intended, forKey: .intended)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encodeIfPresent(confidence, forKey: .confidence)
        try c.encodeIfPresent(count, forKey: .count)
        try c.encodeIfPresent(contextBefore, forKey: .contextBefore)
        try c.encodeIfPresent(contextAfter, forKey: .contextAfter)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(deleted, forKey: .deleted)
    }
}

public extension YapSyncLearnedCorrection {
    init(_ correction: YapLearnedCorrection) {
        let stamp = correction.updatedAt.timeIntervalSince1970
        if correction.deleted {
            self.init(
                id: correction.wireID, heard: correction.heard, intended: correction.intended,
                updatedAt: stamp, deleted: true
            )
        } else {
            self.init(
                id: correction.wireID,
                heard: correction.heard,
                intended: correction.intended,
                kind: correction.kind?.rawValue,
                confidence: correction.confidence,
                count: correction.count,
                contextBefore: correction.contextBefore.isEmpty ? nil : correction.contextBefore,
                contextAfter: correction.contextAfter.isEmpty ? nil : correction.contextAfter,
                updatedAt: stamp,
                deleted: false
            )
        }
    }
}

/// Body of `POST /v1/sync`.
public struct YapSyncPayload: Codable, Equatable, Sendable {
    public var deviceId: String
    public var deviceName: String
    public var since: Double
    public var dictations: [YapSyncDictation]
    public var vocabulary: [YapSyncVocabularyEntry]
    public var snippets: [YapSyncSnippet]
    /// Always sent empty (`YapSyncMerger.makePayload`): a Mac keeps no turns of an iPhone's. The
    /// key stays, as every Mac has been sent it.
    public var ambientTurns: [YapSyncAmbientTurn]
    /// New lines of the iPhone's diagnostic log (`YapDiagnosticLog`), oldest first. The Mac
    /// appends them to `~/Library/Logs/yap/iphone.log`. Events only, never anything said.
    /// Left out of the body when there are none.
    public var diagnosticLogs: [String]
    /// Learned corrections this iPhone has something to say about: one made here, or one the
    /// user forgot here (`deleted`, which mutes it on the Mac). Sent as an empty list when
    /// there is nothing, so the Mac knows this build syncs them; `nil` leaves the key out.
    public var learnedCorrections: [YapSyncLearnedCorrection]?

    public init(
        deviceId: String,
        deviceName: String,
        since: Double,
        dictations: [YapSyncDictation] = [],
        vocabulary: [YapSyncVocabularyEntry] = [],
        snippets: [YapSyncSnippet] = [],
        ambientTurns: [YapSyncAmbientTurn] = [],
        diagnosticLogs: [String] = [],
        learnedCorrections: [YapSyncLearnedCorrection]? = nil
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.since = since
        self.dictations = dictations
        self.vocabulary = vocabulary
        self.snippets = snippets
        self.ambientTurns = ambientTurns
        self.diagnosticLogs = diagnosticLogs
        self.learnedCorrections = learnedCorrections
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId, deviceName, since, dictations, vocabulary, snippets, ambientTurns, diagnosticLogs
        case learnedCorrections
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        since = try c.decode(Double.self, forKey: .since)
        dictations = try c.decodeIfPresent([YapSyncDictation].self, forKey: .dictations) ?? []
        vocabulary = try c.decodeIfPresent([YapSyncVocabularyEntry].self, forKey: .vocabulary) ?? []
        snippets = try c.decodeIfPresent([YapSyncSnippet].self, forKey: .snippets) ?? []
        ambientTurns = try c.decodeIfPresent([YapSyncAmbientTurn].self, forKey: .ambientTurns) ?? []
        diagnosticLogs = try c.decodeIfPresent([String].self, forKey: .diagnosticLogs) ?? []
        learnedCorrections = YapSyncLossy.list(c, .learnedCorrections)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(deviceName, forKey: .deviceName)
        try c.encode(since, forKey: .since)
        try c.encode(dictations, forKey: .dictations)
        try c.encode(vocabulary, forKey: .vocabulary)
        try c.encode(snippets, forKey: .snippets)
        try c.encode(ambientTurns, forKey: .ambientTurns)
        if !diagnosticLogs.isEmpty {
            try c.encode(diagnosticLogs, forKey: .diagnosticLogs)
        }
        try c.encodeIfPresent(learnedCorrections, forKey: .learnedCorrections)
    }
}

/// A list in which one entry that cannot be read is dropped on its own.
enum YapSyncLossy {
    private struct Entry<Element: Decodable>: Decodable {
        let element: Element?
        init(from decoder: Decoder) throws {
            element = try? Element(from: decoder)
        }
    }

    /// `nil` when the key is missing or null, which is not the same as an empty list.
    static func list<Element: Decodable, Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        _ key: Key
    ) -> [Element]? {
        guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else { return nil }
        return ((try? container.decode([Entry<Element>].self, forKey: key)) ?? []).compactMap(\.element)
    }
}

/// Body of `POST /v1/logs`: diagnostic log lines on their own, for a backlog that did not
/// fit into one sync. The Mac calls the list `lines` here, and `diagnosticLogs` in `/v1/sync`.
public struct YapDiagnosticLogUpload: Codable, Equatable, Sendable {
    public var deviceId: String
    public var deviceName: String
    public var lines: [String]

    public init(deviceId: String, deviceName: String, lines: [String]) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.lines = lines
    }
}

/// `200 OK` body of `POST /v1/logs`: how many lines the Mac added to `iphone.log`.
public struct YapDiagnosticLogUploadResponse: Codable, Equatable, Sendable {
    public var written: Int

    public init(written: Int) {
        self.written = written
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        written = try c.decodeIfPresent(Int.self, forKey: .written) ?? 0
    }
}

/// `200 OK` body of `POST /v1/sync`: the payload fields plus `serverTime` and `macName`.
public struct YapSyncResponse: Codable, Equatable, Sendable {
    public var deviceId: String
    public var deviceName: String
    public var since: Double
    public var dictations: [YapSyncDictation]
    public var vocabulary: [YapSyncVocabularyEntry]
    public var snippets: [YapSyncSnippet]
    public var ambientTurns: [YapSyncAmbientTurn]
    public var serverTime: Double
    public var macName: String
    /// The Mac's Tailscale address, when it has one. Reaches the Mac away from its Wi-Fi.
    public var tailscaleHost: String?
    /// Every learned correction the Mac trusts, and the ones it stopped trusting as removals.
    /// `nil` from a Mac that does not sync them yet; an empty list when it has none.
    public var learnedCorrections: [YapSyncLearnedCorrection]?
    /// What the Mac can do for Paired Mac Compute. `nil` from a Mac that does not offer it.
    public var compute: YapMacComputeCapabilities?
    /// The Mac's own id for itself. `nil` from a Mac that does not say.
    public var macId: String?

    public init(
        deviceId: String = "",
        deviceName: String = "",
        since: Double = 0,
        dictations: [YapSyncDictation] = [],
        vocabulary: [YapSyncVocabularyEntry] = [],
        snippets: [YapSyncSnippet] = [],
        ambientTurns: [YapSyncAmbientTurn] = [],
        serverTime: Double,
        macName: String,
        tailscaleHost: String? = nil,
        learnedCorrections: [YapSyncLearnedCorrection]? = nil,
        compute: YapMacComputeCapabilities? = nil,
        macId: String? = nil
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.since = since
        self.dictations = dictations
        self.vocabulary = vocabulary
        self.snippets = snippets
        self.ambientTurns = ambientTurns
        self.serverTime = serverTime
        self.macName = macName
        self.tailscaleHost = tailscaleHost
        self.learnedCorrections = learnedCorrections
        self.compute = compute
        self.macId = macId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        since = try c.decodeIfPresent(Double.self, forKey: .since) ?? 0
        dictations = try c.decodeIfPresent([YapSyncDictation].self, forKey: .dictations) ?? []
        vocabulary = try c.decodeIfPresent([YapSyncVocabularyEntry].self, forKey: .vocabulary) ?? []
        snippets = try c.decodeIfPresent([YapSyncSnippet].self, forKey: .snippets) ?? []
        ambientTurns = try c.decodeIfPresent([YapSyncAmbientTurn].self, forKey: .ambientTurns) ?? []
        serverTime = try c.decodeIfPresent(Double.self, forKey: .serverTime) ?? 0
        macName = try c.decodeIfPresent(String.self, forKey: .macName) ?? "Mac"
        tailscaleHost = try c.decodeIfPresent(String.self, forKey: .tailscaleHost)
        learnedCorrections = YapSyncLossy.list(c, .learnedCorrections)
        // A summary Yap cannot read costs the summary, never the sync.
        compute = try? c.decodeIfPresent(YapMacComputeCapabilities.self, forKey: .compute)
        macId = try? c.decodeIfPresent(String.self, forKey: .macId)
    }
}

// MARK: - Paste Into the Mac

/// Body of `POST /v1/paste`: one finished dictation for the Mac to paste into whatever
/// field has focus there.
public struct YapMacPasteRequest: Codable, Equatable, Sendable {
    /// Uppercase UUID of the dictation, the same id it has in history and in `/v1/sync`.
    public var id: String
    public var text: String
    public var rawText: String
    /// `actionButton`, `keyboard` or `app`.
    public var source: String
    public var deviceName: String

    public init(id: String, text: String, rawText: String, source: String, deviceName: String) {
        self.id = id
        self.text = text
        self.rawText = rawText
        self.source = source
        self.deviceName = deviceName
    }

    public init(
        id: UUID,
        text: String,
        rawText: String,
        source: YapDictationSource = .actionButton,
        deviceName: String
    ) {
        self.init(
            id: YapSyncID.string(from: id),
            text: text,
            rawText: rawText,
            source: source.syncValue,
            deviceName: deviceName
        )
    }
}

/// `200 OK` body of `POST /v1/paste`.
public struct YapMacPasteResponse: Codable, Equatable, Sendable {
    public var pasted: Bool
    /// Why nothing was pasted, for example `noFocusedInput`.
    public var reason: String?
    /// The app that received the text.
    public var appName: String?
    public var macName: String?

    public init(pasted: Bool, reason: String? = nil, appName: String? = nil, macName: String? = nil) {
        self.pasted = pasted
        self.reason = reason
        self.appName = appName
        self.macName = macName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pasted = try c.decodeIfPresent(Bool.self, forKey: .pasted) ?? false
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        macName = try c.decodeIfPresent(String.self, forKey: .macName)
    }
}

/// How an attempt to paste into the Mac ended. None of these is an error to show: the text
/// is already on the iPhone's clipboard either way.
public enum YapMacPasteOutcome: Equatable, Sendable {
    case pasted(appName: String?, macName: String?)
    /// The Mac answered but did not paste (nothing focused, endpoint missing, pairing revoked).
    case notPasted(reason: String?)
    /// No address answered in time. The usual case away from the Mac.
    case unreachable

    public var didPaste: Bool {
        if case .pasted = self { return true }
        return false
    }
}

/// The confirmation shown after an Action Button dictation.
public struct YapPasteFeedback: Equatable, Sendable {
    public var title: String
    public var subtitle: String?
    public var didPasteOnMac: Bool

    public static let clipboardTitle = "Copied to Clipboard"

    public init(outcome: YapMacPasteOutcome?) {
        if case let .pasted(appName, macName)? = outcome {
            title = "Pasted into \(Self.name(appName)) on \(Self.name(macName))"
            subtitle = "Also copied to clipboard"
            didPasteOnMac = true
        } else {
            title = Self.clipboardTitle
            subtitle = nil
            didPasteOnMac = false
        }
    }

    private static func name(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Mac" : trimmed
    }
}

// MARK: - Identifier & Model Mapping

public enum YapSyncID {
    /// Yap ids are UUIDs. An id that is not one still maps to a stable UUID, so a
    /// foreign record merges to the same local record on every sync.
    public static func uuid(from string: String) -> UUID {
        if let uuid = UUID(uuidString: string) {
            return uuid
        }
        var a: UInt64 = 0xcbf2_9ce4_8422_2325
        var b: UInt64 = 0x8422_2325_cbf2_9ce4
        for byte in string.utf8 {
            a = (a ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            b = (b ^ UInt64(byte) ^ 0x5f) &* 0x0000_0100_0000_01b3
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8((a >> (UInt64(i) * 8)) & 0xff)
            bytes[8 + i] = UInt8((b >> (UInt64(i) * 8)) & 0xff)
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    public static func string(from uuid: UUID) -> String {
        uuid.uuidString
    }
}

public extension YapDictationSource {
    /// Value sent in `YapSyncDictation.source`.
    var syncValue: String {
        switch self {
        case .app, .simulatorDemo: return "app"
        case .keyboard: return "keyboard"
        case .actionButton: return "actionButton"
        case .mac: return "mac"
        }
    }

    init(syncValue: String) {
        switch syncValue {
        case "keyboard": self = .keyboard
        case "app": self = .app
        case "actionButton": self = .actionButton
        default: self = .mac
        }
    }
}

public extension YapSyncDictation {
    init(_ item: YapDictationItem) {
        self.init(
            id: YapSyncID.string(from: item.id),
            text: item.formattedText,
            rawText: item.rawText,
            createdAt: item.createdAt.timeIntervalSince1970,
            source: item.source.syncValue,
            wordCount: item.wordCount
        )
    }

    var localItem: YapDictationItem {
        YapDictationItem(
            id: YapSyncID.uuid(from: id),
            rawText: rawText.isEmpty ? text : rawText,
            formattedText: text,
            createdAt: Date(timeIntervalSince1970: createdAt),
            durationSeconds: 0,
            engineUsed: .parakeetLocal,
            source: YapDictationSource(syncValue: source)
        )
    }
}

public extension YapSyncVocabularyEntry {
    init(_ entry: YapVocabularyEntry) {
        self.init(
            id: YapSyncID.string(from: entry.id),
            spoken: entry.spokenForm,
            replacement: entry.replacement,
            updatedAt: entry.updatedAt.timeIntervalSince1970,
            deleted: entry.isDeleted
        )
    }

    var localEntry: YapVocabularyEntry {
        YapVocabularyEntry(
            id: YapSyncID.uuid(from: id),
            spokenForm: spoken,
            replacement: replacement,
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            isDeleted: deleted
        )
    }
}

public extension YapSyncSnippet {
    init(_ snippet: YapSnippet) {
        self.init(
            id: YapSyncID.string(from: snippet.id),
            trigger: snippet.trigger,
            expansion: snippet.expansion,
            updatedAt: snippet.updatedAt.timeIntervalSince1970,
            deleted: snippet.isDeleted
        )
    }

    /// The wire format has no chip label, so an existing local label is kept and a
    /// new snippet gets one derived from its trigger.
    func localSnippet(keepingLabelFrom existing: YapSnippet? = nil) -> YapSnippet {
        YapSnippet(
            id: YapSyncID.uuid(from: id),
            label: existing?.label ?? YapSyncSnippet.label(forTrigger: trigger),
            trigger: trigger,
            expansion: expansion,
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            isDeleted: deleted
        )
    }

    static func label(forTrigger trigger: String) -> String {
        let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "Snippet" }
        return first.uppercased() + trimmed.dropFirst()
    }
}

public extension YapSyncAmbientTurn {
    init(_ turn: YapTranscriptTurn) {
        self.init(
            id: YapSyncID.string(from: turn.id),
            speaker: turn.speaker,
            text: turn.text,
            timestamp: turn.timestamp.timeIntervalSince1970,
            source: turn.source.rawValue
        )
    }

    var localTurn: YapTranscriptTurn {
        YapTranscriptTurn(
            id: YapSyncID.uuid(from: id),
            speaker: speaker,
            text: text,
            timestamp: Date(timeIntervalSince1970: timestamp),
            source: source == "meeting" ? .meeting : .ambient,
            origin: .mac
        )
    }
}

// MARK: - Merge

/// Everything on this device that takes part in sync.
public struct YapSyncSnapshot: Equatable, Sendable {
    public var history: [YapDictationItem]
    public var vocabulary: [YapVocabularyEntry]
    public var snippets: [YapSnippet]
    public var turns: [YapTranscriptTurn]
    /// Learned corrections, tombstones included.
    public var learned: [YapLearnedCorrection]

    public init(
        history: [YapDictationItem] = [],
        vocabulary: [YapVocabularyEntry] = [],
        snippets: [YapSnippet] = [],
        turns: [YapTranscriptTurn] = [],
        learned: [YapLearnedCorrection] = []
    ) {
        self.history = history
        self.vocabulary = vocabulary
        self.snippets = snippets
        self.turns = turns
        self.learned = learned
    }
}

public enum YapSyncMerger {
    public static let historyLimit = 200
    public static let turnLimit = 500

    /// Builds the `POST /v1/sync` body. With `changedAfter == nil` every local record is
    /// sent (first sync and "Sync Now"); otherwise only dictations created after that moment.
    /// Vocabulary and snippets are small and always sent in full, tombstones included. The
    /// snapshot's turns are left out: a Mac has nowhere to keep them.
    ///
    /// - Parameter settledBefore: reserved for unsettled-turn gating (`unsettled`).
    public static func makePayload(
        deviceId: String,
        deviceName: String,
        since: Double,
        snapshot: YapSyncSnapshot,
        changedAfter: Date? = nil,
        settledBefore: Date = .distantFuture,
        diagnosticLogs: [String] = []
    ) -> YapSyncPayload {
        let dictations = snapshot.history.filter { item in
            guard let changedAfter else { return true }
            return item.createdAt > changedAfter
        }
        _ = settledBefore
        return YapSyncPayload(
            deviceId: deviceId,
            deviceName: deviceName,
            since: since,
            dictations: dictations.map(YapSyncDictation.init),
            vocabulary: snapshot.vocabulary.map(YapSyncVocabularyEntry.init),
            snippets: snapshot.snippets.map(YapSyncSnippet.init),
            diagnosticLogs: diagnosticLogs,
            learnedCorrections: YapLearnedCorrections.outbound(snapshot.learned)
        )
    }

    /// What was heard on this iPhone so lately that it may yet have to go: somebody in Ghost Mode
    /// who turns up now takes the last moments with them (`YapGhostQuarantine.settleTime`). What a Mac
    /// sent is not among it.
    public static func unsettled(_ turns: [YapTranscriptTurn], settledBefore: Date) -> [YapTranscriptTurn] {
        turns.filter { $0.origin == nil && $0.timestamp > settledBefore }
    }

    /// Folds a Mac response into local data. Applying the same response twice gives the same result.
    ///
    /// - Parameter macClockOffset: the Mac's clock minus this iPhone's, in seconds, from
    ///   `YapPeerClockSkewEstimator`.
    public static func merge(
        local: YapSyncSnapshot,
        remote: YapSyncResponse,
        deletedDictationIds: Set<UUID> = [],
        deletedTurnIds: Set<UUID> = [],
        macClockOffset: TimeInterval = 0
    ) -> YapSyncSnapshot {
        YapSyncSnapshot(
            history: mergeHistory(local.history, remote.dictations, deleted: deletedDictationIds),
            vocabulary: mergeVocabulary(local.vocabulary, remote.vocabulary),
            snippets: mergeSnippets(local.snippets, remote.snippets),
            turns: mergeTurns(
                local.turns, remote.ambientTurns, deleted: deletedTurnIds, macClockOffset: macClockOffset
            ),
            // A Mac that does not sync corrections yet leaves the local list as it is.
            learned: remote.learnedCorrections.map { YapLearnedCorrections.merge(local: local.learned, remote: $0) }
                ?? local.learned
        )
    }

    /// Union by id. The local copy wins, since it carries engine and duration details the wire drops.
    public static func mergeHistory(
        _ local: [YapDictationItem],
        _ remote: [YapSyncDictation],
        deleted: Set<UUID> = []
    ) -> [YapDictationItem] {
        var byId: [UUID: YapDictationItem] = [:]
        for item in local {
            byId[item.id] = item
        }
        for wire in remote {
            let item = wire.localItem
            guard byId[item.id] == nil, !deleted.contains(item.id) else { continue }
            guard !item.formattedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            byId[item.id] = item
        }
        let sorted = byId.values.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        return Array(sorted.prefix(historyLimit))
    }

    /// Union by id, oldest first, matching how `YapSharedStore` keeps turns. A turn deleted
    /// on this iPhone is not taken back from the Mac. A sentence both devices heard stays in
    /// the list twice, the less clear version linked to the other (`YapOneRoomDeduplicator`).
    public static func mergeTurns(
        _ local: [YapTranscriptTurn],
        _ remote: [YapSyncAmbientTurn],
        deleted: Set<UUID> = [],
        macClockOffset: TimeInterval = 0
    ) -> [YapTranscriptTurn] {
        var byId: [UUID: YapTranscriptTurn] = [:]
        for turn in local {
            byId[turn.id] = turn
        }
        for wire in remote {
            let turn = wire.localTurn
            guard byId[turn.id] == nil, !deleted.contains(turn.id) else { continue }
            byId[turn.id] = turn
        }
        let sorted = byId.values.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.id.uuidString < $1.id.uuidString
        }
        return YapOneRoomDeduplicator.linking(Array(sorted.suffix(turnLimit)), macClockOffset: macClockOffset)
    }

    /// Last write wins by `updatedAt`. On a tie the tombstone wins, so a deletion is never undone
    /// by an edit made in the same second.
    public static func remoteWins(
        localUpdatedAt: Date,
        localDeleted: Bool,
        remoteUpdatedAt: Double,
        remoteDeleted: Bool
    ) -> Bool {
        let localTime = localUpdatedAt.timeIntervalSince1970
        if remoteUpdatedAt > localTime { return true }
        if remoteUpdatedAt < localTime { return false }
        return remoteDeleted && !localDeleted
    }

    public static func mergeVocabulary(
        _ local: [YapVocabularyEntry],
        _ remote: [YapSyncVocabularyEntry]
    ) -> [YapVocabularyEntry] {
        var result = local
        var index: [UUID: Int] = [:]
        for (i, entry) in result.enumerated() {
            index[entry.id] = i
        }
        var added: [YapVocabularyEntry] = []
        var addedIndex: [UUID: Int] = [:]

        for wire in remote {
            let incoming = wire.localEntry
            if let i = index[incoming.id] {
                let current = result[i]
                if remoteWins(
                    localUpdatedAt: current.updatedAt,
                    localDeleted: current.isDeleted,
                    remoteUpdatedAt: wire.updatedAt,
                    remoteDeleted: wire.deleted
                ) {
                    result[i] = incoming
                }
            } else if let i = addedIndex[incoming.id] {
                // The same id twice in one response: keep the newer.
                if incoming.updatedAt >= added[i].updatedAt {
                    added[i] = incoming
                }
            } else {
                addedIndex[incoming.id] = added.count
                added.append(incoming)
            }
        }

        added.sort {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        return result + added
    }

    public static func mergeSnippets(
        _ local: [YapSnippet],
        _ remote: [YapSyncSnippet]
    ) -> [YapSnippet] {
        var result = local
        var index: [UUID: Int] = [:]
        for (i, snippet) in result.enumerated() {
            index[snippet.id] = i
        }
        var added: [YapSnippet] = []
        var addedIndex: [UUID: Int] = [:]

        for wire in remote {
            let id = YapSyncID.uuid(from: wire.id)
            if let i = index[id] {
                let current = result[i]
                if remoteWins(
                    localUpdatedAt: current.updatedAt,
                    localDeleted: current.isDeleted,
                    remoteUpdatedAt: wire.updatedAt,
                    remoteDeleted: wire.deleted
                ) {
                    result[i] = wire.localSnippet(keepingLabelFrom: current)
                }
            } else if let i = addedIndex[id] {
                if wire.updatedAt >= added[i].updatedAt.timeIntervalSince1970 {
                    added[i] = wire.localSnippet()
                }
            } else {
                addedIndex[id] = added.count
                added.append(wire.localSnippet())
            }
        }

        added.sort {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        return result + added
    }
}

// MARK: - Persisted Sync State

public struct YapSyncEndpoint: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// A host name or IP address, for example a Tailscale MagicDNS name.
        case host
        /// A Bonjour service found on the local network, or nearby without one.
        case bonjour
    }

    public var kind: Kind
    /// Host name or IP for `.host`; the Bonjour service name for `.bonjour`.
    public var name: String
    public var port: Int
    public var domain: String?

    public init(host: String, port: Int = YapPeerSyncConstants.defaultPort) {
        self.kind = .host
        self.name = host
        self.port = port
        self.domain = nil
    }

    public init(bonjourName: String, domain: String = "local.") {
        self.kind = .bonjour
        self.name = bonjourName
        self.port = YapPeerSyncConstants.defaultPort
        self.domain = domain
    }

    /// Parses what a person types: `mac-studio`, `100.64.0.7`, `mac.tailnet.ts.net:48391`,
    /// `http://mac.local:48391/`, `[fe80::1]:48391`. Returns `nil` when there is no usable host.
    public static func parse(_ input: String, defaultPort: Int = YapPeerSyncConstants.defaultPort) -> YapSyncEndpoint? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let range = text.range(of: "://") {
            text = String(text[range.upperBound...])
        }
        if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }
        guard !text.isEmpty, !text.contains(" ") else { return nil }

        var host = text
        var port = defaultPort

        if text.hasPrefix("[") {
            // Bracketed IPv6, optionally followed by :port.
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if rest.hasPrefix(":") {
                guard let parsed = Int(rest.dropFirst()), (1...65535).contains(parsed) else { return nil }
                port = parsed
            }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            host = String(text[..<colon])
            guard let parsed = Int(text[text.index(after: colon)...]), (1...65535).contains(parsed) else { return nil }
            port = parsed
        }

        guard !host.isEmpty else { return nil }
        return YapSyncEndpoint(host: host, port: port)
    }

    public var displayName: String {
        switch kind {
        case .host:
            return port == YapPeerSyncConstants.defaultPort ? name : "\(name):\(port)"
        case .bonjour:
            return name
        }
    }

    /// Value for the HTTP `Host` header.
    public var hostHeader: String {
        switch kind {
        case .host:
            return name.contains(":") ? "[\(name)]:\(port)" : "\(name):\(port)"
        case .bonjour:
            return "yap-sync.local"
        }
    }
}

public struct YapSyncState: Codable, Equatable, Sendable {
    /// Stable id of this iPhone, sent as `deviceId`.
    public var deviceId: String
    /// Where this iPhone paired: the Bonjour service, or the host that was typed in.
    public var endpoint: YapSyncEndpoint?
    /// The address the Mac reported for itself when pairing; tried when `endpoint` is unreachable.
    public var fallbackEndpoint: YapSyncEndpoint?
    /// The address the last successful sync used; tried first next time.
    public var lastWorkingEndpoint: YapSyncEndpoint?
    public var macName: String?
    public var isPaired: Bool
    /// Local clock, seconds since 1970.
    public var lastSyncedAt: Double?
    /// The Mac's `serverTime` from the last sync; sent back as `since`.
    public var lastServerTime: Double
    /// Local clock when the last payload was built; newer dictations and turns are sent next time.
    public var lastPushedAt: Double?
    public var lastErrorMessage: String?
    /// Dictations deleted on this iPhone, so a sync does not bring them back.
    public var deletedDictationIds: [UUID]
    /// The "Away From This Wi-Fi" host Yap last filled in from the Mac's own report. While the
    /// saved host still matches it, a newer report may replace it; anything else was typed.
    public var autoFilledTailscaleHost: String?
    /// Ambient and meeting turns deleted on this iPhone, so a sync does not bring them back.
    /// Optional so that a state saved by an earlier build still decodes.
    public var deletedTurnIds: [UUID]?
    /// Every Mac this iPhone is paired with, the Primary Sync Mac included. The fields above
    /// describe that primary. `nil` in a state saved by a build that knew one Mac: read
    /// `macs`, which shows that Mac too. See `YapComputeModels.swift`.
    public var pairedMacs: [YapPairedMac]?
    /// Linux servers this iPhone may have dictations transcribed by. In a list of their own, so that
    /// nothing that syncs, pastes, or sends photos to `macs` can ever reach one. See `YapComputeServers.swift`.
    public internal(set) var computeServers: [YapPairedMac]?
    /// Settings could not be saved when the primary's "Away From This Wi-Fi" host changed, and
    /// still hold the old one. Until they are, the primary's own record is what counts. See
    /// `YapSharedStore.saveAwayHost`.
    public internal(set) var owesAwayHostToSettings: Bool?

    public static let deletedLimit = 400
    /// The timeline holds up to 500 turns, and Clear Timeline deletes them all at once.
    public static let deletedTurnLimit = 1_000

    public init(
        deviceId: String = UUID().uuidString,
        endpoint: YapSyncEndpoint? = nil,
        fallbackEndpoint: YapSyncEndpoint? = nil,
        lastWorkingEndpoint: YapSyncEndpoint? = nil,
        macName: String? = nil,
        isPaired: Bool = false,
        lastSyncedAt: Double? = nil,
        lastServerTime: Double = 0,
        lastPushedAt: Double? = nil,
        lastErrorMessage: String? = nil,
        deletedDictationIds: [UUID] = [],
        autoFilledTailscaleHost: String? = nil
    ) {
        self.deviceId = deviceId
        self.endpoint = endpoint
        self.fallbackEndpoint = fallbackEndpoint
        self.lastWorkingEndpoint = lastWorkingEndpoint
        self.macName = macName
        self.isPaired = isPaired
        self.lastSyncedAt = lastSyncedAt
        self.lastServerTime = lastServerTime
        self.lastPushedAt = lastPushedAt
        self.lastErrorMessage = lastErrorMessage
        self.deletedDictationIds = deletedDictationIds
        self.autoFilledTailscaleHost = autoFilledTailscaleHost
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        endpoint = try c.decodeIfPresent(YapSyncEndpoint.self, forKey: .endpoint)
        // Addresses that were good on one link, kept by an earlier build.
        fallbackEndpoint = YapPairedMac.lasting(try c.decodeIfPresent(YapSyncEndpoint.self, forKey: .fallbackEndpoint))
        lastWorkingEndpoint = YapPairedMac.lasting(
            try c.decodeIfPresent(YapSyncEndpoint.self, forKey: .lastWorkingEndpoint))
        macName = try c.decodeIfPresent(String.self, forKey: .macName)
        isPaired = try c.decode(Bool.self, forKey: .isPaired)
        lastSyncedAt = try c.decodeIfPresent(Double.self, forKey: .lastSyncedAt)
        lastServerTime = try c.decode(Double.self, forKey: .lastServerTime)
        lastPushedAt = try c.decodeIfPresent(Double.self, forKey: .lastPushedAt)
        lastErrorMessage = try c.decodeIfPresent(String.self, forKey: .lastErrorMessage)
        deletedDictationIds = try c.decode([UUID].self, forKey: .deletedDictationIds)
        autoFilledTailscaleHost = try c.decodeIfPresent(String.self, forKey: .autoFilledTailscaleHost)
        deletedTurnIds = try c.decodeIfPresent([UUID].self, forKey: .deletedTurnIds)
        pairedMacs = try c.decodeIfPresent([YapPairedMac].self, forKey: .pairedMacs)
        computeServers = (try? c.decodeIfPresent([YapPairedMac].self, forKey: .computeServers))?
            .filter { $0.kind == .linuxServer }
        owesAwayHostToSettings = try c.decodeIfPresent(Bool.self, forKey: .owesAwayHostToSettings)
    }

    public mutating func rememberDeletedDictation(_ id: UUID) {
        guard !deletedDictationIds.contains(id) else { return }
        deletedDictationIds.append(id)
        if deletedDictationIds.count > Self.deletedLimit {
            deletedDictationIds.removeFirst(deletedDictationIds.count - Self.deletedLimit)
        }
    }

    public mutating func rememberDeletedTurns(_ ids: [UUID]) {
        var known = deletedTurnIds ?? []
        var seen = Set(known)
        known.append(contentsOf: ids.filter { seen.insert($0).inserted })
        if known.count > Self.deletedTurnLimit {
            known.removeFirst(known.count - Self.deletedTurnLimit)
        }
        deletedTurnIds = known
    }

    /// Addresses to try, most promising first: the one that worked last time, the one paired
    /// with, the one the Mac reported, then an extra host such as a Tailscale name.
    public func endpointCandidates(extra: YapSyncEndpoint? = nil) -> [YapSyncEndpoint] {
        var seen = Set<YapSyncEndpoint>()
        return [lastWorkingEndpoint, endpoint, fallbackEndpoint, extra]
            .compactMap { $0 }
            .filter { seen.insert($0).inserted }
    }

    /// Forgets every paired Mac.
    public mutating func resetPairing() {
        pairedMacs = nil
        owesAwayHostToSettings = nil
        endpoint = nil
        fallbackEndpoint = nil
        lastWorkingEndpoint = nil
        macName = nil
        isPaired = false
        lastSyncedAt = nil
        lastServerTime = 0
        lastPushedAt = nil
        lastErrorMessage = nil
    }

    /// The port the Mac's sync server answers on, for an address that arrives without one.
    public var knownPort: Int {
        for candidate in [fallbackEndpoint, lastWorkingEndpoint, endpoint] {
            if let candidate, candidate.kind == .host { return candidate.port }
        }
        return YapPeerSyncConstants.defaultPort
    }
}

// MARK: - Tailscale Auto-Fill

/// Fills in the "Away From This Wi-Fi" host in Settings from the Tailscale address the Mac
/// reports when pairing and on every sync, so it does not have to be typed.
public enum YapTailscaleAutoFill {
    /// Saves `reported` as the extra host when that field is empty or still holds the value
    /// Yap filled in earlier. A host the person typed themselves is left alone.
    ///
    /// - Parameter port: the port to use when `reported` does not carry one.
    /// - Returns: `true` when `settings` changed and should be saved.
    @discardableResult
    public static func apply(
        reported: String?,
        port: Int = YapPeerSyncConstants.defaultPort,
        settings: inout YapSettings,
        state: inout YapSyncState
    ) -> Bool {
        guard let reported, let endpoint = YapSyncEndpoint.parse(reported, defaultPort: port) else {
            return false
        }
        let saved = settings.macCompanionHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard saved.isEmpty || saved == state.autoFilledTailscaleHost else { return false }

        state.autoFilledTailscaleHost = endpoint.name
        guard settings.macCompanionHost != endpoint.name || settings.macCompanionPort != endpoint.port else {
            return false
        }
        settings.macCompanionHost = endpoint.name
        settings.macCompanionPort = endpoint.port
        return true
    }
}

public enum YapSyncStatusFormatter {
    /// "Synced · just now", "Synced · 4 min ago", "Synced · 2 hr ago", "Synced · 3 days ago".
    public static func syncedLabel(lastSyncedAt: Double?, now: Date = Date()) -> String {
        guard let lastSyncedAt else { return "Not synced yet" }
        return "Synced · " + relative(seconds: now.timeIntervalSince1970 - lastSyncedAt)
    }

    public static func relative(seconds: TimeInterval) -> String {
        let s = max(0, seconds)
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86_400 { return "\(Int(s / 3600)) hr ago" }
        let days = Int(s / 86_400)
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }
}

// MARK: - HTTP

public struct YapHTTPRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data

    public init(method: String, path: String, headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }

    /// Serialized HTTP/1.1 request. `Connection: close` keeps the exchange to one request per socket.
    public func serialized(hostHeader: String) -> Data {
        var lines = ["\(method) \(path) HTTP/1.1"]
        var all = headers
        all["Host"] = hostHeader
        // A request for something other than JSON (cover art) names its own type.
        if all["Accept"] == nil {
            all["Accept"] = "application/json"
        }
        all["Connection"] = "close"
        all["User-Agent"] = "Yap-iOS/\(YapPeerSyncConstants.protocolVersion)"
        if method != "GET" || !body.isEmpty {
            all["Content-Type"] = "application/json"
            all["Content-Length"] = String(body.count)
        }
        for key in all.keys.sorted() {
            lines.append("\(key): \(all[key] ?? "")")
        }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(body)
        return data
    }
}

public struct YapHTTPResponse: Equatable, Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public enum YapHTTPResponseParser {
    /// Returns a response once `data` holds a complete one, `nil` while more bytes are needed,
    /// and `nil` for one that never will be. Handles `Content-Length`, `Transfer-Encoding:
    /// chunked`, and read-until-close bodies. What comes from a socket is read as it arrives
    /// instead: see `YapHTTPResponseReader`.
    public static func parse(_ data: Data, isComplete: Bool) -> YapHTTPResponse? {
        var reader = YapHTTPResponseReader()
        guard let response = try? reader.append(data) else { return isComplete ? reader.finish() : nil }
        return response
    }
}

public enum YapPeerSyncError: Error, Equatable, LocalizedError, Sendable {
    case invalidEndpoint
    case notPaired
    case unreachable(String)
    case timedOut
    case badResponse
    case notYap
    /// 401 / 403: the token was revoked, or the PIN was wrong.
    case unauthorized
    /// A pairing that is encrypted was turned down in the clear, which anyone on the network can
    /// do. It says nothing about the pairing: never a reason to forget the Mac or its token.
    case unauthenticatedRefusal
    case pairingNotActive
    case server(status: Int, message: String?)
    /// 426 about versions: the Mac syncs nothing until it or this iPhone is updated. With which Yap
    /// the Mac runs.
    case updateRequired(YapSyncPeerInfo)

    /// A short code for the diagnostic log: `unreachable`, `timeout`, `http_401`.
    public var diagnosticCode: String {
        switch self {
        case .invalidEndpoint: return "invalid_endpoint"
        case .notPaired: return "not_paired"
        case .unreachable: return "unreachable"
        case .timedOut: return "timeout"
        case .badResponse: return "bad_response"
        case .notYap: return "not_yap"
        case .unauthorized: return "http_401"
        case .unauthenticatedRefusal: return "unauthenticated_refusal"
        case .pairingNotActive: return "pairing_not_active"
        case .server(let status, _): return "http_\(status)"
        case .updateRequired: return "update_required"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "That host name doesn't look right."
        case .notPaired:
            return "Pair with your Mac first."
        case .unreachable:
            return "Couldn't reach your Mac. Check that Yap is open on it, and that both are on the same network or close together with Wi-Fi and Bluetooth on."
        case .timedOut:
            return "Your Mac didn't answer in time."
        case .badResponse:
            return "Your Mac sent something Yap couldn't read."
        case .notYap:
            return "That address isn't running Yap Sync."
        case .unauthorized:
            return "Your Mac didn't accept this iPhone. Pair again."
        case .unauthenticatedRefusal:
            return "Yap couldn't confirm that this answer came from your Mac. If you unpaired this iPhone there, pair again."
        case .pairingNotActive:
            return "Open Yap on your Mac and choose Pair iPhone to show a PIN."
        case .server(let status, let message):
            if let message, !message.isEmpty { return message }
            return "Your Mac answered with an error (\(status))."
        case .updateRequired:
            return "Yap needs an update before your iPhone and Mac can sync. See Paired Computers & Sync."
        }
    }
}

/// How long a Mac found by its Bonjour name is given to connect.
///
/// Such a Mac may be on the same network, and then it answers at once. It may also be beside
/// this iPhone with no network between them (on a plane, or on a Wi-Fi that keeps its guests
/// apart). The two then talk over Apple's peer-to-peer Wi-Fi, which takes a few seconds to come
/// up when neither has used it for a while. A fixed address never goes that way, so nothing
/// here changes how long one of those is waited for.
public enum YapProximity {
    /// The least a Bonjour connection is given to come up.
    public static let connectFloor: TimeInterval = 4.0
    /// A whole paste to a Mac that a moment ago answered at its Bonjour name: the connection
    /// may have to come up again, and the Mac still has to answer.
    public static let pasteBudget: TimeInterval = 5.0

    /// How long `endpoint` gets to accept a connection when nothing is tried after it, never
    /// more than `timeout`, which is all the time there is.
    public static func connectTimeout(
        _ requested: TimeInterval, to endpoint: YapSyncEndpoint, timeout: TimeInterval
    ) -> TimeInterval {
        min(timeout, endpoint.kind == .bonjour ? max(requested, connectFloor) : requested)
    }

    /// The time for asking all of `candidates` at once: `base`, or enough for a Bonjour name
    /// among them. An address that answers sooner ends the wait, so only a Mac that is not
    /// there takes this long. For a check nobody waits for, or within a deadline of its own.
    public static func budget(_ base: TimeInterval, reaching candidates: [YapSyncEndpoint]) -> TimeInterval {
        candidates.contains { $0.kind == .bonjour } ? max(base, connectFloor) : base
    }

    /// `169.254.0.0/16` and `fe80::/10`: good on one link for as long as that link is up.
    static func isLinkLocal(_ host: String) -> Bool {
        let host = host.lowercased()
        if host.hasPrefix("169.254.") { return true }
        return host.contains(":") && ["fe8", "fe9", "fea", "feb"].contains { host.hasPrefix($0) }
    }

    enum WalkFailure: Error {
        case outOfTime
        case unreachable
    }

    /// Tries `candidates` one after another until one is not out of reach. All of it, however
    /// many there are, is over when `timeout` is.
    ///
    /// Each gets `connectTimeout` to accept a connection, a Bonjour name too: were it given the
    /// time peer-to-peer Wi-Fi takes to come up, Tailscale, which is tried after it, would have
    /// none left. The last one has nothing after it, and gets that time. So does a Bonjour name
    /// that was cut short, once the others have failed, with what is left by then.
    static func walk<Answer>(
        _ candidates: [YapSyncEndpoint],
        timeout: TimeInterval,
        connectTimeout: TimeInterval,
        isUnreachable: (Error) -> Bool,
        send: (_ endpoint: YapSyncEndpoint, _ timeout: TimeInterval, _ connectTimeout: TimeInterval) async throws -> Answer
    ) async throws -> (answer: Answer, endpoint: YapSyncEndpoint) {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(max(0, timeout)))
        func remaining() -> TimeInterval { clock.now.duration(to: deadline) / .seconds(1) }

        var cutShort: [YapSyncEndpoint] = []
        for (index, endpoint) in candidates.enumerated() {
            try Task.checkCancellation()
            let left = remaining()
            // Spent on addresses that did not answer.
            guard left > 0 else { throw WalkFailure.outOfTime }
            let isLast = index == candidates.count - 1
            let connect = isLast
                ? Self.connectTimeout(connectTimeout, to: endpoint, timeout: left) : min(left, connectTimeout)
            do {
                return (try await send(endpoint, left, connect), endpoint)
            } catch {
                guard isUnreachable(error) else { throw error }
                // One that failed sooner said why, and would again.
                if !isLast, endpoint.kind == .bonjour, left - remaining() >= connect * 0.9 { cutShort.append(endpoint) }
            }
        }
        for endpoint in cutShort {
            try Task.checkCancellation()
            let left = remaining()
            guard left >= leastSecondTry else { break }
            do {
                return (try await send(endpoint, left, min(left, max(connectTimeout, connectFloor))), endpoint)
            } catch {
                guard isUnreachable(error) else { throw error }
            }
        }
        throw WalkFailure.unreachable
    }

    /// With less than this left, a Mac that did not connect a moment ago is not tried again.
    private static let leastSecondTry: TimeInterval = 1.0
}

public extension YapSyncEndpoint {
    /// Reached over a link and not a network, or perhaps: a Mac found by its Bonjour name, or a
    /// link-local address. Anyone close by can answer there, so nothing goes there in the clear.
    var isNearby: Bool {
        kind == .bonjour || YapProximity.isLinkLocal(name)
    }
}

/// Sends one request and returns one response. Replaceable in tests.
public protocol YapSyncTransport: Sendable {
    func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse

    /// As above, but gives up with `.unreachable` when no connection is up after
    /// `connectTimeout`. `.timedOut` then always means the request was sent and went unanswered.
    func send(
        _ request: YapHTTPRequest,
        to endpoint: YapSyncEndpoint,
        timeout: TimeInterval,
        connectTimeout: TimeInterval
    ) async throws -> YapHTTPResponse
}

public extension YapSyncTransport {
    func send(
        _ request: YapHTTPRequest,
        to endpoint: YapSyncEndpoint,
        timeout: TimeInterval,
        connectTimeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        try await send(request, to: endpoint, timeout: timeout)
    }
}

public final class YapPeerSyncClient: Sendable {
    let transport: YapSyncTransport
    let timeout: TimeInterval

    public init(transport: YapSyncTransport, timeout: TimeInterval = 8) {
        self.transport = transport
        self.timeout = timeout
    }

    #if canImport(Network)
    public convenience init(timeout: TimeInterval = 8) {
        self.init(transport: YapPhoneSyncE2EETransport.standard, timeout: timeout)
    }
    #endif

    public func ping(_ endpoint: YapSyncEndpoint) async throws -> YapSyncPing {
        let response = try await transport.send(
            YapHTTPRequest(method: "GET", path: "/v1/ping"),
            to: endpoint,
            timeout: min(timeout, 5)
        )
        try Self.check(response)
        guard let ping = try? JSONDecoder().decode(YapSyncPing.self, from: response.body) else {
            throw YapPeerSyncError.badResponse
        }
        guard ping.isYap else { throw YapPeerSyncError.notYap }
        return ping
    }

    public func sync(
        _ endpoint: YapSyncEndpoint,
        token: String,
        payload: YapSyncPayload
    ) async throws -> YapSyncResponse {
        try await syncReturningStatus(endpoint, token: token, payload: payload).response
    }

    /// `sync`, with the HTTP status the Mac answered with. Diagnostic log lines sent in the
    /// payload count as delivered only on a `200`.
    public func syncReturningStatus(
        _ endpoint: YapSyncEndpoint,
        token: String,
        payload: YapSyncPayload
    ) async throws -> (response: YapSyncResponse, status: Int) {
        let body = try JSONEncoder().encode(payload)
        let response = try await transport.send(
            YapHTTPRequest(
                method: "POST",
                path: "/v1/sync",
                headers: ["Authorization": "Bearer \(token)"],
                body: body
            ),
            to: endpoint,
            timeout: timeout
        )
        try Self.check(response)
        guard let decoded = try? JSONDecoder().decode(YapSyncResponse.self, from: response.body) else {
            throw YapPeerSyncError.badResponse
        }
        return (decoded, response.status)
    }

    /// Sends diagnostic log lines on their own (`POST /v1/logs`). Throws unless the Mac
    /// answers `200`, so the caller only moves its cursor once the lines have landed.
    /// Returns how many lines the Mac wrote.
    @discardableResult
    public func uploadLogs(
        _ endpoint: YapSyncEndpoint,
        token: String,
        upload: YapDiagnosticLogUpload
    ) async throws -> Int {
        let response = try await transport.send(
            try Self.logsHTTPRequest(token: token, upload: upload),
            to: endpoint,
            timeout: timeout
        )
        try Self.check(response)
        guard response.status == 200 else {
            throw YapPeerSyncError.server(status: response.status, message: nil)
        }
        return (try? JSONDecoder().decode(YapDiagnosticLogUploadResponse.self, from: response.body))?.written ?? 0
    }

    public static func logsHTTPRequest(token: String, upload: YapDiagnosticLogUpload) throws -> YapHTTPRequest {
        YapHTTPRequest(
            method: "POST",
            path: "/v1/logs",
            headers: ["Authorization": "Bearer \(token)"],
            body: try JSONEncoder().encode(upload)
        )
    }

    // MARK: Vibes & Cover Art

    /// `GET /v1/vibes`: the Mac's moods, sounds, days, meetings and trends.
    public func vibes(_ endpoint: YapSyncEndpoint, token: String) async throws -> YapVibesSnapshot {
        let response = try await transport.send(Self.vibesHTTPRequest(token: token), to: endpoint, timeout: timeout)
        try Self.check(response)
        guard let decoded = try? JSONDecoder().decode(YapVibesSnapshot.self, from: response.body) else {
            throw YapPeerSyncError.badResponse
        }
        return decoded
    }

    public static func vibesHTTPRequest(token: String) -> YapHTTPRequest {
        YapHTTPRequest(method: "GET", path: "/v1/vibes", headers: ["Authorization": "Bearer \(token)"])
    }

    /// `GET /v1/artwork/<id>`. With `cachedEtag` the request is conditional, and a cover that
    /// has not changed comes back as `.notModified` with no bytes. `.gone` is the Mac saying
    /// that it has no such cover; a Mac that cannot be reached throws.
    public func artwork(
        _ endpoint: YapSyncEndpoint,
        token: String,
        id: String,
        cachedEtag: String? = nil
    ) async throws -> YapArtworkResponse {
        guard let request = Self.artworkHTTPRequest(token: token, id: id, cachedEtag: cachedEtag) else {
            throw YapPeerSyncError.badResponse
        }
        let response = try await transport.send(request, to: endpoint, timeout: timeout)
        if response.status == 304 {
            return .notModified
        }
        if response.status == 404 || response.status == 410 {
            return .gone
        }
        try Self.check(response)
        guard response.status == 200, !response.body.isEmpty, response.body.count <= YapArtwork.maxBytes else {
            throw YapPeerSyncError.badResponse
        }
        return .image(response.body, etag: YapArtwork.etag(fromHeader: response.headers["etag"]))
    }

    /// `nil` for an id that is not 32 lowercase hex characters: it never reaches a path.
    public static func artworkHTTPRequest(token: String, id: String, cachedEtag: String?) -> YapHTTPRequest? {
        guard YapArtwork.isValidID(id) else { return nil }
        var headers = ["Authorization": "Bearer \(token)", "Accept": "image/*"]
        if let cachedEtag, YapArtwork.isValidEtag(cachedEtag) {
            headers["If-None-Match"] = "\"\(cachedEtag)\""
        }
        return YapHTTPRequest(method: "GET", path: "/v1/artwork/\(id)", headers: headers)
    }

    /// Time allowed for the whole paste, across every address. Long enough for a Tailscale
    /// connection over cellular that has to be brought up first.
    public static let pasteBudget: TimeInterval = 2.2
    /// How long the warm-up probes get to find the Mac.
    public static let probeBudget: TimeInterval = 2.5
    /// A probe's answer is trusted for this long.
    public static let warmEndpointLifetime: TimeInterval = 90
    /// The time for a paste whose probe was answered at `preferred`.
    public static func pasteBudget(preferring preferred: YapSyncEndpoint?) -> TimeInterval {
        preferred?.kind == .bonjour ? YapProximity.pasteBudget : pasteBudget
    }
    /// How long the address that answered the probe gets, alone, before every other
    /// address is tried alongside it.
    public static let warmHeadStart: TimeInterval = 0.7

    /// One `POST /v1/paste` to one address.
    public func paste(
        _ endpoint: YapSyncEndpoint,
        token: String,
        request: YapMacPasteRequest,
        timeout: TimeInterval = YapPeerSyncClient.pasteBudget,
        connectTimeout: TimeInterval? = nil
    ) async throws -> YapMacPasteResponse {
        let response = try await transport.send(
            Self.pasteHTTPRequest(token: token, request: request),
            to: endpoint,
            timeout: timeout,
            connectTimeout: connectTimeout ?? timeout
        )
        try Self.check(response)
        guard let decoded = try? JSONDecoder().decode(YapMacPasteResponse.self, from: response.body) else {
            throw YapPeerSyncError.badResponse
        }
        return decoded
    }

    public static func pasteHTTPRequest(token: String, request: YapMacPasteRequest) throws -> YapHTTPRequest {
        YapHTTPRequest(
            method: "POST",
            path: "/v1/paste",
            headers: ["Authorization": "Bearer \(token)"],
            body: try JSONEncoder().encode(request)
        )
    }

    // MARK: Finding The Mac Ahead Of Time

    /// Asks every address at once whether the Mac is there (`GET /v1/ping`) and returns the
    /// first that says yes, or `nil` when none does within `budget`.
    ///
    /// Run while the user is still talking, so by the time there is text to paste the
    /// fastest way to the Mac is already known and nothing is spent on addresses that do
    /// not answer.
    public func fastestReachable(
        candidates: [YapSyncEndpoint],
        budget: TimeInterval = YapPeerSyncClient.probeBudget
    ) async -> YapSyncEndpoint? {
        guard !candidates.isEmpty else { return nil }
        let transport = self.transport
        return await withTaskGroup(of: YapSyncEndpoint?.self) { group -> YapSyncEndpoint? in
            for candidate in candidates {
                group.addTask {
                    guard let response = try? await transport.send(
                        YapHTTPRequest(method: "GET", path: "/v1/ping"),
                        to: candidate,
                        timeout: budget,
                        connectTimeout: budget
                    ), (200..<300).contains(response.status),
                          let ping = try? JSONDecoder().decode(YapSyncPing.self, from: response.body),
                          ping.isYap else { return nil }
                    return candidate
                }
            }
            for await reached in group {
                if let reached {
                    group.cancelAll()
                    return reached
                }
            }
            return nil
        }
    }

    // MARK: Pasting

    /// One address's answer to a paste.
    private enum PasteAttempt: Sendable {
        /// The Mac answered: nothing more to try.
        case settled(YapMacPasteOutcome)
        /// No connection, or no answer. Another address may still get through.
        case noAnswer
    }

    private func attemptPaste(
        _ endpoint: YapSyncEndpoint,
        token: String,
        request: YapMacPasteRequest,
        timeout: TimeInterval
    ) async -> PasteAttempt {
        guard timeout > 0.05 else { return .noAnswer }
        do {
            let response = try await paste(endpoint, token: token, request: request, timeout: timeout)
            return .settled(
                response.pasted
                    ? .pasted(appName: response.appName, macName: response.macName)
                    : .notPasted(reason: response.reason)
            )
        } catch let error as YapPeerSyncError {
            switch error {
            case .unreachable, .invalidEndpoint, .timedOut:
                return .noAnswer
            case .unauthorized:
                return .settled(.notPasted(reason: "unauthorized"))
            case .server(let status, let message):
                return .settled(.notPasted(reason: message ?? (status == 404 ? "unsupported" : "server")))
            default:
                return .settled(.notPasted(reason: nil))
            }
        } catch {
            return .noAnswer
        }
    }

    /// Pastes into the Mac within `budget` seconds in total.
    ///
    /// With a `preferred` address (the one that answered the warm-up probe) the paste goes
    /// straight there. If it has not answered after `warmHeadStart`, or fails, every other
    /// address is tried at the same time and the first answer wins. Without one, all of
    /// them are tried at once from the start.
    ///
    /// The same paste can therefore reach the Mac over two addresses. That is safe: the
    /// Mac remembers the `request.id` of what it pasted and answers a repeat with "pasted"
    /// without typing it again.
    public func pasteToMac(
        candidates: [YapSyncEndpoint],
        preferred: YapSyncEndpoint? = nil,
        token: String,
        request: YapMacPasteRequest,
        budget: TimeInterval = YapPeerSyncClient.pasteBudget,
        headStart: TimeInterval = YapPeerSyncClient.warmHeadStart
    ) async -> YapMacPasteOutcome {
        var seen = Set<YapSyncEndpoint>()
        let ordered = ([preferred].compactMap { $0 } + candidates).filter { seen.insert($0).inserted }
        guard !ordered.isEmpty else { return .unreachable }
        let leadsWithPreferred = preferred != nil && ordered.count > 1

        // Opened when the other addresses may start: at once without a preferred one,
        // otherwise when it has failed or used up its head start.
        let others = YapOneAnswer<Bool>()
        if !leadsWithPreferred {
            others.give(true)
        }
        let startedAt = Date()

        return await withTaskGroup(of: PasteAttempt.self) { group -> YapMacPasteOutcome in
            for (index, candidate) in ordered.enumerated() {
                let isLead = index == 0
                group.addTask {
                    if !isLead {
                        while !others.isAnswered, !Task.isCancelled,
                              Date().timeIntervalSince(startedAt) < min(headStart, budget) {
                            try? await Task.sleep(nanoseconds: 20_000_000)
                        }
                        guard !Task.isCancelled else { return .noAnswer }
                    }
                    let remaining = budget - Date().timeIntervalSince(startedAt)
                    let attempt = await self.attemptPaste(candidate, token: token, request: request, timeout: remaining)
                    if isLead, case .noAnswer = attempt {
                        // It did not get through: no reason to keep the others waiting.
                        others.give(true)
                    }
                    return attempt
                }
            }
            for await attempt in group {
                if case .settled(let outcome) = attempt {
                    group.cancelAll()
                    return outcome
                }
            }
            return .unreachable
        }
    }

    /// Throws what a paired Mac's refusal means: `401`/`403` is a token it no longer takes,
    /// anything else outside `2xx` is its status and the message in its body. A client
    /// in another module (`YapTelemetry`) reads a Mac's answer the same way.
    public static func check(_ response: YapHTTPResponse) throws {
        guard !(200..<300).contains(response.status) else { return }
        let message = errorMessage(in: response.body)
        switch response.status {
        case 401, 403:
            throw YapPeerSyncError.unauthorized
        case 409, 423:
            throw YapPeerSyncError.pairingNotActive
        case 426:
            // Others have this status too, about how a request was sent.
            if let refusal = YapSyncUpdateRequired(body: response.body) {
                throw YapPeerSyncError.updateRequired(refusal.peer)
            }
            throw YapPeerSyncError.server(status: 426, message: message)
        default:
            throw YapPeerSyncError.server(status: response.status, message: message)
        }
    }

    private static func errorMessage(in body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return (object["error"] as? String) ?? (object["message"] as? String)
    }
}

#if canImport(Network)
/// HTTP/1.1 over `NWConnection`. Used instead of `URLSession` so a Bonjour service can be
/// reached directly and plain-HTTP Tailscale hosts are not blocked by App Transport Security.
public final class YapNetworkTransport: YapSyncTransport {
    public init() {}

    public static func nwEndpoint(for endpoint: YapSyncEndpoint) -> NWEndpoint? {
        switch endpoint.kind {
        case .host:
            guard !endpoint.name.isEmpty,
                  (1...65535).contains(endpoint.port),
                  let port = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else { return nil }
            return .hostPort(host: NWEndpoint.Host(endpoint.name), port: port)
        case .bonjour:
            guard !endpoint.name.isEmpty else { return nil }
            return .service(
                name: endpoint.name,
                type: YapPeerSyncConstants.bonjourServiceType,
                domain: endpoint.domain ?? "local.",
                interface: nil
            )
        }
    }

    /// Plain TCP. A Bonjour name may also be reached over Apple's peer-to-peer Wi-Fi, which is
    /// up only while a connection that asked for it is. A fixed address, Tailscale's included,
    /// is dialed exactly as it always was.
    public static func parameters(for endpoint: YapSyncEndpoint) -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = endpoint.kind == .bonjour
        return parameters
    }

    public func send(
        _ request: YapHTTPRequest,
        to endpoint: YapSyncEndpoint,
        timeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        try await send(request, to: endpoint, timeout: timeout, connectTimeout: timeout)
    }

    public func send(
        _ request: YapHTTPRequest,
        to endpoint: YapSyncEndpoint,
        timeout: TimeInterval,
        connectTimeout: TimeInterval
    ) async throws -> YapHTTPResponse {
        guard let target = Self.nwEndpoint(for: endpoint) else {
            throw YapPeerSyncError.invalidEndpoint
        }
        let payload = request.serialized(hostHeader: endpoint.hostHeader)
        let exchange = Exchange(
            target: target,
            parameters: Self.parameters(for: endpoint),
            payload: payload,
            timeout: timeout,
            connectTimeout: connectTimeout,
            timer: YapExchangeTimer.current
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                exchange.start(continuation)
            }
        } onCancel: {
            exchange.finish(.failure(CancellationError()))
        }
    }

    /// One request/response over one connection. Everything runs on `queue`.
    private final class Exchange: @unchecked Sendable {
        private let connection: NWConnection
        private let payload: Data
        private let timeout: TimeInterval
        private let connectTimeout: TimeInterval
        private let queue = DispatchQueue(label: "com.yap-dictate.sync.exchange")
        private var reader = YapHTTPResponseReader()
        private var continuation: CheckedContinuation<YapHTTPResponse, Error>?
        private var finished = false
        private var lastWaitingReason: String?
        /// The connection came up and the request was handed to it.
        private var didSend = false
        /// Told how long each step took, when somebody wants to know.
        private let timer: YapExchangeTimer?
        private var stepStartedAt = DispatchTime.now()

        init(
            target: NWEndpoint, parameters: NWParameters, payload: Data,
            timeout: TimeInterval, connectTimeout: TimeInterval, timer: YapExchangeTimer?
        ) {
            self.timer = timer
            self.connection = NWConnection(to: target, using: parameters)
            self.payload = payload
            self.timeout = timeout
            self.connectTimeout = connectTimeout
        }

        func start(_ continuation: CheckedContinuation<YapHTTPResponse, Error>) {
            queue.async { self.begin(continuation) }
        }

        private func begin(_ continuation: CheckedContinuation<YapHTTPResponse, Error>) {
            if finished {
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            connection.stateUpdateHandler = { [weak self] state in
                self?.handle(state)
            }
            stepStartedAt = .now()
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.timeOut()
            }
            if connectTimeout < timeout {
                queue.asyncAfter(deadline: .now() + connectTimeout) { [weak self] in
                    self?.connectTimedOut()
                }
            }
        }

        private func timeOut() {
            if let reason = lastWaitingReason, !didSend {
                complete(.failure(YapPeerSyncError.unreachable(reason)))
            } else {
                complete(.failure(YapPeerSyncError.timedOut))
            }
        }

        /// Still not connected: nothing was sent, so the caller may safely try another address.
        private func connectTimedOut() {
            guard !didSend else { return }
            complete(.failure(YapPeerSyncError.unreachable(lastWaitingReason ?? "No connection in time.")))
        }

        func finish(_ result: Result<YapHTTPResponse, Error>) {
            queue.async { self.complete(result) }
        }

        /// Milliseconds since the last step.
        private func step() -> Int {
            let now = DispatchTime.now()
            defer { stepStartedAt = now }
            return Int((now.uptimeNanoseconds - stepStartedAt.uptimeNanoseconds) / 1_000_000)
        }

        private func handle(_ state: NWConnection.State) {
            switch state {
            case .ready:
                didSend = true
                timer?.noteConnected(ms: step())
                connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if let error {
                        self.complete(.failure(YapPeerSyncError.unreachable(error.localizedDescription)))
                    } else {
                        self.timer?.noteUploaded(ms: self.step())
                        self.receive()
                    }
                })
            case .waiting(let error):
                // Usually "no route" or a pending Local Network prompt; keep waiting until the timeout.
                lastWaitingReason = error.localizedDescription
            case .failed(let error):
                complete(.failure(YapPeerSyncError.unreachable(error.localizedDescription)))
            default:
                break
            }
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                let ended = isComplete || error != nil
                let response: YapHTTPResponse?
                do {
                    response = try self.reader.append(data ?? Data()) ?? (ended ? self.reader.finish() : nil)
                } catch {
                    // Too large, or not HTTP. Hung up on without reading the rest.
                    self.complete(.failure(YapPeerSyncError.badResponse))
                    return
                }
                if let response {
                    self.complete(.success(response))
                } else if ended {
                    if let error, self.reader.isEmpty {
                        self.complete(.failure(YapPeerSyncError.unreachable(error.localizedDescription)))
                    } else {
                        self.complete(.failure(YapPeerSyncError.badResponse))
                    }
                } else {
                    self.receive()
                }
            }
        }

        private func complete(_ result: Result<YapHTTPResponse, Error>) {
            guard !finished else { return }
            finished = true
            connection.stateUpdateHandler = nil
            connection.cancel()
            let pending = continuation
            continuation = nil
            pending?.resume(with: result)
        }
    }
}
#endif

// MARK: - Token Storage

public protocol YapSyncTokenStoring: Sendable {
    /// The one token of a build that paired with a single Mac. Kept so that pairing carries
    /// over; every Mac paired since has its own, below.
    func loadToken() -> String?
    @discardableResult func saveToken(_ token: String) -> Bool
    func deleteToken()

    /// The bearer token of one paired Mac.
    func loadToken(for macID: UUID) -> String?
    @discardableResult func saveToken(_ token: String, for macID: UUID) -> Bool
    func deleteToken(for macID: UUID)
}

public final class YapInMemoryTokenStore: YapSyncTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    private var macTokens: [UUID: String] = [:]

    public init(token: String? = nil) {
        self.token = token
    }

    public func loadToken(for macID: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return macTokens[macID]
    }

    @discardableResult
    public func saveToken(_ token: String, for macID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        macTokens[macID] = token
        return true
    }

    public func deleteToken(for macID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        macTokens[macID] = nil
    }

    public func loadToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    @discardableResult
    public func saveToken(_ token: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.token = token
        return true
    }

    public func deleteToken() {
        lock.lock()
        defer { lock.unlock() }
        token = nil
    }
}

#if canImport(Security)
/// Keeps the Mac pairing token in the Keychain. It is readable after first unlock so a
/// dictation finished from the keyboard can sync while the phone is locked again.
public final class YapKeychainTokenStore: YapSyncTokenStoring {
    private let service: String
    private let account: String

    public init(service: String = "com.yap-dictate.ios.mac-sync", account: String = "pairing-token") {
        self.service = service
        self.account = account
    }

    public func loadToken() -> String? {
        load(account: account)
    }

    @discardableResult
    public func saveToken(_ token: String) -> Bool {
        save(token, account: account)
    }

    public func deleteToken() {
        delete(account: account)
    }

    public func loadToken(for macID: UUID) -> String? {
        load(account: Self.account(account, for: macID))
    }

    @discardableResult
    public func saveToken(_ token: String, for macID: UUID) -> Bool {
        save(token, account: Self.account(account, for: macID))
    }

    public func deleteToken(for macID: UUID) {
        delete(account: Self.account(account, for: macID))
    }

    /// Each Mac's token is its own Keychain item: "pairing-token.<mac id>".
    static func account(_ base: String, for macID: UUID) -> String {
        "\(base).\(macID.uuidString)"
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private func load(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let token = String(data: data, encoding: .utf8) {
            return token
        }
        return simulatorFallbackToken(account: account)
    }

    private func save(_ token: String, account: String) -> Bool {
        let data = Data(token.utf8)
        let query = baseQuery(account: account)
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess {
            return true
        }
        return saveSimulatorFallback(token, account: account)
    }

    private func delete(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
        #if os(iOS) && targetEnvironment(simulator)
        UserDefaults.standard.removeObject(forKey: simulatorKey(account: account))
        #endif
    }

    // Unsigned Simulator builds have no keychain access group, so `SecItemAdd` fails there.
    // Only in that case the token falls back to the app's own defaults.
    private func simulatorKey(account: String) -> String {
        account == self.account
            ? "yap.sync.simulatorToken.\(service)"
            : "yap.sync.simulatorToken.\(service).\(account)"
    }

    private func simulatorFallbackToken(account: String) -> String? {
        #if os(iOS) && targetEnvironment(simulator)
        return UserDefaults.standard.string(forKey: simulatorKey(account: account))
        #else
        return nil
        #endif
    }

    private func saveSimulatorFallback(_ token: String, account: String) -> Bool {
        #if os(iOS) && targetEnvironment(simulator)
        UserDefaults.standard.set(token, forKey: simulatorKey(account: account))
        return true
        #else
        return false
        #endif
    }
}

/// Pins in the Keychain, beside the pairing tokens and readable whenever those are.
public struct YapKeychainPinStore: YapE2EEPinStoring {
    public struct Failure: Error, Equatable {
        public let status: OSStatus
    }

    private let service: String
    private let account: String

    public init(service: String = "com.yap-dictate.ios.mac-sync", account: String = "e2ee-pin") {
        self.service = service
        self.account = account
    }

    private func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(account).\(id.uuidString)"
        ]
    }

    public func hasPin(_ id: UUID) throws -> Bool {
        if hasSimulatorPin(id) { return true }
        return try Self.isFound(SecItemCopyMatching(query(id) as CFDictionary, nil))
    }

    public func savePin(_ id: UUID) throws {
        var attributes = query(id)
        attributes[kSecValueData as String] = Data(String(YapPhoneSyncE2EE.version).utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status != errSecSuccess, status != errSecDuplicateItem else { return }
        guard saveSimulatorPin(id) else { throw Failure(status: status) }
    }

    /// Only a Keychain that says there is no such item is believed. A locked one, or one that
    /// fails, has said nothing.
    static func isFound(_ status: OSStatus) throws -> Bool {
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        #if os(iOS) && targetEnvironment(simulator)
        case errSecMissingEntitlement: return false
        #endif
        default: throw Failure(status: status)
        }
    }

    // Unsigned Simulator builds have no keychain access group. Only there, as with the tokens,
    // the app's own defaults stand in.
    private func hasSimulatorPin(_ id: UUID) -> Bool {
        #if os(iOS) && targetEnvironment(simulator)
        return UserDefaults.standard.bool(forKey: "yap.sync.simulatorPin.\(service).\(account).\(id.uuidString)")
        #else
        return false
        #endif
    }

    private func saveSimulatorPin(_ id: UUID) -> Bool {
        #if os(iOS) && targetEnvironment(simulator)
        UserDefaults.standard.set(true, forKey: "yap.sync.simulatorPin.\(service).\(account).\(id.uuidString)")
        return true
        #else
        return false
        #endif
    }
}
#endif
