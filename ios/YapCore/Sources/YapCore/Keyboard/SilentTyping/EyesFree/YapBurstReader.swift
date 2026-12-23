import CoreGraphics
import Foundation

/// How far a hand that nobody watches has slid over the keys: in Burst every tap is off by about the
/// same. Learned from the words that were read for sure, for as long as Burst is on, and not saved.
public struct YapBurstTouchModel: Equatable, Sendable {
    /// Never taken for more than this, in key widths: past half a key it would be the next key's.
    public static let limit = 0.45
    /// Taps before what they say counts in full.
    static let settledAfter = 8.0

    private var sum = YapThumbDrift.zero
    private var weight = 0.0

    public init() {}

    public var shift: YapThumbDrift {
        guard weight > 0 else { return .zero }
        let trust = min(weight / Self.settledAfter, 1)
        func bounded(_ value: Double) -> Double { min(max(value / weight * trust, -Self.limit), Self.limit) }
        return YapThumbDrift(dx: bounded(sum.dx), dy: bounded(sum.dy))
    }

    mutating func learn(_ offsets: [YapThumbDrift]) {
        for offset in offsets where offset.isFinite && abs(offset.dx) <= 1 && abs(offset.dy) <= 1.4 {
            // What was learned a while ago counts for less: the hand slides on.
            sum = YapThumbDrift(dx: sum.dx * 0.97 + offset.dx, dy: sum.dy * 0.97 + offset.dy)
            weight = weight * 0.97 + 1
        }
    }
}

/// Reads the taps of a Burst sentence: for each word, what it may be and how sure that is.
///
/// Where the finger was says more than which key it hit, so each word is read as one tapped on Reed
/// is, by `YapReedDecoder`. What comes out is a lattice; which reading of each word goes in is up to
/// whoever decodes that.
public struct YapBurstReader: Sendable {
    static let readingsPerWord = 4
    /// What a word costs that no list has. About as much as a rare word and a slip onto the next key.
    static let unlistedCost = 9.0
    /// `YapReedDecoder` finds a word doubtful when the next is closer than this. The lattice's
    /// decoders find one doubtful under `doubtfulConfidence`: the two are made to meet.
    static let costPerNat = YapSilentDecoding.doubtfulConfidence / YapReedDecoder.confidentGap

    private var decoder: YapReedDecoder
    /// Where the finger was means nothing on this deck: each letter counts as hit in the middle.
    private var goesByKeys = false
    public private(set) var touchModel = YapBurstTouchModel()

    /// - Parameter geometry: where the letters are: Reed's own, or `YapReedGeometry.deck`.
    public init(geometry: YapReedGeometry, terms: [String] = [], model: YapPersonalKeyboardModel? = nil) {
        decoder = .personal(geometry: geometry, terms: terms, model: model)
    }

    /// For a deck whose letters are in no even rows: it goes by which keys were hit alone.
    public init(keys: YapLetterKeyMap, terms: [String] = [], model: YapPersonalKeyboardModel? = nil) {
        self.init(geometry: .plain(keys) ?? .plain(.qwerty)!, terms: terms, model: model)
        goesByKeys = true
    }

    public var geometry: YapReedGeometry { decoder.geometry }

    /// - Parameter previousWord: the word before the sentence, where that is known.
    public mutating func lattice(for sentence: YapBurstSentence, previousWord: String? = nil) -> YapSentenceLattice {
        let first = read(sentence, previousWord: previousWord, learns: true)
        let shift = touchModel.shift
        // The words before the slide was known are read again with it.
        guard abs(shift.dx) + abs(shift.dy) > 0.08 else { return first }
        return read(sentence, previousWord: previousWord, learns: false)
    }

    /// The words of a lattice nobody has decoded that are close calls as they stand.
    public static func doubts(in lattice: YapSentenceLattice) -> Int {
        lattice.tokens.filter { token in
            let costs = token.readings.map(\.cost).sorted()
            return costs.count > 1 && costs[1] - costs[0] < YapSilentDecoding.doubtfulConfidence
        }.count
    }

