import Accelerate
import CoreML
import FluidAudio
import Foundation

// MARK: - Finalizer Progress Signaling Protocol (Q6 + M2)

/// Lightweight line-based markers emitted through the `meeting-finalize` stderr progress stream so
/// `MeetingController` can display streaming partial turns (`M2`) during ASR and publish the full
/// speaker-labeled transcript immediately (`Q6`) before CED-Tiny / SenseVoice / AAC archival run.
enum MeetingFinalizeProgressProtocol {
    static let transcriptReadyMarker = "[TranscriptReady]"
    static let partialSegmentsPrefix = "[PartialSegments] "

    static func encodePartialSegments(_ segments: [MeetingSegment]) -> String? {
        guard !segments.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(segments),
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        return partialSegmentsPrefix + json
    }

    static func decodePartialSegments(from line: String) -> [MeetingSegment]? {
        guard line.hasPrefix(partialSegmentsPrefix) else { return nil }
        let payload = line.dropFirst(partialSegmentsPrefix.count)
        guard let data = payload.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([MeetingSegment].self, from: data)
    }

    /// Groups words from a completed ASR batch/chunk into compact provisional segments suitable for
    /// progressive UI streaming during finalization.
    static func makePartialSegments(
        from words: [MeetingWord],
        speakerId: String,
        speakerLabel: String,
        channel: MeetingChannel,
        maxSegmentSeconds: Double = 18.0,
        pauseSplitSeconds: Double = 1.6
    ) -> [MeetingSegment] {
        guard !words.isEmpty else { return [] }
        let sorted = words.sorted { $0.start < $1.start }
        var segments: [MeetingSegment] = []
        var bucket: [MeetingWord] = []

        func flush() {
            guard let first = bucket.first, let last = bucket.last else { return }
            let text = bucket.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { bucket.removeAll(keepingCapacity: true); return }
            let stableId = "fin-\(speakerId)-\(Int((first.start * 100.0).rounded()))"
            segments.append(MeetingSegment(
                id: stableId,
                speakerId: speakerId,
                speakerLabel: speakerLabel,
                start: max(0, first.start),
                end: max(first.start, last.end),
                text: text,
                channel: channel,
                isProvisional: true
            ))
            bucket.removeAll(keepingCapacity: true)
        }

        for w in sorted {
            if let prev = bucket.last, let first = bucket.first,
               (w.start - prev.end >= pauseSplitSeconds || w.end - first.start >= maxSegmentSeconds)
            {
                flush()
            }
            bucket.append(w)
        }
        flush()
        return segments
    }
}

// MARK: - Packed <= 14.8 s CoreML ASR Batcher (Q5)

/// Packs consecutive short same-speaker turns into `<= 14.8 s` Core ML ASR buffers separated by
/// `0.35 s` (`5600` zero samples @ 16 kHz) of digital silence, then remaps every returned word
/// timestamp accurately back to its original turn and session timeline.
enum MeetingASRBatchPacker {
    static let defaultMaxBatchSeconds: Double = 14.8
    static let defaultGapSeconds: Double = 0.35
    static let defaultSampleRate: Int = 16_000

    struct Turn: Sendable {
        var turnIndex: Int
        var origStart: Double
        var audio: [Float]
    }

    struct Entry: Equatable, Sendable {
        var packedStart: Double
        var packedEnd: Double
        var origStart: Double
        var origDuration: Double
        var turnIndex: Int
    }

    struct Batch: Sendable {
        var audio: [Float]
        var entries: [Entry]
    }

    /// Packs consecutive short turns (`<= maxBatchSeconds`) into combined buffers with `gapSeconds`
    /// digital silence separators. Any single turn longer than `maxBatchSeconds` stays on the direct
    /// single-turn path without extra padding.
    static func pack(
        turns: [Turn],
        sampleRate: Int = defaultSampleRate,
        maxBatchSeconds: Double = defaultMaxBatchSeconds,
        gapSeconds: Double = defaultGapSeconds
    ) -> [Batch] {
        guard !turns.isEmpty, sampleRate > 0 else { return [] }
        let sr = Double(sampleRate)
        let maxBatchSamples = max(sampleRate, Int((maxBatchSeconds * sr).rounded(.down)))
        let gapSamples = max(0, Int((gapSeconds * sr).rounded()))
        let silence = gapSamples > 0 ? [Float](repeating: 0, count: gapSamples) : []

        var batches: [Batch] = []
        var curAudio: [Float] = []
        var curEntries: [Entry] = []

        func flushCurrent() {
            guard !curEntries.isEmpty else { return }
            batches.append(Batch(audio: curAudio, entries: curEntries))
            curAudio = []
            curEntries = []
        }

        for turn in turns where !turn.audio.isEmpty {
            let dur = Double(turn.audio.count) / sr
            // Direct path for turns longer than the Core ML 14.8 s window.
            if turn.audio.count > maxBatchSamples {
                flushCurrent()
                let entry = Entry(
                    packedStart: 0.0,
                    packedEnd: dur,
                    origStart: turn.origStart,
                    origDuration: dur,
                    turnIndex: turn.turnIndex
                )
                batches.append(Batch(audio: turn.audio, entries: [entry]))
                continue
            }

            let needed = (curAudio.isEmpty ? 0 : gapSamples) + turn.audio.count
            if !curEntries.isEmpty && curAudio.count + needed > maxBatchSamples {
                flushCurrent()
            }

            if !curAudio.isEmpty && gapSamples > 0 {
                curAudio.append(contentsOf: silence)
            }
            let packedStart = Double(curAudio.count) / sr
            curAudio.append(contentsOf: turn.audio)
            let packedEnd = Double(curAudio.count) / sr
            curEntries.append(Entry(
                packedStart: packedStart,
                packedEnd: packedEnd,
                origStart: turn.origStart,
                origDuration: dur,
                turnIndex: turn.turnIndex
            ))
        }
        flushCurrent()
        return batches
    }

    /// Remaps words transcribed from a packed batch back to each word's original turn index and
    /// exact session-time `[start, end]` coordinates.
    static func remapWords(
        _ rawWords: [MeetingWord],
        entries: [Entry]
    ) -> [(turnIndex: Int, word: MeetingWord)] {
        guard !rawWords.isEmpty, !entries.isEmpty else { return [] }
        if entries.count == 1 {
            let e = entries[0]
            return rawWords.map { w in
                var copy = w
                copy.start = e.origStart + max(0.0, w.start)
                copy.end = e.origStart + max(max(0.0, w.start), w.end)
                return (e.turnIndex, copy)
            }
        }

        var mapped: [(turnIndex: Int, word: MeetingWord)] = []
        mapped.reserveCapacity(rawWords.count)
        for w in rawWords {
            let mid = 0.5 * (w.start + w.end)
            var chosen = entries[0]
            var bestDist = Double.greatestFiniteMagnitude
            for e in entries {
                if mid >= e.packedStart && mid <= e.packedEnd {
                    chosen = e
                    bestDist = 0
                    break
                }
                let dist = mid < e.packedStart ? (e.packedStart - mid) : (mid - e.packedEnd)
                if dist < bestDist {
                    bestDist = dist
                    chosen = e
                }
            }
            let relStart = max(0.0, min(chosen.origDuration, w.start - chosen.packedStart))
            let relEnd = max(relStart, min(chosen.origDuration, w.end - chosen.packedStart))
            var copy = w
            copy.start = chosen.origStart + relStart
            copy.end = chosen.origStart + relEnd
            mapped.append((chosen.turnIndex, copy))
        }
        return mapped
    }
}

// MARK: - Diarization Output

struct MeetingDiarizationOutput: Sendable {
    let engine: MeetingDiarizerID
    let segments: [(speakerId: String, start: Double, end: Double)]
    let matrix: SpeakerProbabilityMatrix
    let speakerEmbeddings: [String: [Float]]
    let processingSeconds: Double
}

// MARK: - Warm Model Cache (ambient-finalize worker)

/// Keeps loaded Core ML models alive across requests inside the long-lived
/// `yap-helper ambient-finalize` worker so progressive slices run warm instead of reloading
/// Nemotron 3 / WeSpeaker / Parakeet on every slice. Disabled (pass-through) everywhere else so
/// one-shot meeting finalization still returns its ML RAM as soon as it finishes.
/// SenseVoice and CED-Tiny are already cached by their `offANE` singletons.
final class MeetingWarmModelCache: @unchecked Sendable {
    static let shared = MeetingWarmModelCache()

    private let lock = NSLock()
    private var enabled = false
    private var asr: [String: AsrManager] = [:]
    private var nemotron: [String: Nemotron3Models] = [:]
    private var embedders: [String: OfflineDiarizerManager] = [:]
    private var offlineSortformer: [String: OfflineSortformerModels] = [:]

    var isEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return enabled }
        set { lock.lock(); enabled = newValue; lock.unlock() }
    }

    /// Drops every cached model (worker idle exit / memory pressure).
    func purge() {
        lock.lock()
        asr.removeAll()
        nemotron.removeAll()
        embedders.removeAll()
        offlineSortformer.removeAll()
        lock.unlock()
    }

    var cachedModelCount: Int {
        lock.lock(); defer { lock.unlock() }
        return asr.count + nemotron.count + embedders.count + offlineSortformer.count
    }

    private static func key(_ name: String, _ units: MLComputeUnits) -> String { "\(name)#\(units.rawValue)" }

    // Synchronous accessors: locks are never taken directly inside `async` functions.
    private func cachedASR(_ k: String) -> AsrManager? { lock.lock(); defer { lock.unlock() }; return asr[k] }
    private func storeASR(_ m: AsrManager, _ k: String) { lock.lock(); asr[k] = m; lock.unlock() }
    private func cachedNemotron(_ k: String) -> Nemotron3Models? { lock.lock(); defer { lock.unlock() }; return nemotron[k] }
    private func storeNemotron(_ m: Nemotron3Models, _ k: String) { lock.lock(); nemotron[k] = m; lock.unlock() }
    private func cachedEmbedder(_ k: String) -> OfflineDiarizerManager? { lock.lock(); defer { lock.unlock() }; return embedders[k] }
    private func storeEmbedder(_ m: OfflineDiarizerManager, _ k: String) { lock.lock(); embedders[k] = m; lock.unlock() }
    private func cachedSortformer(_ k: String) -> OfflineSortformerModels? { lock.lock(); defer { lock.unlock() }; return offlineSortformer[k] }
    private func storeSortformer(_ m: OfflineSortformerModels, _ k: String) { lock.lock(); offlineSortformer[k] = m; lock.unlock() }

    func asrManager(
        engine: String, computeUnits: MLComputeUnits, load: () async throws -> AsrManager
    ) async throws -> AsrManager {
        guard isEnabled else { return try await load() }
        let k = Self.key(engine, computeUnits)
        if let hit = cachedASR(k) { return hit }
        let loaded = try await load()
        storeASR(loaded, k)
        return loaded
    }

    func nemotronModels(
        computeUnits: MLComputeUnits, load: () async throws -> Nemotron3Models
    ) async throws -> Nemotron3Models {
        guard isEnabled else { return try await load() }
        let k = Self.key("nemotron3", computeUnits)
        if let hit = cachedNemotron(k) { return hit }
        let loaded = try await load()
        storeNemotron(loaded, k)
        return loaded
    }

    /// Prepared WeSpeaker (`OfflineDiarizerManager`) embedder, or nil when the models can't load.
    /// Off-ANE callers use `.cpuOnly` (27.8 ms p50, 9× less RAM than `.cpuAndGPU`, and immune to
    /// CoreML Metal 512-d output buffer padding).
    func embedManager(computeUnits: MLComputeUnits) async -> OfflineDiarizerManager? {
        let effectiveUnits: MLComputeUnits = (computeUnits == .cpuAndNeuralEngine) ? .cpuAndNeuralEngine : .cpuOnly
        let k = Self.key("wespeaker", effectiveUnits)
        let caching = isEnabled
        if caching, let hit = cachedEmbedder(k) { return hit }
        let mgr = OfflineDiarizerManager(config: .default)
        var cfg: MLModelConfiguration? = nil
        if effectiveUnits != .cpuAndNeuralEngine {
            let c = MLModelConfiguration()
            c.computeUnits = effectiveUnits
            cfg = c
        }
        guard (try? await mgr.prepareModels(configuration: cfg)) != nil else { return nil }
        if caching { storeEmbedder(mgr, k) }
        return mgr
    }

    /// Loads Offline Sortformer v2.1 ONLY if its compiled Core ML bundle is already cached locally
    /// on disk (never triggers a network download during finalization). Uses `.cpuAndGPU` to avoid
    /// multi-minute cold ANE compilation stalls on first load after an update.
    func offlineSortformerModels(computeUnits: MLComputeUnits) async -> OfflineSortformerModels? {
        let effectiveUnits: MLComputeUnits = (computeUnits == .cpuOnly) ? .cpuOnly : .cpuAndGPU
        let k = Self.key("sortformer-offline", effectiveUnits)
        if isEnabled, let hit = cachedSortformer(k) { return hit }
        guard let modelURL = Self.cachedOfflineSortformerURL() else { return nil }
        guard let loaded = try? await OfflineSortformerModels.load(
            config: .offlineV2_1, modelPath: modelURL, computeUnits: effectiveUnits)
        else { return nil }
        if isEnabled { storeSortformer(loaded, k) }
        return loaded
    }

    static func cachedOfflineSortformerURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let base = appSupport.appendingPathComponent("FluidAudio/Models/sortformer", isDirectory: true)
        let bundleName = ModelNames.Sortformer.offlineBundle(precision: .fp16)
        let candidates = [
            base.appendingPathComponent("v3/fp16/SortformerOffline_v2.1.mlmodelc"),
            base.appendingPathComponent(bundleName),
            base.appendingPathComponent("v3/fp16").appendingPathComponent(bundleName),
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }
}

// MARK: - Unified Core ML Diarizer Runner

enum MeetingDiarizerRunner {
    private static let sr = 16_000

    /// `Nemotron3Config.offline` (`chunkLen: 340`) is a GPU batch profile that hits Core ML's ANE
    /// compiler cliff (`> 192`), triggering a ~71 s `ANECompilerService` stall if loaded with
    /// `.cpuAndNeuralEngine`. Always route `.offline` to `.cpuAndGPU` (or `.cpuOnly` if requested).
    static func effectiveNemotronOfflineComputeUnits(for requested: MLComputeUnits) -> MLComputeUnits {
        requested == .cpuOnly ? .cpuOnly : .cpuAndGPU
    }

