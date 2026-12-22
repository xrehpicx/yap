import CoreGraphics
import Foundation

/// One word a glide could have been.
public struct YapGlideCandidate: Equatable, Sendable {
    /// The word as the lexicon writes it. Shift is applied by whoever types it.
    public var word: String
    /// Higher is likelier. Only comparable within one decode.
    public var score: Double
    /// How far the path is from the word's own, in key widths: zero for a path drawn
    /// exactly through the middle of every key.
    public var distance: Double

    public init(word: String, score: Double, distance: Double) {
        self.word = word
        self.score = score
        self.distance = distance
    }
}

/// Where the letter keys are, for reading a path against them.
public struct YapGlideKeyboardGeometry: Equatable, Sendable {
    /// The middle of each letter's keycap, `a` to `z`, in the keyboard view's points.
    public let centers: [CGPoint]
    /// From the middle of one letter key to the middle of the next: the unit every
    /// distance is measured in, so the same word reads the same on any width of deck.
    public let keyPitch: CGFloat

    public init(centers: [CGPoint], keyPitch: CGFloat) {
        precondition(centers.count == 26, "one centre for each letter")
        self.centers = centers
        self.keyPitch = keyPitch
    }

    /// The letter keys of a laid-out deck. `nil` unless it is the letters layer with all
    /// 26 on it.
    public init?(snapshot: YapKeyLayoutSnapshot) {
        guard snapshot.layer == .letters, !snapshot.isCollapsed else { return nil }
        var centers = [CGPoint](repeating: .zero, count: 26)
        var found = 0
        for key in snapshot.keys where key.isLetter {
            guard let scalar = key.output?.unicodeScalars.first, scalar.value >= 97, scalar.value <= 122
            else { continue }
            centers[Int(scalar.value - 97)] = CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY)
            found += 1
        }
        // `q` and `w` are neighbours on the top row.
        let pitch = centers[22].x - centers[16].x
        guard found == 26, pitch > 1 else { return nil }
        self.centers = centers
        keyPitch = pitch
    }

    /// The straight-line path through the middle of each of `word`'s keys: what a perfect
    /// glide of it would be. Empty for a word that cannot be glided.
    public func idealPath(for word: String) -> [CGPoint] {
        (YapGlideLexicon.keyPath(of: word) ?? []).map { centers[Int($0)] }
    }
}

/// A word the user has put in place of the one a swipe was read as.
public struct YapGlideCorrection: Equatable, Sendable {
    /// What the swipe was read as, lowercased.
    public var predicted: String
    /// What the user wanted, lowercased.
    public var intended: String
    /// What `intended` gains where a swipe would otherwise be read as `predicted`.
    public var bonus: Double

    public init(predicted: String, intended: String, bonus: Double) {
        self.predicted = predicted
        self.intended = intended
        self.bonus = bonus
    }
}

/// What the decoder may know of the person swiping. `YapPersonalKeyboardModel` is one.
public protocol YapGlidePersonalizing: Sendable {
    /// Where this user's thumbs land on each key.
    var glideThumbDrift: YapThumbDriftProfile { get }
    /// What each of `words` gains, in the decoder's units: one number for each, in order.
    func glideBoosts(for words: [String], after previousWord: String?) -> [Double]
    /// The corrections this user has made to any of `predicted`, which are lowercased.
    func glideCorrections(forPredicted predicted: Set<String>) -> [YapGlideCorrection]
}

