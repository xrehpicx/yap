import CoreML
import FluidAudio
import Foundation

/// Which speaker embedder stitches speakers across bounded slices (`config.meetingSpeakerEmbedder`).
enum MeetingSpeakerEmbedderChoice: String, CaseIterable, Sendable {
    /// CAM++ when it is downloaded, otherwise the diarizer's WeSpeaker embeddings.
    case auto
    /// CAM++ (falls back to WeSpeaker when the model is not on disk).
    case campplus
    /// WeSpeaker only (the diarizer's own embeddings).
    case wespeaker

    /// Parses a config value leniently; anything unknown means `auto`.
    init(configValue raw: String) {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "+", with: "p")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch key {
        case "campplus", "campp", "camplusplus", "campplusplus": self = .campplus
        case "wespeaker": self = .wespeaker
        default: self = .auto
        }
    }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .campplus: return "CAM++"
        case .wespeaker: return "WeSpeaker"
        }
    }
}

/// The embedding space a vector lives in. Vectors from different backends are never compared.
enum MeetingSpeakerEmbeddingBackend: String, Sendable {
    case wespeaker
    case campplus

    /// Version tag stored next to a vector, mirroring `SpeakerVoiceprintStore.currentModelVersion`.
    var modelVersion: String {
        switch self {
        case .wespeaker: return SpeakerVoiceprintStore.currentModelVersion
        case .campplus: return "campplus-v1"
        }
    }

    var dimension: Int {
        switch self {
        case .wespeaker: return 256
        case .campplus: return CampPlusEmbedder.embeddingDim
        }
    }
}

