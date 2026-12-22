import Foundation

// One Room: a Mac and an iPhone that listened to the same conversation each wrote it down.
// After a sync the iPhone holds both versions. The clearer one is shown, and the other is
// linked to it (`YapTranscriptTurn.duplicateOfTurnID`). Nothing is ever deleted here: a turn
// that cannot be shown to be a copy is simply shown twice, which is the lesser mistake.

// MARK: - Clock skew

/// How far a paired Mac's clock is ahead of this iPhone's, worked out from sync round trips.
///
/// A round trip gives the offset to within half of the time it took, so a quick one says
/// much more than a slow one: slow ones are left out, and the rest are weighed by speed.
public struct YapPeerClockSkewEstimator: Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        /// The Mac's clock minus this iPhone's, in seconds.
        public let offset: TimeInterval
        public let roundTrip: TimeInterval
        /// When the answer came in, on this iPhone's clock.
        public let receivedAt: TimeInterval

        /// - Parameters:
        ///   - t0: when the request was sent, on this iPhone's clock.
        ///   - tServer: the Mac's clock in its answer.
        ///   - t1: when the answer came in, on this iPhone's clock.
        /// - Returns: `nil` when the times cannot be from one round trip, or it took so long
        ///   that it says too little.
        public init?(t0: TimeInterval, tServer: TimeInterval, t1: TimeInterval) {
            // A Mac that does not send its time is read as 0.
            guard t0.isFinite, tServer.isFinite, t1.isFinite, tServer > 0, t1 >= t0 else { return nil }
            let roundTrip = t1 - t0
            let offset = tServer - (t0 + roundTrip / 2)
            guard roundTrip.isFinite, offset.isFinite,
                  roundTrip <= YapPeerClockSkewEstimator.maxRoundTrip else { return nil }
            self.offset = offset
            self.roundTrip = roundTrip
            receivedAt = t1
        }
    }

    /// The estimate never leaves `±maxOffset`.
    public static let maxOffset: TimeInterval = 600
    public static let maxRoundTrip: TimeInterval = 5
    public static let sampleLimit = 16
    /// Clocks drift and are set again, so an old sample stops counting.
    public static let maxSampleAge: TimeInterval = 60 * 60

    public private(set) var samples: [Sample] = []

    public init() {}

    /// Adds one round trip. Returns whether it could be used.
    @discardableResult
    public mutating func record(t0: TimeInterval, tServer: TimeInterval, t1: TimeInterval) -> Bool {
        guard let sample = Sample(t0: t0, tServer: tServer, t1: t1) else { return false }
        samples.removeAll { abs(sample.receivedAt - $0.receivedAt) > Self.maxSampleAge }
        samples.append(sample)
        if samples.count > Self.sampleLimit {
            samples.removeFirst(samples.count - Self.sampleLimit)
        }
        return true
    }

    /// The Mac's clock minus this iPhone's, in seconds. 0 while there is nothing to go by.
    public var offset: TimeInterval { Self.offset(of: samples) }

    /// The median of the quick samples' offsets, each weighed by how quick it was.
    public static func offset(of samples: [Sample]) -> TimeInterval {
        guard let quickest = samples.map(\.roundTrip).min() else { return 0 }
        // Up to three times the quickest is ordinary jitter; on a fast network, where that
        // is next to nothing, so is a quarter of a second more.
        let slowest = max(quickest * 3, quickest + 0.25)
        let weighed = samples
            .filter { $0.roundTrip <= slowest }
            .map { (offset: $0.offset, weight: 1 / ($0.roundTrip + 0.02)) }
            .sorted { $0.offset < $1.offset }
        let half = weighed.reduce(0) { $0 + $1.weight } / 2
        var passed = 0.0
        for (index, sample) in weighed.enumerated() {
            passed += sample.weight
            guard passed >= half else { continue }
            // Exactly half on either side: the middle is between the two.
            let isEven = passed - half <= half * 1e-9 && index + 1 < weighed.count
            return clamped(isEven ? (sample.offset + weighed[index + 1].offset) / 2 : sample.offset)
        }
        return 0
    }

    /// `offset` within `±maxOffset`, and 0 for what is not a number.
    public static func clamped(_ offset: TimeInterval) -> TimeInterval {
        guard offset.isFinite else { return 0 }
        return min(max(offset, -maxOffset), maxOffset)
    }
}

