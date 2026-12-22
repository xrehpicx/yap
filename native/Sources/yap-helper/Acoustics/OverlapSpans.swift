import Accelerate
import Foundation

// MARK: - Who said it, honestly

/// Who a word or turn belongs to. Words keep a best-guess `speakerId` for display; anything that
/// puts words in someone's mouth (a quote, a promise) should ask here instead.
enum SpeakerAttribution: Equatable, Sendable {
    case single(String)
    /// More than one person was talking. Sorted, and may name only one when the other voice was
    /// heard but not identified.
    case overlapped([String])
}

/// A stretch where people talked over each other.
struct OverlapSpan: Equatable, Sendable {
    var start: Double
    var end: Double
    var speakerIds: [String]
    var durationSeconds: Double { max(0, end - start) }
}

extension MeetingWord {
    var attribution: SpeakerAttribution {
        isOverlap ? .overlapped(Set([speakerId] + (overlapWith ?? [])).sorted()) : .single(speakerId)
    }

    /// True when one person said this and nobody else was talking.
    var isSafeForAttribution: Bool { !isOverlap }

    mutating func markOverlap(with others: some Sequence<String>) {
        isOverlap = true
        let ids = Set(overlapWith ?? []).union(others).subtracting([speakerId])
        overlapWith = ids.isEmpty ? nil : ids.sorted()
    }

    mutating func clearOverlap() {
        isOverlap = false
        overlapWith = nil
    }

    /// Follows a speaker relabel. Two halves of one voice merged together are no longer two people.
    mutating func relabelOverlap(_ map: (String) -> String) {
        guard let others = overlapWith else { return }
        let ids = Set(others.map(map)).subtracting([speakerId])
        overlapWith = ids.isEmpty ? nil : ids.sorted()
        if ids.isEmpty { isOverlap = false }
    }
}

extension MeetingSegment {
    var attribution: SpeakerAttribution {
        guard isOverlap || words.contains(where: \.isOverlap) else { return .single(speakerId) }
        return .overlapped(Set(words.flatMap { $0.overlapWith ?? [] } + [speakerId]).sorted())
    }

    /// True when the whole turn is one person with nobody talking over any of it.
    var isSafeForAttribution: Bool { !isOverlap && words.allSatisfy(\.isSafeForAttribution) }

    /// This turn without the sentences marked in `unsafe` (one flag per word). What is left on
    /// either side becomes turns of its own; an untouched turn comes back as it was.
    fileprivate func droppingWords(_ unsafe: [Bool]) -> [MeetingSegment] {
        var runs: [[MeetingWord]] = [[]]
        for (word, drop) in zip(words, unsafe) {
            if !drop {
                runs[runs.count - 1].append(word)
            } else if !runs[runs.count - 1].isEmpty {
                runs.append([])
            }
        }
        runs.removeAll(where: \.isEmpty)
        if runs.count == 1, runs[0].count == words.count {
            var whole = self
            whole.isOverlap = false
            return [whole]
        }
        return runs.enumerated().map { index, run in
            var part = self
            part.id = index == 0 ? id : "\(id)#\(index + 1)"
            part.words = run
            part.start = run[0].start
            part.end = max(run[0].start, run[run.count - 1].end)
            part.text = MeetingSpeakerAttribution.joinWords(run.map(\.text))
            part.isOverlap = false
            return part
        }
    }
}