/// CAM++ (3D-Speaker) speaker embeddings as an optional second opinion for cross-slice speaker
/// stitching. The diarizer's WeSpeaker vectors stay the primary identity everywhere — including
/// `voiceprints.json` and Voice ID — so stored voiceprints never meet a vector of another size.
actor MeetingSpeakerEmbedder {
    static let shared = MeetingSpeakerEmbedder()

    /// Always run CAM++ on CPU/BNNS: it is tiny (~7.2M params) and dynamic `RangeDim` inputs on
    /// `.cpuAndGPU` compile & leak a fresh ~13 MB `MPSGraph` `IOAccelerator (graphics)` heap for
    /// every distinct clip length.
    static let computeUnits: MLComputeUnits = .cpuOnly
    /// Idle eviction timeout (seconds) so CAM++ returns 100% of its CPU memory between slices.
    static let idleEvictSeconds: UInt64 = 60
    /// Quantize clip lengths to 0.5 s (8,000 samples @ 16 kHz) increments so BNNS/CoreML graph
    /// caches stay bounded to at most 37 shapes across 2.0 s ... 20.0 s.
    static let clipQuantizeStepSamples: Int = 8_000

    private var embedder: CampPlusEmbedder?
    private var evictTask: Task<Void, Never>?
    private let idleEvictNanoseconds: UInt64

    init(idleEvictSeconds: UInt64 = MeetingSpeakerEmbedder.idleEvictSeconds) {
        self.idleEvictNanoseconds = idleEvictSeconds * 1_000_000_000
    }

    /// True while CAM++ Core ML models are currently resident in memory.
    var isLoaded: Bool { embedder != nil }

    static var isCampPlusCached: Bool { MeetingEnhancementModel.campPlus.isCached }

    /// Immediately releases the cached CAM++ Core ML model to return its RAM to macOS.
    func evictNow() {
        evictTask?.cancel()
        evictTask = nil
        if embedder != nil {
            embedder = nil
            Log.info("meeting-embedder: evicted idle CAM++ model")
        }
    }

    private func touchIdleEviction() {
        evictTask?.cancel()
        let delay = idleEvictNanoseconds
        guard delay > 0 else { return }
        evictTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.evictNow()
        }
    }

    /// Quantizes `samples` down to a multiple of `step` samples (keeping at least `minSamples`)
    /// so dynamic-shape CoreML/BNNS caches only ever see a tiny fixed set of lengths.
    static func quantizedClip(
        _ samples: [Float],
        step: Int = clipQuantizeStepSamples,
        minSamples: Int = 32_000
    ) -> [Float] {
        guard step > 0, samples.count >= minSamples else { return samples }
        let snapped = max(minSamples, (samples.count / step) * step)
        if snapped >= samples.count { return samples }
        return Array(samples.prefix(snapped))
    }

    /// Loads both CAM++ stages (`preprocessor` + `model`) strictly with `.cpuOnly` so the long-lived
    /// main `Yap` process never allocates `MPSGraph` / `IOAccelerator (graphics)` Metal heaps.
    static func loadModels(from directory: URL) throws -> CampPlusModels {
        let cpu = MLModelConfiguration()
        cpu.computeUnits = computeUnits
        let pre = try loadModel(named: ModelNames.CampPlus.preprocessor, from: directory, configuration: cpu)
        let model = try loadModel(named: ModelNames.CampPlus.model, from: directory, configuration: cpu)
        return CampPlusModels(preprocessor: pre, model: model)
    }

    private static func loadModel(
        named name: String,
        from directory: URL,
        configuration: MLModelConfiguration
    ) throws -> MLModel {
        let compiled = directory.appendingPathComponent("\(name).mlmodelc")
        let pkg = directory.appendingPathComponent("\(name).mlpackage")
        let url: URL
        if FileManager.default.fileExists(atPath: compiled.path) {
            url = compiled
        } else if FileManager.default.fileExists(atPath: pkg.path) {
            url = try MLModel.compileModel(at: pkg)
        } else {
            throw NSError(
                domain: "MeetingSpeakerEmbedder",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "CAM++ model not found: \(name)"]
            )
        }
        return try MLModel(contentsOf: url, configuration: configuration)
    }

    /// The backend a finalization run uses for stitching.
    static func resolveBackend(
        _ choice: MeetingSpeakerEmbedderChoice,
        campPlusAvailable: Bool = isCampPlusCached
    ) -> MeetingSpeakerEmbeddingBackend {
        switch choice {
        case .wespeaker: return .wespeaker
        case .auto, .campplus: return campPlusAvailable ? .campplus : .wespeaker
        }
    }

    // MARK: Dimension-guarded math

    /// True when two vectors live in the same embedding space (same, non-zero length, all finite).
    static func isCompatible(_ a: [Float], _ b: [Float]) -> Bool {
        !a.isEmpty && a.count == b.count && a.allSatisfy(\.isFinite) && b.allSatisfy(\.isFinite)
    }

    /// Cosine of two vectors, or nil when they come from different embedders (length mismatch).
    static func guardedCosine(_ a: [Float], _ b: [Float]) -> Float? {
        guard isCompatible(a, b) else { return nil }
        let ua = SpeakerVoiceprintStore.normalize(a)
        let ub = SpeakerVoiceprintStore.normalize(b)
        guard !ua.isEmpty, !ub.isEmpty else { return nil }
        return SpeakerVoiceprintStore.cosine(ua, ub)
    }

    /// CAM++ same-speaker cosines sit well above this; one this high rescues a borderline WeSpeaker match.
    static let campPlusRescueCosine: Float = 0.65
    /// CAM++ cosines this low mean two different people; it vetoes a WeSpeaker match.
    static let campPlusVetoCosine: Float = 0.20

    /// Fuses the WeSpeaker score with an optional CAM++ score for one stitching candidate pair.
    /// With no CAM++ opinion the WeSpeaker score passes through unchanged.
    static func stitchSimilarity(wespeaker: Float?, campPlus: Float?, threshold: Float) -> Float {
        let primary = wespeaker ?? -1
        guard let campPlus, campPlus.isFinite else { return primary }
        if campPlus <= campPlusVetoCosine { return min(primary, threshold - 0.01) }
        if campPlus >= campPlusRescueCosine {
            // Rescue only borderline WeSpeaker scores (or missing ones); clear mismatches stay rejected.
            if wespeaker == nil || primary >= threshold - 0.10 { return max(primary, threshold) }
        }
        return primary
    }

    // MARK: Audio → embedding

    /// Up to `maxSeconds` of a speaker's longest non-overlapped turns, concatenated. Nil when the
    /// speaker has less than `minSeconds` of clean speech.
    static func speakerClip(
        speakerId: String,
        segments: [MeetingSegment],
        mic: [Float],
        sys: [Float],
        sampleRate: Double = 16_000,
        minSeconds: Double = 2.0,
        maxSeconds: Double = 20.0
    ) -> [Float]? {
        let turns = segments
            .filter { $0.speakerId == speakerId && !$0.isOverlap && $0.end - $0.start >= 0.5 }
            .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
        var clip: [Float] = []
        let cap = Int(maxSeconds * sampleRate)
        for seg in turns {
            let source: [Float]
            switch seg.channel {
            case .system: source = sys.isEmpty ? mic : sys
            default: source = mic.isEmpty ? sys : mic
            }
            let s0 = max(0, Int(seg.start * sampleRate))
            let s1 = min(source.count, Int(seg.end * sampleRate))
            guard s1 > s0 else { continue }
            clip.append(contentsOf: source[s0..<min(s1, s0 + (cap - clip.count))])
            if clip.count >= cap { break }
        }
        return Double(clip.count) / sampleRate >= minSeconds ? clip : nil
    }

    /// CAM++ embeddings for each speaker in `segments` (speaker id → 192-d unit vector). Empty when
    /// CAM++ is not downloaded or fails, so callers fall back to WeSpeaker silently.
    func campPlusEmbeddings(
        segments: [MeetingSegment],
        speakerIds: [String],
        mic: [Float],
        sys: [Float]
    ) async -> [String: [Float]] {
        guard Self.isCampPlusCached, let embedder = loadEmbedder() else { return [:] }
        defer { touchIdleEviction() }
        var out: [String: [Float]] = [:]
        for sid in speakerIds {
            guard let rawClip = Self.speakerClip(speakerId: sid, segments: segments, mic: mic, sys: sys) else {
                continue
            }
            let clip = Self.quantizedClip(rawClip)
            guard let emb = try? await embedder.embed(audio: clip),
                  emb.count == CampPlusEmbedder.embeddingDim
            else { continue }
            let unit = SpeakerVoiceprintStore.normalize(emb)
            if !unit.isEmpty { out[sid] = unit }
        }
        return out
    }

    private func loadEmbedder() -> CampPlusEmbedder? {
        evictTask?.cancel()
        evictTask = nil
        if let embedder { return embedder }
        do {
            let models = try Self.loadModels(from: MeetingEnhancementModel.campPlus.directory)
            let e = CampPlusEmbedder(models: models)
            embedder = e
            return e
        } catch {
            Log.info("meeting-embedder: CAM++ unavailable (\(error.localizedDescription)); using WeSpeaker")
            return nil
        }
    }

    /// Test helper: injects a prebuilt `CampPlusEmbedder` or verifies eviction scheduling.
    func installForTesting(_ embedder: CampPlusEmbedder?) {
        evictTask?.cancel()
        evictTask = nil
        self.embedder = embedder
        if embedder != nil {
            touchIdleEviction()
        }
    }
}
