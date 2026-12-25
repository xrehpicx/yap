import FluidAudio
import Foundation

// What this Mac can do for a paired iPhone beyond transcribing and polishing, gathered when an
// iPhone asks and never cached. It names models and switches, and nothing anyone said.

/// Whether one thing can be asked for now.
struct PhoneSyncParityFeature: Codable, Equatable, Sendable {
    /// This Mac has what it takes, and nothing is switched off or locked that would stop it.
    var available: Bool
    /// Why not: `not_installed`, `off`, `not_set_up`, or a `PhoneSyncParityRefusal`. Nil when available.
    var reason: String?
    /// Where to ask. Nil for something this Mac does for itself and has no request for yet: an
    /// iPhone may show that it is there, and cannot call it.
    var endpoint: String?
    var model: String?
    var modelName: String?
}

struct PhoneSyncParityVoiceEngine: Codable, Equatable, Sendable {
    /// A `TTSEngineID`.
    var id: String
    var name: String
    var available: Bool
    var sampleRate: Int
    var voices: [String]
    var defaultVoice: String?
    var languages: [String]
    /// It speaks faster or slower itself, so `playbackRate` in a reply is 1.
    var nativeSpeed: Bool
}

struct PhoneSyncParityCapabilities: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = currentVersion
    var neuralTTS: PhoneSyncParityFeature
    var ttsEngines: [PhoneSyncParityVoiceEngine]
    var fluxImageGen: PhoneSyncParityFeature
    var mlxEnrich: PhoneSyncParityFeature
    var memoryAsk: PhoneSyncParityFeature
    var __KEEP_MAKIMA_REMOTE__: PhoneSyncParityFeature
    var openLoopClosure: PhoneSyncParityFeature
    var voiceIsolation: PhoneSyncParityFeature
    var emotionMoodRibbon: PhoneSyncParityFeature
    var voiceprintSync: PhoneSyncParityFeature
    var hooksTrigger: PhoneSyncParityFeature
    /// `POST /v1/trace`. Locked or not, an iPhone may say what it forgot.
    var ambientTrace: PhoneSyncParityFeature

    init(inventory: PhoneSyncParityInventory, state: PhoneSyncParityState) {
        // What is missing is said before what is locked: unlocking would not help.
        func feature(
            _ policy: PhoneSyncParityPolicy, missing: String?, endpoint: String? = nil, model: String? = nil,
            modelName: String? = nil
        ) -> PhoneSyncParityFeature {
            var idle = state
            idle.dictating = false
            let reason = missing ?? policy.refusal(idle)?.rawValue
            return PhoneSyncParityFeature(
                available: reason == nil, reason: reason, endpoint: endpoint, model: model, modelName: modelName)
        }
        func installed(_ isInstalled: Bool) -> String? { isInstalled ? nil : "not_installed" }

        let llm = inventory.llm.resolved()
        let llmMissing = installed(inventory.llmInstalled) ?? (inventory.llmEnabled ? nil : "off")
        func llmFeature(_ policy: PhoneSyncParityPolicy, _ endpoint: String) -> PhoneSyncParityFeature {
            feature(policy, missing: llmMissing, endpoint: endpoint, model: llm.rawValue, modelName: llm.displayName)
        }

        let speaker = PhoneSyncComputeSpeakHandler.engineOrder.first(where: inventory.engines.contains)
        neuralTTS = feature(
            .ownContent, missing: installed(speaker != nil), endpoint: PhoneSyncParityRoute.speak,
            model: speaker?.rawValue, modelName: speaker?.displayName)
        ttsEngines = PhoneSyncComputeSpeakHandler.engineOrder.map { engine in
            PhoneSyncParityVoiceEngine(
                id: engine.rawValue, name: engine.displayName, available: inventory.engines.contains(engine),
                sampleRate: engine.sampleRate, voices: engine.speakers, defaultVoice: engine.defaultSpeaker,
                languages: engine.languages, nativeSpeed: engine.supportsNativeSpeed)
        }
        fluxImageGen = feature(
            .ownContent, missing: installed(inventory.fluxInstalled), endpoint: PhoneSyncParityRoute.image,
            model: PhoneSyncComputeImageHandler.model, modelName: "FLUX.2 Klein 4B")
        mlxEnrich = llmFeature(.ownContent, PhoneSyncParityRoute.enrich)
        memoryAsk = llmFeature(.macMemory, PhoneSyncParityRoute.ask)
        openLoopClosure = llmFeature(.macMemory, PhoneSyncParityRoute.resolveOpenLoops)
        __KEEP_MAKIMA_REMOTE__ = feature(.control, missing: nil, endpoint: PhoneSyncParityRoute.makima)
        voiceIsolation = feature(.ownContent, missing: installed(inventory.voiceIsolationInstalled))
        emotionMoodRibbon = feature(.ownContent, missing: installed(inventory.emotionInstalled))
        voiceprintSync = feature(.ownContent, missing: inventory.hasVoiceprints ? nil : "not_set_up")
        hooksTrigger = feature(.ownContent, missing: inventory.hooksEnabled ? nil : "off")
        ambientTrace = PhoneSyncParityFeature(
            available: inventory.traceEnabled, reason: inventory.traceEnabled ? nil : "off",
            endpoint: AmbientTraceSyncRequest.path)
    }
}

