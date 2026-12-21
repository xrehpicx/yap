import Accelerate
@preconcurrency import CoreML
import FluidAudio
import Foundation

// MARK: - 1. Silence-Gated Frame-Exact Nemotron3 Streaming Frontend

/// Frame-exact streaming mel frontend for `Nemotron3Diarizer` with chunk-level silence gating.
///
/// Mirrors FluidAudio's `Nemotron3StreamingFrontend` mel extraction so that active chunks produce
/// bit-identical mel frames to `processComplete(speechMask:)`, while chunks whose `[core - 1 s,
/// core + rc]` window contains no speech energy skip `Nemotron3Diarizer.step(...)` completely and
/// emit zero probabilities. `streamedFrameCount` still advances by `chunkLen * upsampleFactor`
/// (72 frames = 0.72 s for `.fast`), so output frame `f` ALWAYS corresponds to sample `f * 160`
/// (10 ms/frame) with zero timestamp drift across hours of meeting audio.
final class Nemotron3SilenceGatedStream {
    let config: Nemotron3Config
    private let diarizer: Nemotron3Diarizer

    private let mel = AudioMelSpectrogram(preemph: 0)
    private let preemph = AudioMelSpectrogram.defaultPreemph

    private var audio: [Float] = []
    private var audioStart: Int = 0
    private var samplesReceived: Int = 0

    private var melCache: [Float] = []
    private var melCacheStart: Int = 0
    private(set) var melFramesComputed: Int = 0
    private var nextCoreMel: Int = 0

    /// Per-10 ms mel frame speech energy flags (1 entry per 160 samples).
    private var frameSpeechFlags: [Bool] = []
    private var frameSpeechStart: Int = 0

    /// Total 10 ms output frames emitted so far (`frame f` = `[f*0.01, (f+1)*0.01)` s).
    private(set) var emittedFrames: Int = 0
    /// Stats for benchmarking / diagnostics.
    private(set) var chunksRun: Int = 0
    private(set) var chunksSkippedSilence: Int = 0

    /// Speech energy threshold (RMS over 10 ms frame) biased toward recall so quiet speech isn't skipped.
    var speechFrameRMSThreshold: Float = 0.0045
    /// Pre/post speech padding in 10 ms frames (1.0 s = 100 frames) to protect onsets and offsets.
    var speechPadFrames: Int = 100

    init(config: Nemotron3Config, models: Nemotron3Models) {
        self.config = config
        self.diarizer = Nemotron3Diarizer(config: config, models: models)
    }

    func reset() {
        diarizer.reset()
        audio.removeAll(keepingCapacity: true)
        audioStart = 0
        samplesReceived = 0
        melCache.removeAll(keepingCapacity: true)
        melCacheStart = 0
        melFramesComputed = 0
        nextCoreMel = 0
        frameSpeechFlags.removeAll(keepingCapacity: true)
        frameSpeechStart = 0
        emittedFrames = 0
        chunksRun = 0
        chunksSkippedSilence = 0
    }

    /// Resets ONLY Nemotron3's internal `spkcache`/`fifo` neural state (e.g. after > 5 min silence)
    /// while preserving `emittedFrames` and sample clock alignment cleanly!
    func resetNeuralStatePreservingClock() {
        diarizer.reset()
    }

    /// Appends 16 kHz mono audio and runs every completed chunk (0.72 s per `.fast` chunk once
    /// `latencySeconds` = 1.04 s of lookahead is buffered). Returns newly emitted 10 ms speaker
    /// probabilities (`[frameCount * numSpeakers]`, flattened) plus the starting global frame index.
    func appendAndProcess(_ samples: [Float]) throws -> (startFrame: Int, frameCount: Int, probabilities: [Float]) {
        guard !samples.isEmpty else { return (emittedFrames, 0, []) }
        audio.append(contentsOf: samples)
        samplesReceived += samples.count
        return try drainReadyChunks(final: false)
    }

    /// Flushes any trailing right-context audio at session end.
    func finish() throws -> (startFrame: Int, frameCount: Int, probabilities: [Float]) {
        try drainReadyChunks(final: true)
    }

    private func drainReadyChunks(final: Bool) throws -> (startFrame: Int, frameCount: Int, probabilities: [Float]) {
        let startOut = emittedFrames
        var outProbs: [Float] = []
        var outFrames = 0

        let sub = config.subsamplingFactor
        let lcMel = config.chunkLeftContext * sub
        let rcMel = config.chunkRightContext * sub
        let coreMel = config.chunkLen * sub
        let numSpk = config.numSpeakers

        while true {
            computeMel(final: final)
            let total = melFramesComputed
            let coreStart = nextCoreMel
            if final {
                guard coreStart < total else { break }
            } else {
                guard coreStart + coreMel + rcMel <= total else { break }
            }

            let leftOffset = min(lcMel, coreStart)
            let endFeat = min(coreStart + coreMel, total)
            let rightOffset = min(rcMel, total - endFeat)
            let frames = endFeat + rightOffset - (coreStart - leftOffset)

            // Check speech mask over [coreStart - pad, endFeat + rightOffset] (lookahead is already buffered!).
            let hasSpeech = windowHasSpeech(
                fromMelFrame: max(0, coreStart - speechPadFrames),
                toMelFrame: endFeat + rightOffset
            )

            let stepFrames: Int
            let stepProbs: [Float]

            if !hasSpeech && !final {
                // Skip neural inference completely; emit exact zero frame count matching Nemotron3.
                let lcEnc = (leftOffset + sub / 2) / sub
                let rcEnc = (rightOffset + sub - 1) / sub
                let encLen = (frames + sub - 1) / sub
                let chunkEnc = min(max(encLen - lcEnc, 0), config.chunkEncFrames - lcEnc - rcEnc)
                stepFrames = chunkEnc * config.upsampleFactor
                stepProbs = [Float](repeating: 0, count: stepFrames * numSpk)
                chunksSkippedSilence += 1
            } else {
                let lo = (coreStart - leftOffset - melCacheStart) * config.melFeatures
                var features = Array(melCache[lo..<(lo + frames * config.melFeatures)])
                let capacity = config.chunkMelFrames * config.melFeatures
                if features.count < capacity {
                    features.append(contentsOf: repeatElement(0, count: capacity - features.count))
                }
                let res = try autoreleasepool {
                    try diarizer.step(
                        chunkFeatures: features,
                        chunkMelLength: frames,
                        leftOffsetMel: leftOffset,
                        rightOffsetMel: rightOffset
                    )
                }
                if final {
                    let remaining = max(0, total - emittedFrames)
                    let keep = min(res.frameCount, remaining)
                    stepFrames = keep
                    stepProbs = keep == res.frameCount
                        ? res.probabilities
                        : Array(res.probabilities[0..<(keep * numSpk)])
                } else {
                    stepFrames = res.frameCount
                    stepProbs = res.probabilities
                }
                chunksRun += 1
            }

            outProbs.append(contentsOf: stepProbs)
            outFrames += stepFrames
            emittedFrames += stepFrames

            nextCoreMel = endFeat
            let dropMel = nextCoreMel - lcMel - melCacheStart
            if dropMel > 0 {
                melCache.removeFirst(dropMel * config.melFeatures)
                melCacheStart += dropMel
            }
            let dropSpeech = max(0, (nextCoreMel - speechPadFrames - 16) - frameSpeechStart)
            if dropSpeech > 0 && dropSpeech <= frameSpeechFlags.count {
                frameSpeechFlags.removeFirst(dropSpeech)
                frameSpeechStart += dropSpeech
            }
        }

        // Trim raw audio buffer keeping enough history for STFT half-window + pre-emphasis.
        let keepFromSample = max(0, melFramesComputed * mel.hopLength - mel.nFFT - 2)
        let dropSamples = keepFromSample - audioStart
        if dropSamples > 0 && dropSamples <= audio.count {
            audio.removeFirst(dropSamples)
            audioStart += dropSamples
        }

        return (startOut, outFrames, outProbs)
    }

    private func windowHasSpeech(fromMelFrame lo: Int, toMelFrame hi: Int) -> Bool {
        let a = max(0, lo - frameSpeechStart)
        let b = min(frameSpeechFlags.count, hi - frameSpeechStart)
        guard a < b else { return false }
        for i in a..<b {
            if frameSpeechFlags[i] { return true }
        }
        return false
    }

