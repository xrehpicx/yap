import Foundation

// Redaction: blocks the user draws over a photo.
//
// What is under a block is never in anything that leaves this page. The photo that is shown,
// shared, sent to the Mac and saved to Photos has opaque blocks painted into its pixels, and
// not a blur or a mosaic, which can be undone. The words that were under them are taken out of
// the stored text, and with it out of Catch-Up and search. The photo as it was is kept in the
// vault (`YapVisualProtection.original`), behind Face ID, so a block can be moved later.
//
// Coordinates run from 0 to 1 with the origin at the top left.

public struct YapRedactionRect: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Between two corners, in whatever order they were drawn.
    public init(from a: YapPagePoint, to b: YapPagePoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var area: Double { max(0, width) * max(0, height) }

    public func contains(_ point: YapPagePoint) -> Bool {
        point.x >= x && point.x <= maxX && point.y >= y && point.y <= maxY
    }

    /// The part of it inside the photo. `nil` when there is none, or it is no rectangle.
    public var clamped: YapRedactionRect? {
        guard [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return nil }
        // One that is inside already is left exactly as it is: a recipe read back is the recipe
        // that was written.
        if x >= 0, y >= 0, maxX <= 1 + 1e-9, maxY <= 1 + 1e-9 { return self }
        let left = max(0, x), top = max(0, y), right = min(1, maxX), bottom = min(1, maxY)
        guard right > left, bottom > top else { return nil }
        return YapRedactionRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    public func union(_ other: YapRedactionRect) -> YapRedactionRect {
        let left = min(x, other.x), top = min(y, other.y)
        return YapRedactionRect(
            x: left, y: top, width: max(maxX, other.maxX) - left, height: max(maxY, other.maxY) - top
        )
    }

    /// Whether the two share anything at all, however thin. Two that only meet at an edge do not.
    public func intersects(_ other: YapRedactionRect) -> Bool {
        min(maxX, other.maxX) - max(x, other.x) > 0 && min(maxY, other.maxY) - max(y, other.y) > 0
    }

    public func overlap(with other: YapRedactionRect) -> Double {
        max(0, min(maxX, other.maxX) - max(x, other.x)) * max(0, min(maxY, other.maxY) - max(y, other.y))
    }

    /// In whole pixels of a picture of this size, rounded outward and one pixel wider all
    /// round: the edge of a letter blends into the pixel beside it.
    public func pixels(width imageWidth: Int, height imageHeight: Int) -> (x: Int, y: Int, width: Int, height: Int)? {
        guard imageWidth > 0, imageHeight > 0, let rect = clamped else { return nil }
        let left = max(0, Int((rect.x * Double(imageWidth)).rounded(.down)) - 1)
        let top = max(0, Int((rect.y * Double(imageHeight)).rounded(.down)) - 1)
        let right = min(imageWidth, Int((rect.maxX * Double(imageWidth)).rounded(.up)) + 1)
        let bottom = min(imageHeight, Int((rect.maxY * Double(imageHeight)).rounded(.up)) + 1)
        return (left, top, right - left, bottom - top)
    }
}

/// What was covered: the blocks alone, and nothing of what is under them.
public struct YapRedactionRecipe: Codable, Equatable, Sendable {
    /// The most blocks one photo has.
    public static let limit = 80
    /// A block smaller than this is a tap that slipped.
    public static let minimumSide = 0.008

    public private(set) var rects: [YapRedactionRect]

    public init(_ rects: [YapRedactionRect] = []) {
        var kept: [YapRedactionRect] = []
        for rect in rects {
            guard let rect = rect.clamped, rect.width >= Self.minimumSide || rect.height >= Self.minimumSide,
                  !kept.contains(where: { $0.overlap(with: rect) >= rect.area - 1e-9 }) else { continue }
            // One that covers an earlier one takes its place.
            kept.removeAll { rect.overlap(with: $0) >= $0.area - 1e-9 }
            kept.append(rect)
        }
        self.rects = Array(kept.prefix(Self.limit))
    }

    public init(from decoder: Decoder) throws {
        self.init(try decoder.container(keyedBy: CodingKeys.self).decode([YapRedactionRect].self, forKey: .rects))
    }

    private enum CodingKeys: String, CodingKey { case rects }

    public var isEmpty: Bool { rects.isEmpty }
}

/// Something in a photo a block is likely meant for.
public struct YapRedactionTarget: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case text, face }

    public var kind: Kind
    public var rect: YapRedactionRect
    /// What the line says. `nil` for a face.
    public var text: String?

    public init(kind: Kind, rect: YapRedactionRect, text: String? = nil) {
        self.kind = kind
        self.rect = rect
        self.text = text
    }
}

public enum YapRedactionSnapper {
    /// How much of a line or a face has to be under the finger's rectangle for it to be meant.
    static let coverage = 0.45
    /// An edge farther from the target's than this was put there on purpose.
    static let reach = 0.05

    /// The rectangle that was drawn, with its edges brought to the lines and faces it is
    /// plainly about. Gently: an edge moves a little, or not at all, and a rectangle over
    /// nothing in particular stays as it was drawn.
    ///
    /// It never ends up covering less of a line than was drawn over it.
    public static func snap(_ drawn: YapRedactionRect, to targets: [YapRedactionTarget]) -> YapRedactionRect {
        guard let drawn = drawn.clamped else { return drawn }
        let meant = targets.filter { target in
            guard target.rect.area > 0 else { return false }
            return drawn.overlap(with: target.rect) / target.rect.area >= coverage
        }
        guard let first = meant.first else { return drawn }
        let box = meant.dropFirst().reduce(first.rect) { $0.union($1.rect) }
        // A little room round the letters, and more round a face, whose box ends at the brow.
        let hasFace = meant.contains { $0.kind == .face }
        let padX = hasFace ? box.width * 0.12 : 0.004
        let padY = hasFace ? box.height * 0.18 : 0.004
        func edge(_ from: Double, _ to: Double) -> Double { abs(from - to) <= reach ? to : from }
        let left = edge(drawn.x, box.x - padX), top = edge(drawn.y, box.y - padY)
        let right = edge(drawn.maxX, box.maxX + padX), bottom = edge(drawn.maxY, box.maxY + padY)
        let snapped = YapRedactionRect(x: left, y: top, width: right - left, height: bottom - top).clamped ?? drawn
        // Whatever of the targets was drawn over is still covered.
        return meant.allSatisfy { snapped.overlap(with: $0.rect) >= drawn.overlap(with: $0.rect) - 1e-9 }
            ? snapped : drawn.union(snapped)
    }
}

public enum YapRedactionText {
    /// The text of the lines no block touches, in reading order. A line that is touched at all is
    /// left out whole: four digits at the end of a long line are a small part of it and all that
    /// mattered, and which part was meant to go is not for Yap to guess.
    ///
    /// - Parameter lines: every line of the photo as it was before the blocks, with where it is.
    public static func visible(_ lines: [YapRedactionTarget], under recipe: YapRedactionRecipe) -> String? {
        let kept = lines.filter { line in
            guard line.kind == .text, line.text != nil, line.rect.area > 0 else { return false }
            return !recipe.rects.contains { $0.intersects(line.rect) }
        }
        return YapVisualOCRText.assemble(kept.map {
            YapRecognizedTextLine(
                text: $0.text ?? "", minX: $0.rect.x, midY: 1 - ($0.rect.y + $0.rect.height / 2), height: $0.rect.height
            )
        })
    }
}
