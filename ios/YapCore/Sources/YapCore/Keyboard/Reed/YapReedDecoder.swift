import CoreGraphics
import Foundation

/// One tap of a word being typed on Reed.
public struct YapReedTap: Equatable, Sendable {
    /// Where the finger came down, in the keyboard view's points.
    public var point: CGPoint
    /// The letter the Loupe pinned, `a` to `z`. The word has exactly this letter here.
    public var pinned: Character?

    public init(_ point: CGPoint) {
        self.point = point
    }

    /// A letter chosen in the Loupe, either case. Anything but `a` to `z` is not a letter Reed
    /// can pin: `nil`.
    public init?(pinned letter: Character, at point: CGPoint = .zero) {
        guard let index = YapEnglishLetterModel.index(of: letter) else { return nil }
        self.point = point
        pinned = Character(UnicodeScalar(UInt8(97 + index)))
    }
}

/// One word some taps could have been.
public struct YapReedCandidate: Equatable, Sendable {
    /// The word as the lexicon writes it. Shift is applied by whoever types it.
    public var word: String
    /// Higher is likelier, in natural logarithms. Only comparable within one decode.
    public var score: Double
    /// Taps taken as slipped, extra, missing or swapped. A missed double counts as one.
    public var edits: Int
    /// The letters as they were tapped, in no list: what is left when no word fits.
    public var isLiteral: Bool

    public init(word: String, score: Double, edits: Int = 0, isLiteral: Bool = false) {
        self.word = word
        self.score = score
        self.edits = edits
        self.isLiteral = isLiteral
    }
}

/// What a run of taps was read as.
public struct YapReedDecode: Equatable, Sendable {
    /// Likeliest first. Never empty once there is a tap.
    public var candidates: [YapReedCandidate]
    /// The pinned letters, and the nearest letter to every other tap.
    public var literal: String
    /// How far the first word is ahead of the second, in natural logarithms: at 1.1 it is three
    /// times as likely. Infinite when there is no second.
    public var confidenceGap: Double

    public static let empty = YapReedDecode(candidates: [], literal: "", confidenceGap: .infinity)

    /// The first word was a close call, and worth a glance: play autocorrect's double tick
    /// (`YapTellSignal.autocorrectDoubleTick`).
    ///
    /// Every word on Reed is a correction of sorts. Ticking for each would say nothing, so it
    /// ticks for the ones that may well be wrong.
    public var shouldPlayConfidenceTick: Bool {
        candidates.count > 1 && confidenceGap < YapReedDecoder.confidentGap
    }

    /// The words for `YapTypingSessionCoordinator.handleReed(candidates:now:)`: the first goes
    /// in, the others are offered in the bar.
    public var reedCommitCandidates: [String] { candidates.map(\.word) }
}

/// Reads taps on the Reed strip as a word, one tap at a time.
///
/// It keeps the 48 likeliest ways the taps so far can begin a word and takes each a letter
/// further with every tap, so a tap costs the same however long the word is. What it kept for
/// each earlier tap stays on a stack: Delete drops the top and is done.
///
/// Every cost is a natural logarithm of how unlikely something is: a thumb that far from the
/// letter, a word that rare, a letter left out. They simply add up, and the word with the least
/// is the likeliest.
///
/// When the word is finished it is read once more, with all the taps in hand. The beam's words
/// are joined by any that start and end about where the taps did, by what tends to follow the
/// word before, and by what was said. The best 64 are laid against the taps letter by letter,
/// and there the user's own habits have their say.
///
/// Pure arithmetic on a few kilobytes; no model, no file, no thread of its own.
public struct YapReedDecoder: Sendable {
    /// Ways the taps can begin a word that are kept after each tap.
    public static let beamWidth = 48
    /// Words that get the closer look when a word is finished.
    public static let shortlistLimit = 64
    /// The most taps in a word. One longer than any word there is.
    public static let maximumTaps = YapReedLexiconIndex.maximumKeys + 1
    /// Under this the first word is a close call: less than about four times as likely.
    public static let confidentGap = 1.4

