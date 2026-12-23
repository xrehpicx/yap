import Foundation

// Silent Lip-Reading (Beta): what the two engines hand over, and what comes back.
//
// Nothing in this folder touches a camera. The app reads a face, with ARKit or with Vision,
// and gives this module eighteen numbers per frame. YapCore is linked by the keyboard, which
// iOS keeps away from the camera, so it stays plain Swift: no capture, no model, no picture.

// MARK: - Engines

public enum YapLipEngineKind: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Engine A: the TrueDepth camera's blend shapes, through ARKit.
    case arkitTrueDepth
    /// Engine B: the lips' outline in the ordinary picture, through Vision.
    case visionVisual
    /// Both, on the very same frames.
    case dualBenchmark

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .arkitTrueDepth: return "ARKit TrueDepth 60fps"
        case .visionVisual: return "Vision + Neural Lip-ROI"
        case .dualBenchmark: return "Compare Both"
        }
    }

    /// For the picker.
    public var shortTitle: String {
        switch self {
        case .arkitTrueDepth: return "ARKit TrueDepth"
        case .visionVisual: return "Vision Visual"
        case .dualBenchmark: return "Compare Both"
        }
    }

    /// The engines that run when this is chosen.
    public var engines: [YapLipEngineKind] {
        self == .dualBenchmark ? [.arkitTrueDepth, .visionVisual] : [self]
    }
}

/// What runs for what was asked. A device without the TrueDepth camera never sees an error:
/// Vision takes over, and the sheet says so.
public struct YapLipEnginePlan: Equatable, Sendable {
    public static let trueDepthNotice = "TrueDepth required for ARKit — Vision engine active"
    public static let demoNotice = "TrueDepth required for ARKit — running the synthetic demo"

    public var engines: [YapLipEngineKind]
    /// No camera to read: a made-up mouth drives the engines instead.
    public var isDemo: Bool
    public var notice: String?

    public init(engines: [YapLipEngineKind], isDemo: Bool, notice: String?) {
        self.engines = engines
        self.isDemo = isDemo
        self.notice = notice
    }

    public static func resolve(
        requested: YapLipEngineKind, supportsTrueDepth: Bool, hasCamera: Bool
    ) -> YapLipEnginePlan {
        let needsTrueDepth = requested.engines.contains(.arkitTrueDepth)
        guard hasCamera else {
            return YapLipEnginePlan(
                engines: requested.engines, isDemo: true, notice: needsTrueDepth ? demoNotice : nil
            )
        }
        guard needsTrueDepth, !supportsTrueDepth else {
            return YapLipEnginePlan(engines: requested.engines, isDemo: false, notice: nil)
        }
        return YapLipEnginePlan(engines: [.visionVisual], isDemo: false, notice: trueDepthNotice)
    }
}

// MARK: - Features

/// The eighteen movements of the mouth, jaw and tongue every frame is described by. Each runs
/// from 0, at rest, to 1. They are ARKit's; Vision's outline is turned into the same ones.
public enum YapLipFeature: Int, CaseIterable, Sendable {
    case jawOpen, jawForward, mouthClose, mouthFunnel, mouthPucker
    case mouthSmileLeft, mouthSmileRight, mouthFrownLeft, mouthFrownRight
    case mouthStretchLeft, mouthStretchRight, mouthPressLeft, mouthPressRight
    case mouthRollLower, mouthRollUpper, mouthShrugLower, mouthShrugUpper
    case tongueOut

    public static let count = allCases.count

    /// How much each movement says about which sound is being made, seen by `engine`. Zero is
    /// a movement the engine cannot see: an outline has no tongue and no depth.
    public static func weights(for engine: YapLipEngineKind) -> [Double] {
        allCases.map { feature in
            switch (feature, engine) {
            case (.tongueOut, .visionVisual), (.jawForward, .visionVisual): return 0
            case (.mouthShrugLower, .visionVisual), (.mouthShrugUpper, .visionVisual): return 0
            case (.jawOpen, _): return 1.6
            case (.mouthPucker, _), (.mouthFunnel, _): return 1.3
            case (.mouthClose, _), (.mouthRollLower, _), (.mouthRollUpper, _): return 1.1
            case (.jawForward, _), (.mouthShrugLower, _), (.mouthShrugUpper, _): return 0.6
            // The two sides move together: each counts for half.
            case (.mouthFrownLeft, _), (.mouthFrownRight, _): return 0.3
            case (.tongueOut, _): return 1
            default: return 0.6
            }
        }
    }
}

public struct YapLipPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    func distance(to other: YapLipPoint) -> Double { hypot(x - other.x, y - other.y) }
}

