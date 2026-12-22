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
/// A path is compared with the path each word would make through the middle of its keys.
/// Only words that start near where the finger came down and end near where it lifted are
/// looked at, a few hundred of several thousand. Each is scored in two passes: every one of
/// them cheaply, by shape, start, end and length, and the best of those closely: by how
/// well the path visits each key in turn, how far it strays from the word's strokes, and
/// whether its sharp turns fall on the word's keys. How common a word is settles what the
/// geometry leaves open.
///
/// Pure arithmetic on a few kilobytes of scratch memory: no model, no file, no thread of
/// its own. A decode takes well under a millisecond in a release build.
public struct YapGlideDecoder: Sendable {
    /// How many points both paths are resampled to for the shape comparison.
    public static let sampleCount = 24
    /// A key this close to where the path starts or ends may be the word's first or last,
    /// in key widths: the key itself and the ones round it.
    public static let endKeyReach = 1.15
    /// How many of the cheaply scored words get the closer look.
    public static let shortlistLimit = 24
    /// A path further than this from every word is read as no word at all. Hand-drawn
    /// paths of the right word, sloppy ones included, come in under 1.0.
    public static let maximumDistance = 1.1
    /// A slide no longer than this, in key widths, is one key to the next or the one
    /// after. It is only a word when it starts and ends on that word's own first and last
    /// keys: "a" to "s" is "as", and "q" to "w" is a finger that slipped onto "w".
    public static let shortSlideLength = 1.8
    public static let shortSlideEndReach = 0.9

    // What each part of the comparison counts for. Distances are in key widths. The
    // values were settled against several thousand synthetic glides, tidy and sloppy
    // (`YapGlideDecoderTests`), not against recordings of real fingers.

    /// The two paths, point for point along their length.
    static let shapeWeight = 0.40
    /// How closely the path passes each of the word's keys, in their order.
    static let alignmentWeight = 0.25
    /// How far the path strays from the word's strokes anywhere along it.
    static let coverWeight = 0.35
    /// Where the path starts and ends against the word's first and last keys.
    static let endsWeight = 0.18
    /// How far the path's sharp turns are from any of the word's keys.
    static let cornerWeight = 0.08
    /// A path much longer or shorter than the word's own.
    static let lengthWeight = 0.15
    /// How much one unit of `YapGlideLexicon.prior` counts against the geometry.
    static let priorWeight = 0.25
    /// How far off, in key widths, a path can be drawn and still be an ordinary glide of
    /// the word. Distances are judged against it.
    static let tolerance = 0.36
    /// A long path says more about its word than a short one, so its misses count for
    /// more against how common a word is: this much, and this much more per key width
    /// of travel up to `evidenceTravelLimit`.
    static let evidenceBase = 0.6
    static let evidencePerKeyWidth = 0.12
    static let evidenceTravelLimit = 14.0
    /// What a word the previous one usually leads to gains.
    static let followerBonus = 0.55
    /// The most a word gains for being one this user types. Enough to settle a close call.
    static let maximumPersonalBoost = 1.0
    /// The most a word gains for having been put in another's place. A path drawn clearly
    /// through the other word's keys still reads as that word.
    public static let maximumCorrectionBonus = 2.4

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
        guard path.count >= 2, limit > 0 else { return [] }
        let geometry = personalization.map { geometry.adapted(by: $0.glideThumbDrift) } ?? geometry
        let unit = Double(geometry.keyPitch)

        // Everything from here on is in key widths.
        var keyX = [Double](repeating: 0, count: 26)
        var keyY = [Double](repeating: 0, count: 26)
        for key in 0..<26 {
            keyX[key] = Double(geometry.centers[key].x) / unit
            keyY[key] = Double(geometry.centers[key].y) / unit
        }
        var rawX = [Double](repeating: 0, count: path.count)
        var rawY = [Double](repeating: 0, count: path.count)
        for (index, point) in path.enumerated() {
            rawX[index] = Double(point.x) / unit
            rawY[index] = Double(point.y) / unit
        }
        let userLength = Self.length(rawX, rawY, count: path.count)
        guard userLength > 0.4 else { return [] }

        let samples = Self.sampleCount
        var userX = [Double](repeating: 0, count: samples)
        var userY = [Double](repeating: 0, count: samples)
        Self.resample(rawX, rawY, count: path.count, length: userLength, into: &userX, &userY, samples: samples)