// MARK: - What is shown

public extension Sequence where Element == YapTranscriptTurn {
    /// The turns to show wherever the Mac's and this iPhone's appear together: each sentence
    /// both of them heard, once.
    ///
    /// A turn is left out only while the turn it is linked to is here and is shown itself.
    /// A link to a turn that is gone, or a circle of links, therefore never hides anything.
    ///
    /// The Mac sends no moods and no sounds with its turns. Where its version is the one shown,
    /// it is given those this iPhone measured for the same sentence; what is stored stays as it is.
    ///
    /// Not for a list of this iPhone's turns alone (a meeting's transcript, its Vibes): there
    /// the clearer version is missing, and the sentence would be too.
    var withoutOneRoomDuplicates: [YapTranscriptTurn] {
        let turns = Array(self)
        guard turns.contains(where: { $0.duplicateOfTurnID != nil }) else { return turns }
        let shown = Set(turns.lazy.filter { $0.duplicateOfTurnID == nil }.map(\.id))
        var copies: [UUID: [YapTranscriptTurn]] = [:]
        for turn in turns {
            if let original = turn.duplicateOfTurnID, shown.contains(original) { copies[original, default: []].append(turn) }
        }
        return turns.compactMap { turn in
            if let original = turn.duplicateOfTurnID, shown.contains(original) { return nil }
            var turn = turn
            for copy in copies[turn.id] ?? [] {
                if turn.moodTag == nil, let mood = copy.moodTag {
                    turn.moodTag = mood
                    turn.moodConfidence = copy.moodConfidence
                }
                turn.soundTags += copy.soundTags.filter { !turn.soundTags.contains($0) }
            }
            return turn
        }
    }
}

// MARK: - Deduplicator

public enum YapOneRoomDeduplicator {
    /// How far apart the two devices' versions may be once their clocks are lined up.
    public static let timeTolerance: TimeInterval = 3.5
    /// How much of the words must be the same.
    public static let overlapThreshold = 0.62
    /// A turn of this many words or fewer is never taken for a copy: two people in a room
    /// both say "yeah".
    public static let shortReplyWordLimit = 3

    /// The turns, in the order they came, with every copy linked to the version to show.
    ///
    /// Only a turn from the Mac and one from this iPhone are ever linked. A link made earlier
    /// stands for as long as the turn it points to is here, so what is shown does not change
    /// back and forth as the clock estimate moves, and linking twice changes nothing.
    ///
    /// Turns linked in a circle say nothing about which of them to show. The circle is taken
    /// apart and all of them stay shown this time; the next pass matches them like any others.
    ///
    /// - Parameter macClockOffset: the Mac's clock minus this iPhone's, from
    ///   `YapPeerClockSkewEstimator`.
    public static func linking(
        _ turns: [YapTranscriptTurn],
        macClockOffset: TimeInterval = 0
    ) -> [YapTranscriptTurn] {
        var result = turns
        let indexByID = Dictionary(turns.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })

        let circular = turnsLinkedInACircle(turns, indexByID: indexByID)

        // Links that no longer hold are taken off, so the turn can be matched again.
        for (index, turn) in turns.enumerated() {
            guard let original = turn.duplicateOfTurnID else { continue }
            let target = indexByID[original].map { turns[$0] }
            if target == nil || target?.duplicateOfTurnID != nil || target?.origin == turn.origin {
                result[index].duplicateOfTurnID = nil
            }
        }

        let offset = YapPeerClockSkewEstimator.clamped(macClockOffset)
        let usable = turns.indices.filter { turns[$0].timestamp.timeIntervalSince1970.isFinite }
        let macTurns = usable.filter { turns[$0].origin == .mac }
        let phoneTurns = usable.filter { turns[$0].origin != .mac }
        guard !macTurns.isEmpty, !phoneTurns.isEmpty else { return result }

