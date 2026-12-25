import Foundation

// What a paired Mac's own models can do for this iPhone, beyond transcribing a dictation.
//
// The Mac says so in `GET /v1/compute/capabilities`, next to what `YapMacComputeCapabilities`
// reads: either under `parity` or beside the other fields. A feature is an object
// (`{"available": false, "reason": "not_installed"}`), or just `true`.

/// Something a Mac can do for this iPhone.
public enum YapMacParityFeature: String, CaseIterable, Codable, Sendable {
    case neuralTTS
    case fluxImageGen
    case mlxEnrich
    case memoryAsk
    case __KEEP_MAKIMA_REMOTE__
    case openLoopClosure
    case voiceIsolation
    case emotionMoodRibbon
    case voiceprintSync
    case hooksTrigger
}

public struct YapMacParityCapabilities: Codable, Equatable, Sendable {
    public var neuralTTS: Bool
    /// The Mac's names for its voices' engines: `phonon`, `caramel`, `kokoro`…
    public var ttsEngines: [String]
    public var fluxImageGen: Bool
    public var mlxEnrich: Bool
    public var memoryAsk: Bool
    public var __KEEP_MAKIMA_REMOTE__: Bool
    public var openLoopClosure: Bool
    public var voiceIsolation: Bool
    public var emotionMoodRibbon: Bool
    public var voiceprintSync: Bool
    public var hooksTrigger: Bool
    /// Why the Mac says it cannot do something now, by feature: `not_installed`, `vault_locked`…
    public var reasons: [String: String]

    public init(
        neuralTTS: Bool = false,
        ttsEngines: [String] = [],
        fluxImageGen: Bool = false,
        mlxEnrich: Bool = false,
        memoryAsk: Bool = false,
        __KEEP_MAKIMA_REMOTE__: Bool = false,
        openLoopClosure: Bool = false,
        voiceIsolation: Bool = false,
        emotionMoodRibbon: Bool = false,
        voiceprintSync: Bool = false,
        hooksTrigger: Bool = false,
        reasons: [String: String] = [:]
    ) {
        self.neuralTTS = neuralTTS
        self.ttsEngines = ttsEngines
        self.fluxImageGen = fluxImageGen
        self.mlxEnrich = mlxEnrich
        self.memoryAsk = memoryAsk
        self.__KEEP_MAKIMA_REMOTE__ = __KEEP_MAKIMA_REMOTE__
        self.openLoopClosure = openLoopClosure
        self.voiceIsolation = voiceIsolation
        self.emotionMoodRibbon = emotionMoodRibbon
        self.voiceprintSync = voiceprintSync
        self.hooksTrigger = hooksTrigger
        self.reasons = reasons
    }

