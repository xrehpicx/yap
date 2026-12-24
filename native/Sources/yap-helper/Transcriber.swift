import AVFoundation
import CoreML
import FluidAudio
import Foundation

enum ModelID: String, CaseIterable {
    case fluidPro = "fluid-speech-pro"
    case v2 = "parakeet-v2"
    case v3 = "parakeet-v3"
    case ultra = "parakeet-ultra"
    case unified = "parakeet-unified"
    case unifiedStreaming = "parakeet-unified-streaming"
    case fluidMini = "fluid-speech-mini"
    /// Experimental: NVIDIA Canary-1B-v2 (attention encoder-decoder) with CTC keyword boosting and en ↔ X translation.
    case canary = "canary-1b-v2"
    /// Experimental: Liquid AI LFM3-Audio-2B audio language model. macOS 15+.
    case lfm3 = "lfm3-audio-2b"

    static let fluidProDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/fluid-speech-pro-coreml", isDirectory: true)
    static let fluidMiniDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/fluid-speech-mini-coreml", isDirectory: true)

    /// True when this model transcribes live audio chunks while the hotkey is held,
    /// leaving only the trailing audio to flush at key release.
    var isStreaming: Bool { self == .unifiedStreaming }

    /// Beta model conversions offered for trying out; never the default.
    var isExperimental: Bool { self == .canary || self == .lfm3 }

    /// LFM3-Audio's language model keeps its KV cache in Core ML `MLState`.
    var requiresMacOS15: Bool { self == .lfm3 }

    /// Canary-1B-v2 can translate speech to or from English instead of transcribing it.
    var supportsTranslation: Bool { self == .canary }

    /// Whether the Parakeet CTC 110M keyword spotter can check vocabulary terms for this model
    /// (TDT rescoring, or Canary's `CanaryKeywordBooster`).
    var usesCtcVocabulary: Bool {
        switch self {
        case .unified, .unifiedStreaming, .lfm3: return false
        case .fluidPro, .v2, .v3, .ultra, .fluidMini, .canary: return true
        }
    }

    /// int4 Canary weights need macOS 15; the fp16 build is the macOS 14 fallback.
    static var canaryPrecision: CanaryPrecision {
        if #available(macOS 15.0, *) { return .int4 }
        return .fp16
    }

    static var fluidAudioModelsRoot: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    var displayName: String {
        switch self {
        case .fluidPro: return "Fluid Speech Pro"
        case .v2: return "Parakeet v2"
        case .v3: return "Parakeet v3"
        case .ultra: return "Parakeet Ultra"
        case .unified: return "Parakeet Unified"
        case .unifiedStreaming: return "Parakeet Unified Streaming"
        case .fluidMini: return "Fluid Speech Mini"
        case .canary: return "Canary 1B v2"
        case .lfm3: return "LFM3-Audio 2B"
        }
    }

    var summary: String {
        switch self {
        case .fluidPro: return "25 European languages. #1 open model under 1B (6.06 WER), highest accuracy"
        case .v2: return "English only. Fast and accurate for English"
        case .v3: return "25 European languages"
        case .ultra: return "25 European languages. Post-trained v3, more accurate at the same speed"
        case .unified: return "English only, FastConformer-RNNT with punctuation and capitalization"
        case .unifiedStreaming: return "English only. Streams live while you talk for faster paste at key-up"
        case .fluidMini: return "English only. Compact 253 MB model, fast on Apple Silicon"
        case .canary:
            return "Experimental. NVIDIA Canary-1B-v2: 25 European languages, keyword boosting, --translate-to en ↔ X"
        case .lfm3: return "Experimental. Liquid AI LFM3-Audio-2B audio language model (macOS 15+)"
        }
    }

    var languages: String {
        switch self {
        case .v2, .unified, .unifiedStreaming, .fluidMini: return "English"
        case .fluidPro, .v3, .ultra, .canary: return "25 European languages"
        case .lfm3: return "Multilingual"
        }
    }

    var downloadSize: String {
        switch self {
        case .unifiedStreaming: return "~570 MB"
        case .fluidMini: return "~253 MB"
        case .fluidPro: return "~652 MB"
        case .v2: return "~450 MB"
        case .v3: return "~480 MB"
        case .ultra: return "~630 MB"
        case .unified: return "~600 MB"
        case .canary: return "~573 MB"
        case .lfm3: return "~2.5 GB"
        }
    }

    /// Structured speed, accuracy, and footprint data shown in Settings -> Speed & Accuracy.
    struct SpeedProfile: Equatable {
        /// Primary speed-option label (e.g. "Instant", "Fast & Light", "Most Accurate").
        let title: String
        /// Optional short highlight tag next to the title (e.g. "Live", "Smallest", "25 langs").
        let badge: String?
        /// Typical key-up to paste latency on Apple Silicon.
        let keyUpLatency: String
        /// Clean / accented accuracy numbers from Yap's multi-accent benchmark & Open ASR.
        let accuracySummary: String
        /// Short WER or benchmark highlight shown in the stat strip.
        let benchmarkTag: String
        /// Relative speed rating in 0...1 (higher = faster at key-up).
        let speedScore: Double
        /// Relative accuracy rating in 0...1 (higher = more accurate across accents & noise).
        let accuracyScore: Double
        /// Compact language label ("English" or "25 langs").
        let languageTag: String
        /// Compact download / memory footprint label.
        let sizeTag: String
        /// Plain-English trade-off note.
        let note: String
    }

    /// Primary speed-first choices shown at the top of Settings (fastest -> balanced -> most accurate).
    static let speedPresets: [ModelID] = [.unifiedStreaming, .fluidMini, .fluidPro]

    /// Additional Parakeet models tucked under an expandable "More models" disclosure.
    /// Additional Parakeet models plus experimental engines (badged "Experimental") under "More models".
    static let otherModels: [ModelID] = [.v2, .ultra, .unified, .v3, .canary, .lfm3]