/// The lips as Vision outlines them, in any one unit with `y` pointing up. The distance
/// between the eyes is the ruler, so how far away the face is makes no difference.
public struct YapLipContours: Equatable, Sendable {
    public var outer: [YapLipPoint]
    public var inner: [YapLipPoint]
    public var eyeDistance: Double

    public init(outer: [YapLipPoint], inner: [YapLipPoint], eyeDistance: Double) {
        self.outer = outer
        self.inner = inner
        self.eyeDistance = eyeDistance
    }
}

/// What can be measured on an outline.
public struct YapLipGeometry: Equatable, Sendable {
    /// Width of the mouth over the distance between the eyes.
    public var width: Double
    /// Height of the opening between the lips, over the distance between the eyes.
    public var aperture: Double
    /// Height of the opening over its width.
    public var aspect: Double
    /// Area inside the outer outline, over the square of the distance between the eyes.
    public var area: Double
    public var upperLip: Double
    public var lowerLip: Double
    /// How far the corners are above the middle of the mouth.
    public var cornerLift: Double

    public init?(_ contours: YapLipContours) {
        let outer = contours.outer, inner = contours.inner, ruler = contours.eyeDistance
        guard outer.count >= 4, inner.count >= 3, ruler > 0, ruler.isFinite,
              (outer + inner).allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let (left, right) = Self.corners(of: outer) else { return nil }

        // Straight along the line between the corners: a tilted head is not a crooked mouth.
        let angle = atan2(right.y - left.y, right.x - left.x)
        let cosine = cos(-angle), sine = sin(-angle)
        func upright(_ point: YapLipPoint) -> YapLipPoint {
            let x = point.x - left.x, y = point.y - left.y
            return YapLipPoint(x: (x * cosine - y * sine) / ruler, y: (x * sine + y * cosine) / ruler)
        }
        let edge = outer.map(upright), opening = inner.map(upright)
        let span = left.distance(to: right) / ruler

        // Heights are taken over the middle half, where the lips are and the corners are not.
        func middle(_ points: [YapLipPoint]) -> [Double] {
            let near = points.filter { $0.x > span * 0.25 && $0.x < span * 0.75 }.map(\.y)
            return near.isEmpty ? points.map(\.y) : near
        }
        let outerY = middle(edge), innerY = middle(opening)
        let top = outerY.max() ?? 0, bottom = outerY.min() ?? 0
        let innerTop = innerY.max() ?? 0, innerBottom = innerY.min() ?? 0
        width = span
        aperture = max(innerTop - innerBottom, 0)
        let innerWidth = (opening.map(\.x).max() ?? 0) - (opening.map(\.x).min() ?? 0)
        aspect = innerWidth > 0 ? aperture / innerWidth : 0
        upperLip = max(top - innerTop, 0)
        lowerLip = max(innerBottom - bottom, 0)
        cornerLift = -(innerTop + innerBottom) / 2
        var twiceArea = 0.0
        for index in edge.indices {
            let next = edge[(index + 1) % edge.count]
            twiceArea += edge[index].x * next.y - next.x * edge[index].y
        }
        area = abs(twiceArea) / 2
    }

    /// The two points furthest apart, side by side rather than one above the other.
    private static func corners(of outline: [YapLipPoint]) -> (left: YapLipPoint, right: YapLipPoint)? {
        var best: (left: YapLipPoint, right: YapLipPoint)?
        var furthest = 0.0
        for a in outline {
            for b in outline where b.x - a.x >= abs(b.y - a.y) {
                let distance = a.distance(to: b)
                if distance > furthest {
                    furthest = distance
                    best = (a, b)
                }
            }
        }
        return best
    }
}

/// Eighteen numbers in `YapLipFeature`'s order, each from 0 to 1.
public struct YapLipFeatureVector: Equatable, Sendable {
    public private(set) var values: [Double]

    public static let neutral = YapLipFeatureVector([:])

    /// Movements that are not named are at rest.
    public init(_ features: [YapLipFeature: Double]) {
        values = YapLipFeature.allCases.map { Self.unit(features[$0] ?? 0) }
    }

    /// `nil` for anything but eighteen numbers.
    public init?(values: [Double]) {
        guard values.count == YapLipFeature.count else { return nil }
        self.values = values.map(Self.unit)
    }

