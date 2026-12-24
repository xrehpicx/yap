import ImageIO
import PDFKit
import SwiftUI
import UIKit
import YapCore

// What was shared into Yap from other apps, as the Ambient timeline shows it: the content of its
// row, and the page a tap opens. Both draw a `YapShareTimelineCard`, which under Privacy Lock has
// nothing in it but what kind of thing it is and when it was saved.

extension YapSharedMediaKind {
    var symbolName: String {
        switch self {
        case .reel, .short, .video: return "play.rectangle"
        case .audio: return "waveform"
        case .image, .screenshot: return "photo"
        case .link: return "link"
        case .place: return "mappin.and.ellipse"
        case .document: return "doc.text"
        case .text: return "text.quote"
        }
    }
}

extension YapShareTimelineCard {
    /// The site, without the "www.".
    var host: String? {
        url?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
    }

    /// What it is called. `nil` for one nobody has named, like a photo.
    var name: String? {
        title == YapShareTimelineProjector.genericTitle ? nil : title
    }

    /// For Copy.
    var copyText: String? {
        text ?? url?.absoluteString
    }
}

// MARK: - Pictures

/// Decodes shared pictures at the size they are drawn at, away from the main thread, and keeps the
/// small ones in memory until Privacy Lock comes on.
final class YapSavedPictureLoader: @unchecked Sendable {
    static let shared = YapSavedPictureLoader()

    static let thumbnailPixels = YapShareIntakePlan.thumbnailEdge

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 60
        return cache
    }()
    private let lock = NSLock()
    /// Goes up as pictures are forgotten, so that one decoded meanwhile is not kept.
    private var generation = 0

    func ready(_ path: String?) -> UIImage? {
        path.flatMap { cache.object(forKey: $0 as NSString) }
    }

    /// Small, and from memory the next time.
    func thumbnail(_ path: String, in inbox: YapShareInboxStore) async -> UIImage? {
        if let ready = ready(path) { return ready }
        let before = lock.withLock { generation }
        guard let image = await Self.decode(path, in: inbox, maxPixel: Self.thumbnailPixels) else { return nil }
        lock.withLock { if generation == before { cache.setObject(image, forKey: path as NSString) } }
        return image
    }

    static func decode(_ path: String, in inbox: YapShareInboxStore, maxPixel: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let url = inbox.mediaURL(forRelativePath: path),
                  let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                  ] as CFDictionary) else { return nil }
            return UIImage(cgImage: image)
        }.value
    }

    func forget(_ path: String) {
        lock.withLock {
            generation += 1
            cache.removeObject(forKey: path as NSString)
        }
    }

    func forgetAll() {
        lock.withLock {
            generation += 1
            cache.removeAllObjects()
        }
    }
}

/// A shared picture, small, or the sign of what it is until it has been decoded.
private struct YapSavedThumbnail: View {
    let card: YapShareTimelineCard
    let width: CGFloat
    let height: CGFloat

    @State private var picture: (path: String, image: UIImage)?

    private var path: String? { card.thumbnailPath ?? (card.isPicture ? card.mediaPath : nil) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        YapEditorialPalette.stage
            .overlay {
                if let path, let image = picture?.path == path ? picture?.image : YapSavedPictureLoader.shared.ready(path) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.identity)
                } else {
                    Image(systemName: card.mediaKind.symbolName)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: width, height: height)
            .clipShape(shape)
            .overlay { shape.strokeBorder(YapEditorialPalette.hairline, lineWidth: 0.5) }
            .accessibilityHidden(true)
            .task(id: path) {
                guard let path else { return }
                let loaded = await YapSavedPictureLoader.shared.thumbnail(path, in: YapShareInboxCoordinator.shared.inbox)
                guard !Task.isCancelled else { return }
                picture = loaded.map { (path, $0) }
            }
    }
}

// MARK: - In the Timeline

/// What the card of a shared item says. Only for one that is not redacted.
struct YapSavedMomentRowContent: View {
    let card: YapShareTimelineCard

    @Environment(\.dynamicTypeSize) private var typeSize

    /// What it is called, or its first words, or what it is.
    private var title: String {
        card.name ?? card.quote ?? card.text ?? (card.isPicture ? nil : card.host) ?? card.mediaKind.displayLabel
    }

    private var hasPicture: Bool { card.isPicture && (card.thumbnailPath != nil || card.mediaPath != nil) }