    var speedProfile: SpeedProfile {
        switch self {
        case .unifiedStreaming:
            return SpeedProfile(
                title: "Instant",
                badge: "Live",
                keyUpLatency: "~0.2–18 ms",
                accuracySummary: "99.3% clean · 90% accents",
                benchmarkTag: "14.9% hard WER",
                speedScore: 1.0,
                accuracyScore: 0.84,
                languageTag: "English",
                sizeTag: "570 MB",
                note: "Streams live while you talk with speculative on-device AI polish — ~0.2 ms median at key-up."
            )
        case .fluidMini:
            return SpeedProfile(
                title: "Fast & Light",
                badge: "Smallest",
                keyUpLatency: "~45 ms",
                accuracySummary: "94.2% clean · 92.3% accents",
                benchmarkTag: "13.7% hard WER",
                speedScore: 0.86,
                accuracyScore: 0.91,
                languageTag: "English",
                sizeTag: "253 MB",
                note: "Half the download & RAM with stronger accent accuracy and speculative pre-run on pauses."
            )
        case .fluidPro:
            return SpeedProfile(
                title: "Most Accurate",
                badge: "Default · 25 langs",
                keyUpLatency: "~0–16 ms*",
                accuracySummary: "98.9% clean · 92.5% accents",
                benchmarkTag: "6.06 WER · #1 <1B",
                speedScore: 0.92,
                accuracyScore: 1.0,
                languageTag: "25 langs",
                sizeTag: "652 MB",
                note: "Best accuracy across accents, technical terms & 25 languages — paired with speculative on-device AI polish."
            )
        case .v2:
            return SpeedProfile(
                title: "Parakeet v2",
                badge: "English",
                keyUpLatency: "~45 ms",
                accuracySummary: "98.0% clean",
                benchmarkTag: "2.0% LibriSpeech WER",
                speedScore: 0.85,
                accuracyScore: 0.93,
                languageTag: "English",
                sizeTag: "450 MB",
                note: "Classic English-only Parakeet with strong developer and technical vocabulary."
            )
        case .ultra:
            return SpeedProfile(
                title: "Parakeet Ultra",
                badge: "25 langs",
                keyUpLatency: "~51 ms",
                accuracySummary: "Post-trained v3",
                benchmarkTag: "Multilingual",
                speedScore: 0.78,
                accuracyScore: 0.94,
                languageTag: "25 langs",
                sizeTag: "630 MB",
                note: "Moondream post-trained multilingual Parakeet with higher accuracy at v3 speed."
            )
        case .unified:
            return SpeedProfile(
                title: "Parakeet Unified",
                badge: "Offline",
                keyUpLatency: "~54 ms",
                accuracySummary: "94.3% clean · 93.2% accents",
                benchmarkTag: "14.4% hard WER",
                speedScore: 0.76,
                accuracyScore: 0.90,
                languageTag: "English",
                sizeTag: "600 MB",
                note: "Full-utterance FastConformer-RNNT with built-in punctuation and capitalization."
            )
        case .v3:
            return SpeedProfile(
                title: "Parakeet v3",
                badge: "25 langs",
                keyUpLatency: "~50 ms",
                accuracySummary: "Multilingual base",
                benchmarkTag: "25 European langs",
                speedScore: 0.80,
                accuracyScore: 0.88,
                languageTag: "25 langs",
                sizeTag: "480 MB",
                note: "Original NVIDIA multilingual Parakeet release."
            )
        case .canary:
            return SpeedProfile(
                title: "Canary 1B v2",
                badge: "Experimental",
                keyUpLatency: "Slower",
                accuracySummary: "Not yet benchmarked in Yap",
                benchmarkTag: "Keyword boost · translate",
                speedScore: 0.4,
                accuracyScore: 0.5,
                languageTag: "25 langs",
                sizeTag: "573 MB",
                note: "NVIDIA's encoder-decoder. Screen and vocabulary terms are boosted with CanaryKeywordBooster; "
                    + "can also translate speech to or from English from the CLI."
            )
        case .lfm3:
            return SpeedProfile(
                title: "LFM3-Audio 2B",
                badge: "Experimental",
                keyUpLatency: "Slower",
                accuracySummary: "Not yet benchmarked in Yap",
                benchmarkTag: "2B audio LM",
                speedScore: 0.3,
                accuracyScore: 0.5,
                languageTag: "Multilingual",
                sizeTag: "2.5 GB",
                note: "Liquid AI's audio language model. Needs macOS 15 and a large download; no vocabulary boosting."
            )
        }
    }

    static let fluidProRequiredFiles: [String] = [
        "config.json",
        "parakeet_v3_vocab.json",
        "Preprocessor.mlmodelc/coremldata.bin",
        "Preprocessor.mlmodelc/metadata.json",
        "Preprocessor.mlmodelc/model.mil",
        "Preprocessor.mlmodelc/weights/weight.bin",
        "Encoder.mlmodelc/coremldata.bin",
        "Encoder.mlmodelc/metadata.json",
        "Encoder.mlmodelc/model.mil",
        "Encoder.mlmodelc/weights/weight.bin",
        "Decoder.mlmodelc/coremldata.bin",
        "Decoder.mlmodelc/metadata.json",
        "Decoder.mlmodelc/model.mil",
        "Decoder.mlmodelc/weights/weight.bin",
        "JointDecision.mlmodelc/coremldata.bin",
        "JointDecision.mlmodelc/metadata.json",
        "JointDecision.mlmodelc/model.mil",
        "JointDecision.mlmodelc/weights/weight.bin",
    ]

    var isCached: Bool {
        if self == .canary {
            let dir = Self.fluidAudioModelsRoot.appendingPathComponent(Repo.canary1bV2.folderName, isDirectory: true)
            return CanaryModels.modelsExist(at: dir, precision: Self.canaryPrecision)
        }
        if self == .lfm3 {
            let dir = Self.fluidAudioModelsRoot.appendingPathComponent(Repo.lfm3Audio.folderName, isDirectory: true)
            return ModelNames.LFM3Audio.recognitionModels.allSatisfy {
                FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
            }
        }
        if self == .fluidPro || self == .fluidMini {
            let dir = self == .fluidPro ? Self.fluidProDirectory : Self.fluidMiniDirectory
            return Self.fluidProRequiredFiles.allSatisfy { rel in
                let path = dir.appendingPathComponent(rel).path
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                    let size = attrs[.size] as? NSNumber
                else { return false }
                return size.int64Value > 0
            }
        }
        if let version = tdtVersion {
            return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: version), version: version)
        } else {
            let directory = MLModelConfigurationUtils.defaultModelsDirectory(for: .parakeetUnified)
            let encoderBundle =
                self == .unifiedStreaming
                ? "parakeet_unified_encoder_streaming_70_7_7_int8.mlmodelc/coremldata.bin"
                : "parakeet_unified_encoder_int8.mlmodelc/coremldata.bin"
            let required = [
                encoderBundle,
                "parakeet_unified_decoder.mlmodelc/coremldata.bin",
                "parakeet_unified_joint_decision_single_step.mlmodelc/coremldata.bin",
                "vocab.json",
            ]
            return required.allSatisfy { rel in
                FileManager.default.fileExists(atPath: directory.appendingPathComponent(rel).path)
            }
        }
    }

    fileprivate var tdtVersion: AsrModelVersion? {
        switch self {
        case .fluidPro, .fluidMini, .unified, .unifiedStreaming, .canary, .lfm3: return nil
        case .v2: return .v2
        case .v3: return .v3
        case .ultra: return .ultra
        }
    }
}

enum ComputeUnits: String {
    case ane, gpu

    var coreML: MLComputeUnits {
        switch self {
        case .ane: return .cpuAndNeuralEngine
        case .gpu: return .cpuAndGPU
        }
    }
}

