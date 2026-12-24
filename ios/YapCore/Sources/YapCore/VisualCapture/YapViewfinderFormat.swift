import Foundation

// Which of a camera's formats the viewfinder runs in, and how fast. Plain values, so all of it is
// tested without a camera: `YapCameraController` describes the formats and sets the one that comes back.

/// One of a camera's formats, as far as choosing between them goes.
public struct YapViewfinderFormat: Equatable, Sendable {
    public struct Size: Equatable, Sendable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }

        public var pixels: Int { width * height }
        public var longEdge: Int { max(width, height) }
        public var shortEdge: Int { min(width, height) }
    }

    public enum Colour: Int, Sendable {
        /// Ten bits, HDR or Log: a clip and a photo would come out other than they do now.
        case other
        case videoRange
        case fullRange
    }

    /// The frames of the viewfinder and of a clip.
    public var frame: Size
    public var frameRates: [ClosedRange<Double>]
    /// The photos that can be taken while it runs.
    public var photos: [Size]
    /// Photos are worked on as in Camera, and not only cut out of the video.
    public var hasHighPhotoQuality: Bool
    /// Pixels are combined on the sensor: less heat, and more light for each.
    public var isBinned: Bool
    /// How wide the lens sees, in degrees. 0 when it is not known.
    public var fieldOfView: Double
    /// How many zooms past 1× the sensor has pixels of its own for, such as 2× on 48 megapixels.
    public var nativeZooms: Int
    public var colour: Colour

    public init(
        frame: Size, frameRates: [ClosedRange<Double>], photos: [Size], hasHighPhotoQuality: Bool,
        isBinned: Bool = false, fieldOfView: Double = 0, nativeZooms: Int = 0, colour: Colour = .fullRange
    ) {
        self.frame = frame
        self.frameRates = frameRates
        self.photos = photos
        self.hasHighPhotoQuality = hasHighPhotoQuality
        self.isBinned = isBinned
        self.fieldOfView = fieldOfView
        self.nativeZooms = nativeZooms
        self.colour = colour
    }

    func runs(at rate: Double) -> Bool {
        // 59.94 is 60.
        frameRates.contains { $0.lowerBound <= rate && $0.upperBound >= rate - 0.5 }
    }

    /// What clips are filmed in, and what the page's edge and the frame's lines are worked out for.
    var isWidescreen: Bool {
        frame.shortEdge > 0 && abs(Double(frame.longEdge) / Double(frame.shortEdge) - 16.0 / 9.0) < 0.02
    }

    var photo: Size? { YapViewfinderFormatPolicy.photoSize(from: photos) }
}

public enum YapViewfinderFormatPolicy {
    /// What a viewfinder needs to look like glass and not like a video.
    public static let smoothRate = 60.0
    /// In the dark each frame may take this long, so that the picture is as bright as it was at a
    /// steady 30.
    public static let darkRate = 30.0
    /// Photos larger than this are more than Yap keeps.
    public static let longestPhotoEdge = 4_300

    /// The photo to ask for: the largest that Yap has a use for, or else the smallest there is.
    public static func photoSize(from sizes: [YapViewfinderFormat.Size]) -> YapViewfinderFormat.Size? {
        sizes.filter { $0.longEdge <= longestPhotoEdge }.max { $0.pixels < $1.pixels } ?? sizes.min { $0.pixels < $1.pixels }
    }

    /// The format for a viewfinder at 60 frames a second, by its place in `formats`: 1080p, or the
    /// next larger one. `nil` when 60 would cost something else, and the camera stays with what the
    /// session picks for it, at 30: smaller or plainer photos, or a narrower lens.
    public static func smoothFormat(in formats: [YapViewfinderFormat]) -> Int? {
        let usable = formats.enumerated().filter {
            $0.element.isWidescreen && $0.element.frame.shortEdge >= 1_080 && $0.element.colour != .other
        }
        // What the camera can do when nobody asks for 60.
        let steady = usable.map(\.element).filter { $0.runs(at: darkRate) }
        let isPhotoBetter = steady.contains { $0.hasHighPhotoQuality }
        let photoPixels = steady.filter { $0.hasHighPhotoQuality == isPhotoBetter }.compactMap { $0.photo?.pixels }.max() ?? 0
        let widest = steady.map(\.fieldOfView).max() ?? 0

        return usable.filter { _, format in
            format.runs(at: smoothRate) && format.runs(at: darkRate)
                && (format.hasHighPhotoQuality || !isPhotoBetter)
                && (format.photo?.pixels ?? 0) >= photoPixels
                && format.fieldOfView >= widest * 0.98
        }
        .min { isBetter($0.element, than: $1.element) ?? ($0.offset < $1.offset) }?
        .offset
    }

    private static func isBetter(_ one: YapViewfinderFormat, than other: YapViewfinderFormat) -> Bool? {
        // More pixels than the screen has are only heat.
        if one.frame.pixels != other.frame.pixels { return one.frame.pixels < other.frame.pixels }
        if one.hasHighPhotoQuality != other.hasHighPhotoQuality { return one.hasHighPhotoQuality }
        if one.nativeZooms != other.nativeZooms { return one.nativeZooms > other.nativeZooms }
        if one.isBinned != other.isBinned { return one.isBinned }
        if one.colour != other.colour { return one.colour.rawValue > other.colour.rawValue }
        return nil
    }

    /// The slowest the camera may go while it runs at `rate` at best. At 60 it has room to slow down
    /// in the dark. One that is held to 30 or less stays there.
    public static func slowestRate(for rate: Double) -> Double { min(rate, darkRate) }
}

/// How often the viewfinder's frames are looked at for a page. The picture on the screen is never
/// waited for, nor does it wait: this is only how much work there is beside it.
public enum YapViewfinderAnalysis {
    /// Four looks a second.
    public static let interval: TimeInterval = 0.25
    /// While the camera is warm. Below `YapPageStability.graceTime`, or no page would ever settle.
    public static let warmInterval: TimeInterval = 0.45

    public static func isDue(at now: TimeInterval, last: TimeInterval, isWarm: Bool) -> Bool {
        now - last >= (isWarm ? warmInterval : interval)
    }
}