    /// Computes a fast 10 ms-frame (`160` samples @ 16 kHz) energy speech mask padded by `±padSeconds`
    /// (default ±1.0 s) using `vDSP_rmsqv`, matching `Nemotron3SilenceGatedStream`. Passing this to
    /// `Nemotron3Diarizer.processComplete(_:speechMask:)` skips neural inference on silent chunks.
    static func buildNemotronSpeechMask(
        _ audio: [Float],
        thresholdRMS: Float = 0.0045,
        padSeconds: Double = 1.0,
        frameSamples: Int = 160
    ) -> [Bool] {
        guard !audio.isEmpty, frameSamples > 0 else { return [] }
        let frameCount = (audio.count + frameSamples - 1) / frameSamples
        var raw = [Bool](repeating: false, count: frameCount)
        audio.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for f in 0..<frameCount {
                let offset = f * frameSamples
                let len = min(frameSamples, audio.count - offset)
                guard len > 0 else { continue }
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: offset), 1, &rms, vDSP_Length(len))
                if rms >= thresholdRMS {
                    raw[f] = true
                }
            }
        }
        let padFrames = max(0, Int((padSeconds * Double(sr) / Double(frameSamples)).rounded()))
        guard padFrames > 0 else { return raw }

        // O(N) forward + backward dilation so ±1 s padding takes < 1 ms even on multi-hour audio.
        var padded = raw
        var rem = -1
        for f in 0..<frameCount {
            if raw[f] { rem = padFrames }
            if rem >= 0 {
                padded[f] = true
                rem -= 1
            }
        }
        rem = -1
        for f in stride(from: frameCount - 1, through: 0, by: -1) {
            if raw[f] { rem = padFrames }
            if rem >= 0 {
                padded[f] = true
                rem -= 1
            }
        }
        return padded
    }

    static func run(
        engine: MeetingDiarizerID,
        audio: [Float],
        audioFileURL: URL? = nil,
        computeUnits: MLComputeUnits = .cpuAndNeuralEngine,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MeetingDiarizationOutput {
        let t0 = Date()
        switch engine {
        case .pyannoteVBx:
            progress?("Loading PyAnnote Community-1 + VBx diarizer…")
            var cfg = OfflineDiarizerConfig.default
            cfg.segmentation.minDurationOn = 0.10
            cfg.segmentation.minDurationOff = 0.08
            let manager = OfflineDiarizerManager(config: cfg)
            let mlCfg = MLModelConfiguration()
            mlCfg.computeUnits = computeUnits
            try await manager.prepareModels(configuration: mlCfg)
            progress?("Diarizing speakers (PyAnnote + VBx)…")
            let result: DiarizationResult
            if let url = audioFileURL {
                result = try await manager.process(url)
            } else {
                result = try await manager.process(audio: audio)
            }
            let segs = result.segments
                .filter { $0.endTimeSeconds > $0.startTimeSeconds }
                .map { (speakerId: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds)) }
            let matrix = SpeakerProbabilityMatrix.fromSegments(segs, frameDurationSeconds: 0.01)
            let cleanDB = (result.speakerDatabase ?? [:]).mapValues { SpeakerVoiceprintStore.sanitizeWeSpeaker($0) }
            return MeetingDiarizationOutput(
                engine: engine,
                segments: segs,
                matrix: matrix,
                speakerEmbeddings: cleanDB,
                processingSeconds: Date().timeIntervalSince(t0)
            )

        case .nemotron3Offline:
            progress?("Loading NVIDIA Nemotron 3 Diarizer…")
            let cfg = Nemotron3Config.offline
            let offlineUnits = effectiveNemotronOfflineComputeUnits(for: computeUnits)
            let models = try await MeetingWarmModelCache.shared.nemotronModels(computeUnits: offlineUnits) {
                try await Nemotron3Models.loadFromHuggingFace(config: cfg, computeUnits: offlineUnits)
            }
            let diarizer = Nemotron3Diarizer(config: cfg, models: models)
            progress?("Diarizing speakers (Nemotron 3)…")
            let speechMask = buildNemotronSpeechMask(audio)
            let (probs, frameCount) = try diarizer.processComplete(audio, speechMask: speechMask)
            let dt = Double(cfg.outputFrameSeconds)
            let rawSegs = hysteresisSegments(
                probabilities: probs, frameCount: frameCount, numSpeakers: cfg.numSpeakers,
                frameSeconds: dt, onset: 0.35, offset: 0.22, minOn: 0.15, minOff: 0.25, pad: 0.05)
            let activeSlots = Array(Set(rawSegs.map(\.speakerIndex))).sorted()
            var matrix = compactProbabilityMatrix(
                probs: probs, frameCount: frameCount, totalSpeakers: cfg.numSpeakers,
                activeSlots: activeSlots, frameDurationSeconds: dt)
            var embMap: [String: [Float]] = [:]
            if matrix.numSpeakers >= 2,
               let embedManager = await MeetingWarmModelCache.shared.embedManager(computeUnits: computeUnits)
            {
                let verified = await verifyLongTurnsWithEmbeddings(
                    audio: audio, matrix: matrix, embedManager: embedManager)
                matrix = verified.matrix
                embMap = verified.embeddings
            }
            let finalSegs = extractHysteresisSegments(from: matrix)
            return MeetingDiarizationOutput(
                engine: engine,
                segments: finalSegs,
                matrix: matrix,
                speakerEmbeddings: embMap,
                processingSeconds: Date().timeIntervalSince(t0)
            )

        case .nemotron3Rolling:
            return try await runNemotron3AdaptiveRolling(
                audio: audio, computeUnits: computeUnits, progress: progress)

        case .sortformerOffline:
            progress?("Loading NVIDIA Sortformer v2.1 Offline…")
            let cfg = OfflineSortformerConfig.offlineV2_1
            let diarizer = OfflineSortformerDiarizer(config: cfg)
            try await diarizer.initializeFromHuggingFace(computeUnits: computeUnits)
            progress?("Diarizing speakers (Sortformer v2.1)…")
            let timeline = try diarizer.processComplete(audio)
            let preds = timeline.finalizedPredictions
            let numSpk = cfg.numSpeakers
            let frameDur = Double(cfg.frameDurationSeconds)
            let frameCount = numSpk > 0 ? preds.count / numSpk : 0
            var segs: [(speakerId: String, start: Double, end: Double)] = []
            var activeSlots: [Int] = []
            for s in 0..<numSpk {
                if let speaker = timeline.speakers[s] {
                    let sSegs = speaker.finalizedSegments
                    if !sSegs.isEmpty { activeSlots.append(s) }
                    for seg in sSegs where seg.endTime > seg.startTime {
                        segs.append((
                            speakerId: "SPEAKER_\(String(format: "%02d", s))",
                            start: Double(seg.startTime),
                            end: Double(seg.endTime)
                        ))
                    }
                }
            }
            segs.sort { $0.start < $1.start }
            let matrix = compactProbabilityMatrix(
                probs: preds, frameCount: frameCount, totalSpeakers: numSpk,
                activeSlots: activeSlots, frameDurationSeconds: frameDur)
            return MeetingDiarizationOutput(
                engine: engine,
                segments: segs,
                matrix: matrix,
                speakerEmbeddings: [:],
                processingSeconds: Date().timeIntervalSince(t0)
            )

        case .lseend:
            progress?("Loading LS-EEND Diarizer…")
            let diarizer = try await LSEENDDiarizer(variant: .ami, stepSize: .step100ms)
            progress?("Diarizing speakers (LS-EEND)…")
            let timeline = try diarizer.processComplete(audio)
            let preds = timeline.finalizedPredictions
            let numSpk = diarizer.numSpeakers ?? 4
            let frameDur = 1.0 / (diarizer.modelFrameHz ?? 10.0)
            let frameCount = numSpk > 0 ? preds.count / numSpk : 0
            var segs: [(speakerId: String, start: Double, end: Double)] = []
            var activeSlots: [Int] = []
            for s in 0..<numSpk {
                if let speaker = timeline.speakers[s] {
                    let sSegs = speaker.finalizedSegments
                    if !sSegs.isEmpty { activeSlots.append(s) }
                    for seg in sSegs where seg.endTime > seg.startTime {
                        segs.append((
                            speakerId: "SPEAKER_\(String(format: "%02d", s))",
                            start: Double(seg.startTime),
                            end: Double(seg.endTime)
                        ))
                    }
                }
            }
            segs.sort { $0.start < $1.start }
            let matrix = compactProbabilityMatrix(
                probs: preds, frameCount: frameCount, totalSpeakers: numSpk,
                activeSlots: activeSlots, frameDurationSeconds: frameDur)
            return MeetingDiarizationOutput(
                engine: engine,
                segments: segs,
                matrix: matrix,
                speakerEmbeddings: [:],
                processingSeconds: Date().timeIntervalSince(t0)
            )
        }
    }

    // MARK: - Hysteresis Segmentation (Eliminates Conservative High-Miss Thresholding)

    struct RawSpeakerSegment: Sendable {
        let speakerIndex: Int
        let start: Double
        let end: Double
    }

    static func hysteresisSegments(
        probabilities: [Float],
        frameCount: Int,
        numSpeakers: Int,
        frameSeconds: Double = 0.01,
        onset: Float = 0.35,
        offset: Float = 0.22,
        minOn: Double = 0.15,
        minOff: Double = 0.25,
        pad: Double = 0.05
    ) -> [RawSpeakerSegment] {
        guard frameCount > 0, numSpeakers > 0 else { return [] }
        let totalDuration = Double(frameCount) * frameSeconds
        var out: [RawSpeakerSegment] = []

        for s in 0..<numSpeakers {
            var spans: [(Double, Double)] = []
            var active = false
            var startF = 0
            for f in 0..<frameCount {
                let p = probabilities[f * numSpeakers + s]
                if !active {
                    if p >= onset {
                        active = true
                        startF = f
                    }
                } else {
                    if p < offset {
                        active = false
                        spans.append((Double(startF) * frameSeconds, Double(f) * frameSeconds))
                    }
                }
            }
            if active {
                spans.append((Double(startF) * frameSeconds, totalDuration))
            }
            guard !spans.isEmpty else { continue }

            // Fill brief off-gaps shorter than minOff.
            var merged: [(Double, Double)] = []
            for sp in spans {
                if let last = merged.last, sp.0 - last.1 < minOff {
                    merged[merged.count - 1].1 = max(last.1, sp.1)
                } else {
                    merged.append(sp)
                }
            }
            // Drop tiny bursts shorter than minOn and apply symmetric boundary padding.
            for sp in merged where (sp.1 - sp.0) >= minOn {
                let s0 = max(0.0, sp.0 - pad)
                let s1 = min(totalDuration, sp.1 + pad)
                out.append(RawSpeakerSegment(speakerIndex: s, start: s0, end: s1))
            }
        }
        return out.sorted { a, b in
            if abs(a.start - b.start) > 1e-4 { return a.start < b.start }
            return a.speakerIndex < b.speakerIndex
        }
    }

    static func extractHysteresisSegments(
        from matrix: SpeakerProbabilityMatrix,
        onset: Float = 0.35,
        offset: Float = 0.22,
        minOn: Double = 0.15,
        minOff: Double = 0.25,
        pad: Double = 0.05
    ) -> [(speakerId: String, start: Double, end: Double)] {
        let raw = hysteresisSegments(
            probabilities: matrix.probabilities, frameCount: matrix.numFrames,
            numSpeakers: matrix.numSpeakers, frameSeconds: matrix.frameDurationSeconds,
            onset: onset, offset: offset, minOn: minOn, minOff: minOff, pad: pad)
        return raw.map { (speakerId: matrix.speakerIDs[$0.speakerIndex], start: $0.start, end: $0.end) }
    }

    // MARK: - Adaptive Offline + Deterministic Rolling Nemotron 3 with Overlap Chaining & Constrained AHC

    /// Adaptive long-form Nemotron 3 diarization:
    /// 1. Runs fast single-pass offline Nemotron 3 first (~250-400× RT). If active speaker slots < 7,
    ///    keeps the full-context offline speaker cache (avoids any cross-window over-splitting on 2–6 speaker meetings!)
    ///    and runs leave-one-out WeSpeaker turn verification.
    /// 2. If active slots >= 7 (approaching Nemotron 3's 8-speaker slot ceiling) and duration > 5.5 min,
    ///    escalates to deterministic 5-minute rolling windows (+30 s context each side):
    ///    - Step A: Concatenated clean non-overlapping speech WeSpeaker embeddings (no 0.4 s tiling!)
    ///    - Step B: Exact 60 s overlap-region Hungarian cosine linking between consecutive windows (must-link chains)
    ///    - Step C: Chain-weighted clean embeddings + cannot-link same-window constraints
    ///    - Step D: Deterministic constrained average-linkage AHC over chains
    ///    - Step E: Leave-one-out WeSpeaker turn verification to eliminate within-window speaker ping-pong
    private static func runNemotron3AdaptiveRolling(
        audio: [Float],
        computeUnits: MLComputeUnits,
        progress: (@Sendable (String) -> Void)?
    ) async throws -> MeetingDiarizationOutput {
        let t0 = Date()
        let coreSec = 300.0
        let ctxSec = 30.0
        let totalSec = Double(audio.count) / Double(sr)

        progress?("Loading NVIDIA Nemotron 3 + WeSpeaker diarizer…")
        let cfg = Nemotron3Config.offline
        let offlineUnits = effectiveNemotronOfflineComputeUnits(for: computeUnits)
        let models = try await MeetingWarmModelCache.shared.nemotronModels(computeUnits: offlineUnits) {
            try await Nemotron3Models.loadFromHuggingFace(config: cfg, computeUnits: offlineUnits)
        }
        let dt = Double(cfg.outputFrameSeconds)

        // Step 0: Fast single-pass offline probe (retains global speaker cache for <= 6 speakers).
        progress?("Diarizing speakers (Nemotron 3)…")
        let offlineDiarizer = Nemotron3Diarizer(config: cfg, models: models)
        let speechMask = buildNemotronSpeechMask(audio)
        let (offProbs, offFrames) = try offlineDiarizer.processComplete(audio, speechMask: speechMask)
        let offRaw = hysteresisSegments(
            probabilities: offProbs, frameCount: offFrames, numSpeakers: cfg.numSpeakers,
            frameSeconds: dt, onset: 0.35, offset: 0.22, minOn: 0.15, minOff: 0.25, pad: 0.05)
        let offActiveSlots = Array(Set(offRaw.map(\.speakerIndex))).sorted()

        let preparedEmbedder = await MeetingWarmModelCache.shared.embedManager(computeUnits: computeUnits)
        let hasEmbedder = preparedEmbedder != nil
        let embedManager = preparedEmbedder ?? OfflineDiarizerManager(config: .default)

        // If well below the 8-speaker ceiling OR shorter than a single window, keep global offline cache + turn check!
        if offActiveSlots.count < 7 || totalSec <= coreSec + ctxSec {
            var matrix = compactProbabilityMatrix(
                probs: offProbs, frameCount: offFrames, totalSpeakers: cfg.numSpeakers,
                activeSlots: offActiveSlots, frameDurationSeconds: dt)
            var embMap: [String: [Float]] = [:]
            if hasEmbedder {
                if matrix.numSpeakers >= 2 {
                    let verified = await verifyLongTurnsWithEmbeddings(
                        audio: audio, matrix: matrix, embedManager: embedManager)
                    matrix = verified.matrix
                    embMap = verified.embeddings
                } else if matrix.numSpeakers == 1 {
                    let clean = extractCleanConcatenatedSpeech(
                        audio: audio,
                        probs: matrix.probabilities,
                        frameCount: matrix.numFrames,
                        numSpeakers: 1,
                        targetSlot: 0,
                        frameSeconds: matrix.frameDurationSeconds,
                        maxSeconds: 12.0)
                    if let emb = await embedConcatenatedAudio(clean.samples, using: embedManager, minDuration: 0.8) {
                        embMap[String(format: "SPEAKER_%02d", 0)] = emb
                    } else {
                        let relaxed = extractCleanConcatenatedSpeech(
                            audio: audio, probs: matrix.probabilities, frameCount: matrix.numFrames,
                            numSpeakers: 1, targetSlot: 0, frameSeconds: matrix.frameDurationSeconds,
                            maxSeconds: 12.0, minTargetProb: 0.42, maxOtherProb: 0.30, minRunSeconds: 0.30)
                        if let emb = await embedConcatenatedAudio(relaxed.samples, using: embedManager, minDuration: 0.7) {
                            embMap[String(format: "SPEAKER_%02d", 0)] = emb
                        }
                    }
                }
                let rescued = await splitCollapsedLongTurns(
                    audio: audio, matrix: matrix, embeddings: embMap,
                    embedManager: embedManager, computeUnits: computeUnits)
                matrix = rescued.matrix
                embMap = rescued.embeddings
            }
            let segs = extractHysteresisSegments(from: matrix)
            return MeetingDiarizationOutput(
                engine: .nemotron3Rolling,
                segments: segs,
                matrix: matrix,
                speakerEmbeddings: embMap,
                processingSeconds: Date().timeIntervalSince(t0)
            )
        }

        // Escalate to deterministic 5-min rolling windows for >= 7 speaker long meetings!
        struct WindowRun {
            let index: Int
            let coreStart: Double
            let coreEnd: Double
            let winStart: Double
            let probs: [Float]
            let frames: Int
            let activeSlots: [Int]
        }

        var windows: [WindowRun] = []
        var cleanEmbeddings: [String: (emb: [Float], seconds: Double)] = [:]
        var cleanSpeechSeconds: [String: Double] = [:]

        var coreStart = 0.0
        var winIdx = 0
        while coreStart < totalSec {
            let coreEnd = min(totalSec, coreStart + coreSec)
            let winStart = max(0.0, coreStart - ctxSec)
            let winEnd = min(totalSec, coreEnd + ctxSec)
            let s0 = Int(round(winStart * Double(sr)))
            let s1 = min(audio.count, Int(round(winEnd * Double(sr))))
            let slice = Array(audio[s0..<s1])

            progress?("Diarizing window \(winIdx + 1) (\(MeetingFormatting.clock(coreStart))–\(MeetingFormatting.clock(coreEnd)))…")
            let diarizer = Nemotron3Diarizer(config: cfg, models: models)
            let sliceMask = buildNemotronSpeechMask(slice)
            let (probs, frames) = try diarizer.processComplete(slice, speechMask: sliceMask)
            let rawSegs = hysteresisSegments(
                probabilities: probs, frameCount: frames, numSpeakers: cfg.numSpeakers,
                frameSeconds: dt, onset: 0.35, offset: 0.22, minOn: 0.15, minOff: 0.25, pad: 0.0)
            let activeSlots = Array(Set(rawSegs.map(\.speakerIndex))).sorted()
            windows.append(WindowRun(
                index: winIdx, coreStart: coreStart, coreEnd: coreEnd,
                winStart: winStart, probs: probs, frames: frames, activeSlots: activeSlots))

            // Step A: Extract clean non-overlapping speech buffer (up to 12 s) per sorted slot and embed as ONE span.
            for slot in activeSlots {
                let key = "\(winIdx):\(slot)"
                let (cleanAudio, cleanSec) = extractCleanConcatenatedSpeech(
                    audio: slice, probs: probs, frameCount: frames, numSpeakers: cfg.numSpeakers,
                    targetSlot: slot, frameSeconds: dt, maxSeconds: 12.0)
                cleanSpeechSeconds[key] = cleanSec
                if hasEmbedder && cleanSec >= 2.0 {
                    if let emb = await embedConcatenatedAudio(cleanAudio, using: embedManager) {
                        cleanEmbeddings[key] = (emb, cleanSec)
                    }
                }
            }

            coreStart = coreEnd
            winIdx += 1
        }

        // Step B: Cross-window must-link chains via exact 60 s shared-overlap Hungarian probability matching.
        var parent: [String: String] = [:]
        var allNodes: [String] = []
        for w in windows {
            for slot in w.activeSlots {
                let k = "\(w.index):\(slot)"
                parent[k] = k
                allNodes.append(k)
            }
        }
        func find(_ x: String) -> String {
            var cur = x
            while let p = parent[cur], p != cur { cur = p }
            var c = x
            while let p = parent[c], p != cur {
                parent[c] = cur
                c = p
            }
            return cur
        }
        func union(_ a: String, _ b: String) {
            let ra = find(a), rb = find(b)
            if ra != rb {
                if ra < rb { parent[rb] = ra } else { parent[ra] = rb }
            }
        }

        if windows.count >= 2 {
            for i in 0..<(windows.count - 1) {
                let wa = windows[i]
                let wb = windows[i + 1]
                let ovStart = max(wa.winStart, wb.winStart)
                let ovEnd = min(wa.winStart + Double(wa.frames) * dt, wb.winStart + Double(wb.frames) * dt)
                let ovFrames = Int(floor((ovEnd - ovStart) / dt))
                guard ovFrames >= 100 else { continue } // >= 1.0 s shared overlap

                let offA = Int(round((ovStart - wa.winStart) / dt))
                let offB = Int(round((ovStart - wb.winStart) / dt))
                let S = cfg.numSpeakers
                var simMatrix = [Double](repeating: 0, count: S * S)
                var coActiveMatrix = [Double](repeating: 0, count: S * S)

                for a in wa.activeSlots {
                    for b in wb.activeSlots {
                        var dot: Double = 0
                        var normA: Double = 0
                        var normB: Double = 0
                        var coAct: Double = 0
                        for f in 0..<ovFrames {
                            let fa = offA + f
                            let fb = offB + f
                            guard fa >= 0 && fa < wa.frames && fb >= 0 && fb < wb.frames else { continue }
                            let pa = Double(wa.probs[fa * S + a])
                            let pb = Double(wb.probs[fb * S + b])
                            dot += pa * pb
                            normA += pa * pa
                            normB += pb * pb
                            coAct += min(pa, pb) * dt
                        }
                        let denom = sqrt(normA * normB)
                        simMatrix[a * S + b] = denom > 1e-6 ? (dot / denom) : 0.0
                        coActiveMatrix[a * S + b] = coAct
                    }
                }

                // Exact Hungarian assignment on S×S (S=8) maximizing overlap cosine similarity.
                let scale = 10_000.0
                var cost = [Int](repeating: Int(scale), count: S * S)
                for a in 0..<S {
                    for b in 0..<S {
                        cost[a * S + b] = Int(((1.0 - simMatrix[a * S + b]) * scale).rounded())
                    }
                }
                let assign = Self.solveHungarian(costSquare: cost, n: S)
                for a in wa.activeSlots {
                    let b = assign[a]
                    guard wb.activeSlots.contains(b) else { continue }
                    if simMatrix[a * S + b] >= 0.60 && coActiveMatrix[a * S + b] >= 1.5 {
                        let keyA = "\(wa.index):\(a)"
                        let keyB = "\(wb.index):\(b)"
                        // Guard against merging a contaminated slot (e.g. two similar voices merged
                        // inside one window) by requiring WeSpeaker embedding agreement when available.
                        if let eA = cleanEmbeddings[keyA]?.emb, let eB = cleanEmbeddings[keyB]?.emb {
                            if cosineSimilarity(eA, eB) >= 0.55 {
                                union(keyA, keyB)
                            }
                        } else {
                            union(keyA, keyB)
                        }
                    }
                }
            }
        }

        // Step C: Build deterministic chains with clean-speech-weighted centroid embeddings & occupied windows.
        struct Chain {
            let root: String
            var members: [String]
            var windows: Set<Int>
            var embedding: [Float]?
            var cleanSeconds: Double
        }

        var grouped: [String: [String]] = [:]
        for node in allNodes {
            grouped[find(node), default: []].append(node)
        }
        let chains: [Chain] = grouped.keys.sorted().map { root in
            let members = grouped[root]!.sorted()
            var winSet: Set<Int> = []
            var weightedSum: [Float] = []
            var totalClean = 0.0
            for m in members {
                if let w = Int(m.split(separator: ":")[0]) { winSet.insert(w) }
                totalClean += cleanSpeechSeconds[m] ?? 0
                if let (emb, sec) = cleanEmbeddings[m] {
                    if weightedSum.isEmpty { weightedSum = [Float](repeating: 0, count: emb.count) }
                    let w = Float(sec)
                    for i in 0..<emb.count { weightedSum[i] += emb[i] * w }
                }
            }
            let centroid = weightedSum.isEmpty ? nil : l2Normalize(weightedSum)
            return Chain(root: root, members: members, windows: winSet, embedding: centroid, cleanSeconds: totalClean)
        }

        // Step D: Deterministic constrained average-linkage AHC over strong chains (cleanSeconds >= 5.0 s).
        struct Cluster {
            var chains: [Chain]
            var windows: Set<Int>
            var embeddings: [(emb: [Float], weight: Double)]
            var totalClean: Double
        }

        var strongClusters: [Cluster] = []
        var weakChains: [Chain] = []
        for ch in chains {
            if let emb = ch.embedding, ch.cleanSeconds >= 5.0 {
                strongClusters.append(Cluster(
                    chains: [ch], windows: ch.windows,
                    embeddings: [(emb, ch.cleanSeconds)], totalClean: ch.cleanSeconds))
            } else {
                weakChains.append(ch)
            }
        }

        let mergeThreshold: Float = 0.60
        while strongClusters.count > 1 {
            var bestI = -1
            var bestJ = -1
            var bestSim: Float = mergeThreshold
            for i in 0..<strongClusters.count {
                for j in (i + 1)..<strongClusters.count {
                    // Cannot-link constraint: two chains sharing a window came from distinct local slots.
                    if !strongClusters[i].windows.isDisjoint(with: strongClusters[j].windows) { continue }
                    // Average-linkage cosine similarity across chain embeddings.
                    var simSum: Float = 0
                    var pairs = 0
                    for ea in strongClusters[i].embeddings {
                        for eb in strongClusters[j].embeddings {
                            simSum += cosineSimilarity(ea.emb, eb.emb)
                            pairs += 1
                        }
                    }
                    let avgSim = pairs > 0 ? simSum / Float(pairs) : -1
                    if avgSim > bestSim {
                        bestSim = avgSim
                        bestI = i
                        bestJ = j
                    }
                }
            }
            guard bestI >= 0, bestJ >= 0 else { break }
            strongClusters[bestI].chains.append(contentsOf: strongClusters[bestJ].chains)
            strongClusters[bestI].windows.formUnion(strongClusters[bestJ].windows)
            strongClusters[bestI].embeddings.append(contentsOf: strongClusters[bestJ].embeddings)
            strongClusters[bestI].totalClean += strongClusters[bestJ].totalClean
            strongClusters.remove(at: bestJ)
        }

        // Attach smaller chains (>= 0.52 cosine to an allowed cluster), else promote only if cleanSeconds >= 2.0 s.
        for ch in weakChains {
            if let emb = ch.embedding {
                var bestIdx = -1
                var bestSim: Float = 0.52
                for i in 0..<strongClusters.count {
                    if !strongClusters[i].windows.isDisjoint(with: ch.windows) { continue }
                    let centroid = averageNormalizedEmbedding(strongClusters[i].embeddings.map(\.emb))
                    if let centroid {
                        let sim = cosineSimilarity(emb, centroid)
                        if sim > bestSim {
                            bestSim = sim
                            bestIdx = i
                        }
                    }
                }
                if bestIdx >= 0 {
                    strongClusters[bestIdx].chains.append(ch)
                    strongClusters[bestIdx].windows.formUnion(ch.windows)
                    strongClusters[bestIdx].embeddings.append((emb, ch.cleanSeconds))
                    strongClusters[bestIdx].totalClean += ch.cleanSeconds
                    continue
                }
            }
            if ch.cleanSeconds >= 2.0 {
                let embs = ch.embedding.map { [($0, ch.cleanSeconds)] } ?? []
                strongClusters.append(Cluster(
                    chains: [ch], windows: ch.windows, embeddings: embs, totalClean: ch.cleanSeconds))
            }
        }

        // Map every local node -> global speaker index (ordered deterministically by earliest appearance).
        var localToGlobal: [String: Int] = [:]
        for (gIdx, cl) in strongClusters.enumerated() {
            for ch in cl.chains {
                for m in ch.members {
                    localToGlobal[m] = gIdx
                }
            }
        }

        let totalFrames = Int(ceil(totalSec / dt)) + 1
        let G = max(1, strongClusters.count)
        var globalProbs = [Float](repeating: 0, count: totalFrames * G)
        let globalIDs = (0..<G).map { "SPEAKER_\(String(format: "%02d", $0))" }

        for wr in windows {
            let startF = max(0, Int(round((wr.coreStart - wr.winStart) / dt)))
            let endF = min(wr.frames, Int(round((wr.coreEnd - wr.winStart) / dt)))
            guard startF < endF else { continue }
            for f in startF..<endF {
                let globalTime = wr.winStart + Double(f) * dt
                let gf = Int(round(globalTime / dt))
                guard gf >= 0 && gf < totalFrames else { continue }
                for slot in wr.activeSlots {
                    guard let gIdx = localToGlobal["\(wr.index):\(slot)"] else { continue }
                    let p = wr.probs[f * cfg.numSpeakers + slot]
                    globalProbs[gf * G + gIdx] = max(globalProbs[gf * G + gIdx], p)
                }
            }
        }

        var matrix = SpeakerProbabilityMatrix(
            speakerIDs: globalIDs, frameDurationSeconds: dt, probabilities: globalProbs)

        // Step E: Leave-one-out WeSpeaker turn verification (eliminates within-window male/male ping-pong!).
        var embMap: [String: [Float]] = [:]
        if hasEmbedder && G >= 2 {
            let verified = await verifyLongTurnsWithEmbeddings(
                audio: audio, matrix: matrix, embedManager: embedManager)
            matrix = verified.matrix
            embMap = verified.embeddings
            let rescued = await splitCollapsedLongTurns(
                audio: audio, matrix: matrix, embeddings: embMap,
                embedManager: embedManager, computeUnits: computeUnits)
            matrix = rescued.matrix
            embMap = rescued.embeddings
        } else {
            for (g, cl) in strongClusters.enumerated() {
                if let avg = averageNormalizedEmbedding(cl.embeddings.map(\.emb)) {
                    embMap[globalIDs[g]] = avg
                }
            }
        }

        let segs = extractHysteresisSegments(from: matrix)
        return MeetingDiarizationOutput(
            engine: .nemotron3Rolling,
            segments: segs,
            matrix: matrix,
            speakerEmbeddings: embMap,
            processingSeconds: Date().timeIntervalSince(t0)
        )
    }

    // MARK: - Clean Non-Overlapping Speech Extraction & Leave-One-Out Turn Verification

    /// Extracts strictly non-overlapping clean speech for `targetSlot` (`P[t,s] >= 0.6` and every
    /// other speaker `<= 0.2`, runs >= 0.5 s trimmed 50 ms each end), concatenated longest-first up
    /// to `maxSeconds` so WeSpeaker sees real continuous speech without tiling artifacts.
    private static func extractCleanConcatenatedSpeech(
        audio: [Float],
        probs: [Float],
        frameCount: Int,
        numSpeakers: Int,
        targetSlot: Int,
        frameSeconds: Double,
        startFrame: Int = 0,
        endFrame: Int? = nil,
        maxSeconds: Double = 12.0,
        minTargetProb: Float = 0.60,
        maxOtherProb: Float = 0.20,
        minRunSeconds: Double = 0.50
    ) -> (samples: [Float], cleanSeconds: Double) {
        let fLo = max(0, startFrame)
        let fHi = min(frameCount, endFrame ?? frameCount)
        guard fHi > fLo else { return ([], 0) }

        var runs: [(s0: Int, s1: Int)] = []
        var runStart: Int?
        for f in fLo..<fHi {
            let base = f * numSpeakers
            let pTarget = probs[base + targetSlot]
            var clean = pTarget >= minTargetProb
            if clean {
                for other in 0..<numSpeakers where other != targetSlot {
                    if probs[base + other] > maxOtherProb {
                        clean = false
                        break
                    }
                }
            }
            if clean {
                if runStart == nil { runStart = f }
            } else if let rs = runStart {
                let dur = Double(f - rs) * frameSeconds
                if dur >= minRunSeconds { runs.append((rs, f)) }
                runStart = nil
            }
        }
        if let rs = runStart {
            let dur = Double(fHi - rs) * frameSeconds
            if dur >= minRunSeconds { runs.append((rs, fHi)) }
        }
        guard !runs.isEmpty else { return ([], 0) }

        // Sort longest runs first (deterministic tie-break by start frame).
        runs.sort { a, b in
            let la = a.s1 - a.s0, lb = b.s1 - b.s0
            return la != lb ? la > lb : a.s0 < b.s0
        }

        let trimFrames = max(1, Int(round(0.05 / frameSeconds)))
        let maxSamples = Int(maxSeconds * Double(sr))
        var concat: [Float] = []
        concat.reserveCapacity(min(maxSamples, sr * 12))
        var totalCleanSec = 0.0

        for run in runs {
            let a = run.s0 + trimFrames
            let b = run.s1 - trimFrames
            guard b > a else { continue }
            let dur = Double(b - a) * frameSeconds
            totalCleanSec += dur
            if concat.count < maxSamples {
                let s0 = max(0, Int(round(Double(a) * frameSeconds * Double(sr))))
                let s1 = min(audio.count, Int(round(Double(b) * frameSeconds * Double(sr))))
                if s1 > s0 {
                    let take = min(s1 - s0, maxSamples - concat.count)
                    concat.append(contentsOf: audio[s0..<(s0 + take)])
                }
            }
        }
        return (concat, totalCleanSec)
    }

    private static func embedConcatenatedAudio(
        _ samples: [Float],
        using manager: OfflineDiarizerManager,
        minDuration: Double = 1.5
    ) async -> [Float]? {
        let dur = Double(samples.count) / Double(sr)
        guard dur >= minDuration else { return nil }
        guard let embs = try? await manager.embedSpans(
            audioSource: ArrayAudioSampleSource(samples: samples),
            spans: [0.0..<dur]),
            let first = embs.first, !first.isEmpty
        else { return nil }
        return l2Normalize(SpeakerVoiceprintStore.sanitizeWeSpeaker(first))
    }

    /// Leave-one-out WeSpeaker turn verification (§3):
    /// Detects within-window speaker swaps / male-male ping-pong on turns >= 2.5 s by embedding
    /// each turn's clean audio and comparing against leave-one-out centroids of every speaker with
    /// >= 6 s of clean speech. Moves frames in `P[t,s]` only when another speaker beats current by
    /// >= 0.09 cosine AND scores >= 0.50.
    private static func verifyLongTurnsWithEmbeddings(
        audio: [Float],
        matrix: SpeakerProbabilityMatrix,
        embedManager: OfflineDiarizerManager,
        minTurnSeconds: Double = 3.0,
        minCentroidSeconds: Double = 10.0,
        margin: Float = 0.16,
        minAcceptScore: Float = 0.62
    ) async -> (matrix: SpeakerProbabilityMatrix, embeddings: [String: [Float]]) {
        let F = matrix.numFrames
        let S = matrix.numSpeakers
        let dt = matrix.frameDurationSeconds
        guard F > 0, S >= 2 else { return (matrix, [:]) }

        // Build dominant-speaker turns from smoothed argmax.
        struct TurnInfo {
            let speaker: Int
            let startFrame: Int
            let endFrame: Int
            var embedding: [Float]?
            var cleanSeconds: Double
        }

        var dominant = [Int](repeating: -1, count: F)
        for f in 0..<F {
            var bestS = -1
            var bestP: Float = 0.35
            let base = f * S
            for s in 0..<S {
                let p = matrix.probabilities[base + s]
                if p > bestP {
                    bestP = p
                    bestS = s
                }
            }
            dominant[f] = bestS
        }

        // Smooth brief <= 0.35 s gaps inside a speaker's turn.
        let bridgeFrames = Int(round(0.35 / dt))
        var lastActiveSpk = -1
        var lastActiveFrame = -1
        for f in 0..<F {
            if dominant[f] >= 0 {
                if dominant[f] == lastActiveSpk && lastActiveFrame >= 0 && (f - lastActiveFrame) <= bridgeFrames {
                    for g in (lastActiveFrame + 1)..<f { dominant[g] = lastActiveSpk }
                }
                lastActiveSpk = dominant[f]
                lastActiveFrame = f
            }
        }

        var turns: [TurnInfo] = []
        var curSpk = -1
        var curStart = 0
        for f in 0..<F {
            if dominant[f] != curSpk {
                if curSpk >= 0 {
                    let dur = Double(f - curStart) * dt
                    if dur >= minTurnSeconds {
                        turns.append(TurnInfo(speaker: curSpk, startFrame: curStart, endFrame: f, embedding: nil, cleanSeconds: 0))
                    }
                }
                curSpk = dominant[f]
                curStart = f
            }
        }
        if curSpk >= 0 && Double(F - curStart) * dt >= minTurnSeconds {
            turns.append(TurnInfo(speaker: curSpk, startFrame: curStart, endFrame: F, embedding: nil, cleanSeconds: 0))
        }

        // Embed each qualifying turn using its own clean frames.
        for i in 0..<turns.count {
            let t = turns[i]
            let (clean, sec) = extractCleanConcatenatedSpeech(
                audio: audio, probs: matrix.probabilities, frameCount: F, numSpeakers: S,
                targetSlot: t.speaker, frameSeconds: dt,
                startFrame: t.startFrame, endFrame: t.endFrame, maxSeconds: 10.0)
            turns[i].cleanSeconds = sec
            if sec >= 1.8 {
                turns[i].embedding = await embedConcatenatedAudio(clean, using: embedManager)
            }
        }

        // Evaluate each embedded turn against leave-one-out speaker centroids.
        var updatedProbs = matrix.probabilities
        var reassigned = 0
        for i in 0..<turns.count {
            guard let turnEmb = turns[i].embedding else { continue }
            let cur = turns[i].speaker

            // Compute leave-one-out centroids for all speakers with >= minCentroidSeconds of OTHER clean speech.
            var centroids: [Int: [Float]] = [:]
            for s in 0..<S {
                var sum: [Float] = []
                var totSec = 0.0
                for j in 0..<turns.count where j != i && turns[j].speaker == s {
                    guard let e = turns[j].embedding else { continue }
                    if sum.isEmpty { sum = [Float](repeating: 0, count: e.count) }
                    let w = Float(turns[j].cleanSeconds)
                    for k in 0..<e.count { sum[k] += e[k] * w }
                    totSec += turns[j].cleanSeconds
                }
                if totSec >= minCentroidSeconds && !sum.isEmpty {
                    centroids[s] = l2Normalize(sum)
                }
            }

            guard let curCentroid = centroids[cur] else { continue }
            let curScore = cosineSimilarity(turnEmb, curCentroid)
            var bestOther = -1
            var bestOtherScore: Float = -1
            for s in 0..<S where s != cur {
                if let c = centroids[s] {
                    let sc = cosineSimilarity(turnEmb, c)
                    if sc > bestOtherScore {
                        bestOtherScore = sc
                        bestOther = s
                    }
                }
            }

            if bestOther >= 0 && bestOtherScore >= minAcceptScore && (bestOtherScore - curScore) >= margin {
                // Move this turn's probabilities from `cur` column to `bestOther` column!
                for f in turns[i].startFrame..<turns[i].endFrame {
                    let base = f * S
                    let pCur = updatedProbs[base + cur]
                    if pCur > 0.25 {
                        updatedProbs[base + bestOther] = max(updatedProbs[base + bestOther], pCur)
                        updatedProbs[base + cur] = min(updatedProbs[base + cur], 0.05)
                    }
                }
                reassigned += 1
            }
        }
        if reassigned > 0 {
            Log.info("meeting-diarizer: WeSpeaker turn check reassigned \(reassigned) long turn(s)")
        }

        // Compute final speaker embeddings map.
        var embMap: [String: [Float]] = [:]
        for s in 0..<S {
            let embs = turns.filter { $0.speaker == s }.compactMap(\.embedding)
            if let avg = averageNormalizedEmbedding(embs) {
                embMap[matrix.speakerIDs[s]] = avg
            } else {
                // Short-turn speaker fallback (e.g. a moderator/operator rejoining briefly for
                // 1.5–4 s turns): concatenate ALL clean frames across the slice so cross-slice
                // stitching and voiceprint matching never lose speaker identity.
                let (cleanAll, _) = extractCleanConcatenatedSpeech(
                    audio: audio, probs: updatedProbs, frameCount: F, numSpeakers: S,
                    targetSlot: s, frameSeconds: dt,
                    startFrame: 0, endFrame: F, maxSeconds: 12.0)
                if let emb = await embedConcatenatedAudio(cleanAll, using: embedManager, minDuration: 0.8) {
                    embMap[matrix.speakerIDs[s]] = emb
                } else {
                    let (relaxedAll, _) = extractCleanConcatenatedSpeech(
                        audio: audio, probs: updatedProbs, frameCount: F, numSpeakers: S,
                        targetSlot: s, frameSeconds: dt,
                        startFrame: 0, endFrame: F, maxSeconds: 12.0,
                        minTargetProb: 0.42, maxOtherProb: 0.30, minRunSeconds: 0.30)
                    if let emb = await embedConcatenatedAudio(relaxedAll, using: embedManager, minDuration: 0.7) {
                        embMap[matrix.speakerIDs[s]] = emb
                    }
                }
            }
        }

        let newMatrix = SpeakerProbabilityMatrix(
            speakerIDs: matrix.speakerIDs, frameDurationSeconds: dt, probabilities: updatedProbs)
        return (newMatrix, embMap)
    }

    // MARK: - Long-Turn Multi-Speaker Collapse Rescue

    struct LongTurnCandidate: Equatable, Sendable {
        let speakerIndex: Int
        let startFrame: Int
        let endFrame: Int
        let activeSeconds: Double
        /// True when the entire matrix only had 1 speaker slot (skip the pre-screen gate).
        let isSingleSpeakerMatrix: Bool
    }

    /// Finds long continuous single-speaker spans that could hide a multi-speaker collapse:
    /// - Single-speaker matrix (`S == 1`, active speech `>= minSingleSpeakerSeconds`): returns the
    ///   active speech extent tiled into `<= maxTileSeconds` windows.
    /// - Multi-speaker matrix (`S >= 2`): returns dominant-speaker turns `>= minMultiSpeakerTurnSeconds`
    ///   (bridging brief pauses `<= 1.5 s`).
    static func detectLongTurnCandidates(
        matrix: SpeakerProbabilityMatrix,
        minSingleSpeakerSeconds: Double = 10.0,
        minMultiSpeakerTurnSeconds: Double = 14.0,
        maxTileSeconds: Double = 60.0
    ) -> [LongTurnCandidate] {
        let F = matrix.numFrames
        let S = matrix.numSpeakers
        let dt = matrix.frameDurationSeconds
        guard F > 0, S > 0, dt > 0 else { return [] }

        if S == 1 {
            var firstActive = -1
            var lastActive = -1
            var activeFrames = 0
            for f in 0..<F where matrix.probabilities[f] >= 0.35 {
                if firstActive < 0 { firstActive = f }
                lastActive = f + 1
                activeFrames += 1
            }
            let activeSec = Double(activeFrames) * dt
            guard firstActive >= 0, activeSec >= minSingleSpeakerSeconds else { return [] }
            let padFrames = Int(round(0.5 / dt))
            let spanStart = max(0, firstActive - padFrames)
            let spanEnd = min(F, lastActive + padFrames)
            let tileFrames = max(1, Int(round(maxTileSeconds / dt)))
            var out: [LongTurnCandidate] = []
            var f0 = spanStart
            while f0 < spanEnd {
                let f1 = min(spanEnd, f0 + tileFrames)
                var tileActive = 0
                for f in f0..<f1 where matrix.probabilities[f] >= 0.35 { tileActive += 1 }
                if Double(tileActive) * dt >= minSingleSpeakerSeconds {
                    out.append(LongTurnCandidate(
                        speakerIndex: 0, startFrame: f0, endFrame: f1,
                        activeSeconds: Double(tileActive) * dt, isSingleSpeakerMatrix: true))
                }
                f0 = f1
            }
            return out
        }

        // Scan each speaker slot's own continuous activity (bridging pauses up to 2.0 s, matching
        // `MeetingSpeakerAttribution.Config.maxSameSpeakerPauseSeconds`), so a brief contested
        // overlap where another slot flickers above `s` while `s` stays active never hides a
        // collapsed long turn.
        let bridgeFrames = Int(round(2.0 / dt))
        var out: [LongTurnCandidate] = []
        for s in 0..<S {
            var active = [Bool](repeating: false, count: F)
            for f in 0..<F where matrix.probabilities[f * S + s] >= 0.35 {
                active[f] = true
            }
            var lastOn = -1
            for f in 0..<F where active[f] {
                if lastOn >= 0 && (f - lastOn) <= bridgeFrames {
                    for g in (lastOn + 1)..<f { active[g] = true }
                }
                lastOn = f
            }
            var curStart = -1
            func flush(_ endF: Int) {
                guard curStart >= 0 else { return }
                let dur = Double(endF - curStart) * dt
                if dur >= minMultiSpeakerTurnSeconds {
                    var act = 0
                    for f in curStart..<endF where matrix.probabilities[f * S + s] >= 0.35 { act += 1 }
                    let actSec = Double(act) * dt
                    if actSec >= minSingleSpeakerSeconds {
                        out.append(LongTurnCandidate(
                            speakerIndex: s, startFrame: curStart, endFrame: endF,
                            activeSeconds: actSec, isSingleSpeakerMatrix: false))
                    }
                }
                curStart = -1
            }
            for f in 0..<F {
                if active[f] {
                    if curStart < 0 { curStart = f }
                } else if curStart >= 0 {
                    flush(f)
                }
            }
            flush(F)
        }
        return out.sorted {
            $0.startFrame != $1.startFrame ? $0.startFrame < $1.startFrame : $0.speakerIndex < $1.speakerIndex
        }
    }

    /// Pure, deterministic splicer: validates a sub-turn diarization result (`subMatrix` +
    /// `subEmbeddings`), merges acoustically identical sub-speakers (`cosine >= sameSpeakerCosine`)
    /// and folds tiny `< minSubSpeakerSeconds` blips so single speakers never over-split, then
    /// splices any verified `>= 2`-speaker split into `matrix` and `embMap`.
    static func spliceSubTurnSplit(
        into matrix: SpeakerProbabilityMatrix,
        embMap: [String: [Float]],
        candidate: LongTurnCandidate,
        subOriginSeconds: Double,
        subMatrix: SpeakerProbabilityMatrix,
        subEmbeddings: [String: [Float]],
        minSubSpeakerSeconds: Double = 0.7,
        sameSpeakerCosine: Float = 0.65,
        globalMatchCosine: Float = 0.58
    ) -> (matrix: SpeakerProbabilityMatrix, embeddings: [String: [Float]], didSplit: Bool) {
        let subS = subMatrix.numSpeakers
        let subF = subMatrix.numFrames
        let subDt = subMatrix.frameDurationSeconds
        guard subS >= 2, subF > 0, subDt > 0, matrix.numFrames > 0, matrix.numSpeakers > 0 else {
            return (matrix, embMap, false)
        }

        let dt = matrix.frameDurationSeconds
        let candStartSec = Double(candidate.startFrame) * dt
        let candEndSec = Double(candidate.endFrame) * dt

        // 1. Compute active speech seconds per sub-slot inside [candStartSec, candEndSec].
        var subDur = [Double](repeating: 0, count: subS)
        for sf in 0..<subF {
            let t = subOriginSeconds + (Double(sf) + 0.5) * subDt
            guard t >= candStartSec && t <= candEndSec else { continue }
            let base = sf * subS
            for s in 0..<subS where subMatrix.probabilities[base + s] >= 0.35 {
                subDur[s] += subDt
            }
        }

        // Order sub-slots longest-first for deterministic cluster roots.
        let orderedSub = (0..<subS).filter { subDur[$0] > 0 }.sorted {
            subDur[$0] != subDur[$1] ? subDur[$0] > subDur[$1] : $0 < $1
        }
        guard let dominantSub = orderedSub.first else { return (matrix, embMap, false) }

        var normSubEmb: [Int: [Float]] = [:]
        for s in orderedSub {
            if let raw = subEmbeddings[subMatrix.speakerIDs[s]], !raw.isEmpty {
                let u = l2Normalize(raw)
                if !u.isEmpty { normSubEmb[s] = u }
            }
        }

        // 2. Fold tiny < minSubSpeakerSeconds blips and merge acoustically identical sub-speakers.
        var subToCluster = [Int: Int]()
        var clusters: [(id: Int, members: [Int], duration: Double, emb: [Float]?)] = []
        for s in orderedSub {
            if subDur[s] < minSubSpeakerSeconds {
                subToCluster[s] = 0 // folded into dominant cluster below
                continue
            }
            if let u = normSubEmb[s] {
                var bestC = -1
                var bestSim: Float = sameSpeakerCosine
                for (cIdx, cl) in clusters.enumerated() {
                    if let ce = cl.emb, ce.count == u.count {
                        let sim = cosineSimilarity(u, ce)
                        if sim >= bestSim { bestSim = sim; bestC = cIdx }
                    }
                }
                if bestC >= 0 {
                    clusters[bestC].members.append(s)
                    clusters[bestC].duration += subDur[s]
                    let allEmbs = clusters[bestC].members.compactMap { normSubEmb[$0] }
                    clusters[bestC].emb = averageNormalizedEmbedding(allEmbs)
                    subToCluster[s] = bestC
                    continue
                }
            }
            let cIdx = clusters.count
            clusters.append((id: cIdx, members: [s], duration: subDur[s], emb: normSubEmb[s]))
            subToCluster[s] = cIdx
        }
        if clusters.count < 2 {
            return (matrix, embMap, false)
        }
        for s in orderedSub where subDur[s] < minSubSpeakerSeconds {
            subToCluster[s] = subToCluster[dominantSub] ?? 0
        }

        // 3. Map each verified sub-cluster to an existing global speaker column or append a new one.
        var newSpeakerIDs = matrix.speakerIDs
        var newEmbMap = embMap
        let curCol = candidate.speakerIndex
        let curId = matrix.speakerIDs[curCol]
        var clusterToGlobalCol = [Int: Int]()
        var usedGlobalCols: Set<Int> = []

        // First pick which sub-cluster keeps `curCol`: best match to `curId` (when multi-speaker
        // matrix has an external centroid for `curId`), else the longest sub-cluster.
        var curClusterIdx = 0
        if !candidate.isSingleSpeakerMatrix, let curEmb = embMap[curId], !curEmb.isEmpty {
            let curUnit = l2Normalize(curEmb)
            var bestScore: Float = -2
            for (cIdx, cl) in clusters.enumerated() {
                if let ce = cl.emb, ce.count == curUnit.count {
                    let sc = cosineSimilarity(ce, curUnit)
                    if sc > bestScore { bestScore = sc; curClusterIdx = cIdx }
                }
            }
        }
        clusterToGlobalCol[curClusterIdx] = curCol
        usedGlobalCols.insert(curCol)
        if candidate.isSingleSpeakerMatrix, let cleanEmb = clusters[curClusterIdx].emb {
            newEmbMap[curId] = cleanEmb
        }

        // Next assign every other sub-cluster to either a matching existing global speaker or a new column.
        for (cIdx, cl) in clusters.enumerated() where clusterToGlobalCol[cIdx] == nil {
            var matchedCol: Int? = nil
            if !candidate.isSingleSpeakerMatrix, let ce = cl.emb {
                var bestCol = -1
                var bestScore: Float = globalMatchCosine
                var secondScore: Float = -1
                for (gCol, gid) in matrix.speakerIDs.enumerated() where !usedGlobalCols.contains(gCol) {
                    guard let ge = embMap[gid], ge.count == ce.count else { continue }
                    let sc = cosineSimilarity(ce, l2Normalize(ge))
                    if sc > bestScore {
                        secondScore = bestScore
                        bestScore = sc
                        bestCol = gCol
                    } else if sc > secondScore {
                        secondScore = sc
                    }
                }
                if bestCol >= 0 && (secondScore < 0 || bestScore - secondScore >= 0.04) {
                    matchedCol = bestCol
                }
            }
            if let matchedCol {
                clusterToGlobalCol[cIdx] = matchedCol
                usedGlobalCols.insert(matchedCol)
            } else {
                // Mint a fresh unique SPEAKER_XX id.
                var nextNum = newSpeakerIDs.count
                var freshId = String(format: "SPEAKER_%02d", nextNum)
                while newSpeakerIDs.contains(freshId) {
                    nextNum += 1
                    freshId = String(format: "SPEAKER_%02d", nextNum)
                }
                let newCol = newSpeakerIDs.count
                newSpeakerIDs.append(freshId)
                clusterToGlobalCol[cIdx] = newCol
                usedGlobalCols.insert(newCol)
                if let ce = cl.emb { newEmbMap[freshId] = ce }
            }
        }

        // 4. Expand probability matrix to `newS` columns and splice [startFrame, endFrame).
        let F = matrix.numFrames
        let oldS = matrix.numSpeakers
        let newS = newSpeakerIDs.count
        var newProbs = [Float](repeating: 0, count: F * newS)
        for f in 0..<F {
            let oldBase = f * oldS
            let newBase = f * newS
            for s in 0..<oldS {
                newProbs[newBase + s] = matrix.probabilities[oldBase + s]
            }
        }

        for f in candidate.startFrame..<min(F, candidate.endFrame) {
            let t = (Double(f) + 0.5) * dt
            let sf = Int(floor((t - subOriginSeconds) / subDt))
            guard sf >= 0 && sf < subF else { continue }
            let subBase = sf * subS
            var clusterMax = [Int: Float]()
            for s in 0..<subS {
                guard let cIdx = subToCluster[s] else { continue }
                let p = subMatrix.probabilities[subBase + s]
                if p > (clusterMax[cIdx] ?? 0) { clusterMax[cIdx] = p }
            }
            let anySubActive = clusterMax.values.contains { $0 >= 0.25 }
            guard anySubActive else { continue }

            let dstBase = f * newS
            // Replace `curCol`'s frame probability with the split probabilities across its clusters.
            newProbs[dstBase + curCol] = clusterMax[curClusterIdx] ?? 0
            for (cIdx, p) in clusterMax where cIdx != curClusterIdx {
                if let gCol = clusterToGlobalCol[cIdx] {
                    newProbs[dstBase + gCol] = max(newProbs[dstBase + gCol], p)
                }
            }
        }

        let updatedMatrix = SpeakerProbabilityMatrix(
            speakerIDs: newSpeakerIDs, frameDurationSeconds: dt, probabilities: newProbs)
        return (updatedMatrix, newEmbMap, true)
    }

    /// Detects long turns where Nemotron 3 collapsed multiple speakers into one slot and rescues
    /// them using cached Offline Sortformer v2.1 (with WeSpeaker divergence pre-screening &
    /// same-speaker cosine verification so single speakers stay 100% intact).
    private static func splitCollapsedLongTurns(
        audio: [Float],
        matrix: SpeakerProbabilityMatrix,
        embeddings: [String: [Float]],
        embedManager: OfflineDiarizerManager,
        computeUnits: MLComputeUnits
    ) async -> (matrix: SpeakerProbabilityMatrix, embeddings: [String: [Float]]) {
        let candidates = detectLongTurnCandidates(matrix: matrix)
        guard !candidates.isEmpty else { return (matrix, embeddings) }

        let dt = matrix.frameDurationSeconds
        let totalSec = Double(audio.count) / Double(sr)
        var curMatrix = matrix
        var curEmbs = embeddings
        var sortformerDiarizer: OfflineSortformerDiarizer? = nil
        var loadedSortformer = false
        var splitCount = 0

        for cand in candidates {
            let startSec = Double(cand.startFrame) * dt
            let endSec = min(totalSec, Double(cand.endFrame) * dt)
            guard endSec - startSec >= 8.0 else { continue }

            // For multi-speaker matrices, check whether another speaker slot contended inside this
            // long turn (>= 0.5 s at p >= 0.35), else run a fast batched WeSpeaker homogeneity
            // pre-screen (~15 ms) so genuine single-speaker monologues skip Sortformer entirely.
            if !cand.isSingleSpeakerMatrix {
                var contentionFrames = 0
                let S = matrix.numSpeakers
                for f in cand.startFrame..<min(matrix.numFrames, cand.endFrame) {
                    let base = f * S
                    guard matrix.probabilities[base + cand.speakerIndex] >= 0.25 else { continue }
                    for other in 0..<S where other != cand.speakerIndex {
                        if matrix.probabilities[base + other] >= 0.25 {
                            contentionFrames += 1
                            break
                        }
                    }
                }
                let hasContention = Double(contentionFrames) * dt >= 0.30
                if !hasContention {
                    let winSec = 3.5
                    var spans: [Range<Double>] = []
                    var t = startSec
                    while t + winSec <= endSec && spans.count < 16 {
                        let f0 = max(cand.startFrame, Int(floor(t / dt)))
                        let f1 = min(cand.endFrame, Int(ceil((t + winSec) / dt)))
                        var active = 0
                        for f in f0..<f1 where matrix.probabilities[f * S + cand.speakerIndex] >= 0.45 {
                            active += 1
                        }
                        if Double(active) * dt >= 2.0 {
                            spans.append(t..<(t + winSec))
                        }
                        t += 3.0
                    }
                    guard spans.count >= 2 else { continue }
                    guard let winEmbs = try? await embedManager.embedSpans(
                        audioSource: ArrayAudioSampleSource(samples: audio),
                        spans: spans),
                        winEmbs.count >= 2
                    else { continue }
                    let units = winEmbs.compactMap { e -> [Float]? in
                        let clean = l2Normalize(SpeakerVoiceprintStore.sanitizeWeSpeaker(e))
                        return clean.isEmpty ? nil : clean
                    }
                    guard units.count >= 2 else { continue }
                    var minCos: Float = 1.0
                    for i in 0..<units.count {
                        for j in (i + 1)..<units.count where units[i].count == units[j].count {
                            let c = cosineSimilarity(units[i], units[j])
                            if c < minCos { minCos = c }
                        }
                    }
                    if minCos >= 0.50 { continue }
                }
            }

            // Lazy-load locally cached Offline Sortformer (zero network calls).
            if !loadedSortformer {
                loadedSortformer = true
                if let sfModels = await MeetingWarmModelCache.shared.offlineSortformerModels(computeUnits: computeUnits) {
                    let d = OfflineSortformerDiarizer(config: .offlineV2_1)
                    d.initialize(models: sfModels)
                    sortformerDiarizer = d
                }
            }

            let padSec = 1.0
            let clipStart = max(0.0, startSec - padSec)
            let clipEnd = min(totalSec, endSec + padSec)
            let s0 = max(0, Int(round(clipStart * Double(sr))))
            let s1 = min(audio.count, Int(round(clipEnd * Double(sr))))
            guard s1 - s0 >= sr * 4 else { continue }
            let clip = Array(audio[s0..<s1])

            var subMatrix: SpeakerProbabilityMatrix?
            var subEmbs: [String: [Float]] = [:]

            if let sf = sortformerDiarizer, let timeline = try? sf.processComplete(clip) {
                let preds = timeline.finalizedPredictions
                let numSpk = sf.config.numSpeakers
                let frameDur = Double(sf.config.frameDurationSeconds)
                let frameCount = numSpk > 0 ? preds.count / numSpk : 0
                var activeSlots: [Int] = []
                for s in 0..<numSpk {
                    if let spk = timeline.speakers[s], !spk.finalizedSegments.isEmpty {
                        activeSlots.append(s)
                    }
                }
                if activeSlots.count >= 2 && frameCount > 0 {
                    let mat = compactProbabilityMatrix(
                        probs: preds, frameCount: frameCount, totalSpeakers: numSpk,
                        activeSlots: activeSlots, frameDurationSeconds: frameDur)
                    for slot in 0..<mat.numSpeakers {
                        let (clean, _) = extractCleanConcatenatedSpeech(
                            audio: clip, probs: mat.probabilities, frameCount: mat.numFrames,
                            numSpeakers: mat.numSpeakers, targetSlot: slot,
                            frameSeconds: mat.frameDurationSeconds, maxSeconds: 10.0,
                            minTargetProb: 0.45, maxOtherProb: 0.30, minRunSeconds: 0.25)
                        if let emb = await embedConcatenatedAudio(clean, using: embedManager, minDuration: 0.6) {
                            subEmbs[mat.speakerIDs[slot]] = emb
                        }
                    }
                    subMatrix = mat
                }
            } else if let vbx = try? await embedManager.process(audio: clip) {
                // Graceful fallback when Offline Sortformer isn't cached locally: PyAnnote + VBx.
                let segs = vbx.segments
                    .filter { $0.endTimeSeconds > $0.startTimeSeconds }
                    .map { (speakerId: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds)) }
                let mat = SpeakerProbabilityMatrix.fromSegments(segs, frameDurationSeconds: 0.01)
                if mat.numSpeakers >= 2 {
                    subMatrix = mat
                    subEmbs = (vbx.speakerDatabase ?? [:]).mapValues { l2Normalize(SpeakerVoiceprintStore.sanitizeWeSpeaker($0)) }
                }
            }

            if let subMatrix {
                let spliced = spliceSubTurnSplit(
                    into: curMatrix, embMap: curEmbs, candidate: cand,
                    subOriginSeconds: clipStart, subMatrix: subMatrix, subEmbeddings: subEmbs)
                if spliced.didSplit {
                    curMatrix = spliced.matrix
                    curEmbs = spliced.embeddings
                    splitCount += 1
                }
            }
        }
        if splitCount > 0 {
            Log.info("meeting-diarizer: long-turn collapse rescue split \(splitCount) collapsed turn(s) -> \(curMatrix.numSpeakers) speaker(s)")
        }
        return (curMatrix, curEmbs)
    }

    private static func compactProbabilityMatrix(
        probs: [Float], frameCount: Int, totalSpeakers: Int, activeSlots: [Int], frameDurationSeconds: Double
    ) -> SpeakerProbabilityMatrix {
        guard frameCount > 0, !activeSlots.isEmpty else {
            return SpeakerProbabilityMatrix(speakerIDs: [], frameDurationSeconds: frameDurationSeconds, probabilities: [])
        }
        let ids = activeSlots.map { "SPEAKER_\(String(format: "%02d", $0))" }
        let S = activeSlots.count
        var compact = [Float](repeating: 0, count: frameCount * S)
        for f in 0..<frameCount {
            let srcBase = f * totalSpeakers
            let dstBase = f * S
            for (i, slot) in activeSlots.enumerated() {
                compact[dstBase + i] = probs[srcBase + slot]
            }
        }
        return SpeakerProbabilityMatrix(speakerIDs: ids, frameDurationSeconds: frameDurationSeconds, probabilities: compact)
    }

    private static func l2Normalize(_ v: [Float]) -> [Float] {
        var normSq: Float = 0
        vDSP_svesq(v, 1, &normSq, vDSP_Length(v.count))
        let norm = max(1e-8, normSq.squareRoot())
        var inv = 1.0 / norm
        var out = [Float](repeating: 0, count: v.count)
        vDSP_vsmul(v, 1, &inv, &out, 1, vDSP_Length(v.count))
        return out
    }

    private static func averageNormalizedEmbedding(_ embs: [[Float]]) -> [Float]? {
        guard let first = embs.first, !first.isEmpty else { return nil }
        let d = first.count
        var sum = [Float](repeating: 0, count: d)
        var count = 0
        for e in embs where e.count == d {
            let norm = l2Normalize(e)
            for i in 0..<d { sum[i] += norm[i] }
            count += 1
        }
        guard count > 0 else { return nil }
        return l2Normalize(sum)
    }

    /// Exact O(n^3) Hungarian algorithm for square `n x n` cost matrices (used for 8x8 overlap slot matching).
    static func solveHungarian(costSquare: [Int], n: Int) -> [Int] {
        guard n > 0 else { return [] }
        let inf = Int.max / 4
        var u = [Int](repeating: 0, count: n + 1)
        var v = [Int](repeating: 0, count: n + 1)
        var p = [Int](repeating: 0, count: n + 1)
        var way = [Int](repeating: 0, count: n + 1)

        for i in 1...n {
            p[0] = i
            var j0 = 0
            var minv = [Int](repeating: inf, count: n + 1)
            var used = [Bool](repeating: false, count: n + 1)
            repeat {
                used[j0] = true
                let i0 = p[j0]
                var delta = inf
                var j1 = 0
                for j in 1...n where !used[j] {
                    let cur = costSquare[(i0 - 1) * n + (j - 1)] - u[i0] - v[j]
                    if cur < minv[j] {
                        minv[j] = cur
                        way[j] = j0
                    }
                    if minv[j] < delta {
                        delta = minv[j]
                        j1 = j
                    }
                }
                for j in 0...n {
                    if used[j] {
                        u[p[j]] += delta
                        v[j] -= delta
                    } else {
                        minv[j] -= delta
                    }
                }
                j0 = j1
            } while p[j0] != 0

            repeat {
                let j1 = way[j0]
                p[j0] = p[j1]
                j0 = j1
            } while j0 != 0
        }

        var ans = [Int](repeating: 0, count: n)
        for j in 1...n where p[j] > 0 {
            ans[p[j] - 1] = j - 1
        }
        return ans
    }

    private static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }
}