    enum Weight {
        /// One unit of `YapKeyboardEditDistance`'s costs, in natural logarithms. Fitted to
        /// synthetic taps: lower, and words tapped in full are read as others with a mistake
        /// in them; higher, and real mistakes are no longer put right.
        static let edit = 9.0
        static let missing = Float(YapKeyboardEditDistance.insertionOrDeletionCost * edit)
        static let extra = missing
        static let swapped = Float(YapKeyboardEditDistance.transpositionCost * edit)
        /// A double tapped once, or a single letter tapped twice. Cheap enough for
        /// "helo" to be "hello", though "help" is one key away, and no cheaper: words tapped in
        /// full pay for it.
        static let double = Float(0.23 * edit)
        /// The most one tap counts for, however far off it was. Counted as an edit.
        static let slip = Float(YapKeyboardEditDistance.distantSubstitutionCost * edit)
        /// `YapGlideLexicon.prior` is a logarithm already.
        static let prior: Float = 1.0
        /// One unit of `YapGlideContext.followers`.
        static let context = 0.85
        /// One unit of `YapGlidePersonalizing`'s boosts and corrections. The glide decoder's
        /// scores are pressed together, so its units are worth more here.
        static let personal = 2.5
        /// How unlikely the first and the last tap may make a word's own first and last letter
        /// for the word still to be looked at when nothing else brought it up.
        static let bucketReach: Float = 7
    }

    /// The most taps that may be wrong in a word of this many taps: none, one or two, as
    /// `YapKeyboardEditDistance.editLimit` allows autocorrect.
    static func editBudget(taps: Int) -> Int {
        let limit = YapKeyboardEditDistance.editLimit(forLength: taps)
        return limit <= 0.2 ? 0 : (limit < 1.25 ? 1 : 2)
    }

    // MARK: What it reads with

    public let geometry: YapReedGeometry
    /// Where to look for words: the language's, and the user's own. Set before the first tap.
    public private(set) var indexes: [YapReedLexiconIndex]
    /// Where this user's taps land. A change counts from the next tap.
    public var touchModel: YapReedTouchModel
    /// What is known of the words this user types. Its thumb drift is the full deck's, and is
    /// not read here.
    public var personalization: (any YapGlidePersonalizing)?
    /// The word before the cursor, if it is known.
    public var previousWord: String? {
        didSet { if previousWord != oldValue { followers = YapGlideContext.followers(of: previousWord) } }
    }
    /// What was just said, while a dictated word is being typed again.
    public var voice: YapReedVoiceFusionContext?

    private var followers: [String: Double] = [:]

    public init(
        geometry: YapReedGeometry,
        indexes: [YapReedLexiconIndex] = [.english],
        touchModel: YapReedTouchModel = .neutral,
        personalization: (any YapGlidePersonalizing)? = nil
    ) {
        self.geometry = geometry
        self.indexes = [.singleLetters] + indexes.filter { $0.count > 0 }.prefix(Int(UInt8.max) - 1)
        self.touchModel = touchModel
        self.personalization = personalization
        beams = [Self.start(self.indexes)]
    }

    /// A decoder for this user, as `YapGlideDecoder.personal` makes one: the language's words,
    /// names and learned terms, and the words they type that the language's list lacks. A name
    /// that is also an everyday word is left to the language's list, as it is there.
    public static func personal(
        geometry: YapReedGeometry,
        language: YapReedLexiconIndex = .english,
        terms: [String] = [],
        model: YapPersonalKeyboardModel?,
        touchModel: YapReedTouchModel = .neutral
    ) -> YapReedDecoder {
        var own = terms.filter { YapGlideLexicon.shouldKeepUserTerm($0) }
        for word in model?.frequentWords(limit: YapGlideDecoder.maximumPersonalWords) ?? [] where !language.contains(word) {
            own.append(word)
        }
        return YapReedDecoder(
            geometry: geometry, indexes: [language, YapReedLexiconIndex(userWords: own)],
            touchModel: touchModel, personalization: model
        )
    }

    /// Reads against another set of words from now on. The word being typed starts over with
    /// the taps it has.
    public mutating func setIndexes(_ indexes: [YapReedLexiconIndex]) {
        self.indexes = [.singleLetters] + indexes.filter { $0.count > 0 }.prefix(Int(UInt8.max) - 1)
        let taps = taps
        removeAll()
        for tap in taps { append(tap) }
    }

    // MARK: The taps

    /// The taps of the word being typed.
    public private(set) var taps: [YapReedTap] = []
    public var isEmpty: Bool { taps.isEmpty }

    /// What each letter would cost at each tap, 26 to a tap.
    private var costs: [Float] = []
    /// What the beam held before the first tap and after each one.
    private var beams: [[State]]

