import Foundation

// From moving lips to a sentence: first where the line starts and ends, then which of the
// known sentences it is closest to.

// MARK: - Where a Line Starts and Ends

/// One line, from the moment the mouth began to move until it had come to rest.
public struct YapLipUtterance: Equatable, Sendable {
    public var frames: [YapLipFeatureFrame]
    /// When the mouth moved, on the camera's clock, with a moment of rest at either end.
    public var start: TimeInterval
    public var end: TimeInterval

    public init(frames: [YapLipFeatureFrame], start: TimeInterval, end: TimeInterval) {
        self.frames = frames
        self.start = start
        self.end = end
    }

    public var duration: TimeInterval { end - start }
}

/// Finds the lines in a stream of frames by how fast the mouth is moving. It takes more
/// movement to start a line than to stay in one, so a hesitation does not cut it in two, and a
/// line is over once the mouth has been still for a while.
///
/// Holding the button does the same by hand: `begin()` and `finish()`.
public struct YapLipEndpointer: Sendable {
    public struct Configuration: Equatable, Sendable {
        /// Movement, in feature units a second, that starts a line.
        public var startActivity = 1.0
        /// Movement below this counts as still.
        public var stayActivity = 0.5
        /// Both are raised for a camera whose picture trembles: to this many times what a face
        /// at rest seems to move there.
        public var startOverNoise = 3.0
        public var stayOverNoise = 2.2
        /// The mouth has to move for this long before it counts: a twitch is not a word.
        public var onset: TimeInterval = 0.08
        /// Still for this long, and the line is over.
        public var silence: TimeInterval = 0.7
        public var shortest: TimeInterval = 0.35
        public var longest: TimeInterval = 12
        /// The rest that is kept at either end.
        public var margin: TimeInterval = 0.12

        public init() {}
    }

    public enum Event: Equatable, Sendable {
        case started
        case ended(YapLipUtterance)
        /// Over before it was a line.
        case discarded
    }

    /// Movement is measured over this long. From one frame to the next the camera's own
    /// noise would look like speech, the more so the faster it runs.
    private static let span: TimeInterval = 0.1
    private static let smoothing: TimeInterval = 0.07
    /// How long it takes to learn how much a face at rest seems to move.
    private static let learning: TimeInterval = 0.8
    /// Frames further apart than this do not belong to one movement.
    private static let longestGap: TimeInterval = 0.5

    public let configuration: Configuration
    /// Lines start and end by themselves. Off, only with `begin()` and `finish()`.
    public var isAutomatic: Bool
    public private(set) var isInLine = false

    private let weights: [Double]
    private var smoothed: [(time: TimeInterval, values: [Double])] = []
    private var frames: [YapLipFeatureFrame] = []
    private var movingSince: TimeInterval?
    private var firstMove: TimeInterval?
    private var lastMove: TimeInterval?
    /// What a face at rest seems to move: the camera's noise. Kept from line to line.
    private var noise = 0.0
    private var restingFrames = 0.0

    public init(engine: YapLipEngineKind, isAutomatic: Bool = true, configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.isAutomatic = isAutomatic
        weights = YapLipFeature.weights(for: engine)
    }

    public mutating func reset() {
        smoothed = []
        frames = []
        movingSince = nil
        firstMove = nil
        lastMove = nil
        isInLine = false
    }

    /// Takes one frame in, and gives it back with `isArticulating` filled in.
    public mutating func ingest(_ frame: YapLipFeatureFrame) -> (frame: YapLipFeatureFrame, event: Event?) {
        if let last = smoothed.last?.time {
            if frame.timestamp <= last || frame.timestamp - last > Self.longestGap {
                // The face was gone, or this is another session.
                let wasInLine = isInLine
                reset()
                let first = take(frame)
                return (first, wasInLine ? .discarded : nil)
            }
        }
        let frame = take(frame)
        let now = frame.timestamp

        if !isInLine {
            guard isAutomatic, let movingSince, now - movingSince >= configuration.onset else {
                // Only as much as a line may need from before it was noticed.
                let keep = now - configuration.margin - configuration.onset - Self.span
                frames.removeAll { $0.timestamp < keep }
                return (frame, nil)
            }
            isInLine = true
            firstMove = movingSince
            lastMove = now
            return (frame, .started)
        }

        if isAutomatic, let lastMove, now - lastMove >= configuration.silence {
            return (frame, close())
        }
        if let first = frames.first?.timestamp, now - first >= configuration.longest {
            return (frame, close())
        }
        return (frame, nil)
    }

