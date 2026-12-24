import CoreGraphics
import Foundation
import ImageIO
#if canImport(YapCore)
import YapCore
#endif

/// Pictures as they go to somebody else: drawn anew, so there is nothing in them of where and when they were
/// taken, with what, or by whom.
public enum YapSpacePicture {
    static let maxSource = 80 * 1_024 * 1_024
    private static let qualities = [0.8, 0.65, 0.5, 0.35, 0.2]

    /// A copy to look at, no larger than `side` and `maxBytes`. The one it is made from is not touched.
    public static func displayCopy(_ data: Data, side: Int = YapTablePhoto.side, maxBytes: Int = YapTablePhoto.maxBytes) -> Data? {
        for scale in [1, 0.75, 0.5] {
            guard let image = decode(data, side: Int(Double(side) * scale)) else { return nil }
            for quality in qualities { if let jpeg = encode(image, "public.jpeg", quality), jpeg.count <= maxBytes { return jpeg } }
        }
        return nil
    }

    /// For the wall of a room, or a step on the way through one.
    public static func forPin(_ data: Data) -> Data? { displayCopy(data, side: 2_048, maxBytes: 3 * 1_024 * 1_024) }

    /// With what is see-through left as it is.
    public static func forSticker(_ data: Data) -> Data? { decode(data, side: 768).flatMap { encode($0, "public.png", nil) } }

    public static func decode(_ data: Data, side: Int) -> CGImage? {
        guard data.count <= maxSource, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    static func encode(_ image: CGImage, _ type: String, _ quality: Double?) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary })
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
