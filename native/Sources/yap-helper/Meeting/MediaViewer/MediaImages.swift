import AppKit
import AVFoundation
import ImageIO

// MARK: - Decoding for the viewer

/// Decodes pictures for the viewer. The bounded sizes come from the caches the rest of Ambient
/// uses; the full size is decoded only when asked for, and is held only by `MediaFullResolution`.
enum MediaImages {
    /// Longest edge ever decoded: larger pictures are drawn smaller than they are.
    static let fullPixels = 8_192
    /// Longest edge of what Live Text reads. Enough for a whiteboard's small print.
    static let analysisPixels = 4_096
    /// Nothing that claims more pixels than this is opened: found out from the header alone.
    static let maxSourcePixels = 200_000_000

    /// `data` upright and no larger than `maxPixels` on its longest edge.
    static func decode(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= maxSourcePixels / height
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, min(maxPixels, max(width, height))),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// The bytes at `url`, only of a regular file of this Mac's own and never through a link.
    static func read(_ url: URL) -> Data? {
        PhoneSyncFileStamp.read(url, limit: AmbientLocalAttachmentStore.maxBytes)
    }

    static func nsImage(_ image: CGImage) -> NSImage {
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// `image` written afresh, with nothing of the metadata of the file it came from. The format
    /// is the one `ext` names when this can write it, else PNG. Returns the extension it used.
    static func encode(_ image: CGImage, as ext: String) -> (data: Data, ext: String)? {
        let isJPEG = ["jpg", "jpeg"].contains(ext.lowercased())
        guard let data = PhoneSyncMediaImage.encoded(image, as: isJPEG ? .jpeg : .png, quality: 0.92) else { return nil }
        return (data, isJPEG ? ext.lowercased() : "png")
    }

    // MARK: The bounded size

    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 12
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private struct Decoded: @unchecked Sendable { let image: CGImage }

    private static func key(_ item: MediaViewerItem) -> NSString { "\(item.id)|\(item.bytes)" as NSString }

    /// The picture as the viewer first shows it: 1,600 px, kept in a bounded cache.
    static func display(_ item: MediaViewerItem) async -> NSImage? {
        if case .photo(let photo) = item.content {
            return await AmbientPhotoImageCache.image(for: photo, maxPixels: AmbientPhotoImageCache.lightboxPixels)
        }
        guard !item.isClip, case .attachment(let attachment) = item.content else { return nil }
        if let hit = cache.object(forKey: key(item)) { return hit }
        guard let begun = AmbientAttachmentThumbnailCache.begin(attachment),
              let decoded = await decoded({ read(item.fileURL) }, maxPixels: AmbientPhotoImageCache.lightboxPixels) else {
            return nil
        }
        let image = nsImage(decoded)
        let isKept = AmbientAttachmentThumbnailCache.keep(attachment, begun: begun) {
            cache.setObject(image, forKey: key(item), cost: decoded.bytesPerRow * decoded.height)
        }
        return isKept ? image : nil
    }

    /// The placeholder of a locked one, drawn from its vault file and never read from its own.
    static func placeholder(_ item: MediaViewerItem) async -> NSImage? {
        let files = MediaMomentFiles(item)
        return await Task.detached(priority: .userInitiated) {
            MediaLockPlaceholder.draw(for: files).map(Decoded.init(image:))
        }.value.map { nsImage($0.image) }
    }

    /// Reads and decodes off the calling thread.
    static func decoded(_ bytes: @escaping @Sendable () -> Data?, maxPixels: Int) async -> CGImage? {
        let result = await Task.detached(priority: .userInitiated) { () -> Decoded? in
            bytes().flatMap { decode($0, maxPixels: maxPixels) }.map(Decoded.init(image:))
        }.value
        return Task.isCancelled ? nil : result?.image
    }

    /// Drops every decoded size of `item`, in the viewer's cache and in the timeline's.
    static func evict(_ item: MediaViewerItem) {
        switch item.content {
        case .photo(let photo): AmbientPhotoImageCache.evict([photo])
        case .attachment(let attachment): AmbientAttachmentThumbnailCache.evict([attachment])
        }
        // After the above, from when on nothing already being decoded is kept.
        cache.removeObject(forKey: key(item))
    }

    /// Drops `item`, and lets nothing decode it again until `release`: it is being locked or
    /// redacted, and its file is not yet what may be shown.
    static func withhold(_ item: MediaViewerItem) {
        switch item.content {
        case .photo(let photo): AmbientPhotoImageCache.withhold(photo)
        case .attachment(let attachment): AmbientAttachmentThumbnailCache.withhold(attachment)
        }
        cache.removeObject(forKey: key(item))
    }

    /// The change is over: `id` is what `item` is kept under now, or nil when nothing changed. An
    /// attachment that was replaced by another stays withheld for good. The lists still name it
    /// until they are read again, and nothing may be drawn of it even if its file is still there.
    static func release(_ item: MediaViewerItem, keptAs id: String?) {
        switch item.content {
        case .photo(let photo): AmbientPhotoImageCache.release(photo)
        case .attachment(let attachment):
            if id == nil || id == attachment.id { AmbientAttachmentThumbnailCache.release(attachment) }
        }
        cache.removeObject(forKey: key(item))
    }

    /// The viewer closed: nothing it decoded at its own size is kept.
    static func evictLarge() {
        cache.removeAllObjects()
        AmbientPhotoImageCache.evictLarge()
    }

    /// The first frame of a clip, for its colours.
    static func firstFrame(of url: URL) -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        return try? generator.copyCGImage(at: .zero, actualTime: nil)
    }
}