/// Loads one Parakeet model through FluidAudio and keeps it warm for repeated short takes.
actor Transcriber {
    /// Parakeet rejects clips shorter than 300 ms; pad short takes up to this many samples.
    private static let minimumSamples = 16_000

    let model: ModelID
    /// Source language / translation target for Canary, spoken-language hint for LFM3-Audio.
    let options: ASROptions
    private let compute: ComputeUnits
    private var tdt: AsrManager?
    /// Experimental Canary-1B-v2 engine, plus its CTC keyword booster once vocabulary support loads.
    private var canary: CanaryManager?
    /// Its weights, which every language pair shares: a take that is translated only needs
    /// another prompt.
    private var canaryModels: CanaryModels?
    private var canaryBooster: CanaryKeywordBooster?
    /// Experimental LFM3-Audio-2B engine (`LFM3AudioManager`, macOS 15+), held as AnyObject for macOS 14 builds.
    private var lfm3: AnyObject?
    private var unified: UnifiedAsrManager?
    /// Live streaming ASR engine (`parakeet-unified-1120ms` [70, 7, 7]): decodes incrementally
    /// while the hotkey is held so `finishStreaming(generation:)` only flushes the remaining tail.
    private var streaming: StreamingUnifiedAsrManager?
    /// Forkable streaming engine with native Accelerate RNNT so a final flush can be computed
    /// speculatively while the hotkey is still held. Enabled by default; set `YAP_LAB_SPECULATE=0` to disable.
    static let labSpeculate = ProcessInfo.processInfo.environment["YAP_LAB_SPECULATE"] != "0"
    private var lab: LabStream?
    private var streamingGeneration: UInt64 = 0
    private var activeStreamingGeneration: UInt64?
    private let streamResampler = StreamingResampler()
    /// Parakeet CTC 110M, used to check vocabulary terms against the audio.
    private var ctcModels: CtcModels?
    private var ctcTokenizer: CtcTokenizer?
    /// Deduplicates concurrent `loadVocabularySupport()` calls across actor suspension points.
    private var ctcLoadTask: Task<Void, Error>?
    /// Timestamp of the last real inference so `prewarm()` does not waste an ANE pass back-to-back.
    private var lastInferenceAt: Date?

    // On an M4 Max the Neural Engine beat the GPU for every model here: ~4× for Ultra's int8 encoder,
    // ~25% for v2. FluidAudio's own notes found the GPU slightly faster for v3 on an M4 Pro.
    init(model: ModelID, compute: ComputeUnits = .ane, options: ASROptions = ASROptions()) {
        self.model = model
        self.compute = compute
        self.options = options
    }

    /// Downloads the model on first use (a few hundred MB), then loads and warms it.
    func load(progress: (@Sendable (String) -> Void)? = nil) async throws {
        // FluidAudio reports progress even when everything is cached; only relay it for real downloads.
        let cached = model.isCached
        let filter = ProgressFilter()
        let handler: ProgressHandler = { update in
            guard !cached else { return }
            let message: String
            switch update.phase {
            case .listing: message = "preparing download"
            case .downloading: message = "downloading model \(Int(update.fractionCompleted * 100))%"
            case .compiling: message = "optimizing model"
            }
            if filter.isNew(message) { progress?(message) }
        }

        if model == .fluidPro || model == .fluidMini {
            let isPro = model == .fluidPro
            let dir = isPro ? ModelID.fluidProDirectory : ModelID.fluidMiniDirectory
            let repo = isPro ? "FluidVoice-Labs/fluid-speech-pro-coreml" : "FluidVoice-Labs/fluid-speech-mini-coreml"
            if !model.isCached {
                progress?("downloading model 0%")
                try await Self.downloadFluidRepo(repo, to: dir, progress: progress)
            }
            progress?("optimizing model")
            let models = try Self.loadFluidProModels(from: dir, encoderComputeUnits: compute.coreML)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            tdt = manager
        } else if model == .canary {
            let pair = try options.canaryLanguages()
            let models = try await CanaryModels.downloadAndLoad(
                precision: ModelID.canaryPrecision, progressHandler: handler)
            canary = try CanaryManager(models: models, source: pair.source, target: pair.target)
            canaryModels = models
        } else if model == .lfm3 {
            #if arch(arm64)
                guard #available(macOS 15.0, *) else { throw ASROptionsError.requiresMacOS15(model) }
                lfm3 = try await LFM3AudioManager.downloadAndLoad(includeSpeech: false, progressHandler: handler)
            #else
                throw ASROptionsError.requiresAppleSilicon(model)
            #endif
        } else if model == .unifiedStreaming && Self.labSpeculate {
            if !cached {
                // Download the required Parakeet Unified streaming bundles via FluidAudio first.
                let downloader = StreamingUnifiedAsrManager(
                    config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7))
                try await downloader.loadModels(progressHandler: handler)
            }
            progress?("optimizing model")
            let nativeDec = try? NativeRNNT(dir: LabStream.modelDir)
            let engine = try LabStream(
                shape: .init(left: 70, chunk: 7, right: 7),
                loadCoreMLDecoder: nativeDec == nil)
            engine.nativeDec = nativeDec
            engine.append([Float](repeating: 0, count: Transcriber.minimumSamples * 2))
            try engine.process()
            _ = try engine.speculativeFinish()
            _ = try engine.finish()
            engine.reset()
            lab = engine
            return
        } else if model == .unifiedStreaming {
            let manager = StreamingUnifiedAsrManager(
                config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7))
            try await manager.loadModels(progressHandler: handler)
            streaming = manager
            // Warm up Core ML specialization with a 1 s silence stream.
            let silence = Self.makePCMBuffer([Float](repeating: 0, count: Transcriber.minimumSamples))
            try await manager.appendAudio(silence)
            try await manager.processBufferedAudio()
            _ = try? await manager.finish()
            try? await manager.reset()
            return
        } else if let version = model.tdtVersion {
            let models = try await AsrModels.downloadAndLoad(
                version: version, encoderComputeUnits: compute.coreML, progressHandler: handler)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            tdt = manager
        } else {
            let manager = UnifiedAsrManager()
            try await manager.loadModels(progressHandler: handler)
            unified = manager
        }

        // The first prediction pays for Core ML specialization; spend it here, not on a real take.
        _ = try? await transcribe([Float](repeating: 0, count: Transcriber.minimumSamples))
    }

    private static func loadFluidProModels(from dir: URL, encoderComputeUnits: MLComputeUnits) throws -> AsrModels {
        let preConfig = MLModelConfiguration()
        preConfig.computeUnits = .cpuOnly
        let encConfig = MLModelConfiguration()
        encConfig.computeUnits = encoderComputeUnits
        let decConfig = MLModelConfiguration()
        decConfig.computeUnits = .cpuAndNeuralEngine

        let preprocessor = try MLModel(contentsOf: dir.appendingPathComponent("Preprocessor.mlmodelc"), configuration: preConfig)
        let encoder = try MLModel(contentsOf: dir.appendingPathComponent("Encoder.mlmodelc"), configuration: encConfig)
        let decoder = try MLModel(contentsOf: dir.appendingPathComponent("Decoder.mlmodelc"), configuration: decConfig)
        let joint = try MLModel(contentsOf: dir.appendingPathComponent("JointDecision.mlmodelc"), configuration: decConfig)

        let vocabData = try Data(contentsOf: dir.appendingPathComponent("parakeet_v3_vocab.json"))
        let rawVocab = try JSONDecoder().decode([String: String].self, from: vocabData)
        var vocabulary: [Int: String] = [:]
        vocabulary.reserveCapacity(rawVocab.count)
        for (k, v) in rawVocab {
            if let id = Int(k) { vocabulary[id] = v }
        }
        return AsrModels(
            encoder: encoder, preprocessor: preprocessor, decoder: decoder, joint: joint,
            configuration: decConfig, vocabulary: vocabulary, version: .v3)
    }

    private static func downloadFluidRepo(
        _ repo: String, to dir: URL, progress: (@Sendable (String) -> Void)? = nil
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = ModelID.fluidProRequiredFiles
        let base = "https://huggingface.co/\(repo)/resolve/main/"
        let total = max(files.count, 1)
        for (idx, rel) in files.enumerated() {
            let dest = dir.appendingPathComponent(rel)
            if let attrs = try? fm.attributesOfItem(atPath: dest.path),
                let size = attrs[.size] as? NSNumber, size.int64Value > 0
            {
                continue
            }
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let url = URL(string: base + rel) else { continue }
            let (tmp, response) = try await URLSession.shared.download(from: url)
            defer { try? fm.removeItem(at: tmp) }
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                throw NSError(
                    domain: "Yap", code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to download \(rel) (HTTP \(http.statusCode))"])
            }
            let tmpSize = ((try? fm.attributesOfItem(atPath: tmp.path))?[.size] as? NSNumber)?.int64Value ?? 0
            guard tmpSize > 0 else {
                throw NSError(
                    domain: "Yap", code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Downloaded \(rel) was empty"])
            }
            let staged = dest.deletingLastPathComponent()
                .appendingPathComponent(".\(dest.lastPathComponent).tmp-\(UUID().uuidString.prefix(8))")
            try? fm.removeItem(at: staged)
            try fm.moveItem(at: tmp, to: staged)
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: dest)
            }
            let pct = Int(((Double(idx + 1) / Double(total)) * 100).rounded())
            progress?("downloading model \(pct)%")
        }
    }

    /// Runs a throwaway inference when the Neural Engine has been idle long enough to clock down.
    /// Skips back-to-back calls so a real take never queues behind a throwaway pass.
    func prewarm() async {
        guard tdt != nil || unified != nil else { return }
        if let lastInferenceAt, Date().timeIntervalSince(lastInferenceAt) < 5.0 { return }
        _ = try? await transcribe([Float](repeating: 0, count: Transcriber.minimumSamples))
    }

    // MARK: - Live Streaming ASR

    var supportsStreaming: Bool { streaming != nil || lab != nil }

    func beginStreaming(generation: UInt64) async -> Bool {
        guard streaming != nil || lab != nil, generation >= streamingGeneration else { return false }
        streamingGeneration = generation
        activeStreamingGeneration = generation
        streamResampler.reset()
        lab?.reset()
        try? await streaming?.reset()
        return activeStreamingGeneration == generation
    }

    func feedStreamingAudio(_ mono: [Float], sampleRate: Double, generation: UInt64) async {
        guard activeStreamingGeneration == generation, !mono.isEmpty else { return }
        let samples16k = streamResampler.process(mono, sampleRate: sampleRate)
        guard !samples16k.isEmpty else { return }
        if let lab {
            lab.append(samples16k)
            do { try lab.process() } catch { Log.info("lab streaming error: \(error.localizedDescription)") }
            return
        }
        guard let streaming else { return }
        do {
            try await streaming.appendAudio(Self.makePCMBuffer(samples16k))
            guard activeStreamingGeneration == generation else { return }
            try await streaming.processBufferedAudio()
        } catch {
            Log.info("streaming chunk error: \(error.localizedDescription)")
        }
    }

    /// R&D: the transcript `finishStreaming` would return if the take ended now (+silence),
    /// without disturbing the live stream.
    func speculate(generation: UInt64) -> String? {
        guard !Task.isCancelled, activeStreamingGeneration == generation, let lab else { return nil }
        return (try? lab.speculativeFinish())?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Committed live transcript decoded so far (O(1), zero inference), used to warm the local
    /// LLM's draft hint while the user is still speaking long utterances.
    func committedStreamingText(generation: UInt64) -> String? {
        guard activeStreamingGeneration == generation, let lab else { return nil }
        return lab.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func finishStreaming(generation: UInt64) async throws -> Transcript {
        if let lab {
            guard activeStreamingGeneration == generation else { throw CancellationError() }
            let tail = streamResampler.flush()
            if !tail.isEmpty { lab.append(tail) }
            let text = try lab.finish().trimmingCharacters(in: .whitespacesAndNewlines)
            activeStreamingGeneration = nil
            lastInferenceAt = Date()
            return Transcript(text: text)
        }
        guard let streaming else { throw ASRError.notInitialized }
        guard activeStreamingGeneration == generation else { throw CancellationError() }
        // Drain any remaining polyphase filter tail from the continuous take resampler.
        let resamplerTail = streamResampler.flush()
        if !resamplerTail.isEmpty {
            try? await streaming.appendAudio(Self.makePCMBuffer(resamplerTail))
        }
        // Append a 160 ms trailing silence pad so terminal punctuation settles cleanly.
        let pad = Self.makePCMBuffer([Float](repeating: 0, count: 2_560))
        try? await streaming.appendAudio(pad)
        try? await streaming.processBufferedAudio()
        guard activeStreamingGeneration == generation else { throw CancellationError() }
        let text = try await streaming.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        activeStreamingGeneration = nil
        lastInferenceAt = Date()
        return Transcript(text: text)
    }

    func cancelStreaming(generation: UInt64) async {
        guard generation >= streamingGeneration else { return }
        streamingGeneration = generation
        if activeStreamingGeneration == generation || activeStreamingGeneration != nil {
            activeStreamingGeneration = nil
        }
        streamResampler.reset()
        lab?.reset()
        if let streaming { try? await streaming.reset() }
    }

    private static func makePCMBuffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count))!
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                buf.floatChannelData![0].update(from: base, count: samples.count)
            }
        }
        return buf
    }

    // MARK: - Vocabulary

    var supportsVocabulary: Bool { model.usesCtcVocabulary && ctcModels != nil }

    /// Loads the small CTC model that vocabulary boosting needs (106 MB, downloaded once).
    func loadVocabularySupport() async throws {
        guard model.usesCtcVocabulary else { return }
        guard ctcModels == nil else { return }
        if let existing = ctcLoadTask {
            try await existing.value
            return
        }
        let task = Task<Void, Error> {
            let models = try await CtcModels.downloadAndLoad()
            let tokenizer = try await CtcTokenizer.load(from: CtcModels.defaultCacheDirectory(for: models.variant))
            self.finishLoadingVocabulary(models: models, tokenizer: tokenizer)
        }
        ctcLoadTask = task
        do {
            try await task.value
            ctcLoadTask = nil
        } catch {
            ctcLoadTask = nil
            throw error
        }
    }

    private func finishLoadingVocabulary(models: CtcModels, tokenizer: CtcTokenizer) {
        ctcTokenizer = tokenizer
        ctcModels = models
        if model == .canary {
            canaryBooster = CanaryKeywordBooster(
                spotter: CtcKeywordSpotter(models: models, blankId: models.vocabulary.count), tokenizer: tokenizer)
        }
    }

    /// Prepares words to listen for, such as names and terms on screen. Takes 10–20 ms, so
    /// call it while the user is still talking.
    func prepareVocabulary(_ terms: [String]) async -> VocabularyPlan? {
        await prepareVocabulary(specs: terms.map { VocabTermSpec(text: $0) })
    }

    /// Prepares vocabulary with per-term aliases. Learned Class A terms carry their misheard spelling as an
    /// exact alias; learned Class B terms (`contextOnly`) are canonical only, so FluidAudio's close-spelling
    /// alias boost can never hijack an everyday word, and are kept even when the term itself is everyday ("prod").
    func prepareVocabulary(specs: [VocabTermSpec], classBTriggers: [String: [String]] = [:]) async -> VocabularyPlan? {
        guard let ctcModels, let ctcTokenizer, !specs.isEmpty else { return nil }
        var seen = Set<String>()
        var exactAliases: [String: String] = [:]
        var contextOnly = Set<String>()
        var plain = Set<String>()
        var terms: [CustomVocabularyTerm] = []
        for spec in specs {
            let key = spec.text.lowercased()
            if spec.contextOnly { contextOnly.insert(key) } else { plain.insert(key) }
            for alias in spec.aliases where !spec.contextOnly { exactAliases[alias.lowercased()] = spec.text }
            guard seen.insert(key).inserted else { continue }
            let ids = ctcTokenizer.encode(spec.text)
            guard !ids.isEmpty else { continue }
            let aliases = spec.contextOnly ? [] : spec.aliases
            terms.append(
                CustomVocabularyTerm(
                    text: spec.text, aliases: aliases.isEmpty ? nil : aliases, ctcTokenIds: ids,
                    minSimilarity: spec.minSimilarity))
        }
        let context = CustomVocabularyContext(terms: terms)
        guard !context.terms.isEmpty else { return nil }
        let spotter = CtcKeywordSpotter(models: ctcModels, blankId: ctcModels.vocabulary.count)
        guard
            let rescorer = try? await VocabularyRescorer.create(
                spotter: spotter, vocabulary: context, config: .default,
                ctcModelDirectory: CtcModels.defaultCacheDirectory(for: ctcModels.variant))
        else { return nil }
        return VocabularyPlan(
            terms: context.terms.map(\.text), context: context, spotter: spotter, rescorer: rescorer,
            sizeConfig: ContextBiasingConstants.rescorerConfig(forVocabSize: context.terms.count),
            exactAliases: exactAliases, classBTriggers: classBTriggers,
            classBOnly: contextOnly.subtracting(plain))
    }

    // MARK: - Transcription

    /// The last take's audio check, which keeps running after a take that did not need it.
    private var audioCheck: Task<Void, Never>?

    /// Waits for work left over from the last take. Dictation never calls this, since takes are
    /// seconds apart; measuring many takes back to back does, so each one starts on an idle machine.
    func settle() async {
        await audioCheck?.value
        audioCheck = nil
    }

    struct Transcript: Sendable {
        var text: String
        /// Only requested by the command listener. TDT can extend the last
        /// token through trailing silence, so retain just the onset.
        var singleWordStart: TimeInterval?
        /// Words replaced by vocabulary terms.
        var fixes = 0
        /// Whether the transcript looked like it missed a term, so the audio check was waited for.
        var checkedVocabulary = false
        /// Raw CTC margin (vocabulary score − original score, before any context-biasing boost) for learned
        /// Class B candidates, keyed by `LearnedRules.acousticKey(heard:intended:)`.
        var acoustic: [String: Float] = [:]
        /// The model translated what it heard: `text` is not what was said.
        var isTranslated = false
        /// Terms `CanaryKeywordBooster` injected into a Canary transcript.
        var boostedTerms: [String] = []
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await transcribe(samples, plan: nil).text
    }

    /// The model that is loaded takes dictation as it is spoken, and can read nothing else.
    var isStreamingOnly: Bool { streaming != nil && lab == nil }

    /// Plain ASR with word times (seconds from the start of `samples`), for Quick Catch-Up's
    /// live tail. Models without token timings return the text and no words. Nil when a
    /// streaming take holds the recognizer, or could take it over halfway through this call.
    func transcribeWithWordTimes(_ samples: [Float]) async throws -> QuickRecapLiveASRResult? {
        guard activeStreamingGeneration == nil, streaming == nil || lab != nil else { return nil }
        guard let tdt else {
            return QuickRecapLiveASRResult(text: try await transcribe(samples, plan: nil).text)
        }
        try Task.checkCancellation()
        let duration = Double(samples.count) / 16_000
        var padded = samples
        if padded.count < Transcriber.minimumSamples {
            padded.append(contentsOf: [Float](repeating: 0, count: Transcriber.minimumSamples - padded.count))
        }
        var state = TdtDecoderState.make(decoderLayers: await tdt.decoderLayerCount)
        let result = try await tdt.transcribe(padded, decoderState: &state)
        try Task.checkCancellation()
        lastInferenceAt = Date()
        let words = buildWordTimings(from: result.tokenTimings ?? []).compactMap { timing -> QuickRecapLiveASRWord? in
            let text = timing.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let start = min(duration, max(0, timing.startTime))
            return QuickRecapLiveASRWord(text: text, start: start, end: min(duration, max(start, timing.endTime)))
        }
        return QuickRecapLiveASRResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), words: words)
    }

    /// A take on this Mac holds the recognizer, or could take it over halfway through.
    struct BusyWithLiveTake: Error {}

    /// `transcribe` for audio that is not a take on this Mac (a paired iPhone's). A streaming
    /// model keeps one decoder for the take in progress, and transcribing anything else would
    /// reset it, so this throws `BusyWithLiveTake` instead. The check and the start of the
    /// work happen in one turn of the actor, so a take cannot begin in between.
    func transcribeDetached(_ samples: [Float], plan: VocabularyPlan?, names: IsolatedName? = nil) async throws -> Transcript {
        guard activeStreamingGeneration == nil, streaming == nil || lab != nil else { throw BusyWithLiveTake() }
        return try await transcribe(samples, plan: plan, names: names)
    }

    /// Transcribes 16 kHz mono audio. With a vocabulary plan, words that look like a misheard
    /// term are checked against the audio and replaced when it agrees.
    ///
    /// `takeOptions` are this take's languages, in the place of the model's own `options`.
    func transcribe(
        _ samples: [Float], plan: VocabularyPlan?, names: IsolatedName? = nil, locateWord: Bool = false,
        takeOptions: ASROptions? = nil
    ) async throws -> Transcript {
        let options = takeOptions ?? self.options
        try Task.checkCancellation()
        let originalCount = samples.count
        var samples = samples
        if samples.count < Transcriber.minimumSamples {
            samples.append(contentsOf: [Float](repeating: 0, count: Transcriber.minimumSamples - samples.count))
        }

        var transcript = Transcript(text: "")
        if let tdt {
            var state = TdtDecoderState.make(decoderLayers: await tdt.decoderLayerCount)
            let result = try await tdt.transcribe(samples, decoderState: &state)
            try Task.checkCancellation()
            lastInferenceAt = Date()
            transcript.text = result.text
            if locateWord, plan == nil, names == nil, let tokens = result.tokenTimings {
                let words = buildWordTimings(from: tokens).filter { $0.word.contains(where: { $0.isLetter || $0.isNumber }) }
                if words.count == 1, let word = words.first, word.startTime >= 0, word.startTime < word.endTime,
                   word.endTime <= Double(originalCount) / 16000,
                   word.word.trimmingCharacters(in: .punctuationCharacters).lowercased() ==
                       result.text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased() {
                    transcript.singleWordStart = word.startTime
                }
            }

            if model == .fluidPro, originalCount <= 32_000, let names,
               let candidate = names.candidate(for: result.text),
               let audio = IsolatedName.retryAudio(Array(samples.prefix(originalCount))) {
                var retryState = TdtDecoderState.make(decoderLayers: await tdt.decoderLayerCount)
                let padded = audio + [Float](repeating: 0, count: max(0, Self.minimumSamples - audio.count))
                let retry = try? await tdt.transcribe(padded, decoderState: &retryState)
                try Task.checkCancellation()
                if let retry, let resolved = names.confirmed(candidate, original: result.text, retry: retry.text) {
                    transcript.text = resolved
                    transcript.fixes = 1
                    transcript.checkedVocabulary = true
                    return transcript
                }
            }

            // Run CTC 110M keyword spotting lazily ONLY when the transcript actually contains a
            // near-miss to a screen/vocabulary term, avoiding wasted ANE inference on ~95% of takes.
            if let plan, let timings = result.tokenTimings,
                !Vocabulary.nearMisses(
                    in: result.text, terms: plan.terms, aliases: plan.exactAliases,
                    classBTriggers: plan.classBTriggers
                ).isEmpty
            {
                transcript.checkedVocabulary = true
                if let spot = try? await plan.spotter.spotKeywordsWithLogProbs(
                    audioSamples: samples, customVocabulary: plan.context),
                    !spot.logProbs.isEmpty
                {
                    let output = plan.rescorer.ctcTokenRescore(
                        transcript: result.text, tokenTimings: timings, logProbs: spot.logProbs,
                        frameDuration: spot.frameDuration, cbw: plan.sizeConfig.cbw, marginSeconds: 0.5,
                        minSimilarity: max(plan.sizeConfig.minSimilarity, plan.context.minSimilarity))
                    // Apply the suggestions ourselves: only those that pass Yap's stricter rules,
                    // and on the original text, which keeps its punctuation.
                    // The rescorer copies the heard word's capitalisation ("Shadcn"); use the
                    // spelling from the screen instead ("shadcn").
                    let suggestions = output.replacements.compactMap { result -> (heard: String, term: String)? in
                        guard result.shouldReplace, let word = result.replacementWord else { return nil }
                        let canonical = plan.terms.first { $0.lowercased() == word.lowercased() } ?? word
                        return (result.originalWord, canonical)
                    }
                    let applied = Vocabulary.apply(
                        suggestions, to: result.text, aliases: plan.exactAliases, blocked: plan.classBOnly)
                    transcript.text = applied.text
                    transcript.fixes = applied.count
                    if !plan.classBTriggers.isEmpty {
                        transcript.acoustic = Self.classBEvidence(
                            plan: plan, transcript: result.text, timings: timings, logProbs: spot.logProbs,
                            frameDuration: spot.frameDuration)
                    }
                }
            }
        } else if let canary {
            let raw: String
            if options.isTranslating, let canaryModels {
                let pair = try options.canaryLanguages()
                let manager = options == self.options
                    ? canary
                    : try CanaryManager(models: canaryModels, source: pair.source, target: pair.target)
                let listener = try CanaryManager(models: canaryModels, source: pair.source, target: pair.source)
                let audio = samples
                let output = try await DirectSpeechTranslation.run(
                    TranslationAudioWindows.split(audio),
                    while: DictationTranslator.isMacOpen,
                    translate: { try await manager.transcribe(audio: Array(audio[$0])) },
                    transcribe: { try await listener.transcribe(audio: Array(audio[$0])) })
                raw = output.text
                transcript.isTranslated = output.isTranslated
            } else if options != self.options, let canaryModels {
                let pair = try options.canaryLanguages()
                let manager = try CanaryManager(models: canaryModels, source: pair.source, target: pair.target)
                raw = try await manager.transcribe(audio: samples)
            } else if self.options.isTranslating {
                guard DictationTranslator.isMacOpen() else { throw CancellationError() }
                let translated = try await canary.transcribe(audio: samples)
                guard DictationTranslator.isMacOpen() else { throw CancellationError() }
                raw = translated
                transcript.isTranslated = true
            } else {
                raw = try await canary.transcribe(audio: samples)
            }
            lastInferenceAt = Date()
            transcript.text = raw
            // Boosting source-language terms into a translation would corrupt it, so only when transcribing.
            if let plan, let canaryBooster, !transcript.isTranslated {
                let context = Self.canaryBoostContext(plan.context, excluding: plan.classBOnly)
                if !context.terms.isEmpty {
                    transcript.checkedVocabulary = true
                    if let boosted = try? await canaryBooster.boost(
                        transcript: raw, audioSamples: samples, vocabulary: context)
                    {
                        transcript.text = boosted.text
                        transcript.fixes = boosted.applied.count
                        transcript.boostedTerms = boosted.applied
                    }
                }
            }
        } else if let lfm3 {
            #if arch(arm64)
                guard #available(macOS 15.0, *), let manager = lfm3 as? LFM3AudioManager else {
                    throw ASRError.notInitialized
                }
                transcript.text = try await manager.transcribe(samples, language: options.lfm3LanguageName).text
                lastInferenceAt = Date()
            #else
                throw ASRError.notInitialized
            #endif
        } else if let unified {
            transcript.text = try await unified.transcribe(samples)
            lastInferenceAt = Date()
        } else if let lab {
            lab.reset()
            lab.append(samples)
            try lab.process()
            transcript.text = try lab.finish()
            lastInferenceAt = Date()
        } else if let streaming {
            try await streaming.reset()
            try await streaming.appendAudio(Self.makePCMBuffer(samples))
            try await streaming.processBufferedAudio()
            transcript.text = try await streaming.finish()
            lastInferenceAt = Date()
        } else {
            throw ASRError.notInitialized
        }
        transcript.text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return transcript
    }
}