// MARK: - Long-Form Word-Timestamped ASR Runner

enum MeetingASREngineID: String, CaseIterable, Codable, Sendable {
    case fluidPro = "fluid-speech-pro"
    case parakeetV3 = "parakeet-v3"
    case parakeetUltra = "parakeet-ultra"
    case parakeetV2 = "parakeet-v2"
    case nemotronLite = "nemotron-lite"
    /// Optional local MLX multilingual engine (Qwen3-ASR-0.6B-8bit) for Hinglish & multilingual meetings.
    case mlxQwen3ASR = "mlx-qwen3-asr"

    var isNativeCoreML: Bool {
        self != .mlxQwen3ASR
    }

    var displayName: String {
        switch self {
        case .fluidPro: return "Fluid Speech Pro (Core ML)"
        case .parakeetV3: return "Parakeet v3 (Core ML)"
        case .parakeetUltra: return "Parakeet Ultra (Core ML)"
        case .parakeetV2: return "Parakeet v2 English (Core ML)"
        case .nemotronLite: return "Nemotron 3.5 Lite (Core ML)"
        case .mlxQwen3ASR: return "Qwen3-ASR 0.6B Multilingual / Hinglish (MLX)"
        }
    }
}

/// Speech unit cut from the union of acoustic energy/VAD and diarizer activity (never dropping
/// diarizer-missed speech!) for turn-guided multilingual ASR (`Qwen3-ASR-0.6B-8bit`).
struct MultilingualSpeechUnit: Codable, Sendable {
    let start: Double
    let end: Double
    let dominantSpeakerId: String
    let purity: Float
}

