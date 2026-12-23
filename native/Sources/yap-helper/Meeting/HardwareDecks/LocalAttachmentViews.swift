import AppKit
import os
import Quartz
import QuickLookThumbnailing
import SwiftUI

// MARK: - Thumbnails

/// Small pictures of attachments, made by Quick Look off the main thread and kept. A picture is
/// only ever made of an attachment that may be shown: one the Ambient Vault withholds has none.
enum AmbientAttachmentThumbnailCache {
    static let thumbnailPixels = 320
    /// Longest edge of the picture the timeline's inspector shows.
    static let previewPixels = 1_100

    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 160
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private struct Withdrawals {
        /// Goes up each time an attachment is evicted: a picture begun before that is never kept.
        var rounds: [String: Int] = [:]
        /// Attachments being locked or redacted right now. Nothing is drawn of them meanwhile.
        var withheld: Set<String> = []
    }

    private static let withdrawals = OSAllocatedUnfairLock(initialState: Withdrawals())

    /// Told, with the identifiers of the attachments, when what was drawn of them must leave the
    /// screen now. Posted on the main thread.
    static let withdrawn = Notification.Name("yapAmbientAttachmentsWithdrawn")

    /// Makes the picture of a file, at most this many pixels on its longest edge.
    typealias Drawing = @Sendable (_ attachment: AmbientLocalAttachment, _ url: URL, _ maxPixels: Int) async -> NSImage?

    /// To be asked before an attachment is read: what `keep` wants to know afterwards, or nil
    /// while it is withheld and must not be read.
    static func begin(_ attachment: AmbientLocalAttachment) -> Int? {
        withdrawals.withLock { $0.withheld.contains(attachment.id) ? nil : $0.rounds[attachment.id, default: 0] }
    }

    /// Runs `store` only if the attachment was neither evicted nor withheld since `begin`. False
    /// when it was: what was read of it is then not to be kept or shown. An eviction cannot come
    /// between the check and `store`.
    static func keep(_ attachment: AmbientLocalAttachment, begun: Int, _ store: () -> Void) -> Bool {
        withdrawals.withLockUnchecked {
            guard !$0.withheld.contains(attachment.id), $0.rounds[attachment.id, default: 0] == begun else { return false }
            store()
            return true
        }
    }

    static func key(_ attachment: AmbientLocalAttachment, maxPixels: Int) -> NSString {
        "\(attachment.id)|\(attachment.bytes)|\(maxPixels)" as NSString
    }

    /// The file a thumbnail may be made from, or nil: when the vault withholds the attachment,
    /// or when its file is not a regular file of this Mac's own (a link is not one).
    static func source(
        for attachment: AmbientLocalAttachment, privacy: AmbientLocalAttachmentPrivacy
    ) -> URL? {
        guard privacy.allows(attachment), PhoneSyncFileStamp.of(attachment.fileURL) != nil else { return nil }
        return attachment.fileURL
    }

    static func cached(
        _ attachment: AmbientLocalAttachment, privacy: AmbientLocalAttachmentPrivacy, maxPixels: Int = thumbnailPixels
    ) -> NSImage? {
        guard privacy.allows(attachment) else { return nil }
        return cache.object(forKey: key(attachment, maxPixels: maxPixels))
    }

    /// The thumbnail, made on a background queue and kept. Nil for a withheld attachment, a
    /// file that is gone, a kind Quick Look cannot draw, or one evicted while it was being made.
    static func image(
        for attachment: AmbientLocalAttachment, privacy: AmbientLocalAttachmentPrivacy,
        maxPixels: Int = thumbnailPixels, draw: Drawing = quickLook
    ) async -> NSImage? {
        if let hit = cached(attachment, privacy: privacy, maxPixels: maxPixels) { return hit }
        guard let begun = begin(attachment), let url = source(for: attachment, privacy: privacy),
              let image = await draw(attachment, url, maxPixels), !Task.isCancelled
        else { return nil }
        let isKept = keep(attachment, begun: begun) {
            cache.setObject(
                image, forKey: key(attachment, maxPixels: maxPixels),
                cost: Int(image.size.width * image.size.height) * 4)
        }
        return isKept ? image : nil
    }

