import AppKit
import os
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

    private static let thumbnails = store(count: 160, megabytes: 64)
    /// The viewer's pictures are apart, so that closing it can drop them all.
    private static let large = store(count: 12, megabytes: 64)

    private static func store(count: Int, megabytes: Int) -> NSCache<NSString, NSImage> {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = count
        cache.totalCostLimit = megabytes * 1024 * 1024
        return cache
    }

    private static func cache(for maxPixels: Int) -> NSCache<NSString, NSImage> {
        maxPixels > thumbnailPixels ? large : thumbnails
    }

    private struct Evictions {
        /// Goes up with every eviction: a decode that began before one is never kept after it.
        var count = 0
        /// Photos being locked or redacted right now. Nothing is decoded of them meanwhile.
        var withheld: Set<String> = []
        /// What each photo was kept under, at every size and in every look it was shown in: all of
        /// it goes with the photo, not only what it is shown in now.
        var kept: [String: Set<String>] = [:]
    }

    private static let evictions = OSAllocatedUnfairLock(initialState: Evictions())

    /// Told, with the identifiers of the photos, when what was decoded of them must leave the
    /// screen now. Posted on the main thread.
    static let withdrawn = Notification.Name("yapAmbientPhotosWithdrawn")

    /// A decoded image crossing from the loading task to the main thread.
    private struct Decoded: @unchecked Sendable {
        let image: CGImage
    }

    /// One picture of one photo. A photo that was redacted, locked or replaced is another one,
    /// also when its file is as large as it was.
    static func revision(_ photo: AmbientSyncedPhoto) -> String { "\(photo.id)|\(photo.bytes)|\(photo.revision)" }

    /// `inLook` is the picture as its look has it, and otherwise it is the photo as it was taken.
    static func key(_ photo: AmbientSyncedPhoto, maxPixels: Int, inLook: Bool = false) -> NSString {
        let look = inLook ? photo.drawnLook().map { "|\($0.drawingKey)" } ?? "" : ""
        return "\(revision(photo))|\(maxPixels)\(look)" as NSString
    }

    /// The picture if it has been decoded at this size already. Main thread, no I/O.
    static func cached(_ photo: AmbientSyncedPhoto, maxPixels: Int, inLook: Bool = false) -> NSImage? {
        cache(for: maxPixels).object(forKey: key(photo, maxPixels: maxPixels, inLook: inLook))
    }

    /// Reads and downsamples off the calling thread. Nil for a file that is gone, is a link, is
    /// larger than the endpoint ever keeps, or is not a picture.
    static func decode(url: URL, maxPixels: Int) -> CGImage? {
        guard let data = PhoneSyncFileStamp.read(url, limit: PhoneSyncMedia.maxImageBytes) else { return nil }
        return PhoneSyncMediaImage.downsampled(data, maxPixels: maxPixels)
    }

    /// What may be shown of a photo: its picture, or the drawn placeholder when it is locked. The
    /// file of a locked photo is never read, for a lock that was cut short leaves the picture in it.
    static func shown(_ photo: AmbientSyncedPhoto, maxPixels: Int, inLook: Bool = false) -> CGImage? {
        let files = MediaMomentFiles(id: photo.id, media: photo.imageURL)
        if !files.isLocked {
            let decoded = decode(url: photo.imageURL, maxPixels: maxPixels)
                .map { YapLookRenderer.image($0, in: inLook ? photo.drawnLook() : nil) }
            // Asked again: it may have been locked while it was being read.
            if !files.isLocked { return decoded }
        }
        return MediaLockPlaceholder.draw(for: files)
    }

    /// The picture at `maxPixels` on its longest edge, decoded on a background task and kept.
    static func image(for photo: AmbientSyncedPhoto, maxPixels: Int, inLook: Bool = false) async -> NSImage? {
        if let hit = cached(photo, maxPixels: maxPixels, inLook: inLook) { return hit }
        for _ in 0..<3 {
            let (began, isWithheld) = evictions.withLock { ($0.count, $0.withheld.contains(photo.id)) }
            guard !isWithheld else { return nil }
            let decoded = await Task.detached(priority: .utility) {
                shown(photo, maxPixels: maxPixels, inLook: inLook).map(Decoded.init(image:))
            }.value
            guard let decoded, !Task.isCancelled else { return nil }
            let image = NSImage(
                cgImage: decoded.image, size: NSSize(width: decoded.image.width, height: decoded.image.height))
            // Something was evicted meanwhile, and it may have been this one: read again. Kept
            // under the same lock, or an eviction could come between the check and the keeping.
            let isKept = evictions.withLockUnchecked {
                guard $0.count == began else { return false }
                let key = key(photo, maxPixels: maxPixels, inLook: inLook)
                $0.kept[photo.id, default: []].insert(key as String)
                cache(for: maxPixels).setObject(
                    image, forKey: key, cost: decoded.image.bytesPerRow * decoded.image.height)
                return true
            }
            if isKept { return image }
        }
        return nil
    }

    /// Drops what was decoded for these photos, and takes it off the screen: a moment locked
    /// again, or forgotten.
    static func evict(_ photos: [AmbientSyncedPhoto]) {
        guard !photos.isEmpty else { return }
        let gone = evictions.withLock { state in
            state.count += 1
            return photos.flatMap { state.kept.removeValue(forKey: $0.id) ?? [] }
        }
        for key in gone {
            thumbnails.removeObject(forKey: key as NSString)
            large.removeObject(forKey: key as NSString)
        }
        NotificationCenter.default.post(name: withdrawn, object: Set(photos.map(\.id)))
    }

    /// Evicts a photo that is about to be locked or redacted, and keeps it away until `release`.
    static func withhold(_ photo: AmbientSyncedPhoto) {
        evictions.withLock { _ = $0.withheld.insert(photo.id) }
        evict([photo])
    }

    static func release(_ photo: AmbientSyncedPhoto) {
        evictions.withLock { _ = $0.withheld.remove(photo.id) }
        evict([photo])
    }

    /// The viewer closed: none of its large pictures stays decoded.
    static func evictLarge() {
        evictions.withLock { $0.count += 1 }
        large.removeAllObjects()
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
    /// What was read, and which revision of which photo it is a picture of.
    @State private var loaded: (revision: String, image: NSImage)?
    /// Goes up when what was read has to leave the screen, and be read again.
    @State private var round = 0

    private var revision: String { AmbientPhotoImageCache.key(photo, maxPixels: maxPixels, inLook: true) as String }

    /// Never another picture than this photo's as it is now, not even for one frame.
    private var shown: NSImage? {
        if let previewImage { return previewImage }
        if let loaded, loaded.revision == revision { return loaded.image }
        return AmbientPhotoImageCache.cached(photo, maxPixels: maxPixels, inLook: true)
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
        .task(id: "\(revision)|\(round)") {
            guard previewImage == nil else { return }
            loaded = nil
            let wanted = revision, begun = round
            let image = await AmbientPhotoImageCache.image(for: photo, maxPixels: maxPixels, inLook: true)
            // Withdrawn on its way here: this task may not have been cancelled for it yet.
            if !Task.isCancelled, round == begun { loaded = image.map { (wanted, $0) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: AmbientPhotoImageCache.withdrawn)) { note in
            guard (note.object as? Set<String>)?.contains(photo.id) == true else { return }
            loaded = nil
            round += 1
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