    /// One way the taps so far can begin a word.
    struct State: Sendable {
        var low: Int32
        var high: Int32
        var depth: Int32
        /// What the taps cost, and the edits.
        var cost: Float
        /// That and the least any word from here on costs for being uncommon.
        var bound: Float
        var index: UInt8
        var edits: UInt8
        /// The last letter. 26 before there is one.
        var letter: UInt8
    }

    private static func start(_ indexes: [YapReedLexiconIndex]) -> [State] {
        indexes.enumerated().map { place, index in
            State(low: 0, high: Int32(index.count), depth: 0, cost: 0, bound: 0, index: UInt8(place), edits: 0, letter: 26)
        }
    }

    /// Takes in a tap. Returns `false`, with nothing changed, for one that is nowhere or that no
    /// word is long enough for.
    @discardableResult
    public mutating func append(_ tap: YapReedTap) -> Bool {
        guard taps.count < Self.maximumTaps else { return false }
        if let pinned = tap.pinned, let letter = YapEnglishLetterModel.index(of: pinned) {
            costs.append(contentsOf: (0..<26).map { $0 == letter ? 0 : .infinity })
        } else {
            guard tap.pinned == nil, tap.point.x.isFinite, tap.point.y.isFinite else { return false }
            costs.append(contentsOf: geometry.costs(at: tap.point, model: touchModel))
        }
        taps.append(tap)
        beams.append(advance())
        return true
    }

    @discardableResult
    public mutating func append(_ point: CGPoint) -> Bool { append(YapReedTap(point)) }

    /// Delete: the last tap never happened. Nothing is worked out again.
    @discardableResult
    public mutating func removeLast() -> YapReedTap? {
        guard let tap = taps.popLast() else { return nil }
        costs.removeLast(26)
        beams.removeLast()
        return tap
    }

    /// The word is typed, or given up. A copy made before is how to have it back.
    public mutating func removeAll() {
        taps.removeAll(keepingCapacity: true)
        costs.removeAll(keepingCapacity: true)
        beams = [Self.start(indexes)]
    }

    /// How many states are kept for each tap so far. For the tests.
    var beamSizes: [Int] { beams.map(\.count) }

    // MARK: One tap further

    /// The likeliest states so far, with the one to beat always at hand.
    private struct Beam {
        var states: [State] = []
        /// What a state has to cost less than to be let in.
        var limit = Float.infinity
        private var worst = 0

        init() { states.reserveCapacity(YapReedDecoder.beamWidth) }

        mutating func offer(_ state: State) {
            guard state.bound < limit else { return }
            for place in states.indices
            where states[place].low == state.low && states[place].depth == state.depth
                && states[place].high == state.high && states[place].index == state.index {
                // Two ways to the same letters: only the better can come out ahead.
                guard state.cost < states[place].cost else { return }
                states[place] = state
                if place == worst { findWorst() }
                return
            }
            if states.count < YapReedDecoder.beamWidth {
                states.append(state)
                if states.count == YapReedDecoder.beamWidth { findWorst() }
            } else {
                states[worst] = state
                findWorst()
            }
        }

        private mutating func findWorst() {
            guard states.count == YapReedDecoder.beamWidth else { return }
            worst = 0
            for place in 1..<states.count where states[place].bound > states[worst].bound { worst = place }
            limit = states[worst].bound
        }
    }

