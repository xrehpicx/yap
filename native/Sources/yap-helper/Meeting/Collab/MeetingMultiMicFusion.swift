import AVFoundation
import Accelerate
import CoreML
import FluidAudio
import Foundation

// MARK: - Injectable Providers (deterministic mocks in `swift test`)

struct MeetingASRRequest: Sendable {
    var trackId: String
    var audio: [Float]
    /// Session seconds of `audio[0]`.
    var startSeconds: Double
    var channel: MeetingChannel
    var speakerId: String
}

/// Transcribes one slice of one track. Returned word times are **relative to the slice start**.
protocol MeetingASRProvider: Sendable {
    func transcribe(_ request: MeetingASRRequest) async throws -> [MeetingTimedWord]
}

struct MeetingEmbeddingRequest: Sendable {
    var trackId: String
    var audio: [Float]
    var startSeconds: Double
    var endSeconds: Double
}

/// Returns an L2-normalized speaker embedding for a clip, or nil when none can be extracted.
protocol MeetingEmbeddingProvider: Sendable {
    func embedding(for request: MeetingEmbeddingRequest) async throws -> [Float]?
}

/// Splits continuous audio into speakers (guest attribution & remote system-audio speakers).
protocol MeetingDiarizationProvider: Sendable {
    func diarize(audio: [Float]) async throws -> MeetingDiarizationOutput
}

/// Production ASR: `MeetingASRRunner`, keeping one TDT model loaded for every region.
actor MeetingASRRunnerProvider: MeetingASRProvider {
    private let engine: MeetingASREngineID
    private let computeUnits: MLComputeUnits
    private var manager: AsrManager?

    init(engine: MeetingASREngineID, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) {
        // The MLX worker needs whole-file context; multi-mic regions use the Core ML engines.
        self.engine = engine.isNativeCoreML ? engine : .fluidPro
        self.computeUnits = computeUnits
    }

    func transcribe(_ request: MeetingASRRequest) async throws -> [MeetingTimedWord] {
        switch engine {
        case .fluidPro, .parakeetV3, .parakeetUltra, .parakeetV2:
            if manager == nil {
                manager = try await MeetingASRRunner.loadTDTManager(engine: engine, computeUnits: computeUnits, progress: nil)
            }
            return try await MeetingASRRunner.transcribeTDT(
                audio: request.audio, manager: manager!, channel: request.channel, speakerId: request.speakerId)
        default:
            return try await MeetingASRRunner.transcribeLongForm(
                engine: engine, audio: request.audio, channel: request.channel,
                speakerId: request.speakerId, computeUnits: computeUnits).words
        }
    }
}

/// Production embeddings: `MeetingFinalizer.extractVoiceprintEmbedding` (WeSpeaker), loaded once.
actor MeetingWeSpeakerEmbeddingProvider: MeetingEmbeddingProvider {
    private var manager: OfflineDiarizerManager?

    func embedding(for request: MeetingEmbeddingRequest) async throws -> [Float]? {
        if manager == nil {
            let m = OfflineDiarizerManager(config: .default)
            try await m.prepareModels()
            manager = m
        }
        return try? await MeetingFinalizer.extractVoiceprintEmbedding(fromSamples: request.audio, manager: manager)
    }
}

/// Production diarization: `MeetingDiarizerRunner`.
struct MeetingDiarizerRunnerProvider: MeetingDiarizationProvider {
    var engine: MeetingDiarizerID
    var computeUnits: MLComputeUnits = .cpuAndNeuralEngine

    func diarize(audio: [Float]) async throws -> MeetingDiarizationOutput {
        try await MeetingDiarizerRunner.run(engine: engine, audio: audio, audioFileURL: nil, computeUnits: computeUnits)
    }
}

// MARK: - Streaming Track Sources

/// Random-access 16 kHz mono samples addressed by a local index; reads outside the source are zero.
protocol MeetingTrackSampleSource: AnyObject {
    var sampleCount: Int64 { get }
    func readSamples(from start: Int64, count: Int) -> [Float]
}

final class MeetingInMemorySampleSource: MeetingTrackSampleSource {
    let samples: [Float]
    init(_ samples: [Float]) { self.samples = samples }
    var sampleCount: Int64 { Int64(samples.count) }

    func readSamples(from start: Int64, count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: max(0, count))
        let s0 = max(0, start)
        let s1 = min(Int64(samples.count), start + Int64(count))
        guard s1 > s0 else { return out }
        for i in s0..<s1 { out[Int(i - start)] = samples[Int(i)] }
        return out
    }
}

/// Streams `%06d.wav` PCM16 chunks straight from disk: only the requested range is ever decoded,
/// so 6 mics × 2 h never sit in memory at once.
final class MeetingChunkedWAVSampleSource: MeetingTrackSampleSource {
    struct Chunk: Sendable {
        let url: URL
        /// Local index of this chunk's first sample.
        let startIndex: Int64
        let frames: Int64
    }

    let chunks: [Chunk]
    let sampleCount: Int64

    init(chunks: [Chunk]) {
        self.chunks = chunks.filter { $0.frames > 0 }.sorted { $0.startIndex < $1.startIndex }
        self.sampleCount = self.chunks.map { $0.startIndex + $0.frames }.max() ?? 0
    }

    static func frameCount(of url: URL) -> Int64 {
        PCM16WAVFile.repairHeaderIfNeeded(at: url)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > Int64(PCM16WAVFile.headerSize)
        else { return 0 }
        return (size - Int64(PCM16WAVFile.headerSize)) / Int64(PCM16WAVFile.bytesPerSample)
    }

    /// Back-to-back chunks of every `*.wav` in `directory` (sorted by name), starting at index 0.
    static func scanning(directory: URL) -> MeetingChunkedWAVSampleSource {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        var chunks: [Chunk] = []
        var cursor: Int64 = 0
        for url in entries.filter({ $0.pathExtension.lowercased() == "wav" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let frames = frameCount(of: url)
            guard frames > 0 else { continue }
            chunks.append(Chunk(url: url, startIndex: cursor, frames: frames))
            cursor += frames
        }
        return MeetingChunkedWAVSampleSource(chunks: chunks)
    }

    func readSamples(from start: Int64, count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: max(0, count))
        let end = start + Int64(count)
        for c in chunks {
            let c0 = c.startIndex
            let c1 = c.startIndex + c.frames
            if c1 <= start { continue }
            if c0 >= end { break }
            let s0 = max(start, c0)
            let s1 = min(end, c1)
            guard s1 > s0,
                  let part = try? PCM16WAVFile.readFloats(from: c.url, offsetFrames: Int(s0 - c0), maxFrames: Int(s1 - s0))
            else { continue }
            let dst = Int(s0 - start)
            for i in 0..<min(part.count, out.count - dst) { out[dst + i] = part[i] }
        }
        return out
    }
}

// MARK: - Master Grid & Tracks

/// 16 kHz master sample grid. Sample 0 sits at `originSeconds`, which may be **negative** when a
/// peer captured audio before the host's session origin (never collapsed to 0).
struct MeetingMasterGrid: Equatable, Sendable {
    var originSeconds: Double
    var totalSamples: Int64
    var sampleRate: Int = 16_000
    var frameSamples: Int = 320

    var frameSeconds: Double { Double(frameSamples) / Double(sampleRate) }
    var frameCount: Int { Int(totalSamples / Int64(frameSamples)) }
    var durationSeconds: Double { Double(totalSamples) / Double(sampleRate) }

    func seconds(forMasterSample m: Int64) -> Double { originSeconds + Double(m) / Double(sampleRate) }
    func masterSample(forSeconds t: Double) -> Int64 { Int64(((t - originSeconds) * Double(sampleRate)).rounded()) }
    func frameCenterSeconds(_ f: Int) -> Double { originSeconds + (Double(f) + 0.5) * frameSeconds }
}

struct MeetingFusionTrack {
    enum Kind: String, Sendable {
        case room
        case system
    }

    /// A contiguous capture run placed on the session clock by a linear map.
    struct Piece {
        let source: MeetingTrackSampleSource
        /// Session seconds of the source's local sample 0.
        let sessionStartSeconds: Double
        /// Session seconds per local sample (1/16000 ± drift).
        let secondsPerSample: Double

        var sessionEndSeconds: Double { sessionStartSeconds + Double(source.sampleCount) * secondsPerSample }
    }

    let id: String
    let kind: Kind
    /// The Yap Mac that captured this track (nil only in synthetic tests).
    let ownerDeviceId: String?
    var displayName: String
    var pieces: [Piece]
    /// Nil = auto-detect narrowband (Bluetooth HFP) from the above-4 kHz energy.
    var isNarrowband: Bool?
    /// Constant capture latency vs the host mic; positive = this track's audio arrives late.
    var lagCorrectionSeconds: Double = 0

    init(
        id: String, kind: Kind, ownerDeviceId: String?, displayName: String,
        pieces: [Piece], isNarrowband: Bool? = nil, lagCorrectionSeconds: Double = 0
    ) {
        self.id = id
        self.kind = kind
        self.ownerDeviceId = ownerDeviceId
        self.displayName = displayName
        self.pieces = pieces
        self.isNarrowband = isNarrowband
        self.lagCorrectionSeconds = lagCorrectionSeconds
    }

    /// Single in-memory piece starting at `startSeconds` (tests, short clips).
    static func inMemory(
        id: String, kind: Kind, ownerDeviceId: String?, displayName: String? = nil,
        samples: [Float], startSeconds: Double = 0, isNarrowband: Bool? = nil
    ) -> MeetingFusionTrack {
        MeetingFusionTrack(
            id: id, kind: kind, ownerDeviceId: ownerDeviceId, displayName: displayName ?? id,
            pieces: [Piece(source: MeetingInMemorySampleSource(samples), sessionStartSeconds: startSeconds, secondsPerSample: 1.0 / 16_000)],
            isNarrowband: isNarrowband)
    }

    var startSessionSeconds: Double? {
        pieces.filter { $0.source.sampleCount > 0 }.map { $0.sessionStartSeconds - lagCorrectionSeconds }.min()
    }

    var endSessionSeconds: Double? {
        pieces.filter { $0.source.sampleCount > 0 }.map { $0.sessionEndSeconds - lagCorrectionSeconds }.max()
    }

    /// Reads `count` master-grid samples starting at master sample `masterStart`, zero-filling any
    /// time this track did not capture. Each block is re-anchored through the clock fit, so drift
    /// error stays bounded by the block length (a few ms at 80 ppm × 30 s).
    func readAligned(grid: MeetingMasterGrid, masterStart: Int64, count: Int) -> (samples: [Float], covered: [Range<Int>]) {
        var out = [Float](repeating: 0, count: max(0, count))
        var covered: [Range<Int>] = []
        let t0 = grid.seconds(forMasterSample: masterStart) + lagCorrectionSeconds
        for p in pieces where p.source.sampleCount > 0 && p.secondsPerSample > 0 {
            let local0 = Int64(((t0 - p.sessionStartSeconds) / p.secondsPerSample).rounded())
            let s0 = max(0, local0)
            let s1 = min(p.source.sampleCount, local0 + Int64(count))
            guard s1 > s0 else { continue }
            let part = p.source.readSamples(from: s0, count: Int(s1 - s0))
            let dst = Int(s0 - local0)
            for i in 0..<part.count { out[dst + i] = part[i] }
            covered.append(dst..<(dst + part.count))
        }
        return (out, covered)
    }