extension MeetingTranscriptDocument {
    /// Every stretch where two people talked at once: words the diarizer or the two channels
    /// marked, and turns by different people that share time. Worked out from the turns each time,
    /// so it cannot go stale when speakers are renamed or merged.
    var overlapSpans: [OverlapSpan] {
        struct Piece { var start: Double; var end: Double; var id: String }
        var raw: [(start: Double, end: Double, ids: Set<String>)] = []
        var pieces: [Piece] = []
        for seg in segments where !seg.isPeerMuted {
            if seg.words.isEmpty {
                pieces.append(Piece(start: seg.start, end: seg.end, id: seg.speakerId))
                if seg.isOverlap { raw.append((seg.start, seg.end, [seg.speakerId])) }
            }
            for w in seg.words {
                pieces.append(Piece(start: w.start, end: w.end, id: w.speakerId))
                if case .overlapped(let ids) = w.attribution { raw.append((w.start, w.end, Set(ids))) }
            }
        }
        pieces.sort { $0.start < $1.start }
        var active: [Piece] = []
        for p in pieces {
            active.removeAll { $0.end <= p.start }
            for a in active where a.id != p.id {
                let end = min(a.end, p.end)
                // Neighbouring words often touch by a few hundredths.
                if end - p.start > 0.08 { raw.append((p.start, end, [a.id, p.id])) }
            }
            active.append(p)
        }
        raw.sort { $0.start < $1.start }
        var merged: [(start: Double, end: Double, ids: Set<String>)] = []
        for r in raw {
            if let last = merged.last, r.start <= last.end + 0.15 {
                merged[merged.count - 1] = (last.start, max(last.end, r.end), last.ids.union(r.ids))
            } else {
                merged.append(r)
            }
        }
        return merged.map { OverlapSpan(start: $0.start, end: $0.end, speakerIds: $0.ids.sorted()) }
    }

    /// This transcript with everything said during cross-talk taken out, for anything that quotes
    /// people or holds them to what they said. For reading only: never save the result.
    ///
    /// Whole sentences go, not single words. With its overlapped start cut off, "I don't think I'll
    /// send it" reads as a promise to send it. A sentence that runs on into the same person's next
    /// turn goes from both. A turn without word timings goes if any of it overlapped.
    func excludingOverlappedSpans() -> MeetingTranscriptDocument {
        let spans = overlapSpans
        guard !spans.isEmpty else { return self }

        // First span that could still touch a moment, by binary search: long meetings have many.
        func overlaps(_ start: Double, _ end: Double) -> Bool {
            var lo = 0, hi = spans.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if spans[mid].end <= start { lo = mid + 1 } else { hi = mid }
            }
            return lo < spans.count && min(end, spans[lo].end) - max(start, spans[lo].start) > 0.02
        }

        var unsafe = segments.map { [Bool](repeating: false, count: $0.words.count) }
        var places: [String: [(seg: Int, word: Int)]] = [:]
        for s in segments.indices {
            for w in segments[s].words.indices { places[segments[s].speakerId, default: []].append((s, w)) }
        }
        for list in places.values {
            let ordered = list.sorted { segments[$0.seg].words[$0.word].start < segments[$1.seg].words[$1.word].start }
            var sentence: [(seg: Int, word: Int)] = []
            func close() {
                if sentence.contains(where: {
                    let w = segments[$0.seg].words[$0.word]
                    return w.isOverlap || overlaps(w.start, w.end)
                }) {
                    for p in sentence { unsafe[p.seg][p.word] = true }
                }
                sentence.removeAll(keepingCapacity: true)
            }
            for p in ordered {
                let word = segments[p.seg].words[p.word]
                if let last = sentence.last, word.start - segments[last.seg].words[last.word].end > 2 { close() }
                sentence.append(p)
                if MeetingSpeakerAttribution.endsSentence(word.text) { close() }
            }
            close()
        }

        var out = self
        out.segments = segments.indices.flatMap { i -> [MeetingSegment] in
            let seg = segments[i]
            if seg.isPeerMuted { return [seg] }
            if seg.words.isEmpty { return seg.isOverlap || overlaps(seg.start, seg.end) ? [] : [seg] }
            return seg.droppingWords(unsafe[i])
        }
        return out
    }
}

// MARK: - Two voices in one microphone

/// Settles the words the diarizer was unsure about: it heard a second speaker, but not strongly
/// enough to say so. If the audio itself carries two different pitches at once, they overlapped.
///
/// Sound alone never marks an overlap. Music, a fan or an echo can carry a second pitch too, so
/// the diarizer must have suspected a second person first.
enum DoubleTalkDetector {
    static let sampleRate = 16_000.0
    /// A second speaker's mean probability from here up to `Config.overlapThreshold` is a maybe.
    static let maybeFrom: Float = 0.22
    /// Share of voiced frames that must carry a second pitch.
    static let minTwoPitchShare: Float = 0.4

