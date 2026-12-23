import AppKit
import SwiftUI

// MARK: - Synced photos in Ambient (thumbnails, inline card, strip)

/// Decoded pictures of synced photos, small enough to draw. Nothing here decodes on the main
/// thread, and nothing decodes a photo at the size it was kept: every decode is the endpoint's
/// own bounded downsample (`PhoneSyncMediaImage.downsampled`), of a file read without following
/// a link and never past the size the endpoint accepts.
enum AmbientPhotoImageCache {
    /// Longest edge, in pixels, of a thumbnail (an 88 pt card at 2x, with room to spare).
    static let thumbnailPixels = 320
    /// Longest edge of the picture the media viewer first shows. It decodes a full size by itself, only for
    /// a picture that is zoomed (`MediaFullResolution`).
    static let lightboxPixels = 1_600

    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 160
        // Decoded bytes: a few viewer pictures, or a great many thumbnails.
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    /// A decoded image crossing from the loading task to the main thread.
    private struct Decoded: @unchecked Sendable {
        let image: CGImage
    }

    static func key(_ photo: AmbientSyncedPhoto, maxPixels: Int) -> NSString {
        "\(photo.id)|\(photo.bytes)|\(maxPixels)" as NSString
    }

    /// The picture if it has been decoded at this size already. Main thread, no I/O.
    static func cached(_ photo: AmbientSyncedPhoto, maxPixels: Int) -> NSImage? {
        cache.object(forKey: key(photo, maxPixels: maxPixels))
    }

    /// Reads and downsamples off the calling thread. Nil for a file that is gone, is a link, is
    /// larger than the endpoint ever keeps, or is not a picture.
    static func decode(url: URL, maxPixels: Int) -> CGImage? {
        guard let data = PhoneSyncFileStamp.read(url, limit: PhoneSyncMedia.maxImageBytes) else { return nil }
        return PhoneSyncMediaImage.downsampled(data, maxPixels: maxPixels)
    }

    /// The picture at `maxPixels` on its longest edge, decoded on a background task and kept.
    static func image(for photo: AmbientSyncedPhoto, maxPixels: Int) async -> NSImage? {
        if let hit = cached(photo, maxPixels: maxPixels) { return hit }
        let url = photo.imageURL
        let decoded = await Task.detached(priority: .utility) { () -> Decoded? in
            decode(url: url, maxPixels: maxPixels).map(Decoded.init(image:))
        }.value
        guard let decoded, !Task.isCancelled else { return nil }
        let image = NSImage(
            cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
        cache.setObject(
            image, forKey: key(photo, maxPixels: maxPixels), cost: decoded.image.bytesPerRow * decoded.image.height)
        return image
    }

    /// Drops what was decoded for these photos: a moment locked again, or forgotten.
    static func evict(_ photos: [AmbientSyncedPhoto]) {
        for photo in photos {
            for size in [thumbnailPixels, lightboxPixels] {
                cache.removeObject(forKey: key(photo, maxPixels: size))
            }
        }
    }
}

/// One synced photo drawn small: a crisp rounded thumbnail, or a quiet glyph of its kind while
/// it loads or when its file cannot be read.
struct AmbientPhotoThumbnail: View {
    let photo: AmbientSyncedPhoto
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 5
    /// A picture supplied by a preview, so an off-screen render never reads a file.
    var previewImage: NSImage? = nil
    /// How sharp to read it: one of the cache's own sizes, so that locking its moment evicts it.
    var maxPixels = AmbientPhotoImageCache.thumbnailPixels

    @Environment(\.colorScheme) private var scheme
    @State private var image: NSImage?

    private var shown: NSImage? {
        previewImage ?? image ?? AmbientPhotoImageCache.cached(photo, maxPixels: maxPixels)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05))
            if let shown {
                Image(nsImage: shown)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                    .clipped()
            } else {
                Image(systemName: photo.kindSymbol)
                    .font(.system(size: min(width, height) * 0.3))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Surface.hairline(scheme), lineWidth: 0.5)
        )
        // A photo that was redacted or locked keeps its identifier and not its picture.
        .task(id: "\(photo.id)|\(photo.bytes)") {
            guard previewImage == nil else { return }
            // Another photo's picture never stands in for this one while it loads.
            image = nil
            let loaded = await AmbientPhotoImageCache.image(for: photo, maxPixels: maxPixels)
            if !Task.isCancelled { image = loaded }
        }
        .accessibilityHidden(true)
    }
}

/// `Photo`, `Whiteboard` or `Slide` with its glyph: a quiet label, not a pill.
struct AmbientPhotoKindBadge: View {
    let photo: AmbientSyncedPhoto
    var size: CGFloat = 10

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: photo.kindSymbol)
                .font(.system(size: size - 1.5))
            Text(photo.kindLabel)
                .font(.system(size: size, weight: .medium))
        }
        .foregroundStyle(.secondary)
        .fixedSize()
    }
}

/// A photo set into a moment's transcript where it was taken: the transcript time in the same
/// gutter the turns use, then the picture, what kind it is, when it was taken, its caption and
/// the first lines the iPhone read in it. Clicking the picture opens it large.
struct AmbientInlinePhotoRow: View {
    let photo: AmbientSyncedPhoto
    /// Transcript time of the photo, as the turns beside it show theirs (`0:42`).
    let timeLabel: String
    var previewImage: NSImage? = nil
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    @State private var copied = false