        // A finer copy for following the path key by key: a point every quarter key.
        let fine = min(max(Int(userLength / 0.25), samples), 96)
        var fineX = [Double](repeating: 0, count: fine)
        var fineY = [Double](repeating: 0, count: fine)
        Self.resample(rawX, rawY, count: path.count, length: userLength, into: &fineX, &fineY, samples: fine)
        let corners = Self.corners(fineX, fineY, count: fine)

        let startX = rawX[0], startY = rawY[0]
        let endX = rawX[path.count - 1], endY = rawY[path.count - 1]
        let firstKeys = Self.keys(near: startX, startY, keyX, keyY)
        let lastKeys = Self.keys(near: endX, endY, keyX, keyY)

        var followers: [String] = []
        if let previousWord, !previousWord.isEmpty {
            followers = YapNextWordTable.predictions(after: previousWord).map { $0.lowercased() }
        }

        struct Scored {
            var lexicon: Int
            var word: Int
            var cost: Double
            var shape: Double
            var ends: Double
            var length: Double
        }

        let evidence = Self.evidenceBase
            + Self.evidencePerKeyWidth * min(userLength, Self.evidenceTravelLimit)

        // First pass: every word that starts and ends in the right places, by shape alone.
        var shortlist: [Scored] = []
        shortlist.reserveCapacity(Self.shortlistLimit + 1)
        var worstKept = Double.infinity
        var idealX = [Double](repeating: 0, count: samples)
        var idealY = [Double](repeating: 0, count: samples)
        var wordX = [Double](repeating: 0, count: YapGlideLexicon.maximumKeys)
        var wordY = [Double](repeating: 0, count: YapGlideLexicon.maximumKeys)

        for (lexiconIndex, lexicon) in lexicons.enumerated() {
            lexicon.keys.withUnsafeBufferPointer { allKeys in
                for first in firstKeys {
                    for last in lastKeys {
                        let bucket = first * 26 + last
                        let from = Int(lexicon.bucketStart[bucket])
                        let to = Int(lexicon.bucketStart[bucket + 1])
                        guard from < to else { continue }
                        for slot in from..<to {
                            let word = Int(lexicon.bucketItems[slot])
                            let keyFrom = Int(lexicon.keyStart[word])
                            let keyCount = Int(lexicon.keyStart[word + 1]) - keyFrom
                            var idealLength = 0.0
                            for offset in 0..<keyCount {
                                let key = Int(allKeys[keyFrom + offset])
                                wordX[offset] = keyX[key]
                                wordY[offset] = keyY[key]
                                if offset > 0 {
                                    let dx = wordX[offset] - wordX[offset - 1]
                                    let dy = wordY[offset] - wordY[offset - 1]
                                    idealLength += (dx * dx + dy * dy).squareRoot()
                                }
                            }
                            // A short word is not a long scribble, nor the other way round.
                            let ratio = (userLength + 0.6) / (idealLength + 0.6)
                            guard ratio > 0.42, ratio < 2.6 else { continue }
                            let lengthCost = abs(log(ratio))
                            let prior = Double(lexicon.prior[word]) * Self.priorWeight
                            let ends = Self.distance(startX, startY, wordX[0], wordY[0])
                                + Self.distance(endX, endY, wordX[keyCount - 1], wordY[keyCount - 1])
                            if userLength <= Self.shortSlideLength, ends > Self.shortSlideEndReach { continue }
                            let floor = Self.endsWeight * ends + Self.lengthWeight * lengthCost
                            // Cannot make the shortlist whatever its shape is.
                            if shortlist.count >= Self.shortlistLimit, evidence * Self.judged(floor) + prior >= worstKept {
                                continue
                            }
                            Self.resample(
                                wordX, wordY, count: keyCount, length: idealLength,
                                into: &idealX, &idealY, samples: samples
                            )
                            var shape = 0.0
                            for index in 0..<samples {
                                let dx = userX[index] - idealX[index]
                                let dy = userY[index] - idealY[index]
                                shape += (dx * dx + dy * dy).squareRoot()
                            }
                            shape /= Double(samples)
                            let cost = evidence * Self.judged(
                                (Self.shapeWeight + Self.alignmentWeight + Self.coverWeight) * shape + floor
                            ) + prior
                            if shortlist.count >= Self.shortlistLimit, cost >= worstKept { continue }
                            shortlist.append(Scored(
                                lexicon: lexiconIndex, word: word, cost: cost,
                                shape: shape, ends: ends, length: lengthCost
                            ))
                            if shortlist.count > Self.shortlistLimit {
                                shortlist.sort { $0.cost < $1.cost }
                                shortlist.removeLast()
                            }
                            if shortlist.count >= Self.shortlistLimit {
                                worstKept = shortlist.map(\.cost).max() ?? .infinity
                            }
                        }
                    }
                }
            }
        }
        guard !shortlist.isEmpty else { return [] }