    static func refine(
        _ words: [MeetingWord], matrix: SpeakerProbabilityMatrix, audio: [Float],
        config: MeetingSpeakerAttribution.Config = .default
    ) -> [MeetingWord] {
        guard matrix.numSpeakers >= 2, !audio.isEmpty else { return words }
        var out = words
        for i in out.indices where !out[i].isOverlap {
            let lo = max(0, out[i].start - config.wordPaddingSeconds)
            let p = matrix.meanProbabilities(start: lo, end: out[i].end + config.wordPaddingSeconds)
            let others = matrix.speakerIDs.indices.filter {
                matrix.speakerIDs[$0] != out[i].speakerId && p[$0] >= maybeFrom
            }
            guard !others.isEmpty, (p.max() ?? 0) >= config.overlapThreshold else { continue }
            let s0 = min(audio.count, Int(lo * sampleRate))
            let s1 = min(audio.count, Int((out[i].end + config.wordPaddingSeconds) * sampleRate))
            guard s1 > s0, twoPitchShare(Array(audio[s0..<s1])) >= minTwoPitchShare else { continue }
            out[i].markOverlap(with: others.map { matrix.speakerIDs[$0] })
        }
        return out
    }

    private static let frame = 1024
    private static let hop = 512
    // 80...400 Hz.
    private static let minLag = 40
    private static let maxLag = 200

    /// Of the voiced frames in `samples`, the share that still have a clear, unrelated pitch once
    /// the strongest one is cancelled.
    static func twoPitchShare(_ samples: [Float]) -> Float {
        let need = frame + maxLag
        guard samples.count >= need else { return 0 }
        var voiced = 0
        var two = 0
        var offset = 0
        while offset + need <= samples.count {
            let x = Array(samples[offset..<(offset + need)])
            offset += hop
            guard let first = bestLag(x), first.score >= 0.45 else { continue }
            voiced += 1
            var rest = [Float](repeating: 0, count: x.count - first.lag)
            for n in rest.indices { rest[n] = x[n + first.lag] - x[n] }
            guard energy(rest) / Float(rest.count) > 0.2 * energy(x) / Float(x.count),
                  let second = bestLag(rest), second.score >= 0.5,
                  !isRelated(first.lag, second.lag) else { continue }
            two += 1
        }
        return voiced == 0 ? 0 : Float(two) / Float(voiced)
    }

    private static func energy(_ x: [Float]) -> Float {
        var e: Float = 0
        vDSP_svesq(x, 1, &e, vDSP_Length(x.count))
        return e
    }

    /// Harmonics and subharmonics of one voice are not a second voice.
    private static func isRelated(_ a: Int, _ b: Int) -> Bool {
        let ratio = Double(max(a, b)) / Double(min(a, b))
        for candidate in [1.0, 1.5, 2.0, 3.0, 4.0, 5.0] where abs(ratio / candidate - 1) < 0.05 { return true }
        return false
    }

    private static func bestLag(_ x: [Float]) -> (lag: Int, score: Float)? {
        let n = x.count - maxLag
        guard n > maxLag else { return nil }
        return x.withUnsafeBufferPointer { buf -> (lag: Int, score: Float)? in
            guard let base = buf.baseAddress else { return nil }
            var e0: Float = 0
            vDSP_svesq(base, 1, &e0, vDSP_Length(n))
            guard e0.isFinite, e0 / Float(n) > 1e-7 else { return nil }
            var best: (lag: Int, score: Float) = (0, 0)
            for lag in minLag...maxLag {
                var c: Float = 0
                var e: Float = 0
                vDSP_dotpr(base, 1, base + lag, 1, &c, vDSP_Length(n))
                vDSP_svesq(base + lag, 1, &e, vDSP_Length(n))
                let score = c / max((e0 * e).squareRoot(), 1e-9)
                // Prefer the shorter period unless a longer one is clearly better.
                if score > best.score + 0.02 { best = (lag, score) }
            }
            return best.lag > 0 ? best : nil
        }
    }
}