    /// Something that was written, and nothing that names it.
    private var isWords: Bool { card.mediaKind == .text && card.name == nil }

    var body: some View {
        let isLarge = typeSize.isAccessibilitySize
        let layout = isLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(isWords ? YapJournalType.reading : YapJournalType.headline)
                    .tracking(isWords ? 0 : -0.2)
                    .foregroundStyle(YapEditorialPalette.ink)
                    .lineLimit(isLarge ? nil : card.mediaKind == .text ? 3 : 2)
                if let note = card.note {
                    Text(note)
                        .font(YapJournalType.excerpt)
                        .foregroundStyle(YapEditorialPalette.ink2)
                        .lineLimit(isLarge ? 4 : 2)
                }
                if let words = card.spokenRationale {
                    Text("“\(words)”")
                        .font(YapJournalType.excerpt)
                        .foregroundStyle(YapEditorialPalette.ink2)
                        .lineLimit(isLarge ? 4 : 2)
                        .accessibilityLabel("Said as it was saved: \(words)")
                        .accessibilityIdentifier("saved_rationale")
                }
                Text([card.host, "Saved \(card.savedAt.formatted(date: .omitted, time: .shortened))"].compactMap { $0 }.joined(separator: " · "))
                    .font(YapJournalType.meta)
                    .foregroundStyle(YapEditorialPalette.ink2)
                    .padding(.top, 4)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if hasPicture {
                YapSavedThumbnail(card: card, width: 72, height: 72)
            }
        }
    }
}

/// What was being said as it was saved, in quotation marks: it is what was said, and not what Yap
/// makes of it.
private struct YapSpokenRationaleChip: View {
    let words: String
    let lineLimit: Int?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "waveform")
                .imageScale(.small)
                .accessibilityHidden(true)
            Text("“\(words)”")
                .lineLimit(lineLimit)
                .multilineTextAlignment(.leading)
        }
        .font(.yap(13, relativeTo: .footnote))
        .foregroundStyle(YapEditorialPalette.ochre)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(YapEditorialPalette.ochre.opacity(0.1), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Said as it was saved: \(words)")
        .accessibilityIdentifier("saved_rationale")
    }
}

// MARK: - Its Page

/// A shared item in full: the picture to zoom into, the link to open, the words, the PDF. Nothing
/// of it under Privacy Lock, also when the lock comes on while it is up.
struct YapSavedMomentDetailView: View {
    let itemID: UUID

    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var library: YapEditorialLibraryModel
    @ObservedObject private var visual = YapVisualCaptureService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var picture: UIImage?
    @State private var isConfirmingDelete = false
    @State private var deleteFailed = false
    @State private var isCopied = false