    /// The words of `decoding` to look at again, without the marks round them: the Lens looks for the
    /// bare word.
    public static func doubts(in decoding: YapSilentDecoding) -> [YapFaultLineCandidate] {
        func bare(_ word: String) -> String { word.trimmingCharacters(in: .punctuationCharacters) }
        return decoding.doubts(as: .burst).compactMap { doubt in
            let word = bare(doubt.word)
            guard word.contains(where: \.isLetter) else { return nil }
            return YapFaultLineCandidate(word: word, reason: .burst, alternates: doubt.alternates.map(bare))
        }
    }

    private mutating func read(_ sentence: YapBurstSentence, previousWord: String?, learns: Bool) -> YapSentenceLattice {
        let leading = sentence.units.prefix { $0.character.isWhitespace }
        var lattice = YapSentenceLattice(leading: String(leading.map(\.character)), tokens: [])
        var rest = sentence.units.dropFirst(leading.count)
        var previous = previousWord
        while !rest.isEmpty {
            let word = rest.prefix { !$0.character.isWhitespace }
            rest = rest.dropFirst(word.count)
            let space = rest.prefix { $0.character.isWhitespace }
            rest = rest.dropFirst(space.count)
            var token = readings(of: Array(word), after: previous, learns: learns)
            token.trailing = String(space.map(\.character))
            previous = token.readings.min { $0.cost < $1.cost }?.text
            lattice.tokens.append(token)
        }
        return lattice
    }

    /// One word with whatever marks are round it. Anything with a mark or a number inside it, or a
    /// letter nobody tapped, is only what it is.
    private mutating func readings(of word: [YapBurstSentence.Unit], after previous: String?, learns: Bool) -> YapSilentToken {
        let typed = String(word.map(\.character))
        var token = YapSilentToken(typed: typed)
        let head = word.prefix { !$0.character.isLetter }
        let body = word.dropFirst(head.count).prefix { YapEnglishLetterModel.index(of: $0.character) != nil }
        let tail = word.dropFirst(head.count + body.count)
        let points = body.compactMap { unit in
            unit.point.flatMap { goesByKeys ? decoder.geometry.center(of: unit.character) : $0 }
        }
        guard !body.isEmpty, points.count == body.count, points.count < YapReedDecoder.maximumTaps,
              !(head + tail).contains(where: { $0.character.isLetter || $0.character.isNumber }) else { return token }

        let shift = touchModel.shift, unit = decoder.geometry.unit
        decoder.removeAll()
        decoder.previousWord = previous
        for point in points {
            decoder.append(CGPoint(x: point.x - shift.dx * unit, y: point.y - shift.dy * unit))
        }
        let core = String(body.map(\.character))
        let decoded = decoder.finalize(limit: Self.readingsPerWord)
        var found: [(text: String, kind: YapSilentReading.Kind, score: Double)] = decoded.candidates
            .filter { !$0.isLiteral }
            .map { candidate in
                let text = Self.shaped(candidate.word, as: core)
                return (text, text == core ? .asTyped : .spelling, candidate.score)
            }
        if !found.contains(where: { $0.text.lowercased() == core.lowercased() }) {
            // The keys as they were hit: a name, or a word that is in no list.
            let hit = zip(decoder.taps, core).reduce(0.0) { $0 + decoder.geometry.logLikelihood(of: $1.1, at: $1.0.point) }
            found.append((core, .asTyped, hit - Self.unlistedCost))
        }
        guard let best = found.map(\.score).max() else { return token }
        token.readings = found.sorted { $0.score > $1.score }.prefix(Self.readingsPerWord + 1).map {
            YapSilentReading(
                String(head.map(\.character)) + $0.text + String(tail.map(\.character)), kind: $0.kind,
                cost: (best - $0.score) * Self.costPerNat
            )
        }
        // Only a word that was no close call says where the hand is.
        if learns, !goesByKeys, points.count > 2, YapBurstReader.doubts(in: YapSentenceLattice(tokens: [token])) == 0,
           let sure = found.max(by: { $0.score < $1.score })?.text {
            // From where the taps were, and not from where the slide so far has moved them.
            touchModel.learn(decoder.touches(for: sure).map {
                YapThumbDrift(dx: $0.offset.dx + shift.dx, dy: $0.offset.dy + shift.dy)
            })
        }
        return token
    }