        // Second pass: the shortlist, by how the path visits each key and turns its corners.
        var reach = [Double](repeating: 0, count: fine)
        var results: [YapGlideCandidate] = []
        results.reserveCapacity(shortlist.count)
        for entry in shortlist {
            let lexicon = lexicons[entry.lexicon]
            let keyFrom = Int(lexicon.keyStart[entry.word])
            let keyCount = Int(lexicon.keyStart[entry.word + 1]) - keyFrom
            for offset in 0..<keyCount {
                let key = Int(lexicon.keys[keyFrom + offset])
                wordX[offset] = keyX[key]
                wordY[offset] = keyY[key]
            }

            // The least total distance at which the path can pass the keys in their order:
            // `reach[i]` is the best way of having reached the current key by point `i`.
            for index in 0..<fine {
                reach[index] = Self.distance(fineX[index], fineY[index], wordX[0], wordY[0])
            }
            for offset in 1..<keyCount {
                var best = Double.infinity
                for index in 0..<fine {
                    best = min(best, reach[index])
                    reach[index] = best + Self.distance(fineX[index], fineY[index], wordX[offset], wordY[offset])
                }
            }
            let alignment = (reach.min() ?? 0) / Double(keyCount)

            // Every sharp turn of the finger should be at one of the word's keys.
            var cornerCost = 0.0
            for corner in corners {
                var nearest = Double.infinity
                for offset in 0..<keyCount {
                    nearest = min(nearest, Self.distance(fineX[corner], fineY[corner], wordX[offset], wordY[offset]))
                }
                cornerCost += min(nearest, 1.5)
            }
            if !corners.isEmpty { cornerCost /= Double(corners.count) }

            // How far the path strays from the word's own, whatever the order: a loop out
            // to a key the word does not have is a long way from every stroke of it.
            // Every other point is plenty: they are a quarter of a key apart.
            var stray = 0.0
            var strayed = 0
            for index in stride(from: 0, to: fine, by: 2) {
                var nearest = Double.infinity
                for offset in 1..<keyCount {
                    nearest = min(nearest, Self.squaredDistanceToSegment(
                        fineX[index], fineY[index],
                        wordX[offset - 1], wordY[offset - 1], wordX[offset], wordY[offset]
                    ))
                }
                stray += nearest
                strayed += 1
            }
            let cover = (stray / Double(max(strayed, 1))).squareRoot()

            let distance = Self.shapeWeight * entry.shape + Self.alignmentWeight * alignment
                + Self.coverWeight * cover
                + Self.endsWeight * entry.ends + Self.cornerWeight * cornerCost
                + Self.lengthWeight * entry.length
            guard distance <= Self.maximumDistance else { continue }
            var score = -evidence * Self.judged(distance) - Double(lexicon.prior[entry.word]) * Self.priorWeight
            let text = lexicon.words[entry.word]
            if !followers.isEmpty, followers.contains(text.lowercased()) {
                score += Self.followerBonus
            }
            results.append(YapGlideCandidate(word: text, score: score, distance: distance))
        }

        Self.sort(&results)
        if let personalization {
            Self.personalize(&results, with: personalization, previousWord: previousWord)
        }
        var unique: [YapGlideCandidate] = []
        var seen = Set<String>()
        for candidate in results where seen.insert(candidate.word.lowercased()).inserted {
            unique.append(candidate)
            if unique.count == limit { break }
        }
        return unique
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

    // MARK: Arithmetic

    /// A distance as the score counts it: little for a path within the tolerance, and
    /// steeply more beyond it, so one clear miss outweighs how common a word is.
    @inline(__always)
    static func judged(_ distance: Double) -> Double {
        let scaled = distance / tolerance
        return scaled * scaled / 2
    }

