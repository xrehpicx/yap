import AVFoundation
import FluidAudio
import Foundation

// Local text-to-speech engines beyond the default Phonon 31M fast path: NeuTTS-2E (emotional
// English), Supertonic-3 (31 languages, 44.1 kHz) and Chatterbox Multilingual (18 languages).
// Phonon stays the default everywhere; `Speaker` only routes here when another engine is chosen.

/// Which local TTS model reads text aloud.
enum TTSEngineID: String, CaseIterable, Codable, Sendable {
    /// Gradium Phonon 31M through PocketTTS. ~10 ms to first audio. The default.
    case phonon
    case caramel
    /// Kokoro-82M on Apple Neural Engine with native speaking-speed control (1×–2×).
    case kokoro
    /// NeuTTS-2E: English with seven emotions and four speakers. macOS 15+.
    case neutts
    /// Supertonic-3: 31 languages, ten voices, 44.1 kHz, native speaking-speed control.
    case supertonic3
    /// Chatterbox Nano (ResembleAI 110M): expressive English with inline tags (`[laugh]`, `[chuckle]`, `[sigh]`). macOS 15+.
    case chatterboxNano = "chatterbox-nano"
    /// Chatterbox Multilingual (ResembleAI): 18 languages, one built-in voice. macOS 15+.
    case chatterbox

    static let `default`: TTSEngineID = .phonon

    var displayName: String {
        switch self {
        case .caramel: return "Caramel-2 (Beta)"
        case .phonon: return "Phonon 31M"
        case .kokoro: return "Kokoro-ANE (Native Speed)"
        case .neutts: return "NeuTTS-2E (Emotional)"
        case .supertonic3: return "Supertonic-3 (Native Speed)"
        case .chatterboxNano: return "Chatterbox Nano (Expressive Tags)"
        case .chatterbox: return "Chatterbox Multilingual"
        }
    }

    var summary: String {
        switch self {
        case .caramel: return "Two English voices with automatic tone and pauses. Apple silicon, macOS 15+."
        case .phonon: return "Default. English (Everly & 36+ voices), streams first audio in ~10 ms"
        case .kokoro: return "Natural English on ANE with live model-spoken speed scaling (1×–2×)"
        case .neutts: return "Expressive English: 7 emotions (auto-tagged per sentence), 4 speakers (macOS 15+)"
        case .supertonic3: return "31 languages, 10 voices, 44.1 kHz with live model-spoken speed scaling"
        case .chatterboxNano: return "Expressive English with inline [laugh], [chuckle], [sigh] tags (macOS 15+)"
        case .chatterbox: return "18 languages, one built-in voice (macOS 15+, beta)"
        }
    }

    /// Output sample rate of the engine's PCM.
    var sampleRate: Int {
        switch self {
        case .caramel: return 48_000
        case .phonon, .kokoro, .neutts, .chatterboxNano, .chatterbox: return 24_000
        case .supertonic3: return Supertonic3Constants.sampleRate
        }
    }

    /// NeuTTS-2E, Chatterbox and Phonon keep their KV caches in Core ML `MLState`, which needs macOS 15.
    var requiresMacOS15: Bool {
        self != .supertonic3 && self != .kokoro
    }

    var supportsEmotion: Bool { self == .neutts }

    /// True when the model itself natively scales phoneme durations by `speed` (naturally spoken faster,
    /// not just audio time-stretching).
    var supportsNativeSpeed: Bool { self == .kokoro || self == .supertonic3 }

    /// True when the model natively understands inline paralinguistic tags (`[laugh]`, `[chuckle]`, `[sigh]`).
    var supportsInlineParalinguistics: Bool { self == .chatterboxNano }

    /// Emotions accepted by `--emotion` (NeuTTS-2E only).
    var emotions: [String] { self == .neutts ? NeuTtsConstants.emotions : [] }