        var readings: [Int: Reading] = [:]
        func reading(_ index: Int) -> Reading {
            if let known = readings[index] { return known }
            let made = Reading(turns[index])
            readings[index] = made
            return made
        }

        // The words of a shown turn its copies already account for. Two copies from one
        // device have to be different parts of it: somebody who said a thing twice said it
        // twice, however well both fit.
        var claimed: [Int: [Range<Int>]] = [:]
        for index in result.indices {
            guard let original = result[index].duplicateOfTurnID, let target = indexByID[original] else { continue }
            claimed[target, default: []].append(alignment(of: reading(index).words, in: reading(target).words).range)
        }

        let macSpans = SpanIndex(macTurns.filter { result[$0].duplicateOfTurnID == nil }.map {
            (index: $0, span: span(of: turns[$0], shiftedBy: -offset))
        })
        var pairs: [Pair] = []
        for phone in phoneTurns where result[phone].duplicateOfTurnID == nil {
            let heard = span(of: turns[phone], shiftedBy: 0)
            for (mac, span) in macSpans.candidates(near: heard, within: timeTolerance) {
                guard max(heard.lowerBound, span.lowerBound) - min(heard.upperBound, span.upperBound) <= timeTolerance,
                      let similarity = similarity(reading(phone), reading(mac)) else { continue }
                pairs.append(Pair(
                    phone: phone, mac: mac, similarity: similarity,
                    distance: abs(heard.lowerBound - span.lowerBound)
                ))
            }
        }
        // The best match first, so that two much alike sentences each find their own copy.
        pairs.sort {
            if $0.similarity != $1.similarity { return $0.similarity > $1.similarity }
            if $0.distance != $1.distance { return $0.distance < $1.distance }
            if $0.phone != $1.phone { return $0.phone < $1.phone }
            return $0.mac < $1.mac
        }

