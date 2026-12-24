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
    /// `laser`: the crisp line inside the glow. `mercury` and `neon`: the light over the
    /// outline. Empty for every other shape (`YapGlideTrailShape.coreKind`).
    public private(set) var core: [CGPoint] = []
    /// The dots, dashes or squares of a shape that has them, from the tail to the finger. For
    /// `comet` and `chalk` they lie beside the outline and are filled with it.
    public private(set) var marks: [YapGlideTrailMark] = []
    /// The shape the last `update` was for.
    public private(set) var shape = YapGlideTrailShape.ribbon
    /// Everything drawn is inside this. Null when nothing is.
    public private(set) var bounds: CGRect = .null

    /// How strong the glow around a laser is, next to its core.
    public static let laserGlowAlpha: CGFloat = 0.32

    /// Set it before a trail begins, from `YapGlideTrailStyle.lifetime`. What `init` says of
    /// one that is not a sensible number is so here too.
    public var lifetime: TimeInterval {
        didSet { lifetime = Self.sensible(lifetime) }
    }
    /// Holds a spark's dashes at an even strength, for Reduce Motion.
    public var reducesMotion = false

    private var samples: [Sample] = []
    /// How young each of `nodes` is: 0 where it is about to go out, 1 under the finger.
    private var youths: [CGFloat] = []
    /// `YapGlideTrailPhysics.taper` of the style being drawn.
    private var taper: CGFloat = 0.5
    /// How far the nib is turned across the path at the node before.
    private var nibTurn: CGFloat?

    /// - Parameter lifetime: seconds a point stays part of the trail. Anything that is not
    ///   a sensible number of them is the default.
    public init(lifetime: TimeInterval = YapGlideTrailGeometry.defaultLifetime) {
        self.lifetime = Self.sensible(lifetime)
        samples.reserveCapacity(Self.maximumSamples + 1)
        nodes.reserveCapacity(Self.maximumNodes + 2)
        youths.reserveCapacity(Self.maximumNodes + 2)
        outline.reserveCapacity(2 * (Self.maximumNodes + 2) + 2 * Self.capSteps)
        core.reserveCapacity(2 * (Self.maximumNodes + 2) + 2 * Self.capSteps)
        marks.reserveCapacity(Self.maximumMarks)
    }

    private static func sensible(_ lifetime: TimeInterval) -> TimeInterval {
        lifetime.isFinite && lifetime > 0 ? min(lifetime, 5) : defaultLifetime
    }

    /// Room in each buffer, for the test that none is ever made again.
    var capacities: [Int] {
        [samples.capacity, nodes.capacity, youths.capacity, outline.capacity, core.capacity, marks.capacity]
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
        shape = style.shape
        guard let newest = samples.last else { return }
        let now = now.isFinite ? max(now, newest.time) : newest.time
        dropExpired(now: now)
        let half = style.headHalfWidth
        taper = CGFloat(style.physics.taper)

        guard samples.count > 1 else {
            nodes.append(YapGlideTrailNode(
                center: newest.point, direction: CGVector(dx: 1, dy: 0), halfWidth: half,
                alpha: 1, speed: 0, progress: 1, distance: newest.distance
            ))
            youths.append(1)
            buildDot(style.shape, half: half)
            measure()
            return
        }

        nibTurn = nil
        sampleNodes(shape: style.shape, half: half, now: now)
        switch style.shape {
        case .ribbon, .ink, .hairline, .mist, .keyWake, .graphite:
            Self.trace(nodes, scale: 1, into: &outline)
        case .laser:
            Self.trace(nodes, scale: 1, into: &outline)
            Self.trace(nodes, scale: 0.3, into: &core)
        case .bead:
            placeMarks(shape: .bead, pitch: half * 3.2, length: 0, half: half, now: now)
        case .spark:
            placeMarks(shape: .spark, pitch: half * 4.4, length: half * 2.2, half: half, now: now)
        case .whisperDots:
            placeMarks(shape: .whisperDots, pitch: half * 8, length: 0, half: half, now: now)
        case .nib:
            Self.trace(nodes, scale: 1, into: &outline)
        case .stitch:
            placeMarks(shape: .stitch, pitch: half * 10.5, length: half * 6.5, half: half, now: now)
            slant(by: half * 0.8)
        case .comet:
            Self.trace(nodes, scale: 1, into: &outline)
            scatter(every: 9, half: half, now: now, spark)
        case .mercury:
            Self.trace(nodes, scale: 1, into: &outline)
            Self.trace(
                nodes, scale: Self.highlightScale, shift: Self.highlightShift,
                from: youths.firstIndex { $0 > 0.2 } ?? nodes.count - 1, into: &core
            )
        case .neon:
            Self.trace(nodes, scale: 1, into: &outline)
            Self.trace(nodes, scale: Self.hotScale, into: &core)
        case .pixel:
            placePixels(half: half)
        case .chalk:
            Self.trace(nodes, scale: 1, ragged: 0.22, into: &outline)
            scatter(every: 7, half: half, now: now, dust)
        case .pulse:
            wave(half: half, now: now)
            Self.trace(nodes, scale: 1, into: &outline)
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
        youths.removeAll(keepingCapacity: true)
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
            node.halfWidth = halfWidth(
                shape, head: half, youth: youth, speed: node.speed, distance: node.distance, direction: node.direction
            )
            node.progress = total > 0 ? (distance - first) / total : 1
            nodes.append(node)
            youths.append(youth)
            guard distance < last else { return }
            let next = step * spacing
            step += 1
            // The last step is up to the finger, and never a sliver.
            distance = next < last - spacing * 0.25 ? max(next, distance) : last
        }
    }

    /// The edge of the nib: a line 40° up from level.
    private static let nibEdge = CGVector(dx: 0.766, dy: -0.643)

    private func halfWidth(
        _ shape: YapGlideTrailShape, head: CGFloat, youth: CGFloat, speed: CGFloat, distance: CGFloat,
        direction: CGVector
    ) -> CGFloat {
        let taper = self.taper == 0.5 ? youth.squareRoot() : pow(youth, self.taper)
        switch shape {
        case .hairline, .mist: return head * taper
        case .whisperDots: return head * (0.4 + 0.6 * taper)
        // Falls away right behind the finger: what is left is a spot and not a streak.
        case .keyWake: return head * youth * youth * taper
        case .graphite:
            // The grain of the paper. It goes by the place on the path, so it lies still.
            let grain = 0.12 * sin(distance / 6.5) + 0.07 * sin(distance / 2.3 + 1)
            return head * taper * (1.05 - 0.25 * speed) * (1 + grain)
        case .ribbon: return head * taper
        case .ink: return head * taper * (1.3 - 0.85 * speed)
        case .laser: return head * taper * 1.25
        case .bead: return head * (0.35 + 0.45 * taper)
        case .spark: return head * (0.25 + 0.3 * taper)
        case .nib:
            // 0 along the nib and 1 across it, and eased along the path: a turn swells and
            // does not jump.
            let across = abs(direction.dx * Self.nibEdge.dy - direction.dy * Self.nibEdge.dx)
            let turn = nibTurn.map { $0 + (across - $0) * 0.6 } ?? across
            nibTurn = turn
            return head * taper * (0.14 + 0.86 * turn) * (1.08 - 0.18 * speed)
        case .stitch: return head * (0.7 + 0.3 * taper)
        case .comet: return head * 1.15 * pow(youth, 1.6 + 1.2 * self.taper)
        case .mercury:
            let bead = 0.5 + 0.5 * sin(2 * CGFloat.pi * distance / 26)
            // The necks between the beads thin out toward the tail.
            let neck = 0.30 + 0.70 * Self.ease(youth, 0.10, 0.45)
            return head * 1.2 * taper.squareRoot() * (neck + (1.12 - neck) * bead * bead)
        case .neon: return head * 0.9 * Self.ease(youth, 0, 0.14) * (1 - 0.35 * self.taper * (1 - youth))
        case .pixel: return head * (0.5 + 0.5 * taper)
        case .chalk:
            // Here and there the stick skips, and never under the finger.
            let skips = youth < 0.9 && Self.scatterA((distance / 5).rounded(.down)) > 0.82
            return head * pow(taper, 0.4) * (1.05 - 0.15 * speed) * (skips ? 0.6 : 1)
        case .pulse: return head * (0.4 + 0.6 * taper)
        }
    }

    private static func ease(_ value: CGFloat, _ start: Double, _ end: Double) -> CGFloat {
        CGFloat(YapBounds.smoothstep(Double(value), from: start, to: end))
    }

    /// Two numbers from 0 to 1 that look like chance and go by a place on the path alone, so
    /// what is scattered by them lies still.
    private static func scatterA(_ place: CGFloat) -> CGFloat { fraction(sin(place * 12.9898) * 43_758.5453) }
    private static func scatterB(_ place: CGFloat) -> CGFloat { fraction(sin(place * 78.233 + 1.7) * 12_543.853) }
    private static func fraction(_ value: CGFloat) -> CGFloat { value - value.rounded(.down) }

    // MARK: Outlines

    /// The light on mercury: how wide it is, and where it falls from, both in half widths.
    private static let highlightScale: CGFloat = 0.24
    private static let highlightShift = CGVector(dx: -0.18, dy: -0.31)
    /// The white-hot middle of a neon tube.
    private static let hotScale: CGFloat = 0.36

    /// Up one side of the nodes, round the finger, and down the other.
    ///
    /// - Parameters:
    ///   - shift: how far each center is moved, in half widths of its node.
    ///   - from: the node to begin at.
    ///   - ragged: how much each side is moved in or out by itself, as chalk's. Not under the
    ///     finger.
    private static func trace(
        _ nodes: [YapGlideTrailNode], scale: CGFloat, shift: CGVector = .zero, from: Int = 0, ragged: CGFloat = 0,
        into polygon: inout [CGPoint]
    ) {
        guard var head = nodes.last else { return }
        let fingertip = head.distance
        func edge(_ node: YapGlideTrailNode, _ scale: CGFloat) -> CGPoint {
            var reach = scale
            if ragged > 0, node.distance < fingertip {
                let place = (node.distance / 2.2).rounded(.down)
                reach *= 1 + ragged * (2 * (scale > 0 ? scatterA(place) : scatterB(place)) - 1)
            }
            let point = side(node, reach)
            return CGPoint(x: point.x + shift.dx * node.halfWidth, y: point.y + shift.dy * node.halfWidth)
        }
        for index in from..<nodes.count { polygon.append(edge(nodes[index], scale)) }
        let radius = head.halfWidth * scale
        head.center.x += shift.dx * head.halfWidth
        head.center.y += shift.dy * head.halfWidth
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
        for index in (from..<nodes.count).reversed() { polygon.append(edge(nodes[index], -scale)) }
    }

    private static func side(_ node: YapGlideTrailNode, _ scale: CGFloat) -> CGPoint {
        CGPoint(
            x: node.center.x - node.direction.dy * node.halfWidth * scale,
            y: node.center.y + node.direction.dx * node.halfWidth * scale
        )
    }

    /// A finger at rest still shows where it is.
    private func buildDot(_ shape: YapGlideTrailShape, half: CGFloat) {
        nibTurn = nil
        nodes[0].halfWidth = halfWidth(
            shape, head: half, youth: 1, speed: 0, distance: nodes[0].distance, direction: nodes[0].direction
        )
        let node = nodes[0]
        guard shape.isContinuous else {
            guard shape != .pixel else {
                placePixels(half: half)
                return
            }
            marks.append(YapGlideTrailMark(start: node.center, end: node.center, node: node))
            return
        }
        Self.circle(at: node.center, radius: node.halfWidth, into: &outline)
        switch shape {
        case .laser: Self.circle(at: node.center, radius: node.halfWidth * 0.3, into: &core)
        case .neon: Self.circle(at: node.center, radius: node.halfWidth * Self.hotScale, into: &core)
        case .mercury:
            let light = CGPoint(
                x: node.center.x + Self.highlightShift.dx * node.halfWidth,
                y: node.center.y + Self.highlightShift.dy * node.halfWidth
            )
            Self.circle(at: light, radius: node.halfWidth * Self.highlightScale, into: &core)
        default: break
        }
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
    private func placeMarks(
        shape: YapGlideTrailShape, pitch: CGFloat, length: CGFloat, half: CGFloat, now: TimeInterval
    ) {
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
            node.halfWidth = halfWidth(
                shape, head: half, youth: youth, speed: node.speed, distance: node.distance, direction: node.direction
            )
            node.progress = Self.unit((node.distance - first) / max(last - first, 0.001))
            if isHead {
                node.alpha = 1
            } else if shape == .spark, !reducesMotion {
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

    /// Saddle stitches: each dash is slanted across the path, `reach` to either side.
    private func slant(by reach: CGFloat) {
        for index in marks.indices where marks[index].start != marks[index].end {
            let way = marks[index].node.direction
            marks[index].start.x += way.dy * reach
            marks[index].start.y -= way.dx * reach
            marks[index].end.x -= way.dy * reach
            marks[index].end.y += way.dx * reach
        }
    }

    /// One of the marks beside an outline: how far to the side of the path it is, its half
    /// width and its alpha.
    private typealias Fleck = (offset: CGFloat, half: CGFloat, alpha: CGFloat)

    /// A spark off a comet's tail. They fall away as they age, and hold still for Reduce Motion.
    private func spark(_ place: CGFloat, head: CGFloat, youth: CGFloat, half: CGFloat) -> Fleck {
        let drift = reducesMotion ? 2 : 1.5 + 7 * (1 - youth)
        return (
            drift * (0.4 + 0.6 * Self.scatterA(place)),
            head * (0.10 + 0.16 * Self.scatterB(place)) * youth.squareRoot(),
            youth * (0.55 + 0.45 * Self.scatterB(place))
        )
    }

    /// The dust beside a stroke of chalk.
    private func dust(_ place: CGFloat, head: CGFloat, youth: CGFloat, half: CGFloat) -> Fleck {
        (half + 1.5 + 3 * Self.scatterA(place), 0.5 + 0.4 * Self.scatterB(place), 0.5 * youth)
    }

    /// Marks on either side of the outline in turn, every `pitch` points from where the finger
    /// came down. None at the very tail, and none right behind the finger.
    private func scatter(
        every pitch: CGFloat, half: CGFloat, now: TimeInterval,
        _ fleck: (_ place: CGFloat, _ head: CGFloat, _ youth: CGFloat, _ half: CGFloat) -> Fleck
    ) {
        guard let head = nodes.last else { return }
        let first = nodes[0].distance
        var pitch = pitch
        while (head.distance - first) / pitch > CGFloat(Self.maximumMarks - 3) { pitch *= 2 }
        var node = 0
        var step = (first / pitch).rounded(.up)
        while step * pitch < head.distance {
            defer { step += 1 }
            let distance = step * pitch
            while node < nodes.count - 1, nodes[node + 1].distance <= distance { node += 1 }
            var beside = nodes[node]
            let youth = youths[node]
            guard youth > 0.05, youth < 0.85 else { continue }
            // Between two nodes, so that it lies still while they come and go.
            let along = distance - beside.distance
            let mark = fleck(step, half, youth, beside.halfWidth)
            let side: CGFloat = step.truncatingRemainder(dividingBy: 2) == 0 ? -1 : 1
            beside.center.x += beside.direction.dx * along - beside.direction.dy * side * mark.offset
            beside.center.y += beside.direction.dy * along + beside.direction.dx * side * mark.offset
            beside.halfWidth = mark.half
            beside.alpha = mark.alpha
            marks.append(YapGlideTrailMark(start: beside.center, end: beside.center, node: beside))
        }
    }

    /// Squares on a grid that is fixed to the keyboard, each a quarter dimmer than the last as
    /// it goes out.
    private func placePixels(half: CGFloat) {
        let grid = 2 * half + 1
        // Where there are more cells than there is room for: every second node, then every fourth.
        var stride = 1
        let last = nodes.count - 1
        while true {
            marks.removeAll(keepingCapacity: true)
            var fits = true
            for index in nodes.indices where index % stride == 0 || index == last {
                var node = nodes[index]
                let cell = CGPoint(x: (node.center.x / grid).rounded() * grid, y: (node.center.y / grid).rounded() * grid)
                let strength = index == last ? 1 : max((youths[index] * 4).rounded(.up) / 4, 0.25)
                let side = (grid - 1) * (0.45 + 0.55 * strength)
                node.center = cell
                node.halfWidth = side / 2
                node.alpha = strength - 0.125
                let mark = YapGlideTrailMark(start: cell, end: cell, node: node)
                if let before = marks.last, before.start == cell {
                    // The cell of the mark before: it is as young as the youngest node in it.
                    marks[marks.count - 1] = mark
                    continue
                }
                guard marks.count < Self.maximumMarks - 3 || index == last else {
                    fits = false
                    break
                }
                marks.append(mark)
            }
            if fits { return }
            stride *= 2
        }
    }

    /// Moves the line's centers onto a wave that runs along it toward the finger. It is flat
    /// at both ends: the head stays under the finger.
    private func wave(half: CGFloat, now: TimeInterval) {
        let period: TimeInterval = 0.42
        let turn = reducesMotion ? 0 : CGFloat(now.truncatingRemainder(dividingBy: period) / period)
        for index in nodes.indices {
            let node = nodes[index]
            let youth = youths[index]
            let envelope = Self.ease(youth, 0, 0.25) * (1 - Self.ease(youth, 0.78, 1))
            // A fast finger makes a taller wave.
            let reach = half * 5 * (0.45 + 0.55 * node.speed) * envelope
                * sin(2 * CGFloat.pi * (node.distance / 22 - turn))
            nodes[index].center.x -= node.direction.dy * reach
            nodes[index].center.y += node.direction.dx * reach
        }
        // Every center first, and then which way the line goes there.
        for index in nodes.indices {
            let before = nodes[max(index - 1, 0)].center
            let after = nodes[min(index + 1, nodes.count - 1)].center
            let (dx, dy) = (after.x - before.x, after.y - before.y)
            let length = Self.length(dx, dy)
            guard length > 0.001 else { continue }
            nodes[index].direction = CGVector(dx: dx / length, dy: dy / length)
        }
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
