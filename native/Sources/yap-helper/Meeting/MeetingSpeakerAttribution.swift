import Foundation

/// A word with session-clock timing, speaker and channel (the unit every fusion stage exchanges).
typealias MeetingTimedWord = MeetingWord

/// Dense frame-level speaker probability matrix (`frameCount × speakerIDs.count`, frame-major).
struct SpeakerProbabilityMatrix: Sendable {
    let speakerIDs: [String]
    let frameDurationSeconds: Double
    /// Flattened `[frame * numSpeakers + speaker]` probabilities in `[0, 1]`.
    let probabilities: [Float]

    /// No diarizer gives an answer more often than this. Below it, dividing a time by the frame length
    /// can give a number too large to be a position.
    static let minFrameSeconds = 1e-3
    /// Two days at 10 ms, and 256 MB for all speakers together.
    static let maxFrameCount = 17_280_000
    static let maxCellCount = 64_000_000

    var numSpeakers: Int { speakerIDs.count }
    /// Whole frames only, and none when the frame length cannot place them in time.
    var numFrames: Int {
        guard numSpeakers > 0, frameDurationSeconds.isFinite, frameDurationSeconds >= Self.minFrameSeconds
        else { return 0 }
        return probabilities.count / numSpeakers
    }

    /// The frames `[startSeconds, endSeconds]` touches, whatever those are. Call only with frames.
    private func frames(from startSeconds: Double, to endSeconds: Double) -> ClosedRange<Int> {
        let last = numFrames - 1
        let lo = SafeSampleIndex.clamp(floor(startSeconds / frameDurationSeconds), limit: last)
        return lo...max(lo, SafeSampleIndex.clamp(ceil(endSeconds / frameDurationSeconds), limit: last))
    }

    /// Converts hard speaker segments (e.g. from `OfflineDiarizerManager`) into a smooth probability
    /// matrix with soft linear edge ramps so Viterbi attribution still sees boundary uncertainty.
    /// Frames are `frameDurationSeconds` long, or longer when that is under `minFrameSeconds` or would
    /// give more than `maxFrameCount` of them.
    static func fromSegments(
        _ segments: [(speakerId: String, start: Double, end: Double)],
        frameDurationSeconds: Double = 0.01,
        edgeRampSeconds: Double = 0.04
    ) -> SpeakerProbabilityMatrix {
        // A time that is not a number, or is past any recording, would size the matrix.
        let maxSeconds = 7.0 * 86_400
        let segments = segments.filter { $0.start.isFinite && $0.end.isFinite && $0.end > 0 && $0.start < maxSeconds }
            .map { (speakerId: $0.speakerId, start: max(0, $0.start), end: min($0.end, maxSeconds)) }
        var ids: [String] = []
        var idToIdx: [String: Int] = [:]
        var maxEnd = 0.0
        for seg in segments where seg.end > seg.start {
            if idToIdx[seg.speakerId] == nil {
                idToIdx[seg.speakerId] = ids.count
                ids.append(seg.speakerId)
            }
            maxEnd = max(maxEnd, seg.end)
        }
        guard !ids.isEmpty, maxEnd > 0, frameDurationSeconds.isFinite, frameDurationSeconds > 0 else {
            return SpeakerProbabilityMatrix(speakerIDs: [], frameDurationSeconds: frameDurationSeconds, probabilities: [])
        }
        let S = ids.count
        let frameLimit = max(1, min(maxFrameCount, maxCellCount / S))
        let frameDurationSeconds = max(frameDurationSeconds, minFrameSeconds, maxEnd / Double(frameLimit))
        // Every position below is checked before it becomes an `Int`.
        let numFrames = SafeSampleIndex.clamp(ceil(maxEnd / frameDurationSeconds), limit: frameLimit) + 2
        var probs = [Float](repeating: 0, count: numFrames * S)
        let rampFrames = SafeSampleIndex.clamp((edgeRampSeconds / frameDurationSeconds).rounded(), limit: numFrames)

        for seg in segments where seg.end > seg.start {
            guard let sIdx = idToIdx[seg.speakerId] else { continue }
            let lo = SafeSampleIndex.clamp(floor(seg.start / frameDurationSeconds), limit: numFrames - 1)
            let hi = SafeSampleIndex.clamp(ceil(seg.end / frameDurationSeconds), limit: numFrames - 1)
            guard hi >= lo else { continue }
            for f in lo...hi {
                probs[f * S + sIdx] = max(probs[f * S + sIdx], 0.95)
            }
            if rampFrames > 0 {
                for d in 1...rampFrames {
                    let w = Float(rampFrames - d + 1) / Float(rampFrames + 1) * 0.45
                    if lo - d >= 0 {
                        probs[(lo - d) * S + sIdx] = max(probs[(lo - d) * S + sIdx], w)
                    }
                    if hi + d < numFrames {
                        probs[(hi + d) * S + sIdx] = max(probs[(hi + d) * S + sIdx], w)
                    }
                }
            }
        }
        return SpeakerProbabilityMatrix(
            speakerIDs: ids, frameDurationSeconds: frameDurationSeconds, probabilities: probs)
    }