    /// A feature the Mac does not name, or names in a way that cannot be read, is one it
    /// does not have.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var reasons = (try? c.decodeIfPresent([String: String].self, forKey: .reasons)) ?? [:]
        func has(_ key: CodingKeys) -> Bool {
            guard let flag = try? c.decodeIfPresent(Flag.self, forKey: key) else { return false }
            if !flag.isOn, let reason = flag.reason { reasons[key.stringValue] = reason }
            return flag.isOn
        }
        neuralTTS = has(.neuralTTS)
        let listed = (try? c.decodeIfPresent([Engine].self, forKey: .ttsEngines)) ?? []
        var seen = Set<String>()
        ttsEngines = listed.compactMap(\.id).filter { !$0.isEmpty && seen.insert($0).inserted }
        fluxImageGen = has(.fluxImageGen)
        mlxEnrich = has(.mlxEnrich)
        memoryAsk = has(.memoryAsk)
        __KEEP_MAKIMA_REMOTE__ = has(.__KEEP_MAKIMA_REMOTE__)
        openLoopClosure = has(.openLoopClosure)
        voiceIsolation = has(.voiceIsolation)
        emotionMoodRibbon = has(.emotionMoodRibbon)
        voiceprintSync = has(.voiceprintSync)
        hooksTrigger = has(.hooksTrigger)
        self.reasons = reasons
    }

    /// From the body of `GET /v1/compute/capabilities`. `nil` when the Mac says nothing about
    /// any of this: it is a Yap from before it, not one with everything switched off.
    public static func read(from body: Data) -> YapMacParityCapabilities? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let nested = object["parity"] as? [String: Any]
        let source = nested ?? object
        guard nested != nil || YapMacParityFeature.allCases.contains(where: { source[$0.rawValue] != nil }),
              let data = try? JSONSerialization.data(withJSONObject: source) else { return nil }
        return try? JSONDecoder().decode(YapMacParityCapabilities.self, from: data)
    }

    public func supports(_ feature: YapMacParityFeature) -> Bool {
        switch feature {
        case .neuralTTS: return neuralTTS
        case .fluxImageGen: return fluxImageGen
        case .mlxEnrich: return mlxEnrich
        case .memoryAsk: return memoryAsk
        case .__KEEP_MAKIMA_REMOTE__: return __KEEP_MAKIMA_REMOTE__
        case .openLoopClosure: return openLoopClosure
        case .voiceIsolation: return voiceIsolation
        case .emotionMoodRibbon: return emotionMoodRibbon
        case .voiceprintSync: return voiceprintSync
        case .hooksTrigger: return hooksTrigger
        }
    }

    /// `true`, or `{"available": false, "reason": "off"}`.
    private struct Flag: Decodable {
        var isOn: Bool
        var reason: String?

        private enum CodingKeys: String, CodingKey {
            case available, reason
        }

        init(from decoder: Decoder) throws {
            if let value = try? decoder.singleValueContainer().decode(Bool.self) {
                isOn = value
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            isOn = (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? false
            reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        }
    }

    /// `"phonon"`, or `{"id": "phonon", "available": true}`.
    private struct Engine: Decodable {
        var id: String?

        private enum CodingKeys: String, CodingKey {
            case id, available
        }

        init(from decoder: Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                id = name.lowercased()
                return
            }
            guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            if (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? true {
                id = (try? c.decodeIfPresent(String.self, forKey: .id))?.lowercased()
            }
        }
    }
}

/// What a check of one Mac found, and how long it can be relied on.
public struct YapMacParityStatus: Equatable, Sendable {
    /// As long as Paired Mac Compute trusts a check.
    public static let freshness = YapComputeTiming.knownRouteLifetime
    /// How far ahead a check may seem to be, when the clock was set in between.
    static let clockSlack: TimeInterval = 5

    public var macID: UUID
    public var macName: String
    /// `nil` for a Mac that does not say.
    public var capabilities: YapMacParityCapabilities?
    public var isReachable: Bool
    /// The address that answered, tried first by what follows.
    public var endpoint: YapSyncEndpoint?
    public var checkedAt: Date
    /// The Mac answered, and said no.
    public var refusal: YapMacParityFailure?

    public init(
        macID: UUID,
        macName: String,
        capabilities: YapMacParityCapabilities? = nil,
        isReachable: Bool = true,
        endpoint: YapSyncEndpoint? = nil,
        checkedAt: Date = Date(),
        refusal: YapMacParityFailure? = nil
    ) {
        self.macID = macID
        self.macName = macName
        self.capabilities = capabilities
        self.isReachable = isReachable
        self.endpoint = endpoint
        self.checkedAt = checkedAt
        self.refusal = refusal
    }

    public func isStale(now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(checkedAt)
        return age < -Self.clockSlack || age > Self.freshness
    }

    /// Whether `feature` can be asked of this Mac now: it was checked a moment ago, answered,
    /// takes requests from this iPhone, and has what the feature needs.
    public func isMacReady(for feature: YapMacParityFeature, now: Date = Date()) -> Bool {
        unavailability(for: feature, now: now) == nil
    }

    /// Why not. `nil` when it can.
    public func unavailability(for feature: YapMacParityFeature, now: Date = Date()) -> YapMacParityFailure? {
        if isStale(now: now) { return .notChecked }
        guard isReachable else { return .offline }
        // Makima has a switch of its own on the Mac, and does not need its compute.
        if let refusal, !(refusal == .disabled && feature == .__KEEP_MAKIMA_REMOTE__) { return refusal }
        guard let capabilities else { return .updateMac }
        if capabilities.supports(feature) { return nil }
        return capabilities.reasons[feature.rawValue].flatMap(YapMacParityFailure.named) ?? .featureMissing
    }
}