// MARK: - The full size, for a zoomed picture

/// Holds the one full-size picture the viewer may have, from the moment the user zooms in until
/// the picture is left. A decode that ends after that is thrown away, not kept.
@MainActor
final class MediaFullResolution {
    typealias Loader = @Sendable (_ maxPixels: Int) async -> CGImage?

    private(set) var image: NSImage?
    private(set) var itemID: String?
    private var generation = 0
    private var task: Task<Void, Never>?
    /// Told when a full-size picture is ready for the one it was asked for.
    var onReady: ((NSImage) -> Void)?

    /// Zoomed past this, the 1,600 px picture starts to look soft.
    static let threshold: CGFloat = 1.05

    var isLoading: Bool { task != nil }

    /// Decodes the full size of `id` unless it is here or on its way already.
    func request(_ id: String, load: @escaping Loader) {
        guard itemID != id else { return }
        evict()
        itemID = id
        let wanted = generation
        task = Task { [weak self] in
            let decoded = await load(MediaImages.fullPixels)
            guard let self, self.generation == wanted else { return }
            self.task = nil
            guard let decoded else {
                self.itemID = nil
                return
            }
            let image = MediaImages.nsImage(decoded)
            self.image = image
            self.onReady?(image)
        }
    }

    /// Lets go of it now, and of a decode under way.
    func evict() {
        generation &+= 1
        task?.cancel()
        task = nil
        image = nil
        itemID = nil
    }
}

// MARK: - Where the picture is

enum MediaCanvasGeometry {
    static let smartZoom: CGFloat = 2.5
    static let maxZoom: CGFloat = 8

    /// `image` as large as it fits in `bounds`, in the middle.
    static func fitted(_ image: CGSize, in bounds: CGRect) -> CGRect {
        guard image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / image.width, bounds.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(
            x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The part of `bounds` the picture fills, as `0...1`: what Live Text lays its words over.
    static func contentsRect(_ image: CGSize, in bounds: CGRect) -> CGRect {
        let fit = fitted(image, in: bounds)
        guard fit.width > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(
            x: (fit.minX - bounds.minX) / bounds.width, y: (fit.minY - bounds.minY) / bounds.height,
            width: fit.width / bounds.width, height: fit.height / bounds.height)
    }

    struct ZoomTarget: Equatable {
        var zoom: CGFloat
        /// What to put in the middle, `0...1` of the picture from its top left corner.
        var center: CGPoint
    }

    /// Where a double click at `point` goes: out when already zoomed in, else to the block of
    /// text under it, else to 2.5 times around it.
    static func smartZoom(at point: CGPoint, zoom: CGFloat, text: [CGRect]) -> ZoomTarget {
        guard zoom <= 1.05 else { return ZoomTarget(zoom: 1, center: CGPoint(x: 0.5, y: 0.5)) }
        guard let block = block(at: point, in: text) else { return ZoomTarget(zoom: smartZoom, center: point) }
        // The block with a little room round it, no closer than the picture can bear.
        let fill = 0.9 / max(block.width, block.height, 0.01)
        return ZoomTarget(zoom: min(max(fill, 1.4), 5), center: CGPoint(x: block.midX, y: block.midY))
    }

    /// The lines of text that run on from the one at `point`, as one block.
    static func block(at point: CGPoint, in text: [CGRect]) -> CGRect? {
        guard var block = text.first(where: { $0.insetBy(dx: -0.01, dy: -0.01).contains(point) }) else { return nil }
        var rest = text.filter { $0 != block }
        while let next = rest.firstIndex(where: { line in
            line.minX < block.maxX && line.maxX > block.minX
                && line.insetBy(dx: 0, dy: -line.height * 0.6).intersects(block)
        }) {
            block = block.union(rest.remove(at: next))
        }
        return block
    }
}