    /// The outline as movements. An outline shows less than a depth camera does, so some are
    /// inferred: a mouth narrower than at rest is puckered, and lips gone thin are rolled in.
    public init(_ geometry: YapLipGeometry) {
        /// A relaxed adult mouth, over the distance between the eyes.
        let restWidth = 0.80, restLip = 0.13
        let narrow = (restWidth - geometry.width) / 0.28
        let wide = (geometry.width - restWidth) / 0.24
        let open = geometry.aperture / 0.52
        let closed = geometry.aperture < 0.03
        let thinUpper = 1 - geometry.upperLip / restLip
        let thinLower = 1 - geometry.lowerLip / restLip
        let press = closed ? max(min(thinUpper, thinLower), 0) : 0
        // Funnelled lips are narrow with a gap between them; puckered ones have next to none.
        let funnel = narrow * min(max(geometry.aspect / 0.45, 0), 1)
        self.init([
            .jawOpen: open,
            .mouthClose: closed ? press * 0.5 : 0,
            .mouthFunnel: funnel,
            .mouthPucker: narrow,
            .mouthSmileLeft: wide * 0.6 + geometry.cornerLift * 3,
            .mouthSmileRight: wide * 0.6 + geometry.cornerLift * 3,
            .mouthFrownLeft: -geometry.cornerLift * 3 - open * 0.6,
            .mouthFrownRight: -geometry.cornerLift * 3 - open * 0.6,
            .mouthStretchLeft: wide,
            .mouthStretchRight: wide,
            .mouthPressLeft: press,
            .mouthPressRight: press,
            .mouthRollLower: thinLower,
            .mouthRollUpper: thinUpper
        ])
    }

    public subscript(_ feature: YapLipFeature) -> Double { values[feature.rawValue] }

    /// How open the mouth is, for the ring around the preview.
    public var openness: Double {
        min(1, self[.jawOpen] * 0.8 + self[.mouthFunnel] * 0.35 + self[.mouthPucker] * 0.15)
    }

    private static func unit(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
}

/// One frame of one engine.
public struct YapLipFeatureFrame: Equatable, Sendable {
    /// Seconds, on the camera's clock.
    public var timestamp: TimeInterval
    public var features: YapLipFeatureVector
    /// How open the mouth is, 0 to 1.
    public var energy: Double
    /// The mouth is moving as it does in speech.
    public var isArticulating: Bool
    /// How long the engine took over this frame.
    public var latencyMilliseconds: Double

    public init(
        timestamp: TimeInterval, features: YapLipFeatureVector, energy: Double? = nil,
        isArticulating: Bool = false, latencyMilliseconds: Double = 0
    ) {
        self.timestamp = timestamp
        self.features = features
        self.energy = energy ?? features.openness
        self.isArticulating = isArticulating
        self.latencyMilliseconds = latencyMilliseconds
    }
}

// MARK: - Results

/// A sentence the lips may have said.
public struct YapLipCandidate: Equatable, Identifiable, Sendable {
    public var text: String
    /// 0 to 1.
    public var confidence: Double
    /// How far the lips were from the template. Smaller is closer.
    public var distance: Double
    public var engine: YapLipEngineKind
    /// It was matched with a line the user recorded, not with one worked out from spelling.
    public var matchedPersonalTemplate: Bool

    public var id: String { "\(engine.rawValue).\(text)" }

    public init(
        text: String, confidence: Double, distance: Double, engine: YapLipEngineKind, matchedPersonalTemplate: Bool
    ) {
        self.text = text
        self.confidence = confidence
        self.distance = distance
        self.engine = engine
        self.matchedPersonalTemplate = matchedPersonalTemplate
    }
}

/// How one engine is doing: the numbers on the telemetry strip.
public struct YapLipEngineMetrics: Equatable, Sendable {
    /// Frames per second are counted over this long.
    static let window: TimeInterval = 2
    static let latencySamples = 180

    public let engine: YapLipEngineKind
    public private(set) var frameCount = 0
    public private(set) var droppedFrames = 0
    public private(set) var isArticulating = false
    public private(set) var topCandidates: [YapLipCandidate] = []
    public private(set) var decodedUtterances = 0
    private var timestamps: [TimeInterval] = []
    private var latencies: [Double] = []

    public init(engine: YapLipEngineKind) {
        self.engine = engine
    }

    /// Rolling, from the camera's own clock.
    public var framesPerSecond: Double {
        guard let first = timestamps.first, let last = timestamps.last, last > first else { return 0 }
        return Double(timestamps.count - 1) / (last - first)
    }

    public var meanLatency: Double {
        latencies.isEmpty ? 0 : latencies.reduce(0, +) / Double(latencies.count)
    }

    /// Nineteen frames in twenty were at least this quick.
    public var p95Latency: Double {
        guard !latencies.isEmpty else { return 0 }
        let sorted = latencies.sorted()
        return sorted[max(Int((Double(sorted.count) * 0.95).rounded(.up)) - 1, 0)]
    }

    public var confidence: Double { topCandidates.first?.confidence ?? 0 }