    /// Curated Phonon 31M voices exposed in Settings (Everly default first, then US, UK, and Character voices).
    static let phononSelectableVoices: [(id: String, label: String)] = [
        ("en_us_Everly", "Everly (US — Default)"),
        ("en_us_Zoey", "Zoey (US)"),
        ("en_us_Delia", "Delia (US)"),
        ("en_us_Easton", "Easton (US)"),
        ("en_us_Hadley", "Hadley (US)"),
        ("en_us_Harper", "Harper (US)"),
        ("en_us_Juniper", "Juniper (US)"),
        ("en_us_Micah", "Micah (US)"),
        ("en_us_Miles", "Miles (US)"),
        ("en_us_Preston", "Preston (US)"),
        ("en_us_Russell", "Russell (US)"),
        ("en_us_Trevor", "Trevor (US)"),
        ("en_gb_Alfie", "Alfie (UK)"),
        ("en_gb_Bryony", "Bryony (UK)"),
        ("en_gb_Edwin", "Edwin (UK)"),
        ("en_gb_Elodie-Rose", "Elodie-Rose (UK)"),
        ("en_gb_Freya", "Freya (UK)"),
        ("en_gb_Hugh", "Hugh (UK)"),
        ("en_gb_Imogen", "Imogen (UK)"),
        ("en_gb_Lottie", "Lottie (UK)"),
        ("en_gb_Maeve", "Maeve (UK)"),
        ("en_gb_Pippa", "Pippa (UK)"),
        ("en_gb_Spencer", "Spencer (UK)"),
        ("en_gb_Teddy", "Teddy (UK)"),
        ("en_gb_Toby", "Toby (UK)"),
        ("characters_Morwenna of the Deep", "Morwenna of the Deep (Character)"),
        ("characters_Master Aldric", "Master Aldric (Character)"),
        ("characters_The Snow Queen", "The Snow Queen (Character)"),
        ("characters_Sir Bramwell", "Sir Bramwell (Character)"),
        ("characters_Fairy Godmother", "Fairy Godmother (Character)"),
        ("characters_Captain Silas Blackwater", "Captain Silas Blackwater (Character)"),
        ("characters_Fennick the Young Elf", "Fennick the Young Elf (Character)"),
        ("characters_Old Mortlake", "Old Mortlake (Character)"),
        ("characters_Azgorath", "Azgorath (Character)"),
        ("characters_Grub the Ogre", "Grub the Ogre (Character)"),
        ("characters_The Thing Under the Stairs", "The Thing Under the Stairs (Character)"),
        ("characters_Vyrmathrax the Ancient", "Vyrmathrax the Ancient (Character)"),
    ]

    /// Popular Kokoro-ANE English voices (any `KokoroAneConstants.englishVoices` id is also accepted via CLI).
    static let kokoroSelectableVoices: [(id: String, label: String)] = [
        ("af_heart", "Heart (US Female — Default)"),
        ("af_bella", "Bella (US Female)"),
        ("af_nova", "Nova (US Female)"),
        ("af_sarah", "Sarah (US Female)"),
        ("af_sky", "Sky (US Female)"),
        ("af_jessica", "Jessica (US Female)"),
        ("af_kore", "Kore (US Female)"),
        ("am_adam", "Adam (US Male)"),
        ("am_michael", "Michael (US Male)"),
        ("am_liam", "Liam (US Male)"),
        ("am_echo", "Echo (US Male)"),
        ("bf_emma", "Emma (UK Female)"),
        ("bf_isabella", "Isabella (UK Female)"),
        ("bf_alice", "Alice (UK Female)"),
        ("bm_george", "George (UK Male)"),
        ("bm_lewis", "Lewis (UK Male)"),
        ("bm_fable", "Fable (UK Male)"),
    ]

    /// Built-in speakers accepted by `--speaker` / Settings picker.
    var speakers: [String] {
        switch self {
        case .caramel: return ["female", "male"]
        case .phonon: return Self.phononSelectableVoices.map(\.id)
        case .kokoro: return Self.kokoroSelectableVoices.map(\.id)
        case .chatterbox, .chatterboxNano: return []
        case .neutts: return NeuTtsConstants.speakers
        case .supertonic3: return Supertonic3Voice.allCases.map { $0.rawValue.lowercased() }
        }
    }