    /// Where the beam goes with the tap just added.
    private func advance() -> [State] {
        let tap = taps.count - 1
        let isPinned = taps[tap].pinned != nil
        // How long the word will be is not known yet. A second mistake is only for long ones.
        let budget: UInt8 = tap == 0 ? 0 : (taps.count >= 7 ? 2 : 1)
        var beam = Beam()
        costs.withUnsafeBufferPointer { all in
            let here = UnsafeBufferPointer(rebasing: all[(tap * 26)...])
            // The likeliest first: they set the bar, and most of the rest is over it.
            for state in beams[tap].sorted(by: { $0.bound < $1.bound }) {
                if state.bound >= beam.limit { break }
                let index = indexes[Int(state.index)]
                let least = state.bound - state.cost
                let mayErr = state.edits < budget

                // The tap was one too many.
                if mayErr, !isPinned {
                    var cost = Weight.extra
                    if state.letter < 26 { cost = min(cost, Weight.double + here[Int(state.letter)]) }
                    var next = state
                    next.cost += cost
                    next.bound += cost
                    next.edits += 1
                    beam.offer(next)
                }

                var low = index.endOfWords(in: .init(low: state.low, high: state.high, depth: state.depth))
                while low < state.high {
                    let letter = index.keys[Int(index.starts[Int(low)] + state.depth)]
                    let high = index.endOfBranch(from: low, high: state.high, depth: state.depth, key: letter)
                    defer { low = high }

                    // The tap was for this letter.
                    var cost = here[Int(letter)]
                    var edits = state.edits
                    if cost > Weight.slip {
                        cost = mayErr && !isPinned ? Weight.slip : .infinity
                        edits += 1
                    }
                    if state.cost + cost + least < beam.limit {
                        let total = state.cost + cost
                        beam.offer(State(
                            low: low, high: high, depth: state.depth + 1, cost: total,
                            bound: total + Weight.prior * index.leastPrior(low, high),
                            index: state.index, edits: edits, letter: letter
                        ))
                    }

                    // This letter was left out, and the tap was for the one after it.
                    guard mayErr else { continue }
                    let missing = state.cost + (letter == state.letter ? Weight.double : Weight.missing)
                    if missing + least < beam.limit {
                        pass(over: letter, low: low, high: high, at: state.depth + 1, in: index, place: state.index) { second, low, high in
                            offer(second, low, high, missing + here[Int(second)], state, index, to: &beam)
                        }
                    }
                }
            }

            // The last two taps came in the wrong order.
            guard tap >= 1, budget > 0, !isPinned, taps[tap - 1].pinned == nil else { return }
            let before = UnsafeBufferPointer(rebasing: all[((tap - 1) * 26)..<(tap * 26)])
            for state in beams[tap - 1] {
                let least = state.bound - state.cost
                guard state.edits < budget, state.bound + Weight.swapped < beam.limit else { continue }
                let index = indexes[Int(state.index)]
                var low = index.endOfWords(in: .init(low: state.low, high: state.high, depth: state.depth))
                while low < state.high {
                    let letter = index.keys[Int(index.starts[Int(low)] + state.depth)]
                    let high = index.endOfBranch(from: low, high: state.high, depth: state.depth, key: letter)
                    defer { low = high }
                    let first = state.cost + Weight.swapped + here[Int(letter)]
                    guard first + least < beam.limit else { continue }
                    pass(over: letter, low: low, high: high, at: state.depth + 1, in: index, place: state.index) { second, low, high in
                        guard second != letter else { return }
                        offer(second, low, high, first + before[Int(second)], state, index, to: &beam)
                    }
                }
            }
        }
        return beam.states
    }

    /// Every letter that can come after `letter`, with the words it leaves.
    @inline(__always)
    private func pass(
        over letter: UInt8, low: Int32, high: Int32, at depth: Int32, in index: YapReedLexiconIndex, place: UInt8,
        _ visit: (_ second: UInt8, _ low: Int32, _ high: Int32) -> Void
    ) {
        var inner = index.endOfWords(in: .init(low: low, high: high, depth: depth))
        while inner < high {
            let second = index.keys[Int(index.starts[Int(inner)] + depth)]
            let end = index.endOfBranch(from: inner, high: high, depth: depth, key: second)
            visit(second, inner, end)
            inner = end
        }
    }

    /// A state two letters on from `state`, by way of one edit.
    @inline(__always)
    private func offer(
        _ second: UInt8, _ low: Int32, _ high: Int32, _ total: Float, _ state: State, _ index: YapReedLexiconIndex,
        to beam: inout Beam
    ) {
        guard total + (state.bound - state.cost) < beam.limit else { return }
        beam.offer(State(
            low: low, high: high, depth: state.depth + 2, cost: total,
            bound: total + Weight.prior * index.leastPrior(low, high),
            index: state.index, edits: state.edits + 1, letter: second
        ))
    }

    // MARK: Reading

    /// The words the taps so far could be, for the bar while the word is being typed. Quicker
    /// than `finalize` and a little less sure.
    public func preview(limit: Int = 3) -> YapReedDecode { decode(limit: limit, isFinal: false) }

    /// The word, now that it is finished.
    public func finalize(limit: Int = 3) -> YapReedDecode { decode(limit: limit, isFinal: true) }

    private struct Entry {
        var index: YapReedLexiconIndex
        var slot: Int
        /// What it costs at a glance, with what is known of the word itself.
        var cost: Float
    }