    public mutating func record(_ frame: YapLipFeatureFrame) {
        // A clock that went backwards is a new session.
        if let last = timestamps.last, frame.timestamp <= last { timestamps.removeAll() }
        frameCount += 1
        isArticulating = frame.isArticulating
        timestamps.append(frame.timestamp)
        timestamps.removeAll { $0 < frame.timestamp - Self.window }
        if frame.latencyMilliseconds.isFinite, frame.latencyMilliseconds >= 0 {
            latencies.append(frame.latencyMilliseconds)
            if latencies.count > Self.latencySamples { latencies.removeFirst(latencies.count - Self.latencySamples) }
        }
    }

    public mutating func recordDrop(_ count: Int = 1) {
        droppedFrames += max(count, 0)
    }

    public mutating func recordDecoding(_ candidates: [YapLipCandidate]) {
        decodedUtterances += 1
        topCandidates = Array(candidates.prefix(3))
    }
}

/// Which of the two is ahead, and by what.
public struct YapLipBenchmarkVerdict: Equatable, Sendable {
    public enum Reason: String, Sendable {
        case confidence = "surer of the sentence"
        case latency = "faster per frame"
    }

    public var winner: YapLipEngineKind
    public var reason: Reason

    /// Being right counts first, as far as confidence can tell. Speed decides only between two
    /// that are about as sure. `nil` until both have read a sentence, or when nothing sets
    /// them apart.
    public static func compare(_ a: YapLipEngineMetrics, _ b: YapLipEngineMetrics) -> YapLipBenchmarkVerdict? {
        guard a.decodedUtterances > 0, b.decodedUtterances > 0 else { return nil }
        if abs(a.confidence - b.confidence) >= 0.05 {
            return YapLipBenchmarkVerdict(winner: a.confidence > b.confidence ? a.engine : b.engine, reason: .confidence)
        }
        guard abs(a.p95Latency - b.p95Latency) >= 0.5 else { return nil }
        return YapLipBenchmarkVerdict(winner: a.p95Latency < b.p95Latency ? a.engine : b.engine, reason: .latency)
    }
}

// MARK: - The Link

/// `yap://lip-read?source=keyboard`: Yap Keyboard asks Yap to read lips, since it may not use
/// the camera itself. `request` names the field the sentence is wanted in.
public enum YapLipReadLink {
    public static let host = "lip-read"

    public struct Request: Equatable, Sendable {
        public var isFromKeyboard: Bool
        public var requestID: UUID?
    }

    public static func url(fromKeyboard: Bool, requestID: UUID? = nil) -> URL {
        var components = URLComponents()
        components.scheme = "yap"
        components.host = host
        var items: [URLQueryItem] = []
        if fromKeyboard { items.append(URLQueryItem(name: "source", value: "keyboard")) }
        if let requestID { items.append(URLQueryItem(name: "request", value: requestID.uuidString)) }
        components.queryItems = items.isEmpty ? nil : items
        // Built from constants: it cannot fail.
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// `nil` when the link asks for something else.
    public static func request(from url: URL) -> Request? {
        guard url.scheme?.lowercased() == "yap", url.host?.lowercased() == host else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        return Request(
            isFromKeyboard: value("source") == "keyboard", requestID: value("request").flatMap(UUID.init(uuidString:))
        )
    }
}

// MARK: - Back to the Keyboard

extension YapSharedStore {
    /// Leaves a lip-read sentence for Yap Keyboard, where it looks for a finished dictation.
    ///
    /// When the keyboard asked for it, its own request is answered, and the keyboard goes by
    /// where the cursor is: straight in at the field it was asked for in, and otherwise behind
    /// Insert and Discard. When it did not ask, or has stopped waiting, the request left here
    /// names no field, so the keyboard always asks first.
    ///
    /// - Returns: the session to show, or `nil` when a voice dictation is under way. That one
    ///   is not cut off: the sentence is on the clipboard. `nil` also under Privacy Lock, when
    ///   nothing is written.
    public func stageLipReadText(
        _ text: String, requestID: UUID?, isDictating: Bool = false, now: Date = Date()
    ) -> YapKeyboardSessionState? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isDictating, !isPrivacyLockOnOrUnknown else { return nil }
        let pending = loadPendingKeyboardRequest()
        let request: YapKeyboardPendingRequest
        if let pending, pending.id == requestID, pending.isLipReading == true {
            request = pending
        } else {
            request = YapKeyboardPendingRequest(startedAt: now, isLipReading: true)
            savePendingKeyboardRequest(request)
        }
        let session = YapKeyboardSessionState(
            status: .completed, finalText: text, finalTextId: UUID(), engineLabel: "Lip-Read", requestId: request.id
        )
        saveKeyboardSession(session)
        return session
    }
}
