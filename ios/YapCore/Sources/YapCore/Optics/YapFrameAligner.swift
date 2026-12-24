import Foundation

// How far the iPhone has moved between two frames of a long exposure, by looking for the place where
// the two differ least: roughly on a small copy, and then closer on larger ones.
//
// iOS has this too (`VNTranslationalImageRegistrationRequest`). It is not used: it counts in whole
// pixels of the small picture, four of the photo's, follows whatever moves in front of a still scene
// instead of the scene, and is as sure of a shift of 600 pixels on a blank wall as of any other.

/// How bright each pixel of a small frame is, row by row from the top.
public struct YapLumaPlane: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]

    public init?(width: Int, height: Int, pixels: [UInt8]) {
        guard width > 0, height > 0, pixels.count == width * height else { return nil }
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Half as wide and high, four pixels to one.
    func halved() -> YapLumaPlane? {
        let (w, h) = (width / 2, height / 2)
        guard w > 0, h > 0 else { return nil }
        let half = [UInt8](unsafeUninitializedCapacity: w * h) { out, count in
            pixels.withUnsafeBufferPointer { from in
                for y in 0..<h {
                    let upper = y * 2 * width, lower = upper + width
                    for x in 0..<w {
                        let sum = Int(from[upper + 2 * x]) + Int(from[upper + 2 * x + 1]) + Int(from[lower + 2 * x]) + Int(from[lower + 2 * x + 1])
                        out[y * w + x] = UInt8((sum + 2) / 4)
                    }
                }
            }
            count = w * h
        }
        return YapLumaPlane(width: w, height: h, pixels: half)
    }
}

/// Where a frame's picture lies, against the first frame's: this many of its pixels to the right and
/// down. Moved back by as much, the two lie on each other.
public struct YapFrameShift: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public static let none = YapFrameShift(x: 0, y: 0)

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    /// The same in a picture that is this many times as large.
    public func scaled(x horizontally: Double, y vertically: Double) -> YapFrameShift {
        YapFrameShift(x: x * horizontally, y: y * vertically)
    }
}

/// Finds the shift of every frame against the one it was made with.
public struct YapFrameAligner: Sendable {
    /// The longer side of the frames it is given: a quarter of what is averaged.
    public static let longEdge = 480
    /// A frame that has moved further than this part of its side is left out.
    public static let largestShift = 0.04
    /// Differences count up to here: what moves through the picture is no reason to move all of it.
    static let mostDifference = 40
    /// A shift has to be better than none by this much. On a blank wall the least difference is chance.
    static let leastGain = 0.03
    /// On average, over a whole frame. More than this and it is of something else.
    static let otherScene = 26.0

    private let levels: [YapLumaPlane]

    /// - Parameter reference: the first frame.
    public init?(reference: YapLumaPlane) {
        guard reference.width >= 32, reference.height >= 32 else { return nil }
        levels = Self.levels(of: reference)
    }

    private static func levels(of plane: YapLumaPlane) -> [YapLumaPlane] {
        var levels = [plane]
        while levels.count < 3, let half = levels.last?.halved(), min(half.width, half.height) >= 32 { levels.append(half) }
        return levels
    }

    /// The shift of `frame`, in its own pixels and parts of them. `nil` for one that is to be left out: it
    /// has moved too far, is of something else, or is of another size.
    public func shift(of frame: YapLumaPlane) -> YapFrameShift? {
        guard let whole = levels.first, frame.width == whole.width, frame.height == whole.height else { return nil }
        let frames = Self.levels(of: frame)
        let most = (x: Double(whole.width) * Self.largestShift, y: Double(whole.height) * Self.largestShift)

        // Everywhere it may be on the smallest, and a pixel further, to tell one that is out there.
        let smallest = levels.count - 1
        let scale = Double(1 << smallest)
        let reach = (x: Int((most.x / scale).rounded(.up)) + 1, y: Int((most.y / scale).rounded(.up)) + 1)
        var best = Self.least(levels[smallest], frames[smallest], around: (0, 0), reach: reach, margin: reach)
        var margin = reach
        for level in (0..<smallest).reversed() {
            margin = (margin.x * 2 + 2, margin.y * 2 + 2)
            best = Self.least(levels[level], frames[level], around: (best.x * 2, best.y * 2), reach: (2, 2), margin: margin)
        }

        let still = Self.difference(whole, frames[0], x: 0, y: 0, margin: margin)
        // Within a pixel there is little to gain, and all of it in the parts of one.
        if max(abs(best.x), abs(best.y)) > 1, best.cost > still * (1 - Self.leastGain) {
            return still <= Self.otherScene ? YapFrameShift.none : nil
        }
        guard best.cost <= Self.otherScene else { return nil }
        func at(_ x: Int, _ y: Int) -> Double { Self.difference(whole, frames[0], x: best.x + x, y: best.y + y, margin: (margin.x + 1, margin.y + 1)) }
        let middle = at(0, 0)
        let shift = YapFrameShift(
            x: Double(best.x) + Self.between(at(-1, 0), middle, at(1, 0)), y: Double(best.y) + Self.between(at(0, -1), middle, at(0, 1)))
        return abs(shift.x) <= most.x && abs(shift.y) <= most.y ? shift : nil
    }

    // MARK: Steps

    private static func least(
        _ reference: YapLumaPlane, _ frame: YapLumaPlane, around: (x: Int, y: Int), reach: (x: Int, y: Int), margin: (x: Int, y: Int)
    ) -> (x: Int, y: Int, cost: Double) {
        var best = (x: around.x, y: around.y, cost: Double.infinity)
        for y in (around.y - reach.y)...(around.y + reach.y) {
            for x in (around.x - reach.x)...(around.x + reach.x) {
                let cost = difference(reference, frame, x: x, y: y, margin: margin)
                // Of two that are alike, the one that moves less.
                if cost < best.cost || (cost == best.cost && x * x + y * y < best.x * best.x + best.y * best.y) { best = (x, y, cost) }
            }
        }
        return best
    }

    /// How much the two differ on average with `frame` moved back by this much. The edges are left out,
    /// the same ones for every shift that is compared.
    static func difference(_ reference: YapLumaPlane, _ frame: YapLumaPlane, x: Int, y: Int, margin: (x: Int, y: Int)) -> Double {
        let left = max(margin.x, abs(x)), top = max(margin.y, abs(y))
        let columns = reference.width - 2 * left
        guard columns > 0, reference.height > 2 * top else { return .infinity }
        // Every other row of the large ones is enough.
        let step = reference.height >= 200 ? 2 : 1
        let most = Int32(mostDifference)
        var sum = 0, rows = 0
        reference.pixels.withUnsafeBufferPointer { a in
            frame.pixels.withUnsafeBufferPointer { b in
                var row = top
                while row < reference.height - top {
                    let from = row * reference.width + left, to = (row + y) * frame.width + left + x
                    var line: Int32 = 0
                    for column in 0..<columns {
                        line &+= min(most, abs(Int32(a[from &+ column]) &- Int32(b[to &+ column])))
                    }
                    sum += Int(line)
                    rows += 1
                    row += step
                }
            }
        }
        return Double(sum) / Double(rows * columns)
    }

    /// Where between two pixels the least difference is: on two straight lines that meet there. Half way, it
    /// can be the neighbour that differs less.
    static func between(_ before: Double, _ middle: Double, _ after: Double) -> Double {
        let steepest = max(before, after) - middle
        guard before.isFinite, after.isFinite, steepest > 0 else { return 0 }
        return min(0.5, max(-0.5, (before - after) / (2 * steepest)))
    }
}