    func speakerDisplayName(_ id: String) -> String {
        switch self {
        case .phonon:
            if let hit = Self.phononSelectableVoices.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
                return hit.label
            }
            return id
        case .kokoro:
            if let hit = Self.kokoroSelectableVoices.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
                return hit.label
            }
            return id
        default:
            return id.capitalized
        }
    }

    /// Returns the canonical speaker ID from `speakers` matching `raw` case-insensitively, or nil.
    func canonicalSpeaker(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return speakers.first { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    var defaultSpeaker: String? {
        switch self {
        case .caramel: return "female"
        case .phonon: return "en_us_Everly"
        case .kokoro: return KokoroAneConstants.defaultVoice
        case .neutts: return NeuTtsConstants.defaultSpeaker
        case .supertonic3: return Supertonic3Voice.default.rawValue.lowercased()
        case .chatterbox, .chatterboxNano: return nil
        }
    }

    /// ISO 639-1 codes accepted by `--lang`.
    var languages: [String] {
        switch self {
        case .phonon, .kokoro, .neutts, .chatterboxNano, .caramel: return ["en"]
        case .supertonic3: return Supertonic3Constants.availableLanguages
        case .chatterbox: return ChatterboxConstants.supportedLanguages.sorted()
        }
    }

    var supportsLanguageChoice: Bool { languages.count > 1 }
}

enum SpeakError: LocalizedError, Equatable {
    case unknownEngine(String)
    case missingValue(String)
    case unknownEmotion(String)
    case emotionNotSupported(TTSEngineID)
    case unknownSpeaker(String, TTSEngineID, available: [String])
    case speakerNotSupported(TTSEngineID)
    case unsupportedLanguage(String, TTSEngineID)
    case invalidSpeed(String)
    case requiresMacOS15(TTSEngineID)
    case emptyText
    case caramelUnavailable

    var errorDescription: String? {
        switch self {
        case .unknownEngine(let name):
            return "unknown TTS engine \"\(name)\". Available: \(TTSEngineID.allCases.map(\.rawValue).joined(separator: ", "))"
        case .missingValue(let flag):
            return "\(flag) needs a value"
        case .unknownEmotion(let name):
            return "unknown emotion \"\(name)\". Available: \(NeuTtsConstants.emotions.joined(separator: ", "))"
        case .emotionNotSupported(let engine):
            return "--emotion needs --tts-engine neutts (\(engine.rawValue) has no emotion control)"
        case .unknownSpeaker(let name, let engine, let available):
            return "unknown \(engine.rawValue) speaker \"\(name)\". Available: \(available.joined(separator: ", "))"
        case .speakerNotSupported(let engine):
            return "\(engine.displayName) has a single built-in voice, so --speaker does not apply"
        case .unsupportedLanguage(let code, let engine):
            if engine == .chatterbox, ChatterboxConstants.unsupportedLanguages.contains(code) {
                return "Chatterbox does not support \"\(code)\" on device yet. Try --tts-engine supertonic3"
            }
            if engine.languages == ["en"] {
                return "\(engine.displayName) speaks English only. For \"\(code)\" try --tts-engine supertonic3 or chatterbox"
            }
            return "\(engine.displayName) does not support language \"\(code)\". Available: \(engine.languages.joined(separator: ", "))"
        case .invalidSpeed(let raw):
            return "invalid speed \"\(raw)\". Pass a number between 0.5 and 2.0 (e.g. --speed 1.5)"
        case .requiresMacOS15(let engine):
            let alternative = engine == .supertonic3 ? "" : " Supertonic-3 (--tts-engine supertonic3) runs on macOS 14."
            return "\(engine.displayName) needs macOS 15 or later.\(alternative)"
        case .caramelUnavailable:
            return "Caramel-2 unavailable. Check its installation in Settings → Read Aloud & MAKIMA."
        case .emptyText:
            return "nothing to speak. Pass text as an argument or pipe it on stdin"
        }
    }
}

/// What `yap speak` (and the read-aloud hotkey) should say, and with which voice.
struct SpeakOptions: Equatable, Sendable {
    var engine: TTSEngineID = .default
    var automaticDelivery = true
    var emotion: String?
    var speaker: String?
    var language: String?
    /// Optional speaking speed multiplier (`--speed`), clamped to 0.5...2.0.
    var speed: Float?
    /// Optional `.wav` path to export the synthesized audio.
    var output: String?
    var play = true
    /// Positional words joined with spaces; nil when none were given (read stdin instead).
    var text: String?

    /// Parses `speak` CLI arguments. Unknown `--flags` are ignored so the Node wrapper can add
    /// its own (e.g. `--json`). `--emotion` without an engine selects NeuTTS-2E.
    static func parse(_ arguments: [String]) throws -> SpeakOptions {
        var options = SpeakOptions()
        var engineGiven = false
        var words: [String] = []
        var index = 0
        func next(_ flag: String) throws -> String {
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else {
                throw SpeakError.missingValue(flag)
            }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--tts-engine", "--engine":
                let raw = try next(arg).lowercased()
                guard let engine = TTSEngineID(rawValue: raw) else { throw SpeakError.unknownEngine(raw) }
                options.engine = engine
                engineGiven = true
            case "--emotion":
                options.emotion = try next(arg)
            case "--speaker", "--voice":
                options.speaker = try next(arg)
            case "--lang", "--language":
                options.language = try next(arg)
            case "--speed":
                let raw = try next(arg)
                guard let parsed = Float(raw), parsed.isFinite else { throw SpeakError.invalidSpeed(raw) }
                options.speed = min(max(parsed, 0.5), 2.0)
            case "--output", "-o":
                options.output = try next(arg)
            case "--no-auto-delivery":
                options.automaticDelivery = false
            case "--no-play":
                options.play = false
            default:
                if !arg.hasPrefix("--") { words.append(arg) }
            }
            index += 1
        }
        if !engineGiven, options.emotion != nil { options.engine = .neutts }
        let joined = words.joined(separator: " ")
        options.text = joined.isEmpty ? nil : joined
        return try options.validated()
    }

    /// The voice saved in Settings / config, or nil for the default Phonon Everly path (so callers keep it untouched).
    static func fromConfig(_ config: Config) -> SpeakOptions? {
        guard let engine = TTSEngineID(rawValue: config.ttsEngine) else { return nil }
        if engine == .phonon {
            let spk = config.ttsSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines)
            if spk == nil || spk?.isEmpty == true || spk?.caseInsensitiveCompare(engine.defaultSpeaker ?? "") == .orderedSame {
                return nil
            }
            return SpeakOptions(engine: .phonon, speaker: spk)
        }
        let options = SpeakOptions(
            engine: engine, automaticDelivery: engine != .caramel || config.caramelAutomaticDelivery,
            emotion: config.ttsEmotion, speaker: config.ttsSpeaker, language: config.ttsLanguage)
        do {
            return try options.validated()
        } catch {
            Log.info("speak: ignoring invalid TTS config (\(error.localizedDescription)); using Phonon")
            return nil
        }
    }

    private static let emotionAliases: [String: String] = [
        "anger": "angry", "mad": "angry", "disgust": "disgusted", "fear": "fearful", "scared": "fearful",
        "afraid": "fearful", "happiness": "happy", "joy": "happy", "joyful": "happy", "excited": "happy",
        "calm": "neutral", "normal": "neutral", "sadness": "sad", "surprise": "surprised",
    ]

    /// Normalizes case and aliases and rejects options the chosen engine cannot honor.
    /// The OS check is separate (`checkAvailability`) so configs can round-trip on any macOS.
    func validated() throws -> SpeakOptions {
        var out = self
        if let raw = emotion?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty {
            guard engine.supportsEmotion else { throw SpeakError.emotionNotSupported(engine) }
            let canonical = Self.emotionAliases[raw] ?? raw
            guard engine.emotions.contains(canonical) else { throw SpeakError.unknownEmotion(raw) }
            out.emotion = canonical
        } else {
            out.emotion = nil
        }
        if let raw = speaker?.trimmingCharacters(in: .whitespaces), !raw.isEmpty {
            switch engine {
            case .chatterbox, .chatterboxNano:
                guard raw.lowercased() == ChatterboxConstants.defaultVoice else {
                    throw SpeakError.speakerNotSupported(engine)
                }
                out.speaker = nil
            case .phonon:
                out.speaker = TTSEngineID.phonon.canonicalSpeaker(raw) ?? raw  // Checked against the model's voice list at load time.
            case .kokoro:
                let lowered = raw.lowercased()
                guard KokoroAneConstants.englishVoices.contains(lowered) else {
                    throw SpeakError.unknownSpeaker(raw, engine, available: engine.speakers)
                }
                out.speaker = lowered
            case .neutts, .supertonic3, .caramel:
                let lowered = raw.lowercased()
                guard engine.speakers.contains(lowered) else {
                    throw SpeakError.unknownSpeaker(raw, engine, available: engine.speakers)
                }
                out.speaker = lowered
            }
        } else {
            out.speaker = nil
        }
        if let raw = language?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty {
            guard engine.languages.contains(raw) else { throw SpeakError.unsupportedLanguage(raw, engine) }
            out.language = raw
        } else {
            out.language = nil
        }
        if let rawSpeed = speed {
            out.speed = min(max(rawSpeed, 0.5), 2.0)
        }
        return out
    }

    /// Throws a friendly error when the engine needs a newer macOS than `majorVersion`.
    func checkAvailability(macOSMajorVersion majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        throws
    {
        if engine.requiresMacOS15 && majorVersion < 15 { throw SpeakError.requiresMacOS15(engine) }
    }

    var resolvedSpeaker: String? { speaker ?? engine.defaultSpeaker }
    var resolvedEmotion: String { emotion ?? NeuTtsConstants.defaultEmotion }
    var resolvedLanguage: String {
        if let language { return language }
        return engine == .chatterbox ? ChatterboxConstants.defaultLanguage : "en"
    }
}