    static let quickLook: Drawing = { attachment, url, maxPixels in
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: maxPixels, height: maxPixels), scale: 1,
            representationTypes: attachment.media == .audio || attachment.media == .other ? .icon : .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
    }

    /// Drops what was drawn for these attachments, and takes it off the screen: removed, or
    /// locked again.
    static func evict(_ attachments: [AmbientLocalAttachment]) {
        guard !attachments.isEmpty else { return }
        withdrawals.withLock { state in
            for attachment in attachments { state.rounds[attachment.id, default: 0] += 1 }
        }
        for attachment in attachments {
            for size in [thumbnailPixels, previewPixels] {
                cache.removeObject(forKey: key(attachment, maxPixels: size))
            }
        }
        NotificationCenter.default.post(name: withdrawn, object: Set(attachments.map(\.id)))
    }

    /// Evicts one that is about to be locked or redacted, and keeps it away until `release`.
    static func withhold(_ attachment: AmbientLocalAttachment) {
        withdrawals.withLock { _ = $0.withheld.insert(attachment.id) }
        evict([attachment])
    }

    static func release(_ attachment: AmbientLocalAttachment) {
        withdrawals.withLock { _ = $0.withheld.remove(attachment.id) }
        evict([attachment])
    }
}

/// One attachment drawn small: its thumbnail, or a glyph of its kind while it loads, when it has
/// none, or when the vault withholds it.
struct AmbientAttachmentThumbnail: View {
    let attachment: AmbientLocalAttachment
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 5
    var privacy: AmbientLocalAttachmentPrivacy = .open
    /// A picture supplied by a preview, so an off-screen render never reads a file.
    var previewImage: NSImage? = nil
    /// How sharp to draw it: one of the cache's own sizes, so that locking it evicts it.
    var maxPixels = AmbientAttachmentThumbnailCache.thumbnailPixels
    var draw = AmbientAttachmentThumbnailCache.quickLook

    @Environment(\.colorScheme) private var scheme
    /// What was drawn, and which attachment it is a picture of.
    @State private var loaded: (id: String, image: NSImage)?
    /// Goes up when what was drawn has to leave the screen, and be drawn again.
    @State private var round = 0

    private var allowed: Bool { privacy.allows(attachment) }