    /// The button went down: a line starts here, moving or not.
    public mutating func begin() {
        frames = []
        firstMove = nil
        lastMove = nil
        isInLine = true
    }

    /// The button was let go. `nil` when the mouth did not say anything.
    public mutating func finish() -> YapLipUtterance? {
        guard isInLine, case .ended(let utterance) = close() else { return nil }
        return utterance
    }

    private mutating func take(_ frame: YapLipFeatureFrame) -> YapLipFeatureFrame {
        let now = frame.timestamp
        var values = frame.features.values
        if let last = smoothed.last {
            let share = 1 - exp(-(now - last.time) / Self.smoothing)
            for index in values.indices { values[index] = last.values[index] + share * (values[index] - last.values[index]) }
        }
        smoothed.append((now, values))
        while smoothed.count > 2, now - smoothed[1].time >= Self.span { smoothed.removeFirst() }

        var activity = 0.0
        if let then = smoothed.first, now > then.time {
            var sum = 0.0
            for index in values.indices {
                let difference = values[index] - then.values[index]
                sum += weights[index] * difference * difference
            }
            // Over the whole span even when there is less of it yet: two frames say little.
            activity = sum.squareRoot() / max(now - then.time, Self.span)
        }
        let threshold = isInLine
            ? max(configuration.stayActivity, noise * configuration.stayOverNoise)
            : max(configuration.startActivity, noise * configuration.startOverNoise)
        let isMoving = activity >= threshold
        if !isInLine, !isMoving, let last = smoothed.dropLast().last {
            // A plain average at first, so that a second of rest is enough to know it.
            restingFrames += 1
            noise += (activity - noise) * max(1 - exp(-(now - last.time) / Self.learning), 1 / restingFrames)
        }
        if isMoving {
            if movingSince == nil { movingSince = now - Self.span / 2 }
            if isInLine {
                firstMove = firstMove ?? now
                lastMove = now
            }
        } else {
            movingSince = nil
        }
        var frame = frame
        frame.isArticulating = isMoving
        frames.append(frame)
        return frame
    }

    private mutating func close() -> Event {
        defer {
            frames = []
            firstMove = nil
            lastMove = nil
            movingSince = nil
            isInLine = false
        }
        guard let firstMove, let lastMove, lastMove - firstMove >= configuration.shortest else { return .discarded }
        let start = firstMove - configuration.margin, end = lastMove + configuration.margin
        let line = frames.filter { $0.timestamp >= start && $0.timestamp <= end }
        guard line.count >= YapLipDecoder.minimumFrames else { return .discarded }
        return .ended(YapLipUtterance(frames: line, start: start, end: end))
    }
}

/// The last few seconds of one engine's frames, so that both engines can be asked about the
/// very same stretch of time.
public struct YapLipFrameBuffer: Sendable {
    public private(set) var frames: [YapLipFeatureFrame] = []
    private let seconds: TimeInterval

    public init(seconds: TimeInterval = 14) {
        self.seconds = seconds
    }

    public mutating func append(_ frame: YapLipFeatureFrame) {
        if let last = frames.last, frame.timestamp <= last.timestamp { frames.removeAll() }
        frames.append(frame)
        // Thrown out in one go now and then, not one at a time for every frame.
        if let first = frames.first, frame.timestamp - first.timestamp > seconds * 1.25 {
            frames.removeAll { $0.timestamp < frame.timestamp - seconds }
        }
    }

    public func frames(from start: TimeInterval, to end: TimeInterval) -> [YapLipFeatureFrame] {
        frames.filter { $0.timestamp >= start && $0.timestamp <= end }
    }

    public mutating func removeAll() { frames.removeAll() }
}

// MARK: - Which Sentence It Was

/// Compares a line with every sentence there is, by Dynamic Time Warping: the two are laid
/// side by side and each may be stretched a little to fit the other, but no further than a
/// Sakoe-Chiba band allows. The closest three are the answer.
///
/// A sentence is known by how its spelling would look (`YapLipLexicon`), and better, where the
/// user calibrated, by how they once said it.
public struct YapLipDecoder: Sendable {
    public static let minimumFrames = 8

