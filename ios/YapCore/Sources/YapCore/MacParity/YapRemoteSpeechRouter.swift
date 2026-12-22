import Foundation

// Reading aloud with a paired Mac's voices, and with this iPhone's own when there is no Mac.
//
//   POST /v1/compute/speak    YapSpeakRequest → YapSpeakResponse
//
// The router never fails: whatever goes wrong on the way to a Mac, the answer is to use the
// voice on this iPhone, and the reason is there for the log.

/// What is being read aloud. It decides which voice is worth waiting for, and how long.
public enum YapSpeechPurpose: String, Codable, CaseIterable, Sendable {
    /// Catch-Up in the AirPods.
    case whisper
    /// Hear It, on the keyboard.
    case hearIt
    /// An article or a PDF.
    case readAloud

    /// The Mac's engines, best first. Phonon has its first audio in about 10 ms; Caramel
    /// speaks at 48 kHz and is worth a moment for something that takes minutes to hear.
    var engines: [String] {
        switch self {
        case .whisper, .hearIt: return ["phonon", "kokoro", "supertonic3"]
        case .readAloud: return ["caramel", "kokoro", "supertonic3", "phonon"]
        }
    }

    /// All the Macs together. Short where someone is waiting to hear something now.
    public var timeout: TimeInterval {
        switch self {
        case .whisper: return 3
        case .hearIt: return 5
        case .readAloud: return 60
        }
    }

    /// Only what takes long to make and is heard more than once is kept.
    var isCached: Bool { self == .readAloud }
}

public enum YapSpeechFormat: String, Codable, Sendable {
    case aac
    case wav

    /// Which one `audio` is, from its first bytes. `nil` when it is neither.
    static func sniff(_ audio: Data) -> YapSpeechFormat? {
        let head = [UInt8](audio.prefix(12))
        guard head.count == 12 else { return nil }
        if head[0..<4].elementsEqual(Array("RIFF".utf8)), head[8..<12].elementsEqual(Array("WAVE".utf8)) { return .wav }
        if head[4..<8].elementsEqual(Array("ftyp".utf8)) { return .aac }
        // ADTS: twelve bits set, then a layer of zero.
        if head[0] == 0xFF, head[1] & 0xF6 == 0xF0 { return .aac }
        return nil
    }
}

public struct YapSpeechRequest: Equatable, Sendable {
    /// At most `YapRemoteSpeechRouter.maxCharacters`: see `pieces(of:)`.
    public var text: String
    public var purpose: YapSpeechPurpose
    /// `nil` for the Mac's own choice.
    public var voice: String?
    public var speed: Double
    /// `en-GB`, `de`. `nil` is taken to be English, which is all Phonon and Caramel speak.
    public var language: String?
    /// What is being read, for the list of what is kept.
    public var title: String

    public init(
        text: String,
        purpose: YapSpeechPurpose,
        voice: String? = nil,
        speed: Double = 1,
        language: String? = nil,
        title: String = ""
    ) {
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.purpose = purpose
        self.voice = voice
        self.speed = speed.isFinite ? min(2, max(0.5, speed)) : 1
        self.language = language
        self.title = title
    }

    /// `en` of `en-GB`: how the Mac knows its voices.
    var baseLanguage: String {
        language?.lowercased().split { $0 == "-" || $0 == "_" }.first.map(String.init) ?? "en"
    }
}

struct YapSpeakRequest: Codable, Equatable, Sendable {
    var requestId: UUID
    var text: String
    var engine: String
    var voice: String?
    var language: String
    var speed: Double
    var purpose: YapSpeechPurpose
    var format: YapSpeechFormat
}

struct YapSpeakResponse: Decodable, Sendable {
    var audioBase64: Data
    var sampleRate: Double?
    var durationSeconds: Double?
    var engine: String?
    var playbackRate: Double?
}

/// Where something will be spoken.
public enum YapSpeechRoute: Equatable, Sendable {
    case mac(macID: UUID, engine: String)
    case onDeviceVoice(YapMacParityFailure)
}

public struct YapMacSpeech: Equatable, Sendable {
    public var audio: Data
    public var format: YapSpeechFormat
    public var engine: String
    public var macName: String
    public var sampleRate: Double?
    /// Of the audio as it is, before `playbackRate`.
    public var durationSeconds: Double?
    /// How fast to play it to hear the speed that was asked for: not every engine can speak
    /// faster by itself.
    public var playbackRate: Double = 1
}

public enum YapSpeechOutcome: Equatable, Sendable {
    case mac(YapMacSpeech)
    /// Read aloud before, and still here: no Mac was asked.
    case cached(YapAudioBriefing, URL)
    /// Speak `text` with this iPhone's own voice. The reason is for the log, not the screen.
    case onDeviceVoice(text: String, reason: YapMacParityFailure)
    /// There is nothing to say, or it was called off: no voice should start.
    case silent
}