    private var shown: NSImage? {
        guard allowed else { return nil }
        if let previewImage { return previewImage }
        // Another file's picture never stands in for this one, not even for one frame.
        if let loaded, loaded.id == attachment.id { return loaded.image }
        return AmbientAttachmentThumbnailCache.cached(attachment, privacy: privacy, maxPixels: maxPixels)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05))
            if let shown {
                Image(nsImage: shown)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: attachment.media == .pdf || attachment.media == .other ? .fit : .fill)
                    .frame(width: width, height: height)
                    .clipped()
                if attachment.media == .movie {
                    Image(systemName: "play.fill")
                        .font(.system(size: min(width, height) * 0.22, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(min(width, height) * 0.14)
                        .background(Circle().fill(Color.black.opacity(0.5)))
                }
            } else {
                Image(systemName: allowed ? attachment.symbol : "lock.fill")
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
        .task(id: "\(attachment.id)|\(allowed)|\(round)") {
            loaded = nil
            guard previewImage == nil, allowed else { return }
            let id = attachment.id, begun = round
            let image = await AmbientAttachmentThumbnailCache.image(
                for: attachment, privacy: privacy, maxPixels: maxPixels, draw: draw)
            // Withdrawn on its way here: this task may not have been cancelled for it yet.
            if !Task.isCancelled, round == begun { loaded = image.map { (id, $0) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: AmbientAttachmentThumbnailCache.withdrawn)) { note in
            guard (note.object as? Set<String>)?.contains(attachment.id) == true else { return }
            loaded = nil
            round += 1
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Actions (Quick Look, Finder, open)

/// Shows one file in the system's Quick Look panel.
final class AttachmentQuickLook: NSObject, QLPreviewPanelDataSource {
    static let shared = AttachmentQuickLook()
    private var url: URL?

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        url as NSURL?
    }

    /// Opens the panel on `url`, or closes it when it is already showing that file.
    func toggle(_ url: URL) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, self.url == url {
            panel.orderOut(nil)
            return
        }
        self.url = url
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    /// Closes the panel when it is showing one of `urls`: a file that was removed or locked.
    func close(ifShowing urls: [URL]) {
        if let url, urls.contains(url) { close() }
    }

    func close() {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return }
        panel.orderOut(nil)
        url = nil
    }
}

enum AmbientAttachmentActions {
    /// The attachment's file, only while it is a regular file of this Mac's own that may be
    /// shown. A link is not one, whatever it points at.
    private static func file(_ attachment: AmbientLocalAttachment, privacy: AmbientLocalAttachmentPrivacy) -> URL? {
        AmbientAttachmentThumbnailCache.source(for: attachment, privacy: privacy)
    }

    static func quickLook(_ attachment: AmbientLocalAttachment, privacy: AmbientLocalAttachmentPrivacy) {
        guard let url = file(attachment, privacy: privacy) else { return }
        // Pictures and clips open in Yap's own viewer. Every other file is Quick Look's.
        if MainActor.assumeIsolated({ MediaViewerController.shared.toggle(attachment) }) { return }
        AttachmentQuickLook.shared.toggle(url)
    }

    static func open(_ attachment: AmbientLocalAttachment, privacy: AmbientLocalAttachmentPrivacy) {
        guard let url = file(attachment, privacy: privacy) else { return }
        NSWorkspace.shared.open(url)
    }

    static func revealInFinder(_ attachment: AmbientLocalAttachment, privacy: AmbientLocalAttachmentPrivacy) {
        guard let url = file(attachment, privacy: privacy) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// `Dropped 10:52`, `Snapped 10:52`, `Grabbed 10:52`: for tooltips and VoiceOver.
    static func status(_ attachment: AmbientLocalAttachment) -> String {
        let verb: String
        switch attachment.source {
        case .droppedFile: verb = "Dropped"
        case .cameraPhoto: verb = "Snapped"
        case .cameraVideo: verb = "Filmed"
        case .screenGrab: verb = "Grabbed"
        case .slide: verb = "Caught"
        }
        return "\(verb) \(AmbientFormat.time.string(from: attachment.capturedAt))"
    }
}

/// The menu an attachment offers: Quick Look, Open, Show in Finder, Delete.
struct AmbientAttachmentMenu: View {
    let attachment: AmbientLocalAttachment
    var privacy: AmbientLocalAttachmentPrivacy = .open
    let onDelete: () -> Void

    var body: some View {
        Button("Quick Look") { AmbientAttachmentActions.quickLook(attachment, privacy: privacy) }
        Button("Open") { AmbientAttachmentActions.open(attachment, privacy: privacy) }
        Button("Show in Finder") { AmbientAttachmentActions.revealInFinder(attachment, privacy: privacy) }
        Divider()
        Button("Delete Attachment", role: .destructive, action: onDelete)
    }
}

// MARK: - A file or snap that has landed in the timeline

/// What something attached on this Mac shows on the Ambient rail: its picture, what it is called
/// and what kind it is, drawn as the iPhone's photos are. Clicking it opens Quick Look; the
/// buttons that appear under the pointer show it in Finder or delete it.
struct AmbientRailAttachmentLabel: View {
    let attachment: AmbientLocalAttachment
    var privacy: AmbientLocalAttachmentPrivacy = .open
    var previewImage: NSImage? = nil
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Button { AmbientAttachmentActions.quickLook(attachment, privacy: privacy) } label: {
                HStack(alignment: .center, spacing: 9) {
                    AmbientAttachmentThumbnail(
                        attachment: attachment, width: AmbientPhotoStrip.thumbWidth,
                        height: AmbientPhotoStrip.thumbHeight, cornerRadius: 4, privacy: privacy,
                        previewImage: previewImage)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(attachment.displayName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.85))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(attachment.detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Quick Look")
            .accessibilityLabel("\(attachment.kindLabel), \(attachment.displayName), \(AmbientAttachmentActions.status(attachment))")
            .accessibilityHint("Opens Quick Look")
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                actionButton("folder", "Show in Finder") {
                    AmbientAttachmentActions.revealInFinder(attachment, privacy: privacy)
                }
                actionButton("trash", "Delete attachment", action: onDelete)
            }
            .opacity(hovering ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { AmbientAttachmentMenu(attachment: attachment, privacy: privacy, onDelete: onDelete) }
    }

    private func actionButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// An attachment set into a moment's transcript where it was attached: the transcript time in the
/// gutter the turns use, then its picture, its name and what kind it is.
struct AmbientInlineAttachmentRow: View {
    let attachment: AmbientLocalAttachment
    /// Transcript time of the attachment, as the turns beside it show theirs (`0:42`).
    let timeLabel: String
    var privacy: AmbientLocalAttachmentPrivacy = .open
    var previewImage: NSImage? = nil
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Color.clear.frame(width: AmbientTurnRow.playWidth, height: 1)
            Text(timeLabel)
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(Color.secondary.opacity(0.7))
                .frame(width: AmbientTurnRow.timeWidth, alignment: .trailing)
                .padding(.top, 2)
            Image(systemName: "paperclip")
                .font(.system(size: 9))
                .foregroundStyle(Color.secondary.opacity(0.62))
                .frame(width: AmbientTurnRow.gutterWidth + 12, alignment: .center)
                .padding(.top, 2.5)

            Button { AmbientAttachmentActions.quickLook(attachment, privacy: privacy) } label: {
                AmbientAttachmentThumbnail(
                    attachment: attachment, width: AmbientInlinePhotoRow.thumbWidth,
                    height: AmbientInlinePhotoRow.thumbHeight, cornerRadius: 6, privacy: privacy,
                    previewImage: previewImage)
            }
            .buttonStyle(.plain)
            .help("Quick Look")
            .accessibilityLabel("Quick Look \(attachment.kindLabel)")
            .padding(.trailing, 10)

            VStack(alignment: .leading, spacing: 3) {
                Text(attachment.displayName)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(attachment.detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(AmbientAttachmentActions.status(attachment))
            .accessibilityElement(children: .combine)

            HStack(spacing: 6) {
                rowButton("folder", "Show in Finder") {
                    AmbientAttachmentActions.revealInFinder(attachment, privacy: privacy)
                }
                rowButton("trash", "Delete attachment", action: onDelete)
            }
            .opacity(hovering ? 1 : 0)
            .padding(.leading, 8)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { AmbientAttachmentMenu(attachment: attachment, privacy: privacy, onDelete: onDelete) }
    }

    private func rowButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5))
                .frame(width: 14, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Up to four small thumbnails under a collapsed moment, and `+N` for the rest.
struct AmbientAttachmentStrip: View {
    let attachments: [AmbientLocalAttachment]
    var privacy: AmbientLocalAttachmentPrivacy = .open
    var previewImages: [String: NSImage] = [:]
    let onDelete: (AmbientLocalAttachment) -> Void

    static let limit = 4

    var body: some View {
        HStack(spacing: 5) {
            ForEach(attachments.prefix(Self.limit)) { attachment in
                Button { AmbientAttachmentActions.quickLook(attachment, privacy: privacy) } label: {
                    AmbientAttachmentThumbnail(
                        attachment: attachment, width: AmbientPhotoStrip.thumbWidth,
                        height: AmbientPhotoStrip.thumbHeight, cornerRadius: 4, privacy: privacy,
                        previewImage: previewImages[attachment.id])
                }
                .buttonStyle(.plain)
                .help("\(attachment.kindLabel) · \(AmbientFormat.time.string(from: attachment.capturedAt)) · \(attachment.displayName)")
                .accessibilityLabel("\(attachment.kindLabel) attached at \(AmbientFormat.time.string(from: attachment.capturedAt))")
                .contextMenu {
                    AmbientAttachmentMenu(attachment: attachment, privacy: privacy) { onDelete(attachment) }
                }
            }
            if attachments.count > Self.limit {
                Text("+\(attachments.count - Self.limit)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 2)
                    .accessibilityLabel("\(attachments.count - Self.limit) more attachments")
            }
        }
    }
}

// MARK: - Visuals of every kind, in one strip

/// A picture from a paired iPhone, or something attached on this Mac: one thing with a time.
enum DeckVisual: Identifiable, Equatable {
    case photo(AmbientSyncedPhoto)
    case attachment(AmbientLocalAttachment)

    var id: String {
        switch self {
        case .photo(let photo): return "p-\(photo.id)"
        case .attachment(let attachment): return "a-\(attachment.id)"
        }
    }

    var capturedAt: Date {
        switch self {
        case .photo(let photo): return photo.capturedAt
        case .attachment(let attachment): return attachment.capturedAt
        }
    }

    var symbol: String {
        switch self {
        case .photo: return "iphone"
        case .attachment(let attachment): return attachment.symbol
        }
    }

    /// Photos and attachments together, oldest first.
    static func merged(photos: [AmbientSyncedPhoto], attachments: [AmbientLocalAttachment]) -> [DeckVisual] {
        (photos.map(DeckVisual.photo) + attachments.map(DeckVisual.attachment))
            .sorted { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id }
    }

    /// Seconds into a meeting that began at `start`: an attachment's own clock time when it has
    /// one, else how long after the start it was taken.
    func meetingSeconds(start: Date?) -> Double? {
        if case .attachment(let attachment) = self, let seconds = attachment.timestampSeconds { return seconds }
        guard let start else { return nil }
        return max(0, capturedAt.timeIntervalSince(start))
    }
}

/// What a meeting has attached: iPhone photos, camera snaps, screen grabs and dropped files as
/// tiles in the order they arrived, each with a glyph for what it is and the time it came.
struct DeckAttachedVisualsStrip: View {
    let deck: DeckTheme
    let visuals: [DeckVisual]
    /// When the meeting began, so a tile can say when on the meeting's clock it arrived.
    var meetingStart: Date? = nil
    var privacy: AmbientLocalAttachmentPrivacy = .open
    var photoPreviewImages: [String: NSImage] = [:]
    var attachmentPreviewImages: [String: NSImage] = [:]
    var tileHeight: CGFloat = 64
    let onOpenPhoto: (AmbientSyncedPhoto) -> Void
    let onDelete: (AmbientLocalAttachment) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                DeckLegend("Attachments", size: 11, color: deck.keyInk, weight: .semibold)
                Spacer()
                if !visuals.isEmpty { DeckLegend("\(visuals.count)", size: 11, color: deck.engrave) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(visuals.count) \(visuals.count == 1 ? "attachment" : "attachments")")
            if visuals.isEmpty {
                DeckLegend("Drop files here", size: 11, color: deck.engrave)
                    .frame(maxWidth: .infinity, minHeight: tileHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(deck.ink.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    )
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 9) {
                        ForEach(visuals) { visual in tile(visual) }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
    }

    /// When it arrived: on the meeting's clock, else on the wall's.
    private func time(_ visual: DeckVisual) -> String {
        visual.meetingSeconds(start: meetingStart).map(MeetingFormatting.clock)
            ?? AmbientFormat.time.string(from: visual.capturedAt)
    }

    @ViewBuilder
    private func tile(_ visual: DeckVisual) -> some View {
        let width: CGFloat = 92
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(deck.well)
                switch visual {
                case .photo(let photo):
                    Button { onOpenPhoto(photo) } label: {
                        AmbientPhotoThumbnail(
                            photo: photo, width: width - 4, height: tileHeight - 4, cornerRadius: 5,
                            previewImage: photoPreviewImages[photo.id])
                    }
                    .buttonStyle(.plain)
                    .help(AmbientPhotoStrip.help(for: photo))
                    .accessibilityLabel("\(photo.kindLabel) from iPhone at \(time(visual))")
                case .attachment(let attachment):
                    let page = attachment.media == .pdf || attachment.media == .other
                    Button { AmbientAttachmentActions.quickLook(attachment, privacy: privacy) } label: {
                        AmbientAttachmentThumbnail(
                            attachment: attachment, width: page ? 44 : width - 4, height: tileHeight - (page ? 8 : 4),
                            cornerRadius: page ? 2 : 5, privacy: privacy,
                            previewImage: attachmentPreviewImages[attachment.id])
                    }
                    .buttonStyle(.plain)
                    .help("\(attachment.kindLabel) · \(attachment.displayName)")
                    .accessibilityLabel("\(attachment.kindLabel), \(attachment.displayName), at \(time(visual))")
                    .contextMenu {
                        AmbientAttachmentMenu(attachment: attachment, privacy: privacy) { onDelete(attachment) }
                    }
                }
            }
            .frame(width: width, height: tileHeight)
            HStack(spacing: 4) {
                Image(systemName: visual.symbol).font(.system(size: 9, weight: .medium))
                DeckLegend(time(visual), size: 10, color: deck.engrave)
            }
            .foregroundStyle(deck.engrave)
            .accessibilityHidden(true)
        }
        .frame(width: width, alignment: .leading)
    }
}

/// A dashed pocket drawn over a view while files are dragged above it.
struct DeckDropHighlight: View {
    var label = "Drop to attach"
    var radius: CGFloat = 12

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(DeckLamp.orange.opacity(0.075))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(DeckLamp.orange.opacity(0.75), style: StrokeStyle(lineWidth: 1.25, dash: [5, 4]))
            )
            .overlay {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 10, weight: .bold))
                    DeckLegend(label, size: 11, color: DeckLamp.orange, weight: .semibold)
                }
                .foregroundStyle(DeckLamp.orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(Capsule().strokeBorder(DeckLamp.orange.opacity(0.45), lineWidth: 0.75))
            }
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}