    private func decode(limit: Int, isFinal: Bool) -> YapReedDecode {
        guard !taps.isEmpty, limit > 0 else { return .empty }
        let literal = literal
        var results: [YapReedCandidate] = []
        for entry in shortlist(isFinal: isFinal) {
            guard let fit = align(entry.index, entry.slot) else { continue }
            let word = entry.index.word(at: entry.slot)
            results.append(YapReedCandidate(
                word: word, score: -Double(fit.cost) - Double(knownCost(of: word, prior: entry.index.prior(at: entry.slot))),
                edits: fit.edits
            ))
        }
        Self.sort(&results)
        // The same word from two lists counts once, the way the better one has it.
        var seen = Set<String>()
        results = results.filter { seen.insert(YapKeyboardEditDistance.normalized($0.word)).inserted }

        // Spelled out in the Loupe from end to end: that is the word, listed or not.
        if taps.allSatisfy({ $0.pinned != nil }) {
            results.removeAll { $0.edits > 0 }
            if !results.contains(where: { $0.word.lowercased() == literal }) {
                results.append(YapReedCandidate(word: literal, score: (results.last?.score ?? 0) - Self.confidentGap, isLiteral: true))
            }
        }
        if let personalization { personalize(&results, with: personalization) }
        if results.isEmpty { results = [YapReedCandidate(word: literal, score: 0, isLiteral: true)] }
        return YapReedDecode(
            candidates: Array(results.prefix(limit)), literal: literal,
            confidenceGap: results.count > 1 ? results[0].score - results[1].score : .infinity
        )
    }

    /// What a word costs before anything was tapped: how rare it is, less what the word before
    /// it and what was said speak for it.
    private func knownCost(of word: String, prior: Float) -> Float {
        var cost = Double(Weight.prior * prior)
        if !followers.isEmpty, let weight = followers[YapGlideContext.key(word)] { cost -= weight * Weight.context }
        if let voice { cost -= voice.gain(for: word) }
        return Float(cost)
    }

    private var literal: String {
        String(taps.indices.map { tap -> Character in
            if let pinned = taps[tap].pinned { return pinned }
            var best = 0
            for letter in 1..<26 where costs[tap * 26 + letter] < costs[tap * 26 + best] { best = letter }
            return Character(UnicodeScalar(UInt8(97 + best)))
        })
    }

    private static func sort(_ results: inout [YapReedCandidate]) {
        results.sort { $0.score != $1.score ? $0.score > $1.score : $0.word < $1.word }
    }

    /// `YapGlideDecoder`'s own weighing, in its own units.
    private func personalize(_ results: inout [YapReedCandidate], with personalization: any YapGlidePersonalizing) {
        guard results.count > 1 else { return }
        let byWord = Dictionary(results.map { ($0.word, $0) }, uniquingKeysWith: { first, _ in first })
        var weighed = results.map { YapGlideCandidate(word: $0.word, score: $0.score / Weight.personal, distance: 0) }
        YapGlideDecoder.personalize(&weighed, with: personalization, previousWord: previousWord)
        results = weighed.compactMap { candidate in
            guard var result = byWord[candidate.word] else { return nil }
            result.score = candidate.score * Weight.personal
            return result
        }
    }

    // MARK: The words worth a close look

