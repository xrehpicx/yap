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

    /// The turn is marked as overlapped but none of its words are, so any of them may be.
    fileprivate var isOverlapUnplaced: Bool { isOverlap && !words.contains(where: \.isOverlap) }

    /// Follows a speaker relabel through the words. The turn's own mark goes only when it was the
    /// words that explained it and none of them is overlapped any more.
    mutating func relabelOverlap(_ map: (String) -> String) {
        guard words.contains(where: \.isOverlap) else { return }
        for i in words.indices { words[i].relabelOverlap(map) }
        if isOverlap { isOverlap = words.contains(where: \.isOverlap) }
    }

    /// This turn without the words marked in `unsafe` (one flag per word). What is left on either
    /// side becomes turns of its own; an untouched turn comes back exactly as it was, mark included.
    fileprivate func droppingWords(_ unsafe: [Bool]) -> [MeetingSegment] {
        guard unsafe.contains(true) else { return [self] }
        var runs: [[MeetingWord]] = [[]]
        for (word, drop) in zip(words, unsafe) {
            if !drop {
                runs[runs.count - 1].append(word)
            } else if !runs[runs.count - 1].isEmpty {
                runs.append([])
            }
        }
        runs.removeAll(where: \.isEmpty)
        return runs.enumerated().map { index, run in
            var part = self
            part.id = index == 0 ? id : "\(id)#\(index + 1)"
            part.words = run
            part.start = run[0].start
            part.end = max(run[0].start, run[run.count - 1].end)
            part.text = MeetingSpeakerAttribution.joinWords(run.map(\.text))
            // Worked out again, not cleared: a turn whose mark no word explains is dropped whole
            // (`isOverlapUnplaced`), so the words that earned this one have just been taken out.
            part.isOverlap = isOverlapUnplaced || run.contains(where: \.isOverlap)
            return part
        }
    }
}

/// Finds where people talked at once.
enum OverlapSweep {
    /// One person talking. `isOverlapped` when it is already known that somebody else was too.
    struct Piece {
        var start: Double
        var end: Double
        var speakerId: String
        var isOverlapped = false
        var others: [String] = []
    }

    /// Neighbouring words often touch by a few hundredths.
    static let minOverlapSeconds = 0.08
    static let mergeGapSeconds = 0.15
    /// Past this many stretches the last one grows to cover the rest, so the answer stays bounded
    /// and errs towards "overlapped".
    static let maxSpans = 20_000

    /// Finite, in order, not negative, and no longer than thirty years.
    static func isUsable(_ start: Double, _ end: Double) -> Bool {
        start >= 0 && start <= end && end <= 1e9
    }

    /// Overlapped stretches, in order and apart. Pieces with impossible times are left out.
    ///
    /// One pass over the sorted starts and ends, counting who is talking: O(n log n) time and O(n)
    /// memory however many people talk at once.
    static func spans(of pieces: [Piece], maxSpans: Int = maxSpans) -> [OverlapSpan] {
        struct Event {
            var time: Double
            var isStart: Bool
            var piece: Int
        }
        var found: [(start: Double, end: Double, ids: Set<String>)] = []
        var events: [Event] = []
        events.reserveCapacity(pieces.count * 2)
        for (i, p) in pieces.enumerated() where isUsable(p.start, p.end) {
            if p.isOverlapped { found.append((p.start, p.end, Set(p.others + [p.speakerId]))) }
            guard p.end > p.start else { continue }
            events.append(Event(time: p.start, isStart: true, piece: i))
            events.append(Event(time: p.end, isStart: false, piece: i))
        }
        // Ends first, so words that only touch never count as two people at once.
        events.sort { $0.time != $1.time ? $0.time < $1.time : !$0.isStart && $1.isStart }

        var talking: [String: Int] = [:]
        var open: (start: Double, ids: Set<String>)?
        for e in events {
            let id = pieces[e.piece].speakerId
            if e.isStart {
                talking[id, default: 0] += 1
                if open != nil {
                    open?.ids.insert(id)
                } else if talking.count == 2 {
                    open = (e.time, Set(talking.keys))
                }
            } else {
                if let n = talking[id], n > 1 { talking[id] = n - 1 } else { talking[id] = nil }
                if talking.count < 2, let o = open {
                    if e.time - o.start > minOverlapSeconds { found.append((o.start, e.time, o.ids)) }
                    open = nil
                }
            }
        }

        found.sort { $0.start < $1.start }
        var merged: [(start: Double, end: Double, ids: Set<String>)] = []
        for f in found {
            let last = merged.count - 1
            if last >= 0, f.start <= merged[last].end + mergeGapSeconds || merged.count >= max(1, maxSpans) {
                merged[last].end = max(merged[last].end, f.end)
                merged[last].ids.formUnion(f.ids)
            } else {
                merged.append(f)
            }
        }
        return merged.map { OverlapSpan(start: $0.start, end: $0.end, speakerIds: $0.ids.sorted()) }
    }
}

extension MeetingTranscriptDocument {
    /// Every stretch where two people talked at once: words the diarizer or the two channels
    /// marked, turns marked as a whole, and turns by different people that share time. Worked out
    /// from the turns each time, so it cannot go stale when speakers are renamed or merged.
    var overlapSpans: [OverlapSpan] {
        var pieces: [OverlapSweep.Piece] = []
        for seg in segments where !seg.isPeerMuted {
            if seg.words.isEmpty || seg.isOverlapUnplaced {
                pieces.append(.init(
                    start: seg.start, end: seg.end, speakerId: seg.speakerId, isOverlapped: seg.isOverlap))
            }
            for w in seg.words {
                pieces.append(.init(
                    start: w.start, end: w.end, speakerId: w.speakerId, isOverlapped: w.isOverlap,
                    others: w.isOverlap ? w.overlapWith ?? [] : []))
            }
        }
        return OverlapSweep.spans(of: pieces)
    }