/// Reads the path of a finger across the letter keys as a word.
///
/// Only words that start near where the finger came down and end near where it lifted are
/// looked at, a couple of thousand of the list. Each is scored in two passes. The first is
/// cheap: how far the path keeps from the word's keys, whether it comes by them at about the
/// right point of its way, and how long it is. The best of those get the closer look, in
/// which the path is laid over the word's own with some give, so that a corner cut short, a
/// loop, or a stretch drawn slowly is still compared with the stroke it was meant for. There
/// it counts both where the finger was and which way it was going. How common a word is, and
/// what the word before it leads to, settle what the geometry leaves open.
///
/// The weights were fitted to 15,000 swipes real people made on their phones (the MIT
/// licensed swipe.futo.org recordings) and checked on 23,000 by other people. A few hundred
/// of those are in the tests, as `YapGlideRealSwipes`.
///
/// Pure arithmetic on a few kilobytes of scratch memory: no model, no file, no thread of
/// its own. A decode takes well under a millisecond in a release build.
public struct YapGlideDecoder: Sendable {
    /// How many points both paths are resampled to for the close comparison.
    static let sampleCount = 28
    /// How far apart along their ways two points may be and still be compared, in samples.
    static let sampleSlack = 8
    /// A word may start on a key this close to where the finger came down, in key widths. A
    /// thumb starts within 0.7 of its key 19 times in 20. What it misses by is held against
    /// the word, gently at first; this only bounds the search.
    public static let startKeyReach = 1.5
    /// The same for where it lifts. A thumb is much less careful there: 1.1 is ordinary.
    public static let endKeyReach = 2.0
    /// How many of the cheaply scored words get the closer look. The word that was meant is
    /// among them 199 times in 200.
    public static let shortlistLimit = 64
    /// A path further than this from every word, in key widths, is read as no word at all.
    public static let maximumDistance = 0.95
    /// A slide no longer than this, in key widths, is one key to the next or the one
    /// after. It is only a word when it starts and ends close to that word's own first and
    /// last keys: "a" to "s" is "as", and "q" to "w" is a finger that slipped onto "w".
    public static let shortSlideLength = 1.8
    public static let shortSlideEndReach = 1.45

    /// What each part of the first pass counts for. Distances are squared key widths.
    enum Glance {
        static let startX = 4.2, startY = 5.0
        static let endX = 1.55, endY = 3.0
        /// The keys the path keeps furthest from, and all of them together.
        static let worstKey = 2.25, everyKey = 0.3
        /// How far along the path a key is passed, against how far along the word it is.
        static let order = 18.0, orderLimit = 0.09
        static let length = 12.7
        static let prior = 0.88
    }

    /// What each part of the close look counts for, in units of the score.
    enum Weight {
        /// How far the finger was from where the word has it, squared, and how much more
        /// that counts for each key width of the path: a long path says more.
        static let place = 1.03, placePerKeyWidth = 0.047
        /// How differently the two were heading: 0 the same way, 2 the opposite.
        static let heading = 3.14, headingPerKeyWidth = 0.21
        static let evidenceTravelLimit = 20.0
        static let startX = 0.77, startY = 0.96
        static let endX = 0.255, endY = 0.425
        /// Each sharp turn of the path that is at none of the word's keys.
        static let corner = 0.235
        /// A path shorter than the word's own. A longer one is only a hand that overshoots.
        static let short = 2.68
        /// One unit of `YapGlideLexicon.prior`: how much commoner another word is.
        static let prior = 0.25
        /// One unit of `YapGlideContext.weight`: how much likelier the word before makes it.
        static let context = 0.176
    }
    /// The first of what is wrong with a path counts for more than the last: a word it is
    /// drawn through with care is set well apart from the next key's, and one it misses by a
    /// lot is not much worse for being missed by more.
    static func judged(_ cost: Double) -> Double {
        1.6 * 2.2 * log(1 + cost / 2.2)
    }

    /// How much a difference in heading counts while the two paths are being laid over each
    /// other, against a squared key width.
    static let headingInWarp = 0.12
    /// The furthest one point can count for, squared: a slip is a slip, however far it went.
    static let placeLimit = 4.0

    /// What a word gains that `YapNextWordTable` expects after the previous one.
    static let followerBonus = 0.55
    /// The most a word gains for being one this user types. Enough to settle a close call.
    static let maximumPersonalBoost = 1.0
    /// The most a word gains for having been put in another's place. A path drawn clearly
    /// through the other word's keys still reads as that word.
    public static let maximumCorrectionBonus = 2.4
    /// How far behind the word that went in another may be and still be offered beside it,
    /// for a word of this `YapGlideLexicon.prior`. An everyday word is worth offering for a
    /// path that only leans its way. A rare one has to fit nearly as well as the word that
    /// went in: an empty place in the bar is better than a word nobody could have meant.
    static func alternateReach(prior: Float) -> Double {
        min(max(1.8 - 0.75 * (Double(prior) - 3.7), 0.5), 1.8)
    }