    /// Mean probability for each speaker over `[startSeconds, endSeconds]`.
    func meanProbabilities(start startSeconds: Double, end endSeconds: Double) -> [Float] {
        let S = numSpeakers
        guard S > 0, numFrames > 0 else { return [] }
        let range = frames(from: startSeconds, to: endSeconds)
        var sums = [Float](repeating: 0, count: S)
        let count = Float(range.count)
        for f in range {
            let base = f * S
            for s in 0..<S {
                sums[s] += probabilities[base + s]
            }
        }
        for s in 0..<S { sums[s] /= count }
        return sums
    }

    /// Peak probability for each speaker over `[startSeconds, endSeconds]`.
    func peakProbabilities(start startSeconds: Double, end endSeconds: Double) -> [Float] {
        let S = numSpeakers
        guard S > 0, numFrames > 0 else { return [] }
        let range = frames(from: startSeconds, to: endSeconds)
        var peaks = [Float](repeating: 0, count: S)
        for f in range {
            let base = f * S
            for s in 0..<S {
                let p = probabilities[base + s]
                if p > peaks[s] { peaks[s] = p }
            }
        }
        return peaks
    }
}

/// Pure, deterministic word-to-speaker attribution and dual-channel transcript fusion engine.
///
/// Uses Viterbi sequence decoding over ASR word timestamps and diarizer frame probabilities:
/// - Smooths jittery boundary transitions inside continuous clauses (high switch penalty when gap < 150 ms)
/// - Encourages clean speaker transitions across pauses (> 250 ms) and sentence boundaries
/// - Preserves short conversational backchannels (English & Hinglish: "yeah", "right", "haan", "accha", ...)
/// - Detects and flags overlapping speech regions
/// - Fuses dual-channel ("You" mic + remote system audio) streams with echo-bleed lexical deduplication
enum MeetingSpeakerAttribution {
    struct Config: Sendable {
        /// Padding added around each word's `[start, end]` when pooling frame probabilities.
        var wordPaddingSeconds: Double = 0.04
        /// High penalty for switching speakers mid-clause (`gap < shortGapSeconds` without terminal punctuation).
        var midClauseSwitchPenalty: Double = 1.65
        /// Moderate penalty for switching speakers at a brief pause (`shortGapSeconds..<pauseGapSeconds`).
        var briefGapSwitchPenalty: Double = 0.70
        /// Low penalty for switching speakers across a real pause (`>= pauseGapSeconds`) or sentence end.
        var pauseSwitchPenalty: Double = 0.18
        /// Near-zero penalty for switching to/from a short backchannel word when another speaker peaks.
        var backchannelSwitchPenalty: Double = 0.04
        /// Thresholds for gap classification (seconds).
        var shortGapSeconds: Double = 0.15
        var pauseGapSeconds: Double = 0.25
        /// Max word duration to qualify as a short backchannel.
        var maxBackchannelDuration: Double = 0.65
        /// Minimum peak probability for a different speaker to claim a backchannel word.
        var backchannelPeakThreshold: Float = 0.42
        /// Minimum probability for two speakers simultaneously to flag a word as overlapping speech.
        var overlapThreshold: Float = 0.45
        /// If a word falls in complete diarizer silence (`max prob < minEvidence`), search nearby up to this far.
        var silenceFallbackWindowSeconds: Double = 0.80
        /// Minimum probability to count as valid acoustic speaker evidence.
        var minEvidence: Float = 0.12
        /// Maximum pause between consecutive same-speaker words before starting a new visual turn segment.
        var maxSameSpeakerPauseSeconds: Double = 2.0

