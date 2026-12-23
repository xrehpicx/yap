import Foundation

// The main guess on the bar turning from one word into the next. Letters the two share stay and
// slide, the others thin away while their replacements swell from a hairline, one after another.
// This is the timing of it. `YapMorphingWordView` draws it.

/// How sure Yap is of the main guess, as the weight it is written in.
public enum YapGuessConfidence: Sendable {
    /// One of several.
    case offered
    /// Space puts it in.
    case ready
    /// Space puts it in for something else that was typed.
    case correcting

    public init(_ candidate: YapQuickTypeCandidate) {
        self = !candidate.willAutoApply ? .offered : candidate.kind == .correction ? .correcting : .ready
    }

    /// On the scale of a variable font: 400 is regular, 700 is bold.
    public var weight: Double {
        switch self {
        case .offered: return 560
        case .ready: return 700
        case .correcting: return 860
        }
    }
}

/// One word becoming another. Times are seconds on any clock that only goes forward.
public struct YapWordMorph: Equatable, Sendable, YapRedactedDebugOutput {
    static let hairline = 120.0
    static let enterTime: TimeInterval = 0.240
    static let leaveTime: TimeInterval = 0.130
    static let settleTime: TimeInterval = 0.200
    static let stagger: TimeInterval = 0.016
    static let longestStagger: TimeInterval = 0.096
    /// A longer one is written as it always was.
    static let longestWord = 32

    /// A value on its way from what it is to what it will be.
    public struct Track: Equatable, Sendable {
        private var from: Double
        public private(set) var target: Double
        private var start: TimeInterval
        private var duration: TimeInterval
        /// It runs a little past its target and settles back, like ink filling the letter.
        private var swells: Bool

        init(from: Double, to target: Double, start: TimeInterval, duration: TimeInterval, swells: Bool = false) {
            self.from = from
            self.target = target
            self.start = start
            self.duration = duration
            self.swells = swells
        }

        public func value(at time: TimeInterval) -> Double {
            if time <= start { return from }
            if isDone(at: time) { return target }
            let p = (time - start) / duration - 1
            let eased = swells ? 1 + 3 * p * p * p + 2 * p * p : 1 + p * p * p
            return from + (target - from) * eased
        }

        func isDone(at time: TimeInterval) -> Bool { time >= start + duration }

        mutating func retarget(_ target: Double, at time: TimeInterval, over duration: TimeInterval) {
            guard target != self.target else { return }
            self = Track(from: value(at: time), to: target, start: time, duration: duration)
        }
    }

    public struct Glyph: Equatable, Sendable, Identifiable {
        /// The same for as long as the letter is there.
        public let id: Int
        public let text: String
        public fileprivate(set) var weight: Track
        /// How much of its room it takes, 0 to 1.
        public fileprivate(set) var presence: Track
        public fileprivate(set) var isLeaving = false
    }

    public private(set) var glyphs: [Glyph] = []
    private var nextID = 0

    public init() {}

    /// The word on its way in, without the letters that are still thinning out.
    public var word: String { glyphs.lazy.filter { !$0.isLeaving }.map(\.text).joined() }

    /// Letters that go from left to right, each by itself. Anything else is written whole.
    public static func canMorph(_ text: String) -> Bool {
        text.count <= longestWord && text.allSatisfy { character in
            character.unicodeScalars.count == 1
                && character.unicodeScalars.allSatisfy { (0x20...0x24F).contains($0.value) || $0.value == 0x2019 }
        }
    }

    public mutating func set(_ next: String, weight: Double, at time: TimeInterval) {
        let old = glyphs, letters = next.map(String.init)
        let kept = Self.match(old.filter { !$0.isLeaving }.map(\.text), letters)
        glyphs = []
        var emitted = 0, fresh = 0, alive = 0
        func bringIn(until end: Int, _ morph: inout YapWordMorph) {
            while emitted < end {
                let start = time + min(Double(fresh) * Self.stagger, Self.longestStagger)
                morph.glyphs.append(Glyph(
                    id: morph.nextID, text: letters[emitted],
                    weight: Track(from: Self.hairline, to: weight, start: start, duration: Self.enterTime, swells: true),
                    presence: Track(from: 0, to: 1, start: start, duration: Self.enterTime * 2 / 3)
                ))
                morph.nextID += 1
                emitted += 1
                fresh += 1
            }
        }
        for var glyph in old {
            if glyph.isLeaving {
                if !glyph.presence.isDone(at: time) { glyphs.append(glyph) }
                continue
            }
            if let place = kept[alive] {
                bringIn(until: place, &self)
                glyph.weight.retarget(weight, at: time, over: Self.settleTime)
                emitted = place + 1
            } else {
                glyph.isLeaving = true
                glyph.weight.retarget(Self.hairline, at: time, over: Self.leaveTime)
                glyph.presence.retarget(0, at: time, over: Self.leaveTime)
            }
            alive += 1
            glyphs.append(glyph)
        }
        bringIn(until: letters.count, &self)
    }

    /// Lets go of the letters that have gone. Whether nothing moves any more.
    public mutating func settle(at time: TimeInterval) -> Bool {
        glyphs.removeAll { $0.isLeaving && $0.presence.isDone(at: time) }
        return glyphs.allSatisfy { $0.weight.isDone(at: time) && $0.presence.isDone(at: time) }
    }

    /// For each letter of `old` its place in `new`, along the longest run the two have in common.
    static func match(_ old: [String], _ new: [String]) -> [Int?] {
        var best = [[Int]](repeating: [Int](repeating: 0, count: new.count + 1), count: old.count + 1)
        for i in old.indices.reversed() {
            for j in new.indices.reversed() {
                best[i][j] = old[i] == new[j] ? best[i + 1][j + 1] + 1 : max(best[i + 1][j], best[i][j + 1])
            }
        }
        var places = [Int?](repeating: nil, count: old.count)
        var i = 0, j = 0
        while i < old.count, j < new.count {
            if old[i] == new[j] {
                places[i] = j
                i += 1
                j += 1
            } else if best[i + 1][j] >= best[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return places
    }

    public var redactedSummary: String { "YapWordMorph(\(glyphs.count) letters)" }
}