public struct YapRemoteSpeechRouter: Sendable {
    public static let path = "/v1/compute/speak"
    public static let maxCharacters = 4_000
    static let maxResponseBytes = 24 * 1024 * 1024
    /// Up to here uncompressed audio is small, and saves the Mac the encoding.
    static let shortTextCharacters = 600

    private let api: YapMacParityAPI
    private let cache: YapAudioBriefingCache?
    private let privacy: YapMacParityPrivacyCheck

    public init(api: YapMacParityAPI, cache: YapAudioBriefingCache? = nil, privacy: @escaping YapMacParityPrivacyCheck) {
        self.api = api
        self.cache = cache
        self.privacy = privacy
    }

    /// The engine to ask a Mac for. `nil` when it has none that will do: a slow voice for a
    /// whisper, or an English one for German, is worse than the voice on this iPhone.
    static func engine(for request: YapSpeechRequest, offered: [String]) -> String? {
        let language = request.baseLanguage
        let wanted = language == "en" ? request.purpose.engines : ["supertonic3"]
        // A Mac that does not list its engines is taken to have the first choice.
        if offered.isEmpty { return language == "en" ? wanted.first : nil }
        return wanted.first(where: offered.contains)
    }

    private static func fleet(
        _ fleet: YapMacParityFleet, speaking request: YapSpeechRequest
    ) -> YapMacParityFleet {
        var able = fleet
        for (id, status) in fleet.statuses {
            if let capabilities = status.capabilities, engine(for: request, offered: capabilities.ttsEngines) == nil {
                able.statuses[id]?.capabilities?.neuralTTS = false
            }
        }
        return able
    }

    /// Where `request` would be spoken now. Nothing is sent.
    public func route(_ request: YapSpeechRequest, fleet: YapMacParityFleet, now: Date = Date()) -> YapSpeechRoute {
        if privacy().blocksOffload { return .onDeviceVoice(.privacyLocked) }
        guard request.text.utf16.count <= Self.maxCharacters else { return .onDeviceVoice(.invalidRequest) }
        let fleet = Self.fleet(fleet, speaking: request)
        if let reason = fleet.unavailability(for: .neuralTTS, now: now) { return .onDeviceVoice(reason) }
        guard let mac = fleet.readyMacs(for: .neuralTTS, now: now).first,
              let engine = Self.engine(for: request, offered: fleet.statuses[mac.id]?.capabilities?.ttsEngines ?? [])
        else { return .onDeviceVoice(.featureMissing) }
        return .mac(macID: mac.id, engine: engine)
    }

    /// Audio from what is kept, else from a Mac, else the word to use this iPhone's voice.
    ///
    /// Whether anything may be read aloud at all under Privacy Lock is
    /// `YapPrivacyLockEffects.stopsReadAloud`, and is the caller's to ask first.
    public func speak(_ request: YapSpeechRequest, fleet: YapMacParityFleet, now: Date = Date()) async -> YapSpeechOutcome {
        guard !request.text.isEmpty, !Task.isCancelled else { return .silent }
        if request.purpose.isCached, let cache, let (briefing, url) = cache.find(request, privacy: privacy(), now: now) {
            return .cached(briefing, url)
        }
        if case .onDeviceVoice(let reason) = route(request, fleet: fleet, now: now) {
            return .onDeviceVoice(text: request.text, reason: reason)
        }
        let format: YapSpeechFormat = request.text.count <= Self.shortTextCharacters && !request.purpose.isCached ? .wav : .aac
        let requestId = UUID()
        let answer = await api.firstAnswer(
            Self.path,
            feature: .neuralTTS,
            fleet: Self.fleet(fleet, speaking: request),
            privacy: privacy,
            timeout: request.purpose.timeout,
            maxResponseBytes: Self.maxResponseBytes,
            now: now,
            as: YapSpeakResponse.self,
            body: { status in
                YapSpeakRequest(
                    requestId: requestId,
                    text: request.text,
                    engine: Self.engine(for: request, offered: status?.capabilities?.ttsEngines ?? [])
                        ?? request.purpose.engines[0],
                    voice: request.voice,
                    language: request.baseLanguage,
                    speed: request.speed,
                    purpose: request.purpose,
                    format: format
                )
            },
            accept: { answer, mac -> YapMacSpeech? in
                guard let format = YapSpeechFormat.sniff(answer.audioBase64) else { return nil }
                return YapMacSpeech(
                    audio: answer.audioBase64,
                    format: format,
                    engine: answer.engine ?? "",
                    macName: mac.macName,
                    sampleRate: answer.sampleRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                    durationSeconds: answer.durationSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                    playbackRate: answer.playbackRate.flatMap { (0.5...2).contains($0) ? $0 : nil } ?? 1
                )
            }
        )
        switch answer {
        case .success(let speech):
            // A full disk costs the copy, not the reading.
            if request.purpose.isCached, let cache { _ = try? cache.save(speech, for: request, now: now) }
            return .mac(speech)
        case .failure(.cancelled):
            return .silent
        case .failure(let reason):
            return .onDeviceVoice(text: request.text, reason: reason)
        }
    }