    private func computeMel(final: Bool) {
        let hop = mel.hopLength
        let half = mel.nFFT / 2
        let received = samplesReceived
        let target: Int
        if final {
            target = received > 0 ? 1 + (received + 2 * half - mel.winLength) / hop : 0
        } else {
            target = received >= half ? (received - half) / hop + 1 : 0
        }
        let done = melFramesComputed
        guard target > done else { return }

        // Compute per-10 ms frame RMS flags directly from raw audio before pre-emphasis.
        let thr = speechFrameRMSThreshold
        for f in done..<target {
            let s0 = max(audioStart, f * hop)
            let s1 = min(received, (f + 1) * hop)
            var isSpeech = false
            if s1 > s0 {
                let lo = s0 - audioStart
                let count = s1 - s0
                var rms: Float = 0
                audio.withUnsafeBufferPointer { buf in
                    vDSP_rmsqv(buf.baseAddress!.advanced(by: lo), 1, &rms, vDSP_Length(count))
                }
                isSpeech = rms >= thr
            }
            frameSpeechFlags.append(isSpeech)
        }

        // Center-padded incremental mel extraction matching Nemotron3StreamingFrontend.
        let sliceStart = done * hop - half
        let sliceEnd = (target - 1) * hop + half
        var slice = [Float](repeating: 0, count: sliceEnd - sliceStart)
        let copyStart = max(sliceStart, 0)
        let copyEnd = min(sliceEnd, received)
        if copyEnd > copyStart {
            let count = copyEnd - copyStart
            let src = copyStart - audioStart
            slice.withUnsafeMutableBufferPointer { dst in
                audio.withUnsafeBufferPointer { buf in
                    let out = dst.baseAddress!.advanced(by: copyStart - sliceStart)
                    let input = buf.baseAddress!.advanced(by: src)
                    var negPreemph = -preemph
                    if src > 0 {
                        vDSP_vsma(input - 1, 1, &negPreemph, input, 1, out, 1, vDSP_Length(count))
                    } else {
                        out[0] = input[0]
                        if count > 1 {
                            vDSP_vsma(input, 1, &negPreemph, input + 1, 1, out + 1, 1, vDSP_Length(count - 1))
                        }
                    }
                }
            }
        }

        let (frames, _, _) = mel.computeFlatTransposed(
            audio: slice, paddingMode: .prePadded, expectedFrameCount: target - done)
        melCache.append(contentsOf: frames[0..<((target - done) * config.melFeatures)])
        melFramesComputed = target
    }
}

// MARK: - 2. Two-Pass Timestamp-Anchored Live ASR Commit Tracker

/// Tracks sliding-window TDT ASR passes over one audio channel and emits exactly-once committed
/// words plus a responsive tentative tail, using integer sample clocks (16 kHz) to prevent
/// boundary cutoffs, word drops, and duplicates across hops.
final class LiveASRCommitTracker {
    struct Config: Sendable {
        var sampleRate: Int = 16_000
        /// Left audio context re-decoded before `commitFrontierSample` for clean acoustics/LM.
        var leftContextSeconds: Double = 2.5
        /// Maximum sliding window length before forcing a commit.
        var maxWindowSeconds: Double = 8.0
        /// Right margin held back during continuous speech until confirmed by two passes.
        var rightHoldbackSeconds: Double = 0.50
        /// Maximum midpoint difference (s) for two-pass word agreement.
        var agreementToleranceSeconds: Double = 0.15
        /// Silence duration (s) at window tail that triggers single-pass immediate commit.
        var pauseCommitSeconds: Double = 0.35
        /// Longer silence duration (s) that flushes the entire tentative tail.
        var finalFlushSilenceSeconds: Double = 0.60
        /// Force-commit if words remain tentative longer than this (s).
        var forceCommitAgeSeconds: Double = 6.0
        /// Deduplication guard window (s) against the last 3 committed tokens.
        var duplicateGuardSeconds: Double = 0.22
    }

    struct CommitResult: Sendable {
        let newlyCommitted: [MeetingWord]
        let tentative: [MeetingWord]
        let commitFrontierSeconds: Double
    }

    let config: Config
    /// Monotonically non-decreasing commit boundary in 16 kHz samples.
    private(set) var commitFrontierSample: Int64 = 0
    private var previousTail: [MeetingWord] = []
    private var recentCommitted: [MeetingWord] = []
    private var firstTentativeWallSeconds: Double?

    init(config: Config = Config()) {
        self.config = config
    }

    func reset(startSample: Int64 = 0) {
        commitFrontierSample = startSample
        previousTail.removeAll()
        recentCommitted.removeAll()
        firstTentativeWallSeconds = nil
    }

    /// Moves the frontier past audio known to be silent, as a decode that found no words would.
    func skipSilence(to endSample: Int64) {
        commitFrontierSample = max(commitFrontierSample, endSample)
    }

    var commitFrontierSeconds: Double {
        Double(commitFrontierSample) / Double(config.sampleRate)
    }

    /// Computes the exact sample range `[decodeStart, currentEndSample)` to decode next.
    func decodeWindowRange(currentEndSample: Int64, utteranceFloorSample: Int64 = 0) -> (start: Int64, end: Int64) {
        let leftCtx = Int64((config.leftContextSeconds * Double(config.sampleRate)).rounded())
        let maxWin = Int64((config.maxWindowSeconds * Double(config.sampleRate)).rounded())
        let desiredStart = max(utteranceFloorSample, commitFrontierSample - leftCtx)
        let clampedStart = max(desiredStart, currentEndSample - maxWin)
        return (max(0, clampedStart), currentEndSample)
    }

    /// Ingests the full word list decoded from `[windowStartSeconds, windowEndSeconds]` and
    /// returns newly committed words (exactly once) plus the current uncommitted tentative tail.
    func ingestPass(
        words: [MeetingWord],
        windowEndSeconds: Double,
        trailingSilenceSeconds: Double
    ) -> CommitResult {
        let frontier = commitFrontierSeconds
        let newCandidates = words.filter { w in
            let mid = 0.5 * (w.start + w.end)
            return mid >= frontier
        }

        guard !newCandidates.isEmpty else {
            if trailingSilenceSeconds >= config.finalFlushSilenceSeconds {
                previousTail.removeAll()
                firstTentativeWallSeconds = nil
                let targetSample = Int64((windowEndSeconds * Double(config.sampleRate)).rounded())
                commitFrontierSample = max(commitFrontierSample, targetSample)
            }
            return CommitResult(
                newlyCommitted: [],
                tentative: [],
                commitFrontierSeconds: commitFrontierSeconds
            )
        }

        if firstTentativeWallSeconds == nil {
            firstTentativeWallSeconds = newCandidates.first?.start
        }

        var commitCount = 0

        // Fast path 1: Full flush after >= 600 ms trailing silence.
        if trailingSilenceSeconds >= config.finalFlushSilenceSeconds {
            commitCount = newCandidates.count
        }
        // Fast path 2: Single-pass pause commit (>= 350 ms silence at tail -> commit words before gap).
        else if trailingSilenceSeconds >= config.pauseCommitSeconds {
            let safeCutoff = windowEndSeconds - 0.10
            for (idx, w) in newCandidates.enumerated() {
                if w.end <= safeCutoff { commitCount = idx + 1 } else { break }
            }
        }
        // Standard path: Two-pass longest common prefix agreement with timestamp tolerance.
        else {
            let safeRightEdge = windowEndSeconds - config.rightHoldbackSeconds
            let limit = min(previousTail.count, newCandidates.count)
            for i in 0..<limit {
                let a = previousTail[i]
                let b = newCandidates[i]
                guard b.end <= safeRightEdge else { break }
                let midA = 0.5 * (a.start + a.end)
                let midB = 0.5 * (b.start + b.end)
                if Self.normalizedToken(a.text) == Self.normalizedToken(b.text),
                   abs(midA - midB) <= config.agreementToleranceSeconds
                {
                    commitCount = i + 1
                } else {
                    break
                }
            }

            // Force-commit safety valve if speech runs continuously > 6 s without pause/agreement.
            if commitCount == 0, let earliest = firstTentativeWallSeconds,
               (windowEndSeconds - earliest) >= config.forceCommitAgeSeconds
            {
                let forceCutoff = windowEndSeconds - 2.0
                for (idx, w) in newCandidates.enumerated() {
                    if 0.5 * (w.start + w.end) < forceCutoff {
                        commitCount = idx + 1
                    } else {
                        break
                    }
                }
            }
        }

        // Apply duplicate guard against the last 3 committed tokens within 220 ms.
        var committedRaw = Array(newCandidates.prefix(commitCount))
        let tentative = Array(newCandidates.dropFirst(commitCount))
        committedRaw = dropLeadingDuplicates(committedRaw)

        if !committedRaw.isEmpty {
            let lastCommitted = committedRaw.last!
            // Advance frontier to midpoint of the gap after the last committed word (never inside a word).
            let nextBoundarySec: Double
            if let firstTent = tentative.first, firstTent.start > lastCommitted.end {
                nextBoundarySec = 0.5 * (lastCommitted.end + firstTent.start)
            } else {
                nextBoundarySec = lastCommitted.end + 0.005
            }
            let nextSample = Int64((nextBoundarySec * Double(config.sampleRate)).rounded())
            commitFrontierSample = max(commitFrontierSample, nextSample)

            recentCommitted.append(contentsOf: committedRaw)
            if recentCommitted.count > 8 {
                recentCommitted.removeFirst(recentCommitted.count - 8)
            }
            firstTentativeWallSeconds = tentative.first?.start
        } else if trailingSilenceSeconds >= config.finalFlushSilenceSeconds {
            let targetSample = Int64((windowEndSeconds * Double(config.sampleRate)).rounded())
            commitFrontierSample = max(commitFrontierSample, targetSample)
            firstTentativeWallSeconds = nil
        }

        previousTail = tentative
        return CommitResult(
            newlyCommitted: committedRaw,
            tentative: tentative,
            commitFrontierSeconds: commitFrontierSeconds
        )
    }