extension Transcriber {
    /// The vocabulary `CanaryKeywordBooster` may inject into a Canary transcript: the take's prepared terms
    /// (screen context, user vocabulary, learned Class A spellings with their aliases and CTC token ids), minus
    /// learned Class B terms, which are context-only and must never be force-inserted.
    static func canaryBoostContext(
        _ context: CustomVocabularyContext, excluding blocked: Set<String>
    ) -> CustomVocabularyContext {
        let terms = context.terms.filter { !blocked.contains($0.textLowercased) }
        return CustomVocabularyContext(
            terms: terms, alpha: context.alpha, minCtcScore: context.minCtcScore,
            minSimilarity: context.minSimilarity, minCombinedConfidence: context.minCombinedConfidence,
            minTermLength: context.minTermLength)
    }

    /// Raw acoustic support for learned Class B candidates, read from FluidAudio's evidence API rather than
    /// its rewritten transcript, so no blind context-biasing boost is involved. Only evaluated when the
    /// transcript holds a learned Class B trigger word.
    static func classBEvidence(
        plan: VocabularyPlan, transcript: String, timings: [TokenTiming], logProbs: [[Float]], frameDuration: Double
    ) -> [String: Float] {
        let lowered = transcript.lowercased()
        guard plan.classBTriggers.keys.contains(where: { EditDiff.count(of: $0, in: lowered) > 0 }) else { return [:] }
        let evidence = plan.rescorer.ctcTokenEvaluateCandidates(
            transcript: transcript, tokenTimings: timings, logProbs: logProbs, frameDuration: frameDuration,
            cbw: plan.sizeConfig.cbw, marginSeconds: 0.5,
            minSimilarity: max(plan.sizeConfig.minSimilarity, plan.context.minSimilarity))
        var margins: [String: Float] = [:]
        let keys = evidence.baseWords.map { EditDiff.matchKey($0.trimmingCharacters(in: .punctuationCharacters)) }
        var counts: [String: Int] = [:]
        let ordinals = keys.map { key in
            let ordinal = counts[key, default: 0]
            counts[key] = ordinal + 1
            return ordinal
        }
        for candidate in evidence.candidates {
            guard let vocab = candidate.rawVocabularyCTCScore, let original = candidate.rawOriginalCTCScore,
                  (vocab - original).isFinite else { continue }
            let heard = EditDiff.tokens(in: candidate.basePhrase).map(\.key).joined(separator: " ")
            guard plan.classBTriggers[heard]?.contains(where: {
                $0.lowercased() == candidate.canonicalTerm.lowercased()
            }) == true else { continue }
            let key: String
            if !heard.contains(" ") {
                // Use the ASR word range, never the strongest score from another occurrence.
                let index = candidate.wordRange.lowerBound
                guard candidate.wordRange.count == 1, keys.indices.contains(index), keys[index] == heard,
                      let count = counts[heard] else { continue }
                key = LearnedRules.acousticKey(heard: heard, intended: candidate.canonicalTerm,
                                               occurrence: ordinals[index], count: count)
            } else {
                guard EditDiff.count(of: heard, in: lowered) == 1 else { continue }
                key = LearnedRules.acousticKey(heard: heard, intended: candidate.canonicalTerm)
            }
            margins[key] = max(margins[key] ?? -.infinity, vocab - original)
        }
        return margins
    }
}