    @inline(__always)
    static func distance(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> Double {
        let dx = ax - bx
        let dy = ay - by
        return (dx * dx + dy * dy).squareRoot()
    }

    @inline(__always)
    static func squaredDistanceToSegment(
        _ px: Double, _ py: Double, _ ax: Double, _ ay: Double, _ bx: Double, _ by: Double
    ) -> Double {
        let abx = bx - ax, aby = by - ay
        let lengthSquared = abx * abx + aby * aby
        var t = 0.0
        if lengthSquared > 0 {
            t = min(max(((px - ax) * abx + (py - ay) * aby) / lengthSquared, 0), 1)
        }
        let dx = px - (ax + abx * t), dy = py - (ay + aby * t)
        return dx * dx + dy * dy
    }

    static func length(_ x: [Double], _ y: [Double], count: Int) -> Double {
        var total = 0.0
        for index in 1..<max(count, 1) {
            total += distance(x[index], y[index], x[index - 1], y[index - 1])
        }
        return total
    }

    /// `samples` points spaced evenly along a polyline, its two ends included.
    static func resample(
        _ x: [Double], _ y: [Double], count: Int, length: Double,
        into outX: inout [Double], _ outY: inout [Double], samples: Int
    ) {
        guard count > 1, length > 0 else {
            for index in 0..<samples {
                outX[index] = x[0]
                outY[index] = y[0]
            }
            return
        }
        let step = length / Double(samples - 1)
        outX[0] = x[0]
        outY[0] = y[0]
        var produced = 1
        var travelled = 0.0
        var segment = 1
        var segmentStart = 0.0
        var segmentLength = distance(x[1], y[1], x[0], y[0])
        while produced < samples - 1 {
            let target = step * Double(produced)
            while segment < count - 1, segmentStart + segmentLength < target {
                segmentStart += segmentLength
                segment += 1
                segmentLength = distance(x[segment], y[segment], x[segment - 1], y[segment - 1])
            }
            travelled = target - segmentStart
            let fraction = segmentLength > 0 ? min(max(travelled / segmentLength, 0), 1) : 0
            outX[produced] = x[segment - 1] + (x[segment] - x[segment - 1]) * fraction
            outY[produced] = y[segment - 1] + (y[segment] - y[segment - 1]) * fraction
            produced += 1
        }
        outX[samples - 1] = x[count - 1]
        outY[samples - 1] = y[count - 1]
    }

    /// The keys a path may start or end on: every one within `endKeyReach` of the point,
    /// and the nearest whatever its distance.
    static func keys(near x: Double, _ y: Double, _ keyX: [Double], _ keyY: [Double]) -> [Int] {
        var found: [Int] = []
        var nearest = 0
        var nearestDistance = Double.infinity
        for key in 0..<26 {
            let gap = distance(x, y, keyX[key], keyY[key])
            if gap < nearestDistance {
                nearestDistance = gap
                nearest = key
            }
            if gap <= endKeyReach { found.append(key) }
        }
        if !found.contains(nearest) { found.append(nearest) }
        return found
    }

    /// Where the path turns sharply: indices into the fine path. A turn is measured over
    /// half a key on either side, so a wobble of the finger is not one.
    static func corners(_ x: [Double], _ y: [Double], count: Int) -> [Int] {
        let span = 2
        guard count > 2 * span + 1 else { return [] }
        var turn = [Double](repeating: 0, count: count)
        for index in span..<(count - span) {
            let ax = x[index] - x[index - span], ay = y[index] - y[index - span]
            let bx = x[index + span] - x[index], by = y[index + span] - y[index]
            let la = (ax * ax + ay * ay).squareRoot(), lb = (bx * bx + by * by).squareRoot()
            guard la > 0.05, lb > 0.05 else { continue }
            let cosine = min(max((ax * bx + ay * by) / (la * lb), -1), 1)
            turn[index] = acos(cosine)
        }
        var found: [Int] = []
        let sharp = Double.pi * 55 / 180
        for index in span..<(count - span) where turn[index] >= sharp {
            // The sharpest point of a turn, once.
            if turn[index] >= turn[index - 1], turn[index] > turn[index + 1] {
                if let last = found.last, index - last <= span {
                    if turn[index] > turn[last] { found[found.count - 1] = index }
                } else {
                    found.append(index)
                }
            }
        }
        return found
    }
}
