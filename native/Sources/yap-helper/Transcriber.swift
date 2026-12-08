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

    static let fluidProDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/fluid-speech-pro-coreml", isDirectory: true)
    static let fluidMiniDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/fluid-speech-mini-coreml", isDirectory: true)

    /// True when this model transcribes live audio chunks while the hotkey is held,
    /// leaving only the trailing audio to flush at key release.
    var isStreaming: Bool { self == .unifiedStreaming }

    var displayName: String {
        switch self {
        case .fluidPro: return "Fluid Speech Pro"
        case .v2: return "Parakeet v2"
        case .v3: return "Parakeet v3"
        case .ultra: return "Parakeet Ultra"
        case .unified: return "Parakeet Unified"
        case .unifiedStreaming: return "Parakeet Unified Streaming"
        case .fluidMini: return "Fluid Speech Mini"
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
        }
    }

    var languages: String {
        switch self {
        case .v2, .unified, .unifiedStreaming, .fluidMini: return "English"
        case .fluidPro, .v3, .ultra: return "25 European languages"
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
    static let otherModels: [ModelID] = [.v2, .ultra, .unified, .v3]

    var speedProfile: SpeedProfile {
        switch self {
        case .unifiedStreaming:
            return SpeedProfile(
                title: "Instant",
                badge: "Live",
                keyUpLatency: "~2–18 ms",
                accuracySummary: "99.3% clean · 90% accents",
                benchmarkTag: "14.9% hard WER",
                speedScore: 1.0,
                accuracyScore: 0.84,
                languageTag: "English",
                sizeTag: "570 MB",
                note: "Streams live while you talk so text lands almost instantly at key-up."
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
                badge: "25 langs",
                keyUpLatency: "~48 ms",
                accuracySummary: "98.9% clean · 92.5% accents",
                benchmarkTag: "6.06 WER · #1 <1B",
                speedScore: 0.82,
                accuracyScore: 1.0,
                languageTag: "25 langs",
                sizeTag: "652 MB",
                note: "Best overall accuracy on accents, technical terms, and 25 European languages."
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
        case .fluidPro, .fluidMini, .unified, .unifiedStreaming: return nil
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
    private let compute: ComputeUnits
    private var tdt: AsrManager?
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
    init(model: ModelID, compute: ComputeUnits = .ane) {
        self.model = model
        self.compute = compute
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
        } else if model == .unifiedStreaming && Self.labSpeculate {
            if !cached {
                // Download the required Parakeet Unified streaming bundles via FluidAudio first.
                let downloader = StreamingUnifiedAsrManager(
                    config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7))
                try await downloader.loadModels(progressHandler: handler)
            }
            progress?("optimizing model")
            let engine = try LabStream(shape: .init(left: 70, chunk: 7, right: 7))
            engine.nativeDec = try NativeRNNT(dir: LabStream.modelDir)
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
        guard activeStreamingGeneration == generation, let lab else { return nil }
        return (try? lab.speculativeFinish())?.trimmingCharacters(in: .whitespacesAndNewlines)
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

    var supportsVocabulary: Bool { model != .unified && model != .unifiedStreaming && ctcModels != nil }

    /// Loads the small CTC model that vocabulary boosting needs (106 MB, downloaded once).
    func loadVocabularySupport() async throws {
        guard model != .unified && model != .unifiedStreaming else { return }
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
        /// Words replaced by vocabulary terms.
        var fixes = 0
        /// Whether the transcript looked like it missed a term, so the audio check was waited for.
        var checkedVocabulary = false
        /// Raw CTC margin (vocabulary score − original score, before any context-biasing boost) for learned
        /// Class B candidates, keyed by `LearnedRules.acousticKey(heard:intended:)`.
        var acoustic: [String: Float] = [:]
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await transcribe(samples, plan: nil).text
    }

    /// Transcribes 16 kHz mono audio. With a vocabulary plan, words that look like a misheard
    /// term are checked against the audio and replaced when it agrees.
    func transcribe(_ samples: [Float], plan: VocabularyPlan?) async throws -> Transcript {
        var samples = samples
        if samples.count < Transcriber.minimumSamples {
            samples.append(contentsOf: [Float](repeating: 0, count: Transcriber.minimumSamples - samples.count))
        }

        var transcript = Transcript(text: "")
        if let tdt {
            var state = TdtDecoderState.make(decoderLayers: await tdt.decoderLayerCount)
            let result = try await tdt.transcribe(samples, decoderState: &state)
            lastInferenceAt = Date()
            transcript.text = result.text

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
        let targetTerms = Set(plan.classBTriggers.values.flatMap { $0 }.map { $0.lowercased() })
        for candidate in evidence.candidates where targetTerms.contains(candidate.canonicalTerm.lowercased()) {
            guard let vocab = candidate.rawVocabularyCTCScore, let original = candidate.rawOriginalCTCScore else {
                continue
            }
            let key = LearnedRules.acousticKey(heard: candidate.basePhrase, intended: candidate.canonicalTerm)
            margins[key] = max(margins[key] ?? -.infinity, vocab - original)
        }
        return margins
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

    /// `texts` is what is on screen; `always` are the words the user always wants listened for.
    init(texts: [String], always: [String], supportsInlineCode: Bool = false) {
        terms = Vocabulary.terms(in: texts, always: always)
        alwaysTerms = Set(always.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        var visible = Set(Vocabulary.terms(in: texts, always: []).map { $0.lowercased() })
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
    var learned = LearnedOutcome(text: "")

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
    static func process(
        from transcript: String, format: Bool, useFDT: Bool = true, screen: ScreenVocabulary?,
        inlineCode: Bool? = nil, learned: LearnedRules? = nil, bundleIdentifier: String? = nil,
        acoustic: [String: Float] = [:], itn: Bool = false
    ) -> (text: String, learned: LearnedOutcome) {
        var text = transcript
        if format {
            // 1) Deterministic restarts/stutters/commands/lists first so exact phrase repeats
            //    ("The web UI, the web UI", "what files the what files") collapse cleanly.
            text = Formatter.format(text)
            // 2) Neural 65M joint tagger removes nuanced fillers & adds paragraphs, missing periods, and quotes.
            if useFDT && DisfluencyCleaner.shared.isAvailable {
                text = DisfluencyCleaner.shared.clean(text)
                text = Formatter.tidy(text)
            }
            // 3) Dedicated 22M cross-encoder drops uncued sentence-level self-corrections (0 ms on 1-sentence takes).
            if useFDT && SentenceRepairer.shared.isAvailable {
                text = SentenceRepairer.shared.repair(text)
                text = Formatter.tidy(text)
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
            text = Vocabulary.snap(text, to: screen.identifiers + screen.terms, always: screen.alwaysTerms)
        }
        var outcome = LearnedOutcome(text: text)
        if let learned, !learned.isEmpty {
            outcome = learned.apply(to: text, screen: screen, bundleID: bundleIdentifier, acoustic: acoustic)
            text = outcome.text
        }
        if let screen {
            text = Vocabulary.soundAlike(text, phrases: screen.phrases)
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
        learned: LearnedRules? = nil, acoustic: [String: Float] = [:], itn: Bool = false
    ) async -> String {
        await finalizeDetailed(
            from: transcript, format: format, localPolish: localPolish, useFDT: useFDT, screen: screen,
            bundleIdentifier: bundleIdentifier, inlineCode: inlineCode, learned: learned, acoustic: acoustic,
            itn: itn
        ).text
    }

    static func finalizeDetailed(
        from transcript: String, format: Bool, localPolish: Bool = false, useFDT: Bool = true,
        screen: ScreenVocabulary?, bundleIdentifier: String? = nil, inlineCode: Bool? = nil,
        learned: LearnedRules? = nil, acoustic: [String: Float] = [:], itn: Bool = false
    ) async -> Output {
        let wantsInlineCode = inlineCode ?? screen?.supportsInlineCode ?? false
        let processed = Self.process(
            from: transcript, format: format, useFDT: useFDT, screen: screen, inlineCode: wantsInlineCode,
            learned: learned, bundleIdentifier: bundleIdentifier, acoustic: acoustic, itn: itn)
        var text = processed.text
        var trace = DictationTrace(rawBeforePolish: nil, learned: processed.learned)
        guard localPolish else { return Output(text: text, trace: trace) }
        trace.rawBeforePolish = text
        let style = DictationStyle.forApp(bundleIdentifier: bundleIdentifier)
        let hints = processed.learned.hints.map { (heard: $0.heard, intended: $0.intended) }
        let polished = await DictationRewriter.polish(text, style: style, formattingRaw: !format, hints: hints)
        if polished != text {
            text = wantsInlineCode
                ? Formatter.formatInlineCode(polished, screenCodeTokens: screen?.codeTokens ?? [])
                : polished
        }
        return Output(text: text, trace: trace)
    }
}