    private func shortlist(isFinal: Bool) -> [Entry] {
        let count = taps.count
        let budget = Self.editBudget(taps: count)
        var entries: [Entry] = []
        var seen = Set<Int>()
        func add(_ index: YapReedLexiconIndex, _ place: Int, _ slot: Int, _ cost: Float) {
            guard cost < .infinity, seen.insert(place << 20 | slot).inserted else { return }
            entries.append(Entry(index: index, slot: slot, cost: cost))
        }

        // What the beam ends on.
        for state in beams[count] {
            let index = indexes[Int(state.index)], place = Int(state.index)
            let node = YapReedLexiconIndex.Node(low: state.low, high: state.high, depth: state.depth)
            let end = index.endOfWords(in: node)
            for slot in Int(node.low)..<Int(end) {
                add(index, place, slot, state.cost + knownCost(of: index.word(at: slot), prior: index.prior(at: slot)))
            }
            // The last letter may be the one that was left out.
            guard Int(state.edits) < budget else { continue }
            var low = end
            while low < node.high {
                let letter = index.keys[Int(index.starts[Int(low)] + node.depth)]
                let high = index.endOfBranch(from: low, high: node.high, depth: node.depth, key: letter)
                let missing = letter == state.letter ? Weight.double : Weight.missing
                let words = index.endOfWords(in: .init(low: low, high: high, depth: node.depth + 1))
                for slot in Int(low)..<Int(words) {
                    let known = knownCost(of: index.word(at: slot), prior: index.prior(at: slot))
                    add(index, place, slot, state.cost + missing + known)
                }
                low = high
            }
        }

        // What was said, whether or not a list has it.
        if let voice {
            for slot in 0..<voice.index.count where abs(voice.index.length(of: slot) - count) <= 1 {
                let known = knownCost(of: voice.index.word(at: slot), prior: voice.index.prior(at: slot))
                add(voice.index, indexes.count, slot, glance(voice.index, slot, budget: budget) + known)
            }
        }

        if isFinal {
            // What tends to follow the word before.
            for word in followers.keys {
                guard let keys = YapReedLexiconIndex.tapKeys(of: word), abs(keys.count - count) <= 1 else { continue }
                for (place, index) in indexes.enumerated() {
                    for slot in index.slots(for: keys) {
                        add(index, place, slot, glance(index, slot, budget: budget)
                            + knownCost(of: index.word(at: slot), prior: index.prior(at: slot)))
                    }
                }
            }
            rescue(budget: budget, add)
        }

        guard entries.count > Self.shortlistLimit else { return entries }
        entries.sort { $0.cost < $1.cost }
        return Array(entries.prefix(Self.shortlistLimit))
    }

    /// Words that start and end about where the taps did, whatever the beam made of the middle.
    private func rescue(budget: Int, _ add: (YapReedLexiconIndex, Int, Int, Float) -> Void) {
        let count = taps.count
        guard count > 1 else { return }
        let last = (count - 1) * 26
        let firsts = (0..<26).filter { costs[$0] <= Weight.bucketReach }
        let lasts = (0..<26).filter { costs[last + $0] <= Weight.bucketReach }
        // The best costs so far, the dearest of them being what the next has to beat.
        var best = [Float](repeating: .infinity, count: Self.shortlistLimit)
        var dearest = 0
        for (place, index) in indexes.enumerated() {
            for first in firsts {
                for final in lasts {
                    let ends = costs[first] + costs[last + final]
                    let bucket = first * 26 + final
                    var item = Int(index.bucketStarts[bucket])
                    let end = Int(index.bucketStarts[bucket + 1])
                    while item < end {
                        let slot = Int(index.bucketSlots[item])
                        item += 1
                        let prior = index.prior(at: slot) * Weight.prior
                        // The commonest are first. A step of rounding is all they may be out by.
                        if ends + prior > best[dearest] + 0.05 { break }
                        guard abs(index.length(of: slot) - count) <= 1 else { continue }
                        let cost = glance(index, slot, budget: budget) + prior
                        guard cost < best[dearest] else { continue }
                        best[dearest] = cost
                        for place in best.indices where best[place] > best[dearest] { dearest = place }
                        add(index, place, slot, cost - prior + knownCost(of: index.word(at: slot), prior: index.prior(at: slot)))
                    }
                }
            }
        }
    }

    /// What a word within one letter of the taps' length costs, with the one letter that is
    /// missing or extra wherever it does least harm. No swaps, and no second mistake.
    private func glance(_ index: YapReedLexiconIndex, _ slot: Int, budget: Int) -> Float {
        let count = taps.count, length = index.length(of: slot)
        let letters = index.keys + Int(index.starts[slot])
        return costs.withUnsafeBufferPointer { costs in
            func cost(_ tap: Int, _ letter: Int) -> Float {
                let cost = costs[tap * 26 + Int(letters[letter])]
                return cost > Weight.slip && budget > 0 && taps[tap].pinned == nil ? Weight.slip : cost
            }
            if length == count {
                var total: Float = 0
                for tap in 0..<count { total += cost(tap, tap) }
                return total
            }
            guard budget > 0 else { return .infinity }
            // `straight` is before the odd one out, `shifted` after it.
            var straight: Float = 0, shifted = Float.infinity
            if length == count + 1 {
                for tap in 0..<count {
                    let isDouble = tap > 0 && letters[tap] == letters[tap - 1]
                    shifted = min(shifted, straight + (isDouble ? Weight.double : Weight.missing)) + cost(tap, tap + 1)
                    straight += cost(tap, tap)
                }
                let isDouble = letters[count] == letters[count - 1]
                return min(shifted, straight + (isDouble ? Weight.double : Weight.missing))
            }
            guard length == count - 1 else { return .infinity }
            func extra(_ tap: Int) -> Float {
                guard taps[tap].pinned == nil else { return .infinity }
                return tap > 0 ? min(Weight.extra, Weight.double + costs[tap * 26 + Int(letters[tap - 1])]) : Weight.extra
            }
            for tap in 0..<length {
                let next = min(shifted, straight + extra(tap)) + cost(tap + 1, tap)
                straight += cost(tap, tap)
                shifted = next
            }
            return min(shifted, straight + extra(length))
        }
    }