    private func dropLeadingDuplicates(_ words: [MeetingWord]) -> [MeetingWord] {
        guard !words.isEmpty, !recentCommitted.isEmpty else { return words }
        var out = words
        let tailWindow = Array(recentCommitted.suffix(3))
        while let first = out.first {
            let norm = Self.normalizedToken(first.text)
            let mid = 0.5 * (first.start + first.end)
            let isDup = tailWindow.contains { prev in
                Self.normalizedToken(prev.text) == norm
                    && abs(mid - 0.5 * (prev.start + prev.end)) <= config.duplicateGuardSeconds
            }
            if isDup {
                out.removeFirst()
            } else {
                break
            }
        }
        return out
    }

    static func normalizedToken(_ raw: String) -> String {
        let lower = raw.lowercased()
        let cleaned = lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" }
        return String(cleaned)
    }
}

// MARK: - 3. 3-Level Live Speaker Identity & Voice ID Tracker (slot -> cluster -> name)

/// Maintains session-stable speaker clusters (`SPEAKER_00`, `SPEAKER_01`, ...) on top of
/// Nemotron3's 8 streaming slots, performs online WeSpeaker `.cpuOnly` consolidation with
/// co-activity veto, and runs monotonic tiered Voice ID matching (`Speaker 1` -> `Mayank ?` -> `Mayank`).
final class LiveSpeakerIdentityTracker {
    struct ClusterState: Sendable {
        let id: String              // e.g. "SPEAKER_00"
        let ordinal: Int            // 1-based for fallback "Speaker 1"
        var weightedSum: [Float]    // duration-weighted sum of unit WeSpeaker embeddings
        var totalWeightSec: Double
        var exemplars: [[Float]]    // up to 10 unit embeddings
        var cleanSpeechSeconds: Double
        var lastVoiceIDCheckSeconds: Double
        var confidentStreak: Int
        var lastConfidentCandidate: String?
        var resolvedName: String?       // confident name (e.g. "Raj")
        var tentativeName: String?      // unsure name (e.g. "Mayank ?")
        var displayLabel: String {
            if let resolvedName { return resolvedName }
            if let tentativeName { return tentativeName }
            return "Speaker \(ordinal)"
        }

        var centroid: [Float] {
            SpeakerVoiceprintStore.normalize(weightedSum)
        }
    }

    /// Pending clean speech buffer for a single Nemotron3 slot before embedding extraction.
    private struct SlotCleanBuffer {
        var samples: [Float] = []
        var totalEmbeddedSeconds: Double = 0
        var lowSimStreak: Int = 0
        var lowSimBestTarget: String?
    }

    struct IdentityUpdate: Sendable {
        /// Map from merged-away cluster ID -> surviving canonical cluster ID.
        var aliases: [String: String] = [:]
        /// Current canonical display labels (`clusterId -> label`).
        var labels: [String: String] = [:]
        /// Slots that were remapped to a different cluster (`slot -> (newClusterId, fromSeconds)`).
        var slotRemaps: [(slot: Int, clusterId: String, fromSeconds: Double)] = []
    }

    private(set) var clusters: [String: ClusterState] = [:]
    /// Union-find alias map (`droppedClusterId -> canonicalClusterId`).
    private(set) var aliases: [String: String] = [:]
    /// Current mapping from Nemotron3 slot (0..<8) -> canonical cluster ID.
    private(set) var slotToCluster: [Int: String] = [:]
    /// Total simultaneous overlap duration (seconds) where both clusters had P >= 0.50.
    private var coActivitySeconds: [String: Double] = [:]

    private var slotBuffers: [Int: SlotCleanBuffer] = [:]
    private var nextOrdinal: Int = 1

    private let enrolledProfiles: [SpeakerVoiceprintStore.Entry]
    private let sensitivity: SpeakerMatchSensitivity
    private let channel: MeetingChannel

    /// Minimum clean non-overlapping speech seconds before running a WeSpeaker embedding.
    static let minEmbedClipSeconds: Double = 1.6
    /// Maximum clean speech buffered per embedding call.
    static let maxEmbedClipSeconds: Double = 4.0
    /// Co-activity ceiling (s) above which two clusters can NEVER merge.
    static let coActivityVetoSeconds: Double = 0.50
    /// Centroid cosine threshold for merging two distinct clusters (both >= 5 s clean speech).
    static let clusterMergeCosine: Float = 0.72

    init(
        enrolledProfiles: [SpeakerVoiceprintStore.Entry],
        sensitivity: SpeakerMatchSensitivity = .balanced,
        channel: MeetingChannel = .mixed
    ) {
        self.enrolledProfiles = enrolledProfiles.filter(\.hasVoiceprint)
        self.sensitivity = sensitivity
        self.channel = channel
    }

    func canonicalClusterId(for id: String) -> String {
        var cur = id
        var guardSteps = 0
        while let parent = aliases[cur], parent != cur, guardSteps < 16 {
            cur = parent
            guardSteps += 1
        }
        return cur
    }

    /// Returns (creating if needed) the canonical cluster ID for a Nemotron3 slot.
    func clusterId(forSlot slot: Int) -> String {
        if let existing = slotToCluster[slot] {
            let canon = canonicalClusterId(for: existing)
            slotToCluster[slot] = canon
            return canon
        }
        let cid = createCluster()
        slotToCluster[slot] = cid
        return cid
    }

    /// Clears Nemotron3 slot bindings (called when Nemotron3 neural state is reset after long silence)
    /// while keeping all learned session clusters and Voice IDs intact!
    func clearSlotBindings() {
        slotToCluster.removeAll()
        slotBuffers.removeAll()
    }

    func displayLabel(forCluster id: String) -> String {
        let canon = canonicalClusterId(for: id)
        return clusters[canon]?.displayLabel ?? canon
    }

    func allDisplayLabels() -> [String: String] {
        var out: [String: String] = [:]
        for (id, cl) in clusters {
            out[id] = cl.displayLabel
        }
        return out
    }