    /// Both sides are brought to this many steps, whatever the camera's frame rate.
    static let steps = 64
    /// How far a step may be from its place, on either side.
    static let band = 9
    /// A line the user recorded themself counts as this much closer.
    static let personalFactor = 0.9
    /// Distances this far apart are a clear win: the softmax's temperature.
    static let temperature = 0.035
    /// A line this far from its best sentence is as likely as not to be none of them.
    static let doubtfulDistance = 0.3

    public let engine: YapLipEngineKind
    public let classifier: YapLipVisemeClassifier
    private let entries: [Entry]

    private struct Entry: Sendable {
        var text: String
        var key: String
        var isPersonal: Bool
        var line: Line
    }

    /// Working out how every sentence looks takes a moment: not on the main thread.
    ///
    /// - Parameter personal: the user's own recordings. Only those of the same engine count:
    ///   the two do not see a mouth alike.
    public init(engine: YapLipEngineKind, phrases: [String], personal: [YapLipPersonalTemplate] = []) {
        self.engine = engine
        let own = personal.filter { $0.engine == engine }
        let usual = YapLipVisemeClassifier(engine: engine)
        let classifier = usual.adapted(by: Self.habits(in: own, seenBy: usual))
        self.classifier = classifier
        var entries = phrases.compactMap { phrase -> Entry? in
            let expected = classifier.trajectory(for: phrase)
            guard let line = Line(rows: expected.rows, duration: expected.duration, classifier: classifier) else { return nil }
            return Entry(text: phrase, key: YapLipPhraseBank.key(phrase), isPersonal: false, line: line)
        }
        entries += own.compactMap { template in
            guard let line = Line(rows: template.rows, duration: template.duration, classifier: classifier) else { return nil }
            return Entry(text: template.phrase, key: YapLipPhraseBank.key(template.phrase), isPersonal: true, line: line)
        }
        self.entries = entries
    }

    public func decode(_ utterance: YapLipUtterance, limit: Int = 3) -> [YapLipCandidate] {
        decode(utterance.frames, limit: limit)
    }

    /// The closest sentences, the likeliest first. None for a face that did not move.
    ///
    /// - Parameter visemes: what a trained model made of the frames, one distribution each.
    ///   Used in place of the classifier's own.
    public func decode(
        _ frames: [YapLipFeatureFrame], visemes: [[Double]]? = nil, limit: Int = 3
    ) -> [YapLipCandidate] {
        guard frames.count >= Self.minimumFrames, let first = frames.first, let last = frames.last,
              let line = Line(
                rows: frames.map(\.features.values), times: frames.map(\.timestamp),
                duration: last.timestamp - first.timestamp, classifier: classifier, visemes: visemes
              ) else { return [] }

        // Each sentence once, by its closest recording or its spelling.
        var best: [String: (entry: Int, distance: Double)] = [:]
        for (index, entry) in entries.enumerated() {
            var distance = Self.distance(line, entry.line) + Self.durationPenalty(line.duration, entry.line.duration)
            if entry.isPersonal { distance *= Self.personalFactor }
            if distance < best[entry.key]?.distance ?? .infinity { best[entry.key] = (index, distance) }
        }
        let ranked = best.values.sorted { ($0.distance, $0.entry) < ($1.distance, $1.entry) }
        guard let nearest = ranked.first?.distance else { return [] }

        // The share of each among all of them, and how much the line looks like a line at all.
        let shares = ranked.map { exp(-($0.distance - nearest) / Self.temperature) }
        let total = shares.reduce(0, +)
        return zip(ranked, shares).prefix(max(limit, 0)).map { match, share in
            let entry = entries[match.entry]
            let trust = 1 / (1 + exp((match.distance - Self.doubtfulDistance) / 0.06))
            return YapLipCandidate(
                text: entry.text, confidence: share / total * trust, distance: match.distance, engine: engine,
                matchedPersonalTemplate: entry.isPersonal
            )
        }
    }