    static let thumbWidth: CGFloat = 88
    static let thumbHeight: CGFloat = 64

    private var excerpt: String { photo.ocrExcerpt(lines: 3) }
    private var caption: String {
        (photo.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // The same three columns a turn opens with, so the picture sits under the speakers.
            Color.clear.frame(width: AmbientTurnRow.playWidth, height: 1)
            Text(timeLabel)
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(Color.secondary.opacity(0.7))
                .frame(width: AmbientTurnRow.timeWidth, alignment: .trailing)
                .padding(.top, 2)
            Image(systemName: photo.kindSymbol)
                .font(.system(size: 9))
                .foregroundStyle(Color.secondary.opacity(0.62))
                .frame(width: AmbientTurnRow.gutterWidth + 12, alignment: .center)
                .padding(.top, 2.5)

            Button(action: onOpen) {
                AmbientPhotoThumbnail(
                    photo: photo, width: Self.thumbWidth, height: Self.thumbHeight, cornerRadius: 6,
                    previewImage: previewImage)
            }
            .buttonStyle(.plain)
            .help("Open this \(photo.kindLabel.lowercased())")
            .accessibilityLabel("\(photo.kindLabel) taken at \(AmbientFormat.time.string(from: photo.capturedAt))")
            .accessibilityHint("Opens the picture")
            .padding(.trailing, 10)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    AmbientPhotoKindBadge(photo: photo)
                    Text(AmbientFormat.time.string(from: photo.capturedAt))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                }
                if !caption.isEmpty {
                    Text(caption)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !excerpt.isEmpty {
                    Text(excerpt)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !(photo.ocrText ?? "").isEmpty {
                Button {
                    AmbientPhotoActions.copyText(photo)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9.5))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .opacity(hovering || copied ? 1 : 0)
                .help("Copy the text in this picture")
                .accessibilityLabel("Copy text in picture")
                .padding(.leading, 8)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// Up to four small thumbnails under a collapsed moment, and `+N` for the rest. Each opens its
/// own picture.
struct AmbientPhotoStrip: View {
    let photos: [AmbientSyncedPhoto]
    var previewImages: [String: NSImage] = [:]
    let onOpen: (AmbientSyncedPhoto) -> Void

    static let limit = 4
    static let thumbWidth: CGFloat = 48
    static let thumbHeight: CGFloat = 36

    var body: some View {
        HStack(spacing: 5) {
            ForEach(photos.prefix(Self.limit)) { photo in
                Button { onOpen(photo) } label: {
                    AmbientPhotoThumbnail(
                        photo: photo, width: Self.thumbWidth, height: Self.thumbHeight, cornerRadius: 4,
                        previewImage: previewImages[photo.id])
                }
                .buttonStyle(.plain)
                .help(Self.help(for: photo))
                .accessibilityLabel("\(photo.kindLabel) taken at \(AmbientFormat.time.string(from: photo.capturedAt))")
                .accessibilityHint("Opens the picture")
            }
            if photos.count > Self.limit {
                Text("+\(photos.count - Self.limit)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 2)
                    .accessibilityLabel("\(photos.count - Self.limit) more photos")
            }
        }
    }

    static func help(for photo: AmbientSyncedPhoto) -> String {
        let summary = photo.displaySummary
        let head = "\(photo.kindLabel) · \(AmbientFormat.time.string(from: photo.capturedAt))"
        return summary.isEmpty ? head : "\(head) · \(summary)"
    }
}

/// What a standalone photo shows on the rail: the picture, what kind it is, and a line of its
/// caption or of what was read in it.
struct AmbientRailPhotoLabel: View {
    let photo: AmbientSyncedPhoto
    var previewImage: NSImage? = nil
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .center, spacing: 9) {
                AmbientPhotoThumbnail(
                    photo: photo, width: AmbientPhotoStrip.thumbWidth, height: AmbientPhotoStrip.thumbHeight,
                    cornerRadius: 4, previewImage: previewImage)
                VStack(alignment: .leading, spacing: 2) {
                    AmbientPhotoKindBadge(photo: photo, size: 10.5)
                    let summary = photo.displaySummary
                    if !summary.isEmpty {
                        Text(summary)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open this \(photo.kindLabel.lowercased())")
        .accessibilityLabel(AmbientPhotoStrip.help(for: photo))
        .accessibilityHint("Opens the picture")
    }
}

/// The pasteboard and Finder actions a photo offers.
enum AmbientPhotoActions {
    /// Everything the iPhone read in the picture, or its caption when it read nothing.
    static func copyableText(_ photo: AmbientSyncedPhoto) -> String {
        let read = (photo.ocrText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !read.isEmpty { return read }
        return (photo.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func copyText(_ photo: AmbientSyncedPhoto) {
        let text = copyableText(photo)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The photo's own file, which for a redacted one is the redacted copy.
    static func revealInFinder(_ photo: AmbientSyncedPhoto) {
        // Only a regular file of this Mac's own is shown: never what a link points at.
        guard PhoneSyncFileStamp.of(photo.imageURL) != nil else { return }
        NSWorkspace.shared.activateFileViewerSelecting([photo.imageURL])
    }
}