    /// The lexicons to read from: the language's, and the user's own words.
    public var lexicons: [YapGlideLexicon]
    /// What has been learned from this user's own swipes. Without it every path is read
    /// the same way for everyone.
    public var personalization: (any YapGlidePersonalizing)?

    public init(lexicons: [YapGlideLexicon] = [.english], personalization: (any YapGlidePersonalizing)? = nil) {
        self.lexicons = lexicons
        self.personalization = personalization
    }

    /// The words `path` could be, likeliest first.
    ///
    /// - Parameters:
    ///   - path: Where the finger went, in the keyboard view's points.
    ///   - previousWord: The word before the cursor, if it is known: a word that usually
    ///     follows it is preferred a little.
    ///   - limit: The most candidates to return.
    public func decode(
        path: [CGPoint],
        geometry: YapGlideKeyboardGeometry,
        previousWord: String? = nil,
        limit: Int = 3
    ) -> [YapGlideCandidate] {
        guard limit > 0 else { return [] }
        let geometry = personalization.map { geometry.adapted(by: $0.glideThumbDrift) } ?? geometry
        guard let stroke = YapGlideStroke(path: path, geometry: geometry) else { return [] }

        let followers = YapGlideContext.followers(of: previousWord)
        var results: [YapGlideCandidate] = []
        let shortlist = shortlist(for: stroke)
        results.reserveCapacity(shortlist.count)
        var bench = YapGlideBench()
        var reach: [String: Double] = [:]
        for entry in shortlist {
            let lexicon = lexicons[entry.lexicon]
            let evidence = bench.compare(stroke, with: lexicon, word: entry.word)
            guard evidence.distance <= Self.maximumDistance else { continue }
            let text = lexicon.words[entry.word]
            var score = -Self.judged(evidence.cost) - Double(lexicon.prior[entry.word]) * Weight.prior
            if !followers.isEmpty, let weight = followers[YapGlideContext.key(text)] {
                score += weight * Weight.context
            }
            results.append(YapGlideCandidate(word: text, score: score, distance: evidence.distance))
            reach[text] = Self.alternateReach(prior: lexicon.prior[entry.word])
        }

        Self.sort(&results)
        if let personalization {
            Self.personalize(&results, with: personalization, previousWord: previousWord)
        }
        var unique: [YapGlideCandidate] = []
        var seen = Set<String>()
        for candidate in results where seen.insert(candidate.word.lowercased()).inserted {
            if let best = unique.first, best.score - candidate.score > reach[candidate.word] ?? 0 { continue }
            unique.append(candidate)
            if unique.count == limit { break }
        }
        return unique
    }

    // MARK: First pass

    struct Entry {
        var lexicon: Int
        var word: Int
        var cost: Double
    }

