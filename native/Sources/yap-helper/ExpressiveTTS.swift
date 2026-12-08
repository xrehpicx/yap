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
    /// NeuTTS-2E: English with seven emotions and four speakers. macOS 15+.
    case neutts
    /// Supertonic-3: 31 languages, ten voices, 44.1 kHz.
    case supertonic3
    /// Chatterbox Multilingual (ResembleAI): 18 languages, one built-in voice. macOS 15+.
    case chatterbox

    static let `default`: TTSEngineID = .phonon

    var displayName: String {
        switch self {
        case .phonon: return "Phonon 31M"
        case .neutts: return "NeuTTS-2E"
        case .supertonic3: return "Supertonic-3"
        case .chatterbox: return "Chatterbox Multilingual"
        }
    }

    var summary: String {
        switch self {
        case .phonon: return "Default. English, streams first audio in ~10 ms"
        case .neutts: return "Expressive English: 7 emotions, 4 speakers (macOS 15+, beta)"
        case .supertonic3: return "31 languages, 10 voices, 44.1 kHz"
        case .chatterbox: return "18 languages, one built-in voice (macOS 15+, beta)"
        }
    }

    /// Output sample rate of the engine's PCM.
    var sampleRate: Int {
        switch self {
        case .phonon, .neutts, .chatterbox: return 24_000
        case .supertonic3: return Supertonic3Constants.sampleRate
        }
    }

    /// NeuTTS-2E, Chatterbox and Phonon keep their KV caches in Core ML `MLState`, which needs macOS 15.
    var requiresMacOS15: Bool { self != .supertonic3 }

    var supportsEmotion: Bool { self == .neutts }

    /// Emotions accepted by `--emotion` (NeuTTS-2E only).
    var emotions: [String] { self == .neutts ? NeuTtsConstants.emotions : [] }

    /// Built-in speakers accepted by `--speaker`. Empty means the engine has a single voice
    /// (Chatterbox) or validates names at load time (Phonon).
    var speakers: [String] {
        switch self {
        case .phonon, .chatterbox: return []
        case .neutts: return NeuTtsConstants.speakers
        case .supertonic3: return Supertonic3Voice.allCases.map { $0.rawValue.lowercased() }
        }
    }

    var defaultSpeaker: String? {
        switch self {
        case .phonon: return "en_us_Zoey"
        case .neutts: return NeuTtsConstants.defaultSpeaker
        case .supertonic3: return Supertonic3Voice.default.rawValue.lowercased()
        case .chatterbox: return nil
        }
    }

    /// ISO 639-1 codes accepted by `--lang`.
    var languages: [String] {
        switch self {
        case .phonon, .neutts: return ["en"]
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
    case requiresMacOS15(TTSEngineID)
    case emptyText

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
        case .requiresMacOS15(let engine):
            let alternative = engine == .supertonic3 ? "" : " Supertonic-3 (--tts-engine supertonic3) runs on macOS 14."
            return "\(engine.displayName) needs macOS 15 or later.\(alternative)"
        case .emptyText:
            return "nothing to speak. Pass text as an argument or pipe it on stdin"
        }
    }
}

/// What `yap speak` (and the read-aloud hotkey) should say, and with which voice.
struct SpeakOptions: Equatable, Sendable {
    var engine: TTSEngineID = .default
    var emotion: String?
    var speaker: String?
    var language: String?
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
            case "--output", "-o":
                options.output = try next(arg)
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