    /// What two engines make of one line together. A sentence both came up with is worth more
    /// than one that only one of them saw.
    public static func merge(_ a: [YapLipCandidate], _ b: [YapLipCandidate], limit: Int = 3) -> [YapLipCandidate] {
        guard !a.isEmpty else { return Array(b.prefix(limit)) }
        guard !b.isEmpty else { return Array(a.prefix(limit)) }
        var merged: [String: YapLipCandidate] = [:]
        for candidate in a + b {
            let key = YapLipPhraseBank.key(candidate.text)
            var sum = merged[key] ?? candidate
            if merged[key] == nil {
                sum.confidence = candidate.confidence / 2
            } else {
                sum.confidence += candidate.confidence / 2
                sum.distance = min(sum.distance, candidate.distance)
                sum.engine = .dualBenchmark
                sum.matchedPersonalTemplate = sum.matchedPersonalTemplate || candidate.matchedPersonalTemplate
            }
            merged[key] = sum
        }
        return Array(
            merged.values.sorted { ($1.confidence, $0.distance, $0.text) < ($0.confidence, $1.distance, $1.text) }.prefix(limit)
        )
    }

    // MARK: Lines

    /// A line made comparable: a fixed number of steps, with whoever's face it is, how far
    /// away it was and how much they move taken out.
    struct Line: Sendable {
        /// `steps` rows of eighteen, each movement around its own mean.
        var features: [Float] = []
        /// `steps` rows of twelve: the square roots of the viseme shares.
        var visemes: [Float] = []
        var duration: TimeInterval
        /// The movements themselves, from this mouth's own rest.
        var rows: [[Double]]

        init?(
            rows: [[Double]], times: [TimeInterval]? = nil, duration: TimeInterval,
            classifier: YapLipVisemeClassifier, visemes given: [[Double]]? = nil
        ) {
            guard rows.count >= 3, duration > 0, rows.allSatisfy({ $0.count == YapLipFeature.count }) else { return nil }
            var steps = Self.resample(rows, times: times)
            let weights = YapLipFeature.weights(for: classifier.engine)

            // Rest is where each movement is least. Some mouths are never quite at zero.
            for feature in 0..<YapLipFeature.count {
                let sorted = steps.map { $0[feature] }.sorted()
                let rest = sorted[sorted.count / 10]
                for index in steps.indices { steps[index][feature] = max(steps[index][feature] - rest, 0) }
            }
            // Silent speech is often made larger than life, or barely made at all.
            let power = steps.reduce(0.0) { sum, row in sum + zip(row, weights).reduce(0) { $0 + $1.0 * $1.0 * $1.1 } }
            let strength = (power / Double(steps.count)).squareRoot()
            guard strength > 0.03 else { return nil }
            let gain = min(max(0.45 / strength, 0.6), 1.8)
            for index in steps.indices { steps[index] = steps[index].map { min($0 * gain, 1) } }
            self.rows = steps
            self.duration = duration

            let shares: [[Double]]
            if let given, given.count == rows.count, given.allSatisfy({ $0.count == YapLipViseme.allCases.count }) {
                shares = Self.resample(given, times: times)
            } else {
                shares = classifier.distributions(ofValues: steps)
            }
            visemes = shares.flatMap { $0.map { Float(max($0, 0).squareRoot()) } }

            let weightSum = weights.reduce(0, +)
            features = [Float](repeating: 0, count: steps.count * YapLipFeature.count)
            for feature in 0..<YapLipFeature.count where weights[feature] > 0 {
                let column = steps.map { $0[feature] }
                let mean = column.reduce(0, +) / Double(column.count)
                let variance = column.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(column.count)
                // A movement that hardly happened is not blown up into one that did.
                let scale = (weights[feature] / weightSum).squareRoot() / max(variance.squareRoot(), 0.08)
                for index in steps.indices {
                    features[index * YapLipFeature.count + feature] = Float((column[index] - mean) * scale)
                }
            }
        }

        static func resample(_ rows: [[Double]], times: [TimeInterval]?) -> [[Double]] {
            let times = times ?? rows.indices.map(Double.init)
            guard let first = times.first, let last = times.last, last > first else { return rows }
            var place = 0
            return (0..<YapLipDecoder.steps).map { step in
                let time = first + (last - first) * Double(step) / Double(YapLipDecoder.steps - 1)
                while place < times.count - 2, times[place + 1] < time { place += 1 }
                let share = min(max((time - times[place]) / (times[place + 1] - times[place]), 0), 1)
                return zip(rows[place], rows[place + 1]).map { $0 + ($1 - $0) * share }
            }
        }
    }

    // MARK: Dynamic Time Warping

    /// Leaving the diagonal costs this much a step, so that a line is not stretched for nothing.
    private static let stretchCost: Float = 0.03

    static func distance(_ a: Line, _ b: Line) -> Double {
        var cost = [Float](repeating: .infinity, count: steps * steps)
        warp(a, b, into: &cost)
        return Double(cost[steps * steps - 1]) / Double(steps)
    }

