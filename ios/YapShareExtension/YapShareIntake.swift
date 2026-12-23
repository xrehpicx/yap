import Foundation
import ImageIO
import UniformTypeIdentifiers
import YapCore

/// What one share sheet was handed, read and ready to be saved. Its files are in the media folder
/// already; nothing leads to them until it is.
struct YapStagedShare: Sendable {
    var items: [YapShareInboxItem] = []
    /// What could not be read, or is nothing Yap takes.
    var lost = 0
    /// Of the first picture, for the sheet to show.
    var thumbnailURL: URL?

    /// Files over the limit. Their items are kept without them.
    var tooLarge: Int { items.filter(YapShareIntakePlan.isMissingItsFile).count }
}

/// Takes in what another app shares, one attachment after another, and keeps it in the inbox
/// Yap reads (`YapShareInboxStore`).
///
/// iOS ends a share sheet that uses more than 120 MB. No file is ever in memory whole: it is
/// copied a piece at a time, and a picture is only ever decoded small. Everything that is decided
/// here is decided by `YapShareIntakePlan`, which has tests.
///
/// Nothing about what is shared is logged, not even that there was something.
final class YapShareIntake: @unchecked Sendable {
    private let store: YapSharedStore
    private let inbox: YapShareInboxStore
    private let rationales: YapShareRationaleStore

    init(store: YapSharedStore = .shared) {
        self.store = store
        inbox = YapShareInboxStore(sharedStore: store)
        rationales = YapShareRationaleStore(inbox: inbox)
    }

    // MARK: - Taking It In

    /// Reads all of it. Nothing is saved yet.
    func stage(_ inputs: [NSExtensionItem], ambientWasRunning: Bool) async -> YapStagedShare {
        let providers = inputs.flatMap { $0.attachments ?? [] }
        // Without the App Group it would be kept where Yap never looks.
        guard !store.isUsingFallbackContainer else { return YapStagedShare(lost: max(1, providers.count)) }
        var contents: [YapSharedContent] = []
        var lost = max(0, providers.count - YapShareIntakePlan.attachmentLimit)
        for provider in providers.prefix(YapShareIntakePlan.attachmentLimit) {
            guard !Task.isCancelled else { break }
            if let content = await read(provider) { contents.append(content) } else { lost += 1 }
        }
        let title = inputs.lazy.compactMap { ($0.attributedTitle ?? $0.attributedContentText)?.string }.first
        var staged = YapStagedShare(
            items: YapShareIntakePlan.items(for: contents, title: title, ambientWasRunning: ambientWasRunning), lost: lost
        )
        guard !Task.isCancelled else {
            discard(staged)
            return YapStagedShare()
        }
        // A link that is no web link makes no item, and neither does a text with nothing in it.
        if staged.items.isEmpty { staged.lost = max(1, lost) }
        staged.thumbnailURL = staged.items.lazy.compactMap(\.localRelativeThumbnailPath).first
            .flatMap { self.inbox.mediaURL(forRelativePath: $0) }
        return staged
    }

    /// Saves it, with what the user wrote about it. Returns the ones that could not be, to try
    /// again.
    func save(_ staged: YapStagedShare, note: String) async -> [YapShareInboxItem] {
        // First of all: if Privacy Lock comes on from here on, Yap can tell by this, also after it
        // was started again.
        let generation = store.confirmedUnlockedGeneration
        let now = Date()
        var left: [YapShareInboxItem] = []
        for (index, item) in staged.items.enumerated() {
            do {
                let saved = YapShareIntakePlan.item(
                    item, savedAt: now, index: index, note: note, privacyLockGeneration: generation
                )
                let result = try inbox.save(saved) { id in
                    // Before the item itself is written: one that is there without this would be
                    // given the words that were being said around it.
                    if !store.isPrivacyLockConfirmedOff() { try rationales.refuse(id: id) }
                }
                inbox.purgeFiles(result.pathsToPurge)
            } catch {
                left.append(item)
            }
        }
        if left.count < staged.items.count { YapDarwinNotifier.shared.post(.shareInboxChanged) }
        return left
    }

    /// The sheet was closed without saving.
    func discard(_ staged: YapStagedShare) {
        inbox.purgeFiles(staged.items.flatMap(\.localRelativePaths))
    }

    // MARK: - Reading

    private func read(_ provider: NSItemProvider) async -> YapSharedContent? {
        let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        func first(_ parent: UTType) -> UTType? { types.first { $0.conforms(to: parent) } }
        let kind = YapShareIntakePlan.kind { identifier in
            UTType(identifier).flatMap { first($0) } != nil
        }
        switch kind {
        case .pdf:
            return await file(from: provider, kind: .pdf, type: first(.pdf) ?? .pdf)
        case .image:
            return await file(from: provider, kind: .image, type: first(.image) ?? .image)
        case .link:
            return await string(from: provider, type: first(.url) ?? .url).map(YapSharedContent.link)
        case .text:
            return await string(from: provider, type: first(.plainText) ?? .plainText).map(YapSharedContent.text)
        case nil:
            return nil
        }
    }