/// The models on this Mac's disk and the switches that go with them. The defaults have none.
struct PhoneSyncParityInventory: Equatable, Sendable {
    /// The engines that can speak without downloading anything first.
    var engines: Set<TTSEngineID> = []
    var fluxInstalled = false
    /// As chosen in Settings: `auto` is resolved where it is used.
    var llm = LocalLLMModelChoice.auto
    var llmInstalled = false
    /// "Local AI Polish" is on.
    var llmEnabled = false
    var voiceIsolationInstalled = false
    var emotionInstalled = false
    var hasVoiceprints = false
    var hooksEnabled = false
    var traceEnabled = false

    /// Looks at the disk, so not for the main thread.
    static func live(config: Config) -> PhoneSyncParityInventory {
        PhoneSyncParityInventory(
            engines: Set(installedEngines()),
            fluxInstalled: LocalImageGenerator.isCached && LocalLLMPaths.mlxBinary() != nil,
            llm: SpeechRewriter.selectedModel, llmInstalled: SpeechRewriter.isModelCachedOnDisk,
            llmEnabled: config.localPolish, voiceIsolationInstalled: MeetingVoiceIsolator.isModelCached,
            emotionInstalled: MeetingEmotionAnalyzer.isModelCached,
            hasVoiceprints: !SpeakerVoiceprintStore.load().isEmpty, hooksEnabled: config.hooksEnabled,
            traceEnabled: config.traceEnabled)
    }

    /// The engines loading would fetch are left out: an iPhone asking to hear a sentence is no
    /// reason for this Mac to start a download.
    static func installedEngines(
        roots: ModelStorageRoots = .live, caramelInstalled: Bool = CaramelNarration.installed,
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> [TTSEngineID] {
        func has(_ path: String) -> Bool {
            let names = try? FileManager.default.contentsOfDirectory(
                atPath: roots.ttsModelsRoot.appendingPathComponent(path).path)
            return names?.contains { !$0.hasPrefix(".") } ?? false
        }
        return PhoneSyncComputeSpeakHandler.engineOrder.filter { engine in
            guard (try? SpeakOptions(engine: engine).checkAvailability(macOSMajorVersion: macOSMajorVersion)) != nil
            else { return false }
            switch engine {
            case .phonon: return has("\(Repo.pocketTts.folderName)/\(PocketTtsSmallModel.phonon31m.repoSubdirectory)")
            case .caramel: return caramelInstalled
            case .kokoro: return has("kokoro-82m-coreml")
            case .neutts: return has(Repo.neuTts.folderName)
            case .supertonic3: return has(Repo.supertonic3.folderName)
            case .chatterboxNano: return has(Repo.chatterboxNano.folderName)
            case .chatterbox: return has(Repo.chatterbox.folderName)
            }
        }
    }
}
