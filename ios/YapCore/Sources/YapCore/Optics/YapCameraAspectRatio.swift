import Foundation

// The shape a photo is cut to, and the lines that show it in the viewfinder. Both come from the same
// arithmetic, so what is inside the lines is what is kept.
//
// The viewfinder shows less than the photo has: its picture is the wide one of a clip, and that is cut
// off at the screen's edges. The shape is the largest one inside what the screen shows, in the middle.
//
// Everything here goes by the long and the short side, and not by width and height. The camera's
// picture keeps its long side however the iPhone is held, and so does the photo.

public struct YapFrameRect: Equatable, Sendable {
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
}

/// Where the camera's picture is shown.
public struct YapFramelineViewport: Equatable, Sendable {
    /// What of the screen the picture fills, in points.
    public var width: Double
    public var height: Double
    /// The picture lies on its long side.
    public var isLandscape: Bool
    /// The long side of the viewfinder's picture over its short one.
    public var pictureAspect: Double

    public init(width: Double, height: Double, isLandscape: Bool, pictureAspect: Double = 16.0 / 9) {
        self.width = width
        self.height = height
        self.isLandscape = isLandscape
        self.pictureAspect = pictureAspect
    }

    fileprivate var isUsable: Bool {
        [width, height, pictureAspect].allSatisfy { $0.isFinite && $0 > 0 }
    }

    /// The screen's two sides, along the picture's long side and across it.
    fileprivate var sides: (long: Double, short: Double) { isLandscape ? (width, height) : (height, width) }

    /// How much of the viewfinder's picture is left once it fills the screen, along each of its sides.
    fileprivate var visible: (long: Double, short: Double) {
        let screen = sides.long / sides.short
        return screen >= pictureAspect ? (1, pictureAspect / screen) : (screen / pictureAspect, 1)
    }
}

public enum YapCameraAspectRatio: String, CaseIterable, Codable, Sendable {
    /// The photo as the camera takes it: nothing is cut off, and no lines are shown.
    case native = "4:3"
    /// Classic 35mm full-frame proportions.
    case film35 = "3:2"
    case wide = "16:9"
    case square = "1:1"
    /// Two frames of film side by side.
    case panorama = "65:24"

    public var label: String { rawValue }

    /// `4 to 3`, for VoiceOver.
    public var spoken: String {
        let sides = rawValue.replacingOccurrences(of: ":", with: " to ")
        switch self {
        case .film35: return "35 millimeter, \(sides)"
        case .panorama: return "Panorama, \(sides)"
        default: return sides
        }
    }

    /// The one after this, and the first after the last: a key with one shape on it goes round them.
    public var next: YapCameraAspectRatio {
        let all = Self.allCases
        return all[((all.firstIndex(of: self) ?? 0) + 1) % all.count]
    }

    /// The long side over the short one.
    public var value: Double {
        switch self {
        case .native: return 4.0 / 3
        case .film35: return 3.0 / 2
        case .wide: return 16.0 / 9
        case .square: return 1
        case .panorama: return 65.0 / 24
        }
    }

    /// The largest rectangle of this shape inside one of `long` by `short`.
    private func fitted(long: Double, short: Double) -> (long: Double, short: Double) {
        long / short >= value ? (short * value, short) : (long, long / value)
    }

    /// The lines, in the viewport's points. `nil` for the whole photo.
    public func frame(in viewport: YapFramelineViewport) -> YapFrameRect? {
        guard self != .native, viewport.isUsable else { return nil }
        let frame = fitted(long: viewport.sides.long, short: viewport.sides.short)
        let (width, height) = viewport.isLandscape ? (frame.long, frame.short) : (frame.short, frame.long)
        return YapFrameRect(x: (viewport.width - width) / 2, y: (viewport.height - height) / 2, width: width, height: height)
    }

    /// What is inside the lines, in the pixels of an upright photo. `nil` for the whole photo.
    ///
    /// The photo and the viewfinder's picture have the same middle, and the narrower of the two is
    /// the other with two of its edges cut off.
    public func crop(photoWidth: Int, photoHeight: Int, viewport: YapFramelineViewport) -> YapFrameRect? {
        guard self != .native, viewport.isUsable, photoWidth > 0, photoHeight > 0 else { return nil }
        let isLandscape = photoWidth == photoHeight ? viewport.isLandscape : photoWidth > photoHeight
        let long = Double(isLandscape ? photoWidth : photoHeight), short = Double(isLandscape ? photoHeight : photoWidth)
        let picture = long / short >= viewport.pictureAspect
            ? (long: short * viewport.pictureAspect, short: short) : (long: long, short: long / viewport.pictureAspect)
        let visible = viewport.visible
        let frame = fitted(long: picture.long * visible.long, short: picture.short * visible.short)

        // Whole pixels, and the shape kept as well as those allow.
        let cutLong = min(long, max(1, frame.long.rounded(.down)))
        let cutShort = min(short, max(1, (cutLong / value).rounded()))
        let (width, height) = isLandscape ? (cutLong, cutShort) : (cutShort, cutLong)
        return YapFrameRect(
            x: ((Double(photoWidth) - width) / 2).rounded(.down), y: ((Double(photoHeight) - height) / 2).rounded(.down),
            width: width, height: height)
    }
}