/// Mono Float32 PCM produced by one synthesis call.
struct SynthesizedAudio: Sendable {
    var samples: [Float]
    var sampleRate: Int
    /// Speaking speed natively baked into `samples` by duration-scaled engines (`Kokoro-ANE`,
    /// `Supertonic-3`). `1.0` for autoregressive engines (`Phonon`, `NeuTTS`, `Chatterbox`).
    var bakedSpeed: Float = 1.0

    var duration: Double { sampleRate > 0 ? Double(samples.count) / Double(sampleRate) : 0 }
}

/// Parses optional leading `[emotion]` tags emitted by `SpeechRewriter` for NeuTTS-2E sentences
/// (e.g. `"[happy] All tests passed!"` → `("happy", "All tests passed!")`) and protects inline
/// expressive / paralinguistic tags while `SpeechFormatter.clean` normalizes English text.
enum ExpressiveTagParser {
    private static let leadingEmotionRegex = try! NSRegularExpression(
        pattern: #"^\s*\[(neutral|happy|sad|angry|surprised|fearful|disgusted|excited|calm)\]\s*"#,
        options: .caseInsensitive)

    private static let inlineEmotionRegex = try! NSRegularExpression(
        pattern: #"\[(neutral|happy|sad|angry|surprised|fearful|disgusted|excited|calm)\]"#,
        options: .caseInsensitive)

