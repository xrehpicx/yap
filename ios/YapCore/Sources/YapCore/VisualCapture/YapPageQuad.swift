import Foundation

// The page in front of the camera: a whiteboard, a slide or a sheet of paper, found as four
// corners. Whether four corners are a page, whether they have held still long enough to say
// so on screen, and how the page is laid flat are worked out here, without a camera. Vision
// finds the corners and Core Image moves the pixels; both are the app's (`YapPageVision`),
// since this file is linked into Yap Keyboard as well.
//
// Coordinates run from 0 to 1 with the origin at the top left, whatever the picture's shape.

public struct YapPagePoint: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    func distance(to other: YapPagePoint) -> Double {
        ((x - other.x) * (x - other.x) + (y - other.y) * (y - other.y)).squareRoot()
    }

    func interpolated(to other: YapPagePoint, by t: Double) -> YapPagePoint {
        YapPagePoint(x: x + (other.x - x) * t, y: y + (other.y - y) * t)
    }
}

/// Four corners, each known by its place in the page.
public struct YapPageQuad: Codable, Equatable, Hashable, Sendable {
    public var topLeft: YapPagePoint
    public var topRight: YapPagePoint
    public var bottomRight: YapPagePoint
    public var bottomLeft: YapPagePoint

    public init(topLeft: YapPagePoint, topRight: YapPagePoint, bottomRight: YapPagePoint, bottomLeft: YapPagePoint) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    /// Four corners in any order, put round clockwise from the top left as they are seen. `nil`
    /// for any other number of them.
    public init?(anyOrder points: [YapPagePoint]) {
        guard points.count == 4 else { return nil }
        let middle = YapPagePoint(x: points.map(\.x).reduce(0, +) / 4, y: points.map(\.y).reduce(0, +) / 4)
        // With y going down, a growing angle goes round clockwise.
        let round = points.sorted { atan2($0.y - middle.y, $0.x - middle.x) < atan2($1.y - middle.y, $1.x - middle.x) }
        guard let first = round.indices.min(by: { round[$0].x + round[$0].y < round[$1].x + round[$1].y }) else { return nil }
        let turned = (0..<4).map { round[(first + $0) % 4] }
        self.init(topLeft: turned[0], topRight: turned[1], bottomRight: turned[2], bottomLeft: turned[3])
    }

    public static let full = YapPageQuad(
        topLeft: YapPagePoint(x: 0, y: 0), topRight: YapPagePoint(x: 1, y: 0),
        bottomRight: YapPagePoint(x: 1, y: 1), bottomLeft: YapPagePoint(x: 0, y: 1)
    )

    /// Clockwise from the top left.
    public var corners: [YapPagePoint] { [topLeft, topRight, bottomRight, bottomLeft] }

    /// The part of the picture it covers.
    public var area: Double {
        abs(signedArea)
    }

    private var signedArea: Double {
        let points = corners
        return points.indices.reduce(0) { sum, i in
            let a = points[i], b = points[(i + 1) % 4]
            return sum + (a.x * b.y - b.x * a.y)
        } / 2
    }

    /// Every corner turns the same way: no side crosses another.
    public var isConvex: Bool {
        let points = corners
        let turns = points.indices.map { i -> Double in
            let a = points[i], b = points[(i + 1) % 4], c = points[(i + 2) % 4]
            return (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
        }
        return turns.allSatisfy { $0 > 1e-6 } || turns.allSatisfy { $0 < -1e-6 }
    }

    /// The farthest any corner is from where it is in `other`.
    public func drift(from other: YapPageQuad) -> Double {
        zip(corners, other.corners).map { $0.distance(to: $1) }.max() ?? 0
    }

    public func interpolated(to other: YapPageQuad, by t: Double) -> YapPageQuad {
        YapPageQuad(
            topLeft: topLeft.interpolated(to: other.topLeft, by: t),
            topRight: topRight.interpolated(to: other.topRight, by: t),
            bottomRight: bottomRight.interpolated(to: other.bottomRight, by: t),
            bottomLeft: bottomLeft.interpolated(to: other.bottomLeft, by: t)
        )
    }

    /// The least of the picture a page covers. Smaller, and it is a phone on the table or a
    /// picture on the wall.
    public static let minimumArea = 0.12
    /// More than this is the edge of the picture itself, and there is nothing to lay flat.
    public static let maximumArea = 0.985

    /// Whether this is a page seen from in front or from the side, in a picture of this size:
    /// large enough, not folded over itself, and with no corner so sharp that it is seen from
    /// its edge.
    public func isPlausiblePage(imageWidth: Double, imageHeight: Double) -> Bool {
        guard imageWidth > 0, imageHeight > 0, corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              isConvex, area >= Self.minimumArea, area <= Self.maximumArea else { return false }
        let points = corners.map { YapPagePoint(x: $0.x * imageWidth, y: $0.y * imageHeight) }
        return points.indices.allSatisfy { i in
            let previous = points[(i + 3) % 4], here = points[i], next = points[(i + 1) % 4]
            let before = here.distance(to: previous), after = here.distance(to: next)
            guard before > 0, after > 0 else { return false }
            let cosine = ((previous.x - here.x) * (next.x - here.x) + (previous.y - here.y) * (next.y - here.y))
                / (before * after)
            // Between 45° and 135°.
            return abs(cosine) <= 0.7072
        }
    }

    /// How large the page is once it is flat: its longer sides, so that no line of writing is
    /// squeezed. Whole pixels, and at least one.
    public func flattenedSize(imageWidth: Double, imageHeight: Double) -> (width: Int, height: Int) {
        let points = corners.map { YapPagePoint(x: $0.x * imageWidth, y: $0.y * imageHeight) }
        let width = max(points[0].distance(to: points[1]), points[3].distance(to: points[2]))
        let height = max(points[1].distance(to: points[2]), points[0].distance(to: points[3]))
        return (max(1, Int(width.rounded())), max(1, Int(height.rounded())))
    }
}

/// The projection that takes the unit square to a page's four corners, and back: where a
/// place on the flat page was in the photo.
public struct YapPagePerspective: Equatable, Sendable {
    /// Row by row; the last one is 1.
    public let m: [Double]

