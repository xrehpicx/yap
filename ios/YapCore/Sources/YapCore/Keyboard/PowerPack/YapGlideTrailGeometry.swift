import CoreGraphics
import Foundation

/// One place along a trail.
public struct YapGlideTrailNode: Equatable, Sendable {
    public var center: CGPoint
    /// Which way the finger was going, one point long.
    public var direction: CGVector
    public var halfWidth: CGFloat
    /// 0 at the tail to 1 at the finger.
    public var alpha: CGFloat
    /// 0 for a finger at rest to 1 for a fast one.
    public var speed: CGFloat
    /// 0 at the tail to 1 at the finger.
    public var progress: CGFloat
    /// Points along the path since the finger came down.
    public var distance: CGFloat
}

/// One dot or dash of a trail that is drawn in pieces: a line with round ends from `start`
/// to `end`, `halfWidth` to either side. For a dot the two are the same.
public struct YapGlideTrailMark: Equatable, Sendable {
    public var start: CGPoint
    public var end: CGPoint
    /// Its middle, for its width, its alpha and its color.
    public var node: YapGlideTrailNode

    public var halfWidth: CGFloat { node.halfWidth }
    public var alpha: CGFloat { node.alpha }
}

/// Turns the points a finger goes through into what is drawn behind it.
///
/// Feed it with `append` and call `update` once a frame; then read `outline`, `core`,
/// `nodes` and `marks`. All of its storage is made in `init` and used again for every
/// frame: neither call allocates. It is a class for that reason, so that a copy is never
/// made of it, and belongs to whoever draws the trail, on one thread.
///
/// Read the arrays in place. Keeping a copy of one across an `update` makes the next one
/// allocate.
public final class YapGlideTrailGeometry {
    /// How long a point stays part of the trail.
    public static let defaultLifetime: TimeInterval = 0.160
    /// Points kept: 160 ms of a 240 Hz touch screen is 39.
    public static let maximumSamples = 96
    public static let maximumNodes = 160
    public static let maximumMarks = 64
    /// The speed counted as fast, in points a second: across a keyboard in a quarter of one.
    public static let fullSpeed: CGFloat = 1_600

    /// Points between two nodes, unless the path is too long for `maximumNodes`.
    static let nodeSpacing: CGFloat = 3
    static let capSteps = 8
    /// Nothing this far away is on a screen, and its square is still a number.
    private static let farthest: CGFloat = 100_000

    private struct Sample {
        var point: CGPoint
        var time: TimeInterval
        /// Smoothed, in points a second.
        var speed: CGFloat
        var distance: CGFloat
    }

    // MARK: What is drawn

    /// From the tail to the finger. Empty when there is nothing to draw.
    public private(set) var nodes: [YapGlideTrailNode] = []
    /// A closed polygon around the trail, round at the finger, to be filled with the
    /// nonzero rule. For `laser` it is the glow. Empty for a shape drawn in marks.
    public private(set) var outline: [CGPoint] = []
    /// `laser`: the crisp line inside the glow. Empty for every other shape.
    public private(set) var core: [CGPoint] = []
    /// `bead` and `spark`: the dots or dashes, from the tail to the finger.
    public private(set) var marks: [YapGlideTrailMark] = []
    /// Everything drawn is inside this. Null when nothing is.
    public private(set) var bounds: CGRect = .null

    /// How strong the glow around a laser is, next to its core.
    public static let laserGlowAlpha: CGFloat = 0.32

    public let lifetime: TimeInterval
    /// Holds a spark's dashes at an even strength, for Reduce Motion.
    public var reducesMotion = false

    private var samples: [Sample] = []

    /// - Parameter lifetime: seconds a point stays part of the trail. Anything that is not
    ///   a sensible number of them is the default.
    public init(lifetime: TimeInterval = YapGlideTrailGeometry.defaultLifetime) {
        self.lifetime = lifetime.isFinite && lifetime > 0 ? min(lifetime, 5) : Self.defaultLifetime
        samples.reserveCapacity(Self.maximumSamples + 1)
        nodes.reserveCapacity(Self.maximumNodes + 2)
        outline.reserveCapacity(2 * (Self.maximumNodes + 2) + 2 * Self.capSteps)
        core.reserveCapacity(2 * (Self.maximumNodes + 2) + 2 * Self.capSteps)
        marks.reserveCapacity(Self.maximumMarks)
    }

    /// Room in each buffer, for the test that none is ever made again.
    var capacities: [Int] {
        [samples.capacity, nodes.capacity, outline.capacity, core.capacity, marks.capacity]
    }

    public var isEmpty: Bool { samples.isEmpty }

    // MARK: Feeding

    /// Forgets the path. The storage stays.
    public func reset() {
        samples.removeAll(keepingCapacity: true)
        clearOutput()
    }