    /// Longest silence an unfinished sentence is carried across. A recognizer that writes no full
    /// stops would otherwise make one sentence of a whole meeting.
    private static let maxUnfinishedPauseSeconds = 60.0

    /// This transcript with everything said during cross-talk taken out, for anything that quotes
    /// people or holds them to what they said. For reading only: never save the result.
    ///
    /// Whole sentences go, not single words. With its overlapped start cut off, "I don't think I'll
    /// send it" reads as a promise to send it. A sentence ends at its full stop, not at a pause, so
    /// one that runs on into the same person's next turn goes from both. A turn without word timings
    /// counts as one long word.
    func excludingOverlappedSpans() -> MeetingTranscriptDocument {
        let spans = overlapSpans
        // Marks and times that `overlapSpans` could not place still count.
        let isSuspect = segments.contains {
            !$0.isPeerMuted && ($0.isOverlap || !OverlapSweep.isUsable($0.start, $0.end)
                || $0.words.contains { $0.isOverlap || !OverlapSweep.isUsable($0.start, $0.end) })
        }
        guard !spans.isEmpty || isSuspect else { return self }

        // First span that could still touch a moment, by binary search: long meetings have many.
        func overlaps(_ start: Double, _ end: Double) -> Bool {
            // Nothing can show that a word with impossible times was said in the clear.
            guard OverlapSweep.isUsable(start, end) else { return true }
            var lo = 0, hi = spans.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if spans[mid].end <= start { lo = mid + 1 } else { hi = mid }
            }
            return lo < spans.count && min(end, spans[lo].end) - max(start, spans[lo].start) > 0.02
        }

        struct Place {
            var seg: Int
            /// Nil for a turn without word timings.
            var word: Int?
            var start: Double
            var end: Double
            var isUnsafe: Bool
            var endsSentence: Bool
        }
        var unsafeWords = segments.map { [Bool](repeating: false, count: $0.words.count) }
        var unsafeTurns = [Bool](repeating: false, count: segments.count)
        var places: [String: [Place]] = [:]
        for (s, seg) in segments.enumerated() where !seg.isPeerMuted {
            if seg.words.isEmpty {
                places[seg.speakerId, default: []].append(Place(
                    seg: s, word: nil, start: seg.start, end: seg.end,
                    isUnsafe: seg.isOverlap || overlaps(seg.start, seg.end),
                    endsSentence: MeetingSpeakerAttribution.endsSentence(seg.text)))
            }
            let isTurnUnsafe = seg.isOverlapUnplaced || !OverlapSweep.isUsable(seg.start, seg.end)
            for (w, word) in seg.words.enumerated() {
                places[seg.speakerId, default: []].append(Place(
                    seg: s, word: w, start: word.start, end: word.end,
                    isUnsafe: isTurnUnsafe || word.isOverlap || overlaps(word.start, word.end),
                    endsSentence: MeetingSpeakerAttribution.endsSentence(word.text)))
            }
        }
        for list in places.values {
            // A time that is not a number has no place in the order; it is unsafe in any case.
            let ordered = list.sorted { ($0.start.isFinite ? $0.start : 0) < ($1.start.isFinite ? $1.start : 0) }
            var sentence: [Place] = []
            func close() {
                if sentence.contains(where: \.isUnsafe) {
                    for p in sentence {
                        if let w = p.word { unsafeWords[p.seg][w] = true } else { unsafeTurns[p.seg] = true }
                    }
                }
                sentence.removeAll(keepingCapacity: true)
            }
            for p in ordered {
                if let last = sentence.last, p.start - last.end > Self.maxUnfinishedPauseSeconds { close() }
                sentence.append(p)
                if p.endsSentence { close() }
            }
            close()
        }

        var out = self
        out.segments = segments.indices.flatMap { i -> [MeetingSegment] in
            unsafeTurns[i] ? [] : segments[i].droppingWords(unsafeWords[i])
        }
        return out
    }
}

extension AmbientOpenLoopStore {
    /// Adds the promises made in `document`, leaving out everything said during cross-talk. The one
    /// way a transcript should reach the store.
    @discardableResult
    static func ingestCommitments(
        from document: MeetingTranscriptDocument, youAliases: Set<String> = [], in url: URL = defaultURL
    ) -> [AmbientOpenLoop] {
        ingest(document: document.excludingOverlappedSpans(), youAliases: youAliases, in: url)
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
        guard matrix.numSpeakers >= 2, matrix.numFrames > 0, !audio.isEmpty else { return words }
        var out = words
        for i in out.indices where !out[i].isOverlap && OverlapSweep.isUsable(out[i].start, out[i].end) {
            let lo = max(0, out[i].start - config.wordPaddingSeconds)
            let p = matrix.meanProbabilities(start: lo, end: out[i].end + config.wordPaddingSeconds)
            guard p.count == matrix.speakerIDs.count else { continue }
            let others = matrix.speakerIDs.indices.filter {
                matrix.speakerIDs[$0] != out[i].speakerId && p[$0] >= maybeFrom
            }
            guard !others.isEmpty, (p.max() ?? 0) >= config.overlapThreshold else { continue }
            let s0 = SafeSampleIndex.at(lo, limit: audio.count)
            let s1 = SafeSampleIndex.at(out[i].end + config.wordPaddingSeconds, limit: audio.count)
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