    /// `nil` for corners that are no page: three in a line, or two in one place.
    public init?(to quad: YapPageQuad) {
        // Heckbert's closed form, from the unit square to any four corners.
        let (p0, p1, p2, p3) = (quad.topLeft, quad.topRight, quad.bottomRight, quad.bottomLeft)
        let dx1 = p1.x - p2.x, dx2 = p3.x - p2.x, dx3 = p0.x - p1.x + p2.x - p3.x
        let dy1 = p1.y - p2.y, dy2 = p3.y - p2.y, dy3 = p0.y - p1.y + p2.y - p3.y
        let determinant = dx1 * dy2 - dx2 * dy1
        guard determinant.isFinite, abs(determinant) > 1e-12 else { return nil }
        let g = (dx3 * dy2 - dx2 * dy3) / determinant
        let h = (dx1 * dy3 - dx3 * dy1) / determinant
        m = [
            p1.x - p0.x + g * p1.x, p3.x - p0.x + h * p3.x, p0.x,
            p1.y - p0.y + g * p1.y, p3.y - p0.y + h * p3.y, p0.y,
            g, h, 1,
        ]
    }

    /// Where a place on the flat page is in the photo.
    public func point(_ flat: YapPagePoint) -> YapPagePoint {
        let w = m[6] * flat.x + m[7] * flat.y + m[8]
        guard abs(w) > 1e-12 else { return flat }
        return YapPagePoint(
            x: (m[0] * flat.x + m[1] * flat.y + m[2]) / w,
            y: (m[3] * flat.x + m[4] * flat.y + m[5]) / w
        )
    }
}

/// Says when a page has held still long enough to be shown on the viewfinder.
///
/// Vision finds a rectangle in one frame, another in the next and none in the one after. Drawn
/// as they come they are a box that jumps about. Here a page counts once it has been in the
/// same place for `settleTime`, is smoothed while it stays, and goes only after it has been
/// missing for `graceTime`: one bad frame changes nothing.
public struct YapPageStability: Equatable, Sendable {
    public static let settleTime: TimeInterval = 0.45
    public static let graceTime: TimeInterval = 0.5
    public static let minimumSightings = 3
    /// How far a corner may move between two frames, as part of the picture, and still be the
    /// same page held by a hand.
    public static let tolerance = 0.035

    private var candidate: YapPageQuad?
    private var firstSeen: TimeInterval = 0
    private var lastSeen: TimeInterval = 0
    private var sightings = 0

    public init() {}

    /// The page to show. `nil` while there is none that has settled.
    public private(set) var stable: YapPageQuad?

    /// One look at the picture at `time`: the page in it, or `nil`.
    @discardableResult
    public mutating func see(_ quad: YapPageQuad?, at time: TimeInterval) -> YapPageQuad? {
        guard let quad else {
            if candidate != nil, time - lastSeen > Self.graceTime { reset() }
            return stable
        }
        if let known = candidate, time - lastSeen <= Self.graceTime, quad.drift(from: known) <= Self.tolerance {
            candidate = known.interpolated(to: quad, by: 0.4)
            sightings += 1
        } else {
            // Another page, or the camera has moved on.
            stable = nil
            candidate = quad
            firstSeen = time
            sightings = 1
        }
        lastSeen = time
        if sightings >= Self.minimumSightings, time - firstSeen >= Self.settleTime {
            stable = candidate
        }
        return stable
    }

    public mutating func reset() {
        self = YapPageStability()
    }
}

/// What a photo is kept as, now that nobody picks a mode before the shutter.
public enum YapCaptureKindPolicy {
    /// - Parameters:
    ///   - pageAspect: width over height of the page that was laid flat, or `nil` without one.
    ///   - ordinary: what a photo with no page in it is: a whiteboard during a meeting, a
    ///     moment otherwise.
    public static func kind(pageAspect: Double?, ordinary: YapVisualMomentKind) -> YapVisualMomentKind {
        guard let pageAspect, pageAspect.isFinite, pageAspect > 0 else { return ordinary }
        // Upright is a sheet of paper, for which there is no kind of its own.
        guard pageAspect >= 1.1 else { return ordinary }
        // 16:9 and 16:10 are what slides are made in.
        return (1.55...1.95).contains(pageAspect) ? .slide : .whiteboard
    }
}

/// The page found in a photo, and which of its two pictures is the one shown.
public struct YapVisualPage: Codable, Equatable, Sendable {
    /// Where the page was in the original.
    public var quad: YapPageQuad
    /// The flat page is the moment's photo. Otherwise the original is.
    public var usesFlattened: Bool
    /// The other of the two, in `visual-moments/`.
    public var otherFilename: String

    public init(quad: YapPageQuad, usesFlattened: Bool = true, otherFilename: String) {
        self.quad = quad
        self.usesFlattened = usesFlattened
        self.otherFilename = otherFilename
    }
}