    /// The finger is at `point`. One that is not a number, or nowhere near a screen, is
    /// left out, and so is one from before the last.
    public func append(_ point: CGPoint, at time: TimeInterval) {
        guard point.x.isFinite, point.y.isFinite, time.isFinite,
              abs(point.x) <= Self.farthest, abs(point.y) <= Self.farthest else { return }
        guard let last = samples.last else {
            samples.append(Sample(point: point, time: time, speed: 0, distance: 0))
            return
        }
        guard time >= last.time else { return }
        let step = Self.length(point.x - last.point.x, point.y - last.point.y)
        // A finger that has not moved adds nothing to the path.
        guard step >= 0.25 else { return }
        // Two points in one event can carry the same time: as if a 240 Hz screen's apart.
        let elapsed = max(time - last.time, 1.0 / 240)
        let speed = min(step / CGFloat(elapsed), Self.fullSpeed * 4)
        // The first step has no speed before it to be smoothed with.
        let smoothed = samples.count == 1 ? speed : last.speed + (speed - last.speed) * 0.35
        samples.append(Sample(point: point, time: time, speed: smoothed, distance: last.distance + step))
        if samples.count == 2 { samples[0].speed = speed }
        if samples.count > Self.maximumSamples { samples.removeFirst(samples.count - Self.maximumSamples) }
    }

    // MARK: Building

    /// Works out what is drawn at `now`. Once a frame, also while the finger rests: the
    /// tail keeps catching up with it, down to a dot.
    public func update(style: YapGlideTrailStyle, now: TimeInterval) {
        clearOutput()
        guard let newest = samples.last else { return }
        let now = now.isFinite ? max(now, newest.time) : newest.time
        dropExpired(now: now)
        let half = style.width.headHalfWidth

        guard samples.count > 1 else {
            nodes.append(YapGlideTrailNode(
                center: newest.point, direction: CGVector(dx: 1, dy: 0), halfWidth: half,
                alpha: 1, speed: 0, progress: 1, distance: newest.distance
            ))
            buildDot(style.shape, half: half)
            measure()
            return
        }

        sampleNodes(shape: style.shape, half: half, now: now)
        switch style.shape {
        case .ribbon, .ink:
            Self.trace(nodes, scale: 1, into: &outline)
        case .laser:
            Self.trace(nodes, scale: 1, into: &outline)
            Self.trace(nodes, scale: 0.3, into: &core)
        case .bead:
            placeMarks(pitch: half * 3.2, length: 0, half: half, now: now)
        case .spark:
            placeMarks(pitch: half * 4.4, length: half * 2.2, half: half, now: now)
        }
        measure()
    }

    /// Adds `polygon`, `outline` or `core`, to a path. A `CGPath` makes room for itself: to
    /// draw without any allocation, give the points to `CGContext` instead.
    public static func add(_ polygon: [CGPoint], to path: CGMutablePath) {
        guard polygon.count > 2 else { return }
        path.move(to: polygon[0])
        for index in 1..<polygon.count { path.addLine(to: polygon[index]) }
        path.closeSubpath()
    }

    private func clearOutput() {
        nodes.removeAll(keepingCapacity: true)
        outline.removeAll(keepingCapacity: true)
        core.removeAll(keepingCapacity: true)
        marks.removeAll(keepingCapacity: true)
        bounds = .null
    }

    private func dropExpired(now: TimeInterval) {
        var gone = 0
        // The one under the finger always stays.
        while gone < samples.count - 1, now - samples[gone].time > lifetime { gone += 1 }
        if gone > 0 { samples.removeFirst(gone) }
    }

    // MARK: Along the path