enum MeetingASRRunner {
    /// The most that is recognized in one go, here and in the MLX script.
    static let longestPieceSeconds = 28.0

    private static let sr = 16_000

    /// Energy-valley chunker: splits long audio into <= `maxChunkSeconds` pieces, picking the
    /// quietest 40 ms window in the final `searchSeconds` of each chunk so words are never cut in half.
    static func splitAtQuietValleys(
        _ samples: [Float],
        maxChunkSeconds: Double = 28.0,
        searchSeconds: Double = 6.0,
        minChunkSeconds: Double = 1.0
    ) -> [(offsetSeconds: Double, samples: [Float])] {
        guard !samples.isEmpty else { return [] }
        let maxLen = Int(maxChunkSeconds * Double(sr))
        if samples.count <= maxLen {
            return [(0.0, samples)]
        }
        let searchLen = Int(searchSeconds * Double(sr))
        let winLen = Int(0.04 * Double(sr))
        let minLen = Int(minChunkSeconds * Double(sr))

        var chunks: [(Double, [Float])] = []
        var start = 0
        while samples.count - start > maxLen {
            let hi = start + maxLen
            let lo = max(start + minLen, hi - searchLen)
            var bestCut = hi
            var bestEnergy = Double.infinity

            let step = 160
            var pos = lo
            while pos + winLen <= hi {
                var e: Float = 0
                samples.withUnsafeBufferPointer { buf in
                    vDSP_svesq(buf.baseAddress! + pos, 1, &e, vDSP_Length(winLen))
                }
                if Double(e) < bestEnergy {
                    bestEnergy = Double(e)
                    bestCut = pos + winLen / 2
                }
                pos += step
            }
            chunks.append((Double(start) / Double(sr), Array(samples[start..<bestCut])))
            start = bestCut
        }
        if start < samples.count {
            chunks.append((Double(start) / Double(sr), Array(samples[start..<samples.count])))
        }
        return chunks
    }

    static func hasSpeechEnergy(_ samples: [Float], thresholdRMS: Float = 0.0035) -> Bool {
        guard !samples.isEmpty else { return false }
        let frame = 320
        let n = samples.count / frame
        guard n > 0 else { return false }
        var active = 0
        samples.withUnsafeBufferPointer { buf in
            for f in 0..<n {
                var rms: Float = 0
                vDSP_rmsqv(buf.baseAddress! + f * frame, 1, &rms, vDSP_Length(frame))
                if rms >= thresholdRMS {
                    active += 1
                    if active >= 3 { return }
                }
            }
        }
        return active >= 3
    }

    /// Scans 16 kHz mono audio in 20 ms frames and returns the total active duration (in seconds)
    /// plus merged, padded sample ranges where RMS meets `thresholdRMS`. Nothing in `skipping` (in
    /// order, not overlapping) counts. Reads `samples` in place: they can be hours long.
    static func activeAudioSpans(
        _ samples: [Float],
        thresholdRMS: Float = 0.008,
        mergeGapSeconds: Double = 0.8,
        padSeconds: Double = 0.3,
        skipping: [Range<Int>] = []
    ) -> (activeSeconds: Double, spans: [(startSample: Int, endSample: Int)]) {
        (try? activeAudioSpans(
            in: MeetingAudioTrack(samples: samples), thresholdRMS: thresholdRMS, mergeGapSeconds: mergeGapSeconds,
            padSeconds: padSeconds, skipping: skipping)) ?? (activeSeconds: 0, spans: [])
    }

    /// The same for a track that may be on disk, a chunk at a time.
    static func activeAudioSpans(
        in track: MeetingAudioTrack,
        thresholdRMS: Float = 0.008,
        mergeGapSeconds: Double = 0.8,
        padSeconds: Double = 0.3,
        skipping: [Range<Int>] = []
    ) throws -> (activeSeconds: Double, spans: [(startSample: Int, endSample: Int)]) {
        let frame = 320 // 20 ms at 16 kHz
        let n = track.count / frame
        guard n > 0 else { return (0, []) }

        let padFrames = max(0, Int((padSeconds / 0.02).rounded()))
        let mergeGapFrames = max(0, Int((mergeGapSeconds / 0.02).rounded()))

        var activeFrames = 0
        var rawRanges: [(start: Int, end: Int)] = []
        var curStart: Int? = nil
        var nextSkip = 0

        try track.forEachChunk(in: 0..<(n * frame), frames: frame * 200) { chunk, start in
            let first = start / frame
            for f in first..<(first + chunk.count / frame) {
                var rms: Float = 0
                while nextSkip < skipping.count, skipping[nextSkip].upperBound <= f * frame { nextSkip += 1 }
                let isSkipped = nextSkip < skipping.count && skipping[nextSkip].lowerBound < (f + 1) * frame
                if !isSkipped { vDSP_rmsqv(chunk.baseAddress! + (f - first) * frame, 1, &rms, vDSP_Length(frame)) }
                if rms >= thresholdRMS {
                    activeFrames += 1
                    if curStart == nil { curStart = f }
                } else if let s = curStart {
                    rawRanges.append((s, f))
                    curStart = nil
                }
            }
        }
        if let s = curStart {
            rawRanges.append((s, n))
        }
        guard !rawRanges.isEmpty else { return (0, []) }

        var merged: [(start: Int, end: Int)] = []
        for r in rawRanges {
            let s = max(0, r.start - padFrames)
            let e = min(n, r.end + padFrames)
            if let last = merged.last, s <= last.end + mergeGapFrames {
                merged[merged.count - 1].end = max(last.end, e)
            } else {
                merged.append((s, e))
            }
        }
        var spans = merged.map { (startSample: $0.start * frame, endSample: min(track.count, $0.end * frame)) }
        if !skipping.isEmpty {
            // Padding and merged gaps can reach back into what was skipped.
            spans = MusicSuppressor.subtracting(skipping, from: spans.map { $0.startSample..<$0.endSample })
                .map { (startSample: $0.lowerBound, endSample: $0.upperBound) }
        }
        return (Double(activeFrames) * 0.02, spans)
    }

    /// Extracts a compact (<= `maxProbeSeconds`) probe audio buffer from the active spans of a
    /// system-audio track so long sessions can verify in ~100 ms whether system audio contains
    /// genuine remote speech versus brief macOS chimes, sound effects, or instrumental audio.
    static func buildSystemSpeechProbeBuffer(
        _ samples: [Float],
        thresholdRMS: Float = 0.008,
        maxProbeSeconds: Double = 25.0,
        skipping: [Range<Int>] = []
    ) -> (activeSeconds: Double, probeSamples: [Float]) {
        (try? buildSystemSpeechProbeBuffer(
            in: MeetingAudioTrack(samples: samples), thresholdRMS: thresholdRMS, maxProbeSeconds: maxProbeSeconds,
            skipping: skipping)) ?? (activeSeconds: 0, probeSamples: [])
    }

    /// The same for a track that may be on disk. Only the probe itself is kept in memory.
    static func buildSystemSpeechProbeBuffer(
        in track: MeetingAudioTrack,
        thresholdRMS: Float = 0.008,
        maxProbeSeconds: Double = 25.0,
        skipping: [Range<Int>] = []
    ) throws -> (activeSeconds: Double, probeSamples: [Float]) {
        let (activeSec, spans) = try activeAudioSpans(in: track, thresholdRMS: thresholdRMS, skipping: skipping)
        guard activeSec >= 0.4, !spans.isEmpty else { return (activeSec, []) }

        let maxSamples = max(sr, Int((maxProbeSeconds * Double(sr)).rounded()))
        let sep = [Float](repeating: 0, count: sr / 4) // 0.25 s silence between stitched spans
        let totalSpanSamples = spans.reduce(0) { $0 + ($1.endSample - $1.startSample) }

        var probe: [Float] = []
        probe.reserveCapacity(min(totalSpanSamples, maxSamples) + sep.count * 6)

        if totalSpanSamples <= maxSamples {
            for (idx, span) in spans.enumerated() {
                if idx > 0 { probe.append(contentsOf: sep) }
                try probe.append(contentsOf: track.read(span.startSample..<span.endSample))
            }
        } else {
            // Sample up to 5 evenly-spaced 5 s windows across the active spans (start -> end).
            let slotCount = 5
            let slotSamples = max(sr, maxSamples / slotCount)
            var cumulative = 0
            var targets: [Int] = []
            for k in 0..<slotCount {
                let frac = Double(k) / Double(max(1, slotCount - 1))
                let offset = Int(frac * Double(max(0, totalSpanSamples - slotSamples)))
                targets.append(offset)
            }
            var targetIdx = 0
            for span in spans {
                let len = span.endSample - span.startSample
                while targetIdx < targets.count && targets[targetIdx] < cumulative + len {
                    let localStart = max(0, targets[targetIdx] - cumulative)
                    let s0 = span.startSample + localStart
                    let s1 = min(span.endSample, s0 + slotSamples)
                    if s1 > s0 {
                        if !probe.isEmpty { probe.append(contentsOf: sep) }
                        try probe.append(contentsOf: track.read(s0..<s1))
                    }
                    targetIdx += 1
                }
                cumulative += len
                if targetIdx >= targets.count { break }
            }
        }
        return (activeSec, probe)
    }