    /// The voice saved in Settings / config, or nil for the default Phonon path (so callers keep it untouched).
    static func fromConfig(_ config: Config) -> SpeakOptions? {
        guard let engine = TTSEngineID(rawValue: config.ttsEngine), engine != .phonon else { return nil }
        let options = SpeakOptions(
            engine: engine, emotion: config.ttsEmotion, speaker: config.ttsSpeaker, language: config.ttsLanguage)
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
            case .chatterbox:
                guard raw.lowercased() == ChatterboxConstants.defaultVoice else {
                    throw SpeakError.speakerNotSupported(engine)
                }
                out.speaker = nil
            case .phonon:
                out.speaker = raw  // Checked against the model's voice list at load time.
            case .neutts, .supertonic3:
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

    var duration: Double { sampleRate > 0 ? Double(samples.count) / Double(sampleRate) : 0 }
}

/// Loads and runs the non-default TTS engines. Models stay warm for repeat calls.
actor ExpressiveTTS {
    static let shared = ExpressiveTTS()

    // Held as AnyObject so the type builds for macOS 14 while the managers require macOS 15.
    private var neutts: AnyObject?
    private var chatterbox: AnyObject?
    private var phonon: AnyObject?
    private var supertonic: Supertonic3Manager?
    private var supertonicStyles: [String: Supertonic3VoiceStyle] = [:]

    /// Downloads (first use) and loads the engine `options` select.
    func prepare(_ options: SpeakOptions) async throws {
        try options.checkAvailability()
        switch options.engine {
        case .phonon:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.phonon) }
            let manager = try await phononManager()
            if let speaker = options.speaker {
                let voices = (try? await manager.availableVoices()) ?? []
                if !voices.isEmpty, !voices.contains(speaker) {
                    throw SpeakError.unknownSpeaker(speaker, .phonon, available: voices)
                }
            }
        case .neutts:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.neutts) }
            try await neuttsManager().initialize()
        case .chatterbox:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.chatterbox) }
            try await chatterboxManager().initialize()
        case .supertonic3:
            _ = try await supertonicManager()
            _ = try await supertonicStyle(options.resolvedSpeaker ?? Supertonic3Voice.default.rawValue)
        }
    }

    /// Speakable chunks for `text`. English engines get Yap's written-to-spoken cleanup; the
    /// multilingual engines only get markdown stripped, since the cleaner's rules are English.
    static func chunks(for text: String, engine: TTSEngineID, language: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let cleaned = language == "en" ? SpeechFormatter.clean(trimmed) : trimmed
        guard !cleaned.isEmpty else { return [] }
        // Supertonic-3 chunks internally; the autoregressive engines cap their context, so feed
        // them sentence-sized pieces and stream each one as it is ready.
        if engine == .supertonic3 { return [cleaned] }
        return SpeechFormatter.chunkForTTS(cleaned)
    }

    /// Synthesizes `text` piece by piece, handing each piece to `onChunk` as soon as it is ready
    /// (return false to stop). Returns all audio concatenated.
    @discardableResult
    func synthesize(
        _ text: String, options: SpeakOptions,
        onChunk: (@Sendable (SynthesizedAudio) -> Bool)? = nil
    ) async throws -> SynthesizedAudio {
        let pieces = Self.chunks(for: text, engine: options.engine, language: options.resolvedLanguage)
        guard !pieces.isEmpty else { throw SpeakError.emptyText }
        try await prepare(options)
        var all = SynthesizedAudio(samples: [], sampleRate: options.engine.sampleRate)
        for piece in pieces {
            try Task.checkCancellation()
            let audio = try await synthesizePiece(piece, options: options)
            all.samples.append(contentsOf: audio.samples)
            if let onChunk, !onChunk(audio) { break }
        }
        return all
    }

    private func synthesizePiece(_ text: String, options: SpeakOptions) async throws -> SynthesizedAudio {
        switch options.engine {
        case .phonon:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.phonon) }
            let samples = try await phononManager().synthesizeSamples(text: text, voice: options.resolvedSpeaker)
            return SynthesizedAudio(samples: samples, sampleRate: TTSEngineID.phonon.sampleRate)
        case .neutts:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.neutts) }
            let audio = try await neuttsManager().synthesize(
                text: text, speaker: options.resolvedSpeaker ?? NeuTtsConstants.defaultSpeaker,
                emotion: options.resolvedEmotion)
            return SynthesizedAudio(samples: audio.samples, sampleRate: audio.sampleRate)
        case .chatterbox:
            guard #available(macOS 15.0, *) else { throw SpeakError.requiresMacOS15(.chatterbox) }
            let audio = try await chatterboxManager().synthesize(text: text, language: options.resolvedLanguage)
            return SynthesizedAudio(samples: audio.samples, sampleRate: audio.sampleRate)
        case .supertonic3:
            let manager = try await supertonicManager()
            let style = try await supertonicStyle(options.resolvedSpeaker ?? Supertonic3Voice.default.rawValue)
            let result = try await manager.synthesize(text: text, language: options.resolvedLanguage, style: style)
            return SynthesizedAudio(samples: result.samples, sampleRate: Supertonic3Constants.sampleRate)
        }
    }

    // MARK: - Managers

    @available(macOS 15.0, *)
    private func phononManager() async throws -> PocketTtsSmallManager {
        if let existing = phonon as? PocketTtsSmallManager { return existing }
        let manager = PocketTtsSmallManager(model: .phonon31m, defaultVoice: "en_us_Zoey")
        try await manager.initialize()
        phonon = manager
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
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let group = DispatchGroup()

    init(sampleRate: Int) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1) else {
            throw NSError(domain: "Speaker", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid audio format"])
        }
        self.format = format
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        node.play()
    }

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
        node.stop()
        engine.stop()
    }
}