    /// The place `distance` along the path, between the samples `segment` and the next, on
    /// a curve through all of them.
    private func place(at distance: CGFloat, segment: Int, now: TimeInterval) -> YapGlideTrailNode {
        let a = samples[segment]
        let b = samples[segment + 1]
        let span = max(b.distance - a.distance, 0.001)
        let t = min(max((distance - a.distance) / span, 0), 1)

        // The way the curve goes through a sample is from the one before to the one after,
        // counted by how far apart they are, so that uneven samples make no loops.
        let before = segment > 0 ? samples[segment - 1] : a
        let after = segment + 2 < samples.count ? samples[segment + 2] : b
        let inSpan = max(b.distance - before.distance, 0.001)
        let outSpan = max(after.distance - a.distance, 0.001)
        let ax = (b.point.x - before.point.x) / inSpan * span
        let ay = (b.point.y - before.point.y) / inSpan * span
        let bx = (after.point.x - a.point.x) / outSpan * span
        let by = (after.point.y - a.point.y) / outSpan * span

        let t2 = t * t
        let t3 = t2 * t
        let h00 = 2 * t3 - 3 * t2 + 1
        let h10 = t3 - 2 * t2 + t
        let h01 = 3 * t2 - 2 * t3
        let h11 = t3 - t2
        let center = CGPoint(
            x: h00 * a.point.x + h10 * ax + h01 * b.point.x + h11 * bx,
            y: h00 * a.point.y + h10 * ay + h01 * b.point.y + h11 * by
        )
        let d00 = 6 * t2 - 6 * t
        let d10 = 3 * t2 - 4 * t + 1
        let d11 = 3 * t2 - 2 * t
        var dx = d00 * (a.point.x - b.point.x) + d10 * ax + d11 * bx
        var dy = d00 * (a.point.y - b.point.y) + d10 * ay + d11 * by
        var length = Self.length(dx, dy)
        if length < 0.001 {
            // The finger turned right round here.
            dx = b.point.x - a.point.x
            dy = b.point.y - a.point.y
            length = max(Self.length(dx, dy), 0.001)
        }

        let time = a.time + (b.time - a.time) * TimeInterval(t)
        let youth = Self.unit(CGFloat(1 - (now - time) / lifetime))
        return YapGlideTrailNode(
            center: center,
            direction: CGVector(dx: dx / length, dy: dy / length),
            halfWidth: 0,
            alpha: youth * youth * (3 - 2 * youth),
            speed: Self.unit((a.speed + (b.speed - a.speed) * t) / Self.fullSpeed),
            // Its youth for now: the width is worked out from it.
            progress: youth,
            distance: distance
        )
    }

    /// Nodes at even distances counted from where the finger came down, not from the tail:
    /// they stay where they are as the tail moves up, and the outline does not shimmer.
    private func sampleNodes(shape: YapGlideTrailShape, half: CGFloat, now: TimeInterval) {
        let first = samples[0].distance
        let last = samples[samples.count - 1].distance
        let total = last - first
        var spacing = Self.nodeSpacing
        while total / spacing > CGFloat(Self.maximumNodes - 2) { spacing *= 2 }

        var segment = 0
        var distance = first
        var step = (first / spacing).rounded(.down) + 1
        while true {
            while segment < samples.count - 2, samples[segment + 1].distance < distance { segment += 1 }
            var node = place(at: distance, segment: segment, now: now)
            let youth = distance >= last ? 1 : node.progress
            if distance >= last { node.alpha = 1 }
            node.halfWidth = Self.halfWidth(shape, head: half, youth: youth, speed: node.speed)
            node.progress = total > 0 ? (distance - first) / total : 1
            nodes.append(node)
            guard distance < last else { return }
            let next = step * spacing
            step += 1
            // The last step is up to the finger, and never a sliver.
            distance = next < last - spacing * 0.25 ? max(next, distance) : last
        }
    }

    private static func halfWidth(
        _ shape: YapGlideTrailShape, head: CGFloat, youth: CGFloat, speed: CGFloat
    ) -> CGFloat {
        let taper = youth.squareRoot()
        switch shape {
        case .ribbon: return head * taper
        case .ink: return head * taper * (1.3 - 0.85 * speed)
        case .laser: return head * taper * 1.25
        case .bead: return head * (0.35 + 0.45 * taper)
        case .spark: return head * (0.25 + 0.3 * taper)
        }
    }

    // MARK: Outlines

    /// Up one side of the nodes, round the finger, and down the other.
    private static func trace(_ nodes: [YapGlideTrailNode], scale: CGFloat, into polygon: inout [CGPoint]) {
        guard let head = nodes.last else { return }
        for index in nodes.indices { polygon.append(side(nodes[index], scale)) }
        let radius = head.halfWidth * scale
        for step in 1..<capSteps {
            // From the left of the finger's direction, over its front, to the right.
            let angle = CGFloat.pi / 2 - CGFloat.pi * CGFloat(step) / CGFloat(capSteps)
            let along = cos(angle) * radius
            let across = sin(angle) * radius
            polygon.append(CGPoint(
                x: head.center.x + head.direction.dx * along - head.direction.dy * across,
                y: head.center.y + head.direction.dy * along + head.direction.dx * across
            ))
        }
        for index in nodes.indices.reversed() { polygon.append(side(nodes[index], -scale)) }
    }

    private static func side(_ node: YapGlideTrailNode, _ scale: CGFloat) -> CGPoint {
        CGPoint(
            x: node.center.x - node.direction.dy * node.halfWidth * scale,
            y: node.center.y + node.direction.dx * node.halfWidth * scale
        )
    }