        static let `default` = Config()
    }

    /// Common short conversational backchannels in English and Hindi/Hinglish (Latin + Devanagari).
    static let backchannelWords: Set<String> = [
        "yeah", "yep", "yes", "yup", "right", "okay", "ok", "sure", "true", "exactly",
        "uh-huh", "uhhuh", "mm-hmm", "mmhmm", "mhm", "hmm", "hm", "aha", "oh", "wow",
        "nice", "cool", "gotcha", "totally", "agreed", "fair", "alright", "fine",
        "haan", "han", "ha", "ji", "accha", "achha", "achcha", "theek", "thik", "sahi",
        "bilkul", "arre", "arey", "acha", "okays", "hmm",
        "हाँ", "हां", "जी", "अच्छा", "ठीक", "सही", "बिल्कुल",
    ]

    static func isBackchannel(_ word: MeetingWord, config: Config = .default) -> Bool {
        let dur = word.end - word.start
        guard dur <= config.maxBackchannelDuration else { return false }
        let normalized = normalizeToken(word.text)
        return backchannelWords.contains(normalized)
    }

    static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        return last == "." || last == "?" || last == "!" || last == "।" || last == "…"
    }

    static func normalizeToken(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
            .lowercased()
    }

    /// Attributes each word in `words` to a speaker in `matrix` using Viterbi decoding.
    static func attribute(
        words: [MeetingWord],
        matrix: SpeakerProbabilityMatrix,
        config: Config = .default
    ) -> [MeetingWord] {
        guard !words.isEmpty else { return [] }
        let S = matrix.numSpeakers
        guard S > 0, matrix.numFrames > 0 else { return words }

        let N = words.count
        var emissions = [[Double]](repeating: [Double](repeating: 0, count: S), count: N)
        var activeSpeakers = [[Int]](repeating: [], count: N)
        var backchannelFlags = [Bool](repeating: false, count: N)

        for i in 0..<N {
            let w = words[i]
            let wStart = max(0, w.start - config.wordPaddingSeconds)
            let wEnd = max(wStart + 0.02, w.end + config.wordPaddingSeconds)
            var meanP = matrix.meanProbabilities(start: wStart, end: wEnd)
            let peakP = matrix.peakProbabilities(start: wStart, end: wEnd)

            // Detect simultaneous active speakers for overlap reporting.
            activeSpeakers[i] = meanP.indices.filter { meanP[$0] >= config.overlapThreshold }

            let isBC = isBackchannel(w, config: config)
            backchannelFlags[i] = isBC

            // If word sits in a diarizer gap, widen search window before defaulting to uniform evidence.
            let maxMean = meanP.max() ?? 0
            if maxMean < config.minEvidence {
                let wider = matrix.meanProbabilities(
                    start: max(0, w.start - config.silenceFallbackWindowSeconds),
                    end: w.end + config.silenceFallbackWindowSeconds)
                if (wider.max() ?? 0) >= config.minEvidence {
                    meanP = wider
                }
            }

            // For short backchannels, blend peak probability strongly so brief interjections aren't drowned out.
            for s in 0..<S {
                let score: Float
                if isBC && peakP[s] >= config.backchannelPeakThreshold {
                    score = max(meanP[s], 0.45 * meanP[s] + 0.55 * peakP[s])
                } else {
                    score = meanP[s]
                }
                emissions[i][s] = log(Double(max(score, 1e-3)))
            }
        }

        // Viterbi DP: dp[i][s] = max log-likelihood ending at word i with speaker s.
        var dp = [[Double]](repeating: [Double](repeating: -.infinity, count: S), count: N)
        var back = [[Int]](repeating: [Int](repeating: 0, count: S), count: N)

        for s in 0..<S {
            dp[0][s] = emissions[0][s]
        }

        if N > 1 {
            for i in 1..<N {
                let prev = words[i - 1]
                let curr = words[i]
                let gap = max(0, curr.start - prev.end)
                let sentenceBreak = endsSentence(prev.text)
                let isBCTransition = backchannelFlags[i] || backchannelFlags[i - 1]

                let switchPenalty: Double
                if isBCTransition {
                    switchPenalty = config.backchannelSwitchPenalty
                } else if sentenceBreak || gap >= config.pauseGapSeconds {
                    switchPenalty = config.pauseSwitchPenalty
                } else if gap >= config.shortGapSeconds {
                    switchPenalty = config.briefGapSwitchPenalty
                } else {
                    switchPenalty = config.midClauseSwitchPenalty
                }

                for s in 0..<S {
                    var bestScore = -Double.infinity
                    var bestPrev = 0
                    for p in 0..<S {
                        let score = dp[i - 1][p] - (p == s ? 0.0 : switchPenalty) + emissions[i][s]
                        if score > bestScore {
                            bestScore = score
                            bestPrev = p
                        }
                    }
                    dp[i][s] = bestScore
                    back[i][s] = bestPrev
                }
            }
        }

        // Backtrack optimal speaker sequence.
        var assigned = [Int](repeating: 0, count: N)
        var bestFinal = 0
        var bestFinalScore = dp[N - 1][0]
        for s in 1..<S {
            if dp[N - 1][s] > bestFinalScore {
                bestFinalScore = dp[N - 1][s]
                bestFinal = s
            }
        }
        assigned[N - 1] = bestFinal
        if N > 1 {
            for i in stride(from: N - 2, through: 0, by: -1) {
                assigned[i] = back[i + 1][assigned[i + 1]]
            }
        }

        var result = words
        for i in 0..<N {
            result[i].speakerId = matrix.speakerIDs[assigned[i]]
            result[i].clearOverlap()
            if activeSpeakers[i].count >= 2 {
                result[i].markOverlap(with: activeSpeakers[i].map { matrix.speakerIDs[$0] })
            }
        }
        return result
    }

    /// Fuses local microphone ("You") words and remote system-audio words chronologically,
    /// filtering out any residual speaker bleed that slipped past the acoustic gate by checking
    /// for near-simultaneous matching words on the system channel.
    static func fuseDualChannel(
        micWords: [MeetingWord],
        remoteWords: [MeetingWord],
        echoWindowSeconds: Double = 0.45
    ) -> [MeetingWord] {
        guard !micWords.isEmpty else { return remoteWords }
        guard !remoteWords.isEmpty else { return micWords }

        // Index normalized remote words by time for fast residual-bleed suppression.
        var keptMic: [MeetingWord] = []
        keptMic.reserveCapacity(micWords.count)
        for mw in micWords {
            let normM = normalizeToken(mw.text)
            var isResidualEcho = false
            if !normM.isEmpty {
                // Only treat a mic word as residual echo if it appears on system audio slightly BEFORE
                // (or simultaneous with) the mic word AND is part of a multi-word match or exact non-backchannel match.
                for rw in remoteWords {
                    let dt = mw.start - rw.start
                    if dt < -0.10 { break }
                    if dt <= echoWindowSeconds && normalizeToken(rw.text) == normM {
                        // Do not suppress genuine short backchannels ("yeah", "right", "haan").
                        if !isBackchannel(mw) {
                            isResidualEcho = true
                            break
                        }
                    }
                }
            }
            if !isResidualEcho {
                keptMic.append(mw)
            }
        }

        // Flag cross-channel overlaps (user speaking simultaneously with a remote participant).
        var fused = keptMic + remoteWords
        fused.sort { a, b in
            if abs(a.start - b.start) > 1e-4 { return a.start < b.start }
            if a.channel != b.channel { return a.channel == .system }
            return a.end < b.end
        }

        for i in 0..<fused.count {
            let wi = fused[i]
            for j in (i + 1)..<fused.count {
                let wj = fused[j]
                if wj.start >= wi.end { break }
                if wi.speakerId != wj.speakerId {
                    fused[i].markOverlap(with: [fused[j].speakerId])
                    fused[j].markOverlap(with: [fused[i].speakerId])
                }
            }
        }
        return fused
    }

    /// One transcribed capture track for N-way fusion (`fuseMultiChannel`).
    struct FusionTrack: Sendable {
        var trackId: String
        var speakerId: String
        var words: [MeetingTimedWord]
        /// Mean voice-band SNR (dB) of the track's owned speech: higher-SNR tracks win echo ties.
        var meanSNR: Float
    }

    /// Fuses words from N room mics (+ system audio) into one chronological transcript.
    ///
    /// - Echo dedup: a word on a lower-SNR track is dropped only when it belongs to a **run of
    ///   ≥ `minEchoRun` consecutive normalized tokens** that also appears, in order and each within
    ///   `±echoWindowSeconds`, on a higher-SNR track. A single coinciding token ("yeah", "right") is
    ///   real overlapping speech far more often than bleed, so it is kept.
    /// - Overlap: words from distinct speakers that overlap in time get `isOverlap = true`.
    static func fuseMultiChannel(
        tracks: [(trackId: String, speakerId: String, words: [MeetingTimedWord], meanSNR: Float)],
        echoWindowSeconds: Double = 0.35,
        minEchoRun: Int = 2
    ) -> [MeetingTimedWord] {
        fuseMultiChannel(
            tracks: tracks.map { FusionTrack(trackId: $0.trackId, speakerId: $0.speakerId, words: $0.words, meanSNR: $0.meanSNR) },
            echoWindowSeconds: echoWindowSeconds, minEchoRun: minEchoRun)
    }

    static func fuseMultiChannel(
        tracks: [FusionTrack],
        echoWindowSeconds: Double = 0.35,
        minEchoRun: Int = 2
    ) -> [MeetingTimedWord] {
        let run = max(2, minEchoRun)
        // Highest SNR first (stable on trackId so the result never depends on input order).
        let ordered = tracks.map { t -> FusionTrack in
            var c = t
            c.words.sort { $0.start < $1.start }
            return c
        }.sorted {
            if $0.meanSNR != $1.meanSNR { return $0.meanSNR > $1.meanSNR }
            return $0.trackId < $1.trackId
        }
        let tokens = ordered.map { $0.words.map { normalizeToken($0.text) } }
        var keep = ordered.map { [Bool](repeating: true, count: $0.words.count) }

        // Step 1: Same-speaker cross-track deduplication.
        // A single person cannot speak two different transcripts at the same instant across two mics.
        // Whenever two tracks emit words attributed to the same `speakerId` at overlapping times,
        // the track owned by that speaker (or, failing that, the higher-SNR track) wins unconditionally,
        // preventing garbled word-by-word interleaving when far-field bleed mishears a word differently.
        func trackPriority(index: Int, forSpeaker speakerId: String) -> (Int, Float) {
            let t = ordered[index]
            let owns = (t.speakerId == speakerId) ? 1 : 0
            return (owns, t.meanSNR)
        }
        for a in ordered.indices {
            let aw = ordered[a].words
            guard !aw.isEmpty else { continue }
            for b in ordered.indices where b != a {
                let bw = ordered[b].words
                guard !bw.isEmpty else { continue }
                var j0 = 0
                for i in aw.indices where keep[a][i] {
                    let w = aw[i]
                    let pa = trackPriority(index: a, forSpeaker: w.speakerId)
                    let pb = trackPriority(index: b, forSpeaker: w.speakerId)
                    // Only let `b` suppress `a` if `b` strictly outranks `a` for this speaker (tie-break by index).
                    let bWins = (pb.0 != pa.0) ? (pb.0 > pa.0) : (pb.1 != pa.1 ? pb.1 > pa.1 : b < a)
                    guard bWins else { continue }
                    let winStart = w.start - echoWindowSeconds
                    let winEnd = w.end + echoWindowSeconds
                    while j0 < bw.count, bw[j0].end < winStart { j0 += 1 }
                    var j = j0
                    while j < bw.count, bw[j].start <= winEnd {
                        if bw[j].speakerId == w.speakerId {
                            keep[a][i] = false
                            break
                        }
                        j += 1
                    }
                }
            }
        }

        // Step 2: Cross-speaker lexical echo deduplication.
        for lo in ordered.indices {
            let lw = ordered[lo].words
            let lt = tokens[lo]
            guard lw.count >= run else { continue }
            for hi in 0..<lo {
                let hw = ordered[hi].words
                let ht = tokens[hi]
                guard hw.count >= run else { continue }
                var j0 = 0
                for i in lw.indices where keep[lo][i] && !lt[i].isEmpty {
                    // Advance the window start on the (sorted) reference track.
                    while j0 < hw.count, hw[j0].start < lw[i].start - echoWindowSeconds { j0 += 1 }
                    var j = j0
                    while j < hw.count, hw[j].start <= lw[i].start + echoWindowSeconds {
                        if keep[hi][j], ht[j] == lt[i] {
                            var k = 0
                            while i + k < lw.count, j + k < hw.count,
                                  keep[lo][i + k], keep[hi][j + k],
                                  !lt[i + k].isEmpty, lt[i + k] == ht[j + k],
                                  abs(lw[i + k].start - hw[j + k].start) <= echoWindowSeconds
                            {
                                k += 1
                            }
                            if k >= run {
                                for m in 0..<k { keep[lo][i + m] = false }
                            }
                        }
                        j += 1
                    }
                }
            }
        }

        var fused: [MeetingTimedWord] = []
        for t in ordered.indices {
            for (i, w) in ordered[t].words.enumerated() where keep[t][i] {
                var copy = w
                copy.clearOverlap()
                fused.append(copy)
            }
        }
        fused.sort { a, b in
            if abs(a.start - b.start) > 1e-4 { return a.start < b.start }
            if a.speakerId != b.speakerId { return a.speakerId < b.speakerId }
            return a.end < b.end
        }
        for i in fused.indices {
            var j = i + 1
            while j < fused.count, fused[j].start < fused[i].end {
                if fused[i].speakerId != fused[j].speakerId {
                    fused[i].markOverlap(with: [fused[j].speakerId])
                    fused[j].markOverlap(with: [fused[i].speakerId])
                }
                j += 1
            }
        }
        return fused
    }

    /// Groups speaker-attributed words into clean chronological turn segments and computes speaker stats.
    static func buildSegmentsAndSpeakers(
        from words: [MeetingWord],
        speakerLabels: [String: String] = [:],
        speakerEmbeddings: [String: [Float]] = [:],
        youSpeakerId: String? = "YOU",
        config: Config = .default
    ) -> (segments: [MeetingSegment], speakers: [MeetingSpeaker]) {
        guard !words.isEmpty else { return ([], []) }

        // Assign friendly sequential display names ("Speaker 1", "Speaker 2", ...) ordered by first appearance.
        var canonicalOrder: [String] = []
        var seen: Set<String> = []
        for w in words {
            if seen.insert(w.speakerId).inserted {
                canonicalOrder.append(w.speakerId)
            }
        }

        var labelMap: [String: String] = [:]
        var remoteIndex = 1
        for spk in canonicalOrder {
            if let custom = speakerLabels[spk], !custom.isEmpty {
                labelMap[spk] = custom
            } else if let youId = youSpeakerId, spk == youId {
                labelMap[spk] = "You"
            } else {
                labelMap[spk] = "Speaker \(remoteIndex)"
                remoteIndex += 1
            }
        }

        // Group words per speaker first so simultaneous overlapping speech keeps each person's
        // complete sentence intact instead of shattering two speakers into alternating 1-word fragments.
        // A speaker's turn still splits cleanly on pauses > maxSameSpeakerPauseSeconds, OR whenever
        // they pause (>= 0.35 s) and another speaker takes the floor inside that gap.
        let sortedWords = words.sorted { a, b in
            if abs(a.start - b.start) > 1e-4 { return a.start < b.start }
            if a.speakerId != b.speakerId { return a.speakerId < b.speakerId }
            return a.end < b.end
        }
        var wordsBySpeaker: [String: [MeetingWord]] = [:]
        for w in sortedWords {
            wordsBySpeaker[w.speakerId, default: []].append(w)
        }

        func otherSpeakerSpokeInGap(speakerId: String, gapStart: Double, gapEnd: Double) -> Bool {
            guard gapEnd - gapStart >= 0.35 else { return false }
            let lo = gapStart - 0.05
            let hi = gapEnd + 0.05
            for w in sortedWords {
                if w.start > hi { break }
                if w.speakerId != speakerId && w.start >= lo && w.end <= hi {
                    return true
                }
            }
            return false
        }

        var segments: [MeetingSegment] = []

        func appendSegment(from turnWords: [MeetingWord]) {
            guard let first = turnWords.first, let last = turnWords.last else { return }
            let text = joinWords(turnWords.map(\.text))
            guard !text.isEmpty else { return }
            let hasOverlap = turnWords.contains(where: \.isOverlap)
            segments.append(MeetingSegment(
                speakerId: first.speakerId,
                speakerLabel: labelMap[first.speakerId] ?? first.speakerId,
                start: first.start,
                end: max(first.start, last.end),
                text: text,
                words: turnWords,
                channel: first.channel,
                isOverlap: hasOverlap,
                isProvisional: false
            ))
        }

        for spk in canonicalOrder {
            guard let spkWords = wordsBySpeaker[spk], !spkWords.isEmpty else { continue }
            var currentWords: [MeetingWord] = []
            for word in spkWords {
                if let prev = currentWords.last {
                    let gap = word.start - prev.end
                    let longPause = gap > config.maxSameSpeakerPauseSeconds
                    let floorYielded = otherSpeakerSpokeInGap(speakerId: spk, gapStart: prev.end, gapEnd: word.start)
                    let overlapBoundary = prev.isOverlap != word.isOverlap
                        && (endsSentence(prev.text) || gap >= 0.25)
                    if longPause || floorYielded || overlapBoundary {
                        appendSegment(from: currentWords)
                        currentWords.removeAll(keepingCapacity: true)
                    }
                }
                currentWords.append(word)
            }
            appendSegment(from: currentWords)
        }

        segments.sort { a, b in
            if abs(a.start - b.start) > 1e-4 { return a.start < b.start }
            if abs(a.end - b.end) > 1e-4 { return a.end < b.end }
            return a.speakerId < b.speakerId
        }

        // Mark segments that meaningfully overlap a different speaker's segment.
        for i in segments.indices {
            var j = i + 1
            while j < segments.count, segments[j].start < segments[i].end - 0.08 {
                if segments[i].speakerId != segments[j].speakerId {
                    segments[i].isOverlap = true
                    segments[j].isOverlap = true
                }
                j += 1
            }
        }

        // Aggregate per-speaker stats.
        var stats: [String: (seconds: Double, turns: Int, words: Int)] = [:]
        for seg in segments {
            var entry = stats[seg.speakerId] ?? (0, 0, 0)
            entry.seconds += max(0.01, seg.end - seg.start)
            entry.turns += 1
            entry.words += seg.words.count
            stats[seg.speakerId] = entry
        }

        let speakers = canonicalOrder.map { spk in
            let s = stats[spk] ?? (0, 0, 0)
            return MeetingSpeaker(
                id: spk,
                displayName: labelMap[spk] ?? spk,
                isYou: youSpeakerId != nil && spk == youSpeakerId,
                totalSpeakingSeconds: (s.seconds * 100).rounded() / 100,
                turnCount: s.turns,
                wordCount: s.words,
                embedding: speakerEmbeddings[spk]
            )
        }

        return (segments, speakers)
    }

    /// Joins words cleanly without adding spaces before attached punctuation.
    static func joinWords(_ tokens: [String]) -> String {
        var out = ""
        for raw in tokens {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            if out.isEmpty {
                out = t
            } else if t.count == 1, ",.!?;:)]}।".contains(t) {
                out += t
            } else {
                out += " " + t
            }
        }
        return out
    }
}