    private func file(from provider: NSItemProvider, kind: YapShareAttachmentKind, type: UTType) async -> YapSharedContent? {
        let name = kind == .pdf ? provider.suggestedName : nil
        let loading = YapShareLoading()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                loading.progress = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [self] url, _ in
                    // The file is only there until this returns.
                    let kept = autoreleasepool { url.flatMap { try? keep($0, kind: kind, type: type, name: name) } }
                    continuation.resume(returning: kept.map(YapSharedContent.file))
                }
            }
        } onCancel: {
            loading.cancel()
        }
    }

    /// Copies a shared file into the inbox, or says that it is too large.
    private func keep(_ url: URL, kind: YapShareAttachmentKind, type: UTType, name: String?) throws -> YapSharedFile {
        let id = UUID()
        let title = name.map { ($0 as NSString).deletingPathExtension }
        let filename = YapShareIntakePlan.mediaFilename(
            id: id, kind: kind, fileExtension: url.pathExtension.isEmpty ? type.preferredFilenameExtension : url.pathExtension
        )
        guard let path = YapShareRelativePath.validated(filename) else { throw YapShareInboxError.unsafeRelativePath }
        guard try inbox.importMedia(from: url, as: path, maximumBytes: YapShareIntakePlan.byteLimit(for: kind)),
              let copy = inbox.mediaURL(forRelativePath: path) else {
            return YapSharedFile(kind: kind, title: title)
        }
        let fingerprint = (try? Data(contentsOf: copy, options: .mappedIfSafe)).map(YapShareInboxStore.fingerprint(of:))
        var thumbnail: String?
        if kind == .image, let jpeg = Self.thumbnail(of: copy) {
            let small = YapShareIntakePlan.thumbnailFilename(id: id)
            if (try? inbox.writeMedia(jpeg, as: small)) != nil { thumbnail = small }
        }
        return YapSharedFile(kind: kind, mediaPath: path, thumbnailPath: thumbnail, fingerprint: fingerprint, title: title)
    }

    /// A small JPEG of a picture, decoded no larger than it is kept. `nil` for one that is not a
    /// picture, or that could only be decoded whole and is too large for that.
    private static func thumbnail(of url: URL) -> Data? {
        let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, uncached), CGImageSourceGetCount(source) > 0 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, uncached) as? [CFString: Any]
        let isDecoded = YapShareIntakePlan.decodesForThumbnail(
            pixelWidth: properties?[kCGImagePropertyPixelWidth] as? Int ?? 0,
            pixelHeight: properties?[kCGImagePropertyPixelHeight] as? Int ?? 0,
            isJPEG: CGImageSourceGetType(source).flatMap { UTType($0 as String) }?.conforms(to: .jpeg) == true
        )
        let options: [CFString: Any] = [
            isDecoded ? kCGImageSourceCreateThumbnailFromImageAlways : kCGImageSourceCreateThumbnailFromImageIfAbsent: isDecoded,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: YapShareIntakePlan.thumbnailEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// A link or a text, however the other app hands it over.
    private func string(from provider: NSItemProvider, type: UTType) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, _ in
                continuation.resume(returning: Self.string(from: value, isLink: type.conforms(to: .url)))
            }
        }
    }

    private static func string(from value: NSSecureCoding?, isLink: Bool) -> String? {
        switch value {
        case let text as String: return text
        case let text as NSAttributedString: return text.string
        case let url as URL:
            // A text that is a file. A link that is one is refused later on, as any that is not
            // for the web.
            guard url.isFileURL, !isLink else { return url.absoluteString }
            let isScoped = url.startAccessingSecurityScopedResource()
            defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
            guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? file.close() }
            return (try? file.read(upToCount: YapShareIntakePlan.textByteLimit)).map { String(decoding: $0, as: UTF8.self) }
        case let data as Data:
            guard data.count <= YapShareIntakePlan.textByteLimit else { return nil }
            if isLink, let url = URL(dataRepresentation: data, relativeTo: nil) { return url.absoluteString }
            return String(data: data, encoding: .utf8)
        default: return nil
        }
    }
}

/// A load that can be called off from another thread, before it has said how it is going as well.
private final class YapShareLoading: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var running: Progress?

    var progress: Progress? {
        get { lock.withLock { running } }
        set {
            let isLate = lock.withLock { () -> Bool in
                running = newValue
                return isCancelled
            }
            if isLate { newValue?.cancel() }
        }
    }

    func cancel() {
        lock.withLock { () -> Progress? in
            isCancelled = true
            return running
        }?.cancel()
    }
}