enum ASROptionsError: LocalizedError, Equatable {
    case missingValue(String)
    case unknownLanguage(String, ModelID)
    case translationNeedsCanary(ModelID)
    case unsupportedTranslation(source: String, target: String)
    case languageNotSupported(ModelID)
    case requiresMacOS15(ModelID)
    case requiresAppleSilicon(ModelID)

    var errorDescription: String? {
        switch self {
        case .missingValue(let flag):
            return "\(flag) needs a value"
        case .unknownLanguage(let code, let model):
            let known = model == .canary ? CanaryLanguage.allCases.map(\.rawValue).sorted().joined(separator: ", ") : "ISO 639-1 codes or auto"
            return "\(model.rawValue) does not know language \"\(code)\". Available: \(known)"
        case .translationNeedsCanary(let model):
            return "--translate-to needs --model canary-1b-v2 (\(model.rawValue) only transcribes)"
        case .unsupportedTranslation(let source, let target):
            return "canary-1b-v2 translates to or from English only; \(source) → \(target) is not supported"
        case .languageNotSupported(let model):
            return "--lang applies to canary-1b-v2 and lfm3-audio-2b; \(model.rawValue) detects the language itself"
        case .requiresMacOS15(let model):
            return "\(model.displayName) needs macOS 15 or later. fluid-speech-pro works on macOS 14."
        case .requiresAppleSilicon(let model):
            return "\(model.displayName) needs an Apple Silicon Mac"
        }
    }
}

