import CoreGraphics
import Foundation

// Glance Repair: look at the wrong word of a lip-read sentence, and tap to change it. Where the eyes
// are is known to a centimetre or so, which is why the words are large and few to a row, and why a
// tap is still what does it. Yap has the camera (`YapGlanceTracker`); here is only what is made of
// where the eyes are.

// MARK: - Where the words are

public enum YapGlanceLayout {
    /// More to a row, and the eyes cannot be told which one they are on.
    public static let maximumPerRow = 5

    /// Which words are on which row, as evenly as it goes.
    public static func rows(of count: Int) -> [Range<Int>] {
        guard count > 0 else { return [] }
        let rows = (count + maximumPerRow - 1) / maximumPerRow
        var start = 0
        return (0..<rows).map { row in
            let length = count / rows + (row < count % rows ? 1 : 0)
            defer { start += length }
            return start..<start + length
        }
    }

    /// The word whose chip `point` is on, or nearest to by no more than `slop`.
    public static func word(at point: CGPoint, in frames: [CGRect], slop: CGFloat = 0) -> Int? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        let near = frames.enumerated().compactMap { index, frame -> (index: Int, distance: CGFloat)? in
            guard !frame.isEmpty else { return nil }
            let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
            let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
            return (index, hypot(dx, dy))
        }.min { $0.distance < $1.distance }
        return near.flatMap { $0.distance <= slop ? $0.index : nil }
    }
}

// MARK: - Where the eyes are

/// Where a face looks, in the axes of the camera in front of it.
public struct YapGlanceRay: Equatable, Sendable {
    /// Between the eyes.
    public var eyes: SIMD3<Double>
    /// A point they both look at.
    public var target: SIMD3<Double>

    public init(eyes: SIMD3<Double>, target: SIMD3<Double>) {
        self.eyes = eyes
        self.target = target
    }
}

/// From a face in front of the camera to a point on the screen.
///
/// The camera's axes are ARKit's: through its middle, `x` down along the long side of the iPhone,
/// `y` to the right as the user sees it, and `z` out of the screen toward them. In metres.
public struct YapGlanceProjection: Equatable, Sendable {
    /// Points on the screen to a metre.
    public var pointsPerMeter: Double
    /// Where on the screen the camera is.
    public var camera: CGPoint

    public init(pointsPerMeter: Double, camera: CGPoint) {
        self.pointsPerMeter = pointsPerMeter
        self.camera = camera
    }

    /// Where the line from the eyes through what they look at meets the screen. `nil` when it does
    /// not, or when the face is not where one is that reads.
    public func point(_ ray: YapGlanceRay) -> CGPoint? {
        let eyes = ray.eyes, line = ray.target - ray.eyes
        guard eyes.z > 0.1, eyes.z < 1.2, line.z < -1e-6, pointsPerMeter > 0 else { return nil }
        let hit = eyes + line * (-eyes.z / line.z)
        let point = CGPoint(x: camera.x + hit.y * pointsPerMeter, y: camera.y + hit.x * pointsPerMeter)
        guard point.x.isFinite, point.y.isFinite, abs(hit.x) < 0.4, abs(hit.y) < 0.4 else { return nil }
        return point
    }
}

/// Takes the tremble out of where the eyes are, without trailing behind when they jump, and learns
/// how far off this face is.
public struct YapGlanceSmoother: Equatable, Sendable {
    static let time: TimeInterval = 0.08
    static let jump: CGFloat = 110
    static let largestBias: CGFloat = 170

    private var held: CGPoint?
    private var heldAt: TimeInterval?
    /// What is added to every point.
    public private(set) var bias = CGVector.zero

    public init() {}

    public mutating func add(_ point: CGPoint, at now: TimeInterval) -> CGPoint {
        guard point.x.isFinite, point.y.isFinite, now.isFinite else { return corrected(held ?? .zero) }
        defer { heldAt = now }
        guard let held, let heldAt, now > heldAt, now - heldAt < 0.2,
              hypot(point.x - held.x, point.y - held.y) < Self.jump else {
            self.held = point
            return corrected(point)
        }
        let share = CGFloat(1 - exp(-(now - heldAt) / Self.time))
        let next = CGPoint(x: held.x + (point.x - held.x) * share, y: held.y + (point.y - held.y) * share)
        self.held = next
        return corrected(next)
    }