    /// Records frame-level probabilities for co-activity veto tracking and accumulates clean
    /// non-overlapping speech spans (`P[t,s] >= 0.65`, all others `<= 0.20`, trimmed 100 ms each edge,
    /// spans `>= 0.5 s`) ready for WeSpeaker embedding extraction.
    func observeFrames(
        audio16k: [Float],
        audioStartSeconds: Double,
        probabilities: [Float],
        frameCount: Int,
        numSpeakers: Int,
        probStartSeconds: Double,
        frameDurationSeconds: Double = 0.01
    ) -> [(slot: Int, samples: [Float], spanStartSeconds: Double)] {
        guard frameCount > 0, numSpeakers > 0, probabilities.count >= frameCount * numSpeakers else {
            return []
        }

        // 1. Update co-activity matrix for simultaneous speech veto.
        var activeInFrame: [Int] = []
        activeInFrame.reserveCapacity(4)
        for f in 0..<frameCount {
            activeInFrame.removeAll(keepingCapacity: true)
            let base = f * numSpeakers
            for s in 0..<numSpeakers where probabilities[base + s] >= 0.50 {
                activeInFrame.append(s)
            }
            if activeInFrame.count >= 2 {
                for i in 0..<activeInFrame.count {
                    let ca = clusterId(forSlot: activeInFrame[i])
                    for j in (i + 1)..<activeInFrame.count {
                        let cb = clusterId(forSlot: activeInFrame[j])
                        guard ca != cb else { continue }
                        let key = ca < cb ? "\(ca)|\(cb)" : "\(cb)|\(ca)"
                        coActivitySeconds[key, default: 0] += frameDurationSeconds
                    }
                }
            }
        }

        // 2. Collect clean non-overlapping speech runs per slot.
        let edgeTrimFrames = max(1, Int(round(0.10 / frameDurationSeconds)))
        let minCleanFrames = max(1, Int(round(0.50 / frameDurationSeconds)))
        let sr = 16_000.0
        var readyToEmbed: [(slot: Int, samples: [Float], spanStartSeconds: Double)] = []

        for s in 0..<numSpeakers {
            var runStart: Int? = nil
            for f in 0...frameCount {
                var isClean = false
                if f < frameCount {
                    let base = f * numSpeakers
                    let pSelf = probabilities[base + s]
                    if pSelf >= 0.65 {
                        var maxOther: Float = 0
                        for o in 0..<numSpeakers where o != s {
                            let po = probabilities[base + o]
                            if po > maxOther { maxOther = po }
                        }
                        isClean = maxOther <= 0.20
                    }
                }
                if isClean {
                    if runStart == nil { runStart = f }
                } else if let r0 = runStart {
                    let len = f - r0
                    runStart = nil
                    guard len >= minCleanFrames + 2 * edgeTrimFrames else { continue }
                    let trimStart = r0 + edgeTrimFrames
                    let trimEnd = f - edgeTrimFrames
                    let t0 = probStartSeconds + Double(trimStart) * frameDurationSeconds
                    let t1 = probStartSeconds + Double(trimEnd) * frameDurationSeconds
                    let s0 = Int(round((t0 - audioStartSeconds) * sr))
                    let s1 = Int(round((t1 - audioStartSeconds) * sr))
                    guard s0 >= 0, s1 <= audio16k.count, s1 - s0 >= 4_000 else { continue }

                    // Ensure cluster exists for active slot.
                    let cid = clusterId(forSlot: s)
                    let clip = Array(audio16k[s0..<s1])
                    // Skip ultra-quiet spans (energy gate).
                    var rms: Float = 0
                    clip.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &rms, vDSP_Length(clip.count)) }
                    guard rms >= 0.006 else { continue }

                    var buf = slotBuffers[s] ?? SlotCleanBuffer()
                    // Stop re-embedding once this slot already has >= 60 s embedded and resolved.
                    if let cl = clusters[cid], cl.resolvedName != nil, cl.cleanSpeechSeconds >= 60.0 {
                        continue
                    }
                    buf.samples.append(contentsOf: clip)
                    let bufferedSec = Double(buf.samples.count) / sr
                    let targetSec = Self.minEmbedClipSeconds
                    if bufferedSec >= targetSec {
                        let maxN = Int(Self.maxEmbedClipSeconds * sr)
                        let emit = buf.samples.count > maxN ? Array(buf.samples.suffix(maxN)) : buf.samples
                        buf.samples.removeAll(keepingCapacity: true)
                        readyToEmbed.append((slot: s, samples: emit, spanStartSeconds: t0))
                    }
                    slotBuffers[s] = buf
                }
            }
        }
        return readyToEmbed
    }

    /// Integrates a newly extracted L2-normalized WeSpeaker embedding for `slot`, updating
    /// slot-to-cluster assignment, checking cluster merges (with co-activity veto), and
    /// running monotonic tiered Voice ID matching against enrolled profiles.
    func ingestEmbedding(
        slot: Int,
        embedding rawEmbedding: [Float],
        durationSeconds: Double,
        spanStartSeconds: Double
    ) -> IdentityUpdate {
        var update = IdentityUpdate()
        let unit = SpeakerVoiceprintStore.normalize(rawEmbedding)
        guard !unit.isEmpty, durationSeconds >= 1.0 else { return update }

        var currentCid = clusterId(forSlot: slot)
        var slotBuf = slotBuffers[slot] ?? SlotCleanBuffer()

        // Step A: Slot-to-cluster assignment / slot-reuse detection.
        if let curCluster = clusters[currentCid], !curCluster.weightedSum.isEmpty {
            let simCurrent = SpeakerVoiceprintStore.cosine(unit, curCluster.centroid)
            if simCurrent >= 0.55 {
                slotBuf.lowSimStreak = 0
                slotBuf.lowSimBestTarget = nil
            } else if simCurrent < 0.35 {
                // Find best alternative cluster.
                var bestAlt: (id: String, sim: Float)? = nil
                for (cid, cl) in clusters where cid != currentCid && !cl.weightedSum.isEmpty {
                    let s = SpeakerVoiceprintStore.cosine(unit, cl.centroid)
                    if bestAlt == nil || s > bestAlt!.sim { bestAlt = (cid, s) }
                }
                if let alt = bestAlt, alt.sim >= simCurrent + 0.10, alt.sim >= 0.52 {
                    if slotBuf.lowSimBestTarget == alt.id {
                        slotBuf.lowSimStreak += 1
                    } else {
                        slotBuf.lowSimBestTarget = alt.id
                        slotBuf.lowSimStreak = 1
                    }
                    if slotBuf.lowSimStreak >= 2 {
                        slotToCluster[slot] = alt.id
                        currentCid = alt.id
                        slotBuf.lowSimStreak = 0
                        slotBuf.lowSimBestTarget = nil
                        update.slotRemaps.append((slot: slot, clusterId: alt.id, fromSeconds: spanStartSeconds))
                    }
                } else {
                    // Matches neither current nor any existing cluster -> likely slot reuse (>8 speakers)!
                    if slotBuf.lowSimBestTarget == "__NEW__" {
                        slotBuf.lowSimStreak += 1
                    } else {
                        slotBuf.lowSimBestTarget = "__NEW__"
                        slotBuf.lowSimStreak = 1
                    }
                    if slotBuf.lowSimStreak >= 2 {
                        let newCid = createCluster()
                        slotToCluster[slot] = newCid
                        currentCid = newCid
                        slotBuf.lowSimStreak = 0
                        slotBuf.lowSimBestTarget = nil
                        update.slotRemaps.append((slot: slot, clusterId: newCid, fromSeconds: spanStartSeconds))
                    }
                }
            } else {
                slotBuf.lowSimStreak = 0
                slotBuf.lowSimBestTarget = nil
            }
        }
        slotBuf.totalEmbeddedSeconds += durationSeconds
        slotBuffers[slot] = slotBuf

        // Step B: Update cluster centroid & exemplars.
        if var cl = clusters[currentCid] {
            if cl.weightedSum.isEmpty {
                cl.weightedSum = [Float](repeating: 0, count: unit.count)
            }
            if cl.weightedSum.count == unit.count {
                let w = Float(durationSeconds)
                for i in 0..<unit.count { cl.weightedSum[i] += unit[i] * w }
                cl.totalWeightSec += durationSeconds
                cl.cleanSpeechSeconds += durationSeconds
                if cl.exemplars.count >= 10 { cl.exemplars.removeFirst() }
                cl.exemplars.append(unit)
                clusters[currentCid] = cl
            }
        }

        // Step C: Online cluster consolidation with co-activity veto.
        consolidateClusters(into: &update)

        // Step D: Tiered monotonic Voice ID matching on canonical cluster centroids.
        runVoiceIDMatching()

        update.aliases = aliases
        update.labels = allDisplayLabels()
        return update
    }

    private func consolidateClusters(into update: inout IdentityUpdate) {
        let ids = clusters.keys.sorted()
        guard ids.count >= 2 else { return }

        for i in 0..<ids.count {
            let a = ids[i]
            guard let clA = clusters[a], clA.cleanSpeechSeconds >= 5.0, !clA.weightedSum.isEmpty else { continue }
            for j in (i + 1)..<ids.count {
                let b = ids[j]
                guard let clB = clusters[b], clB.cleanSpeechSeconds >= 5.0, !clB.weightedSum.isEmpty else { continue }
                // Never merge two clusters already confidently identified as different people.
                if let na = clA.resolvedName, let nb = clB.resolvedName,
                   na.caseInsensitiveCompare(nb) != .orderedSame { continue }
                // Co-activity veto: direct proof they spoke simultaneously.
                let coKey = a < b ? "\(a)|\(b)" : "\(b)|\(a)"
                if (coActivitySeconds[coKey] ?? 0) >= Self.coActivityVetoSeconds { continue }

                let sim = SpeakerVoiceprintStore.cosine(clA.centroid, clB.centroid)
                if sim >= Self.clusterMergeCosine {
                    // Earlier ordinal survives.
                    let (keepId, dropId) = clA.ordinal <= clB.ordinal ? (a, b) : (b, a)
                    mergeCluster(dropId: dropId, into: keepId)
                    update.aliases[dropId] = keepId
                    return // One merge per step keeps state clean and deterministic.
                }
            }
        }
    }

    private func mergeCluster(dropId: String, into keepId: String) {
        guard keepId != dropId, var keep = clusters[keepId], let drop = clusters.removeValue(forKey: dropId) else {
            return
        }
        if keep.weightedSum.count == drop.weightedSum.count {
            for i in 0..<keep.weightedSum.count { keep.weightedSum[i] += drop.weightedSum[i] }
        }
        keep.totalWeightSec += drop.totalWeightSec
        keep.cleanSpeechSeconds += drop.cleanSpeechSeconds
        keep.exemplars = Array((keep.exemplars + drop.exemplars).suffix(10))
        if keep.resolvedName == nil { keep.resolvedName = drop.resolvedName }
        if keep.tentativeName == nil { keep.tentativeName = drop.tentativeName }
        clusters[keepId] = keep
        aliases[dropId] = keepId
        for (slot, cid) in slotToCluster where canonicalClusterId(for: cid) == keepId {
            slotToCluster[slot] = keepId
        }
    }

    private func runVoiceIDMatching() {
        guard !enrolledProfiles.isEmpty else { return }

        // Determine which clusters are due for a Voice ID check (at ~2 s, 5 s, 12 s, then every 15 s up to 60 s).
        var centroidsToMatch: [String: [Float]] = [:]
        var dueClusters: Set<String> = []
        for (cid, cl) in clusters {
            let c = cl.centroid
            guard !c.isEmpty else { continue }
            centroidsToMatch[cid] = c
            let s = cl.cleanSpeechSeconds
            let last = cl.lastVoiceIDCheckSeconds
            let isDue = (s >= 1.6 && last < 1.6)
                || (s >= 4.8 && last < 4.8)
                || (s >= 11.5 && last < 11.5)
                || (s < 65.0 && s - last >= 15.0)
            if isDue { dueClusters.insert(cid) }
        }
        guard !dueClusters.isEmpty else { return }

        // Account for slight codec/AGC score drop on system audio when matching mic-enrolled voiceprints.
        let effectiveSensitivity: SpeakerMatchSensitivity = (channel == .system && sensitivity == .strict)
            ? .balanced
            : sensitivity
        let detailed = SpeakerVoiceprintStore.matchDetailed(
            embeddings: centroidsToMatch,
            against: enrolledProfiles,
            sensitivity: effectiveSensitivity
        )

        for cid in dueClusters {
            guard var cl = clusters[cid] else { continue }
            cl.lastVoiceIDCheckSeconds = cl.cleanSpeechSeconds

            // Monotonic upgrades only: once confidently resolved, never downgrade automatically.
            if cl.resolvedName == nil {
                if let confName = detailed.confident[cid] {
                    if cl.cleanSpeechSeconds >= 11.5 {
                        cl.resolvedName = confName
                        cl.tentativeName = nil
                        cl.confidentStreak += 1
                    } else if cl.cleanSpeechSeconds >= 4.8 {
                        if cl.lastConfidentCandidate?.caseInsensitiveCompare(confName) == .orderedSame {
                            cl.confidentStreak += 1
                        } else {
                            cl.lastConfidentCandidate = confName
                            cl.confidentStreak = 1
                        }
                        if cl.confidentStreak >= 2 {
                            cl.resolvedName = confName
                            cl.tentativeName = nil
                        } else {
                            cl.tentativeName = "\(confName) ?"
                        }
                    } else {
                        // At ~2 s, WeSpeaker embeddings are noisier: show unsure tier ("Name ?") first!
                        cl.lastConfidentCandidate = confName
                        cl.confidentStreak = 1
                        cl.tentativeName = "\(confName) ?"
                    }
                } else if let guess = detailed.unsure[cid] {
                    cl.confidentStreak = 0
                    cl.lastConfidentCandidate = nil
                    if cl.tentativeName == nil {
                        cl.tentativeName = "\(guess.assumedName) ?"
                    }
                } else {
                    cl.confidentStreak = 0
                    cl.lastConfidentCandidate = nil
                }
            }
            clusters[cid] = cl
        }
    }

    private func createCluster() -> String {
        let ord = nextOrdinal
        nextOrdinal += 1
        let cid = String(format: "SPEAKER_%02d", ord - 1)
        clusters[cid] = ClusterState(
            id: cid,
            ordinal: ord,
            weightedSum: [],
            totalWeightSec: 0,
            exemplars: [],
            cleanSpeechSeconds: 0,
            lastVoiceIDCheckSeconds: 0,
            confidentStreak: 0,
            lastConfidentCandidate: nil,
            resolvedName: nil,
            tentativeName: nil
        )
        return cid
    }
}

