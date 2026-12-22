import CoreGraphics
import Foundation
import ImageIO
import UIKit
import YapCore

/// Reads a photo or a cover for a widget without ever holding the whole picture in memory.
///
/// A widget extension is given very little memory, and a photo taken in Yap is 1,600
/// pixels across: decoded whole it is ten megabytes, and three of them end the extension.
/// So nothing here decodes a file at its own size. ImageIO is asked for a thumbnail, which
/// it makes while reading, and for nothing larger than `maxPixels` on the longer side.
///
/// Sizes to ask for: `hero` for a picture that fills a widget, `grid` for a small widget
/// or one tile of several, `accessory` for the small monochrome families. Show at most
/// `maxThumbnailsPerEntry` pictures in one timeline entry.
enum YapWidgetImageLoader {
    /// Nothing is decoded larger, whatever is asked for.
    static let maxPixels = 360
    static let hero = 360
    static let grid = 240
    static let accessory = 120
    /// The most pictures one timeline entry decodes.
    static let maxThumbnailsPerEntry = 3

    /// The largest file that is read, as it is on disk. Yap’s own are far smaller.
    static let maxFileBytes = 8 * 1024 * 1024

    /// What is asked for, brought within 1 and `maxPixels`.
    static func clamped(_ maxPixelSize: Int) -> Int {
        min(maxPixels, max(1, maxPixelSize))
    }

    /// The picture at `url`, upright and at most `maxPixelSize` (and never more than
    /// `maxPixels`) on its longer side. `nil` for no file, and for a file that is not a
    /// picture.
    static func thumbnail(at url: URL?, maxPixelSize: Int = grid) -> UIImage? {
        guard let url, let image = cgThumbnail(at: url, maxPixelSize: maxPixelSize) else { return nil }
        return UIImage(cgImage: image)
    }

    static func cgThumbnail(at url: URL, maxPixelSize: Int = grid) -> CGImage? {
        // Through the store, which follows no link. What is held is the compressed file: it is
        // never kept decoded at full size.
        guard let file = YapSharedStore.pictureData(at: url, maximumBytes: maxFileBytes) else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(file as CFData, sourceOptions),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: clamped(maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// The pictures at `urls`, in order, with only the first `maxThumbnailsPerEntry` that
    /// name a file decoded. The rest come back `nil` and are drawn as their colors.
    static func thumbnails(at urls: [URL?], maxPixelSize: Int = grid) -> [UIImage?] {
        var decoded = 0
        return urls.map { url in
            guard let url, decoded < maxThumbnailsPerEntry else { return nil }
            decoded += 1
            return thumbnail(at: url, maxPixelSize: maxPixelSize)
        }
    }
}