/// Per-engine transcription options for the experimental engines (`--lang`, `--translate-to`).
struct ASROptions: Equatable, Sendable {
    /// ISO 639-1 code of the spoken language. Canary defaults to English; LFM3-Audio uses "auto" to infer.
    var language: String?
    /// Canary only: translate the speech into this ISO 639-1 language (en ↔ X).
    var translateTo: String?

    var isTranslating: Bool {
        guard let translateTo else { return false }
        return translateTo != (language ?? "en")
    }

    /// Reads `--lang` / `--translate-to` from transcribe arguments and checks them against `model`.
    static func parse(_ arguments: [String], model: ModelID) throws -> ASROptions {
        func flag(_ names: [String]) throws -> String? {
            guard let index = arguments.firstIndex(where: { names.contains($0) }) else { return nil }
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else {
                throw ASROptionsError.missingValue(arguments[index])
            }
            return arguments[index + 1].trimmingCharacters(in: .whitespaces).lowercased()
        }
        let options = ASROptions(
            language: try flag(["--lang", "--language"]), translateTo: try flag(["--translate-to", "--translate"]))
        try options.validate(for: model)
        return options
    }

    func validate(for model: ModelID) throws {
        if translateTo != nil, !model.supportsTranslation { throw ASROptionsError.translationNeedsCanary(model) }
        switch model {
        case .canary:
            _ = try canaryLanguages()
        case .lfm3:
            if let language, language != "auto", lfm3LanguageName == nil {
                throw ASROptionsError.unknownLanguage(language, model)
            }
        default:
            if language != nil { throw ASROptionsError.languageNotSupported(model) }
        }
    }

