import CoreML
import FluidAudio
import Foundation

enum ModelID: String, CaseIterable {
    case fluidPro = "fluid-speech-pro"
    case v2 = "parakeet-v2"
    case v3 = "parakeet-v3"
    case ultra = "parakeet-ultra"
    case unified = "parakeet-unified"

    static let fluidProDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FluidAudio/Models/fluid-speech-pro-coreml", isDirectory: true)

    var displayName: String {
        switch self {
        case .fluidPro: return "Fluid Speech Pro"
        case .v2: return "Parakeet v2"
        case .v3: return "Parakeet v3"
        case .ultra: return "Parakeet Ultra"
        case .unified: return "Parakeet Unified"
        }
    }

    var summary: String {
        switch self {
        case .fluidPro: return "25 European languages. #1 open model under 1B (6.06 WER), highest accuracy"
        case .v2: return "English only. Fast and accurate for English"
        case .v3: return "25 European languages"
        case .ultra: return "25 European languages. Post-trained v3, more accurate at the same speed"
        case .unified: return "English only, FastConformer-RNNT with punctuation and capitalization"
        }
    }

    var languages: String {
        switch self {
        case .v2, .unified: return "English"
        case .fluidPro, .v3, .ultra: return "25 European languages"
        }
    }

    var downloadSize: String {
        switch self {
        case .fluidPro: return "~652 MB"
        case .v2: return "~450 MB"
        case .v3: return "~480 MB"
        case .ultra: return "~630 MB"
        case .unified: return "~600 MB"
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
        if self == .fluidPro {
            let dir = Self.fluidProDirectory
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
            return FileManager.default.fileExists(atPath: directory.path)
        }
    }

    fileprivate var tdtVersion: AsrModelVersion? {
        switch self {
        case .fluidPro: return nil
        case .v2: return .v2
        case .v3: return .v3
        case .ultra: return .ultra
        case .unified: return nil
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

        if model == .fluidPro {
            let dir = ModelID.fluidProDirectory
            if !model.isCached {
                progress?("downloading model 0%")
                try await Self.downloadFluidPro(to: dir, progress: progress)
            }
            progress?("optimizing model")
            let models = try Self.loadFluidProModels(from: dir, encoderComputeUnits: compute.coreML)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            tdt = manager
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

    private static func downloadFluidPro(to dir: URL, progress: (@Sendable (String) -> Void)? = nil) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = ModelID.fluidProRequiredFiles
        let base = "https://huggingface.co/FluidVoice-Labs/fluid-speech-pro-coreml/resolve/main/"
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

    // MARK: - Vocabulary

    var supportsVocabulary: Bool { model != .unified && ctcModels != nil }

    /// Loads the small CTC model that vocabulary boosting needs (106 MB, downloaded once).
    func loadVocabularySupport() async throws {
        guard model != .unified else { return }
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
        guard let ctcModels, let ctcTokenizer, !terms.isEmpty else { return nil }
        let context = CustomVocabularyContext(
            terms: terms.compactMap { term in
                let ids = ctcTokenizer.encode(term)
                return ids.isEmpty ? nil : CustomVocabularyTerm(text: term, ctcTokenIds: ids)
            })
        guard !context.terms.isEmpty else { return nil }
        let spotter = CtcKeywordSpotter(models: ctcModels, blankId: ctcModels.vocabulary.count)
        guard
            let rescorer = try? await VocabularyRescorer.create(
                spotter: spotter, vocabulary: context, config: .default,
                ctcModelDirectory: CtcModels.defaultCacheDirectory(for: ctcModels.variant))
        else { return nil }
        return VocabularyPlan(
            terms: context.terms.map(\.text), context: context, spotter: spotter, rescorer: rescorer,
            sizeConfig: ContextBiasingConstants.rescorerConfig(forVocabSize: context.terms.count))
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
                !Vocabulary.nearMisses(in: result.text, terms: plan.terms).isEmpty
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
                    let applied = Vocabulary.apply(suggestions, to: result.text)
                    transcript.text = applied.text
                    transcript.fixes = applied.count
                }
            }
        } else if let unified {
            transcript.text = try await unified.transcribe(samples)
            lastInferenceAt = Date()
        } else {
            throw ASRError.notInitialized
        }
        transcript.text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return transcript
    }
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
}

/// What was read from the screen for one take.
struct ScreenVocabulary: Sendable {
    /// Unusual words, checked against the audio when the transcript has a near miss.
    var terms: [String]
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
        identifiers = Vocabulary.identifiers(in: texts)
        phrases = Vocabulary.phraseIndex(from: texts + always)
        filePaths = Vocabulary.filePaths(in: texts)
        codeTokens = Vocabulary.codeTokens(in: texts)
        self.supportsInlineCode = supportsInlineCode
    }
}

/// The text steps every take goes through after the model, shared by the app and the CLI so
/// that what is measured is what is pasted.
enum Dictation {
    static func text(
        from transcript: String, format: Bool, useFDT: Bool = true, screen: ScreenVocabulary?,
        inlineCode: Bool? = nil
    ) -> String {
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
        }
        if let screen {
            text = Vocabulary.snapPaths(text, to: screen.filePaths)
            text = Vocabulary.snap(text, to: screen.identifiers + screen.terms)
            text = Vocabulary.soundAlike(text, phrases: screen.phrases)
        }
        if format, (inlineCode ?? screen?.supportsInlineCode ?? false) {
            text = Formatter.formatInlineCode(text, screenCodeTokens: screen?.codeTokens ?? [])
        }
        return text
    }
}