    /// `word` with the capitals `typed` has.
    private static func shaped(_ word: String, as typed: String) -> String {
        guard typed.contains(where: \.isUppercase) else {
            // "ok" is how it was meant. "i" is not.
            return typed.count > 1 && word.lowercased() == typed && word.allSatisfy(\.isUppercase) ? typed : word
        }
        if typed.count > 1, typed.allSatisfy(\.isUppercase) { return word.uppercased() }
        guard typed.first?.isUppercase == true, let first = word.first else { return word }
        return first.uppercased() + word.dropFirst()
    }
}

public extension YapReedGeometry {
    /// The letters of the whole deck where they are, for reading taps on it as Reed's are read. `nil`
    /// for a deck without three even rows of them.
    static func deck(_ snapshot: YapKeyLayoutSnapshot) -> YapReedGeometry? {
        guard snapshot.layer == .letters, !snapshot.isCollapsed else { return nil }
        var centers: [Character: CGPoint] = [:]
        for index in snapshot.letterKeyIndices {
            let key = snapshot.keys[index]
            guard let letter = key.output?.first, YapEnglishLetterModel.index(of: letter) != nil else { continue }
            centers[letter] = CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY)
        }
        return deck(centers: centers, width: snapshot.size.width)
    }

    /// Even rows of keys, for what is known of a deck without its measures.
    internal static func plain(_ keys: YapLetterKeyMap) -> YapReedGeometry? {
        guard keys.x.count == 26 else { return nil }
        var centers: [Character: CGPoint] = [:]
        for index in 0..<26 {
            centers[Character(UnicodeScalar(UInt8(97 + index)))] = CGPoint(x: keys.x[index] * 40, y: keys.y[index] * 54 + 27)
        }
        return deck(centers: centers, width: 400)
    }

    internal static func deck(centers: [Character: CGPoint], width: CGFloat) -> YapReedGeometry? {
        var rows: [CGFloat] = []
        for y in centers.values.map(\.y).sorted() where rows.last.map({ y - $0 > 1 }) ?? true { rows.append(y) }
        guard rows.count == 3 else { return nil }
        let pitch = (rows[2] - rows[0]) / 2
        guard pitch > 1, abs(rows[1] - rows[0] - pitch) <= 2 else { return nil }
        // Reed's strip with its rows as tall as the deck's, so that each has its middle there.
        let metrics = YapReedMetrics(
            barHeight: rows[0] - pitch / 2, tierHeights: [pitch, pitch, pitch], topPadding: 0, bottomPadding: 0
        )
        return YapReedGeometry(letterCenters: centers, width: width, metrics: metrics)
    }
}

/// Leaves every word alone while Burst is on: they are put right together, by where the taps were.
/// One for as long as the lane is there; what is asked is asked off the main thread as well.
public final class YapBurstTokenGuard: YapSilentTokenGuard, @unchecked Sendable {
    private let lock = NSLock()
    private var isOnNow = false

    public init() {}

    public var isOn: Bool {
        get { lock.withLock { isOnNow } }
        set { lock.withLock { isOnNow = newValue } }
    }

    public func protects(_ word: String) -> Bool { isOn }
}

/// What a finished Burst sentence says to the fingertip: a tick for each word that may be wrong.
public enum YapBurstTicks {
    /// More than this nobody counts.
    public static let maximum = 5
    /// After the rise that says it is written.
    static let start: TimeInterval = 0.4
    static let step: TimeInterval = 0.16

    public static func times(doubts: Int) -> [TimeInterval] {
        (0..<min(max(doubts, 0), maximum)).map { start + step * Double($0) }
    }
}