    // MARK: The close look

    /// The word laid against the taps with every kind of mistake, and no more of them than the
    /// budget has. `nil` when it cannot be done.
    private func align(_ index: YapReedLexiconIndex, _ slot: Int) -> (cost: Float, edits: Int)? {
        let count = taps.count, length = index.length(of: slot)
        let budget = Self.editBudget(taps: count)
        guard abs(count - length) <= budget else { return nil }
        let letters = index.keys + Int(index.starts[slot])
        let row = length + 1, sheet = (count + 1) * row
        // `best[e * sheet + tap * row + letter]`: that many taps and letters done, `e` mistakes.
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: (budget + 1) * sheet) { best in
            best.initialize(repeating: .infinity)
            best[0] = 0
            for edits in 0...budget {
                for tap in 0...count {
                    for letter in max(0, tap - budget)...max(0, min(length, tap + budget)) where letter <= length {
                        let here = edits * sheet + tap * row + letter
                        var cost = best[here]
                        if tap > 0, letter > 0 {
                            let own = costs[(tap - 1) * 26 + Int(letters[letter - 1])]
                            if own <= Weight.slip { cost = min(cost, best[here - row - 1] + own) }
                        }
                        if edits > 0 {
                            let below = here - sheet
                            let isFree = tap > 0 && taps[tap - 1].pinned == nil
                            if isFree, letter > 0 { cost = min(cost, best[below - row - 1] + Weight.slip) }
                            if isFree {
                                var extra = Weight.extra
                                if letter > 0 { extra = min(extra, Weight.double + costs[(tap - 1) * 26 + Int(letters[letter - 1])]) }
                                cost = min(cost, best[below - row] + extra)
                            }
                            if letter > 0 {
                                let isDouble = letter > 1 && letters[letter - 1] == letters[letter - 2]
                                cost = min(cost, best[below - 1] + (isDouble ? Weight.double : Weight.missing))
                            }
                            if isFree, tap > 1, letter > 1, taps[tap - 2].pinned == nil, letters[letter - 1] != letters[letter - 2] {
                                let swapped = costs[(tap - 2) * 26 + Int(letters[letter - 1])]
                                    + costs[(tap - 1) * 26 + Int(letters[letter - 2])]
                                cost = min(cost, best[below - 2 * row - 2] + Weight.swapped + swapped)
                            }
                        }
                        best[here] = cost
                    }
                }
            }
            var found: (cost: Float, edits: Int)?
            for edits in 0...budget {
                let cost = best[edits * sheet + sheet - 1]
                if cost < found?.cost ?? .infinity { found = (cost, edits) }
            }
            return found
        }
    }

    // MARK: Learning

    /// Where each tap of `word` landed, for `YapReedTouchModel.record` once the word stood.
    ///
    /// Only for a word tapped letter for letter. With a tap missing or extra it is a guess
    /// which tap was for which letter, and a guess teaches nothing. A pinned letter is left
    /// out: that finger was not aiming at the strip.
    public func touches(for word: String) -> [YapReedTouch] {
        guard let keys = YapReedLexiconIndex.tapKeys(of: word), keys.count == taps.count else { return [] }
        let unit = Double(geometry.unit)
        return zip(taps, keys).compactMap { tap, key in
            guard tap.pinned == nil else { return nil }
            let center = geometry.centers[Int(key)]
            return YapReedTouch(
                letter: Character(UnicodeScalar(UInt8(97 + key))),
                offset: YapThumbDrift(
                    dx: Double(tap.point.x - center.x) / unit,
                    // On one line there is no row to miss.
                    dy: geometry.isFlat ? 0 : Double(tap.point.y - center.y) / unit
                )
            )
        }
    }
}
