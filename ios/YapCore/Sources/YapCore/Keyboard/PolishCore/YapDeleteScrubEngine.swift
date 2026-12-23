import Foundation

// A finger dragged from Delete, turned into how much text before the cursor goes. Slowly it is
// a character at a time, fast it is whole words, and slowing down again goes back to
// characters: one drag can take out a sentence and then settle on the exact letter. To the
// right it gives text back.
//
// `YapDeleteScrubEngine` knows the finger and no text. `YapDeleteScrubText` holds what was
// taken out, in memory only and only for as long as the drag, or its Undo pill, lasts.

// MARK: - The Finger

/// Finger travel in, steps out. Travel is relative, as on a trackpad: turning round answers on
/// the next step, however far past the end of the text the finger has gone.
public struct YapDeleteScrubEngine: Equatable, Sendable {
    public enum Unit: String, Sendable {
        case character
        case word
    }

    public struct Step: Equatable, Sendable {
        public var unit: Unit
        /// The finger went back to the right: this much returns.
        public var restores: Bool

        public init(_ unit: Unit, restores: Bool = false) {
            self.unit = unit
            self.restores = restores
        }
    }

    /// How far the finger goes for each character and for each word, in points, at a
    /// `backspaceSwipeSensitivity` of 1.
    public static let characterStep: CGFloat = 9
    public static let wordStep: CGFloat = 30
    /// A step is taken a little past half way to the next. Going back then takes about as much
    /// travel as going on, and a finger that trembles does not flick between two.
    static let stepAt: CGFloat = 0.65
    /// Points a second. Between the two it stays what it was.
    static let fastOn: CGFloat = 650
    static let fastOff: CGFloat = 260
    /// It has to be slow for this long: a finger eases off by itself before it lifts.
    static let settleTime: TimeInterval = 0.120
    static let speedSmoothing: TimeInterval = 0.030

    /// Whole words are being taken.
    public private(set) var isFast = false
    private let sensitivity: Double
    private var carry: CGFloat = 0
    private var speed: CGFloat = 0
    private var slowFor: TimeInterval = 0
    /// Which way the last step went: 1 to the left, -1 to the right.
    private var heading: CGFloat = 0
    /// Which way there is nothing more, and how far the finger went on that way since.
    private var wall: CGFloat = 0
    private var beyond: CGFloat = 0

    public init(sensitivity: Double = YapBackspaceSwipe.defaultSensitivity) {
        self.sensitivity = YapBackspaceSwipe.clamped(sensitivity)
    }

    private func distance(of unit: Unit) -> CGFloat {
        YapBackspaceSwipe.scaled(unit == .word ? Self.wordStep : Self.characterStep, by: sensitivity)
    }

    /// The finger moved, and it is not a scrub yet: only how fast it goes is taken in.
    public mutating func approach(deltaX: CGFloat, elapsed: TimeInterval) {
        guard deltaX.isFinite, elapsed.isFinite else { return }
        let elapsed = max(elapsed, 0.001)
        speed += (abs(deltaX) / CGFloat(elapsed) - speed) * CGFloat(1 - exp(-elapsed / Self.speedSmoothing))
    }

    /// The finger moved.
    ///
    /// - Parameters:
    ///   - deltaX: points since the last call, negative to the left.
    ///   - counted: how much of that is travel along the text, where some of it went on starting
    ///     the scrub.
    public mutating func move(deltaX: CGFloat, elapsed: TimeInterval, counted: CGFloat? = nil) -> [Step] {
        guard deltaX.isFinite, elapsed.isFinite else { return [] }
        approach(deltaX: deltaX, elapsed: elapsed)
        if !isFast, speed > Self.fastOn {
            isFast = true
            slowFor = 0
            carry = 0
            guard deltaX < 0 else { return [] }
            // What is left of the word goes at once, so that a quick flick always takes one.
            heading = 1
            wall = 0
            return [Step(.word)]
        }
        if isFast {
            slowFor = speed < Self.fastOff ? slowFor + max(elapsed, 0.001) : 0
            if slowFor >= Self.settleTime {
                isFast = false
                carry = 0
            }
        }
        let travel = -(counted ?? deltaX)
        let unit: Unit = isFast ? .word : .character
        let length = distance(of: unit)
        if wall != 0, travel != 0 {
            if travel * wall > 0 {
                beyond += abs(travel)
                guard beyond >= length * Self.stepAt else { return [] }
                // Another look: an app may show more text only once what was before it is gone.
                carry = wall * beyond
            } else {
                carry = travel
            }
            wall = 0
        } else {
            carry += travel
        }
        var steps: [Step] = []
        while abs(carry) >= length * Self.stepAt {
            let goesOn = carry > 0
            carry += goesOn ? -length : length
            heading = goesOn ? 1 : -1
            steps.append(Step(unit, restores: !goesOn))
        }
        return steps
    }