    /// The words worth a close look, in no order.
    func shortlist(for stroke: YapGlideStroke) -> [Entry] {
        let firstKeys = stroke.keys(within: Self.startKeyReach, ofX: stroke.startX, y: stroke.startY)
        let lastKeys = stroke.keys(within: Self.endKeyReach, ofX: stroke.endX, y: stroke.endY)
        let isShortSlide = stroke.length <= Self.shortSlideLength
        let logLength = log(stroke.length + 0.6)

        // The best so far as a heap with the worst of them on top: most words are turned
        // away by one comparison with it.
        var heap = YapGlideHeap(capacity: Self.shortlistLimit)
        stroke.withKeys { keys in
            for (lexiconIndex, lexicon) in lexicons.enumerated() {
                lexicon.keys.withUnsafeBufferPointer { allKeys in
                lexicon.keyStart.withUnsafeBufferPointer { keyStart in
                lexicon.bucketItems.withUnsafeBufferPointer { items in
                lexicon.prior.withUnsafeBufferPointer { priors in
                    for first in firstKeys {
                        let sx = stroke.startX - keys.x[first], sy = stroke.startY - keys.y[first]
                        let startCost = Glance.startX * sx * sx + Glance.startY * sy * sy
                        for last in lastKeys {
                            let ex = stroke.endX - keys.x[last], ey = stroke.endY - keys.y[last]
                            if isShortSlide,
                               (sx * sx + sy * sy).squareRoot() + (ex * ex + ey * ey).squareRoot() > Self.shortSlideEndReach {
                                continue
                            }
                            let endsCost = startCost + Glance.endX * ex * ex + Glance.endY * ey * ey
                            let bucket = first * 26 + last
                            var slot = Int(lexicon.bucketStart[bucket])
                            let end = Int(lexicon.bucketStart[bucket + 1])
                            while slot < end {
                                let word = Int(items[slot])
                                slot += 1
                                var cost = endsCost + Glance.prior * Double(priors[word])
                                // The commonest are first in a bucket: the rest cost more still.
                                if cost >= heap.worst { break }
                                let from = Int(keyStart[word]), to = Int(keyStart[word + 1])

                                var length = 0.0
                                var worst = 0.0, sum = 0.0
                                var previous = Int(allKeys[from])
                                var index = from + 1
                                while index < to {
                                    let key = Int(allKeys[index])
                                    length += keys.gap[previous * 26 + key]
                                    if index < to - 1 {
                                        let miss = keys.miss[key]
                                        if miss > worst { worst = miss }
                                        sum += miss < 1 ? miss : 1
                                    }
                                    previous = key
                                    index += 1
                                }
                                cost += Glance.worstKey * worst + Glance.everyKey * sum
                                if cost >= heap.worst { continue }
                                let ratio = logLength - log(length + 0.6)
                                cost += Glance.length * ratio * ratio
                                if cost >= heap.worst { continue }

                                var travelled = 0.0, order = 0.0
                                let scale = length > 0 ? 1 / length : 0
                                previous = first
                                index = from + 1
                                while index < to - 1 {
                                    let key = Int(allKeys[index])
                                    travelled += keys.gap[previous * 26 + key]
                                    // A key passed twice is taken at whichever time suits.
                                    let place = travelled * scale
                                    let one = place - keys.firstVisit[key], two = place - keys.secondVisit[key]
                                    let off = min(one * one, two * two)
                                    order += off < Glance.orderLimit ? off : Glance.orderLimit
                                    previous = key
                                    index += 1
                                }
                                cost += Glance.order * order
                                heap.offer(Entry(lexicon: lexiconIndex, word: word, cost: cost))
                            }
                        }
                    }
                }}}}
            }
        }
        return heap.entries
    }

    // MARK: Personal scoring

    private static func sort(_ results: inout [YapGlideCandidate]) {
        results.sort { $0.score != $1.score ? $0.score > $1.score : $0.word < $1.word }
    }

    /// Weighs the words the geometry allowed by what is known of this user. No word is
    /// added that the path does not fit.
    ///
    /// A correction only counts where the swipe would have been read as the word it
    /// corrects: "pit" put right to "put" says nothing about a swipe that reads as "pout".
    /// It is followed from the winner on, so a correction of a corrected word holds too.
    private static func personalize(
        _ results: inout [YapGlideCandidate],
        with personalization: any YapGlidePersonalizing,
        previousWord: String?
    ) {
        guard results.count > 1 else { return }
        let boosts = personalization.glideBoosts(for: results.map(\.word), after: previousWord)
        for index in results.indices where index < boosts.count && boosts[index].isFinite {
            results[index].score += min(max(boosts[index], 0), maximumPersonalBoost)
        }
        sort(&results)

        let keys = results.map { YapKeyboardEditDistance.normalized($0.word) }
        let corrections = personalization.glideCorrections(forPredicted: Set(keys))
        guard !corrections.isEmpty else { return }
        var winner = 0
        var visited: Set<String> = [keys[0]]
        while true {
            var next: (index: Int, score: Double)?
            for correction in corrections
            where correction.predicted == keys[winner] && correction.bonus.isFinite && !visited.contains(correction.intended) {
                guard let index = keys.firstIndex(of: correction.intended) else { continue }
                let score = results[index].score + min(max(correction.bonus, 0), maximumCorrectionBonus)
                if score > results[winner].score, score > next?.score ?? -.infinity { next = (index, score) }
            }
            guard let next else { break }
            results[next.index].score = next.score
            visited.insert(keys[next.index])
            winner = next.index
        }
        sort(&results)
    }
}