        for pair in pairs {
            let macIsClearer = !isClearer(reading(pair.phone), than: reading(pair.mac))
            let shown = macIsClearer ? pair.mac : pair.phone
            let copy = macIsClearer ? pair.phone : pair.mac
            // A link always points at a turn that is shown, never at another copy.
            guard result[shown].duplicateOfTurnID == nil, result[copy].duplicateOfTurnID == nil,
                  claimed[copy] == nil, !circular.contains(copy) else { continue }
            let part = alignment(of: reading(copy).words, in: reading(shown).words).range
            guard !(claimed[shown] ?? []).contains(where: { overlaps($0, part) }) else { continue }
            claimed[shown, default: []].append(part)
            result[copy].duplicateOfTurnID = turns[shown].id
        }
        return result
    }

    /// The turns whose links lead back to themselves. One that only leads into a circle is
    /// not part of it.
    private static func turnsLinkedInACircle(_ turns: [YapTranscriptTurn], indexByID: [UUID: Int]) -> Set<Int> {
        var circular: Set<Int> = []
        // Which walk came by each turn first. No turn is walked over twice.
        var walk = [Int?](repeating: nil, count: turns.count)
        for start in turns.indices where walk[start] == nil {
            var path: [Int] = []
            var next: Int? = start
            while let index = next, walk[index] == nil {
                walk[index] = start
                path.append(index)
                next = turns[index].duplicateOfTurnID.flatMap { indexByID[$0] }
            }
            if let met = next, walk[met] == start, let entry = path.firstIndex(of: met) {
                circular.formUnion(path[entry...])
            }
        }
        return circular
    }

    // MARK: Matching

    /// Turns in the order they were said, to find those near a moment without going through
    /// all of them.
    struct SpanIndex {
        typealias Entry = (index: Int, span: ClosedRange<TimeInterval>)

        private let entries: [Entry]
        /// The latest end among the entries up to and including each one. Unlike the ends
        /// themselves it never goes down, so it can be searched, and a long turn that is
        /// still going on is not missed.
        private let latestEnds: [TimeInterval]

        init(_ entries: [Entry]) {
            self.entries = entries.sorted { $0.span.lowerBound < $1.span.lowerBound }
            var latest = -TimeInterval.infinity
            latestEnds = self.entries.map { entry in
                latest = max(latest, entry.span.upperBound)
                return latest
            }
        }

        /// Every entry no further than `tolerance` from `span`, and few others: only those
        /// said while a longer one near `span` was going on.
        func candidates(near span: ClosedRange<TimeInterval>, within tolerance: TimeInterval) -> ArraySlice<Entry> {
            // Rounding must not cost a match at the very edge; the caller checks each one.
            let slack = tolerance + 0.001
            let first = Self.partition(latestEnds.count) { latestEnds[$0] >= span.lowerBound - slack }
            let end = Self.partition(entries.count) { entries[$0].span.lowerBound > span.upperBound + slack }
            return first < end ? entries[first..<end] : []
        }

        /// The first position from which `holds` is true, when it is false before and true after.
        private static func partition(_ count: Int, _ holds: (Int) -> Bool) -> Int {
            var (low, high) = (0, count)
            while low < high {
                let middle = (low + high) / 2
                if holds(middle) { high = middle } else { low = middle + 1 }
            }
            return low
        }
    }

    private struct Pair {
        let phone: Int
        let mac: Int
        let similarity: Double
        let distance: TimeInterval
    }

    /// When the turn was being said. Only its start is stored; its words say how long it took.
    private static func span(of turn: YapTranscriptTurn, shiftedBy shift: TimeInterval) -> ClosedRange<TimeInterval> {
        let start = turn.timestamp.timeIntervalSince1970 + shift
        let words = YapLocalVibesBuilder.wordCount(turn.text)
        return start...(start + Double(words) / YapLocalVibesBuilder.wordsPerSecond)
    }

    /// How much two turns say the same, from 0 to 1, or `nil` when they are not one sentence.
    private static func similarity(_ a: Reading, _ b: Reading) -> Double? {
        guard !a.isShortReply, !b.isShortReply else { return nil }
        let (short, long) = a.words.count <= b.words.count ? (a, b) : (b, a)
        let shared = sharedCount(short.words, long.words)
        let jaccard = Double(shared) / Double(short.words.count + long.words.count - shared)

        // One device often cuts what is said into shorter turns than the other. Then the
        // short one has to be found in one place of the long one: its words scattered over
        // a long turn mean nothing.
        let part = alignment(of: short.words, in: long.words)
        let containment = Double(part.shared) / Double(short.words.count)
        let isContained = containment >= overlapThreshold && part.shared > shortReplyWordLimit
        guard jaccard >= overlapThreshold || isContained else { return nil }

        // "I think we should go home" and "I think we should do lunch" share most of their
        // words, and none that matter.
        let telling = short.words.filter { !commonWords.contains($0) }
        if !telling.isEmpty {
            let kept = sharedCount(telling, jaccard >= overlapThreshold ? long.words : Array(long.words[part.range]))
            guard Double(kept) / Double(telling.count) > 0.5 else { return nil }
        }
        return jaccard
    }

    /// How many words the two have in common, a word said twice counting twice.
    private static func sharedCount(_ a: [String], _ b: [String]) -> Int {
        var left = Dictionary(b.map { ($0, 1) }, uniquingKeysWith: +)
        return a.reduce(0) { count, word in
            guard let remaining = left[word], remaining > 0 else { return count }
            left[word] = remaining - 1
            return count + 1
        }
    }

    /// The stretch of `long` that has the most of `short`'s words in it, and how many. The
    /// stretch may be a little longer than `short`, for words only one device caught.
    private static func alignment(of short: [String], in long: [String]) -> (range: Range<Int>, shared: Int) {
        guard !short.isEmpty, !long.isEmpty else { return (0..<0, 0) }
        let width = short.count + max(1, short.count / 4)
        let wanted = Dictionary(short.map { ($0, 1) }, uniquingKeysWith: +)
        var best: (range: Range<Int>, shared: Int) = (0..<0, 0)
        for start in 0...max(0, long.count - width) {
            var left = wanted
            var first: Int?
            var last = start
            var shared = 0
            for position in start..<min(long.count, start + width) {
                guard let remaining = left[long[position]], remaining > 0 else { continue }
                left[long[position]] = remaining - 1
                first = first ?? position
                last = position
                shared += 1
            }
            if let first, shared > best.shared { best = (first..<(last + 1), shared) }
        }
        return best
    }

    /// Whether two copies stand for the same part of a turn. A word or so at the seam where
    /// one ends and the next begins does not count.
    private static func overlaps(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
        let common = min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound)
        return common > max(1, min(a.count, b.count) / 5)
    }

    // MARK: Which one is shown

    /// More of what was said, then better punctuated, then said by somebody with a name. With
    /// nothing between them neither is clearer, and the Mac's larger model is trusted.
    private static func isClearer(_ a: Reading, than b: Reading) -> Bool {
        let (few, many) = (min(a.words.count, b.words.count), max(a.words.count, b.words.count))
        // A word more or less may as well be a mishearing.
        if many - few >= 2, Double(many) >= Double(few) * 1.2 { return a.words.count == many }
        if a.punctuation != b.punctuation { return a.punctuation > b.punctuation }
        return a.attribution > b.attribution
    }

    /// What matching needs to know about a turn, read once.
    private struct Reading {
        /// Lower case, without punctuation, accents, "um"s and stuttered words.
        let words: [String]
        let isShortReply: Bool
        /// 0 to 2: ends like a sentence, has capitals.
        let punctuation: Int
        /// 0 for nobody, 1 for "Speaker 2", 2 for a name.
        let attribution: Int

        init(_ turn: YapTranscriptTurn) {
            var words: [String] = []
            let folded = turn.text
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .filter { !YapOneRoomDeduplicator.apostrophes.contains($0) }
            for piece in folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                let word = String(piece)
                if !YapOneRoomDeduplicator.fillers.contains(word), word != words.last { words.append(word) }
            }
            self.words = words
            isShortReply = words.count <= shortReplyWordLimit
                || YapLocalVibesBuilder.wordCount(turn.text) <= shortReplyWordLimit
                || words.allSatisfy(YapOneRoomDeduplicator.replyWords.contains)

            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let endsLikeASentence = text.last.map { ".?!…。？！".contains($0) } ?? false
            punctuation = (endsLikeASentence ? 1 : 0) + (text.contains(where: \.isUppercase) ? 1 : 0)

            let speaker = YapSpeakerPalette.normalized(turn.speaker)
            if speaker.isEmpty || speaker == YapSpeakerPalette.normalized(YapSpeakerLabel.unknown) {
                attribution = 0
            } else {
                attribution = YapSpeakerLabel.isGenerated(turn.speaker) ? 1 : 2
            }
        }
    }

    private static let apostrophes: Set<Character> = ["'", "’", "‘", "ʼ"]

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "ah", "hm", "hmm", "mm", "mmm"]

    /// A turn of nothing but these is a reply, however many of them there are.
    private static let replyWords: Set<String> = [
        "yeah", "yes", "yep", "yup", "no", "nope", "nah", "ok", "okay", "right", "sure", "alright", "all", "fine",
        "good", "great", "cool", "nice", "perfect", "sounds", "got", "it", "that", "thats", "makes", "sense",
        "exactly", "totally", "absolutely", "agreed", "agree", "i", "me", "to", "too", "thanks", "thank", "you", "so", "oh",
        "huh", "see", "true", "works", "for", "is", "very", "much"
    ]

    /// Words that say little about which sentence it is.
    private static let commonWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "if", "then", "of", "to", "in", "on", "at", "for", "from", "with",
        "by", "as", "it", "its", "is", "are", "was", "were", "be", "been", "am", "do", "does", "did", "have", "has", "had",
        "i", "im", "ive", "ill", "you", "youre", "we", "well", "he", "she", "they", "them", "me", "us", "my", "your",
        "our", "this", "that", "thats", "these", "those", "there", "here", "will", "would", "can", "could", "should",
        "just", "like", "really", "think", "know", "going", "gonna", "yeah", "yes", "no", "not", "okay", "ok"
    ]
}