    /// The user put a finger on the word at `place`, and was looking at it.
    public mutating func learn(meant place: CGPoint, at now: TimeInterval) {
        guard let held, let heldAt, now - heldAt < 0.3, place.x.isFinite, place.y.isFinite else { return }
        func moved(_ bias: CGFloat, _ off: CGFloat) -> CGFloat {
            min(max(bias + (off - bias) * 0.5, -Self.largestBias), Self.largestBias)
        }
        bias = CGVector(dx: moved(bias.dx, place.x - held.x), dy: moved(bias.dy, place.y - held.y))
    }

    private func corrected(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + bias.dx, y: point.y + bias.dy) }
}

/// Which word is meant: the one the eyes rested on last.
public struct YapGlanceDwell: Equatable, Sendable {
    /// How long they rest on a word before it is meant.
    public static let dwell: TimeInterval = 0.25
    /// To tap, the user looks down at the finger. The word stays meant for this long.
    public static let memory: TimeInterval = 4
    /// Eyes on a word are taken to be on it still this far off, in points.
    static let slop: CGFloat = 14

    public private(set) var word: Int?
    private var seenAt: TimeInterval = 0
    private var next: (word: Int, since: TimeInterval)?
    private var last: TimeInterval?

    public init() {}

    public static func == (a: Self, b: Self) -> Bool {
        a.word == b.word && a.seenAt == b.seenAt && a.next?.word == b.next?.word && a.next?.since == b.next?.since && a.last == b.last
    }

    /// - Parameter point: where the eyes are; `nil` when nobody can tell.
    /// - Returns: the word that is meant now.
    @discardableResult
    public mutating func look(at point: CGPoint?, frames: [CGRect], now: TimeInterval) -> Int? {
        // Eyes that were not seen for a while did not rest on anything.
        if let last, now < last || now - last > 0.2 { next = nil }
        last = now
        if let word, !frames.indices.contains(word) || now - seenAt > Self.memory { self.word = nil }
        guard let point else {
            next = nil
            return word
        }
        if let word, frames[word].insetBy(dx: -Self.slop, dy: -Self.slop).contains(point) {
            // The one that is meant already keeps the gap between two.
            seenAt = now
            next = nil
            return word
        }
        guard let seen = YapGlanceLayout.word(at: point, in: frames) else {
            next = nil
            return word
        }
        guard let next, next.word == seen else {
            next = (seen, now)
            return word
        }
        if now - next.since >= Self.dwell - 1e-6 {
            word = seen
            seenAt = now
            self.next = nil
        }
        return word
    }

    public mutating func forget() { self = YapGlanceDwell() }
}

// MARK: - What else a word may be

/// Words that look the same on the lips.
public struct YapLipHomophenes: Sendable {
    private var words: [String: [String]] = [:]

    /// - Parameter vocabulary: the commonest first. Takes a moment: not on the main thread.
    public init(vocabulary: [String]) {
        var seen = Set<String>()
        for word in vocabulary where seen.insert(word.lowercased()).inserted {
            guard let key = Self.key(of: word) else { continue }
            words[key, default: []].append(word)
        }
    }

    /// The commonest `count` words of English.
    public static func english(_ count: Int = 4_000) -> YapLipHomophenes {
        YapLipHomophenes(vocabulary: Array(YapGlideLexicon.english.words.prefix(count)))
    }

    public func alike(_ word: String, limit: Int) -> [String] {
        guard let key = Self.key(of: word) else { return [] }
        return Array((words[key] ?? []).lazy.filter { $0.lowercased() != word.lowercased() }.prefix(limit))
    }

    private static func key(of word: String) -> String? {
        let plain = word.lowercased().replacingOccurrences(of: "’", with: "'")
        guard !plain.isEmpty, plain.allSatisfy({ $0 == "'" || ($0.isASCII && $0.isLetter) }) else { return nil }
        var visemes: [Int] = []
        for viseme in YapLipLexicon.phonemes(for: plain).flatMap(YapLipLexicon.segments(for:)).map(\.viseme.rawValue)
        where visemes.last != viseme { visemes.append(viseme) }
        return visemes.isEmpty ? nil : visemes.map(String.init).joined(separator: ".")
    }
}