    /// Which step of `b` goes with each step of `a`.
    static func alignment(_ a: Line, _ b: Line) -> [(a: Int, b: Int)] {
        var cost = [Float](repeating: .infinity, count: steps * steps)
        warp(a, b, into: &cost)
        var row = steps - 1, column = steps - 1
        var path = [(a: row, b: column)]
        while row > 0 || column > 0 {
            let diagonal = row > 0 && column > 0 ? cost[(row - 1) * steps + column - 1] : .infinity
            let up = row > 0 ? cost[(row - 1) * steps + column] : .infinity
            let left = column > 0 ? cost[row * steps + column - 1] : .infinity
            if diagonal <= up, diagonal <= left {
                row -= 1
                column -= 1
            } else if up <= left {
                row -= 1
            } else {
                column -= 1
            }
            path.append((row, column))
        }
        return path.reversed()
    }

    private static func warp(_ a: Line, _ b: Line, into cost: inout [Float]) {
        let width = YapLipFeature.count, kinds = YapLipViseme.allCases.count, steps = Self.steps, band = Self.band
        a.features.withUnsafeBufferPointer { aFeatures in
            b.features.withUnsafeBufferPointer { bFeatures in
                a.visemes.withUnsafeBufferPointer { aVisemes in
                    b.visemes.withUnsafeBufferPointer { bVisemes in
                        cost.withUnsafeMutableBufferPointer { cost in
                            for row in 0..<steps {
                                for column in max(row - band, 0)...min(row + band, steps - 1) {
                                    var apart: Float = 0
                                    for index in 0..<width {
                                        let difference = aFeatures[row * width + index] - bFeatures[column * width + index]
                                        apart += difference * difference
                                    }
                                    var alike: Float = 0
                                    for index in 0..<kinds {
                                        alike += aVisemes[row * kinds + index] * bVisemes[column * kinds + index]
                                    }
                                    let here = 0.35 * min(apart, 4) + 0.65 * max(1 - alike, 0)
                                    var before: Float = row == 0 && column == 0 ? 0 : .infinity
                                    if row > 0, column > 0 { before = cost[(row - 1) * steps + column - 1] }
                                    if row > 0 { before = min(before, cost[(row - 1) * steps + column] + stretchCost) }
                                    if column > 0 { before = min(before, cost[row * steps + column - 1] + stretchCost) }
                                    cost[row * steps + column] = here + before
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// People speak slower or faster, but a two-word answer does not take four seconds.
    static func durationPenalty(_ a: TimeInterval, _ b: TimeInterval) -> Double {
        0.3 * max(abs(log(a / b)) - 0.3, 0)
    }

    // MARK: The User's Own Mouth

    /// What sets the user's visemes apart: their recordings laid along what the spelling says,
    /// and the difference between the two averaged. This is what lets ten short lines help with
    /// every other sentence too.
    ///
    /// The difference, and not the recorded mouth itself: that is always partly the sound before
    /// and the sound after, and would make every viseme look more like the others.
    private static func habits(
        in templates: [YapLipPersonalTemplate], seenBy classifier: YapLipVisemeClassifier
    ) -> [YapLipViseme: (sum: [Double], count: Double)] {
        var result: [YapLipViseme: (sum: [Double], count: Double)] = [:]
        for template in templates {
            let expected = classifier.trajectory(for: template.phrase)
            guard let said = Line(rows: template.rows, duration: template.duration, classifier: classifier),
                  let spelled = Line(rows: expected.rows, duration: expected.duration, classifier: classifier) else { continue }
            let labels = (0..<steps).map { expected.visemes[$0 * (expected.visemes.count - 1) / (steps - 1)] }
            for step in alignment(said, spelled) {
                let label = labels[step.b]
                // In the middle of a sound the mouth is most itself.
                let isMiddle = step.b > 0 && step.b < steps - 1 && labels[step.b - 1] == label && labels[step.b + 1] == label
                let weight = isMiddle ? 1 : 0.2
                var seen = result[label] ?? ([Double](repeating: 0, count: YapLipFeature.count), 0)
                for index in seen.sum.indices {
                    seen.sum[index] += weight * (said.rows[step.a][index] - spelled.rows[step.b][index])
                }
                seen.count += weight
                result[label] = seen
            }
        }
        return result
    }
}