    /// Reads `[startSeconds, endSeconds)` of session time on a temporary grid.
    func readSessionRange(startSeconds: Double, endSeconds: Double, sampleRate: Int = 16_000) -> [Float] {
        let n = max(0, Int(((endSeconds - startSeconds) * Double(sampleRate)).rounded()))
        guard n > 0 else { return [] }
        let grid = MeetingMasterGrid(originSeconds: startSeconds, totalSamples: Int64(n), sampleRate: sampleRate)
        return readAligned(grid: grid, masterStart: 0, count: n).samples
    }
}

// MARK: - Multi-Mic + Hybrid Acoustic Fusion

enum MeetingMultiMicFusion {
    struct Config: Sendable {
        var sampleRate: Int = 16_000
        var frameSeconds: Double = 0.02
        /// Streaming block length: memory is O(tracks × block), never O(tracks × meeting).
        var blockSeconds: Double = 30
        /// Primary winner must reach this voice-band SNR.
        var activeSNRdB: Float = 8
        /// An already-active mic stays active down to this SNR (hysteresis).
        var releaseSNRdB: Float = 5
        /// A challenger must beat the current winner by this much to take over.
        var switchMarginDB: Float = 3
        /// Consecutive frames (20 ms each) a challenger must beat an active winner before switching
        /// (prevents 20–60 ms room-reflection dips from slicing one speaker into fake bleed blips).
        var switchHoldFrames: Int = 5
        /// Double-talk: a second mic must exceed the predicted room bleed by this margin.
        var doubleTalkMarginDB: Float = 6
        /// Tie-breaker penalty for narrowband (Bluetooth HFP) mics on shared room voices.
        var narrowbandPenaltyDB: Float = 2
        var noiseFloorWindowSeconds: Double = 10
        var noiseFloorHopSeconds: Double = 1
        var noiseFloorPercentile: Double = 0.10
        var noiseFloorMinRMS: Float = 1e-4
        /// Lower bound on the noise floor used for *cross-mic winner scoring* (~−52 dB). Prevents
        /// an ultra-quiet mic (−72 dB) from stealing a talker who is acoustically louder on another
        /// clean mic (−50 dB), while loud fan/HVAC noise (−20 dB) still gets full SNR penalty.
        var winnerScoreNoiseFloorRMS: Float = 0.0025
        /// Noise floor may fall instantly but rises at most this fast (speech-dense windows).
        var noiseFloorMaxRiseDBPerSecond: Float = 1.5
        /// Coupling `G[i→j]` (dB) before it has been learned: unlearned pairs never double-talk.
        var initialCouplingDB: Float = 0
        /// Minimum SNR (dB) on the winning mic for a frame to contribute to pairwise coupling stats.
        var couplingMinWinnerSNRdB: Float = 12
        /// Minimum winner frames required before enabling double-talk detection for a pair `(w, j)`.
        var couplingMinFrames: Int = 40
        /// Minimum sustained duration (s) for a standalone secondary (double-talk-only) run.
        var minSecondaryRunSeconds: Double = 0.20
        /// Minimum mean excess (dB) above learned coupling for a standalone secondary run.
        var minSecondaryRunExcessDB: Float = 7.5
        var speechPadSeconds: Double = 0.25
        var mergeGapSeconds: Double = 0.45
        var minSpeechSeconds: Double = 0.14
        /// Room mics inactive for playback are attenuated by this much (never naively summed).
        var inactiveGainDB: Float = -24
        var crossfadeSeconds: Double = 0.02
        var systemActiveRMS: Float = 0.006
        /// System activity this far back still counts (speaker → mic acoustic delay).
        var systemLookbackSeconds: Double = 0.24
        /// Room-mic floor handed to `MeetingBleedGate` (quiet distant talkers must survive it).
        var gateMicFloorRMS: Float = 0.004
        /// Narrowband when above-4.2 kHz energy sits this far below voice-band energy.
        var narrowbandRatioDB: Float = -30
        /// Turns shorter than this keep the mic owner's label (embeddings are too noisy).
        var minVerificationSeconds: Double = 3.0
        var maxEmbeddingSeconds: Double = 12.0
        var voiceprintMinCosine: Float = 0.62
        var voiceprintMinMargin: Float = 0.06
        /// Only reject the mic's own owner as an unknown guest when their cosine falls below this
        /// floor (avoids creating phantom guests from off-axis laptop mics or room reverb).
        var guestRejectOwnerMaxCosine: Float = 0.45
        var echoWindowSeconds: Double = 0.35
        /// Guest audio is sent through the diarizer only when there is at least this much of it.
        var minGuestDiarizationSeconds: Double = 10
        /// Diarize a room track's solo regions when any region reaches this duration, so multiple
        /// people talking near one laptop mic never collapse into a single owner turn.
        var minRoomDiarizationRegionSeconds: Double = 6.0
        /// Or when total non-overlap speech on a room track reaches this duration.
        var minRoomDiarizationTotalSeconds: Double = 10.0
        /// Diarized room slot matching the mic owner's saved Voice ID at or above this cosine stays
        /// with the mic owner (prevents off-axis / loud / quiet turns from spawning phantom guests).
        var roomDiarizationOwnerKeepCosine: Float = 0.50
        /// Diarized room slots whose embeddings match at or above this cosine are merged as the
        /// same speaker (guarantees single-speaker monologues never over-split).
        var roomDiarizationSameSpeakerCosine: Float = 0.54
        /// Diarized sub-speakers shorter than this without a confident participant match are folded
        /// into the dominant speaker so brief glitches never spawn phantom guests.
        var roomDiarizationMinSubSpeakerSeconds: Double = 0.8

        static let `default` = Config()

        var frameSamples: Int { max(1, Int((Double(sampleRate) * frameSeconds).rounded())) }

        var regionConfig: MeetingBleedGate.Config {
            var c = MeetingBleedGate.Config.default
            c.sampleRate = sampleRate
            c.frameSeconds = frameSeconds
            c.speechPadSeconds = speechPadSeconds
            c.mergeGapSeconds = mergeGapSeconds
            c.minSpeechSeconds = minSpeechSeconds
            return c
        }
    }

    /// Session-time span where some room tracks must be ignored (mute / private dictation).
    struct Exclusion: Equatable, Sendable {
        /// Nil = every room track.
        var trackIds: Set<String>?
        var startSeconds: Double
        var endSeconds: Double

        func applies(to trackId: String) -> Bool { trackIds?.contains(trackId) ?? true }
    }

    struct RoomTrackAnalysis: Sendable {
        let trackId: String
        let ownerDeviceId: String?
        var voiceRMS: [Float]
        var noiseFloor: [Float]
        var snrDB: [Float]
        /// True where the system bleed gate attributed this mic's energy to call audio.
        var bleedMask: [Bool]
        var excludedMask: [Bool]
        var activeMask: [Bool]
        /// Owned speech regions in **session seconds**.
        var regions: [MeetingBleedGate.Region]
        var meanSNR: Float
        var isNarrowband: Bool
        var primaryFrames: Int
        var doubleTalkFrames: Int
    }

    struct SystemTrackAnalysis: Sendable {
        let trackId: String
        var rms: [Float]
        var coveredFrames: Int
        var activeFrames: Int
        var regions: [MeetingBleedGate.Region]
    }

    struct Analysis: Sendable {
        var grid: MeetingMasterGrid
        var room: [RoomTrackAnalysis]
        var system: [SystemTrackAnalysis]
        /// Primary winner per frame (room track index, −1 = nobody).
        var winner: [Int]
        /// Learned room coupling `G[i→j]` in dB.
        var couplingDB: [[Float]]
        var selectedSystemIndex: Int?
        var systemActiveMask: [Bool]

        var frameCount: Int { grid.frameCount }
    }

    // MARK: Grid

    static func makeGrid(tracks: [MeetingFusionTrack], config: Config = .default) -> MeetingMasterGrid? {
        let starts = tracks.compactMap(\.startSessionSeconds)
        let ends = tracks.compactMap(\.endSessionSeconds)
        guard let start = starts.min(), let end = ends.max(), end > start else { return nil }
        let frame = config.frameSeconds
        // Always include session 0 (playback time == transcript time), extend earlier for
        // pre-origin peer audio, and stay on the frame lattice through 0.
        let origin = (min(0, start) / frame).rounded(.down) * frame
        let frames = Int64(((end - origin) / frame).rounded(.up))
        return MeetingMasterGrid(
            originSeconds: origin, totalSamples: frames * Int64(config.frameSamples),
            sampleRate: config.sampleRate, frameSamples: config.frameSamples)
    }

    // MARK: Analysis (Steps 1–3)

    static func analyze(
        room: [MeetingFusionTrack],
        system: [MeetingFusionTrack],
        grid: MeetingMasterGrid,
        exclusions: [Exclusion] = [],
        config: Config = .default
    ) -> Analysis {
        let F = grid.frameCount
        let fs = grid.frameSamples
        let N = room.count
        let S = system.count
        var voice = [[Float]](repeating: [Float](repeating: 0, count: F), count: N)
        var above = [[Float]](repeating: [Float](repeating: 0, count: F), count: N)
        var covered = [[Bool]](repeating: [Bool](repeating: false, count: F), count: N)
        var gateLocal = [[Bool]](repeating: [Bool](repeating: true, count: F), count: N)
        var sysRMS = [[Float]](repeating: [Float](repeating: 0, count: F), count: S)
        var sysCovered = [Int](repeating: 0, count: S)

        let voiceFilters = room.map { _ in CollabVoiceBand.makeFilter(sampleRate: config.sampleRate) }
        let aboveFilters = room.map { _ in CollabVoiceBand.makeAboveBandFilter(sampleRate: config.sampleRate) }
        var gateConfig = MeetingBleedGate.Config.default
        gateConfig.sampleRate = config.sampleRate
        gateConfig.frameSeconds = config.frameSeconds
        gateConfig.micNoiseFloorRMS = config.gateMicFloorRMS
        gateConfig.sysActiveRMS = config.systemActiveRMS

        func frameCoverage(_ ranges: [Range<Int>], frames: Int) -> [Bool] {
            var cov = [Bool](repeating: false, count: frames)
            for r in ranges {
                let f0 = r.lowerBound / fs
                let f1 = min(frames, (r.upperBound + fs - 1) / fs)
                if f1 > f0 { for f in f0..<f1 { cov[f] = true } }
            }
            return cov
        }

        // Step 1 + 2 in one streaming pass over master-grid blocks.
        let blockFrames = max(50, Int((config.blockSeconds / config.frameSeconds).rounded()))
        var blockStart = 0
        while blockStart < F {
            let nF = min(blockFrames, F - blockStart)
            let count = nF * fs
            let mStart = Int64(blockStart * fs)

            var sysBlocks: [[Float]] = []
            sysBlocks.reserveCapacity(S)
            for s in 0..<S {
                let (x, cov) = system[s].readAligned(grid: grid, masterStart: mStart, count: count)
                let rms = CollabVoiceBand.frameRMS(x, hop: fs, window: fs)
                let fc = frameCoverage(cov, frames: nF)
                for k in 0..<min(nF, rms.count) {
                    sysRMS[s][blockStart + k] = rms[k]
                    if fc[k] { sysCovered[s] += 1 }
                }
                sysBlocks.append(x)
            }
            let sysBlockActive = sysBlocks.map { b -> Bool in
                var r: Float = 0
                b.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &r, vDSP_Length(b.count)) }
                return r >= config.systemActiveRMS * 0.25
            }

