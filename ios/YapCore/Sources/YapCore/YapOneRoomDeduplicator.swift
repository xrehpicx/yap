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

    /// What to show of a stretch of time: every sentence with a version in it, once.
    ///
    /// The stretch is cut out first and the copies left out after. The other way round, a
    /// sentence whose clearer version was written down just outside of it would be missing:
    /// that version is not in the stretch, and the one that is was hidden behind it.
    func withoutOneRoomDuplicates(from start: Date, through end: Date = .distantFuture) -> [YapTranscriptTurn] {
        filter { $0.timestamp >= start && $0.timestamp <= end }.withoutOneRoomDuplicates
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
    /// A turn with more text than this, in UTF-8, is not read and never linked: about 2,700
    /// words, or 18 minutes without a pause. Reading it alone would hold up the sync.
    static let textLimit = 16_000

    /// The turns, in the order they came, with every copy linked to the version to show.
    ///
    /// Only a turn from the Mac and one from this iPhone are ever linked. A link made earlier
    /// stands for as long as the turn it points to is here and does not say something else, so
    /// what is shown does not change back and forth as the clock estimate moves, and linking
    /// twice changes nothing.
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
            if target == nil || target?.duplicateOfTurnID != nil || target?.origin == turn.origin
                || isTooLong(turn) || target.map(isTooLong) == true {
                result[index].duplicateOfTurnID = nil
            }
        }

        let offset = YapPeerClockSkewEstimator.clamped(macClockOffset)
        let usable = turns.indices.filter {
            turns[$0].timestamp.timeIntervalSince1970.isFinite && !isTooLong(turns[$0])
        }
        let macTurns = usable.filter { turns[$0].origin == .mac }
        let phoneTurns = usable.filter { turns[$0].origin != .mac }
        guard !macTurns.isEmpty, !phoneTurns.isEmpty else { return result }

        var vocabulary = Vocabulary()
        let readings = turns.map { Reading($0, vocabulary: &vocabulary) }
        var aligner = Aligner(vocabulary)
        var opposition = Opposition(vocabulary)

        // The words of a shown turn its copies already account for. Two copies from one
        // device have to be different parts of it: somebody who said a thing twice said it
        // twice, however well both fit.
        var claimed: [Int: [Range<Int>]] = [:]
        for index in result.indices {
            guard let original = result[index].duplicateOfTurnID, let target = indexByID[original] else { continue }
            guard !opposition.contradicts(readings[index], readings[target]) else {
                result[index].duplicateOfTurnID = nil
                continue
            }
            claimed[target, default: []].append(aligner.align(readings[index].words, in: readings[target].words).range)
        }

        opposition.cellsLeft = Opposition.passLimit

        let macSpans = SpanIndex(macTurns.filter { result[$0].duplicateOfTurnID == nil && !readings[$0].isShortReply }.map {
            (index: $0, span: span(of: turns[$0], shiftedBy: -offset))
        })
        var macWords = WordIndex(macSpans.entries.map { readings[$0.index] }, vocabulary: vocabulary)
        var pairs: [Pair] = []
        for phone in phoneTurns where result[phone].duplicateOfTurnID == nil && !readings[phone].isShortReply {
            let heard = span(of: turns[phone], shiftedBy: 0)
            let near = macSpans.candidates(near: heard, within: timeTolerance)
            macWords.forEachSharing(with: readings[phone], among: near.indices) { place, shared, telling in
                let (mac, span) = macSpans.entries[place]
                guard readings[phone].negationCount == readings[mac].negationCount,
                      max(heard.lowerBound, span.lowerBound) - min(heard.upperBound, span.upperBound) <= timeTolerance,
                      let similarity = similarity(
                          readings[phone], readings[mac], shared: shared, telling: telling, aligner: &aligner
                      ) else { return }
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
            let macIsClearer = !isClearer(readings[pair.phone], than: readings[pair.mac])
            let shown = macIsClearer ? pair.mac : pair.phone
            let copy = macIsClearer ? pair.phone : pair.mac
            // A link always points at a turn that is shown, never at another copy.
            guard result[shown].duplicateOfTurnID == nil, result[copy].duplicateOfTurnID == nil,
                  claimed[copy] == nil, !circular.contains(copy),
                  !opposition.contradicts(readings[copy], readings[shown]) else { continue }
            let part = aligner.align(readings[copy].words, in: readings[shown].words).range
            guard !(claimed[shown] ?? []).contains(where: { overlaps($0, part) }) else { continue }
            claimed[shown, default: []].append(part)
            result[copy].duplicateOfTurnID = turns[shown].id
        }
        return result
    }

    private static func isTooLong(_ turn: YapTranscriptTurn) -> Bool { turn.text.utf8.count > textLimit }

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

        let entries: [Entry]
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
        static func partition(_ count: Int, _ holds: (Int) -> Bool) -> Int {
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
    ///
    /// - Parameters:
    ///   - shared: how many words they have in common, a word said twice counting twice.
    ///   - telling: how many of those are not `commonWords`.
    private static func similarity(
        _ a: Reading, _ b: Reading, shared: Int, telling: Int, aligner: inout Aligner
    ) -> Double? {
        let (short, long) = a.words.count <= b.words.count ? (a, b) : (b, a)
        // "I think we should go home" and "I think we should do lunch" share most of their
        // words, and none that matter.
        func tellsEnough(_ kept: Int) -> Bool {
            short.tellingCount == 0 || Double(kept) / Double(short.tellingCount) > 0.5
        }
        guard tellsEnough(telling) else { return nil }
        let jaccard = Double(shared) / Double(short.words.count + long.words.count - shared)
        if jaccard >= overlapThreshold { return jaccard }

        // One device often cuts what is said into shorter turns than the other. Then the
        // short one has to be found in one place of the long one: its words scattered over
        // a long turn mean nothing.
        func isContained(_ count: Int) -> Bool {
            count > shortReplyWordLimit && Double(count) / Double(short.words.count) >= overlapThreshold
        }
        // No place has more of them than the whole turn, and looking for it takes longer.
        guard isContained(shared) else { return nil }
        let part = aligner.align(short.words, in: long.words)
        return isContained(part.shared) && tellsEnough(part.telling) ? jaccard : nil
    }

    /// Tells whether two turns with much the same words say different things: "we should do it"
    /// and "we should not do it", "approve the budget" and "reject the budget", or "approve the
    /// budget and reject the invoice" and the same the other way round. Such a pair is never one
    /// sentence, however alike the rest is: hiding one would hide a decision, and deleting the
    /// other would delete it.
    ///
    /// A device that missed a "not" cannot be told from somebody who did not say it, so that
    /// sentence is shown twice.
    private struct Opposition {
        /// The most pairs of words that are lined up for two turns, about 500 words by 500 once
        /// what is the same at either end is left out. It bounds the time and the memory.
        static let cellLimit = 1 << 18
        /// The same for all the turns of one pass that are not linked yet: some 50 ms of work.
        /// The best matches come first, so what is left after it is hardly ever a copy.
        static let passLimit = 1 << 24
        /// How far from a decision the words it is about are looked for.
        static let reach = 12

        /// What is left of `passLimit`. Links made earlier are checked without one.
        var cellsLeft = Int.max

        private let vocabulary: Vocabulary
        /// For each word those among the turns' words that say the opposite.
        private let opposites: [[Int]]
        /// How much can be lined up from each pair of positions on. Kept between calls for its room.
        private var best: [Int32] = []
        /// A count for each word. All 0 between two calls.
        private var tally: [Int]
        private var aligner: Aligner

        init(_ vocabulary: Vocabulary) {
            self.vocabulary = vocabulary
            tally = Array(repeating: 0, count: vocabulary.count)
            aligner = Aligner(vocabulary)
            var opposites = vocabulary.words.map { word in
                (YapOneRoomDeduplicator.opposites[word] ?? []).compactMap { vocabulary.numbers[$0] }
            }
            // "available" and "unavailable".
            for (number, word) in vocabulary.words.enumerated() {
                for prefix in negatingPrefixes where word.hasPrefix(prefix) {
                    let stem = String(word.dropFirst(prefix.count))
                    guard isNegated(stem, by: prefix), let plain = vocabulary.numbers[stem] else { continue }
                    opposites[number].append(plain)
                    opposites[plain].append(number)
                }
            }
            self.opposites = opposites
        }

        mutating func contradicts(_ a: Reading, _ b: Reading) -> Bool {
            guard a.negationCount == b.negationCount else { return true }
            guard a.words != b.words else { return false }
            if differsInCounts(a, b) { return true }
            let left = part(of: a.words, around: b.words)
            let right = part(of: b.words, around: a.words)
            // They are as many in both turns, so one outside of these is not about the same.
            let negations = [left, right].map { $0.reduce(0) { $0 + (vocabulary.isNegation[$1] ? 1 : 0) } }
            guard negations == [a.negationCount, b.negationCount] else { return true }

            // Too long to be told: apart when there is a decision in them that may differ.
            guard let partners = linedUp(left, right) else { return isDecisive(left) || isDecisive(right) }
            guard let first = partners.firstIndex(where: { $0 != nil }), let last = partners.lastIndex(where: { $0 != nil }),
                  let firstPartner = partners[first], let lastPartner = partners[last] else { return false }
            var isTaken = [Bool](repeating: false, count: right.count)
            for case let partner? in partners { isTaken[partner] = true }

            if movesANegation(left, right, partners: partners, isTaken: isTaken) { return true }

            // A word left over in both is somewhere else in the other, and its place is what
            // tells "approve this and reject that" from "approve that and reject this". Where
            // only one of the turns goes on, a "this" is just another one.
            let lead = min(first, firstPartner)
            let tail = min(left.count - last, right.count - lastPartner) - 1
            let leftOver = left.indices.filter { partners[$0] == nil }
            let rightOver = right.indices.filter { !isTaken[$0] }
            func isPlaced(_ word: Int, at position: Int, within both: ClosedRange<Int>) -> Bool {
                vocabulary.isTelling[word] || (vocabulary.isPointing[word] && both.contains(position))
            }
            for position in leftOver where isPlaced(left[position], at: position, within: (first - lead)...(last + tail)) {
                tally[left[position]] = 1
            }
            defer { for position in leftOver { tally[left[position]] = 0 } }
            for position in rightOver
            where tally[right[position]] > 0 && isPlaced(right[position], at: position, within: (firstPartner - lead)...(lastPartner + tail)) {
                return true
            }

            // What is left over between two words that line up is what one device heard where
            // the other heard something else. Next to a decision it has to be a mishearing.
            guard left.contains(where: { vocabulary.isBinding[$0] }) || right.contains(where: { vocabulary.isBinding[$0] })
            else { return false }
            var (from, partnerFrom) = (0, 0)
            for position in first...left.count {
                guard let partner = position == left.count ? right.count : partners[position] else { continue }
                let (one, other) = (from..<position, partnerFrom..<partner)
                (from, partnerFrom) = (position + 1, partner + 1)
                guard !one.isEmpty, !other.isEmpty, isBound(one, in: left) || isBound(other, in: right) else { continue }
                let isSame: Bool
                if position == first {
                    isSame = isOneHearing(left[one].reversed(), right[other].reversed(), isReversed: true, isOpen: true)
                } else {
                    isSame = isOneHearing(Array(left[one]), Array(right[other]), isReversed: false, isOpen: position == left.count)
                }
                if !isSame { return true }
            }
            return false
        }

        /// The stretch of `long` that `short` is in, with a little on either side, or all of it
        /// when it is not much longer. The same words elsewhere in a long turn must not be
        /// taken for those of the sentence.
        private mutating func part(of long: [Int], around short: [Int]) -> [Int] {
            let margin = max(2, short.count / 4)
            guard long.count > short.count + margin else { return long }
            let range = aligner.align(short, in: long).range
            return Array(long[max(0, range.lowerBound - margin)..<min(long.count, range.upperBound + margin)])
        }

        /// Most are told by counting. A "not" in one and a "never" in the other, or more
        /// "approve" in one and more "reject" in the other: however the two are lined up, both
        /// are left over.
        private mutating func differsInCounts(_ a: Reading, _ b: Reading) -> Bool {
            for (word, count) in a.wordCounts { tally[word] += count }
            for (word, count) in b.wordCounts { tally[word] -= count }
            defer {
                for (word, _) in a.wordCounts { tally[word] = 0 }
                for (word, _) in b.wordCounts { tally[word] = 0 }
            }
            return a.wordCounts.contains { word, _ in
                (vocabulary.isNegation[word] && tally[word] != 0)
                    || (tally[word] > 0 && opposites[word].contains { tally[$0] < 0 })
            }
        }

        /// As many negations are not enough, they have to be about the same thing: at the same
        /// place between the other words, and with the same word after them. That word may have
        /// been misheard, but not be somewhere else in the other turn.
        private func movesANegation(_ left: [Int], _ right: [Int], partners: [Int?], isTaken: [Bool]) -> Bool {
            if right.indices.contains(where: { !isTaken[$0] && vocabulary.isNegation[right[$0]] }) { return true }
            for (position, word) in left.enumerated() where vocabulary.isNegation[word] {
                guard let partner = partners[position] else { return true }
                let (next, partnerNext) = (position + 1, partner + 1)
                if next == left.count, partnerNext == right.count { continue }
                guard next < left.count, partnerNext < right.count,
                      partners[next] == partnerNext || (partners[next] == nil && !isTaken[partnerNext]) else { return true }
            }
            return false
        }

        private func isDecisive(_ words: [Int]) -> Bool {
            words.contains { vocabulary.isBinding[$0] || !opposites[$0].isEmpty }
        }

        /// Whether the words in `range` belong to a decision: one is among them, or in the
        /// same clause before or after them ("approve the budget", "the budget was approved").
        private func isBound(_ range: Range<Int>, in words: [Int]) -> Bool {
            func isMet<Places: Sequence>(_ places: Places) -> Bool where Places.Element == Int {
                for place in places {
                    if vocabulary.isBinding[words[place]] { return true }
                    if vocabulary.startsClause[words[place]] { return false }
                }
                return false
            }
            return words[range].contains { vocabulary.isBinding[$0] }
                || isMet((max(0, range.lowerBound - Self.reach)..<range.lowerBound).reversed())
                || isMet(range.upperBound..<min(words.count, range.upperBound + Self.reach))
        }

        /// Whether the two may be one thing heard differently: spelled much alike ("budged" and
        /// "budget", "fry day" and "Friday"), or with a word that matters in only one of them,
        /// which the other device then missed.
        ///
        /// - Parameters:
        ///   - isReversed: the words are in reverse order, as they are before the first that line up.
        ///   - isOpen: nothing lines up after them, so the longer one may just go on.
        private func isOneHearing(_ a: [Int], _ b: [Int], isReversed: Bool, isOpen: Bool) -> Bool {
            let (short, long) = a.count <= b.count ? (a, b) : (b, a)
            func matters(_ words: ArraySlice<Int>) -> Bool { words.contains { vocabulary.isTelling[$0] } }
            func letters(_ words: ArraySlice<Int>) -> [UInt8] {
                (isReversed ? words.reversed() : Array(words)).flatMap { vocabulary.words[$0].utf8 }
            }
            guard matters(short[...]), matters(isOpen ? long.prefix(short.count) : long[...]) else { return true }
            if short.count == 1, long.count == 1 || isOpen,
               vocabulary.isDate[short[0]], vocabulary.isDate[long[0]] { return false }
            let heard = letters(short[...])
            let lengths = isOpen ? 1...min(long.count, short.count + 1) : long.count...long.count
            return lengths.contains { isSpelledAlike(heard, letters(long.prefix($0))) }
        }

        /// Numbers have to be the same. Of other words up to two letters in five may differ.
        private func isSpelledAlike(_ a: [UInt8], _ b: [UInt8]) -> Bool {
            let isDigit = { (letter: UInt8) in (48...57).contains(letter) }
            if a.contains(where: isDigit) || b.contains(where: isDigit) { return a == b }
            let allowed = max(a.count, b.count) * 2 / 5
            guard max(a.count, b.count) <= 60, abs(a.count - b.count) <= allowed else { return false }
            var row = Array(0...b.count)
            for (i, letter) in a.enumerated() {
                var diagonal = row[0]
                row[0] = i + 1
                for (j, other) in b.enumerated() {
                    let changed = diagonal + (letter == other ? 0 : 1)
                    diagonal = row[j + 1]
                    row[j + 1] = min(changed, diagonal + 1, row[j] + 1)
                }
            }
            return row[b.count] <= allowed
        }

        /// For each word of `a` which one of `b` it is, when as much as possible of the two is
        /// lined up in order. Where either an ordinary or a decisive word could be, the
        /// ordinary one is, so that a "not" that moved is left over.
        ///
        /// `nil` when that would take more than `cellLimit`.
        private mutating func linedUp(_ a: [Int], _ b: [Int]) -> [Int?]? {
            var start = 0
            while start < min(a.count, b.count), a[start] == b[start] { start += 1 }
            var (endA, endB) = (a.count, b.count)
            while endA > start, endB > start, a[endA - 1] == b[endB - 1] {
                endA -= 1
                endB -= 1
            }
            let (rows, columns) = (endA - start, endB - start)
            guard rows == 0 || columns <= min(Self.cellLimit, cellsLeft) / rows else { return nil }
            cellsLeft -= rows * columns

            var partners = [Int?](repeating: nil, count: a.count)
            for position in 0..<start { partners[position] = position }
            for position in endA..<a.count { partners[position] = position - endA + endB }
            guard rows > 0, columns > 0 else { return partners }

            let width = columns + 1
            best.removeAll(keepingCapacity: true)
            best.append(contentsOf: repeatElement(0, count: (rows + 1) * width))
            for row in (0..<rows).reversed() {
                let word = a[start + row]
                let weight: Int32 = vocabulary.isBinding[word] || !opposites[word].isEmpty ? 1 : 4
                for column in (0..<columns).reversed() {
                    best[row * width + column] = word == b[start + column]
                        ? best[(row + 1) * width + column + 1] + weight
                        : max(best[(row + 1) * width + column], best[row * width + column + 1])
                }
            }
            var (row, column) = (0, 0)
            while row < rows, column < columns {
                if a[start + row] == b[start + column] {
                    partners[start + row] = start + column
                    row += 1
                    column += 1
                } else if best[(row + 1) * width + column] >= best[row * width + column + 1] {
                    row += 1
                } else {
                    column += 1
                }
            }
            return partners
        }
    }

    /// A number for every word there is, so that comparing turns compares numbers.
    private struct Vocabulary {
        private(set) var numbers: [String: Int] = [:]
        private(set) var words: [String] = []
        /// Whether each word is one that matters. A negation is not: two sentences that both
        /// have one need not be alike. What it does is looked at by `Opposition`.
        private(set) var isTelling: [Bool] = []
        private(set) var isNegation: [Bool] = []
        /// Whether each word is a decision, so that it matters what it is about.
        private(set) var isBinding: [Bool] = []
        private(set) var isPointing: [Bool] = []
        private(set) var isDate: [Bool] = []
        private(set) var startsClause: [Bool] = []

        var count: Int { words.count }

        mutating func number(of word: String) -> Int {
            if let known = numbers[word] { return known }
            let negates = negations.contains(word)
            numbers[word] = count
            words.append(word)
            isTelling.append(!negates && !commonWords.contains(word))
            isNegation.append(negates)
            isBinding.append(negates || decisions.contains(word))
            isPointing.append(pointingWords.contains(word))
            isDate.append(dates.contains(word))
            startsClause.append(clauseWords.contains(word))
            return count - 1
        }
    }

    /// Which turns each word is in. However many turns were said at one moment, this gives
    /// what one has in common with all the others by counting, and turns with nothing in
    /// common are never looked at.
    private struct WordIndex {
        /// For each word the turns it is in, in order, and how often.
        private var places: [[(place: Int, count: Int)]]
        private let isTelling: [Bool]
        private var shared: [Int]
        private var telling: [Int]

        init(_ readings: [Reading], vocabulary: Vocabulary) {
            places = Array(repeating: [], count: vocabulary.count)
            isTelling = vocabulary.isTelling
            shared = Array(repeating: 0, count: readings.count)
            telling = shared
            for (place, reading) in readings.enumerated() {
                for (word, count) in reading.wordCounts { places[word].append((place, count)) }
            }
        }

        /// Calls `body` for each turn in `range` that has a word in common with `reading`:
        /// its place, how many words they share, and how many of those matter.
        mutating func forEachSharing(
            with reading: Reading, among range: Range<Int>, _ body: (Int, Int, Int) -> Void
        ) {
            guard !range.isEmpty else { return }
            var met: [Int] = []
            for (word, count) in reading.wordCounts {
                let entries = places[word]
                let matters = isTelling[word]
                var next = SpanIndex.partition(entries.count) { entries[$0].place >= range.lowerBound }
                while next < entries.count, entries[next].place < range.upperBound {
                    let (place, times) = entries[next]
                    let common = min(count, times)
                    if shared[place] == 0 { met.append(place) }
                    shared[place] += common
                    if matters { telling[place] += common }
                    next += 1
                }
            }
            for place in met {
                body(place, shared[place], telling[place])
                shared[place] = 0
                telling[place] = 0
            }
        }
    }

    /// Finds where in a long turn a short one is.
    private struct Aligner {
        private let isTelling: [Bool]
        /// How many more of each word are wanted. All 0 between two calls.
        private var wanted: [Int]

        init(_ vocabulary: Vocabulary) {
            isTelling = vocabulary.isTelling
            wanted = Array(repeating: 0, count: vocabulary.count)
        }

        /// The first stretch of `long` that has the most of `short`'s words in it, how many,
        /// and how many of those matter. The stretch may be a little longer than `short`, for
        /// words only one device caught.
        mutating func align(_ short: [Int], in long: [Int]) -> (range: Range<Int>, shared: Int, telling: Int) {
            guard !short.isEmpty, !long.isEmpty else { return (0..<0, 0, 0) }
            let width = min(long.count, short.count + max(1, short.count / 4))
            for word in short { wanted[word] += 1 }

            // A window of that width goes along the turn, a word in and a word out each time.
            var shared = 0
            var best = (start: 0, shared: 0)
            for end in long.indices {
                if wanted[long[end]] > 0 { shared += 1 }
                wanted[long[end]] -= 1
                let start = end - width + 1
                if start > 0 {
                    wanted[long[start - 1]] += 1
                    if wanted[long[start - 1]] > 0 { shared -= 1 }
                }
                if start >= 0, shared > best.shared { best = (start, shared) }
            }
            for word in long[(long.count - width)...] { wanted[word] += 1 }

            var first: Int?
            var last = 0
            var telling = 0
            for position in best.start..<(best.start + width) where wanted[long[position]] > 0 {
                wanted[long[position]] -= 1
                first = first ?? position
                last = position
                if isTelling[long[position]] { telling += 1 }
            }
            for word in short { wanted[word] = 0 }
            guard let first else { return (0..<0, 0, 0) }
            return (first..<(last + 1), best.shared, telling)
        }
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
        /// Lower case, without punctuation, accents, "um"s and stuttered words, and with
        /// "can't" and "cannot" as "can not" and "two" as "2".
        let words: [Int]
        /// Each of them once, with how often it is there.
        let wordCounts: [(word: Int, count: Int)]
        /// How many of them are not `commonWords`.
        let tellingCount: Int
        let negationCount: Int
        let isShortReply: Bool
        /// 0 to 2: ends like a sentence, has capitals.
        let punctuation: Int
        /// 0 for nobody, 1 for "Speaker 2", 2 for a name.
        let attribution: Int

        init(_ turn: YapTranscriptTurn, vocabulary: inout Vocabulary) {
            // Nothing is asked about one that is too long.
            let said = YapOneRoomDeduplicator.isTooLong(turn) ? "" : turn.text
            var words: [String] = []
            let folded = said
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .filter { !YapOneRoomDeduplicator.apostrophes.contains($0) }
            for piece in folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                let word = String(piece)
                if !YapOneRoomDeduplicator.fillers.contains(word), word != words.last { words.append(word) }
            }
            let numbers = words.flatMap { YapOneRoomDeduplicator.contractions[$0] ?? [$0] }.map { vocabulary.number(of: $0) }
            self.words = numbers
            wordCounts = Dictionary(numbers.map { ($0, 1) }, uniquingKeysWith: +).map { (word: $0.key, count: $0.value) }
            tellingCount = numbers.reduce(0) { $0 + (vocabulary.isTelling[$1] ? 1 : 0) }
            negationCount = numbers.reduce(0) { $0 + (vocabulary.isNegation[$1] ? 1 : 0) }
            isShortReply = words.count <= shortReplyWordLimit
                || YapLocalVibesBuilder.wordCount(said) <= shortReplyWordLimit
                || words.allSatisfy(YapOneRoomDeduplicator.replyWords.contains)

            let text = said.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private static let apostrophes: Set<Character> = ["'", "’", "‘", "ʼ", "`", "´"]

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
        "just", "like", "really", "think", "know", "going", "gonna", "yeah", "yes", "okay", "ok"
    ]

    /// Words that turn what is said around. "yes" and "no", and "always" and "never", are told
    /// apart by these as well.
    private static let negations: Set<String> = [
        "not", "no", "nope", "nah", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without", "non"
    ]

    /// Common words that say who or which, and so matter by their place.
    private static let pointingWords: Set<String> = [
        "i", "you", "we", "he", "she", "they", "them", "me", "us", "my", "your", "our", "this", "that", "these", "those",
        "here", "there", "for", "from", "with"
    ]

    /// Where one clause ends and the next begins.
    private static let clauseWords: Set<String> = [
        "and", "but", "or", "so", "then", "because", "while", "if", "though", "although", "when", "unless", "until"
    ]

    /// Some of these are spelled much alike, and are still never one another misheard.
    private static let dates: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "yesterday", "today", "tomorrow", "tonight",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"
    ]

    /// What "don't" and the like stand for, without their apostrophe as some models write
    /// them, so that one device's "can't" is the other's "cannot", and "gonna" is "going to".
    private static let contractions: [String: [String]] = {
        var result = [
            "cannot": ["can", "not"], "cant": ["can", "not"], "wont": ["will", "not"], "shant": ["shall", "not"], "aint": ["is", "not"],
            "gonna": ["going", "to"], "wanna": ["want", "to"], "gotta": ["got", "to"]
        ]
        for verb in ["do", "does", "did", "would", "could", "should", "must", "might", "need", "is", "are", "was", "were", "have", "has", "had"] {
            result[verb + "nt"] = [verb, "not"]
        }
        let numbers = ["two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"]
        for (index, number) in numbers.enumerated() { result[number] = [String(index + 2)] }
        return result
    }()

    private static let negatingPrefixes: Set<String> = ["un", "dis", "in", "im", "il", "ir", "non"]

    /// Whether `prefix` turns `stem` around. A short stem is more often chance: "unit" has
    /// nothing to do with "it", nor "into" with "to". Most that "un" goes with are real, and
    /// few of the others.
    private static func isNegated(_ stem: String, by prefix: String) -> Bool {
        if stem.count >= 4 { return !chanceNegations.contains(prefix + stem) }
        switch prefix {
        case "un": return stem.count >= 2 && !["it", "ion", "der", "til", "to", "cle"].contains(stem)
        case "dis": return ["arm", "own", "use", "bar"].contains(stem)
        case "in": return stem == "apt"
        default: return false
        }
    }

    /// Longer words that only look turned around: an "invoice" is not the opposite of a "voice".
    private static let chanceNegations: Set<String> = [
        "invoice", "invoices", "inform", "informed", "informs", "information", "inside", "income", "incoming", "indeed", "instead",
        "install", "installed", "installs", "intake", "intent", "intents", "intend", "intends", "intended", "intense", "intention",
        "invent", "invented", "invents", "invest", "invested", "invests", "increase", "increased", "increases", "inland", "indoor",
        "indoors", "inbound", "inline", "input", "inputs", "insight", "insights", "instance", "instances", "instant", "interest",
        "intern", "interns", "internal", "import", "imports", "imported", "important", "impact", "impacts", "impress", "impressed",
        "improve", "improved", "improves", "impart", "implant", "display", "displays", "displayed", "discount", "discounts", "discounted",
        "discover", "discovered", "discovers", "discuss", "dispatch", "dispatched", "dispose", "distance", "distant", "district",
        "disease", "disk", "unless", "union", "under", "until"
    ]

    /// Words that decide something about what is named next to them, and their opposites.
    private static let decidingSides = [
        ("approve approves approved approving approval accept accepts accepted accepting acceptance",
         "reject rejects rejected rejecting rejection deny denies denied denying denial decline declines declined declining"),
        ("confirm confirms confirmed confirming", "cancel cancels canceled cancelled canceling cancelling"),
        ("allow allows allowed allowing",
         "block blocks blocked blocking deny denies denied denying forbid forbids forbade forbidden forbidding"),
        ("enable enables enabled enabling", "disable disables disabled disabling"),
        ("agree agrees agreed agreeing", "disagree disagrees disagreed disagreeing"),
        ("remember remembers remembered remembering", "forget forgets forgot forgotten forgetting"),
        ("buy buys bought buying", "sell sells sold selling"),
        ("pay pays paid paying", "refund refunds refunded refunding"),
        ("include includes included including", "exclude excludes excluded excluding"),
        ("add adds added adding", "remove removes removed removing delete deletes deleted deleting"),
        ("keep keeps kept keeping",
         "drop drops dropped dropping delete deletes deleted deleting remove removes removed removing"),
        ("start starts started starting", "stop stops stopped stopping"),
        ("open opens opened opening", "close closes closed closing"),
        ("lock locks locked locking", "unlock unlocks unlocked unlocking"),
        ("increase increases increased increasing raise raises raised raising",
         "decrease decreases decreased decreasing reduce reduces reduced reducing lower lowers lowered lowering"),
        ("pass passes passed passing", "fail fails failed failing"),
        ("ship ships shipped shipping", "hold holds held holding delay delays delayed delaying"),
        ("win wins won winning", "lose loses lost losing"),
        ("activate activates activated activating", "deactivate deactivates deactivated deactivating")
    ]

    /// Opposites that are in many sentences without deciding anything.
    private static let otherSides = [
        ("hire hires hired hiring", "fire fires fired firing"),
        ("on", "off"), ("up", "down"), ("more", "less fewer"), ("before", "after"), ("true", "false"),
        ("right", "wrong left"), ("good", "bad")
    ]

    private static let decisions = Set(decidingSides.flatMap { "\($0.0) \($0.1)".split(separator: " ").map(String.init) })

    /// For each word those that say the opposite.
    private static let opposites: [String: Set<String>] = {
        var result: [String: Set<String>] = [:]
        for (one, other) in decidingSides + otherSides {
            let (ones, others) = (one.split(separator: " ").map(String.init), other.split(separator: " ").map(String.init))
            for word in ones { result[word, default: []].formUnion(others) }
            for word in others { result[word, default: []].formUnion(ones) }
        }
        return result
    }()
}