    private static let protectedTagRegex = try! NSRegularExpression(
        pattern: #"\[(laugh|chuckle|sigh|happy|sad|surprised|angry|fearful|disgusted|neutral|excited|calm|gasp|cough|clear throat)\]"#,
        options: .caseInsensitive)

    static func hasLeadingEmotion(_ text: String) -> Bool {
        let ns = text as NSString
        return leadingEmotionRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    static func extractLeadingEmotion(from sentence: String, fallback: String) -> (emotion: String, text: String) {
        let ns = sentence as NSString
        guard let match = leadingEmotionRegex.firstMatch(in: sentence, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2
        else {
            return (fallback, sentence)
        }
        var raw = ns.substring(with: match.range(at: 1)).lowercased()
        if raw == "excited" { raw = "happy" }
        if raw == "calm" { raw = "neutral" }
        let stripped = ns.substring(from: match.range.location + match.range.length)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw, stripped.isEmpty ? sentence : stripped)
    }

    /// Runs `SpeechFormatter.clean` on English text while protecting bracketed expressive and
    /// paralinguistic tags (`[laugh]`, `[chuckle]`, `[sigh]`, `[happy]`, `[clear throat]`, etc.).
    static func cleanPreservingTags(_ text: String) -> String {
        let ns = text as NSString
        let matches = protectedTagRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return SpeechFormatter.clean(text) }

        var protectedText = ""
        var placeholders: [(token: String, original: String)] = []
        var cursor = 0
        for (i, match) in matches.enumerated() {
            if match.range.location > cursor {
                protectedText += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            let original = ns.substring(with: match.range)
            let token = "⟪\(i)⟫"
            protectedText += token
            placeholders.append((token, original))
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            protectedText += ns.substring(from: cursor)
        }

        var cleaned = SpeechFormatter.clean(protectedText)
        for (token, original) in placeholders {
            cleaned = cleaned.replacingOccurrences(of: token, with: original)
        }
        return cleaned
    }

    /// Splits `text` before each inline `[emotion]` tag so every emotion-tagged sentence starts its own segment.
    static func splitByEmotionTags(_ text: String) -> [String] {
        let ns = text as NSString
        let matches = inlineEmotionRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [text] }
        var segments: [String] = []
        var start = 0
        for match in matches {
            if match.range.location > start {
                let piece = ns.substring(with: NSRange(location: start, length: match.range.location - start))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { segments.append(piece) }
            }
            start = match.range.location
        }
        if start < ns.length {
            let piece = ns.substring(from: start).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { segments.append(piece) }
        }
        return segments
    }
}