// MARK: - 4. Sliding-Window Live Segment Stabilizer (Stable IDs, Zero Old-Line Flicker)

/// Converts committed + tentative attributed words into live `MeetingSegment` turns with:
/// - Monotonic stable `id`s (`live-1`, `live-2`, ...)
/// - A 15-second trailing mutable stabilization window for speaker/boundary cleanup
/// - Immutable text & boundaries for older segments
/// - Instant speaker-label / cluster-merge propagation across all segments without text flicker
final class LiveSegmentStabilizer {
    struct Delta: Codable, Sendable {
        var upserted: [MeetingSegment] = []
        var removedIds: [String] = []
    }

    let mutableWindowSeconds: Double
    let turnGapSeconds: Double
    private var nextSeq: Int = 1

    private(set) var segments: [MeetingSegment] = []
    private var tentativeSegmentIdByChannel: [MeetingChannel: String] = [:]

    init(mutableWindowSeconds: Double = 15.0, turnGapSeconds: Double = 1.6) {
        self.mutableWindowSeconds = mutableWindowSeconds
        self.turnGapSeconds = turnGapSeconds
    }

    func reset() {
        segments.removeAll()
        tentativeSegmentIdByChannel.removeAll()
        nextSeq = 1
    }

    /// Appends newly committed attributed words (merging cleanly into the trailing committed turn
    /// for the same speaker if gap <= `turnGapSeconds`), updates/clears the tentative preview turn,
    /// and returns ONLY the delta (`upserted` + `removedIds`) for lightweight IPC & UI updates.
    func apply(
        committedWords: [MeetingWord],
        tentativeWords: [MeetingWord],
        channel: MeetingChannel,
        speakerLabels: [String: String],
        aliases: [String: String],
        nowSeconds: Double
    ) -> Delta {
        var delta = Delta()
        var touchedIds: Set<String> = []

        func canonical(_ id: String) -> String {
            var cur = id
            var steps = 0
            while let next = aliases[cur], next != cur, steps < 16 {
                cur = next
                steps += 1
            }
            return cur
        }

        func labelFor(_ speakerId: String) -> String {
            if let l = speakerLabels[speakerId], !l.isEmpty { return l }
            return speakerId
        }

        // 1. Propagate any cluster aliases or Voice ID label upgrades across existing segments.
        //    Only update a segment's label when `speakerLabels` explicitly has an entry for its
        //    canonical speakerId (prevents cross-channel calls from clobbering another channel's label).
        for i in segments.indices {
            let oldId = segments[i].speakerId
            let canon = canonical(oldId)
            let newLabel = speakerLabels[canon] ?? segments[i].speakerLabel
            if segments[i].speakerId != canon || segments[i].speakerLabel != newLabel {
                segments[i].speakerId = canon
                segments[i].speakerLabel = newLabel
                touchedIds.insert(segments[i].id)
            }
        }

        // 2. Append newly committed words grouped into contiguous speaker runs.
        let sortedCommitted = committedWords.sorted { $0.start < $1.start }
        var runs: [[MeetingWord]] = []
        for rawW in sortedCommitted {
            var w = rawW
            w.speakerId = canonical(w.speakerId)
            if var lastRun = runs.last,
               let prev = lastRun.last,
               prev.speakerId == w.speakerId,
               w.start - prev.end <= turnGapSeconds
            {
                lastRun.append(w)
                runs[runs.count - 1] = lastRun
            } else {
                runs.append([w])
            }
        }

        // Remove the tentative segment for this channel before appending committed turns;
        // we'll re-add it below if tentative words remain.
        if let oldTentId = tentativeSegmentIdByChannel.removeValue(forKey: channel),
           let idx = segments.firstIndex(where: { $0.id == oldTentId })
        {
            segments.remove(at: idx)
            delta.removedIds.append(oldTentId)
        }

        for run in runs {
            guard let first = run.first, let last = run.last else { continue }
            let spkId = first.speakerId
            let lbl = labelFor(spkId)
            let runText = Self.joinWords(run)
            guard !runText.isEmpty else { continue }

            // Merge into the latest committed segment on this channel if same speaker, within
            // turnGapSeconds, and still inside the mutable stabilization window.
            if let lastIdx = segments.lastIndex(where: { !$0.isProvisional && $0.channel == channel }),
               segments[lastIdx].speakerId == spkId,
               first.start - segments[lastIdx].end <= turnGapSeconds,
               (nowSeconds - segments[lastIdx].start) <= mutableWindowSeconds,
               segments[lastIdx].words.count + run.count <= 45
            {
                segments[lastIdx].words.append(contentsOf: run)
                segments[lastIdx].end = max(segments[lastIdx].end, last.end)
                segments[lastIdx].text = Self.joinWords(segments[lastIdx].words)
                segments[lastIdx].speakerLabel = lbl
                touchedIds.insert(segments[lastIdx].id)
            } else {
                let seg = MeetingSegment(
                    id: allocateId(),
                    speakerId: spkId,
                    speakerLabel: lbl,
                    start: first.start,
                    end: last.end,
                    text: runText,
                    words: run,
                    channel: channel,
                    isOverlap: run.contains(where: \.isOverlap),
                    isProvisional: false
                )
                insertSorted(seg)
                touchedIds.insert(seg.id)
            }
        }

        // 3. Emit responsive tentative tail segment (marked isProvisional: true) if words remain.
        let cleanTent = tentativeWords.sorted { $0.start < $1.start }
        if let first = cleanTent.first, let last = cleanTent.last {
            let spkId = canonical(first.speakerId)
            let text = Self.joinWords(cleanTent)
            if !text.isEmpty {
                let tid = "live-tent-\(channel.rawValue)"
                let tentSeg = MeetingSegment(
                    id: tid,
                    speakerId: spkId,
                    speakerLabel: labelFor(spkId),
                    start: first.start,
                    end: last.end,
                    text: text,
                    words: cleanTent,
                    channel: channel,
                    isOverlap: false,
                    isProvisional: true
                )
                insertSorted(tentSeg)
                tentativeSegmentIdByChannel[channel] = tid
                touchedIds.insert(tid)
                // If we just re-inserted the same tentative ID, don't report it as removed.
                delta.removedIds.removeAll { $0 == tid }
            }
        }

        // 4. Short-turn speaker smoothing inside the mutable trailing window (no text edits for older turns).
        let mutableCutoff = nowSeconds - mutableWindowSeconds
        if segments.count >= 3 {
            var idx = 1
            while idx < segments.count - 1 {
                let cur = segments[idx]
                let prev = segments[idx - 1]
                let next = segments[idx + 1]
                if !cur.isProvisional, !prev.isProvisional, !next.isProvisional,
                   cur.channel == channel, prev.channel == channel, next.channel == channel,
                   cur.start >= mutableCutoff,
                   prev.speakerId == next.speakerId,
                   cur.speakerId != prev.speakerId,
                   (cur.end - cur.start) < 0.32,
                   cur.words.count <= 1
                {
                    segments[idx].speakerId = prev.speakerId
                    segments[idx].speakerLabel = prev.speakerLabel
                    touchedIds.insert(segments[idx].id)
                }
                idx += 1
            }
        }

        for seg in segments where touchedIds.contains(seg.id) {
            delta.upserted.append(seg)
        }
        return delta
    }