    /// A finger at rest still shows where it is.
    private func buildDot(_ shape: YapGlideTrailShape, half: CGFloat) {
        nodes[0].halfWidth = Self.halfWidth(shape, head: half, youth: 1, speed: 0)
        let node = nodes[0]
        guard shape.isContinuous else {
            marks.append(YapGlideTrailMark(start: node.center, end: node.center, node: node))
            return
        }
        Self.circle(at: node.center, radius: node.halfWidth, into: &outline)
        if shape == .laser { Self.circle(at: node.center, radius: node.halfWidth * 0.3, into: &core) }
    }

    private static func circle(at center: CGPoint, radius: CGFloat, into polygon: inout [CGPoint]) {
        let count = 2 * capSteps
        for step in 0..<count {
            let angle = 2 * CGFloat.pi * CGFloat(step) / CGFloat(count)
            polygon.append(CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius))
        }
    }

    // MARK: Marks

    /// Dots or dashes every `pitch` points, counted from where the finger came down: they
    /// lie still on the path while the trail moves over them.
    private func placeMarks(pitch: CGFloat, length: CGFloat, half: CGFloat, now: TimeInterval) {
        let first = samples[0].distance
        let last = samples[samples.count - 1].distance
        // On a path too long for so many, every second one, then every fourth.
        var pitch = pitch
        while (last - first) / pitch > CGFloat(Self.maximumMarks - 3) { pitch *= 2 }

        var segment = 0
        var step = (first / pitch).rounded(.up)
        while step * pitch < last {
            let start = step * pitch
            let end = min(start + length, last)
            step += 1
            append(from: start, to: end, segment: &segment, now: now)
        }
        // One under the finger, always.
        append(from: last, to: last, segment: &segment, now: now)
        for index in marks.indices {
            var node = marks[index].node
            let isHead = index == marks.count - 1
            let youth = isHead ? 1 : node.progress
            let shape: YapGlideTrailShape = length > 0 ? .spark : .bead
            node.halfWidth = Self.halfWidth(shape, head: half, youth: youth, speed: node.speed)
            node.progress = Self.unit((node.distance - first) / max(last - first, 0.001))
            if isHead {
                node.alpha = 1
            } else if length > 0, !reducesMotion {
                node.alpha = Self.unit(node.alpha * Self.pulse(distance: node.distance, now: now))
            }
            marks[index].node = node
        }
    }

    private func append(
        from start: CGFloat, to end: CGFloat, segment: inout Int, now: TimeInterval
    ) {
        func find(_ distance: CGFloat) {
            while segment < samples.count - 2, samples[segment + 1].distance < distance { segment += 1 }
        }
        find(start)
        let from = place(at: start, segment: segment, now: now)
        guard end > start else {
            marks.append(YapGlideTrailMark(start: from.center, end: from.center, node: from))
            return
        }
        find((start + end) / 2)
        let middle = place(at: (start + end) / 2, segment: segment, now: now)
        find(end)
        let to = place(at: end, segment: segment, now: now)
        marks.append(YapGlideTrailMark(start: from.center, end: to.center, node: middle))
    }

    /// Seconds from one wave to the next.
    private static let pulsePeriod: TimeInterval = 0.4

    /// 0.55 to 1: a wave that runs along the dashes toward the finger, 2.5 times a second.
    /// At full strength for a time or a distance that is not a number.
    static func pulse(distance: CGFloat, now: TimeInterval) -> CGFloat {
        guard distance.isFinite, now.isFinite else { return 1 }
        // The remainder first: a time can be too large to be multiplied.
        let turns = now.truncatingRemainder(dividingBy: pulsePeriod) / pulsePeriod - Double(distance / 90)
        return 0.775 + 0.225 * CGFloat(cos(2 * Double.pi * turns))
    }

    /// `value` kept between 0 and 1, and 0 for one that is not a number.
    private static func unit(_ value: CGFloat) -> CGFloat {
        value > 0 ? min(value, 1) : 0
    }

    // MARK: Measuring

    private func measure() {
        var minX = CGFloat.infinity
        var minY = CGFloat.infinity
        var maxX = -CGFloat.infinity
        var maxY = -CGFloat.infinity
        func include(_ point: CGPoint, _ reach: CGFloat) {
            minX = min(minX, point.x - reach)
            minY = min(minY, point.y - reach)
            maxX = max(maxX, point.x + reach)
            maxY = max(maxY, point.y + reach)
        }
        for index in outline.indices { include(outline[index], 0) }
        for index in marks.indices {
            include(marks[index].start, marks[index].node.halfWidth)
            include(marks[index].end, marks[index].node.halfWidth)
        }
        guard minX <= maxX, minY <= maxY else { return }
        bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func length(_ dx: CGFloat, _ dy: CGFloat) -> CGFloat {
        (dx * dx + dy * dy).squareRoot()
    }
}