    /// There was nothing left to take, or to give back. Travel past the end is not saved up: it
    /// would have to be undone before the way back answers.
    public mutating func reachedEnd() {
        carry = 0
        wall = heading
        beyond = 0
    }
}

// MARK: - The Text

/// What a drag from Delete has taken out, to give back a character or a word at a time.
///
/// Never written anywhere. The typing engine makes one only where it may remember what is typed
/// (`YapKeyboardPrivacyPolicy.allowsShadowBuffer`) and lets it go with the field.
public struct YapDeleteScrubText: Equatable, Sendable, YapRedactedDebugOutput {
    /// The one nearest the cursor is the last.
    private var taken: [Character]

    /// - Parameter seed: what the key took as it went down, before it was dragged.
    public init(seed: String = "") { taken = seed.reversed() }

    public var isEmpty: Bool { taken.isEmpty }
    public var count: Int { taken.count }
    /// All of it, as it stood before the cursor.
    public var text: String { String(taken.reversed()) }

    /// How many characters one step takes from the end of `context`. A character is all of 👨‍👩‍👧
    /// or é, never a piece of it.
    public static func length(of unit: YapDeleteScrubEngine.Unit, in context: String) -> Int {
        switch unit {
        case .character: return context.isEmpty ? 0 : 1
        case .word: return YapBackspaceEngine.wordDeletionLength(in: context)
        }
    }

    /// `text` was right before the cursor and is out now.
    public mutating func took(_ text: String) { taken += text.reversed() }

    /// What one step back returns, and forgets. Empty when there is nothing left.
    ///
    /// - Parameter limit: the most characters of it.
    public mutating func giveBack(_ unit: YapDeleteScrubEngine.Unit, limit: Int = .max) -> String {
        let count = min(unit == .word ? Self.wordLength(from: taken.count, in: taken) : 1, taken.count, max(limit, 0))
        defer { taken.removeLast(count) }
        return String(taken.suffix(count).reversed())
    }

    /// It word by word, the one that went first in front.
    public var words: [String] {
        var words: [String] = []
        var end = taken.count
        while end > 0 {
            let length = Self.wordLength(from: end, in: taken)
            words.append(String(taken[(end - length)..<end].reversed()))
            end -= length
        }
        return words.reversed()
    }

    /// From the cursor on to where `YapBackspaceEngine.wordDeletionLength` would have stopped:
    /// one run and the spaces after it, or a newline by itself.
    private static func wordLength(from end: Int, in taken: [Character]) -> Int {
        var place = end
        func next() -> Character? { place > 0 ? taken[place - 1] : nil }
        func skip(while matches: (Character) -> Bool) {
            while let character = next(), matches(character) { place -= 1 }
        }
        guard let first = next() else { return 0 }
        if first.isNewline { return 1 }
        if !YapTextClass.isInlineSpace(first) {
            place -= 1
            if YapTextClass.isWordCharacter(first) {
                skip(while: YapTextClass.isWordCharacter)
            } else if !YapTextClass.isEmoji(first), !first.isWhitespace {
                skip { !$0.isWhitespace && !YapTextClass.isWordCharacter($0) && !YapTextClass.isEmoji($0) }
            }
        }
        skip(while: YapTextClass.isInlineSpace)
        return end - place
    }

    public var redactedSummary: String { "YapDeleteScrubText(\(taken.count) characters)" }
}