/// Loads and runs the non-default TTS engines. Models stay warm for repeat calls.
actor ExpressiveTTS {
    static let shared = ExpressiveTTS()

    // Held as AnyObject so the type builds for macOS 14 while the managers require macOS 15.
    private var neutts: AnyObject?
    private var chatterbox: AnyObject?
    private var chatterboxNano: AnyObject?
    private var phonon: AnyObject?
    private var kokoro: KokoroAneManager?
    private var supertonic: Supertonic3Manager?
    private var supertonicStyles: [String: Supertonic3VoiceStyle] = [:]

    /// Downloads (first use) and loads the engine `options` select.
    func prepare(_ options: SpeakOptions) async throws {
        try options.checkAvailability()
        switch options.engine {
        case .caramel:
            _ = try CaramelNarration.worker()
        case .phonon:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.phonon) }
            let manager = try await phononManager()
            if let speaker = options.speaker {
                let voices = (try? await manager.availableVoices()) ?? []
                if !voices.isEmpty, !voices.contains(speaker) {
                    throw SpeakError.unknownSpeaker(speaker, .phonon, available: voices)
                }
            }
        case .kokoro:
            let manager = try await kokoroManager()
            let voice = options.resolvedSpeaker ?? KokoroAneConstants.defaultVoice
            try await manager.initialize(preloadVoices: [voice])
        case .neutts:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.neutts) }
            try await neuttsManager().initialize()
        case .chatterboxNano:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.chatterboxNano) }
            try await chatterboxNanoManager().initialize()
        case .chatterbox:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.chatterbox) }
            try await chatterboxManager().initialize()
        case .supertonic3:
            _ = try await supertonicManager()
            _ = try await supertonicStyle(options.resolvedSpeaker ?? Supertonic3Voice.default.rawValue)
        }
    }

    /// Speakable chunks for `text`. English engines get Yap's written-to-spoken cleanup (preserving
    /// bracketed expressive / paralinguistic tags for NeuTTS-2E and Chatterbox Nano); the
    /// multilingual engines skip the English cleaner on non-English text.
    static func chunks(for text: String, engine: TTSEngineID, language: String, sentenceChunking: Bool = false) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let cleaned: String
        if language == "en" {
            if engine == .chatterboxNano || engine == .neutts {
                cleaned = ExpressiveTagParser.cleanPreservingTags(trimmed)
            } else {
                cleaned = SpeechFormatter.clean(trimmed)
            }
        } else {
            cleaned = trimmed
        }
        guard !cleaned.isEmpty else { return [] }
        // Split NeuTTS passages at each inline [emotion] tag so every tagged sentence is synthesized
        // with its own emotion instead of leaking later tags into the spoken text.
        if engine == .neutts {
            let emotionSegments = ExpressiveTagParser.splitByEmotionTags(cleaned)
            if emotionSegments.count > 1 || ExpressiveTagParser.hasLeadingEmotion(cleaned) {
                var out: [String] = []
                for segment in emotionSegments {
                    if ExpressiveTagParser.hasLeadingEmotion(segment) {
                        let parsed = ExpressiveTagParser.extractLeadingEmotion(
                            from: segment, fallback: NeuTtsConstants.defaultEmotion)
                        let words = parsed.text.split(whereSeparator: \.isWhitespace)
                        if words.count <= 26 {
                            out.append("[\(parsed.emotion)] \(parsed.text)")
                        } else {
                            for sub in SpeechFormatter.chunkForTTS(parsed.text) {
                                out.append("[\(parsed.emotion)] \(sub)")
                            }
                        }
                    } else {
                        out.append(contentsOf: SpeechFormatter.chunkForTTS(segment))
                    }
                }
                return out
            }
        }
        // Supertonic-3 chunks internally for one-shot CLI synthesis, but sentence-level chunking lets
        // live Read Aloud react to speed-multiplier clicks on the very next sentence!
        if engine == .supertonic3 && !sentenceChunking { return [cleaned] }
        return SpeechFormatter.chunkForTTS(cleaned)
    }

    /// Synthesizes `text` piece by piece, handing each piece to `onChunk` as soon as it is ready
    /// (return false to stop). `speedProvider` is polled before every sentence so duration-scaled
    /// engines (`Kokoro-ANE`, `Supertonic-3`) speak natively faster the instant the user changes speed.
    @discardableResult
    func synthesize(
        _ text: String,
        options: SpeakOptions,
        speedProvider: (@Sendable () -> Float)? = nil,
        onChunk: (@Sendable (SynthesizedAudio) -> Bool)? = nil
    ) async throws -> SynthesizedAudio {
        if options.engine == .caramel {
            try options.checkAvailability()
            var audio = SynthesizedAudio(samples: [], sampleRate: options.engine.sampleRate)
            let requests = try CaramelNarration.requests(SpeechFormatter.cleanScreen(text), voice: options)
            let worker = try CaramelNarration.worker()
            // File-only exports have no real-time playback deadline.
            let result = await worker.play(requests: requests, rate: { options.play ? 1 : 0 }) { pcm, _ in
                audio.samples.append(contentsOf: pcm)
                if onChunk?(SynthesizedAudio(samples: pcm, sampleRate: audio.sampleRate)) == false {
                    throw CancellationError()
                }
            }
            if result == .cancelled { throw CancellationError() }
            guard result == .complete else { throw SpeakError.caramelUnavailable }
            return audio
        }
        let pieces = Self.chunks(
            for: text,
            engine: options.engine,
            language: options.resolvedLanguage,
            sentenceChunking: speedProvider != nil)
        guard !pieces.isEmpty else { throw SpeakError.emptyText }
        try await prepare(options)
        var all = SynthesizedAudio(samples: [], sampleRate: options.engine.sampleRate)
        for piece in pieces {
            try Task.checkCancellation()
            let liveSpeed = Speaker.clampedRate(speedProvider?() ?? 1.0)
            let audio = try await synthesizePiece(piece, options: options, liveSpeed: liveSpeed)
            all.samples.append(contentsOf: audio.samples)
            if let onChunk, !onChunk(audio) { break }
        }
        return all
    }

    private func synthesizePiece(_ text: String, options: SpeakOptions, liveSpeed: Float) async throws -> SynthesizedAudio {
        switch options.engine {
        case .caramel:
            // Streaming is handled before splitting the text into legacy TTS chunks.
            throw SpeakError.caramelUnavailable
        case .phonon:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.phonon) }
            let samples = try await phononManager().synthesizeSamples(text: text, voice: options.resolvedSpeaker)
            return SynthesizedAudio(samples: samples, sampleRate: TTSEngineID.phonon.sampleRate, bakedSpeed: 1.0)
        case .kokoro:
            let manager = try await kokoroManager()
            let voice = options.resolvedSpeaker ?? KokoroAneConstants.defaultVoice
            let clamped = min(max(liveSpeed, 0.5), 2.0)
            let result = try await manager.synthesizeDetailed(text: text, voice: voice, speed: clamped)
            return SynthesizedAudio(samples: result.samples, sampleRate: TTSEngineID.kokoro.sampleRate, bakedSpeed: clamped)
        case .neutts:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.neutts) }
            let parsed = ExpressiveTagParser.extractLeadingEmotion(from: text, fallback: options.resolvedEmotion)
            let audio = try await neuttsManager().synthesize(
                text: parsed.text,
                speaker: options.resolvedSpeaker ?? NeuTtsConstants.defaultSpeaker,
                emotion: parsed.emotion)
            return SynthesizedAudio(samples: audio.samples, sampleRate: audio.sampleRate, bakedSpeed: 1.0)
        case .chatterboxNano:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.chatterboxNano) }
            let audio = try await chatterboxNanoManager().synthesize(text: text)
            return SynthesizedAudio(samples: audio.samples, sampleRate: audio.sampleRate, bakedSpeed: 1.0)
        case .chatterbox:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.chatterbox) }
            let audio = try await chatterboxManager().synthesize(text: text, language: options.resolvedLanguage)
            return SynthesizedAudio(samples: audio.samples, sampleRate: audio.sampleRate, bakedSpeed: 1.0)
        case .supertonic3:
            let manager = try await supertonicManager()
            let style = try await supertonicStyle(options.resolvedSpeaker ?? Supertonic3Voice.default.rawValue)
            // Supertonic-3's natural default speed is 1.05; scale proportionally by liveSpeed.
            let clamped = min(max(liveSpeed, 0.5), 2.0)
            let modelSpeed = Supertonic3Constants.defaultSpeed * clamped
            let result = try await manager.synthesize(
                text: text, language: options.resolvedLanguage, style: style, speed: modelSpeed)
            return SynthesizedAudio(samples: result.samples, sampleRate: Supertonic3Constants.sampleRate, bakedSpeed: clamped)
        }
    }

    // MARK: - Managers

    @available(macOS 15.0, *)
    private func phononManager() async throws -> PocketTtsSmallManager {
        if let existing = phonon as? PocketTtsSmallManager { return existing }
        let manager = PocketTtsSmallManager(model: .phonon31m, defaultVoice: TTSEngineID.phonon.defaultSpeaker ?? "en_us_Everly")
        try await manager.initialize()
        phonon = manager
        return manager
    }

    private func kokoroManager() async throws -> KokoroAneManager {
        if let kokoro { return kokoro }
        let manager = KokoroAneManager(variant: .english)
        kokoro = manager
        return manager
    }

    @available(macOS 15.0, *)
    private func neuttsManager() -> NeuTtsManager {
        if let existing = neutts as? NeuTtsManager { return existing }
        let manager = NeuTtsManager()
        neutts = manager
        return manager
    }

    @available(macOS 15.0, *)
    private func chatterboxNanoManager() -> ChatterboxNanoManager {
        if let existing = chatterboxNano as? ChatterboxNanoManager { return existing }
        let manager = ChatterboxNanoManager(outputCapacity: .standard)
        chatterboxNano = manager
        return manager
    }

    @available(macOS 15.0, *)
    private func chatterboxManager() -> ChatterboxManager {
        if let existing = chatterbox as? ChatterboxManager { return existing }
        let manager = ChatterboxManager()
        chatterbox = manager
        return manager
    }

    private func supertonicManager() async throws -> Supertonic3Manager {
        if let supertonic { return supertonic }
        let manager = try await Supertonic3Manager.downloadAndCreate()
        supertonic = manager
        return manager
    }

    private func supertonicStyle(_ name: String) async throws -> Supertonic3VoiceStyle {
        let key = name.lowercased()
        if let cached = supertonicStyles[key] { return cached }
        guard let voice = Supertonic3Voice(name: name) else {
            throw SpeakError.unknownSpeaker(name, .supertonic3, available: TTSEngineID.supertonic3.speakers)
        }
        let style = try await Supertonic3ResourceDownloader.loadVoiceStyle(voice)
        supertonicStyles[key] = style
        return style
    }
}