/// A lip-read sentence, word by word, with what else each of them may have been.
public struct YapGlanceSentence: Equatable, Sendable, YapRedactedDebugOutput {
    /// Going round is quick with this many, and no quicker than typing with more.
    public static let maximumChoices = 5

    public struct Word: Equatable, Sendable, YapRedactedDebugOutput {
        /// What it was read as, and then the others.
        public fileprivate(set) var choices: [String]
        public fileprivate(set) var chosen = 0
        /// 0 to 1.
        public fileprivate(set) var confidence: Double
        /// Punctuation round it, which stays.
        fileprivate var before: String
        fileprivate var after: String

        public var text: String { before + choices[chosen] + after }
        public var canChange: Bool { choices.count > 1 }
        public var isChanged: Bool { chosen != 0 }
        public var redactedSummary: String { "Word(\(choices.count) choices)" }
    }

    public private(set) var words: [Word]
    /// The words nobody is sure of, as the Lens keeps them. One that was put right is no longer there.
    public private(set) var ledger = YapFaultLineLedger()

    /// - Parameters:
    ///   - candidate: the sentence that is shown.
    ///   - others: what else the lips may have said, and so which words they do not agree on.
    public init(_ candidate: YapLipCandidate, others: [YapLipCandidate], homophenes: YapLipHomophenes?) {
        let spoken = candidate.text.split(whereSeparator: \.isWhitespace).map { Self.parts(String($0)) }
        let rivals = others.filter { $0.text != candidate.text }
            .map { (words: $0.text.split(whereSeparator: \.isWhitespace).map { Self.parts(String($0)).word }, confidence: $0.confidence) }
            .filter { $0.words.count == spoken.count }
        words = spoken.enumerated().map { index, part in
            var choices = [part.word], agreed = candidate.confidence
            func offer(_ other: String) {
                let cased = Self.cased(other, like: part.word)
                guard choices.count < Self.maximumChoices, !other.isEmpty,
                      !choices.contains(where: { $0.lowercased() == cased.lowercased() }) else { return }
                choices.append(cased)
            }
            for rival in rivals {
                if rival.words[index].lowercased() == part.word.lowercased() {
                    agreed += rival.confidence
                } else {
                    offer(rival.words[index])
                }
            }
            homophenes?.alike(part.word, limit: Self.maximumChoices).forEach(offer)
            return Word(choices: choices, confidence: min(agreed, 1), before: part.before, after: part.after)
        }
        for doubt in decoding.doubts(as: .heard) { ledger.note(doubt) }
    }

    public var text: String { words.map(\.text).joined(separator: " ") }

    /// As the rest of the suite hands a sentence on.
    public var decoding: YapSilentDecoding {
        YapSilentDecoding(text: text, words: words.map { word in
            let chosen = word.choices[word.chosen]
            return YapSilentDecoding.Word(
                chosen, typed: nil, confidence: word.isChanged ? 1 : word.confidence,
                alternates: word.choices.filter { $0 != chosen }
            )
        })
    }

    public func isDoubtful(_ index: Int) -> Bool {
        words.indices.contains(index) && !words[index].isChanged
            && words[index].confidence < YapSilentDecoding.doubtfulConfidence && words[index].canChange
    }

    /// The next thing the word may have been, and after the last what it was read as.
    ///
    /// - Returns: whether there was another.
    @discardableResult
    public mutating func cycle(_ index: Int) -> Bool {
        guard words.indices.contains(index), words[index].canChange else { return false }
        words[index].chosen = (words[index].chosen + 1) % words[index].choices.count
        // The user has seen it by now, whichever they leave it at.
        ledger.resolve(word: words[index].choices[0])
        return true
    }

    private static func parts(_ token: String) -> (before: String, word: String, after: String) {
        let isWord: (Character) -> Bool = { $0.isLetter || $0.isNumber }
        guard let first = token.firstIndex(where: isWord), let last = token.lastIndex(where: isWord) else { return ("", token, "") }
        return (String(token[..<first]), String(token[first...last]), String(token[token.index(after: last)...]))
    }

    private static func cased(_ word: String, like model: String) -> String {
        guard model.first?.isUppercase == true, model != "I", let first = word.first else { return word }
        return first.uppercased() + word.dropFirst()
    }

    public var redactedSummary: String { "YapGlanceSentence(\(words.count) words)" }
}
