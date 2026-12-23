import Foundation

/// A made-up mouth that says a phrase. It drives the demo where there is no camera, and the
/// tests. It speaks as this module thinks people do, so how well it is read says nothing about
/// how well a real face will be.
public struct YapLipSynthesizer: Sendable {
    /// Whose mouth it is.
    public struct Face: Equatable, Sendable {
        /// How far this mouth goes for each movement, against the usual.
        public var reach: [Double]
        /// Where each movement is at rest.
        public var rest: [Double]

        public static let usual = Face(
            reach: Array(repeating: 1, count: YapLipFeature.count), rest: Array(repeating: 0, count: YapLipFeature.count)
        )

        /// Another face for every seed, up to `strangeness` away from the usual.
        public init(seed: UInt64, strangeness: Double) {
            var random = Random(state: seed)
            reach = YapLipFeature.allCases.map { _ in 1 + random.next(within: strangeness) }
            rest = YapLipFeature.allCases.map { _ in abs(random.next(within: 0.08)) }
        }

        init(reach: [Double], rest: [Double]) {
            self.reach = reach
            self.rest = rest
        }
    }

    public var engine: YapLipEngineKind
    public var face: Face
    /// 1 is the usual pace, 2 twice as fast.
    public var speed: Double
    /// The camera's noise, as a standard deviation.
    public var noise: Double
    public var framesPerSecond: Double
    /// Still for this long before and after.
    public var pause: TimeInterval

    public init(
        engine: YapLipEngineKind, face: Face = .usual, speed: Double = 1, noise: Double = 0.01,
        framesPerSecond: Double = 60, pause: TimeInterval = 0.4
    ) {
        self.engine = engine
        self.face = face
        self.speed = speed
        self.noise = noise
        self.framesPerSecond = framesPerSecond
        self.pause = pause
    }

    /// The frames of `phrase`, from `start` on. The same seed makes the same frames.
    public func frames(saying phrase: String, startingAt start: TimeInterval = 0, seed: UInt64 = 1) -> [YapLipFeatureFrame] {
        var random = Random(state: seed)
        let line = YapLipVisemeClassifier(engine: engine).trajectory(for: phrase)
        let weights = YapLipFeature.weights(for: engine)
        let spoken = line.duration / speed
        let count = Int((spoken + pause * 2) * framesPerSecond)
        // Nobody keeps an even pace: a slow wave speeds the line up here and down there.
        let sway = random.next(within: 0.04), phase = random.next(within: .pi)
        return (0..<count).map { index in
            let time = Double(index) / framesPerSecond
            let place = (time - pause) / spoken
            var row = [Double](repeating: 0, count: YapLipFeature.count)
            if place > 0, place < 1 {
                let warped = min(max(place + sway * sin(place * 2 * .pi + phase) - sway * sin(phase), 0), 1)
                row = line.rows[Int(warped * Double(line.rows.count - 1))]
            }
            let values = row.indices.map { feature -> Double in
                // What the engine cannot see stays at zero.
                guard weights[feature] > 0 else { return 0 }
                return row[feature] * face.reach[feature] + face.rest[feature] + noise * random.gaussian()
            }
            return YapLipFeatureFrame(
                timestamp: start + time, features: YapLipFeatureVector(values: values) ?? .neutral
            )
        }
    }

    /// The same numbers for the same seed, on every machine. SplitMix64.
    struct Random {
        var state: UInt64

        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
        }

        mutating func next(within reach: Double) -> Double { (next() * 2 - 1) * reach }

        mutating func gaussian() -> Double {
            (-2 * log(max(next(), 1e-12))).squareRoot() * cos(2 * .pi * next())
        }
    }
}