    /// Retroactively updates speaker assignments for segments within the mutable window after
    /// a Nemotron3 slot remap, keeping segment IDs and text untouched.
    func applySlotRemap(
        fromSeconds: Double,
        oldClusterId: String,
        newClusterId: String,
        newLabel: String,
        nowSeconds: Double
    ) -> Delta {
        var delta = Delta()
        let cutoff = max(fromSeconds, nowSeconds - mutableWindowSeconds)
        for i in segments.indices where segments[i].start >= cutoff && segments[i].speakerId == oldClusterId {
            segments[i].speakerId = newClusterId
            segments[i].speakerLabel = newLabel
            delta.upserted.append(segments[i])
        }
        return delta
    }

    private func allocateId() -> String {
        let id = "live-\(nextSeq)"
        nextSeq += 1
        return id
    }

    private func insertSorted(_ seg: MeetingSegment) {
        if let idx = segments.firstIndex(where: { $0.start > seg.start }) {
            segments.insert(seg, at: idx)
        } else {
            segments.append(seg)
        }
    }

    static func joinWords(_ words: [MeetingWord]) -> String {
        words.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

// MARK: - 5. End-to-End Off-ANE Live Diarized Transcription Engine

/// Runs real-time diarized transcription + Voice ID inside the isolated `yap-helper meeting-preview`
/// child process (0% ANE: Nemotron3 `.fast` on `.cpuOnly`, WeSpeaker on `.cpuOnly`, FluidMini/Pro
/// ASR on `.cpuAndGPU` or `.cpuOnly`).
/// Skips live ASR on a channel that has gone quiet. The first pass after `flushSeconds` of silence
/// commits everything said so far; until sound returns, another pass can only decode more silence.
struct LiveSilenceGate {
    /// Below this a 20 ms frame is silence. Lower than the speech thresholds on purpose, so
    /// anything that might be quiet speech is still decoded.
    static let silenceRMS: Float = 0.0035

    private(set) var flushed = false

    mutating func reset() { flushed = false }

    /// Whether to decode now that `chunk` has arrived and the audio ends in `trailingSilence` seconds of quiet.
    mutating func shouldDecode(chunk: [Float], trailingSilence: Double, flushSeconds: Double) -> Bool {
        if MeetingASRRunner.hasSpeechEnergy(chunk, thresholdRMS: Self.silenceRMS) {
            flushed = false
            return true
        }
        if flushed { return false }
        flushed = trailingSilence >= flushSeconds
        return true
    }
}

final class LiveMeetingPreviewEngine {
    struct Configuration: Sendable {
        var captureMode: MeetingCaptureMode = .dualChannel
        var localDisplayName: String = "You"
        var sensitivity: SpeakerMatchSensitivity = .balanced
        var asrComputeUnits: MLComputeUnits = .cpuAndGPU
        var enableDiarization: Bool = true
        var enableVoiceID: Bool = true
        var voiceprintsRoot: URL = MeetingStore.rootDirectory
    }

    struct ProcessReply: Codable, Sendable {
        var upserted: [MeetingSegment] = []
        var removedIds: [String] = []
        var diarizerActive: Bool = false
        var asrMs: Double = 0
        var diarizeMs: Double = 0
        var voiceIDMs: Double = 0
    }

    let config: Configuration
    private let asrManager: AsrManager
    private var diarizerStream: Nemotron3SilenceGatedStream?
    private var embedManager: OfflineDiarizerManager?
    private var identityTracker: LiveSpeakerIdentityTracker
    private let stabilizer = LiveSegmentStabilizer()

    // Per-channel rolling 16 kHz audio ring (kept bounded to last 20 s = 1.28 MB/ch).
    private var diarizedAudioRing: [Float] = []
    private var diarizedAudioStartSample: Int64 = 0
    private var micAudioRing: [Float] = []
    private var micAudioStartSample: Int64 = 0
    private let maxRingSamples: Int = 20 * 16_000

    // Rolling 10 ms Nemotron3 probability ring (kept bounded to last 25 s = 2500 * 8 floats = 80 KB).
    private var probRing: [Float] = []
    private var probStartFrame: Int = 0
    private var probOriginSeconds: Double?
    private let maxProbFrames: Int = 2_500
    private let numDiarSlots: Int = 8

    private let diarizedASRTracker = LiveASRCommitTracker()
    private let micASRTracker = LiveASRCommitTracker()
    private var diarizedSilenceGate = LiveSilenceGate()
    private var micSilenceGate = LiveSilenceGate()
    /// Words committed by ASR that are waiting for the diarizer frontier (`word.end + 0.08 s`).
    private var pendingAttributionWords: [MeetingWord] = []
    private var lastSpeechSeconds: Double = 0

    init(
        config: Configuration,
        asrManager: AsrManager,
        nemotronModels: Nemotron3Models?,
        embedManager: OfflineDiarizerManager?
    ) {
        self.config = config
        self.asrManager = asrManager
        self.embedManager = embedManager
        if let nemotronModels {
            self.diarizerStream = Nemotron3SilenceGatedStream(config: .fast, models: nemotronModels)
        }
        let profiles = config.enableVoiceID
            ? SpeakerVoiceprintStore.load(root: config.voiceprintsRoot)
            : []
        let diarChannel: MeetingChannel = config.captureMode == .dualChannel ? .system : .mic
        self.identityTracker = LiveSpeakerIdentityTracker(
            enrolledProfiles: profiles,
            sensitivity: config.sensitivity,
            channel: diarChannel
        )
    }

    /// Loads off-ANE live preview stack (ASR + Nemotron3 `.fast` `.cpuOnly` + WeSpeaker `.cpuOnly`).
    /// Never touches the Neural Engine so hold-to-talk dictation latency is completely isolated.
    static func load(config: Configuration) async throws -> LiveMeetingPreviewEngine {
        let asr = try await loadLiveASRManager(computeUnits: config.asrComputeUnits)

        var nemotronModels: Nemotron3Models? = nil
        if config.enableDiarization {
            let nCfg = Nemotron3Config.fast
            nemotronModels = try? await Nemotron3Models.loadFromHuggingFace(
                config: nCfg, computeUnits: .cpuOnly)
        }

        var embedder: OfflineDiarizerManager? = nil
        if config.enableDiarization && config.enableVoiceID {
            let mgr = OfflineDiarizerManager(config: .default)
            let cpuCfg = MLModelConfiguration()
            cpuCfg.computeUnits = .cpuOnly
            if (try? await mgr.prepareModels(configuration: cpuCfg)) != nil {
                embedder = mgr
            }
        }

        return LiveMeetingPreviewEngine(
            config: config,
            asrManager: asr,
            nemotronModels: nemotronModels,
            embedManager: embedder
        )
    }

    /// Prefers Fluid Speech Mini (253 MB, ~55 ms) if cached, falling back to Fluid Pro / Parakeet v2,
    /// strictly off-ANE (`.cpuAndGPU` or `.cpuOnly`).
    static func loadLiveASRManager(computeUnits: MLComputeUnits = .cpuAndGPU) async throws -> AsrManager {
        let candidateDir: URL?
        if ModelID.fluidMini.isCached {
            candidateDir = ModelID.fluidMiniDirectory
        } else if ModelID.fluidPro.isCached {
            candidateDir = ModelID.fluidProDirectory
        } else {
            candidateDir = nil
        }
        if let dir = candidateDir {
            let cpuCfg = MLModelConfiguration(); cpuCfg.computeUnits = .cpuOnly
            let encCfg = MLModelConfiguration(); encCfg.computeUnits = computeUnits
            let preprocessor = try MLModel(contentsOf: dir.appendingPathComponent("Preprocessor.mlmodelc"), configuration: cpuCfg)
            let encoder = try MLModel(contentsOf: dir.appendingPathComponent("Encoder.mlmodelc"), configuration: encCfg)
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
        return try await MeetingASRRunner.loadPreviewManager()
    }

    func reset() {
        diarizerStream?.reset()
        let profiles = config.enableVoiceID
            ? SpeakerVoiceprintStore.load(root: config.voiceprintsRoot)
            : []
        let diarChannel: MeetingChannel = config.captureMode == .dualChannel ? .system : .mic
        identityTracker = LiveSpeakerIdentityTracker(
            enrolledProfiles: profiles,
            sensitivity: config.sensitivity,
            channel: diarChannel
        )
        stabilizer.reset()
        diarizedAudioRing.removeAll(keepingCapacity: true)
        diarizedAudioStartSample = 0
        micAudioRing.removeAll(keepingCapacity: true)
        micAudioStartSample = 0
        probRing.removeAll(keepingCapacity: true)
        probStartFrame = 0
        probOriginSeconds = nil
        diarizedASRTracker.reset()
        micASRTracker.reset()
        diarizedSilenceGate.reset()
        micSilenceGate.reset()
        pendingAttributionWords.removeAll()
        lastSpeechSeconds = 0
    }

    /// Processes a new live audio chunk (`samples16k`, typically 1.0–2.0 s) on `.mic` or `.system`.
    /// - In `.dualChannel` mode: `.mic` skips diarization (attributed directly to `"YOU"` / `localDisplayName`
    ///   after echo-bleed suppression if `systemAudioForBleed` is provided); `.system` runs full live
    ///   Nemotron3 diarization + WeSpeaker Voice ID.
    /// - In `.singleMic` mode: `.mic` runs full live Nemotron3 diarization + WeSpeaker Voice ID.
    func ingest(
        channel: MeetingChannel,
        samples16k: [Float],
        chunkStartSeconds: Double,
        systemAudioForBleed: [Float]? = nil
    ) async -> ProcessReply {
        guard !samples16k.isEmpty else { return ProcessReply(diarizerActive: diarizerStream != nil) }
        var reply = ProcessReply(diarizerActive: diarizerStream != nil)
        let nowSec = chunkStartSeconds + Double(samples16k.count) / 16_000.0

        // Dual-channel MIC path -> "You" with zero diarization cost!
        if config.captureMode == .dualChannel && channel == .mic {
            let (normMic, _) = MeetingBleedGate.normalizeQuietMicIfNeeded(samples16k)
            var cleanedMic = normMic
            var hasLocalSpeech = MeetingASRRunner.hasSpeechEnergy(normMic, thresholdRMS: 0.010)
            if hasLocalSpeech, let sys = systemAudioForBleed, !sys.isEmpty {
                let gate = MeetingBleedGate.analyze(mic: normMic, system: sys)
                hasLocalSpeech = !gate.localSpeechRegions.isEmpty
                // Mask out echo-bleed samples outside confirmed local speech regions (+/- 100 ms pad)
                // so left-context ASR decoding never re-transcribes remote bleed as "You"!
                if hasLocalSpeech {
                    var keepMask = [Bool](repeating: false, count: cleanedMic.count)
                    for r in gate.localSpeechRegions {
                        let lo = max(0, Int(((r.startSeconds - 0.10) * 16_000.0).rounded()))
                        let hi = min(cleanedMic.count, Int(((r.endSeconds + 0.10) * 16_000.0).rounded()))
                        if lo < hi {
                            for i in lo..<hi { keepMask[i] = true }
                        }
                    }
                    for i in 0..<cleanedMic.count where !keepMask[i] { cleanedMic[i] = 0 }
                } else {
                    cleanedMic = [Float](repeating: 0, count: cleanedMic.count)
                }
            }

            appendRing(cleanedMic, to: &micAudioRing, startSample: &micAudioStartSample, chunkStartSeconds: chunkStartSeconds)
            let trailingSil = trailingSilenceSeconds(in: micAudioRing)

            let endSample = micAudioStartSample + Int64(micAudioRing.count)
            let shouldDecode = micSilenceGate.shouldDecode(
                chunk: cleanedMic, trailingSilence: trailingSil,
                flushSeconds: micASRTracker.config.finalFlushSilenceSeconds)
            if !hasLocalSpeech && trailingSil < micASRTracker.config.finalFlushSilenceSeconds {
                return reply
            }
            guard shouldDecode else {
                micASRTracker.skipSilence(to: endSample)
                return reply
            }

            let tASR = CFAbsoluteTimeGetCurrent()
            let (winStart, winEnd) = micASRTracker.decodeWindowRange(currentEndSample: endSample, utteranceFloorSample: micAudioStartSample)
            let words = await decodeWindowWords(
                ring: micAudioRing, ringStartSample: micAudioStartSample,
                winStart: winStart, winEnd: winEnd,
                channel: .mic, defaultSpeakerId: "YOU")
            reply.asrMs = (CFAbsoluteTimeGetCurrent() - tASR) * 1000.0

            let commit = micASRTracker.ingestPass(
                words: words,
                windowEndSeconds: Double(winEnd) / 16_000.0,
                trailingSilenceSeconds: trailingSil
            )
            let youLabel = config.localDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "You" : config.localDisplayName
            let delta = stabilizer.apply(
                committedWords: commit.newlyCommitted,
                tentativeWords: commit.tentative,
                channel: .mic,
                speakerLabels: ["YOU": youLabel],
                aliases: [:],
                nowSeconds: nowSec
            )
            reply.upserted = delta.upserted
            reply.removedIds = delta.removedIds
            return reply
        }

        // Diarized channel (SYSTEM in dual-channel, or MIC in room-mic mode).
        let procAudio: [Float] = (channel == .mic)
            ? MeetingBleedGate.normalizeQuietMicIfNeeded(samples16k).samples
            : samples16k

        let chunkHasEnergy = MeetingASRRunner.hasSpeechEnergy(procAudio, thresholdRMS: 0.006)
        if chunkHasEnergy {
            if lastSpeechSeconds > 0 && (chunkStartSeconds - lastSpeechSeconds) >= 300.0 {
                // > 5 min silence: safely reset Nemotron3 neural cache to prevent long-call drift
                // while preserving session clusters & Voice IDs!
                diarizerStream?.resetNeuralStatePreservingClock()
                identityTracker.clearSlotBindings()
            }
            lastSpeechSeconds = nowSec
        }

        appendRing(procAudio, to: &diarizedAudioRing, startSample: &diarizedAudioStartSample, chunkStartSeconds: chunkStartSeconds)
        let trailingSil = trailingSilenceSeconds(in: diarizedAudioRing)

        // 1. Run live silence-gated Nemotron3 `.fast` on `.cpuOnly`.
        let tDiar = CFAbsoluteTimeGetCurrent()
        if let stream = diarizerStream {
            if probOriginSeconds == nil { probOriginSeconds = chunkStartSeconds }
            let origin = probOriginSeconds ?? 0
            if let out = try? stream.appendAndProcess(procAudio), out.frameCount > 0 {
                appendProbabilities(out.probabilities, startFrame: out.startFrame, frameCount: out.frameCount)

                // Observe clean non-overlapping spans for incremental WeSpeaker Voice ID.
                let audioStartSec = Double(diarizedAudioStartSample) / 16_000.0
                let probStartSec = origin + Double(out.startFrame) * 0.01
                let readyClips = identityTracker.observeFrames(
                    audio16k: diarizedAudioRing,
                    audioStartSeconds: audioStartSec,
                    probabilities: out.probabilities,
                    frameCount: out.frameCount,
                    numSpeakers: numDiarSlots,
                    probStartSeconds: probStartSec
                )
                reply.diarizeMs = (CFAbsoluteTimeGetCurrent() - tDiar) * 1000.0

                // 2. Run incremental WeSpeaker `.cpuOnly` on newly accumulated >= 1.6 s clean spans.
                if !readyClips.isEmpty, let embedder = embedManager {
                    let tVID = CFAbsoluteTimeGetCurrent()
                    for clip in readyClips {
                        let dur = Double(clip.samples.count) / 16_000.0
                        if let embs = try? await embedder.embedSpans(
                            audioSource: ArrayAudioSampleSource(samples: clip.samples),
                            spans: [0.0..<min(dur, 4.0)]),
                           let emb = embs.first, !emb.isEmpty
                        {
                            _ = identityTracker.ingestEmbedding(
                                slot: clip.slot,
                                embedding: emb,
                                durationSeconds: dur,
                                spanStartSeconds: clip.spanStartSeconds
                            )
                        }
                    }
                    reply.voiceIDMs = (CFAbsoluteTimeGetCurrent() - tVID) * 1000.0
                }
            } else {
                reply.diarizeMs = (CFAbsoluteTimeGetCurrent() - tDiar) * 1000.0
            }
        }

        // 3. Run off-ANE TDT ASR on sliding window when speech is present (or final silence flush).
        let endSample = diarizedAudioStartSample + Int64(diarizedAudioRing.count)
        var tentativeWords: [MeetingWord] = []

        // Nothing tentative is left once the gate closes, and words still waiting for the diarizer
        // are attributed below whether or not this pass decodes.
        let shouldDecode = diarizedSilenceGate.shouldDecode(
            chunk: procAudio, trailingSilence: trailingSil,
            flushSeconds: diarizedASRTracker.config.finalFlushSilenceSeconds)
        if !shouldDecode {
            diarizedASRTracker.skipSilence(to: endSample)
        } else if chunkHasEnergy || !pendingAttributionWords.isEmpty
            || trailingSil >= diarizedASRTracker.config.finalFlushSilenceSeconds
        {
            let tASR = CFAbsoluteTimeGetCurrent()
            let (winStart, winEnd) = diarizedASRTracker.decodeWindowRange(
                currentEndSample: endSample, utteranceFloorSample: diarizedAudioStartSample)
            let decoded = await decodeWindowWords(
                ring: diarizedAudioRing, ringStartSample: diarizedAudioStartSample,
                winStart: winStart, winEnd: winEnd,
                channel: channel, defaultSpeakerId: "SPEAKER_00")
            reply.asrMs = (CFAbsoluteTimeGetCurrent() - tASR) * 1000.0

            let commit = diarizedASRTracker.ingestPass(
                words: decoded,
                windowEndSeconds: Double(winEnd) / 16_000.0,
                trailingSilenceSeconds: trailingSil
            )
            pendingAttributionWords.append(contentsOf: commit.newlyCommitted)
            tentativeWords = commit.tentative
        }

        // 4. Attribute committed words whose end <= diarizer frontier (or force-attribute if > 2.5 s old).
        let diarOrigin = probOriginSeconds ?? 0
        let diarFrontierSec = diarizerStream != nil ? diarOrigin + Double(probStartFrame + probRing.count / numDiarSlots) * 0.01 : nowSec
        var readyToAttribute: [MeetingWord] = []
        var stillPending: [MeetingWord] = []
        for w in pendingAttributionWords {
            if diarizerStream == nil || w.end + 0.08 <= diarFrontierSec || (nowSec - w.end) >= 2.5 {
                readyToAttribute.append(w)
            } else {
                stillPending.append(w)
            }
        }
        pendingAttributionWords = stillPending

        let attributedCommitted = attributeWords(readyToAttribute)
        let attributedTentative = attributeWords(tentativeWords)

        // 5. Update sliding-window stabilizer & emit incremental delta!
        let delta = stabilizer.apply(
            committedWords: attributedCommitted,
            tentativeWords: attributedTentative,
            channel: channel,
            speakerLabels: identityTracker.allDisplayLabels(),
            aliases: identityTracker.aliases,
            nowSeconds: nowSec
        )
        reply.upserted = delta.upserted
        reply.removedIds = delta.removedIds
        return reply
    }

    /// Flushes any buffered diarizer + ASR tail at end of stream (used by benchmarks & tests).
    func finishAll() async -> ProcessReply {
        var reply = ProcessReply(diarizerActive: diarizerStream != nil)
        if let stream = diarizerStream, let tail = try? stream.finish(), tail.frameCount > 0 {
            appendProbabilities(tail.probabilities, startFrame: tail.startFrame, frameCount: tail.frameCount)
        }
        let endSec = Double(diarizedAudioStartSample + Int64(diarizedAudioRing.count)) / 16_000.0
        let commit = diarizedASRTracker.ingestPass(
            words: [], windowEndSeconds: endSec, trailingSilenceSeconds: 1.0)
        pendingAttributionWords.append(contentsOf: commit.newlyCommitted)
        let attributed = attributeWords(pendingAttributionWords)
        pendingAttributionWords.removeAll()
        let ch: MeetingChannel = config.captureMode == .dualChannel ? .system : .mic
        let delta = stabilizer.apply(
            committedWords: attributed,
            tentativeWords: [],
            channel: ch,
            speakerLabels: identityTracker.allDisplayLabels(),
            aliases: identityTracker.aliases,
            nowSeconds: endSec
        )
        reply.upserted = delta.upserted
        reply.removedIds = delta.removedIds
        return reply
    }

    var currentSegments: [MeetingSegment] { stabilizer.segments }
    var diarizerStats: (chunksRun: Int, chunksSkippedSilence: Int) {
        (diarizerStream?.chunksRun ?? 0, diarizerStream?.chunksSkippedSilence ?? 0)
    }

    // MARK: - Internal Helpers

    private func attributeWords(_ words: [MeetingWord]) -> [MeetingWord] {
        guard !words.isEmpty else { return [] }
        let frameCount = probRing.count / numDiarSlots
        guard diarizerStream != nil, frameCount > 0 else { return words }

        let probStartSec = (probOriginSeconds ?? 0) + Double(probStartFrame) * 0.01
        let speakerIDs = (0..<numDiarSlots).map { identityTracker.clusterId(forSlot: $0) }
        // Build a compact SpeakerProbabilityMatrix aligned to probStartSec by shifting words relative to probStartSec.
        let shifted = words.map { w -> MeetingWord in
            var copy = w
            copy.start = max(0, w.start - probStartSec)
            copy.end = max(copy.start + 0.02, w.end - probStartSec)
            return copy
        }
        let matrix = SpeakerProbabilityMatrix(
            speakerIDs: speakerIDs,
            frameDurationSeconds: 0.01,
            probabilities: probRing
        )
        let attributed = MeetingSpeakerAttribution.attribute(words: shifted, matrix: matrix)
        return zip(words, attributed).map { orig, attr in
            var out = orig
            out.speakerId = identityTracker.canonicalClusterId(for: attr.speakerId)
            out.isOverlap = attr.isOverlap
            return out
        }
    }

    private func decodeWindowWords(
        ring: [Float],
        ringStartSample: Int64,
        winStart: Int64,
        winEnd: Int64,
        channel: MeetingChannel,
        defaultSpeakerId: String
    ) async -> [MeetingWord] {
        let lo = max(0, Int(winStart - ringStartSample))
        let hi = min(ring.count, Int(winEnd - ringStartSample))
        guard hi - lo >= 4_000 else { return [] }

        var slice = Array(ring[lo..<hi])
        let actualDuration = Double(slice.count) / 16_000.0
        if slice.count < 16_000 {
            slice.append(contentsOf: [Float](repeating: 0, count: 16_000 - slice.count))
        }
        let offsetSeconds = Double(ringStartSample + Int64(lo)) / 16_000.0

        var state = TdtDecoderState.make(decoderLayers: await asrManager.decoderLayerCount)
        guard let res = try? await asrManager.transcribe(slice, decoderState: &state) else { return [] }

        if let timings = res.tokenTimings, !timings.isEmpty {
            let wordTimings = buildWordTimings(from: timings)
            return wordTimings.compactMap { wt in
                let text = wt.word.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let s = offsetSeconds + max(0, wt.startTime)
                let e = offsetSeconds + min(actualDuration + 0.08, max(wt.startTime + 0.04, wt.endTime))
                return MeetingWord(
                    text: text, start: s, end: e,
                    confidence: res.confidence, speakerId: defaultSpeakerId, channel: channel)
            }
        }
        let toks = res.text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !toks.isEmpty else { return [] }
        let step = actualDuration / Double(toks.count)
        return toks.enumerated().map { idx, tok in
            let s = offsetSeconds + Double(idx) * step
            return MeetingWord(
                text: tok, start: s, end: s + step,
                confidence: res.confidence, speakerId: defaultSpeakerId, channel: channel)
        }
    }

    private func appendRing(_ samples: [Float], to ring: inout [Float], startSample: inout Int64, chunkStartSeconds: Double) {
        if ring.isEmpty {
            startSample = Int64((chunkStartSeconds * 16_000.0).rounded())
        }
        ring.append(contentsOf: samples)
        if ring.count > maxRingSamples {
            let drop = ring.count - maxRingSamples
            ring.removeFirst(drop)
            startSample += Int64(drop)
        }
    }

    private func appendProbabilities(_ probs: [Float], startFrame: Int, frameCount: Int) {
        if probRing.isEmpty {
            probStartFrame = startFrame
        }
        probRing.append(contentsOf: probs)
        let curFrames = probRing.count / numDiarSlots
        if curFrames > maxProbFrames {
            let dropFrames = curFrames - maxProbFrames
            probRing.removeFirst(dropFrames * numDiarSlots)
            probStartFrame += dropFrames
        }
    }

    private func trailingSilenceSeconds(in ring: [Float]) -> Double {
        let frameN = 320 // 20 ms
        guard ring.count >= frameN else { return 0 }
        var silentFrames = 0
        var idx = ring.count - frameN
        let maxCheck = min(ring.count / frameN, 60) // up to 1.2 s
        for _ in 0..<maxCheck {
            var rms: Float = 0
            ring.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress!.advanced(by: idx), 1, &rms, vDSP_Length(frameN))
            }
            if rms < 0.007 {
                silentFrames += 1
            } else {
                break
            }
            idx -= frameN
            if idx < 0 { break }
        }
        return Double(silentFrames) * 0.02
    }
}