    private var card: YapShareTimelineCard? {
        let card = library.savedCards[itemID]
        return model.settings.privacyLockEnabled || visual.isPrivacyLocked ? card?.redacted : card
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    if let card {
                        VStack(alignment: .leading, spacing: 16) {
                            if card.isRedacted {
                                locked(card)
                            } else {
                                content(card, width: geo.size.width - YapEditorialPalette.margin * 2, height: geo.size.height)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, YapEditorialPalette.margin)
                        .padding(.vertical, 12)
                    }
                }
            }
            .background(YapEditorialPalette.canvas.ignoresSafeArea())
            .navigationTitle(card?.mediaKind.displayLabel ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Delete", systemImage: "trash", role: .destructive) { isConfirmingDelete = true }
                        .accessibilityIdentifier("saved_detail_delete")
                        .confirmationDialog("Delete This Item?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                            Button("Delete", role: .destructive, action: delete)
                        } message: {
                            Text("It’s removed from Yap on this iPhone. This can’t be undone.")
                        }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("saved_detail_done")
                }
            }
        }
        .task(id: card?.mediaPath) { await load() }
        .onChange(of: card?.isRedacted) { _, isRedacted in
            if isRedacted != false { picture = nil }
        }
        // Deleted, or cleared with the timeline.
        .onChange(of: card == nil) { _, isGone in
            if isGone { dismiss() }
        }
        .alert("Couldn't delete. Try again.", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("It’s still here. This iPhone’s storage may be full.")
        }
    }

    private func delete() {
        deleteFailed = !YapShareInboxCoordinator.shared.delete(itemID)
    }

    private func load() async {
        picture = nil
        guard let card, card.isPicture, let path = card.mediaPath ?? card.thumbnailPath else { return }
        let loaded = await YapSavedPictureLoader.decode(path, in: YapShareInboxCoordinator.shared.inbox, maxPixel: 3_000)
        // The lock may have come on while it was being decoded.
        guard !Task.isCancelled, self.card?.isRedacted == false else { return }
        picture = loaded
    }

    /// The kind and the time, which is all there is.
    private func locked(_ card: YapShareTimelineCard) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Hidden by Privacy Lock")
                .font(.yap(16, .semibold, relativeTo: .headline))
            time(card)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("saved_detail_locked")
    }

    private func time(_ card: YapShareTimelineCard) -> some View {
        Text(card.savedAt.formatted(date: .abbreviated, time: .shortened))
            .font(.yap(13, relativeTo: .footnote).monospacedDigit())
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func content(_ card: YapShareTimelineCard, width: CGFloat, height: CGFloat) -> some View {
        if card.isPicture, card.mediaPath != nil || card.thumbnailPath != nil {
            let shape = RoundedRectangle(cornerRadius: YapEditorialPalette.cardRadius, style: .continuous)
            ZStack {
                YapEditorialPalette.stage
                if let picture {
                    // Pinch and double tap to zoom, and Live Text, as for a photo taken in Yap.
                    YapMomentCanvas(image: picture)
                } else {
                    ProgressView()
                }
            }
            .frame(height: pictureHeight(width: width, limit: height * 0.68))
            .clipShape(shape)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Photo")
            .accessibilityIdentifier("saved_detail_picture")
        }
        if card.mediaKind == .document, let path = card.mediaPath {
            YapSavedPDF(url: YapShareInboxCoordinator.shared.inbox.mediaURL(forRelativePath: path))
                .frame(height: max(320, height * 0.68))
                .clipShape(RoundedRectangle(cornerRadius: YapEditorialPalette.cardRadius, style: .continuous))
                .accessibilityIdentifier("saved_detail_pdf")
        }
        VStack(alignment: .leading, spacing: 4) {
            if let name = card.name {
                Text(name)
                    .font(.yap(20, .bold, relativeTo: .title3))
                    .foregroundStyle(YapEditorialPalette.ink)
                    .textSelection(.enabled)
            }
            time(card)
            if let nearby = card.nearby {
                Text(nearby.label)
                    .font(.yap(13, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
            }
        }
        if let note = card.note {
            Text(note)
                .font(.yap(16, relativeTo: .body))
                .foregroundStyle(YapEditorialPalette.ink)
                .textSelection(.enabled)
        }
        if let words = card.spokenRationale {
            YapSpokenRationaleChip(words: words, lineLimit: nil)
        }
        if let text = card.text {
            Text(text)
                .font(.yap(16, relativeTo: .body))
                .foregroundStyle(YapEditorialPalette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .yapEditorialCard()
                .accessibilityIdentifier("saved_detail_text")
        }
        if let url = card.url {
            VStack(alignment: .leading, spacing: 10) {
                Text(url.absoluteString)
                    .font(.yap(13, relativeTo: .footnote))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                Button {
                    openURL(url)
                } label: {
                    Label("Open \(card.host ?? "Link")", systemImage: "arrow.up.right")
                }
                .buttonStyle(YapMatteButtonStyle())
                .accessibilityIdentifier("saved_detail_open")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .yapEditorialCard()
        }
        if let copy = card.copyText {
            Button(isCopied ? "Copied" : (card.text == nil ? "Copy Link" : "Copy Text"), systemImage: isCopied ? "checkmark" : "doc.on.doc") {
                model.copyToClipboard(copy)
                isCopied = true
            }
            .buttonStyle(YapMatteButtonStyle())
        }
    }

    private func pictureHeight(width: CGFloat, limit: CGFloat) -> CGFloat {
        guard let size = picture?.size, size.width > 0, width > 0 else { return min(max(limit, 160), 280) }
        return min(max(limit, 160), max(120, width * size.height / size.width))
    }
}

/// The pages of a shared PDF, to scroll and zoom.
private struct YapSavedPDF: UIViewRepresentable {
    let url: URL?

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = .clear
        view.document = url.flatMap(PDFDocument.init(url:))
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        guard view.document?.documentURL != url else { return }
        view.document = url.flatMap(PDFDocument.init(url:))
    }

    static func dismantleUIView(_ view: PDFView, coordinator: ()) {
        view.document = nil
    }
}