    /// Canary's source/target pair. Same language transcribes; English ↔ X translates.
    func canaryLanguages() throws -> (source: CanaryLanguage, target: CanaryLanguage) {
        let sourceCode = language ?? "en"
        guard let source = CanaryLanguage(rawValue: sourceCode) else {
            throw ASROptionsError.unknownLanguage(sourceCode, .canary)
        }
        let targetCode = translateTo ?? sourceCode
        guard let target = CanaryLanguage(rawValue: targetCode) else {
            throw ASROptionsError.unknownLanguage(targetCode, .canary)
        }
        if source != target && source != .english && target != .english {
            throw ASROptionsError.unsupportedTranslation(source: sourceCode, target: targetCode)
        }
        return (source, target)
    }

    /// LFM3-Audio takes the English name of the spoken language ("French"), or nil to infer it.
    /// Defaults to English, matching FluidAudio.
    var lfm3LanguageName: String? {
        guard let language else { return "English" }
        if language == "auto" { return nil }
        guard language.count == 2 || language.count == 3,
            let name = Locale(identifier: "en_US").localizedString(forLanguageCode: language),
            name.lowercased() != language
        else { return nil }
        return name
    }
}

/// One vocabulary term for the acoustic check.
struct VocabTermSpec: Sendable, Equatable {
    var text: String
    /// Exact alternative spellings (learned Class A misspellings). Never set for everyday words.
    var aliases: [String] = []
    /// Per-term string-similarity floor for FluidAudio candidate discovery.
    var minSimilarity: Float? = nil
    /// A learned Class B term: canonical only, and never applied by the rescorer itself.
    var contextOnly = false
}

/// Drops repeats so callers only hear about progress that changed.
private final class ProgressFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ""

    func isNew(_ message: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard message != last else { return false }
        last = message
        return true
    }
}

/// Words to listen for during one take, prepared while the user talks.
struct VocabularyPlan: Sendable {
    let terms: [String]
    let context: CustomVocabularyContext
    let spotter: CtcKeywordSpotter
    let rescorer: VocabularyRescorer
    let sizeConfig: ContextBiasingConstants.VocabSizeConfig
    /// Learned Class A aliases: heard (lowercased) → term.
    var exactAliases: [String: String] = [:]
    /// Learned Class B trigger words: heard (lowercased) → terms.
    var classBTriggers: [String: [String]] = [:]
    /// Lowercased terms present only because of learned Class B entries.
    var classBOnly: Set<String> = []
}

/// What was read from the screen for one take.
struct ScreenVocabulary: Sendable {
    /// Unusual words, checked against the audio when the transcript has a near miss.
    var terms: [String]
    /// Explicit user-configured vocabulary/dictionary entries (exempt from screen-noise compound guards).
    var alwaysTerms: Set<String>
    /// Cached personal terms (macOS LocalDictionary, Text Replacements, recurring history) passed to
    /// `Vocabulary.snap` even when a dense screen fills the 100-term CTC vocabulary budget.
    var personalTerms: [String]
    /// Terms and phrases strictly visible on screen right now (excludes static `always` vocabulary).
    var visibleTerms: Set<String>
    var visiblePhrases: Vocabulary.PhraseIndex
    /// Keys such as RE-727, matched by their letters and digits.
    var identifiers: [String]
    /// Every short phrase on screen by sound, so "Yeah, plugs" can become "yap logs".
    var phrases: Vocabulary.PhraseIndex
    /// File paths and code filenames visible on screen (`Tests/yap-helper-tests/FormatterTests.swift`).
    var filePaths: [String]
    /// Code tokens/commands that appeared inside backticks on screen.
    var codeTokens: Set<String>
    /// Whether the active app renders/expects Markdown inline code backticks.
    var supportsInlineCode: Bool
    var plan: VocabularyPlan?
    /// Names in the repository of the document in front, for `Dictation.process`.
    var workspace: CodeWorkspaceGrounding?

    /// `texts` is what is on screen; `always` are the words the user always wants listened for;
    /// `personal` fills remaining slots under `Vocabulary.maxTerms` and always feeds `Vocabulary.snap`.
    init(
        texts: [String],
        always: [String],
        personal: [String] = [],
        supportsInlineCode: Bool = false,
        bundleIdentifier: String? = nil
    ) {
        terms = Vocabulary.terms(
            in: texts, always: always, personal: personal, bundleIdentifier: bundleIdentifier)
        alwaysTerms = Set(always.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        personalTerms = personal
        var visible = Set(Vocabulary.terms(in: texts, always: [], includeBuiltIn: false).map { $0.lowercased() })
        for chunk in texts {
            for token in EditDiff.tokens(in: chunk) where token.key.count >= 2 {
                visible.insert(token.key)
            }
        }
        visibleTerms = visible
        visiblePhrases = Vocabulary.phraseIndex(from: texts)
        identifiers = Vocabulary.identifiers(in: texts)
        phrases = Vocabulary.phraseIndex(from: texts + always)
        filePaths = Vocabulary.filePaths(in: texts)
        codeTokens = Vocabulary.codeTokens(in: texts)
        self.supportsInlineCode = supportsInlineCode
    }
}

/// What learned rules and local polish did to one take, so the edit observer can tell reverts from fixes.
struct DictationTrace: Sendable, Equatable {
    /// The text before local AI polish rewrote it (nil when polish did not run).
    var rawBeforePolish: String?
    /// Whether polish returned something other than what it was given. Polish that is switched on but
    /// declines, times out or is turned down by its validator leaves this false.
    var polishChanged = false
    var learned = LearnedOutcome(text: "")

    /// `rawBeforePolish` for the history entry: only when polish changed the text.
    var polishedFrom: String? { polishChanged ? rawBeforePolish : nil }

    static let none = DictationTrace()
}

/// The text steps every take goes through after the model, shared by the app and the CLI so
/// that what is measured is what is pasted.
enum Dictation {
    struct Output: Sendable, Equatable {
        var text: String
        var trace = DictationTrace.none
    }

    static func text(
        from transcript: String, format: Bool, useFDT: Bool = true, screen: ScreenVocabulary?,
        inlineCode: Bool? = nil, learned: LearnedRules? = nil, bundleIdentifier: String? = nil,
        acoustic: [String: Float] = [:], itn: Bool = false
    ) -> String {
        process(
            from: transcript, format: format, useFDT: useFDT, screen: screen, inlineCode: inlineCode,
            learned: learned, bundleIdentifier: bundleIdentifier, acoustic: acoustic, itn: itn
        ).text
    }