            for m in 0..<N {
                let (x, cov) = room[m].readAligned(grid: grid, masterStart: mStart, count: count)
                let fc = frameCoverage(cov, frames: nF)
                let band = voiceFilters[m]?.process(x) ?? x
                let hi = aboveFilters[m]?.process(x) ?? []
                let vr = CollabVoiceBand.frameRMS(band, hop: fs, window: fs)
                let ar = CollabVoiceBand.frameRMS(hi, hop: fs, window: fs)
                for k in 0..<nF {
                    let f = blockStart + k
                    covered[m][f] = fc[k]
                    voice[m][f] = k < vr.count ? vr[k] : 0
                    above[m][f] = k < ar.count ? ar[k] : 0
                }
                // Step 1: hybrid system bleed gate — every room mic against every system track.
                for s in 0..<S where sysBlockActive[s] {
                    let gate = MeetingBleedGate.analyze(mic: x, system: sysBlocks[s], config: gateConfig)
                    var local = [Bool](repeating: false, count: nF)
                    for r in gate.localSpeechRegions {
                        let f0 = max(0, Int((r.startSeconds / config.frameSeconds).rounded(.down)))
                        let f1 = min(nF, Int((r.endSeconds / config.frameSeconds).rounded(.up)))
                        if f1 > f0 { for k in f0..<f1 { local[k] = true } }
                    }
                    for k in 0..<nF where !local[k] { gateLocal[m][blockStart + k] = false }
                }
            }
            blockStart += nF
        }

        // System activity (with acoustic look-back) and system regions.
        let lookback = max(0, Int((config.systemLookbackSeconds / config.frameSeconds).rounded()))
        var sysActiveRaw = [Bool](repeating: false, count: F)
        for s in 0..<S {
            for f in 0..<F where sysRMS[s][f] >= config.systemActiveRMS { sysActiveRaw[f] = true }
        }
        var systemActive = [Bool](repeating: false, count: F)
        var lastActive = -Int.max / 2
        for f in 0..<F {
            if sysActiveRaw[f] { lastActive = f }
            systemActive[f] = f - lastActive <= lookback
        }
        let regionConfig = config.regionConfig
        var systemAnalyses: [SystemTrackAnalysis] = []
        for s in 0..<S {
            let mask = sysRMS[s].map { $0 >= config.systemActiveRMS }
            let regions = MeetingBleedGate.buildRegions(
                from: mask, totalDuration: Double(F) * config.frameSeconds, config: regionConfig
            ).map { MeetingBleedGate.Region(startSeconds: $0.startSeconds + grid.originSeconds, endSeconds: $0.endSeconds + grid.originSeconds) }
            systemAnalyses.append(SystemTrackAnalysis(
                trackId: system[s].id, rms: sysRMS[s], coveredFrames: sysCovered[s],
                activeFrames: mask.filter { $0 }.count, regions: regions))
        }
        // Cleanest single system track: most captured frames, then most activity.
        let selectedSystem = systemAnalyses.indices.max {
            let a = systemAnalyses[$0]
            let b = systemAnalyses[$1]
            if a.coveredFrames != b.coveredFrames { return a.coveredFrames < b.coveredFrames }
            if a.activeFrames != b.activeFrames { return a.activeFrames < b.activeFrames }
            return a.trackId > b.trackId
        }

        // Step 2: adaptive noise floor & SNR.
        var noise = [[Float]](repeating: [], count: N)
        var snr = [[Float]](repeating: [Float](repeating: -120, count: F), count: N)
        var excluded = [[Bool]](repeating: [Bool](repeating: false, count: F), count: N)
        var bleed = [[Bool]](repeating: [Bool](repeating: false, count: F), count: N)
        var narrow = [Bool](repeating: false, count: N)
        for m in 0..<N {
            noise[m] = rollingNoiseFloor(voice[m], covered: covered[m], config: config)
            for f in 0..<F where covered[m][f] {
                snr[m][f] = 20 * log10f(max(voice[m][f], 1e-6) / max(noise[m][f], config.noiseFloorMinRMS))
                bleed[m][f] = systemActive[f] && !gateLocal[m][f]
            }
            for ex in exclusions where ex.applies(to: room[m].id) {
                let f0 = max(0, Int(((ex.startSeconds - grid.originSeconds) / config.frameSeconds).rounded(.down)))
                let f1 = min(F, Int(((ex.endSeconds - grid.originSeconds) / config.frameSeconds).rounded(.up)))
                if f1 > f0 { for f in f0..<f1 { excluded[m][f] = true } }
            }
            if let explicit = room[m].isNarrowband {
                narrow[m] = explicit
            } else {
                var ratios: [Float] = []
                for f in 0..<F where covered[m][f] && snr[m][f] >= 15 && voice[m][f] > 1e-5 {
                    ratios.append(20 * log10f(max(above[m][f], 1e-7) / voice[m][f]))
                }
                narrow[m] = ratios.count >= 50 && CollabVoiceBand.percentile(ratios, 0.5) < config.narrowbandRatioDB
            }
        }

        // Step 3 (Two-pass offline):
        //   Pass 1 — primary winner per frame with hysteresis & switch hold, recording voice-band
        //            energy ratios `E_j - E_w` (unclamped, non-noise-subtracted) on confident winner
        //            frames to avoid any downward-ratchet bias.
        //   Pass 2 — unbiased variance-aware pairwise coupling (`c = p40`, `σ = max(1.5, p50 - p16)`),
        //            5-frame median smoothed ratio, adaptive margin `clamp(2.5σ, margin, 12)`, and
        //            run-level verification for standalone secondary double-talk runs.
        var couplingDB = [[Float]](repeating: [Float](repeating: config.initialCouplingDB, count: N), count: N)
        var dtMarginDB = [[Float]](repeating: [Float](repeating: 12.0, count: N), count: N)
        var pairLearned = [[Bool]](repeating: [Bool](repeating: false, count: N), count: N)
        var active = [[Bool]](repeating: [Bool](repeating: false, count: F), count: N)
        var winner = [Int](repeating: -1, count: F)
        var primaryFrames = [Int](repeating: 0, count: N)
        var doubleTalkFrames = [Int](repeating: 0, count: N)

        var energyAll = [[Float]](repeating: [Float](repeating: -120, count: F), count: N)
        var eligibleAll = [[Bool]](repeating: [Bool](repeating: false, count: F), count: N)
        var pairRatioSamples = [[[Float]]](repeating: [[Float]](repeating: [], count: N), count: N)

        var prevWinner = -1
        var challenger = -1
        var challengerRun = 0
        var score = [Float](repeating: -120, count: N)

        for f in 0..<F {
            for m in 0..<N {
                let el = covered[m][f] && !bleed[m][f] && !excluded[m][f]
                eligibleAll[m][f] = el
                let e = voice[m][f] * voice[m][f]
                energyAll[m][f] = 10 * log10f(max(e, 1e-12))
                let scoreFloor = max(noise[m].isEmpty ? config.noiseFloorMinRMS : noise[m][f], config.winnerScoreNoiseFloorRMS)
                let scoreSNR = 20 * log10f(max(voice[m][f], 1e-6) / scoreFloor)
                score[m] = scoreSNR - (narrow[m] ? config.narrowbandPenaltyDB : 0)
            }
            var best = -1
            for m in 0..<N where eligibleAll[m][f] {
                if best < 0 || score[m] > score[best] { best = m }
            }
            var w = (best >= 0 && snr[best][f] >= config.activeSNRdB) ? best : -1
            if prevWinner >= 0, eligibleAll[prevWinner][f], snr[prevWinner][f] >= config.releaseSNRdB {
                if w < 0 || (w != prevWinner && score[w] - score[prevWinner] < config.switchMarginDB) {
                    w = prevWinner
                    challenger = -1
                    challengerRun = 0
                } else if w != prevWinner {
                    if w == challenger {
                        challengerRun += 1
                    } else {
                        challenger = w
                        challengerRun = 1
                    }
                    if challengerRun < max(1, config.switchHoldFrames) {
                        w = prevWinner
                    } else {
                        challenger = -1
                        challengerRun = 0
                    }
                } else {
                    challenger = -1
                    challengerRun = 0
                }
            } else {
                challenger = -1
                challengerRun = 0
            }
            if w >= 0 {
                active[w][f] = true
                winner[f] = w
                primaryFrames[w] += 1
                if snr[w][f] >= config.couplingMinWinnerSNRdB {
                    let ew = energyAll[w][f]
                    for j in 0..<N where j != w && covered[j][f] && !excluded[j][f] {
                        let ratio = min(10.0, max(-40.0, energyAll[j][f] - ew))
                        pairRatioSamples[w][j].append(ratio)
                    }
                }
            }
            prevWinner = w
        }

        // Compute unbiased lower-half coupling & spread per ordered pair `(w, j)`.
        for w in 0..<N {
            for j in 0..<N where j != w {
                let samples = pairRatioSamples[w][j]
                guard samples.count >= config.couplingMinFrames else { continue }
                let p16 = CollabVoiceBand.percentile(samples, 0.16)
                let p40 = CollabVoiceBand.percentile(samples, 0.40)
                let p50 = CollabVoiceBand.percentile(samples, 0.50)
                let sigma = max(1.5, p50 - p16)
                couplingDB[w][j] = min(0, max(-40, p40))
                dtMarginDB[w][j] = min(12.0, max(config.doubleTalkMarginDB, 2.5 * sigma))
                pairLearned[w][j] = true
            }
        }

        // Pass 2: 5-frame median smoothed ratio + variance-aware double-talk detection + run verification.
        if N > 1 {
            let minRunFrames = max(1, Int((config.minSecondaryRunSeconds / config.frameSeconds).rounded()))
            let attachRadius = max(1, Int((0.25 / config.frameSeconds).rounded()))
            var windowBuf = [Float](repeating: 0, count: 5)

            for j in 0..<N {
                var rawRatio = [Float](repeating: -120, count: F)
                var validRatio = [Bool](repeating: false, count: F)
                for f in 0..<F {
                    let w = winner[f]
                    if w >= 0 && w != j && eligibleAll[j][f] && pairLearned[w][j] {
                        rawRatio[f] = energyAll[j][f] - energyAll[w][f]
                        validRatio[f] = true
                    }
                }

                var smoothedExcess = [Float](repeating: -120, count: F)
                var dtMask = [Bool](repeating: false, count: F)
                var prevDT = false

                for f in 0..<F {
                    guard validRatio[f] else {
                        prevDT = false
                        continue
                    }
                    let w = winner[f]
                    var count = 0
                    let lo = max(0, f - 2)
                    let hi = min(F - 1, f + 2)
                    for k in lo...hi where validRatio[k] && winner[k] == w {
                        windowBuf[count] = rawRatio[k]
                        count += 1
                    }
                    let smoothed: Float
                    if count == 0 {
                        smoothed = rawRatio[f]
                    } else if count == 1 {
                        smoothed = windowBuf[0]
                    } else {
                        var slice = Array(windowBuf[0..<count])
                        slice.sort()
                        smoothed = slice[count / 2]
                    }
                    let excess = smoothed - couplingDB[w][j]
                    smoothedExcess[f] = excess
                    let margin = prevDT ? max(3.0, dtMarginDB[w][j] - 3.0) : dtMarginDB[w][j]
                    let snrThresh = prevDT ? config.releaseSNRdB : config.activeSNRdB
                    if snr[j][f] >= snrThresh && excess >= margin {
                        dtMask[f] = true
                        prevDT = true
                    } else {
                        prevDT = false
                    }
                }

                // Stage 2: verify standalone secondary runs before activating them for ASR.
                var f = 0
                while f < F {
                    guard dtMask[f] else { f += 1; continue }
                    let r0 = f
                    while f < F && dtMask[f] { f += 1 }
                    let r1 = f

                    // Runs directly attached to a primary turn on mic `j` are natural overlap tails/leads.
                    var attachedToPrimary = false
                    let checkLo = max(0, r0 - attachRadius)
                    let checkHi = min(F - 1, r1 - 1 + attachRadius)
                    if checkLo <= checkHi {
                        for k in checkLo...checkHi where winner[k] == j {
                            attachedToPrimary = true
                            break
                        }
                    }

                    var keepRun = true
                    if !attachedToPrimary {
                        let len = r1 - r0
                        var sumExcess: Float = 0
                        var maxExcess: Float = -120
                        for k in r0..<r1 {
                            sumExcess += smoothedExcess[k]
                            if smoothedExcess[k] > maxExcess { maxExcess = smoothedExcess[k] }
                        }
                        let meanExcess = sumExcess / Float(max(1, len))
                        if len < minRunFrames || (meanExcess < config.minSecondaryRunExcessDB && maxExcess < config.minSecondaryRunExcessDB + 2.0) {
                            keepRun = false
                        }
                    }

                    if keepRun {
                        for k in r0..<r1 {
                            active[j][k] = true
                            doubleTalkFrames[j] += 1
                        }
                    }
                }
            }
        }

        // Hysteresis padding / merging into owned regions (shared with the dual-channel gate).
        var rooms: [RoomTrackAnalysis] = []
        for m in 0..<N {
            var regions = MeetingBleedGate.buildRegions(
                from: active[m], totalDuration: Double(F) * config.frameSeconds, config: regionConfig
            ).map { MeetingBleedGate.Region(startSeconds: $0.startSeconds + grid.originSeconds, endSeconds: $0.endSeconds + grid.originSeconds) }
            // Padding must never re-open a muted / private-dictation span.
            let spans = exclusions.filter { $0.applies(to: room[m].id) }.map { ($0.startSeconds, $0.endSeconds) }
            regions = subtract(spans, from: regions, minDuration: config.minSpeechSeconds)
            var sum: Float = 0
            var n = 0
            for f in 0..<F where active[m][f] {
                sum += snr[m][f]
                n += 1
            }
            rooms.append(RoomTrackAnalysis(
                trackId: room[m].id, ownerDeviceId: room[m].ownerDeviceId,
                voiceRMS: voice[m], noiseFloor: noise[m], snrDB: snr[m], bleedMask: bleed[m],
                excludedMask: excluded[m], activeMask: active[m], regions: regions,
                meanSNR: n > 0 ? sum / Float(n) : -120, isNarrowband: narrow[m],
                primaryFrames: primaryFrames[m], doubleTalkFrames: doubleTalkFrames[m]))
        }
        return Analysis(
            grid: grid, room: rooms, system: systemAnalyses, winner: winner, couplingDB: couplingDB,
            selectedSystemIndex: selectedSystem, systemActiveMask: systemActive)
    }

    /// Rolling 10th-percentile noise floor over 10 s windows (1 s hop), rise-limited, ignoring
    /// frames the track did not capture.
    static func rollingNoiseFloor(_ rms: [Float], covered: [Bool], config: Config = .default) -> [Float] {
        let F = rms.count
        guard F > 0 else { return [] }
        let hop = max(1, Int((config.noiseFloorHopSeconds / config.frameSeconds).rounded()))
        let half = max(1, Int((config.noiseFloorWindowSeconds / config.frameSeconds / 2).rounded()))
        let maxRise = config.noiseFloorMaxRiseDBPerSecond * Float(config.noiseFloorHopSeconds)
        var anchors: [(frame: Int, floor: Float)] = []
        var prevDB: Float?
        var c = 0
        while c < F {
            let lo = max(0, c - half)
            let hi = min(F, c + half)
            var vals: [Float] = []
            vals.reserveCapacity(hi - lo)
            for f in lo..<hi where covered[f] && rms[f] > 0 { vals.append(rms[f]) }
            var floor = vals.isEmpty ? config.noiseFloorMinRMS : max(config.noiseFloorMinRMS, CollabVoiceBand.percentile(vals, config.noiseFloorPercentile))
            var db = 20 * log10f(floor)
            if let p = prevDB, db > p + maxRise {
                db = p + maxRise
                floor = powf(10, db / 20)
            }
            prevDB = db
            anchors.append((c, floor))
            c += hop
        }
        // Backward pass so a loud opening never inflates the first windows.
        if anchors.count > 1 {
            for i in stride(from: anchors.count - 2, through: 0, by: -1) {
                let nextDB = 20 * log10f(anchors[i + 1].floor)
                let curDB = 20 * log10f(anchors[i].floor)
                if curDB > nextDB + maxRise { anchors[i].floor = powf(10, (nextDB + maxRise) / 20) }
            }
        }
        var out = [Float](repeating: config.noiseFloorMinRMS, count: F)
        for f in 0..<F {
            let idx = min(anchors.count - 1, f / hop)
            let a = anchors[idx]
            if idx + 1 < anchors.count {
                let b = anchors[idx + 1]
                let t = Float(f - a.frame) / Float(max(1, b.frame - a.frame))
                out[f] = a.floor + (b.floor - a.floor) * t
            } else {
                out[f] = a.floor
            }
        }
        return out
    }

    /// `regions − spans`, dropping leftovers shorter than `minDuration`.
    static func subtract(
        _ spans: [(Double, Double)], from regions: [MeetingBleedGate.Region], minDuration: Double
    ) -> [MeetingBleedGate.Region] {
        guard !spans.isEmpty else { return regions }
        var out: [MeetingBleedGate.Region] = []
        for r in regions {
            var pieces = [(r.startSeconds, r.endSeconds)]
            for (s, e) in spans where e > s {
                pieces = pieces.flatMap { p -> [(Double, Double)] in
                    if e <= p.0 || s >= p.1 { return [p] }
                    var parts: [(Double, Double)] = []
                    if s > p.0 { parts.append((p.0, s)) }
                    if e < p.1 { parts.append((e, p.1)) }
                    return parts
                }
            }
            for p in pieces where p.1 - p.0 >= minDuration {
                out.append(MeetingBleedGate.Region(startSeconds: p.0, endSeconds: p.1))
            }
        }
        return out
    }

    // MARK: Step 4 — Crossfaded Single-Winner Playback Mix

    /// Per-frame target gain for every room track: active mics (winner + true double-talk) at unity,
    /// everything else at `inactiveGainDB`. With nobody talking, the last winner keeps the room
    /// ambience — unless call audio is playing, when every room mic stays down (its bleed would
    /// comb-filter against the clean system track).
    static func playbackGainPlan(_ analysis: Analysis, config: Config = .default) -> [[Float]] {
        let N = analysis.room.count
        let F = analysis.frameCount
        let low = powf(10, config.inactiveGainDB / 20)
        var plan = [[Float]](repeating: [Float](repeating: low, count: F), count: N)
        guard N > 0 else { return plan }
        // Start on the quietest (cleanest) mic until someone speaks.
        var held = (0..<N).min {
            let a = CollabVoiceBand.percentile(analysis.room[$0].noiseFloor, 0.5)
            let b = CollabVoiceBand.percentile(analysis.room[$1].noiseFloor, 0.5)
            return a < b
        } ?? 0
        for f in 0..<F {
            if analysis.winner[f] >= 0 { held = analysis.winner[f] }
            var any = false
            for m in 0..<N where analysis.room[m].activeMask[f] {
                plan[m][f] = 1
                any = true
            }
            if !any && !(f < analysis.systemActiveMask.count && analysis.systemActiveMask[f]) {
                plan[held][f] = 1
            }
        }
        return plan
    }

    /// Mixes one block. `targets[m][k]` is the gain for frame `k`; gains glide over each change
    /// with a raised-cosine ramp of `crossfadeSamples` (≤ one frame), so switches are click-free.
    /// `currentGains` carries the last applied gain per track across blocks.
    static func mixBlock(
        room: [[Float]],
        system: [Float]?,
        targets: [[Float]],
        frameSamples: Int,
        crossfadeSamples: Int,
        currentGains: inout [Float]
    ) -> [Float] {
        let count = max(room.map(\.count).max() ?? 0, system?.count ?? 0)
        var out = [Float](repeating: 0, count: count)
        let xf = max(1, min(frameSamples, crossfadeSamples))
        for m in room.indices {
            let x = room[m]
            let frames = targets[m].count
            for k in 0..<frames {
                let g0 = currentGains[m]
                let g1 = targets[m][k]
                let base = k * frameSamples
                let end = min(x.count, base + frameSamples)
                guard base < end else { break }
                if g0 == g1 {
                    if g1 != 0 { for n in base..<end { out[n] += g1 * x[n] } }
                } else {
                    for n in base..<end {
                        let i = n - base
                        let g: Float
                        if i < xf {
                            let phase = Float(i + 1) / Float(xf)
                            g = g0 + (g1 - g0) * 0.5 * (1 - cosf(Float.pi * phase))
                        } else {
                            g = g1
                        }
                        out[n] += g * x[n]
                    }
                }
                currentGains[m] = g1
            }
        }
        if let system {
            for n in 0..<min(count, system.count) { out[n] += system[n] }
        }
        for n in 0..<count {
            var y = out[n] * 0.85
            if !y.isFinite { y = 0 }
            if abs(y) > 0.9 { y = tanhf(y) }
            out[n] = max(-1, min(1, y))
        }
        return out
    }

    /// Streams the crossfaded room mix (+ the selected system track) block by block into `sink`.
    static func renderPlaybackMix(
        room: [MeetingFusionTrack],
        system: [MeetingFusionTrack],
        analysis: Analysis,
        config: Config = .default,
        sink: ([Float]) throws -> Void
    ) rethrows {
        let grid = analysis.grid
        let F = grid.frameCount
        let fs = grid.frameSamples
        let plan = playbackGainPlan(analysis, config: config)
        var gains = room.indices.map { m in plan[m].first ?? 0 }
        let xf = max(1, Int((config.crossfadeSeconds * Double(config.sampleRate)).rounded()))
        let blockFrames = max(50, Int((config.blockSeconds / config.frameSeconds).rounded()))
        let sysTrack = analysis.selectedSystemIndex.flatMap { $0 < system.count ? system[$0] : nil }
        var f0 = 0
        while f0 < F {
            let nF = min(blockFrames, F - f0)
            let mStart = Int64(f0 * fs)
            let blocks = room.map { $0.readAligned(grid: grid, masterStart: mStart, count: nF * fs).samples }
            let sys = sysTrack?.readAligned(grid: grid, masterStart: mStart, count: nF * fs).samples
            let targets = room.indices.map { Array(plan[$0][f0..<(f0 + nF)]) }
            try sink(mixBlock(room: blocks, system: sys, targets: targets, frameSamples: fs, crossfadeSamples: xf, currentGains: &gains))
            f0 += nF
        }
    }

    // MARK: Step 6 — Voiceprint verification & guest routing

    struct RoomParticipant: Sendable {
        var deviceId: String
        var displayName: String
        /// Voice ID vectors (centroid + samples) known for this participant; empty = unknown.
        var voiceprints: [[Float]]

        var speakerId: String { MeetingMultiMicFusion.speakerId(forDevice: deviceId) }
    }

    enum SpeakerDecision: Equatable, Sendable {
        case owner
        case participant(deviceId: String)
        case guest
    }

    static func speakerId(forDevice deviceId: String) -> String { "ROOM_" + deviceId.lowercased() }

    /// Matches a turn embedding against the room's Voice IDs using `SpeakerVoiceprintStore`'s
    /// thresholds. Unknown voices become guests only when the mic owner *has* a Voice ID (otherwise
    /// a mismatch proves nothing); ambiguous scores fall back to the owner.
    static func decideSpeaker(
        embedding: [Float],
        ownerDeviceId: String?,
        participants: [RoomParticipant],
        config: Config = .default
    ) -> SpeakerDecision {
        let unit = SpeakerVoiceprintStore.normalize(embedding)
        guard !unit.isEmpty else { return .owner }
        var scored: [(deviceId: String, score: Float)] = []
        for p in participants {
            var best: Float = -1
            for v in p.voiceprints where v.count == unit.count {
                best = max(best, SpeakerVoiceprintStore.cosine(unit, SpeakerVoiceprintStore.normalize(v)))
            }
            if best > -1 { scored.append((p.deviceId.lowercased(), best)) }
        }
        scored.sort { $0.score > $1.score }
        let owner = ownerDeviceId?.lowercased()
        let ownerScore = scored.first { $0.deviceId == owner }?.score
        guard let top = scored.first else { return .owner }
        let second = scored.count > 1 ? scored[1].score : -1
        if top.score >= config.voiceprintMinCosine && top.score - second >= config.voiceprintMinMargin {
            return top.deviceId == owner ? .owner : .participant(deviceId: top.deviceId)
        }
        if let ownerScore, ownerScore < config.guestRejectOwnerMaxCosine && top.score < config.voiceprintMinCosine {
            return .guest
        }
        return .owner
    }

    // MARK: End-to-end transcription

    struct Result: Sendable {
        var words: [MeetingTimedWord]
        /// speakerId → display label (participants & guests; remote speakers use defaults).
        var speakerLabels: [String: String]
        /// speakerId → owning Yap Mac (participants only).
        var speakerDevices: [String: String]
        var speakerEmbeddings: [String: [Float]]
        var analysis: Analysis
        var asrSeconds: Double
        var diarizationSeconds: Double
        var guestCount: Int
    }

    /// Collapses a `SpeakerProbabilityMatrix` according to `slotMapping` (`rawSlotId -> targetSpeakerId`),
    /// taking the per-frame maximum probability across all raw slots that map to the same target speaker.
    static func collapseProbabilityMatrix(
        _ matrix: SpeakerProbabilityMatrix,
        slotMapping: [String: String]
    ) -> SpeakerProbabilityMatrix {
        guard matrix.numFrames > 0, matrix.numSpeakers > 0 else { return matrix }
        var targetIDs: [String] = []
        var targetIndex: [String: Int] = [:]
        var colToTarget = [Int](repeating: 0, count: matrix.numSpeakers)
        for (c, rawId) in matrix.speakerIDs.enumerated() {
            let target = slotMapping[rawId] ?? rawId
            if let existing = targetIndex[target] {
                colToTarget[c] = existing
            } else {
                let idx = targetIDs.count
                targetIndex[target] = idx
                targetIDs.append(target)
                colToTarget[c] = idx
            }
        }
        let F = matrix.numFrames
        let oldS = matrix.numSpeakers
        let newS = targetIDs.count
        var out = [Float](repeating: 0, count: F * newS)
        for f in 0..<F {
            let srcBase = f * oldS
            let dstBase = f * newS
            for c in 0..<oldS {
                let t = colToTarget[c]
                let p = matrix.probabilities[srcBase + c]
                if p > out[dstBase + t] { out[dstBase + t] = p }
            }
        }
        return SpeakerProbabilityMatrix(
            speakerIDs: targetIDs,
            frameDurationSeconds: matrix.frameDurationSeconds,
            probabilities: out)
    }

    /// Maps a room track's diarizer slots to canonical room participants (`ROOM_<dev>`) or
    /// track-local guest clusters (`TRACKGUEST_<m>_<k>`), merging acoustically identical slots
    /// and folding tiny unverified blips so single-speaker tracks never over-split.
    static func resolveRoomDiarizationSlots(
        slotIDs: [String],
        slotDurations: [String: Double],
        slotEmbeddings: [String: [Float]],
        ownerDeviceId: String?,
        ownerSpeakerId: String,
        participants: [RoomParticipant],
        trackIndex: Int,
        config: Config = .default
    ) -> (slotToTarget: [String: String], targetEmbeddings: [String: [Float]]) {
        guard !slotIDs.isEmpty else { return ([:], [:]) }

        let owner = ownerDeviceId?.lowercased()
        let ownerHasVoiceprint = owner.map { dev in
            participants.contains { $0.deviceId.lowercased() == dev && !$0.voiceprints.isEmpty }
        } ?? false

        var normalizedEmbs: [String: [Float]] = [:]
        for sid in slotIDs {
            if let raw = slotEmbeddings[sid], !raw.isEmpty {
                let u = SpeakerVoiceprintStore.normalize(raw)
                if !u.isEmpty { normalizedEmbs[sid] = u }
            }
        }
        let hasAnyEmbeddings = !normalizedEmbs.isEmpty

        // Step 1: Match slots with embeddings against saved participant voiceprints.
        var slotToTarget: [String: String] = [:]
        for sid in slotIDs {
            guard let unit = normalizedEmbs[sid] else { continue }
            var scored: [(deviceId: String, score: Float)] = []
            for p in participants {
                var best: Float = -1
                for v in p.voiceprints where v.count == unit.count {
                    best = max(best, SpeakerVoiceprintStore.cosine(unit, SpeakerVoiceprintStore.normalize(v)))
                }
                if best > -1 { scored.append((p.deviceId.lowercased(), best)) }
            }
            scored.sort { $0.score > $1.score }
            let ownerScore = scored.first { $0.deviceId == owner }?.score
            if let top = scored.first {
                let second = scored.count > 1 ? scored[1].score : -1
                if top.score >= config.voiceprintMinCosine && top.score - second >= config.voiceprintMinMargin {
                    slotToTarget[sid] = top.deviceId == owner ? ownerSpeakerId : speakerId(forDevice: top.deviceId)
                    continue
                }
            }
            if let ownerScore, ownerScore >= config.roomDiarizationOwnerKeepCosine {
                slotToTarget[sid] = ownerSpeakerId
            }
        }

        // Step 2: If the mic owner has no saved Voice ID, bind the longest unmapped slot to the owner
        // so single-speaker tracks by unenrolled users keep their owner's name instead of becoming Guests.
        if !ownerHasVoiceprint && !slotToTarget.values.contains(ownerSpeakerId) {
            let unmapped = slotIDs.filter { slotToTarget[$0] == nil }
            if let dominant = unmapped.max(by: { (slotDurations[$0] ?? 0) < (slotDurations[$1] ?? 0) }) {
                slotToTarget[dominant] = ownerSpeakerId
            }
        }

        // Step 3: Build representative embeddings for already-mapped participant targets and fold
        // unmapped slots whose voice matches a mapped participant (anti-over-split guard).
        func averageUnit(_ vecs: [[Float]]) -> [Float]? {
            guard let first = vecs.first, !first.isEmpty else { return nil }
            var sum = [Float](repeating: 0, count: first.count)
            var count = 0
            for v in vecs where v.count == first.count {
                for k in 0..<first.count { sum[k] += v[k] }
                count += 1
            }
            return count > 0 ? SpeakerVoiceprintStore.normalize(sum) : nil
        }

        var mappedEmbsByTarget: [String: [[Float]]] = [:]
        for (sid, target) in slotToTarget {
            if let u = normalizedEmbs[sid] { mappedEmbsByTarget[target, default: []].append(u) }
        }
        var targetCentroids: [String: [Float]] = [:]
        for (target, vecs) in mappedEmbsByTarget {
            if let avg = averageUnit(vecs) { targetCentroids[target] = avg }
        }

        let dominantTarget: String = {
            if slotToTarget.values.contains(ownerSpeakerId) { return ownerSpeakerId }
            if let bestSlot = slotIDs.max(by: { (slotDurations[$0] ?? 0) < (slotDurations[$1] ?? 0) }) {
                return slotToTarget[bestSlot] ?? ownerSpeakerId
            }
            return ownerSpeakerId
        }()

        // Step 4: Resolve remaining unmapped slots (tiny blip folding, same-speaker merging, guest clustering).
        var guestClusters: [(id: String, embs: [[Float]])] = []
        for sid in slotIDs where slotToTarget[sid] == nil {
            let dur = slotDurations[sid] ?? 0
            let emb = normalizedEmbs[sid]

            // Fold tiny unverified blips (< minSubSpeakerSeconds) into the dominant speaker.
            if dur < config.roomDiarizationMinSubSpeakerSeconds {
                slotToTarget[sid] = dominantTarget
                continue
            }

            if let u = emb {
                // Check against the track owner's in-session centroid first.
                if let ownerCen = targetCentroids[ownerSpeakerId],
                   ownerCen.count == u.count,
                   SpeakerVoiceprintStore.cosine(u, ownerCen) >= config.roomDiarizationSameSpeakerCosine
                {
                    slotToTarget[sid] = ownerSpeakerId
                    mappedEmbsByTarget[ownerSpeakerId, default: []].append(u)
                    if let avg = averageUnit(mappedEmbsByTarget[ownerSpeakerId]!) {
                        targetCentroids[ownerSpeakerId] = avg
                    }
                    continue
                }
                // Check against any other mapped participant's in-session centroid.
                var bestPart: (id: String, score: Float)?
                for (tid, cen) in targetCentroids where tid != ownerSpeakerId && cen.count == u.count {
                    let s = SpeakerVoiceprintStore.cosine(u, cen)
                    if s > (bestPart?.score ?? -1) { bestPart = (tid, s) }
                }
                if let bestPart, bestPart.score >= config.voiceprintMinCosine {
                    slotToTarget[sid] = bestPart.id
                    mappedEmbsByTarget[bestPart.id, default: []].append(u)
                    if let avg = averageUnit(mappedEmbsByTarget[bestPart.id]!) {
                        targetCentroids[bestPart.id] = avg
                    }
                    continue
                }
                // Cluster with existing track-local guests when voices match.
                var bestGuestIdx = -1
                var bestGuestScore: Float = -1
                for (gIdx, g) in guestClusters.enumerated() {
                    if let gCen = averageUnit(g.embs), gCen.count == u.count {
                        let s = SpeakerVoiceprintStore.cosine(u, gCen)
                        if s > bestGuestScore { bestGuestScore = s; bestGuestIdx = gIdx }
                    }
                }
                if bestGuestIdx >= 0 && bestGuestScore >= config.roomDiarizationSameSpeakerCosine {
                    guestClusters[bestGuestIdx].embs.append(u)
                    slotToTarget[sid] = guestClusters[bestGuestIdx].id
                } else {
                    let gid = "TRACKGUEST_\(trackIndex)_\(guestClusters.count + 1)"
                    guestClusters.append((gid, [u]))
                    slotToTarget[sid] = gid
                }
            } else if hasAnyEmbeddings {
                // Real embedder was active on this track, yet this slot had too little clean speech
                // to produce an embedding: fold into the dominant speaker instead of spawning noise.
                slotToTarget[sid] = dominantTarget
            } else {
                // No embeddings available at all (e.g. deterministic test diarizer without embedder):
                // preserve distinct diarized slots as distinct track guests.
                let gid = "TRACKGUEST_\(trackIndex)_\(guestClusters.count + 1)"
                guestClusters.append((gid, []))
                slotToTarget[sid] = gid
            }
        }

        // Step 5: Compute final normalized target embeddings.
        var allEmbsByTarget: [String: [[Float]]] = [:]
        for (sid, target) in slotToTarget {
            if let u = normalizedEmbs[sid] { allEmbsByTarget[target, default: []].append(u) }
        }
        var finalEmbeddings: [String: [Float]] = [:]
        for (target, vecs) in allEmbsByTarget {
            if let avg = averageUnit(vecs) { finalEmbeddings[target] = avg }
        }
        return (slotToTarget, finalEmbeddings)
    }

    private struct GuestTurn {
        var track: Int
        var region: MeetingBleedGate.Region
        var embedding: [Float]
        var wordIndices: [Int]
    }

    private struct TrackGuestCluster {
        var track: Int
        var tempSpeakerId: String
        var embedding: [Float]
        var wordIndices: [Int]
        var earliestStart: Double
    }

    private struct RoomRegionRecord {
        var region: MeetingBleedGate.Region
        var wordIndices: [Int]
        var primarySeconds: Double
        var overlapFraction: Double
    }

    static func transcribe(
        room: [MeetingFusionTrack],
        system: [MeetingFusionTrack],
        analysis: Analysis,
        participants: [RoomParticipant],
        exclusions: [Exclusion] = [],
        asr: MeetingASRProvider,
        embedder: MeetingEmbeddingProvider?,
        diarizer: MeetingDiarizationProvider?,
        config: Config = .default,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> Result {
        let asrStart = Date()
        var diarizationSeconds = 0.0
        var labels: [String: String] = [:]
        var devices: [String: String] = [:]
        var embeddingsBySpeaker: [String: [[Float]]] = [:]
        for p in participants {
            labels[p.speakerId] = p.displayName
            devices[p.speakerId] = p.deviceId.lowercased()
        }

        // Room tracks: transcribe owned regions, then either diarize the track's solo regions
        // (splitting multiple people talking near one laptop mic) or fall back to per-region
        // voiceprint verification when no diarizer is supplied.
        var trackWords: [[MeetingTimedWord]] = Array(repeating: [], count: room.count)
        var secondaryRegions: [(track: Int, indices: Range<Int>, start: Double, end: Double)] = []
        var guestTurns: [GuestTurn] = []
        var trackGuestClusters: [TrackGuestCluster] = []

        for (m, track) in room.enumerated() {
            let ra = analysis.room[m]
            guard !ra.regions.isEmpty else { continue }
            progress?("Transcribing \(track.displayName) (\(ra.regions.count) turns)…")
            let ownerSpeaker = track.ownerDeviceId.map(speakerId(forDevice:)) ?? "ROOM_\(track.id)"
            if labels[ownerSpeaker] == nil { labels[ownerSpeaker] = track.displayName }
            if let owner = track.ownerDeviceId, devices[ownerSpeaker] == nil { devices[ownerSpeaker] = owner.lowercased() }

            var regionRecords: [RoomRegionRecord] = []
            regionRecords.reserveCapacity(ra.regions.count)

            for region in ra.regions {
                let audio = track.readSessionRange(startSeconds: region.startSeconds, endSeconds: region.endSeconds, sampleRate: config.sampleRate)
                guard !audio.isEmpty else { continue }
                let raw = try await asr.transcribe(MeetingASRRequest(
                    trackId: track.id, audio: audio, startSeconds: region.startSeconds,
                    channel: .mic, speakerId: ownerSpeaker))
                let firstIndex = trackWords[m].count
                let frameSec = analysis.grid.frameSeconds
                let activeMask = ra.activeMask
                let gridOrigin = analysis.grid.originSeconds
                for w in raw {
                    var c = w
                    c.start = region.startSeconds + w.start
                    c.end = region.startSeconds + w.end
                    // Padding (±250 ms) and merge gaps give ASR acoustic context, but any bleed word
                    // whose span falls entirely outside this mic's active frames belongs to another mic.
                    if !activeMask.isEmpty, frameSec > 0 {
                        let f0 = max(0, Int(((c.start - gridOrigin) / frameSec).rounded(.down)) - 2)
                        let f1 = min(activeMask.count - 1, Int(((c.end - gridOrigin) / frameSec).rounded(.up)) + 2)
                        if f0 <= f1 {
                            var hasActive = false
                            for f in f0...f1 where activeMask[f] { hasActive = true; break }
                            if !hasActive { continue }
                        }
                    }
                    c.speakerId = ownerSpeaker
                    c.channel = .mic
                    trackWords[m].append(c)
                }
                let indices = Array(firstIndex..<trackWords[m].count)

                // Measure how much of this region was primary ownership vs double-talk overlap with
                // another room mic. Overlapped 2-speaker mixtures corrupt WeSpeaker embeddings and
                // must never reject the mic's own owner into a phantom Guest.
                var regionActiveFrames = 0
                var regionPrimaryFrames = 0
                var regionOverlapFrames = 0
                if !activeMask.isEmpty, frameSec > 0 {
                    let rf0 = max(0, Int(((region.startSeconds - gridOrigin) / frameSec).rounded(.down)))
                    let rf1 = min(activeMask.count - 1, Int(((region.endSeconds - gridOrigin) / frameSec).rounded(.up)))
                    if rf0 <= rf1 {
                        for f in rf0...rf1 where activeMask[f] {
                            regionActiveFrames += 1
                            if f < analysis.winner.count && analysis.winner[f] == m {
                                regionPrimaryFrames += 1
                            }
                            for j in analysis.room.indices where j != m {
                                if f < analysis.room[j].activeMask.count && analysis.room[j].activeMask[f] {
                                    regionOverlapFrames += 1
                                    break
                                }
                            }
                        }
                    }
                }
                let primarySeconds = Double(regionPrimaryFrames) * frameSec
                let overlapFraction = regionActiveFrames > 0
                    ? Double(regionOverlapFrames) / Double(regionActiveFrames) : 0.0
                if !indices.isEmpty && primarySeconds < 0.20 && overlapFraction >= 0.50 {
                    secondaryRegions.append((
                        track: m,
                        indices: firstIndex..<trackWords[m].count,
                        start: region.startSeconds,
                        end: region.endSeconds))
                }
                regionRecords.append(RoomRegionRecord(
                    region: region, wordIndices: indices,
                    primarySeconds: primarySeconds, overlapFraction: overlapFraction))
            }

            // Decide whether this room track qualifies for track-level diarization (protects against
            // multiple people in a room collapsing into one participant's mic track).
            let soloRecords = regionRecords.filter { !$0.wordIndices.isEmpty && $0.overlapFraction < 0.30 }
            let maxSoloRegionSec = soloRecords.map { $0.region.durationSeconds }.max() ?? 0
            let totalSoloSec = soloRecords.reduce(0.0) { $0 + $1.region.durationSeconds }
            var didDiarizeRoomTrack = false

            if let diarizer, !soloRecords.isEmpty,
               (maxSoloRegionSec >= config.minRoomDiarizationRegionSeconds || totalSoloSec >= config.minRoomDiarizationTotalSeconds)
            {
                progress?("Checking speakers on \(track.displayName)'s mic…")
                let gapPadSamples = Int(0.5 * Double(config.sampleRate))
                let gapSilence = [Float](repeating: 0, count: gapPadSamples)
                var composite: [Float] = []
                var compRegions: [(rec: RoomRegionRecord, compStart: Double, compEnd: Double)] = []
                for (rIdx, rec) in soloRecords.enumerated() {
                    if rIdx > 0 { composite.append(contentsOf: gapSilence) }
                    let s0 = Double(composite.count) / Double(config.sampleRate)
                    let audio = track.readSessionRange(
                        startSeconds: rec.region.startSeconds, endSeconds: rec.region.endSeconds,
                        sampleRate: config.sampleRate)
                    composite.append(contentsOf: audio)
                    let s1 = Double(composite.count) / Double(config.sampleRate)
                    compRegions.append((rec, s0, s1))
                }

                // Normalize quiet room tracks before diarizing/embedding so distant voices aren't lost.
                let normalizedComposite = MeetingBleedGate.normalizeQuietMicIfNeeded(composite).samples
                let t0 = Date()
                let diarOut = try? await diarizer.diarize(audio: normalizedComposite)
                diarizationSeconds += Date().timeIntervalSince(t0)

                if let out = diarOut, out.matrix.numSpeakers > 0, out.matrix.numFrames > 0 {
                    didDiarizeRoomTrack = true
                    var slotDurations: [String: Double] = [:]
                    for seg in out.segments where seg.end > seg.start {
                        slotDurations[seg.speakerId, default: 0] += seg.end - seg.start
                    }
                    // Fallback duration estimate from frame probabilities if segments omitted a slot.
                    if slotDurations.count < out.matrix.numSpeakers {
                        let S = out.matrix.numSpeakers
                        let F = out.matrix.numFrames
                        let dt = out.matrix.frameDurationSeconds
                        for s in 0..<S {
                            let sid = out.matrix.speakerIDs[s]
                            if (slotDurations[sid] ?? 0) > 0 { continue }
                            var active = 0
                            for f in 0..<F where out.matrix.probabilities[f * S + s] >= 0.35 { active += 1 }
                            slotDurations[sid] = Double(active) * dt
                        }
                    }

                    // Fill any missing slot embeddings via `embedder` so voiceprint & same-speaker checks work.
                    var slotEmbeddings = out.speakerEmbeddings
                    if let embedder {
                        for sid in out.matrix.speakerIDs where (slotEmbeddings[sid]?.isEmpty ?? true) {
                            let segs = out.segments
                                .filter { $0.speakerId == sid && $0.end > $0.start }
                                .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
                            var clip: [Float] = []
                            let maxSamples = Int(config.maxEmbeddingSeconds * Double(config.sampleRate))
                            for seg in segs where clip.count < maxSamples {
                                let a0 = max(0, Int((seg.start * Double(config.sampleRate)).rounded()))
                                let a1 = min(normalizedComposite.count, Int((seg.end * Double(config.sampleRate)).rounded()))
                                if a1 > a0 {
                                    let take = min(a1 - a0, maxSamples - clip.count)
                                    clip.append(contentsOf: normalizedComposite[a0..<(a0 + take)])
                                }
                            }
                            if Double(clip.count) / Double(config.sampleRate) >= 0.8,
                               let emb = try? await embedder.embedding(for: MeetingEmbeddingRequest(
                                   trackId: track.id, audio: clip, startSeconds: 0,
                                   endSeconds: Double(clip.count) / Double(config.sampleRate))),
                               !emb.isEmpty
                            {
                                slotEmbeddings[sid] = emb
                            }
                        }
                    }

                    let resolved = Self.resolveRoomDiarizationSlots(
                        slotIDs: out.matrix.speakerIDs,
                        slotDurations: slotDurations,
                        slotEmbeddings: slotEmbeddings,
                        ownerDeviceId: track.ownerDeviceId,
                        ownerSpeakerId: ownerSpeaker,
                        participants: participants,
                        trackIndex: m,
                        config: config)
                    let collapsed = Self.collapseProbabilityMatrix(out.matrix, slotMapping: resolved.slotToTarget)

                    // Build composite-clock word list and run word-level Viterbi attribution!
                    var wordMeta: [(wordIdx: Int, word: MeetingTimedWord)] = []
                    for cr in compRegions {
                        for idx in cr.rec.wordIndices {
                            var w = trackWords[m][idx]
                            w.start = max(cr.compStart, cr.compStart + (w.start - cr.rec.region.startSeconds))
                            w.end = max(w.start + 0.01, min(cr.compEnd, cr.compStart + (w.end - cr.rec.region.startSeconds)))
                            wordMeta.append((idx, w))
                        }
                    }

                    if collapsed.numSpeakers == 1, let onlySpeaker = collapsed.speakerIDs.first {
                        for item in wordMeta {
                            trackWords[m][item.wordIdx].speakerId = onlySpeaker
                        }
                    } else if collapsed.numSpeakers >= 2, !wordMeta.isEmpty {
                        let attributed = MeetingSpeakerAttribution.attribute(
                            words: wordMeta.map(\.word), matrix: collapsed)
                        for (k, item) in wordMeta.enumerated() {
                            trackWords[m][item.wordIdx].speakerId = attributed[k].speakerId
                        }
                    }

                    // Collect participant embeddings and track-local guest clusters for cross-track reconciliation.
                    var guestWordsByTemp: [String: [Int]] = [:]
                    for item in wordMeta {
                        let sid = trackWords[m][item.wordIdx].speakerId
                        if sid.hasPrefix("TRACKGUEST_") {
                            guestWordsByTemp[sid, default: []].append(item.wordIdx)
                        }
                    }
                    for (tid, emb) in resolved.targetEmbeddings where !tid.hasPrefix("TRACKGUEST_") {
                        embeddingsBySpeaker[tid, default: []].append(emb)
                    }
                    for (tempId, idxs) in guestWordsByTemp.sorted(by: { $0.key < $1.key }) where !idxs.isEmpty {
                        let totalDur = idxs.reduce(0.0) { $0 + max(0.0, trackWords[m][$1].end - trackWords[m][$1].start) }
                        if totalDur < config.roomDiarizationMinSubSpeakerSeconds && !resolved.targetEmbeddings.isEmpty {
                            // Fold tiny attributed guest slivers (< 0.8 s total across the whole track)
                            // back to the mic owner so 1-word glitches never spawn phantom guests.
                            for idx in idxs { trackWords[m][idx].speakerId = ownerSpeaker }
                            continue
                        }
                        let earliest = idxs.map { trackWords[m][$0].start }.min() ?? 0
                        trackGuestClusters.append(TrackGuestCluster(
                            track: m,
                            tempSpeakerId: tempId,
                            embedding: resolved.targetEmbeddings[tempId] ?? [],
                            wordIndices: idxs,
                            earliestStart: earliest))
                    }
                }
            }

            if !didDiarizeRoomTrack {
                // Fallback when no diarizer is available or track has only short turns:
                // per-region single-embedding voiceprint verification.
                for rec in soloRecords {
                    guard let embedder,
                          rec.region.durationSeconds >= config.minVerificationSeconds
                    else { continue }
                    let audio = track.readSessionRange(
                        startSeconds: rec.region.startSeconds, endSeconds: rec.region.endSeconds,
                        sampleRate: config.sampleRate)
                    guard !audio.isEmpty else { continue }
                    let maxSamples = Int(config.maxEmbeddingSeconds * Double(config.sampleRate))
                    let clip: [Float]
                    if audio.count > maxSamples {
                        let off = (audio.count - maxSamples) / 2
                        clip = Array(audio[off..<(off + maxSamples)])
                    } else {
                        clip = audio
                    }
                    guard let emb = try await embedder.embedding(for: MeetingEmbeddingRequest(
                        trackId: track.id, audio: clip, startSeconds: rec.region.startSeconds, endSeconds: rec.region.endSeconds)),
                        !emb.isEmpty
                    else { continue }
                    switch decideSpeaker(embedding: emb, ownerDeviceId: track.ownerDeviceId, participants: participants, config: config) {
                    case .owner:
                        embeddingsBySpeaker[ownerSpeaker, default: []].append(emb)
                    case .participant(let deviceId):
                        let sid = speakerId(forDevice: deviceId)
                        for i in rec.wordIndices { trackWords[m][i].speakerId = sid }
                        embeddingsBySpeaker[sid, default: []].append(emb)
                    case .guest:
                        if rec.primarySeconds < 1.5 {
                            // Short non-primary solo clip: keep with owner rather than spawning phantom Guest.
                        } else {
                            guestTurns.append(GuestTurn(track: m, region: rec.region, embedding: emb, wordIndices: rec.wordIndices))
                        }
                    }
                }
            }
        }

        // Re-check tentative guest turns & diarized track-guest clusters against every participant's
        // *in-session* voice centroid (same mic & room acoustics). Covers participants who joined
        // late or whose saved Voice ID differed from today's room mic.
        if (!guestTurns.isEmpty || !trackGuestClusters.isEmpty), !embeddingsBySpeaker.isEmpty {
            let sessionCentroids: [String: [Float]] = embeddingsBySpeaker.compactMapValues { list in
                guard !list.isEmpty else { return nil }
                var sum = [Float](repeating: 0, count: list[0].count)
                for e in list where e.count == sum.count {
                    let u = SpeakerVoiceprintStore.normalize(e)
                    for k in 0..<sum.count { sum[k] += u[k] }
                }
                return SpeakerVoiceprintStore.normalize(sum)
            }

            func matchSessionCentroid(_ rawEmb: [Float], trackIndex: Int) -> String? {
                let unit = SpeakerVoiceprintStore.normalize(rawEmb)
                guard !unit.isEmpty else { return nil }
                let ownerSpeaker = room[trackIndex].ownerDeviceId.map(speakerId(forDevice:))
                if let ownerSpeaker, let ownerCen = sessionCentroids[ownerSpeaker],
                   ownerCen.count == unit.count,
                   SpeakerVoiceprintStore.cosine(unit, ownerCen) >= 0.52
                {
                    return ownerSpeaker
                }
                var bestId: String?
                var bestScore: Float = -1
                for (sid, cen) in sessionCentroids where cen.count == unit.count {
                    let s = SpeakerVoiceprintStore.cosine(unit, cen)
                    if s > bestScore { bestScore = s; bestId = sid }
                }
                if let bestId, bestScore >= config.voiceprintMinCosine {
                    return bestId
                }
                return nil
            }

            var remainingTurns: [GuestTurn] = []
            for g in guestTurns {
                if let matched = matchSessionCentroid(g.embedding, trackIndex: g.track) {
                    for idx in g.wordIndices { trackWords[g.track][idx].speakerId = matched }
                    embeddingsBySpeaker[matched, default: []].append(g.embedding)
                } else {
                    remainingTurns.append(g)
                }
            }
            guestTurns = remainingTurns

            var remainingClusters: [TrackGuestCluster] = []
            for c in trackGuestClusters {
                if let matched = matchSessionCentroid(c.embedding, trackIndex: c.track) {
                    for idx in c.wordIndices { trackWords[c.track][idx].speakerId = matched }
                    if !c.embedding.isEmpty { embeddingsBySpeaker[matched, default: []].append(c.embedding) }
                } else {
                    remainingClusters.append(c)
                }
            }
            trackGuestClusters = remainingClusters
        }

        // Assign canonical GUEST_1, GUEST_2, ... IDs across diarized track-guest clusters and
        // any fallback guest turns, clustering cross-track guests by voice similarity.
        var guestIds: [String] = []
        var guestCentroids: [(id: String, sum: [Float])] = []

        func assignGuestId(for rawEmb: [Float]) -> String {
            let unit = SpeakerVoiceprintStore.normalize(rawEmb)
            if !unit.isEmpty {
                var bestIdx = -1
                var bestScore: Float = -1
                for (c, cen) in guestCentroids.enumerated() where cen.sum.count == unit.count {
                    let s = SpeakerVoiceprintStore.cosine(unit, SpeakerVoiceprintStore.normalize(cen.sum))
                    if s > bestScore { bestScore = s; bestIdx = c }
                }
                if bestIdx >= 0 && bestScore >= config.roomDiarizationSameSpeakerCosine {
                    for k in 0..<unit.count { guestCentroids[bestIdx].sum[k] += unit[k] }
                    return guestCentroids[bestIdx].id
                }
            }
            let id = "GUEST_\(guestCentroids.count + 1)"
            guestCentroids.append((id, unit))
            if !guestIds.contains(id) { guestIds.append(id) }
            return id
        }

        if !trackGuestClusters.isEmpty {
            for cluster in trackGuestClusters.sorted(by: { $0.earliestStart < $1.earliestStart }) {
                let gid = assignGuestId(for: cluster.embedding)
                for idx in cluster.wordIndices { trackWords[cluster.track][idx].speakerId = gid }
                if !cluster.embedding.isEmpty { embeddingsBySpeaker[gid, default: []].append(cluster.embedding) }
            }
        }

        // Fallback guest turns (when room track wasn't diarized): diarize word-level if enough audio,
        // else cluster embeddings into the shared guest pool.
        if !guestTurns.isEmpty {
            let totalGuest = guestTurns.reduce(0.0) { $0 + $1.region.durationSeconds }
            var usedDiarizer = false
            if let diarizer, totalGuest >= config.minGuestDiarizationSeconds {
                var composite: [Float] = []
                var spans: [(compStart: Double, compEnd: Double)] = []
                for g in guestTurns {
                    let a = room[g.track].readSessionRange(startSeconds: g.region.startSeconds, endSeconds: g.region.endSeconds, sampleRate: config.sampleRate)
                    let s = Double(composite.count) / Double(config.sampleRate)
                    composite.append(contentsOf: a)
                    spans.append((s, Double(composite.count) / Double(config.sampleRate)))
                }
                let t0 = Date()
                if let out = try? await diarizer.diarize(audio: composite), out.matrix.numSpeakers > 0, out.matrix.numFrames > 0 {
                    usedDiarizer = true
                    var wordMeta: [(track: Int, wordIdx: Int, word: MeetingTimedWord)] = []
                    for (i, g) in guestTurns.enumerated() {
                        let sp = spans[i]
                        for idx in g.wordIndices {
                            var w = trackWords[g.track][idx]
                            w.start = max(sp.compStart, sp.compStart + (w.start - g.region.startSeconds))
                            w.end = max(w.start + 0.01, min(sp.compEnd, sp.compStart + (w.end - g.region.startSeconds)))
                            wordMeta.append((g.track, idx, w))
                        }
                    }
                    let attributed = MeetingSpeakerAttribution.attribute(words: wordMeta.map(\.word), matrix: out.matrix)
                    var rawToGuest: [String: String] = [:]
                    for (k, item) in wordMeta.enumerated() {
                        let raw = attributed[k].speakerId
                        let gid: String
                        if let existing = rawToGuest[raw] {
                            gid = existing
                        } else {
                            gid = assignGuestId(for: out.speakerEmbeddings[raw] ?? [])
                            rawToGuest[raw] = gid
                            if let emb = out.speakerEmbeddings[raw], !emb.isEmpty {
                                embeddingsBySpeaker[gid, default: []].append(emb)
                            }
                        }
                        trackWords[item.track][item.wordIdx].speakerId = gid
                    }
                }
                diarizationSeconds += Date().timeIntervalSince(t0)
            }
            if !usedDiarizer {
                for g in guestTurns {
                    let gid = assignGuestId(for: g.embedding)
                    for idx in g.wordIndices { trackWords[g.track][idx].speakerId = gid }
                    if !g.embedding.isEmpty { embeddingsBySpeaker[gid, default: []].append(g.embedding) }
                }
            }
        }
        for gid in guestIds {
            labels[gid] = "Guest " + gid.replacingOccurrences(of: "GUEST_", with: "")
        }

        // Remote call speakers: only the cleanest system track is transcribed.
        var systemWords: [MeetingTimedWord] = []
        var systemTrackId = "system"
        if let si = analysis.selectedSystemIndex, si < system.count {
            let track = system[si]
            systemTrackId = track.id
            let sa = analysis.system[si]
            if !sa.regions.isEmpty {
                progress?("Transcribing call audio (\(sa.regions.count) turns)…")
                for region in sa.regions {
                    let audio = track.readSessionRange(startSeconds: region.startSeconds, endSeconds: region.endSeconds, sampleRate: config.sampleRate)
                    guard !audio.isEmpty else { continue }
                    let raw = try await asr.transcribe(MeetingASRRequest(
                        trackId: track.id, audio: audio, startSeconds: region.startSeconds,
                        channel: .system, speakerId: "REMOTE_1"))
                    for w in raw {
                        var c = w
                        c.start = region.startSeconds + w.start
                        c.end = region.startSeconds + w.end
                        c.speakerId = "REMOTE_1"
                        c.channel = .system
                        systemWords.append(c)
                    }
                }
                if let diarizer, !systemWords.isEmpty {
                    progress?("Separating call speakers…")
                    let t0 = Date()
                    // One aligned system track (the same footprint as a solo online-call finalize).
                    let grid = analysis.grid
                    let full = track.readAligned(grid: grid, masterStart: 0, count: Int(grid.totalSamples)).samples
                    if let out = try? await diarizer.diarize(audio: full), out.matrix.numSpeakers > 0 {
                        let ids = out.matrix.speakerIDs.map { "REMOTE_" + $0.replacingOccurrences(of: " ", with: "_") }
                        let matrix = SpeakerProbabilityMatrix(
                            speakerIDs: ids, frameDurationSeconds: out.matrix.frameDurationSeconds,
                            probabilities: out.matrix.probabilities)
                        let shifted = systemWords.map { w -> MeetingTimedWord in
                            var c = w
                            c.start -= grid.originSeconds
                            c.end -= grid.originSeconds
                            return c
                        }
                        systemWords = MeetingSpeakerAttribution.attribute(words: shifted, matrix: matrix).map { w in
                            var c = w
                            c.start += grid.originSeconds
                            c.end += grid.originSeconds
                            c.isOverlap = false
                            return c
                        }
                        for (raw, emb) in out.speakerEmbeddings where !emb.isEmpty {
                            embeddingsBySpeaker["REMOTE_" + raw.replacingOccurrences(of: " ", with: "_"), default: []].append(emb)
                        }
                    }
                    diarizationSeconds += Date().timeIntervalSince(t0)
                }
            }
        }

        // Stage 3: Post-ASR fuzzy echo backstop (secondary runs only).
        // If a standalone double-talk run on a non-primary mic produced letters closely matching
        // what another room mic transcribed within ±0.5 s (e.g. "Too mad" vs "to do math",
        // "idea" vs "ID"), drop it as acoustic bleed rather than false overlap.
        if !secondaryRegions.isEmpty {
            var dropIndices: [Int: Set<Int>] = [:]
            for sec in secondaryRegions {
                let secWords = sec.indices.map { trackWords[sec.track][$0] }
                let secLetters = Self.lettersOnly(secWords.map(\.text).joined())
                guard secLetters.count >= 2 else { continue }
                let winStart = sec.start - 0.5
                let winEnd = sec.end + 0.5
                var matchedEcho = false
                for other in room.indices where other != sec.track {
                    let otherWords = trackWords[other].filter { $0.end >= winStart && $0.start <= winEnd }
                    guard !otherWords.isEmpty else { continue }
                    let otherLetters = Self.lettersOnly(otherWords.map(\.text).joined())
                    guard !otherLetters.isEmpty else { continue }
                    if secLetters.count >= 4 {
                        if Self.bestSubstringEditSimilarity(needle: secLetters, haystack: otherLetters) >= 0.60 {
                            matchedEcho = true
                            break
                        }
                    } else {
                        for ow in otherWords {
                            let ol = Self.lettersOnly(ow.text)
                            if !ol.isEmpty && (ol == secLetters || (min(ol.count, secLetters.count) >= 2 && (ol.starts(with: secLetters) || secLetters.starts(with: ol)))) {
                                matchedEcho = true
                                break
                            }
                        }
                        if matchedEcho { break }
                    }
                }
                if matchedEcho {
                    dropIndices[sec.track, default: []].formUnion(sec.indices)
                }
            }
            for (m, dropped) in dropIndices {
                trackWords[m] = trackWords[m].enumerated().compactMap { dropped.contains($0.offset) ? nil : $0.element }
            }
        }

        // Step 5: N-way lexical echo dedup + overlap flags. Call audio is canonical for remote words.
        var fusionTracks: [MeetingSpeakerAttribution.FusionTrack] = room.indices.map { m in
            MeetingSpeakerAttribution.FusionTrack(
                trackId: room[m].id,
                speakerId: room[m].ownerDeviceId.map(speakerId(forDevice:)) ?? room[m].id,
                words: trackWords[m], meanSNR: analysis.room[m].meanSNR)
        }
        if !systemWords.isEmpty {
            fusionTracks.append(MeetingSpeakerAttribution.FusionTrack(
                trackId: systemTrackId, speakerId: "REMOTE_1", words: systemWords, meanSNR: .greatestFiniteMagnitude))
        }
        var fused = MeetingSpeakerAttribution.fuseMultiChannel(tracks: fusionTracks, echoWindowSeconds: config.echoWindowSeconds)

        // Private spans: drop any room word whose midpoint falls inside a span that applies to its track.
        if !exclusions.isEmpty {
            let roomTrackOfSpeaker = Dictionary(
                room.compactMap { t in t.ownerDeviceId.map { (speakerId(forDevice: $0), t.id) } },
                uniquingKeysWith: { a, _ in a })
            fused = fused.filter { w in
                guard w.channel != .system else { return true }
                let mid = 0.5 * (w.start + w.end)
                return !exclusions.contains { ex in
                    guard mid >= ex.startSeconds && mid <= ex.endSeconds else { return false }
                    guard let ids = ex.trackIds else { return true }
                    if let tid = roomTrackOfSpeaker[w.speakerId] { return ids.contains(tid) }
                    return false
                }
            }
        }

        var meanEmbeddings: [String: [Float]] = [:]
        for (sid, list) in embeddingsBySpeaker {
            guard let dim = list.first?.count, dim > 0 else { continue }
            var sum = [Float](repeating: 0, count: dim)
            for e in list where e.count == dim {
                let u = SpeakerVoiceprintStore.normalize(e)
                guard u.count == dim else { continue }
                for k in 0..<dim { sum[k] += u[k] }
            }
            let unit = SpeakerVoiceprintStore.normalize(sum)
            if !unit.isEmpty { meanEmbeddings[sid] = unit }
        }

        return Result(
            words: fused, speakerLabels: labels, speakerDevices: devices,
            speakerEmbeddings: meanEmbeddings, analysis: analysis,
            asrSeconds: Date().timeIntervalSince(asrStart) - diarizationSeconds,
            diarizationSeconds: diarizationSeconds, guestCount: guestIds.count)
    }

    private static func lettersOnly(_ s: String) -> [Character] {
        Array(s.lowercased().filter(\.isLetter))
    }

    /// Best normalized Levenshtein similarity (`1 - dist / max(len)`) between `needle` and any
    /// contiguous window of `haystack` within ±2 characters of `needle.count`.
    static func bestSubstringEditSimilarity(needle: [Character], haystack: [Character]) -> Double {
        let m = needle.count
        let n = haystack.count
        guard m > 0, n > 0 else { return 0 }
        let minW = max(1, m - 2)
        let maxW = min(n, m + 2)
        if minW > maxW {
            let d = levenshtein(needle, haystack)
            return 1.0 - Double(d) / Double(max(m, n))
        }
        var best = 0.0
        for start in 0..<n {
            for len in minW...maxW where start + len <= n {
                let d = levenshtein(needle, Array(haystack[start..<(start + len)]))
                let sim = 1.0 - Double(d) / Double(max(m, len))
                if sim > best {
                    best = sim
                    if best >= 0.99 { return best }
                }
            }
        }
        return best
    }

    private static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        var prev = Array(0...n)
        var curr = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[n]
    }
}