    /// Returns `true` only when the system-audio track contains actual transcribed remote speech
    /// (preventing isolated macOS chimes, music, or SFX in an in-person room recording from
    /// disabling microphone multi-speaker diarization).
    static func systemTrackHasRemoteSpeech(
        sys: MeetingAudioTrack,
        engine: MeetingASREngineID,
        computeUnits: MLComputeUnits,
        musicOnly: [Range<Int>] = []
    ) async throws -> Bool {
        // Lyrics are words too: a song must not pass for somebody on a call.
        let (activeSec, probe) = try buildSystemSpeechProbeBuffer(in: sys, thresholdRMS: 0.008, skipping: musicOnly)
        guard activeSec >= 0.4, !probe.isEmpty else { return false }
        let coreEngine: MeetingASREngineID = engine.isNativeCoreML ? engine : .fluidPro
        do {
            let res = try await transcribeLongForm(
                engine: coreEngine,
                audio: probe,
                channel: .system,
                computeUnits: computeUnits
            )
            let meaningfulWords = res.words.filter { w in
                w.text.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })
            }
            let minWords = sys.durationSeconds < 10.0 ? 1 : 2
            return meaningfulWords.count >= minWords
        } catch {
            // If probe ASR fails unexpectedly, fall back conservatively to active duration check
            // (> 3 s of sustained system audio) rather than silently dropping a real remote call.
            return activeSec >= 3.0
        }
    }

    /// Builds non-overlapping speech units covering the UNION of acoustic speech energy and
    /// `max_s P[t,s] > 0.30` (never dropping diarizer-missed speech!), cut at stable speaker
    /// changes (>= 0.8 s each side), pauses (>= 0.5 s), or <= 20 s max duration.
    static func buildMultilingualSpeechUnits(
        audio: [Float],
        matrix: SpeakerProbabilityMatrix,
        maxUnitSeconds: Double = 20.0
    ) -> [MultilingualSpeechUnit] {
        let totalSec = Double(audio.count) / Double(sr)
        guard totalSec > 0.1 else { return [] }
        let frameSec = 0.02
        let frameSamples = Int(frameSec * Double(sr))
        let numFrames = audio.count / frameSamples
        guard numFrames > 0 else { return [] }

        // 1. Speech mask = energy > floor OR diarizer max prob > 0.30.
        var speechMask = [Bool](repeating: false, count: numFrames)
        audio.withUnsafeBufferPointer { buf in
            for f in 0..<numFrames {
                var rms: Float = 0
                vDSP_rmsqv(buf.baseAddress! + f * frameSamples, 1, &rms, vDSP_Length(frameSamples))
                var active = rms >= 0.008
                if !active && matrix.numSpeakers > 0 && matrix.numFrames > 0 {
                    let t = (Double(f) + 0.5) * frameSec
                    let df = min(matrix.numFrames - 1, max(0, Int(t / matrix.frameDurationSeconds)))
                    let base = df * matrix.numSpeakers
                    for s in 0..<matrix.numSpeakers {
                        if matrix.probabilities[base + s] > 0.30 {
                            active = true
                            break
                        }
                    }
                }
                speechMask[f] = active
            }
        }

        // Convert speech mask into padded, merged regions (pad 0.18 s, merge gaps < 0.50 s).
        var regions: [(start: Double, end: Double)] = []
        var runStart: Int?
        for f in 0..<numFrames {
            if speechMask[f] {
                if runStart == nil { runStart = f }
            } else if let rs = runStart {
                let t0 = max(0.0, Double(rs) * frameSec - 0.18)
                let t1 = min(totalSec, Double(f) * frameSec + 0.18)
                if let last = regions.last, t0 - last.end < 0.50 {
                    regions[regions.count - 1].end = max(last.end, t1)
                } else {
                    regions.append((t0, t1))
                }
                runStart = nil
            }
        }
        if let rs = runStart {
            let t0 = max(0.0, Double(rs) * frameSec - 0.18)
            let t1 = totalSec
            if let last = regions.last, t0 - last.end < 0.50 {
                regions[regions.count - 1].end = max(last.end, t1)
            } else {
                regions.append((t0, t1))
            }
        }

        // 2. Cut regions at stable speaker changes (holding >= 0.8 s) and maxUnitSeconds.
        var units: [MultilingualSpeechUnit] = []
        let holdFrames = max(1, Int(round(0.8 / max(0.01, matrix.frameDurationSeconds))))

        for reg in regions {
            guard reg.end - reg.start >= 0.12 else { continue }
            var cutPoints: [Double] = [reg.start]
            if matrix.numSpeakers >= 2 && matrix.numFrames > 0 {
                let dt = matrix.frameDurationSeconds
                let fLo = max(0, Int(floor(reg.start / dt)))
                let fHi = min(matrix.numFrames - 1, Int(ceil(reg.end / dt)))
                if fHi > fLo + holdFrames * 2 {
                    var dom = [Int](repeating: -1, count: fHi - fLo + 1)
                    for f in fLo...fHi {
                        let base = f * matrix.numSpeakers
                        var bestS = -1
                        var bestP: Float = 0.25
                        for s in 0..<matrix.numSpeakers {
                            let p = matrix.probabilities[base + s]
                            if p > bestP { bestP = p; bestS = s }
                        }
                        dom[f - fLo] = bestS
                    }
                    // Detect stable transitions where left and right windows hold different speakers.
                    var lastCutF = 0
                    var i = holdFrames
                    while i < dom.count - holdFrames {
                        let cur = dom[i]
                        let prev = dom[i - 1]
                        if cur >= 0 && prev >= 0 && cur != prev && (i - lastCutF) >= holdFrames {
                            let leftAgree = (max(0, i - holdFrames)..<i).filter { dom[$0] == prev }.count
                            let rightAgree = (i..<min(dom.count, i + holdFrames)).filter { dom[$0] == cur }.count
                            if Double(leftAgree) >= Double(holdFrames) * 0.70 && Double(rightAgree) >= Double(holdFrames) * 0.70 {
                                cutPoints.append(Double(fLo + i) * dt)
                                lastCutF = i
                                i += holdFrames
                                continue
                            }
                        }
                        i += 1
                    }
                }
            }
            cutPoints.append(reg.end)

            for k in 0..<(cutPoints.count - 1) {
                var uStart = cutPoints[k]
                let uEnd = cutPoints[k + 1]
                while uEnd - uStart > maxUnitSeconds {
                    let subEnd = uStart + maxUnitSeconds
                    units.append(makeSpeechUnit(start: uStart, end: subEnd, matrix: matrix))
                    uStart = subEnd
                }
                if uEnd - uStart >= 0.12 {
                    units.append(makeSpeechUnit(start: uStart, end: uEnd, matrix: matrix))
                }
            }
        }
        return units
    }

    private static func makeSpeechUnit(
        start: Double, end: Double, matrix: SpeakerProbabilityMatrix
    ) -> MultilingualSpeechUnit {
        guard matrix.numSpeakers > 0, matrix.numFrames > 0 else {
            return MultilingualSpeechUnit(start: start, end: end, dominantSpeakerId: "SPEAKER_00", purity: 1.0)
        }
        let means = matrix.meanProbabilities(start: start, end: end)
        let total = means.reduce(0, +)
        var bestS = 0
        var bestV: Float = -1
        for (i, v) in means.enumerated() where v > bestV {
            bestV = v
            bestS = i
        }
        let purity = total > 1e-4 ? (bestV / total) : 0.0
        return MultilingualSpeechUnit(
            start: start, end: end, dominantSpeakerId: matrix.speakerIDs[bestS], purity: purity)
    }

    /// Invokes the optional local MLX Qwen3-ASR-0.6B worker over JSON stdout/stdin if installed.
    static func transcribeWithMLXWorker(
        audioURL: URL,
        units: [MultilingualSpeechUnit],
        matrix: SpeakerProbabilityMatrix,
        channel: MeetingChannel = .mixed,
        attributionConfig: MeetingSpeakerAttribution.Config = .default,
        progress: (@Sendable (String) -> Void)? = nil
    ) throws -> (words: [MeetingWord], processingSeconds: Double)? {
        guard let (pythonPath, scriptPath) = locateMultilingualWorker() else {
            return nil
        }
        let t0 = Date()
        progress?("Transcribing multilingual/Hinglish speech (Qwen3-ASR 0.6B MLX)…")

        let tmpTurns = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-mlx-units-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpTurns) }
        let payload = units.map { [
            "speakerId": $0.dominantSpeakerId,
            "start": $0.start,
            "end": $0.end,
            "purity": Double($0.purity),
        ] as [String: Any] }
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        try reqData.write(to: tmpTurns)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = [scriptPath, "--audio", audioURL.path, "--turns", tmpTurns.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Drain stderr concurrently so HF download progress bars or library warnings (>64 KB)
        // can NEVER deadlock the child process on the stderr pipe buffer.
        let errLock = NSLock()
        var errTail = Data()
        let maxErrBytes = 4096
        PipeDrain.install(on: errPipe.fileHandleForReading) { chunk in
            errLock.lock()
            errTail.append(chunk)
            if errTail.count > maxErrBytes {
                errTail.removeFirst(errTail.count - maxErrBytes)
            }
            errLock.unlock()
        }

        // Watchdog timeout prevents finalization from hanging indefinitely if MLX stalls.
        let totalTurnSeconds = units.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        let timeoutSeconds = max(300.0, totalTurnSeconds * 3.0)
        var didTimeout = false
        let timeoutLock = NSLock()
        let watchdog = DispatchWorkItem {
            timeoutLock.lock()
            didTimeout = true
            timeoutLock.unlock()
            if proc.isRunning {
                proc.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)

        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        watchdog.cancel()
        errPipe.fileHandleForReading.readabilityHandler = nil

        timeoutLock.lock()
        let timedOut = didTimeout
        timeoutLock.unlock()
        if timedOut {
            Log.info("meeting-mlx: worker timed out after \(Int(timeoutSeconds))s; falling back to Core ML")
            return nil
        }
        guard proc.terminationStatus == 0 else {
            errLock.lock()
            let errText = String(decoding: errTail, as: UTF8.self)
            errLock.unlock()
            Log.info("meeting-mlx: worker exited \(proc.terminationStatus): \(errText.suffix(240))")
            return nil
        }

        struct WorkerWord: Decodable {
            let text: String
            let start: Double
            let end: Double
            let speakerId: String
            let confidence: Float?
        }
        struct WorkerOutput: Decodable {
            let words: [WorkerWord]
        }
        let decoded = try JSONDecoder().decode(WorkerOutput.self, from: outData)
        var words = decoded.words.map { w in
            MeetingWord(
                text: w.text, start: w.start, end: w.end,
                confidence: w.confidence ?? 1.0,
                speakerId: w.speakerId, channel: channel,
                // The script spreads them by their length.
                isTimed: false)
        }
        // Refine speaker labels via Viterbi on any impure/overlapping regions.
        if matrix.numSpeakers >= 2 && !words.isEmpty {
            let viterbiWords = MeetingSpeakerAttribution.attribute(
                words: words, matrix: matrix, config: attributionConfig)
            // Preserve high-purity unit labels (>= 0.85), adopt Viterbi on mixed/overlap units.
            for i in 0..<words.count {
                let mid = 0.5 * (words[i].start + words[i].end)
                let unit = units.first { mid >= $0.start && mid <= $0.end }
                if let unit, unit.purity >= 0.85 {
                    words[i].speakerId = unit.dominantSpeakerId
                    words[i].isOverlap = viterbiWords[i].isOverlap
                    words[i].overlapWith = viterbiWords[i].overlapWith.map { others in
                        Set(others + [viterbiWords[i].speakerId]).subtracting([words[i].speakerId]).sorted()
                    }
                } else {
                    words[i].speakerId = viterbiWords[i].speakerId
                    words[i].isOverlap = viterbiWords[i].isOverlap
                    words[i].overlapWith = viterbiWords[i].overlapWith.map { others in
                        Set(others + [viterbiWords[i].speakerId]).subtracting([words[i].speakerId]).sorted()
                    }
                }
            }
        }
        return (words, Date().timeIntervalSince(t0))
    }

    static func locateMultilingualWorker() -> (python: String, script: String)? {
        let fm = FileManager.default
        let envPy = ProcessInfo.processInfo.environment["YAP_MEETING_MLX_PYTHON"]
        let pyCandidates: [String?] = [
            envPy,
            Paths.home.appendingPathComponent(".cache/yap-meeting-eval/.venv/bin/python").path,
            Paths.support.appendingPathComponent("mlx-venv/bin/python").path,
        ]
        guard let py = pyCandidates.compactMap({ $0 }).first(where: { fm.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        let envScript = ProcessInfo.processInfo.environment["YAP_MEETING_MLX_SCRIPT"]
        let scriptCandidates: [String?] = [
            envScript,
            Bundle.main.resourceURL?.appendingPathComponent("meeting-multilingual-asr.py").path,
            Paths.support.appendingPathComponent("scripts/meeting-multilingual-asr.py").path,
        ]
        guard let script = scriptCandidates.compactMap({ $0 }).first(where: { fm.fileExists(atPath: $0) }) else {
            return nil
        }
        return (py, script)
    }

    /// Transcribes long-form audio into word-level timestamped `MeetingWord`s on the native Core ML path.
    static func transcribeLongForm(
        engine: MeetingASREngineID,
        audio: [Float],
        channel: MeetingChannel = .mixed,
        speakerId: String = "SPEAKER_00",
        computeUnits: MLComputeUnits = .cpuAndNeuralEngine,
        progress: (@Sendable (String) -> Void)? = nil,
        onChunkWords: (@Sendable ([MeetingWord]) -> Void)? = nil
    ) async throws -> (words: [MeetingWord], processingSeconds: Double) {
        let t0 = Date()
        guard !audio.isEmpty else { return ([], 0) }

        switch engine {
        case .fluidPro, .parakeetV3, .parakeetUltra, .parakeetV2:
            let manager = try await loadTDTManager(engine: engine, computeUnits: computeUnits, progress: progress)
            let allWords = try await transcribeTDT(
                audio: audio, manager: manager, channel: channel, speakerId: speakerId,
                progress: progress, onChunkWords: onChunkWords)
            return (allWords, Date().timeIntervalSince(t0))

        case .nemotronLite:
            guard #available(macOS 15, *) else {
                throw NSError(domain: "Yap", code: 1, userInfo: [NSLocalizedDescriptionKey: "Nemotron Transcribe Lite requires macOS 15+"])
            }
            progress?("Loading NVIDIA Nemotron 3.5 Transcribe Lite…")
            let models = try await NemotronTranscribeLiteModels.downloadAndLoad(computeUnits: computeUnits)
            let manager = NemotronTranscribeLiteManager(models: models)
            let coreSec = 240.0
            let ctxSec = 8.0
            let totalSec = Double(audio.count) / Double(sr)
            var allWords: [MeetingWord] = []
            var coreStart = 0.0
            var winIndex = 0
            while coreStart < totalSec {
                let coreEnd = min(totalSec, coreStart + coreSec)
                let winStart = max(0.0, coreStart - ctxSec)
                let winEnd = min(totalSec, coreEnd + ctxSec)
                let s0 = Int(winStart * Double(sr))
                let s1 = min(audio.count, Int(winEnd * Double(sr)))
                let slice = Array(audio[s0..<s1])
                progress?("Transcribing window \(winIndex + 1) (Nemotron Lite)…")
                let res = try await manager.transcribe(audio: slice)
                let rawWords = res.words
                for i in 0..<rawWords.count {
                    let wStart = winStart + rawWords[i].start
                    guard wStart >= coreStart && wStart < coreEnd else { continue }
                    let nextStart = (i + 1 < rawWords.count) ? (winStart + rawWords[i + 1].start) : (wStart + 0.35)
                    let wEnd = min(nextStart, wStart + 0.75)
                    allWords.append(MeetingWord(
                        text: rawWords[i].text,
                        start: wStart,
                        end: max(wStart + 0.04, wEnd),
                        confidence: 1.0,
                        speakerId: speakerId,
                        channel: channel
                    ))
                }
                coreStart = coreEnd
                winIndex += 1
            }
            return (allWords, Date().timeIntervalSince(t0))

        case .mlxQwen3ASR:
            // Fallback to Fluid Speech Pro if standalone call lacks worker context.
            return try await transcribeLongForm(
                engine: .fluidPro, audio: audio, channel: channel, speakerId: speakerId,
                computeUnits: computeUnits, progress: progress)
        }
    }

    static func transcribeByDiarizedTurns(
        engine: MeetingASREngineID,
        audio: [Float],
        turns: [(speakerId: String, start: Double, end: Double)],
        padSeconds: Double = 0.35,
        computeUnits: MLComputeUnits = .cpuAndNeuralEngine,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> (words: [MeetingWord], processingSeconds: Double) {
        let t0 = Date()
        guard !audio.isEmpty, !turns.isEmpty else { return ([], 0) }
        let manager = try await loadTDTManager(
            engine: engine.isNativeCoreML && engine != .nemotronLite ? engine : .fluidPro,
            computeUnits: computeUnits, progress: progress)

        var merged: [(speakerId: String, start: Double, end: Double)] = []
        for t in turns.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last,
               last.speakerId == t.speakerId,
               t.start - last.end <= 0.4,
               t.end - last.start <= 25.0
            {
                merged[merged.count - 1].end = max(last.end, t.end)
            } else {
                merged.append(t)
            }
        }

        let totalSec = Double(audio.count) / Double(sr)
        var allWords: [MeetingWord] = []
        for (idx, turn) in merged.enumerated() {
            if idx % 10 == 0 {
                progress?("Transcribing turn \(idx + 1)/\(merged.count)…")
            }
            let winStart = max(0.0, turn.start - padSeconds)
            let winEnd = min(totalSec, turn.end + padSeconds)
            let s0 = Int(winStart * Double(sr))
            let s1 = min(audio.count, Int(winEnd * Double(sr)))
            guard s1 > s0 else { continue }
            var slice = Array(audio[s0..<s1])
            guard hasSpeechEnergy(slice) else { continue }
            if slice.count < sr {
                slice.append(contentsOf: [Float](repeating: 0, count: sr - slice.count))
            }
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            let res = try await manager.transcribe(slice, decoderState: &state)
            let words = extractWords(
                from: res, offsetSeconds: winStart,
                chunkDuration: winEnd - winStart,
                channel: .mixed, speakerId: turn.speakerId)
            for w in words {
                let mid = 0.5 * (w.start + w.end)
                if mid >= turn.start - 0.12 && mid <= turn.end + 0.12 {
                    allWords.append(w)
                }
            }
        }
        allWords.sort { $0.start < $1.start }
        return (allWords, Date().timeIntervalSince(t0))
    }

    /// Loads a preview-only ASR manager where ALL sub-models (preprocessor, encoder, decoder,
    /// joint) run strictly off the Neural Engine (`.cpuAndGPU` / `.cpuOnly`) so hold-to-talk
    /// dictation never experiences ANE contention. Intended to run inside the isolated
    /// `yap-helper meeting-preview` child process.
    static func loadPreviewManager() async throws -> AsrManager {
        if ModelID.fluidPro.isCached {
            let dir = ModelID.fluidProDirectory
            let cpuCfg = MLModelConfiguration(); cpuCfg.computeUnits = .cpuOnly
            let gpuCfg = MLModelConfiguration(); gpuCfg.computeUnits = .cpuAndGPU
            let preprocessor = try MLModel(contentsOf: dir.appendingPathComponent("Preprocessor.mlmodelc"), configuration: cpuCfg)
            let encoder = try MLModel(contentsOf: dir.appendingPathComponent("Encoder.mlmodelc"), configuration: gpuCfg)
            let decoder = try MLModel(contentsOf: dir.appendingPathComponent("Decoder.mlmodelc"), configuration: cpuCfg)
            let joint = try MLModel(contentsOf: dir.appendingPathComponent("JointDecision.mlmodelc"), configuration: cpuCfg)
            let vocabData = try Data(contentsOf: dir.appendingPathComponent("parakeet_v3_vocab.json"))
            let rawVocab = try JSONDecoder().decode([String: String].self, from: vocabData)
            var vocab: [Int: String] = [:]
            for (k, v) in rawVocab { if let id = Int(k) { vocab[id] = v } }
            let models = AsrModels(
                encoder: encoder, preprocessor: preprocessor, decoder: decoder, joint: joint,
                configuration: cpuCfg, vocabulary: vocab, version: .v3)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return manager
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndGPU
        let models = try await AsrModels.downloadAndLoad(
            configuration: cfg, version: .v2, encoderComputeUnits: .cpuAndGPU)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        return manager
    }

    /// Transcribes with an already-loaded TDT manager (lets multi-mic finalization load the model
    /// once instead of once per owned speech region).
    static func transcribeTDT(
        audio: [Float],
        manager: AsrManager,
        channel: MeetingChannel,
        speakerId: String,
        progress: (@Sendable (String) -> Void)? = nil,
        onChunkWords: (@Sendable ([MeetingWord]) -> Void)? = nil
    ) async throws -> [MeetingWord] {
        guard !audio.isEmpty else { return [] }
        let chunks = splitAtQuietValleys(audio, maxChunkSeconds: longestPieceSeconds, searchSeconds: 6.0)
        var allWords: [MeetingWord] = []
        for (idx, chunk) in chunks.enumerated() {
            guard hasSpeechEnergy(chunk.samples) else { continue }
            if chunks.count > 1 && idx % 4 == 0 {
                progress?("Transcribing chunk \(idx + 1)/\(chunks.count)…")
            }
            var padded = chunk.samples
            if padded.count < sr {
                padded.append(contentsOf: [Float](repeating: 0, count: sr - padded.count))
            }
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            let res = try await manager.transcribe(padded, decoderState: &state)
            let chunkWords = extractWords(
                from: res, offsetSeconds: chunk.offsetSeconds,
                chunkDuration: Double(chunk.samples.count) / Double(sr),
                channel: channel, speakerId: speakerId)
            allWords.append(contentsOf: chunkWords)
            if !chunkWords.isEmpty {
                onChunkWords?(chunkWords)
            }
        }
        return allWords
    }

    static func loadTDTManager(
        engine: MeetingASREngineID,
        computeUnits: MLComputeUnits,
        progress: (@Sendable (String) -> Void)?
    ) async throws -> AsrManager {
        try await MeetingWarmModelCache.shared.asrManager(engine: engine.rawValue, computeUnits: computeUnits) {
            try await loadTDTManagerUncached(engine: engine, computeUnits: computeUnits, progress: progress)
        }
    }

    /// Decoder / joint placement: ANE only when the caller allows it, otherwise CPU so off-ANE
    /// finalization (ambient worker) never touches the Neural Engine.
    static func decoderComputeUnits(for computeUnits: MLComputeUnits) -> MLComputeUnits {
        computeUnits == .cpuAndNeuralEngine ? .cpuAndNeuralEngine : .cpuOnly
    }

    private static func loadTDTManagerUncached(
        engine: MeetingASREngineID,
        computeUnits: MLComputeUnits,
        progress: (@Sendable (String) -> Void)?
    ) async throws -> AsrManager {
        let modelID: ModelID
        switch engine {
        case .fluidPro: modelID = .fluidPro
        case .parakeetV3: modelID = .v3
        case .parakeetUltra: modelID = .ultra
        case .parakeetV2: modelID = .v2
        default: modelID = .fluidPro
        }
        progress?("Loading \(modelID.displayName)…")
        if modelID == .fluidPro {
            let dir = ModelID.fluidProDirectory
            let preCfg = MLModelConfiguration(); preCfg.computeUnits = .cpuOnly
            let encCfg = MLModelConfiguration(); encCfg.computeUnits = computeUnits
            let decCfg = MLModelConfiguration(); decCfg.computeUnits = decoderComputeUnits(for: computeUnits)
            let preprocessor = try MLModel(contentsOf: dir.appendingPathComponent("Preprocessor.mlmodelc"), configuration: preCfg)
            let encoder = try MLModel(contentsOf: dir.appendingPathComponent("Encoder.mlmodelc"), configuration: encCfg)
            let decoder = try MLModel(contentsOf: dir.appendingPathComponent("Decoder.mlmodelc"), configuration: decCfg)
            let joint = try MLModel(contentsOf: dir.appendingPathComponent("JointDecision.mlmodelc"), configuration: decCfg)
            let vocabData = try Data(contentsOf: dir.appendingPathComponent("parakeet_v3_vocab.json"))
            let rawVocab = try JSONDecoder().decode([String: String].self, from: vocabData)
            var vocab: [Int: String] = [:]
            for (k, v) in rawVocab { if let id = Int(k) { vocab[id] = v } }
            let models = AsrModels(
                encoder: encoder, preprocessor: preprocessor, decoder: decoder, joint: joint,
                configuration: decCfg, vocabulary: vocab, version: .v3)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return manager
        } else {
            let version: AsrModelVersion = modelID == .v2 ? .v2 : (modelID == .ultra ? .ultra : .v3)
            var decCfg: MLModelConfiguration? = nil
            if computeUnits != .cpuAndNeuralEngine {
                let c = MLModelConfiguration()
                c.computeUnits = decoderComputeUnits(for: computeUnits)
                decCfg = c
            }
            let models = try await AsrModels.downloadAndLoad(
                configuration: decCfg, version: version, encoderComputeUnits: computeUnits)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return manager
        }
    }

    static func extractWords(
        from res: ASRResult,
        offsetSeconds: Double,
        chunkDuration: Double,
        channel: MeetingChannel,
        speakerId: String
    ) -> [MeetingWord] {
        if let timings = res.tokenTimings, !timings.isEmpty {
            let wordTimings = buildWordTimings(from: timings)
            return wordTimings.compactMap { wt in
                let text = wt.word.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let s = offsetSeconds + max(0, wt.startTime)
                let e = offsetSeconds + min(chunkDuration + 0.1, max(wt.startTime + 0.04, wt.endTime))
                return MeetingWord(
                    text: text, start: s, end: e, confidence: res.confidence, speakerId: speakerId, channel: channel,
                    isTimed: wt.endTime > wt.startTime ? true : nil)
            }
        }
        let tokens = res.text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let step = chunkDuration / Double(tokens.count)
        return tokens.enumerated().map { idx, tok in
            let s = offsetSeconds + Double(idx) * step
            return MeetingWord(
                text: tok, start: s, end: s + step, confidence: res.confidence, speakerId: speakerId, channel: channel,
                isTimed: false)
        }
    }
}

// MARK: - End-to-End Meeting Finalizer

enum MeetingFinalizer {
    struct Options: Sendable {
        var asrEngine: MeetingASREngineID = .fluidPro
        var diarizerEngine: MeetingDiarizerID = .nemotron3Rolling
        var languageMode: MeetingLanguageMode = .auto
        var strategy: String = "word-viterbi"
        var computeUnits: MLComputeUnits = .cpuAndNeuralEngine
        var excludeDictationSpans: Bool = true
        var attributionConfig: MeetingSpeakerAttribution.Config = .default
        /// Compresses hot PCM16 WAVs into 24 kbps AAC-LC `.m4a` + `waveform.json` and removes raw WAVs after commit.
        var archiveToCompactTier: Bool = true
        /// Automatically slices long sessions (> 12 min) into bounded 10–12 min rolling windows with 25 s overlap.
        var enableBoundedSlicing: Bool = true
        /// Run LocalVQE over the audio before diarization and ASR (only when the model is on disk).
        var denoiseBeforeTranscribe: Bool = false
        /// Ambient: the microphone of a two-channel recording hears whoever is in the room, so its
        /// voices are told apart like any other instead of all being "You".
        var micIsRoom: Bool = false
        /// Silence stretches where only music or singing is playing before diarization and ASR.
        var suppressMusic: Bool = false
        /// Turn down key clicks nobody is talking near before diarization and ASR.
        var quietKeystrokes: Bool = false
        /// Tag each turn with a SenseVoice mood (only when the model is on disk).
        var emotionTagging: Bool = false
        /// Embedder used to stitch speakers across bounded slices.
        var speakerEmbedder: MeetingSpeakerEmbedderChoice = .wespeaker
        /// How readily enrolled voices are auto-labeled (unsure matches get a `?` to confirm).
        var speakerMatchSensitivity: SpeakerMatchSensitivity = .balanced
        /// Optional vocabulary, learned rules, replacements, and enrolled speaker names applied
        /// deterministically (~0.1–1 ms) to finalized segments. Nil by default for hermetic tests.
        var vocabularyContext: MeetingVocabularyContext? = nil

        /// Copies the opt-in Core ML enhancements from the user's config.
        mutating func applyEnhancements(from config: Config) {
            denoiseBeforeTranscribe = config.meetingDenoiseBeforeTranscribe
            suppressMusic = config.meetingMusicSuppression
            quietKeystrokes = true
            emotionTagging = config.meetingEmotionHeatmap
            speakerEmbedder = MeetingSpeakerEmbedderChoice(configValue: config.meetingSpeakerEmbedder)
            speakerMatchSensitivity = config.speakerMatchSensitivity
        }
    }

    typealias MusicRanges = (mic: [Range<Int>], sys: [Range<Int>])

    /// Where only music is playing on each track, or nothing when music suppression is off.
    static func musicOnlyRanges(
        mic: MeetingAudioTrack, sys: MeetingAudioTrack, options: Options,
        progress: (@Sendable (String) -> Void)? = nil
    ) -> MusicRanges {
        guard options.suppressMusic else { return ([], []) }
        progress?("Listening for background music…")
        // Off the Neural Engine whenever the caller is, so dictation keeps it.
        let classifier: MeetingSoundEventDetector = options.computeUnits == .cpuAndNeuralEngine ? .shared : .offANE
        let found: MusicRanges = (
            MusicSuppressor.musicOnlyRanges(in: mic, classifier: classifier),
            MusicSuppressor.musicOnlyRanges(in: sys, classifier: classifier))
        let seconds = (MusicSuppressor.seconds(found.mic), MusicSuppressor.seconds(found.sys))
        if seconds.0 + seconds.1 > 0 {
            Log.info(String(format: "meeting-music: leaving out %.0f s of music (mic) and %.0f s (system)", seconds.0, seconds.1))
        }
        return found
    }

    /// Everything done to audio before diarization and ASR hear it: key clicks, LocalVQE, then the
    /// lyric guard. Music is looked for in the raw audio (LocalVQE turns a band into something the
    /// classifier no longer knows) and silenced in the cleaned audio. Sample-aligned with the
    /// input, which is never modified.
    static func prepareForTranscription(
        mic: [Float], sys: [Float], dualChannel: Bool, options: Options, music: MusicRanges? = nil,
        progress: (@Sendable (String) -> Void)? = nil
    ) async -> (mic: [Float], sys: [Float]) {
        let prepared = await prepareReporting(
            mic: mic, sys: sys, dualChannel: dualChannel, options: options, music: music, progress: progress)
        return (prepared.mic, prepared.sys)
    }

    typealias Denoiser = @Sendable (_ mic: [Float], _ sys: [Float], _ dualChannel: Bool) async
        -> (mic: [Float], sys: [Float])?

    /// `prepareForTranscription`, and what became of the LocalVQE pass. `denoiser` stands in for it in tests.
    static func prepareReporting(
        mic: [Float], sys: [Float], dualChannel: Bool, options: Options, music: MusicRanges? = nil,
        denoiser: Denoiser? = nil, progress: (@Sendable (String) -> Void)? = nil
    ) async -> (mic: [Float], sys: [Float], denoise: AmbientSliceDiagnostics.Denoise) {
        let music = music ?? musicOnlyRanges(
            mic: MeetingAudioTrack(samples: mic), sys: MeetingAudioTrack(samples: sys), options: options,
            progress: progress)
        var out = (mic: options.quietKeystrokes ? KeystrokeTransientGate.quietingIsolatedClicks(in: mic) : mic, sys: sys)
        var denoise = AmbientSliceDiagnostics.Denoise.skippedOff
        if options.denoiseBeforeTranscribe {
            let cleaned: (mic: [Float], sys: [Float])?
            if let denoiser {
                cleaned = await denoiser(out.mic, out.sys, dualChannel)
            } else {
                cleaned = await denoiseForTranscription(
                    mic: out.mic, sys: out.sys, dualChannel: dualChannel, progress: progress)
            }
            if let cleaned {
                out = cleaned
                denoise = .applied
            } else {
                denoise = denoiser != nil || MeetingVoiceIsolator.isModelCached ? .failed : .skippedModelMissing
            }
        }
        return (
            MusicSuppressor.silencing(music.mic, in: out.mic), MusicSuppressor.silencing(music.sys, in: out.sys),
            denoise)
    }

    /// Drops words from a recognizer that read the original file instead of the prepared audio, when
    /// they sit wholly inside a stretch that was silenced.
    static func droppingSilencedWords(_ words: [MeetingWord], audio: [Float], options: Options) -> [MeetingWord] {
        guard options.suppressMusic else { return words }
        return words.filter { w in
            // A word with no usable time cannot be placed in a silence, so it stays.
            guard OverlapSweep.isUsable(w.start, w.end) else { return true }
            let lo = SafeSampleIndex.at(w.start - 0.1, limit: audio.count)
            let hi = SafeSampleIndex.at(w.end + 0.1, limit: audio.count)
            return hi <= lo || audio[lo..<hi].contains { $0 != 0 }
        }
    }

    /// LocalVQE pre-pass for noisy rooms. Returns cleaned `(mic, sys)` aligned sample-for-sample with
    /// the input, or nil (use the raw audio) when the model is missing or anything fails. In
    /// dual-channel calls the system track doubles as the echo reference for the mic.
    static func denoiseForTranscription(
        mic: [Float],
        sys: [Float],
        dualChannel: Bool,
        progress: (@Sendable (String) -> Void)? = nil
    ) async -> (mic: [Float], sys: [Float])? {
        guard !mic.isEmpty || !sys.isEmpty else { return nil }
        guard MeetingVoiceIsolator.isModelCached else {
            Log.info("meeting-denoise: LocalVQE model not downloaded; transcribing raw audio")
            return nil
        }
        let started = Date()
        progress?("Cleaning room audio (LocalVQE)…")
        do {
            let isolator = MeetingVoiceIsolator.shared
            let cleanMic = mic.isEmpty
                ? mic
                : try await isolator.enhanceSamples(mic, reference: dualChannel && !sys.isEmpty ? sys : nil)
            let cleanSys = sys.isEmpty ? sys : try await isolator.enhanceSamples(sys)
            let audioSec = Double(max(mic.count, sys.count)) / 16_000.0
            let took = Date().timeIntervalSince(started)
            Log.info(String(
                format: "meeting-denoise: LocalVQE cleaned %.1fs of audio in %.2fs (%.0fx realtime)",
                audioSec, took, took > 0 ? audioSec / took : 0))
            return (cleanMic, cleanSys)
        } catch {
            Log.info("meeting-denoise: LocalVQE failed (\(error.localizedDescription)); transcribing raw audio")
            return nil
        }
    }

    static func processSingleChannel(
        id: String,
        title: String,
        audioURL: URL,
        excludedSpans: [(start: Double, end: Double)] = [],
        options: Options = Options(),
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MeetingTranscriptDocument {
        let samples = try AudioConverter().resampleAudioFile(path: audioURL.path)
        return try await processSingleChannelSamples(
            id: id, title: title, samples: samples, audioSourceURL: audioURL,
            excludedSpans: excludedSpans, options: options, progress: progress)
    }

    static func processSingleChannelSamples(
        id: String,
        title: String,
        samples: [Float],
        audioSourceURL: URL,
        excludedSpans: [(start: Double, end: Double)] = [],
        options: Options = Options(),
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MeetingTranscriptDocument {
        let totalStart = Date()
        let (samples, singleMicGain) = MeetingBleedGate.normalizeQuietMicIfNeeded(samples)
        if singleMicGain > 1.0 {
            let db = 20.0 * log10(Double(singleMicGain))
            Log.info(String(format: "meeting: boosted quiet single-mic track by +%.1f dB (x%.1f)", db, singleMicGain))
        }
        let duration = Double(samples.count) / 16_000.0

        let diarization: MeetingDiarizationOutput
        let attrStart: Date
        var actualEngine = options.asrEngine
        let asrSeconds: Double
        let rawAttributedWords: [MeetingWord]

        let canOverlapASRAndDiarization =
            options.asrEngine != .mlxQwen3ASR
            && options.languageMode != .multilingual
            && options.strategy != "turn-transcribe"
            && options.asrEngine.isNativeCoreML

        if canOverlapASRAndDiarization {
            // M3: Overlap GPU Nemotron3 diarization with ANE FluidPro ASR concurrently.
            let chunkProgress = progress
            async let diarTask = MeetingDiarizerRunner.run(
                engine: options.diarizerEngine, audio: samples, audioFileURL: audioSourceURL,
                computeUnits: options.computeUnits, progress: progress)
            async let asrTask = MeetingASRRunner.transcribeLongForm(
                engine: options.asrEngine, audio: samples, channel: .mixed,
                computeUnits: options.computeUnits, progress: progress,
                onChunkWords: { words in
                    let segs = MeetingFinalizeProgressProtocol.makePartialSegments(
                        from: words, speakerId: "SPEAKER_00", speakerLabel: "Speaker", channel: .mixed)
                    if let line = MeetingFinalizeProgressProtocol.encodePartialSegments(segs) {
                        chunkProgress?(line)
                    }
                })
            let (diarRes, asrRes) = try await (diarTask, asrTask)
            diarization = diarRes
            attrStart = Date()
            asrSeconds = asrRes.processingSeconds
            rawAttributedWords = MeetingSpeakerAttribution.attribute(
                words: asrRes.words, matrix: diarization.matrix, config: options.attributionConfig)
        } else {
            diarization = try await MeetingDiarizerRunner.run(
                engine: options.diarizerEngine, audio: samples, audioFileURL: audioSourceURL,
                computeUnits: options.computeUnits, progress: progress)
            attrStart = Date()

            if options.asrEngine == .mlxQwen3ASR || options.languageMode == .multilingual {
                let units = MeetingASRRunner.buildMultilingualSpeechUnits(audio: samples, matrix: diarization.matrix)
                if let mlxRes = try? MeetingASRRunner.transcribeWithMLXWorker(
                    audioURL: audioSourceURL, units: units, matrix: diarization.matrix,
                    channel: .mixed, attributionConfig: options.attributionConfig, progress: progress)
                {
                    actualEngine = .mlxQwen3ASR
                    asrSeconds = mlxRes.processingSeconds
                    rawAttributedWords = droppingSilencedWords(mlxRes.words, audio: samples, options: options)
                } else {
                    Log.info("meeting: MLX multilingual worker unavailable; falling back to \(MeetingASREngineID.fluidPro.rawValue)")
                    actualEngine = .fluidPro
                    let res = try await MeetingASRRunner.transcribeLongForm(
                        engine: .fluidPro, audio: samples, channel: .mixed,
                        computeUnits: options.computeUnits, progress: progress)
                    asrSeconds = res.processingSeconds
                    rawAttributedWords = MeetingSpeakerAttribution.attribute(
                        words: res.words, matrix: diarization.matrix, config: options.attributionConfig)
                }
            } else if options.strategy == "turn-transcribe" {
                let res = try await MeetingASRRunner.transcribeByDiarizedTurns(
                    engine: options.asrEngine, audio: samples, turns: diarization.segments,
                    computeUnits: options.computeUnits, progress: progress)
                asrSeconds = res.processingSeconds
                rawAttributedWords = res.words
            } else {
                let res = try await MeetingASRRunner.transcribeLongForm(
                    engine: options.asrEngine, audio: samples, channel: .mixed,
                    computeUnits: options.computeUnits, progress: progress)
                asrSeconds = res.processingSeconds
                rawAttributedWords = MeetingSpeakerAttribution.attribute(
                    words: res.words, matrix: diarization.matrix, config: options.attributionConfig)
            }
        }

        // Exclude private hold-to-talk dictation / TTS spans in room mode as well as dual-channel.
        let attributedWords = DoubleTalkDetector.refine(
            filterExcludedWords(rawAttributedWords, excludedSpans: excludedSpans),
            matrix: diarization.matrix, audio: samples, config: options.attributionConfig)
        let attrSeconds = Date().timeIntervalSince(attrStart)

        var (segments, speakers) = MeetingSpeakerAttribution.buildSegmentsAndSpeakers(
            from: attributedWords,
            speakerEmbeddings: diarization.speakerEmbeddings,
            youSpeakerId: nil,
            config: options.attributionConfig)
        recordDiarizerConfidence(in: &speakers, segments: segments, matrix: diarization.matrix)

        let totalSeconds = Date().timeIntervalSince(totalStart)
        var metrics = MeetingQualityMetadata()
        metrics.durationSeconds = duration
        metrics.processingSeconds = totalSeconds
        metrics.asrSeconds = asrSeconds
        metrics.diarizationSeconds = diarization.processingSeconds
        metrics.attributionSeconds = attrSeconds
        metrics.rtfx = totalSeconds > 0 ? duration / totalSeconds : 0
        metrics.peakMemoryMB = ProcessMemory.peakPhysicalFootprintMB()
        metrics.wordCount = attributedWords.count
        metrics.speakerCount = speakers.count
        metrics.overlapWordRatio = attributedWords.isEmpty
            ? 0
            : Double(attributedWords.filter(\.isOverlap).count) / Double(attributedWords.count)
        metrics.excludedDictationSeconds = excludedSpans.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        metrics.asrEngine = actualEngine.rawValue
        metrics.diarizerEngine = options.diarizerEngine.rawValue
        metrics.captureMode = .singleMic

        let now = ISO8601DateFormatter().string(from: Date())
        return MeetingTranscriptDocument(
            id: id,
            title: title,
            createdAt: now,
            endedAt: now,
            status: .completed,
            captureMode: .singleMic,
            languageMode: options.languageMode,
            speakers: speakers,
            segments: segments,
            metrics: metrics
        )
    }

    /// Notes, for each voice the diarizer told apart, how sure it was at the words it gave them.
    static func recordDiarizerConfidence(
        in speakers: inout [MeetingSpeaker], segments: [MeetingSegment], matrix: SpeakerProbabilityMatrix
    ) {
        let frames = matrix.numFrames
        guard frames > 0 else { return }
        let columns = Dictionary(matrix.speakerIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var sums: [String: (total: Double, count: Int)] = [:]
        for seg in segments {
            guard let column = columns[seg.speakerId] else { continue }
            for word in seg.words {
                let frame = SafeSampleIndex.clamp(
                    0.5 * (word.start + word.end) / matrix.frameDurationSeconds, limit: frames - 1)
                let p = matrix.probabilities[frame * matrix.numSpeakers + column]
                guard p.isFinite else { continue }
                sums[seg.speakerId, default: (0, 0)].total += Double(p)
                sums[seg.speakerId, default: (0, 0)].count += 1
            }
        }
        for i in speakers.indices {
            guard let sum = sums[speakers[i].id], sum.count > 0 else { continue }
            speakers[i].diarizerConfidence = Float(sum.total / Double(sum.count))
        }
    }

    /// Drops words whose midpoint falls inside any excluded dictation/TTS span.
    static func filterExcludedWords(
        _ words: [MeetingWord],
        excludedSpans: [(start: Double, end: Double)]
    ) -> [MeetingWord] {
        guard !excludedSpans.isEmpty, !words.isEmpty else { return words }
        return words.filter { w in
            let mid = 0.5 * (w.start + w.end)
            return !excludedSpans.contains { mid >= $0.start && mid <= $0.end }
        }
    }

    static func processDualChannel(
        id: String,
        title: String,
        micURL: URL,
        sysURL: URL,
        micAnchors: [MeetingTimeAnchor] = [],
        sysAnchors: [MeetingTimeAnchor] = [],
        excludedSpans: [(start: Double, end: Double)] = [],
        options: Options = Options(),
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MeetingTranscriptDocument {
        let micSamples = try AudioConverter().resampleAudioFile(path: micURL.path)
        let sysSamples = try AudioConverter().resampleAudioFile(path: sysURL.path)
        return try await processDualChannelSamples(
            id: id, title: title,
            micSamples: micSamples, sysSamples: sysSamples,
            micSourceURL: micURL, sysSourceURL: sysURL,
            micAnchors: micAnchors, sysAnchors: sysAnchors,
            excludedSpans: excludedSpans, options: options, progress: progress)
    }

    static func processDualChannelSamples(
        id: String,
        title: String,
        micSamples: [Float],
        sysSamples: [Float],
        micSourceURL: URL,
        sysSourceURL: URL,
        micAnchors: [MeetingTimeAnchor] = [],
        sysAnchors: [MeetingTimeAnchor] = [],
        excludedSpans: [(start: Double, end: Double)] = [],
        options: Options = Options(),
        fallbackToSingleMicWhenRemoteSilent: Bool = true,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MeetingTranscriptDocument {
        let totalStart = Date()
        let (micSamples, micGain) = MeetingBleedGate.normalizeQuietMicIfNeeded(micSamples)
        if micGain > 1.0 {
            let db = 20.0 * log10(Double(micGain))
            Log.info(String(format: "meeting: boosted quiet mic track by +%.1f dB (x%.1f)", db, micGain))
        }
        let duration = Double(max(micSamples.count, sysSamples.count)) / 16_000.0

        let micMapper = MeetingTimelineMapper(anchors: micAnchors)
        let sysMapper = MeetingTimelineMapper(anchors: sysAnchors)

        progress?("Analyzing mic vs system audio bleed gate…")
        let gate = MeetingBleedGate.analyze(
            mic: micSamples,
            system: sysSamples,
            micMapper: micMapper,
            sysMapper: sysMapper,
            excludedSpans: excludedSpans)

        let diarization: MeetingDiarizationOutput
        let remoteAttributed: [MeetingWord]
        let remoteASRSec: Double
        var actualEngine = options.asrEngine

        if MeetingASRRunner.hasSpeechEnergy(sysSamples) {
            if options.asrEngine == .mlxQwen3ASR || options.languageMode == .multilingual {
                diarization = try await MeetingDiarizerRunner.run(
                    engine: options.diarizerEngine, audio: sysSamples, audioFileURL: sysSourceURL,
                    computeUnits: options.computeUnits, progress: progress)

                if let mlxRes = try? MeetingASRRunner.transcribeWithMLXWorker(
                    audioURL: sysSourceURL,
                    units: MeetingASRRunner.buildMultilingualSpeechUnits(audio: sysSamples, matrix: diarization.matrix),
                    matrix: diarization.matrix, channel: .system,
                    attributionConfig: options.attributionConfig, progress: progress)
                {
                    actualEngine = .mlxQwen3ASR
                    remoteASRSec = mlxRes.processingSeconds
                    remoteAttributed = droppingSilencedWords(mlxRes.words, audio: sysSamples, options: options).map { w in
                        var copy = w
                        copy.start = sysMapper.sessionTime(forNominalSeconds: w.start)
                        copy.end = sysMapper.sessionTime(forNominalSeconds: w.end)
                        return copy
                    }
                } else {
                    let coreEngine: MeetingASREngineID = .fluidPro
                    actualEngine = coreEngine
                    let res = try await MeetingASRRunner.transcribeLongForm(
                        engine: coreEngine, audio: sysSamples, channel: .system,
                        computeUnits: options.computeUnits, progress: progress)
                    remoteASRSec = res.processingSeconds
                    let mapped = res.words.map { w -> MeetingWord in
                        var copy = w
                        copy.start = sysMapper.sessionTime(forNominalSeconds: w.start)
                        copy.end = sysMapper.sessionTime(forNominalSeconds: w.end)
                        return copy
                    }
                    remoteAttributed = MeetingSpeakerAttribution.attribute(
                        words: mapped, matrix: diarization.matrix, config: options.attributionConfig)
                }
            } else {
                // M3: Overlap GPU Nemotron3 diarization with ANE FluidPro ASR concurrently on the system track.
                let coreEngine: MeetingASREngineID = options.asrEngine.isNativeCoreML ? options.asrEngine : .fluidPro
                actualEngine = coreEngine
                let chunkProgress = progress
                async let diarTask = MeetingDiarizerRunner.run(
                    engine: options.diarizerEngine, audio: sysSamples, audioFileURL: sysSourceURL,
                    computeUnits: options.computeUnits, progress: progress)
                async let asrTask = MeetingASRRunner.transcribeLongForm(
                    engine: coreEngine, audio: sysSamples, channel: .system,
                    computeUnits: options.computeUnits, progress: progress,
                    onChunkWords: { words in
                        let mappedChunk = words.map { w -> MeetingWord in
                            var c = w
                            c.start = sysMapper.sessionTime(forNominalSeconds: w.start)
                            c.end = sysMapper.sessionTime(forNominalSeconds: w.end)
                            return c
                        }
                        let segs = MeetingFinalizeProgressProtocol.makePartialSegments(
                            from: mappedChunk, speakerId: "SPEAKER_00", speakerLabel: "Remote speaker", channel: .system)
                        if let line = MeetingFinalizeProgressProtocol.encodePartialSegments(segs) {
                            chunkProgress?(line)
                        }
                    })
                let (diarRes, res) = try await (diarTask, asrTask)
                diarization = diarRes
                remoteASRSec = res.processingSeconds
                let mapped = res.words.map { w -> MeetingWord in
                    var copy = w
                    copy.start = sysMapper.sessionTime(forNominalSeconds: w.start)
                    copy.end = sysMapper.sessionTime(forNominalSeconds: w.end)
                    return copy
                }
                remoteAttributed = MeetingSpeakerAttribution.attribute(
                    words: mapped, matrix: diarization.matrix, config: options.attributionConfig)
            }
        } else {
            diarization = MeetingDiarizationOutput(
                engine: options.diarizerEngine, segments: [],
                matrix: SpeakerProbabilityMatrix(speakerIDs: [], frameDurationSeconds: 0.01, probabilities: []),
                speakerEmbeddings: [:], processingSeconds: 0)
            remoteAttributed = []
            remoteASRSec = 0
        }

        // If the system track produced zero transcribed remote words (e.g. a room meeting
        // recorded in dual-channel mode where only brief macOS chimes or SFX played on sys),
        // fall back to full single-mic speaker diarization instead of stamping all mic audio "YOU".
        if fallbackToSingleMicWhenRemoteSilent && remoteAttributed.isEmpty && !micSamples.isEmpty {
            Log.info("meeting: system track produced 0 remote words; falling back to single-mic speaker diarization")
            return try await processSingleChannelSamples(
                id: id, title: title,
                samples: micSamples, audioSourceURL: micSourceURL,
                excludedSpans: excludedSpans, options: options, progress: progress)
        }

        // Transcribe "You" ONLY inside confirmed local non-bleed regions on the mic channel.
        var micWords: [MeetingWord] = []
        var micASRSec = 0.0
        if !gate.localSpeechRegions.isEmpty {
            progress?("Transcribing your voice (\(gate.localSpeechRegions.count) turns)…")
            if actualEngine == .mlxQwen3ASR {
                let youUnits = gate.localSpeechRegions.map {
                    MultilingualSpeechUnit(start: $0.startSeconds, end: $0.endSeconds, dominantSpeakerId: "YOU", purity: 1.0)
                }
                let emptyMat = SpeakerProbabilityMatrix(speakerIDs: ["YOU"], frameDurationSeconds: 0.01, probabilities: [])
                if let mlxMic = try? MeetingASRRunner.transcribeWithMLXWorker(
                    audioURL: micSourceURL, units: youUnits, matrix: emptyMat, channel: .mic)
                {
                    micASRSec = mlxMic.processingSeconds
                    micWords = mlxMic.words.map { w in
                        var copy = w
                        copy.start = micMapper.sessionTime(forNominalSeconds: w.start)
                        copy.end = micMapper.sessionTime(forNominalSeconds: w.end)
                        copy.speakerId = "YOU"
                        copy.channel = .mic
                        return copy
                    }
                }
            }
            if micWords.isEmpty {
                let coreEngine: MeetingASREngineID = actualEngine.isNativeCoreML ? actualEngine : .fluidPro
                let useSharedTDT = coreEngine != .nemotronLite
                let sharedTDTManager: AsrManager? = useSharedTDT
                    ? try await MeetingASRRunner.loadTDTManager(engine: coreEngine, computeUnits: options.computeUnits, progress: progress)
                    : nil
                let tMicStart = Date()
                // Q5: Pack consecutive short local turns into <= 14.8 s Core ML ASR batches separated
                // by 0.35 s digital silence instead of running dozens of individually padded 15 s passes.
                var turns: [MeetingASRBatchPacker.Turn] = []
                turns.reserveCapacity(gate.localSpeechRegions.count)
                for (idx, region) in gate.localSpeechRegions.enumerated() {
                    let s0 = max(0, Int(region.startSeconds * 16_000.0))
                    let s1 = min(micSamples.count, Int(region.endSeconds * 16_000.0))
                    guard s1 > s0 else { continue }
                    turns.append(MeetingASRBatchPacker.Turn(
                        turnIndex: idx,
                        origStart: region.startSeconds,
                        audio: Array(micSamples[s0..<s1])
                    ))
                }
                let packedBatches = MeetingASRBatchPacker.pack(turns: turns)
                for batch in packedBatches {
                    let batchWords: [MeetingWord]
                    if let sharedTDTManager {
                        batchWords = try await MeetingASRRunner.transcribeTDT(
                            audio: batch.audio, manager: sharedTDTManager, channel: .mic, speakerId: "YOU")
                    } else {
                        let res = try await MeetingASRRunner.transcribeLongForm(
                            engine: coreEngine, audio: batch.audio, channel: .mic, speakerId: "YOU",
                            computeUnits: options.computeUnits)
                        batchWords = res.words
                    }
                    let remapped = MeetingASRBatchPacker.remapWords(batchWords, entries: batch.entries)
                    var emittedBatchWords: [MeetingWord] = []
                    emittedBatchWords.reserveCapacity(remapped.count)
                    for (_, w) in remapped {
                        var copy = w
                        copy.start = micMapper.sessionTime(forNominalSeconds: w.start)
                        copy.end = micMapper.sessionTime(forNominalSeconds: w.end)
                        copy.speakerId = "YOU"
                        copy.channel = .mic
                        micWords.append(copy)
                        emittedBatchWords.append(copy)
                    }
                    // M2: Stream completed local turns into the finalizing view immediately.
                    if !emittedBatchWords.isEmpty {
                        let segs = MeetingFinalizeProgressProtocol.makePartialSegments(
                            from: emittedBatchWords,
                            speakerId: options.micIsRoom ? AmbientSelfPolicy.localMicSpeakerId : "YOU",
                            speakerLabel: options.micIsRoom ? "Speaker" : "You", channel: .mic)
                        if let line = MeetingFinalizeProgressProtocol.encodePartialSegments(segs) {
                            progress?(line)
                        }
                    }
                }
                micASRSec += Date().timeIntervalSince(tMicStart)
            }
        }

        var speakerEmbeddings = diarization.speakerEmbeddings
        var diarizationSec = diarization.processingSeconds
        if options.micIsRoom, !micWords.isEmpty {
            let room = await identifyRoomVoices(
                words: micWords, mic: micSamples, regions: gate.localSpeechRegions,
                micMapper: micMapper, options: options)
            micWords = room.words
            speakerEmbeddings.merge(room.embeddings) { _, new in new }
            diarizationSec += room.seconds
        }

        let attrStart = Date()
        let fusedWords = MeetingSpeakerAttribution.fuseDualChannel(
            micWords: micWords,
            remoteWords: DoubleTalkDetector.refine(
                remoteAttributed, matrix: diarization.matrix, audio: sysSamples, config: options.attributionConfig))
        var (segments, speakers) = MeetingSpeakerAttribution.buildSegmentsAndSpeakers(
            from: fusedWords,
            speakerEmbeddings: speakerEmbeddings,
            youSpeakerId: options.micIsRoom ? nil : "YOU",
            config: options.attributionConfig)
        recordDiarizerConfidence(in: &speakers, segments: segments, matrix: diarization.matrix)
        let attrSec = Date().timeIntervalSince(attrStart)

        let totalSec = Date().timeIntervalSince(totalStart)
        var metrics = MeetingQualityMetadata()
        metrics.durationSeconds = duration
        metrics.processingSeconds = totalSec
        metrics.asrSeconds = remoteASRSec + micASRSec
        metrics.diarizationSeconds = diarizationSec
        metrics.attributionSeconds = attrSec
        metrics.rtfx = totalSec > 0 ? duration / totalSec : 0
        metrics.peakMemoryMB = ProcessMemory.peakPhysicalFootprintMB()
        metrics.wordCount = fusedWords.count
        metrics.speakerCount = speakers.count
        metrics.overlapWordRatio = fusedWords.isEmpty
            ? 0
            : Double(fusedWords.filter(\.isOverlap).count) / Double(fusedWords.count)
        metrics.bleedSuppressedRatio = gate.bleedSuppressedRatio
        metrics.excludedDictationSeconds = excludedSpans.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        metrics.asrEngine = actualEngine.rawValue
        metrics.diarizerEngine = options.diarizerEngine.rawValue
        metrics.captureMode = .dualChannel

        let now = ISO8601DateFormatter().string(from: Date())
        return MeetingTranscriptDocument(
            id: id,
            title: title,
            createdAt: now,
            endedAt: now,
            status: .completed,
            captureMode: .dualChannel,
            languageMode: options.languageMode,
            speakers: speakers,
            segments: segments,
            metrics: metrics
        )
    }

    /// Tells apart the voices on the microphone channel. Only the regions the bleed gate kept are
    /// heard, so the Mac's own playback never becomes a person in the room. `seconds` is how long
    /// the extra diarization took, whether or not it worked.
    static func identifyRoomVoices(
        words: [MeetingWord], mic: [Float], regions: [MeetingBleedGate.Region],
        micMapper: MeetingTimelineMapper, options: Options,
        diarize: ([Float], Options) async throws -> MeetingDiarizationOutput = { audio, options in
            try await MeetingDiarizerRunner.run(
                engine: options.diarizerEngine, audio: audio, computeUnits: options.computeUnits)
        }
    ) async -> (words: [MeetingWord], embeddings: [String: [Float]], seconds: Double) {
        var room = [Float](repeating: 0, count: mic.count)
        for region in regions {
            let lo = max(0, Int(region.startSeconds * 16_000.0))
            let hi = min(mic.count, Int(region.endSeconds * 16_000.0))
            if hi > lo { room.replaceSubrange(lo..<hi, with: mic[lo..<hi]) }
        }
        var output: MeetingDiarizationOutput?
        let start = Date()
        do {
            output = try await diarize(room, options)
        } catch {
            Log.info("ambient: could not tell the room's voices apart: \(error.localizedDescription)")
        }
        let seconds = output?.processingSeconds ?? Date().timeIntervalSince(start)
        let told = attributeRoomVoices(
            words: words, matrix: output?.matrix, embeddings: output?.speakerEmbeddings ?? [:],
            micMapper: micMapper, config: options.attributionConfig)
        return (told.words, told.embeddings, seconds)
    }

    /// Puts each microphone word on a diarized voice under a `MIC_NN` id, apart from the
    /// `SPEAKER_NN` ids of the system channel. Without a usable diarization they are one voice.
    static func attributeRoomVoices(
        words: [MeetingWord], matrix: SpeakerProbabilityMatrix?, embeddings: [String: [Float]],
        micMapper: MeetingTimelineMapper = MeetingTimelineMapper(anchors: []),
        config: MeetingSpeakerAttribution.Config = .default
    ) -> (words: [MeetingWord], embeddings: [String: [Float]]) {
        var out = words
        guard let matrix, matrix.numSpeakers > 0, matrix.numFrames > 0 else {
            for i in out.indices { out[i].speakerId = AmbientSelfPolicy.localMicSpeakerId }
            return (out, [:])
        }
        // Words are on the session clock, the diarization on the microphone's own.
        let onMicClock = words.map { word -> MeetingWord in
            var copy = word
            copy.start = Double(micMapper.sampleIndex(forSessionSeconds: word.start)) / 16_000.0
            copy.end = Double(micMapper.sampleIndex(forSessionSeconds: word.end)) / 16_000.0
            return copy
        }
        let attributed = MeetingSpeakerAttribution.attribute(words: onMicClock, matrix: matrix, config: config)
        let ids = Dictionary(uniqueKeysWithValues: matrix.speakerIDs.enumerated().map {
            ($0.element, String(format: "MIC_%02d", $0.offset))
        })
        for i in out.indices {
            out[i].speakerId = ids[attributed[i].speakerId] ?? AmbientSelfPolicy.localMicSpeakerId
            out[i].isOverlap = attributed[i].isOverlap
        }
        var voices: [String: [Float]] = [:]
        for (id, embedding) in embeddings { if let mic = ids[id] { voices[mic] = embedding } }
        return (out, voices)
    }

    static func finalizeSession(
        at sessionDir: URL,
        options: Options = Options(),
        allowMultiMicRouting: Bool = true,
        sliceTranscriber: MeetingLongSessionFinalizer.SliceTranscriber? = nil,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> MeetingTranscriptDocument {
        let micDir = sessionDir.appendingPathComponent("mic", isDirectory: true)
        let sysDir = sessionDir.appendingPathComponent("sys", isDirectory: true)

        let events = MeetingStore.readManifest(in: sessionDir)
        var sessionID = sessionDir.lastPathComponent
        var title = MeetingFormatting.defaultTitle()
        var createdAt = ISO8601DateFormatter().string(from: Date())
        var endedAt: String?
        var captureMode = MeetingCaptureMode.dualChannel
        var languageMode = options.languageMode
        var micAnchors: [MeetingTimeAnchor] = []
        var sysAnchors: [MeetingTimeAnchor] = []
        var dictationSpans: [(start: Double, end: Double)] = []
        var rawPauseEvents: [MeetingPauseEvent] = []
        var micSwitches: [MicSwitchMark] = []
        var speakerRenames: [String: String] = [:]
        var unknownSpeakerIds: Set<String> = []
        var manifestCollab: MeetingCollabInfo?
        var manifestJoined: [String: CollabParticipantInfo] = [:]

        for ev in events {
            switch ev {
            case .sessionStart(let id, let t, let c, let mode, let lang, _):
                sessionID = id
                title = t
                createdAt = c
                captureMode = mode
                languageMode = lang
            case .chunkClosed(let rec):
                if rec.channel == .mic { micAnchors.append(contentsOf: rec.anchors) }
                else if rec.channel == .system { sysAnchors.append(contentsOf: rec.anchors) }
            case .dictationSpan(let span):
                if options.excludeDictationSpans {
                    dictationSpans.append((span.startSessionSeconds, span.endSessionSeconds))
                }
            case .speakerRenamed(let spk, let name):
                speakerRenames[spk] = name
                unknownSpeakerIds.remove(spk)
            case .speakerMarkedUnknown(let spk):
                speakerRenames.removeValue(forKey: spk)
                unknownSpeakerIds.insert(spk)
            case .sessionEnd(let end, _):
                endedAt = end
            case .pauseEvent(let ev):
                rawPauseEvents.append(ev)
            case .micSwitched(let mark):
                micSwitches.append(mark)
            case .gap, .systemSleep, .systemWake:
                break
            case .collabStarted(let info):
                manifestCollab = info
            case .peerJoined(let peer, let t):
                var p = peer
                p.deviceId = peer.deviceId.lowercased()
                if p.joinedAtSessionSeconds == nil { p.joinedAtSessionSeconds = t }
                manifestJoined[p.deviceId] = p
            case .peerLeft, .hostHandoff, .peerMuteSpan,
                 .dictationMutedSpan, .clockSyncAnchor, .peerChunk:
                // Detailed collaborative-room events are handled by `processMultiMicSession`.
                break
            }
        }
        if var info = manifestCollab {
            var participants = info.participants.map { p -> CollabParticipantInfo in
                var c = p
                c.deviceId = p.deviceId.lowercased()
                return c
            }
            for (id, p) in manifestJoined {
                if let i = participants.firstIndex(where: { $0.deviceId == id }) {
                    if participants[i].joinedAtSessionSeconds == nil {
                        participants[i].joinedAtSessionSeconds = p.joinedAtSessionSeconds
                    }
                    if participants[i].displayName.isEmpty {
                        participants[i].displayName = p.displayName
                    }
                } else {
                    participants.append(p)
                }
            }
            info.participants = participants
            manifestCollab = info
        }
        let priorDoc = MeetingStore.loadTranscript(in: sessionDir)
        // Read before this run overwrites `speaker_embeddings.json` with the new clustering.
        let priorEmbeddings = MeetingStore.loadSpeakerEmbeddings(in: sessionDir)
        // Re-diarizing a finished transcript (retranscribe / speaker-collapse migration): the new
        // diarizer's `SPEAKER_02` is not the old one's, so names keyed by raw ID would land on
        // the wrong people. Those are remapped below once the new speakers exist.
        let isRediarization = priorDoc.map { !$0.segments.isEmpty && !$0.speakers.isEmpty } ?? false
        let generatedTitle = MeetingStore.loadGeneratedTitle(in: sessionDir)
        let overrideTitle = MeetingStore.loadTitleOverride(in: sessionDir)
        var resolvedTitleSource: MeetingTitleSource? = priorDoc?.titleSource
        if let overrideTitle {
            title = overrideTitle
            resolvedTitleSource = .user
        } else if let generatedTitle {
            title = generatedTitle.title
            resolvedTitleSource = generatedTitle.source
        } else if let prior = priorDoc, !prior.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            title = prior.title
        }
        if let prior = priorDoc, !isRediarization {
            for (spk, name) in prior.speakerRenames where speakerRenames[spk] == nil && !unknownSpeakerIds.contains(spk) {
                speakerRenames[spk] = name
            }
        }

        var resolvedOpts = options
        resolvedOpts.languageMode = languageMode
        if priorDoc?.isAmbient == true { resolvedOpts.micIsRoom = true }

        // Collaborative multi-Mac rooms with readable raw WAV audio on disk take the multi-mic
        // fusion path; solo, plain dual-channel, and already-archived collab sessions (compacted
        // to `audio.m4a`) continue below to the archived/bounded path.
        if allowMultiMicRouting && MeetingCollabSessionLayout.isMultiMicSession(sessionDir, events: events) {
            return try await processMultiMicSession(at: sessionDir, options: resolvedOpts, progress: progress)
        }

        // Open 16 kHz mono audio from hot WAV chunks, or from the Tier 2 `.m4a` archives if the user is
        // re-transcribing a previously archived meeting. A long session is only ever read in parts:
        // everything below takes the tracks, never the samples.
        var micAudio = try MeetingStorageTier.openChannel(.mic, in: sessionDir)
        var sysAudio = try MeetingStorageTier.openChannel(.system, in: sessionDir)

        var doc: MeetingTranscriptDocument
        let totalDurSec = max(micAudio.durationSeconds, sysAudio.durationSeconds)

        // Music, key clicks and LocalVQE: diarization and ASR read the cleaned audio, while sound tagging
        // and the archived recording keep the original. Long sessions clean each bounded slice
        // instead, so memory never holds a multi-hour recording.
        let useBoundedSlicing = resolvedOpts.enableBoundedSlicing
            && totalDurSec > MeetingLongSessionFinalizer.rollingThresholdSeconds
        if !useBoundedSlicing {
            micAudio = MeetingAudioTrack(samples: try micAudio.readAll())
            sysAudio = MeetingAudioTrack(samples: try sysAudio.readAll())
        }
        let sysHasSpeech = try MeetingASRRunner.activeAudioSpans(in: sysAudio, thresholdRMS: 0.008).activeSeconds >= 0.4
        // The cleaned audio of a short session. Empty for a long one.
        var procMic: [Float] = []
        var procSys: [Float] = []
        if !useBoundedSlicing {
            (procMic, procSys) = await prepareForTranscription(
                mic: try micAudio.readAll(), sys: try sysAudio.readAll(),
                dualChannel: captureMode == .dualChannel && sysHasSpeech,
                options: resolvedOpts, progress: progress)
        }

        if useBoundedSlicing {
            doc = try await MeetingLongSessionFinalizer.processBounded(
                id: sessionID, title: title, createdAt: createdAt, endedAt: endedAt,
                mic: micAudio, sys: sysAudio,
                micSourceURL: micDir, sysSourceURL: sysDir,
                micAnchors: micAnchors, sysAnchors: sysAnchors,
                excludedSpans: dictationSpans, captureMode: captureMode,
                options: resolvedOpts, transcriber: sliceTranscriber, progress: progress)
        } else if captureMode == .dualChannel && !micAudio.isEmpty && sysHasSpeech {
            doc = try await processDualChannelSamples(
                id: sessionID, title: title,
                micSamples: procMic, sysSamples: procSys,
                micSourceURL: micDir, sysSourceURL: sysDir,
                micAnchors: micAnchors, sysAnchors: sysAnchors,
                excludedSpans: dictationSpans, options: resolvedOpts, progress: progress)
        } else if !micAudio.isEmpty {
            doc = try await processSingleChannelSamples(
                id: sessionID, title: title, samples: procMic, audioSourceURL: micDir,
                excludedSpans: dictationSpans, options: resolvedOpts, progress: progress)
        } else if !sysAudio.isEmpty {
            doc = try await processSingleChannelSamples(
                id: sessionID, title: title, samples: procSys, audioSourceURL: sysDir,
                excludedSpans: dictationSpans, options: resolvedOpts, progress: progress)
        } else {
            if let prior = priorDoc, !prior.segments.isEmpty {
                throw NSError(
                    domain: "Yap",
                    code: 42,
                    userInfo: [NSLocalizedDescriptionKey: "No audio found on disk for re-transcription; keeping existing transcript intact."]
                )
            }
            doc = MeetingTranscriptDocument(
                id: sessionID, title: title, createdAt: createdAt, endedAt: endedAt,
                status: .completed, captureMode: captureMode, languageMode: languageMode)
        }

        if priorDoc?.isAmbient == true { AmbientSelfPolicy.resolveMicChannel(in: &doc) }

        doc.createdAt = createdAt
        if let endedAt { doc.endedAt = endedAt }
        doc.languageMode = languageMode
        doc.pauseEvents = MeetingPauseEvent.merge(rawPauseEvents)
        if !micSwitches.isEmpty { doc.micSwitches = micSwitches }
        if let resolvedTitleSource { doc.titleSource = resolvedTitleSource }
        if let prior = priorDoc {
            doc.isPinned = prior.isPinned
            doc.isAmbient = prior.isAmbient
            doc.ambientPresence = prior.ambientPresence
            doc.ambientClockVersion = prior.ambientClockVersion
            doc.audioStartOffsetSeconds = prior.audioStartOffsetSeconds
            doc.excludedAudioSpans = prior.excludedAudioSpans
            if doc.collab == nil { doc.collab = prior.collab }
        }
        if doc.collab == nil {
            doc.collab = manifestCollab
        }
        if let vocabCtx = resolvedOpts.vocabularyContext, !vocabCtx.isEmpty {
            MeetingVocabularyCorrector.apply(to: &doc, context: vocabCtx)
        }

        // Names the user gave in Ambient, under the new speaker ids they carried over to.
        var carriedManualNames: [String: String] = [:]
        if isRediarization, var prior = priorDoc {
            let manual = speakerRenames
            if prior.isAmbient {
                // Names the user gave carry over. Ambient's own "you" is judged again.
                let present = Set(prior.speakers.map(\.id))
                for spk in prior.speakers where spk.isYou && manual[spk.id] == nil {
                    // A speaker the user named may since have been folded into this one.
                    let inherited = manual.contains { id, name in
                        !present.contains(id)
                            && prior.speakerRenames[spk.id]?.caseInsensitiveCompare(name) == .orderedSame
                    }
                    if !inherited { prior.speakerRenames[spk.id] = nil }
                }
            }
            // The prior transcript already carries every manifest rename / unknown decision (and
            // later edits), all keyed by the OLD speaker IDs: carry them over only where the new
            // speaker is provably the same person.
            var newEmbeddings: [String: [Float]] = [:]
            for spk in doc.speakers {
                if let e = spk.embedding, !e.isEmpty { newEmbeddings[spk.id] = e }
            }
            let idMap = remapPriorSpeakerIds(
                priorDoc: prior, priorEmbeddings: priorEmbeddings,
                newSpeakers: doc.speakers, newSegments: doc.segments, newEmbeddings: newEmbeddings)
            let priorUnknown = unknownSpeakerIds.union(
                (prior.speakerMatchDecisions ?? [:]).filter { $0.value == .unknown }.keys)
            speakerRenames = remapPriorSpeakerRenames(
                priorDoc: prior, priorEmbeddings: priorEmbeddings,
                newSpeakers: doc.speakers, newSegments: doc.segments, newEmbeddings: newEmbeddings,
                idMap: idMap)
            unknownSpeakerIds = Set(priorUnknown.compactMap { idMap[$0] }).subtracting(speakerRenames.keys)
            if prior.isAmbient {
                for old in manual.keys {
                    guard let new = idMap[old], let name = speakerRenames[new], name == prior.speakerRenames[old],
                          manual[new] != name else { continue }
                    carriedManualNames[new] = name
                }
            }
            Log.info("meeting re-diarization: carried \(speakerRenames.count)/\(prior.speakerRenames.count) speaker name(s) onto new speakers")
        }

        // Auto-match speakers against voiceprints enrolled from earlier meetings (never overriding
        // "You", explicit per-meeting renames, or "mark as unknown" decisions from manifest.jsonl).
        // Clear matches are labeled; unsure ones carry the assumed name plus a `?` suggestion.
        var embBySpeaker: [String: [Float]] = [:]
        for spk in doc.speakers where !spk.isYou {
            if let emb = spk.embedding, !emb.isEmpty {
                embBySpeaker[spk.id] = emb
            }
        }
        var suggestions: [String: SpeakerMatchSuggestion] = [:]
        let presentIdsForMatch = Set(doc.speakers.map(\.id))
        let enrolled = SpeakerVoiceprintStore.load(root: sessionDir.deletingLastPathComponent())
        if !embBySpeaker.isEmpty {
            MeetingStore.saveSpeakerEmbeddings(embBySpeaker, in: sessionDir)
            let guessable = embBySpeaker.filter { speakerRenames[$0.key] == nil && !unknownSpeakerIds.contains($0.key) }
            let matches = SpeakerVoiceprintStore.matchDetailed(
                embeddings: guessable, against: enrolled, sensitivity: resolvedOpts.speakerMatchSensitivity,
                claimedNames: Set(speakerRenames.filter { presentIdsForMatch.contains($0.key) }.values),
                ambientSelfEvidence: doc.isAmbient
                    ? AmbientSelfEvidence.bySpeaker(in: doc.segments, log: doc.ambientPresence) : nil)
            MeetingTranscriptDocument.applyMatches(
                matches,
                guessed: Set(guessable.keys),
                originalLabels: Dictionary(doc.speakers.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a }),
                renames: &speakerRenames,
                suggestions: &suggestions)
            if let summary = matches.logSummary { Log.info("meeting voiceprints: \(summary)") }
        }

        let presentSpeakerIds = Set(doc.speakers.map(\.id))
        doc.speakerRenames = speakerRenames
        doc.speakerSuggestions = suggestions
        doc.speakerMatchDecisions = Dictionary(
            uniqueKeysWithValues: unknownSpeakerIds.filter(presentSpeakerIds.contains).map { ($0, SpeakerMatchDecision.unknown) })
        let ownerName = SpeakerVoiceprintStore.selfEntry(in: enrolled)?.name
        for i in doc.speakers.indices {
            let id = doc.speakers[i].id
            guard let name = speakerRenames[id] else { continue }
            doc.speakers[i].displayName = name
            if doc.collab == nil, doc.speakers[i].deviceId == nil, suggestions[id] == nil,
               !unknownSpeakerIds.contains(id), ownerName?.caseInsensitiveCompare(name) == .orderedSame {
                doc.speakers[i].isYou = true
            }
        }
        for i in doc.segments.indices {
            if let r = speakerRenames[doc.segments[i].speakerId] { doc.segments[i].speakerLabel = r }
        }

        // One voice can't talk over itself: never ship `*(overlap)*` for a single-speaker recording.
        doc.clearOverlapIfSingleSpeaker()

        // Q6: Publish the full speaker-labeled transcript immediately before secondary post-processing
        // (CED-Tiny sound tagging, SenseVoice emotion tagging, and compact AAC archival) so the UI
        // renders the complete transcript with minimal TTFT.
        try MeetingStore.saveTranscript(doc, in: sessionDir)
        for (id, name) in carriedManualNames.sorted(by: { $0.key < $1.key }) {
            try? MeetingStore.appendManifestEvent(.speakerRenamed(speakerId: id, displayName: name), in: sessionDir)
        }
        progress?(MeetingFinalizeProgressProtocol.transcriptReadyMarker)

        var enriched = false
        // Detect non-voice background/reaction sound events via local Core ML CED-Tiny (AudioSet-527).
        if MeetingSoundEventDetector.shared.isAvailable {
            progress?("Tagging background sounds & audio events…")
            let micMapper = MeetingTimelineMapper(anchors: micAnchors)
            let sysMapper = MeetingTimelineMapper(anchors: sysAnchors)
            if doc.captureMode == .dualChannel && !micAudio.isEmpty && sysHasSpeech {
                doc.soundEvents = MeetingSoundEventDetector.shared.detectDualChannel(
                    mic: micAudio,
                    sys: sysAudio,
                    micMapper: micMapper,
                    sysMapper: sysMapper,
                    excludedSpans: dictationSpans
                )
            } else if !micAudio.isEmpty {
                doc.soundEvents = MeetingSoundEventDetector.shared.detect(
                    in: micAudio,
                    channel: .mic,
                    mapper: micMapper,
                    excludedSpans: dictationSpans
                )
            } else if !sysAudio.isEmpty {
                doc.soundEvents = MeetingSoundEventDetector.shared.detect(
                    in: sysAudio,
                    channel: .system,
                    mapper: sysMapper
                )
            }
            if !doc.soundEvents.isEmpty { enriched = true }
        }

        // Optional SenseVoice mood tags for the timeline's Mood ribbon (after the transcript exists,
        // so a missing or failing model can never cost the user their transcript).
        if resolvedOpts.emotionTagging && !doc.segments.isEmpty {
            if MeetingEmotionAnalyzer.isModelCached {
                progress?("Reading the room…")
                doc.segments = await MeetingEmotionAnalyzer.shared.annotate(
                    segments: doc.segments,
                    mic: useBoundedSlicing ? micAudio : MeetingAudioTrack(samples: procMic),
                    sys: useBoundedSlicing ? sysAudio : MeetingAudioTrack(samples: procSys),
                    progress: progress)
                doc.moodScanVersion = MeetingTranscriptDocument.currentMoodScanVersion
                enriched = true
            } else {
                Log.info("meeting-emotion: SenseVoice model not downloaded; skipping mood tags")
            }
        }

        if enriched {
            try MeetingStore.saveTranscript(doc, in: sessionDir)
        }
        if !MeetingStore.isEmptySession(doc, in: sessionDir) {
            let fm = FileManager.default
            let hasPlaybackM4A = MeetingStorageTier.hasUsablePlaybackAudio(in: sessionDir)
            let isPackageImported = CollabSessionState.load(in: sessionDir)?.phase == .packageImported
            let preserveImportedPlayback = isPackageImported && hasPlaybackM4A
            let hasRawMicWAVs = ((try? fm.contentsOfDirectory(atPath: micDir.path)) ?? [])
                .contains { $0.lowercased().hasSuffix(".wav") }
            let hasRawSysWAVs = ((try? fm.contentsOfDirectory(atPath: sysDir.path)) ?? [])
                .contains { $0.lowercased().hasSuffix(".wav") }
            if !preserveImportedPlayback && (hasRawMicWAVs || hasRawSysWAVs || !hasPlaybackM4A) {
                progress?("Compressing & archiving meeting audio…")
                MeetingStorageTier.archiveToCompactTier(
                    in: sessionDir,
                    mic: micAudio,
                    sys: sysAudio,
                    deleteRawWAVs: resolvedOpts.archiveToCompactTier
                )
            } else if WaveformCache.load(in: sessionDir) == nil,
                      let wf = try? WaveformCache.compute(mic: micAudio, sys: sysAudio)
            {
                WaveformCache.save(wf, in: sessionDir)
            }
        }
        if sessionDir.deletingLastPathComponent().standardizedFileURL == MeetingStore.rootDirectory.standardizedFileURL {
            MeetingSpeakerCollapseMigrator.stampFinalized(sessionId: doc.id)
        }
        return doc
    }

    /// Pre-downloads and compiles the Core ML models used for meeting finalization so stopping a
    /// meeting never blocks on first-time model downloads.
    static func prepareModels(progress: (@Sendable (String) -> Void)? = nil) async throws {
        if !MeetingModelsSetup.isNemotronDiarizerCached {
            progress?("Downloading NVIDIA Nemotron 3 diarizer…")
            _ = try await Nemotron3Models.loadFromHuggingFace(
                config: .offline, computeUnits: .cpuAndGPU)
        }
        if !MeetingModelsSetup.isWeSpeakerCached {
            progress?("Downloading WeSpeaker voiceprint embedder…")
            let embedManager = OfflineDiarizerManager(config: .default)
            try await embedManager.prepareModels()
        }
        if !MeetingModelsSetup.isFluidProCached {
            progress?("Downloading Fluid Speech Pro ASR…")
            try await Transcriber(model: .fluidPro).load { msg in progress?(msg) }
        }
        progress?("Meeting models ready")
    }

    /// Extracts an L2-normalized WeSpeaker voiceprint embedding from a 16 kHz mono WAV clip
    /// (used by `yap-helper speaker-embed` when adding a recorded voice signature sample).
    static func extractVoiceprintEmbedding(fromWAV wavURL: URL) async throws -> [Float] {
        let samples = try PCM16WAVFile.readFloats(from: wavURL)
        return try await extractVoiceprintEmbedding(fromSamples: samples)
    }

    /// Same as `extractVoiceprintEmbedding(fromWAV:)` for in-memory 16 kHz audio. Pass a prepared
    /// `manager` to embed many clips (multi-mic turn verification) without reloading WeSpeaker.
    static func extractVoiceprintEmbedding(
        fromSamples samples: [Float],
        manager existingManager: OfflineDiarizerManager? = nil
    ) async throws -> [Float] {
        let dur = Double(samples.count) / 16_000.0
        guard dur >= 1.5 else {
            throw NSError(
                domain: "Yap", code: 21,
                userInfo: [NSLocalizedDescriptionKey: "Voice sample is too short (\(String(format: "%.1f", dur)) s). Please speak for at least 2 seconds."])
        }
        guard MeetingASRRunner.hasSpeechEnergy(samples, thresholdRMS: 0.006) else {
            throw NSError(
                domain: "Yap", code: 22,
                userInfo: [NSLocalizedDescriptionKey: "No clear speech detected in the voice sample. Check your microphone and try again."])
        }
        let embedManager: OfflineDiarizerManager
        if let existingManager {
            embedManager = existingManager
        } else {
            embedManager = OfflineDiarizerManager(config: .default)
            let cpuCfg = MLModelConfiguration()
            cpuCfg.computeUnits = .cpuOnly
            try await embedManager.prepareModels(configuration: cpuCfg)
        }
        let embs = try await embedManager.embedSpans(
            audioSource: ArrayAudioSampleSource(samples: samples),
            spans: [0.0..<min(dur, 12.0)])
        guard let first = embs.first, !first.isEmpty else {
            throw NSError(
                domain: "Yap", code: 23,
                userInfo: [NSLocalizedDescriptionKey: "Could not extract a voice signature from that clip."])
        }
        let unit = SpeakerVoiceprintStore.normalize(SpeakerVoiceprintStore.sanitizeWeSpeaker(first))
        guard !unit.isEmpty else {
            throw NSError(
                domain: "Yap", code: 24,
                userInfo: [NSLocalizedDescriptionKey: "Voice signature was degenerate; please try recording again."])
        }
        return unit
    }

    static func eligibleVoiceTurns(in doc: MeetingTranscriptDocument, matchingIds: Set<String>,
                                   reviewedIDs: Set<String>?) -> [MeetingSegment] {
        doc.segments
            .filter { seg in
                !seg.isProvisional && !seg.isOverlap && !seg.isPeerMuted
                    && (reviewedIDs?.contains(seg.id) ?? true)
                    && matchingIds.contains(seg.speakerId)
                    // Named or merged by an agent, and not confirmed: no Voice ID learns from it.
                    && doc.agentSpeakerEdits?[seg.speakerId] == nil
                    && doc.voiceOptOutSpeakers?.contains(seg.speakerId) != true
                    && (seg.end - seg.start) >= 1.8
            }
            .sorted { $0.start < $1.start }
    }

    /// Selects up to `maxClips` well-spaced clean turns spoken by `speakerName` in `sessionId`,
    /// extracts 256-d WeSpeaker embeddings off the ANE (`.cpuOnly`), and enrolls all diverse
    /// samples into `SpeakerVoiceprintStore` so future meetings recognize that person far better.
    @discardableResult
    static func harvestMultiTurnVoiceSamples(
        sessionId: String,
        speakerName: String,
        markAsSelf: Bool = false,
        maxClips: Int = 5,
        reviewedIDs: Set<String>? = nil,
        root: URL = MeetingStore.rootDirectory
    ) async -> Int {
        let clean = speakerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.lowercased() != "you", !MeetingSpeaker.isUnnamedLabel(clean) else { return 0 }
        let dir = MeetingStore.sessionDirectory(id: sessionId, root: root)
        guard let doc = MeetingStore.loadTranscript(in: dir) else { return 0 }

        let matchingIds = Set(doc.speakers.compactMap { spk -> String? in
            doc.resolvedLabel(for: spk.id).caseInsensitiveCompare(clean) == .orderedSame ? spk.id : nil
        })
        guard !matchingIds.isEmpty else { return 0 }

        let eligible = eligibleVoiceTurns(in: doc, matchingIds: matchingIds, reviewedIDs: reviewedIDs)
        guard !eligible.isEmpty else { return 0 }

        // Pick up to `maxClips` turns spread evenly across the session (preferring the longest turn
        // in each time bucket) so prosody, volume, and room acoustics are richly represented.
        let picked: [MeetingSegment]
        if eligible.count <= maxClips {
            picked = eligible
        } else {
            var chosen: [MeetingSegment] = []
            let bucketSize = Double(eligible.count) / Double(maxClips)
            for b in 0..<maxClips {
                let lo = Int(floor(Double(b) * bucketSize))
                let hi = min(eligible.count, max(lo + 1, Int(floor(Double(b + 1) * bucketSize))))
                if let best = eligible[lo..<hi].max(by: { ($0.end - $0.start) < ($1.end - $1.start) }) {
                    chosen.append(best)
                }
            }
            picked = chosen
        }

        // Load audio for the session (WAV fast path, else resample m4a/chunks).
        let samples16k = loadPlaybackSamples16k(in: dir)
        guard !samples16k.isEmpty else { return 0 }

        guard let embedManager = await MeetingWarmModelCache.shared.embedManager(computeUnits: .cpuOnly) else {
            return 0
        }

        let sr = 16_000.0
        var harvested: [[Float]] = []
        var sourceIDs: [String] = []
        let clock = doc.isAmbient ? AmbientMomentClock(doc: doc, fallbackDuration: 0) : AmbientMomentClock(total: 0)
        for seg in picked {
            guard let audioStart = clock.audioTime(for: seg.start),
                  let audioEnd = clock.audioTime(for: seg.end) else { continue }
            let start = audioStart + 0.05
            let end = min(Double(samples16k.count) / sr, min(audioEnd - 0.05, audioStart + AmbientVoiceSamples.maxClipSeconds))
            guard end - start >= 1.6 else { continue }
            let s0 = Int(round(start * sr))
            let s1 = min(samples16k.count, Int(round(end * sr)))
            guard s1 - s0 >= Int(1.5 * sr) else { continue }
            let clip = Array(samples16k[s0..<s1])
            if let emb = try? await extractVoiceprintEmbedding(fromSamples: clip, manager: embedManager),
               !emb.isEmpty
            {
                harvested.append(emb)
                sourceIDs.append(seg.id)
            }
        }
        guard !harvested.isEmpty else { return 0 }
        // The user may have corrected a turn while the model was running.
        return MeetingStore.withSpeakerReviewLock {
            guard let latest = MeetingStore.loadTranscript(in: dir) else { return 0 }
            let valid = Set(latest.segments.filter {
                !$0.isPeerMuted && !$0.isOverlap && !$0.isProvisional && matchingIds.contains($0.speakerId)
                    && latest.agentSpeakerEdits?[$0.speakerId] == nil
                    && latest.voiceOptOutSpeakers?.contains($0.speakerId) != true
                    && latest.resolvedLabel(for: $0.speakerId).caseInsensitiveCompare(clean) == .orderedSame
            }.map(\.id))
            guard Set(sourceIDs).isSubset(of: valid) else { return 0 }
            let primarySpkId = matchingIds.sorted().first ?? "SPEAKER"
            return SpeakerVoiceprintStore.enrollTurnSamples(
                name: clean, embeddings: harvested, segmentIDs: sourceIDs,
                sourceLabel: doc.title, meetingId: doc.id, speakerId: primarySpkId,
                markAsSelf: markAsSelf, root: root)
        }
    }

    /// Loads 16 kHz mono Float samples from a session's playback audio (`audio.wav`, `audio.m4a`,
    /// or stitched mic/sys chunks) without requiring callers to import `FluidAudio`.
    static func loadPlaybackSamples16k(in dir: URL) -> [Float] {
        guard let playbackURL = MeetingStore.ensurePlaybackAudio(in: dir) else { return [] }
        if playbackURL.pathExtension.lowercased() == "wav",
           let pcm = try? PCM16WAVFile.readFloats(from: playbackURL), !pcm.isEmpty
        {
            return pcm
        }
        return (try? AudioConverter().resampleAudioFile(playbackURL)) ?? []
    }
}

// MARK: - Re-diarization rename remapping

extension MeetingFinalizer {
    /// Embedding cosine that proves an old and a new speaker are the same voice (mutual best).
    static let renameRemapCosine: Float = 0.65
    /// Temporal IoU of their turns that proves it on its own.
    static let renameRemapIoU: Double = 0.5

    /// One-to-one `oldSpeakerId -> newSpeakerId` for a re-diarized transcript, linking only pairs
    /// proven to be the same person: turns that line up in time (IoU `>= 0.5`), or voices that
    /// agree (`>= 0.65` cosine) as each other's best match. `YOU` (a channel, not a cluster)
    /// maps to itself. Everything unproven is left out.
    static func remapPriorSpeakerIds(
        priorDoc: MeetingTranscriptDocument,
        priorEmbeddings: [String: [Float]],
        newSpeakers: [MeetingSpeaker],
        newSegments: [MeetingSegment],
        newEmbeddings: [String: [Float]]
    ) -> [String: String] {
        var map: [String: String] = [:]
        let newIds = Set(newSpeakers.map(\.id)).union(newSegments.map(\.speakerId))
        let oldIds = Set(priorDoc.speakers.map(\.id)).union(priorDoc.segments.map(\.speakerId))
        if oldIds.contains("YOU") && newIds.contains("YOU") { map["YOU"] = "YOU" }

        // Ambient no longer has a "YOU" channel: an old one the user named is matched like any voice.
        let channelIds: Set<String> = priorDoc.isAmbient && !newIds.contains("YOU") ? [] : ["YOU"]
        let olds = oldIds.subtracting(channelIds).sorted()
        let news = newIds.subtracting(["YOU"]).sorted()
        guard !olds.isEmpty, !news.isEmpty else { return map }

        func spans(_ id: String, _ segs: [MeetingSegment]) -> [(Double, Double)] {
            segs.filter { $0.speakerId == id && $0.end > $0.start }.map { ($0.start, $0.end) }
        }
        func total(_ s: [(Double, Double)]) -> Double { s.reduce(0) { $0 + ($1.1 - $1.0) } }
        func intersection(_ a: [(Double, Double)], _ b: [(Double, Double)]) -> Double {
            var t = 0.0
            for x in a { for y in b { let d = min(x.1, y.1) - max(x.0, y.0); if d > 0 { t += d } } }
            return t
        }
        func embedding(old id: String) -> [Float]? {
            let raw = priorEmbeddings[id] ?? priorDoc.speakers.first(where: { $0.id == id })?.embedding
            return raw.flatMap { $0.isEmpty ? nil : SpeakerVoiceprintStore.normalize($0) }
        }
        func embedding(new id: String) -> [Float]? {
            let raw = newEmbeddings[id] ?? newSpeakers.first(where: { $0.id == id })?.embedding
            return raw.flatMap { $0.isEmpty ? nil : SpeakerVoiceprintStore.normalize($0) }
        }

        var iou: [String: [String: Double]] = [:]
        var cos: [String: [String: Float]] = [:]
        let newSpans = Dictionary(uniqueKeysWithValues: news.map { ($0, spans($0, newSegments)) })
        let newEmb = Dictionary(uniqueKeysWithValues: news.map { ($0, embedding(new: $0)) })
        for o in olds {
            let oSpans = spans(o, priorDoc.segments)
            let oEmb = embedding(old: o)
            for n in news {
                let inter = intersection(oSpans, newSpans[n] ?? [])
                let union = total(oSpans) + total(newSpans[n] ?? []) - inter
                iou[o, default: [:]][n] = union > 0 ? inter / union : 0
                if let a = oEmb, let b = newEmb[n] ?? nil, a.count == b.count {
                    cos[o, default: [:]][n] = SpeakerVoiceprintStore.cosine(a, b)
                }
            }
        }

        // Candidate links, strongest evidence first: temporal IoU, then mutual-best voice match.
        var candidates: [(old: String, new: String, strength: Double)] = []
        for o in olds {
            for n in news {
                let i = iou[o]?[n] ?? 0
                if i >= renameRemapIoU { candidates.append((o, n, 1.0 + i)) }
            }
            guard let (bestNew, bestCos) = cos[o]?.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }),
                  bestCos >= renameRemapCosine
            else { continue }
            let bestOldForNew = olds
                .compactMap { other in cos[other]?[bestNew].map { (other, $0) } }
                .max(by: { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 > $1.0 })
            guard bestOldForNew?.0 == o else { continue }
            candidates.append((o, bestNew, Double(bestCos)))
        }
        candidates.sort { $0.strength != $1.strength ? $0.strength > $1.strength : ($0.old, $0.new) < ($1.old, $1.new) }
        var usedNew: Set<String> = []
        for c in candidates where map[c.old] == nil && !usedNew.contains(c.new) {
            map[c.old] = c.new
            usedNew.insert(c.new)
        }
        return map
    }

    /// Prior speaker names re-keyed onto the re-diarized speakers (`newSpeakerId -> name`). Only
    /// confirmed names move (a prior `?` guess is dropped so fresh Voice ID matching decides), only
    /// through a proven `remapPriorSpeakerIds` link, and never onto two speakers.
    static func remapPriorSpeakerRenames(
        priorDoc: MeetingTranscriptDocument,
        priorEmbeddings: [String: [Float]],
        newSpeakers: [MeetingSpeaker],
        newSegments: [MeetingSegment],
        newEmbeddings: [String: [Float]],
        idMap: [String: String]? = nil
    ) -> [String: String] {
        let map = idMap ?? remapPriorSpeakerIds(
            priorDoc: priorDoc, priorEmbeddings: priorEmbeddings,
            newSpeakers: newSpeakers, newSegments: newSegments, newEmbeddings: newEmbeddings)
        let guesses = priorDoc.speakerSuggestions ?? [:]
        var out: [String: String] = [:]
        var usedNames: Set<String> = []
        for (oldId, name) in priorDoc.speakerRenames.sorted(by: { $0.key < $1.key }) {
            guard guesses[oldId] == nil, let newId = map[oldId], out[newId] == nil else { continue }
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, usedNames.insert(clean.lowercased()).inserted else { continue }
            out[newId] = clean
        }
        return out
    }
}