    /// Deterministic steps plus learned rules. Learned rules run after `snap` and before `soundAlike`.
    /// `options` turns groups of passes off for a paired iPhone whose own switches are off:
    /// the neural tagger deletes fillers and the cross-encoder drops abandoned sentences, so
    /// each runs only while its switch is on. Dictation on this Mac always passes `.all`.
    static func process(
        from transcript: String, format: Bool, useFDT: Bool = true, screen: ScreenVocabulary?,
        inlineCode: Bool? = nil, learned: LearnedRules? = nil, bundleIdentifier: String? = nil,
        acoustic: [String: Float] = [:], itn: Bool = false, options: Formatter.Options = .all
    ) -> (text: String, learned: LearnedOutcome) {
        var text = transcript
        if format {
            // 0) Trailed-off hums and words started twice, by rule, so they are gone even when the
            //    polish model never gets its turn.
            if options.removeFillers { text = HesitationCleaner.clean(text) }
            // 1) Deterministic restarts/stutters/commands/lists first so exact phrase repeats
            //    ("The web UI, the web UI", "what files the what files") collapse cleanly.
            text = Formatter.format(text, options: options)
            if options.cleanRestarts {
                // "meet at 3 wait no 4", from a recognizer that wrote no punctuation at all.
                let repaired = Formatter.repairUnpunctuatedCorrections(text)
                if repaired != text { text = Formatter.tidy(repaired, capitalize: options.capitalizeSentences) }
            }
            // 2) Neural 65M joint tagger removes nuanced fillers & adds paragraphs, missing periods, and quotes.
            // Both neural passes delete words without rejoining what is left, so a deletion between two
            // articles ("The reaction, I mean, the re rendering") must not leave "The the".
            if useFDT && options.removeFillers && DisfluencyCleaner.shared.isAvailable {
                let before = text
                text = DisfluencyCleaner.shared.clean(text)
                text = Formatter.collapseSpliceDuplicates(text, original: before)
                text = Formatter.tidy(text, capitalize: options.capitalizeSentences)
            }
            // 3) Dedicated 22M cross-encoder drops uncued sentence-level self-corrections (0 ms on 1-sentence takes).
            if useFDT && options.cleanRestarts && SentenceRepairer.shared.isAvailable {
                let before = text
                text = SentenceRepairer.shared.repair(text)
                text = Formatter.collapseSpliceDuplicates(text, original: before)
                text = Formatter.tidy(text, capitalize: options.capitalizeSentences)
            }
            text = Vocabulary.unifyWithinNote(text)
            // 4) Inverse text normalization ("five dollars and fifty cents" → "$5.50"): a native FST
            //    pass (~0.1 ms, skipped outright when no number/date/currency word is present) that
            //    masks code identifiers, file names, and URLs so they come through untouched.
            if itn {
                text = InverseTextNormalization.apply(text)
            }
        }
        if let screen {
            text = Vocabulary.snapPaths(text, to: screen.filePaths)
            text = Vocabulary.snap(
                text,
                to: screen.identifiers + screen.terms + screen.personalTerms,
                always: screen.alwaysTerms)
        }
        var outcome = LearnedOutcome(text: text)
        if let learned, !learned.isEmpty {
            outcome = learned.apply(to: text, screen: screen, bundleID: bundleIdentifier, acoustic: acoustic)
            text = outcome.text
        }
        if let screen {
            text = Vocabulary.soundAlike(text, phrases: screen.phrases)
            // "phone sync server" is `PhoneSyncServer` where that is a name in the open repository.
            if let workspace = screen.workspace { text = workspace.ground(text) }
        }
        if format, (inlineCode ?? screen?.supportsInlineCode ?? false) {
            text = Formatter.formatInlineCode(text, screenCodeTokens: screen?.codeTokens ?? [])
        }
        outcome.text = text
        return (text, outcome)
    }

    /// Full async dictation post-processing pipeline: deterministic formatting + vocabulary snapping,
    /// optionally followed by guarded local LLM formatting & polishing (`DictationRewriter`).
    static func finalize(
        from transcript: String, format: Bool, localPolish: Bool = false, useFDT: Bool = true,
        screen: ScreenVocabulary?, bundleIdentifier: String? = nil, inlineCode: Bool? = nil,
        learned: LearnedRules? = nil, acoustic: [String: Float] = [:], itn: Bool = false,
        voiceCommands: [VoiceCommandRule] = []
    ) async -> String {
        await finalizeDetailed(
            from: transcript, format: format, localPolish: localPolish, useFDT: useFDT, screen: screen,
            bundleIdentifier: bundleIdentifier, inlineCode: inlineCode, learned: learned, acoustic: acoustic,
            itn: itn, voiceCommands: voiceCommands
        ).text
    }

    static func finalizeDetailed(
        from transcript: String, format: Bool, localPolish: Bool = false, useFDT: Bool = true,
        screen: ScreenVocabulary?, bundleIdentifier: String? = nil, inlineCode: Bool? = nil,
        learned: LearnedRules? = nil, acoustic: [String: Float] = [:], itn: Bool = false,
        voiceCommands: [VoiceCommandRule] = [],
        llmPriority: String? = nil,
        llmGroup: String? = nil,
        llmSeq: Int? = nil,
        llmDraftHint: String? = nil
    ) async -> Output {
        // Peel any trailing enabled voice command BEFORE deterministic formatting, neural disfluency
        // cleanup, and local LLM polishing so neither Formatter ("text message, send message") nor
        // LFM2.5 ("Send message." -> "Send a message.") can corrupt or swallow the trigger phrase.
        let peeledCommand = voiceCommands.isEmpty
            ? nil
            : VoiceCommandMatcher.match(in: transcript, rules: voiceCommands)
        let workingTranscript = peeledCommand?.remainingText ?? transcript
        if let peeledCommand, workingTranscript.isEmpty {
            return Output(text: peeledCommand.rule.phrase, trace: .none)
        }

        let wantsInlineCode = inlineCode ?? screen?.supportsInlineCode ?? false
        let processed = Self.process(
            from: workingTranscript, format: format, useFDT: useFDT, screen: screen, inlineCode: wantsInlineCode,
            learned: learned, bundleIdentifier: bundleIdentifier, acoustic: acoustic, itn: itn)
        var text = processed.text
        if format {
            // The closing mark, set by rule so polish has nothing left to do there. The iPhone does
            // the same in `YapTextFormatter.finish`. A take that ends in a command is on its way out:
            // it gets the "?" it needs, and no period it was not given.
            text = Formatter.closingSentence(Formatter.capitalizingPronoun(text), period: peeledCommand == nil)
        }
        var trace = DictationTrace(rawBeforePolish: nil, learned: processed.learned)
        if localPolish {
            trace.rawBeforePolish = text
            let style = DictationStyle.forApp(bundleIdentifier: bundleIdentifier)
            let hints = processed.learned.hints.map { (heard: $0.heard, intended: $0.intended) }
            let polished = await DictationRewriter.polish(
                text, style: style, formattingRaw: !format, hints: hints,
                priority: llmPriority, requestGroup: llmGroup, requestSeq: llmSeq, draftHint: llmDraftHint,
                logsRejectedWords: false)
            if polished != text {
                trace.polishChanged = true
                text = wantsInlineCode
                    ? Formatter.formatInlineCode(polished, screenCodeTokens: screen?.codeTokens ?? [])
                    : polished
            }
        }
        if let peeledCommand {
            let trimmedBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = trimmedBody.isEmpty
                ? peeledCommand.rule.phrase
                : "\(trimmedBody) \(peeledCommand.rule.phrase)"
        }
        return Output(text: text, trace: trace)
    }
}