    // MARK: Long Texts

    /// `text` in pieces a Mac takes, cut at the end of a sentence where there is one. Each is
    /// spoken, kept and falls back on its own, so a Mac that goes away half way through an
    /// article costs its voice and not the rest of the article.
    public static func pieces(of text: String, limit: Int = maxCharacters) -> [String] {
        let limit = max(1, limit)
        var pieces: [String] = []
        var rest = text[...]
        while rest.utf16.count > limit {
            let edge = rest.utf16.index(rest.startIndex, offsetBy: limit)
            let straddling = rest.rangeOfComposedCharacterSequence(at: edge)
            let end = straddling.lowerBound > rest.startIndex ? straddling.lowerBound : straddling.upperBound
            let window = rest[..<end]
            let cut = lastSentenceEnd(in: window)
                ?? window.lastIndex(where: \.isWhitespace).flatMap { $0 > window.startIndex ? $0 : nil }
                ?? end
            pieces.append(String(rest[..<cut]))
            rest = rest[cut...]
        }
        pieces.append(String(rest))
        return pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Just past the last sentence of `window`, unless that would leave most of it behind.
    private static func lastSentenceEnd(in window: Substring) -> Substring.Index? {
        let half = window.index(window.startIndex, offsetBy: window.count / 2)
        var index = window.endIndex
        while index > half {
            let next = index
            index = window.index(before: index)
            if window[index].isNewline || "。！？".contains(window[index]) { return next }
            if ".!?…".contains(window[index]), next < window.endIndex, window[next].isWhitespace { return next }
        }
        return nil
    }
}

// MARK: - What Is Kept

/// One piece of an article or a PDF, read aloud by a Mac and kept to hear again.
public struct YapAudioBriefing: YapPrivateMediaEntry {
    /// Follows from the text, voice and speed, so the same piece is found again.
    public var id: UUID
    public var title: String
    public var relativePath: String
    public var byteCount: Int
    public var format: YapSpeechFormat
    public var engine: String
    public var durationSeconds: Double?
    /// See `YapMacSpeech.playbackRate`.
    public var playbackRate: Double
    public var createdAt: Date
    public var lastUsedAt: Date

    public func shownTitle(_ privacy: YapMacParityPrivacy) -> String {
        privacy.shown(title)
    }
}

public typealias YapAudioBriefingCacheIndex = YapPrivateMediaIndex<YapAudioBriefing>

public struct YapAudioBriefingCache: Sendable {
    public static let directoryName = "audio-briefings"
    public static let maxEntries = 200
    public static let maxBytes = 150 * 1024 * 1024

    public let store: YapPrivateMediaStore<YapAudioBriefing>

    /// - Parameter containerURL: `YapSharedStore.containerURL`.
    public init(containerURL: URL, maxEntries: Int = maxEntries, maxBytes: Int = maxBytes) {
        store = YapPrivateMediaStore(
            containerURL: containerURL, directoryName: Self.directoryName, maxEntries: maxEntries, maxBytes: maxBytes
        )
    }

    static func id(for request: YapSpeechRequest) -> UUID {
        YapSyncID.uuid(from: "briefing|\(request.voice ?? "")|\(request.language ?? "")|\(request.speed)|\(request.text)")
    }

    func find(_ request: YapSpeechRequest, privacy: YapMacParityPrivacy, now: Date) -> (YapAudioBriefing, URL)? {
        let id = Self.id(for: request)
        guard let briefing = store.index().entries.first(where: { $0.id == id }),
              let url = store.url(for: briefing, privacy: privacy) else { return nil }
        store.touch(id, at: now)
        return (briefing, url)
    }

    func save(_ speech: YapMacSpeech, for request: YapSpeechRequest, now: Date) throws -> YapAudioBriefing {
        let id = Self.id(for: request)
        let briefing = YapAudioBriefing(
            id: id,
            title: YapMacParityText.line(request.title, limit: 200),
            relativePath: "\(Self.directoryName)/\(id.uuidString).\(speech.format == .wav ? "wav" : "m4a")",
            byteCount: speech.audio.count,
            format: speech.format,
            engine: speech.engine,
            durationSeconds: speech.durationSeconds,
            playbackRate: speech.playbackRate,
            createdAt: now,
            lastUsedAt: now
        )
        try store.add(briefing, data: speech.audio)
        return briefing
    }
}