/// Returns true exactly once, from any thread.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

/// A lock-guarded value shared with `@Sendable` callbacks.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

/// 16-bit PCM mono WAV encoding for `yap speak --output`.
enum WAVFile {
    static func data(samples: [Float], sampleRate: Int) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count) * UInt32(blockAlign)

        var out = Data()
        out.reserveCapacity(44 + Int(dataSize))
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) + dataSize)
        out.append(contentsOf: Array("WAVE".utf8))
        out.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))  // PCM
        append(channels)
        append(UInt32(sampleRate))
        append(byteRate)
        append(blockAlign)
        append(bitsPerSample)
        out.append(contentsOf: Array("data".utf8))
        append(dataSize)
        for sample in samples {
            let clamped = max(-1, min(1, sample.isFinite ? sample : 0))
            append(Int16((clamped * Float(Int16.max)).rounded()))
        }
        return out
    }
}

/// Plays mono Float32 chunks back-to-back for the `speak` CLI, at any sample rate.
final class PCMStreamPlayer: @unchecked Sendable {
    private let lock = NSLock()
    /// Nil once it is retired.
    private var engine: AVAudioEngine?
    private let node = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let group = DispatchGroup()
    private let drain: AudioEngineRetirementDrain

    /// `engine` and `drain` are for tests, which make no sound. The engine is made only once the format
    /// is known to be one: from then on there is something to retire.
    init(
        sampleRate: Int, engine makeEngine: @autoclosure () -> AVAudioEngine = AVAudioEngine(),
        drain: AudioEngineRetirementDrain = .shared
    ) throws {
        guard let rate = AudioNumber.sampleRate(Double(sampleRate)),
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
        else {
            throw NSError(domain: "Speaker", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid audio format"])
        }
        let engine = makeEngine()
        self.format = format
        self.drain = drain
        self.engine = engine
        do {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try safeStart(engine)
            try catchingAudioException { node.play() }
        } catch {
            retire()
            throw error
        }
    }

    deinit { retire() }

    func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { channel.update(from: base, count: samples.count) }
        }
        group.enter()
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [group] _ in group.leave() }
    }

    func waitUntilDone() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { continuation.resume() }
        }
        retire()
        // `speak` ends the process next, which is not to happen with an engine half stopped.
        drain.waitForScheduledReleasesSync()
    }

    /// Once, however this ends: all of it was played, the engine did not start, or nobody waited.
    private func retire() {
        let last = lock.withLock { () -> AVAudioEngine? in
            defer { engine = nil }
            return engine
        }
        guard let last else { return }
        node.stop()
        drain.schedule(last)
    }
}