// MARK: - Streaming Playback Writer

/// Writes `audio.m4a` (AAC) block by block — the full mix never sits in memory — atomically via a
/// temp file, falling back to PCM16 `audio.wav` when AAC encoding is unavailable.
final class MeetingPlaybackAudioWriter {
    private let sessionDir: URL
    private let tmpM4A: URL
    private let tmpWAV: URL
    private var aac: AVAudioFile?
    private var wav: PCM16WAVFile?
    private var buffer: AVAudioPCMBuffer?
    private(set) var framesWritten: Int64 = 0

    init?(sessionDir: URL, sampleRate: Int = 16_000) {
        self.sessionDir = sessionDir
        self.tmpM4A = sessionDir.appendingPathComponent("audio.m4a.tmp")
        self.tmpWAV = sessionDir.appendingPathComponent("audio.wav.tmp")
        let fm = FileManager.default
        try? fm.removeItem(at: tmpM4A)
        try? fm.removeItem(at: tmpWAV)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
        ]
        if let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false),
           let file = try? AVAudioFile(forWriting: tmpM4A, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false),
           let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536)
        {
            aac = file
            buffer = buf
        } else if let w = try? PCM16WAVFile(creating: tmpWAV, sampleRate: sampleRate) {
            wav = w
        } else {
            return nil
        }
    }

    func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        if let aac, let buffer, let dst = buffer.floatChannelData?[0] {
            var offset = 0
            let cap = Int(buffer.frameCapacity)
            while offset < samples.count {
                let n = min(cap, samples.count - offset)
                buffer.frameLength = AVAudioFrameCount(n)
                samples.withUnsafeBufferPointer { src in
                    dst.update(from: src.baseAddress!.advanced(by: offset), count: n)
                }
                try aac.write(from: buffer)
                offset += n
            }
        } else if let wav {
            try wav.append(floats: samples)
        }
        framesWritten += Int64(samples.count)
    }

    /// Finalizes and atomically replaces the session's playback file. Nil when nothing was written.
    func finish() -> URL? {
        let fm = FileManager.default
        let m4aURL = sessionDir.appendingPathComponent("audio.m4a")
        let wavURL = sessionDir.appendingPathComponent("audio.wav")
        if aac != nil {
            aac = nil // closes the file
            guard framesWritten > 0 else { try? fm.removeItem(at: tmpM4A); return nil }
            try? fm.removeItem(at: m4aURL)
            try? fm.removeItem(at: wavURL)
            if (try? fm.moveItem(at: tmpM4A, to: m4aURL)) != nil { return m4aURL }
            try? fm.removeItem(at: tmpM4A)
            return nil
        }
        if let wav {
            wav.close(sync: true)
            self.wav = nil
            guard framesWritten > 0 else { try? fm.removeItem(at: tmpWAV); return nil }
            try? fm.removeItem(at: wavURL)
            try? fm.removeItem(at: m4aURL)
            if (try? fm.moveItem(at: tmpWAV, to: wavURL)) != nil { return wavURL }
            try? fm.removeItem(at: tmpWAV)
        }
        return nil
    }
}
