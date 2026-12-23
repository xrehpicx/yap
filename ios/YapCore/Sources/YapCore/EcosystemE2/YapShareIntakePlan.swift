import Foundation

/// The kinds of attachment the share sheet takes.
public enum YapShareAttachmentKind: Equatable, Sendable {
    case image
    case pdf
    case link
    case text
}

/// Something that was handed to the share sheet, once it has been read.
public enum YapSharedContent: Equatable, Sendable {
    /// As it was shared. Checked where the item is made: only a web link is kept.
    case link(String)
    case text(String)
    case file(YapSharedFile)
}

public struct YapSharedFile: Equatable, Sendable {
    public var kind: YapShareAttachmentKind
    /// In the media folder. `nil` when it was too large to be kept.
    public var mediaPath: String?
    public var thumbnailPath: String?
    /// `YapShareInboxStore.fingerprint`.
    public var fingerprint: String?
    /// What the app it is from calls it.
    public var title: String?

    public init(
        kind: YapShareAttachmentKind, mediaPath: String? = nil, thumbnailPath: String? = nil,
        fingerprint: String? = nil, title: String? = nil
    ) {
        self.kind = kind
        self.mediaPath = mediaPath
        self.thumbnailPath = thumbnailPath
        self.fingerprint = fingerprint
        self.title = title
    }
}

extension YapSharedContent: YapPrivateDescription {}
extension YapSharedFile: YapPrivateDescription {}

/// What the share sheet does with what it is handed: which kinds it takes, how large they may be,
/// what they are called here, and which items come of them. It decides, and touches nothing.
public enum YapShareIntakePlan {
    public static let imageByteLimit = 25 * 1_024 * 1_024
    public static let pdfByteLimit = 50 * 1_024 * 1_024
    /// Of a text that comes as a file. An item keeps fewer characters than this.
    public static let textByteLimit = 1_024 * 1_024
    /// As the extension's activation rule has it.
    public static let attachmentLimit = 10
    /// The longer side of a thumbnail, in pixels.
    public static let thumbnailEdge = 400
    /// A picture with more pixels than this is not decoded in the share sheet, which iOS ends at
    /// 120 MB: 16 million of them are 64 MB. One that has a small version of itself in it, as a
    /// photo from an iPhone does, still gets a thumbnail. A JPEG is decoded small to begin with.
    static let thumbnailPixelLimit = 16_000_000
    static let thumbnailJPEGPixelLimit = 200_000_000

    // MARK: Kinds

    /// What an attachment is taken as. `nil`: not at all.
    ///
    /// The file before the link: a picture from a web page often has its address with it. A link
    /// to a file on this iPhone is none.
    ///
    /// - Parameter conforms: whether the attachment has a type that conforms to this one.
    public static func kind(conforms: (String) -> Bool) -> YapShareAttachmentKind? {
        if conforms("com.adobe.pdf") { return .pdf }
        if conforms("public.image") { return .image }
        if conforms("public.url"), !conforms("public.file-url") { return .link }
        return conforms("public.plain-text") ? .text : nil
    }

    // MARK: Sizes

    public static func byteLimit(for kind: YapShareAttachmentKind) -> Int {
        switch kind {
        case .image: return imageByteLimit
        case .pdf: return pdfByteLimit
        case .link, .text: return textByteLimit
        }
    }

    /// Whether a file of this size is copied. One that does not say its size, or is empty, is not.
    public static func keepsFile(_ kind: YapShareAttachmentKind, byteCount: Int?) -> Bool {
        guard let byteCount, byteCount > 0 else { return false }
        return byteCount <= byteLimit(for: kind)
    }

    /// Stands on the card of an item whose file was not kept.
    static func overLimitNote(_ kind: YapShareAttachmentKind) -> String {
        let limit = byteLimit(for: kind) / (1_024 * 1_024)
        return "\(kind == .pdf ? "PDF" : "Photo") over \(limit) MB, not kept in Yap"
    }

    /// Whether a thumbnail may be made out of the picture itself, and not only taken out of it.
    public static func decodesForThumbnail(pixelWidth: Int, pixelHeight: Int, isJPEG: Bool) -> Bool {
        guard pixelWidth > 0, pixelHeight > 0 else { return false }
        let (pixels, isTooMany) = pixelWidth.multipliedReportingOverflow(by: pixelHeight)
        return !isTooMany && pixels <= (isJPEG ? thumbnailJPEGPixelLimit : thumbnailPixelLimit)
    }

    // MARK: Names

    private static let extensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "avif", "tif", "tiff", "bmp", "dng", "pdf",
    ]

    /// What a shared file is called here. Nothing of its own name is in it.
    ///
    /// - Parameter fileExtension: of its type. One Yap does not know is left out.
    public static func mediaFilename(id: UUID = UUID(), kind: YapShareAttachmentKind, fileExtension: String?) -> String {
        let known = fileExtension.map { $0.lowercased() }.flatMap { extensions.contains($0) ? $0 : nil }
        return "\(id.uuidString).\(kind == .pdf ? "pdf" : known ?? "img")"
    }

    public static func thumbnailFilename(id: UUID = UUID()) -> String {
        "\(id.uuidString)-thumb.jpg"
    }

    // MARK: Items

    /// The items that come of what one share sheet was handed. Each file is one of its own. Text
    /// that came with a single link goes into its item. Empty when there is nothing to keep.
    ///
    /// - Parameter title: what the app calls all of it: a page's title.
    public static func items(
        for contents: [YapSharedContent], title: String? = nil, ambientWasRunning: Bool
    ) -> [YapShareInboxItem] {
        var links: [YapNormalizedShareURL] = []
        var texts: [String] = []
        var files: [YapSharedFile] = []
        func add(link: YapNormalizedShareURL) {
            if !links.contains(where: { $0.url == link.url }) { links.append(link) }
        }
        for content in contents {
            switch content {
            case .file(let file): files.append(file)
            case .link(let string):
                if case .success(let link) = YapShareURLNormalizer.normalize(string) { add(link: link) }
            case .text(let string):
                let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                guard let link = onlyLink(in: text) else { texts.append(text); continue }
                add(link: link.link)
                if !link.isAlone { texts.append(text) }
            }
        }

        let pageTitle = title.flatMap { line($0) }
        var made: [YapShareInboxItem] = []
        func add(_ item: YapShareInboxItem?) {
            if let item { made.append(item) }
        }
        if links.count == 1, let link = links.first {
            let words = texts.joined(separator: "\n")
            // A line is what the link is called. More than that was picked out of the page.
            let isTitle = words.count <= 120 && !words.contains(where: \.isNewline)
            let name = pageTitle.flatMap { onlyLink(in: $0) == nil ? $0 : nil }
            add(try? YapShareInboxItem(
                mediaKind: link.mediaKind, platform: link.platform, canonicalURL: link.url,
                title: name ?? (isTitle ? line(words) : nil),
                transcriptText: isTitle && (name == nil || name == line(words)) ? nil : words,
                highlightQuote: isTitle ? nil : words,
                ambientWasRunning: ambientWasRunning, enrichmentState: .ready
            ))
        } else {
            for link in links {
                add(try? YapShareInboxItem(
                    mediaKind: link.mediaKind, platform: link.platform, canonicalURL: link.url,
                    ambientWasRunning: ambientWasRunning, enrichmentState: .ready
                ))
            }
            for text in texts {
                add(try? YapShareInboxItem(
                    mediaKind: .text, title: pageTitle.flatMap { line(text)?.hasPrefix($0) == true ? nil : $0 },
                    transcriptText: text, highlightQuote: text,
                    ambientWasRunning: ambientWasRunning, enrichmentState: .ready
                ))
            }
        }
        for file in files {
            add(try? YapShareInboxItem(
                mediaKind: file.kind == .pdf ? .document : .image,
                title: file.title,
                optionalNote: file.mediaPath == nil ? overLimitNote(file.kind) : nil,
                localRelativeMediaPath: file.mediaPath,
                localRelativeThumbnailPath: file.thumbnailPath,
                ambientWasRunning: ambientWasRunning, enrichmentState: .ready,
                contentFingerprint: file.fingerprint
            ))
        }
        return made
    }

    /// The one web link in a text, and whether there is nothing else in it. Many apps share a link
    /// as text, with a word or two before it.
    static func onlyLink(in text: String) -> (link: YapNormalizedShareURL, isAlone: Bool)? {
        let words = text.split(whereSeparator: \.isWhitespace)
        let links = words.compactMap { word -> YapNormalizedShareURL? in
            let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "<>()[]\"'“”‘’,.;!"))
            return try? YapShareURLNormalizer.normalize(trimmed).get()
        }
        guard links.count == 1 else { return nil }
        return (links[0], words.count == 1)
    }

    /// An item as it is saved, once the user says so: from then on it is that old. What they wrote
    /// goes before what Yap has to say of it.
    ///
    /// - Parameters:
    ///   - index: items saved together are a millisecond apart, and stay in their order.
    ///   - privacyLockGeneration: `YapSharedStore.confirmedUnlockedGeneration`, asked before it is
    ///     saved and not after: a lock that comes on meanwhile is then one that came on since.
    public static func item(
        _ item: YapShareInboxItem, savedAt: Date, index: Int, note: String, privacyLockGeneration: UInt64?
    ) -> YapShareInboxItem {
        var item = item
        item.createdAt = savedAt.addingTimeInterval(Double(index) / 1_000)
        item.privacyLockGeneration = privacyLockGeneration
        item.optionalNote = [line(note).map { String($0.prefix(YapShareInboxItem.noteLimit - 60)) }, item.optionalNote]
            .compactMap { $0 }.joined(separator: " · ")
        return item
    }

    /// Its file was too large to be kept.
    public static func isMissingItsFile(_ item: YapShareInboxItem) -> Bool {
        (item.mediaKind == .image || item.mediaKind == .document) && item.canonicalURL == nil && item.localRelativeMediaPath == nil
    }

    private static func line(_ text: String) -> String? {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.isEmpty ? nil : flat
    }

    // MARK: Words

    /// What was shared, for the top of the sheet: a page's title, "Photo", "3 photos", "4 items".
    public static func summary(of items: [YapShareInboxItem]) -> String {
        guard items.count > 1 else {
            guard let item = items.first else { return "Nothing to Save" }
            if let title = item.title { return title }
            if item.mediaKind == .image, item.canonicalURL == nil { return "Photo" }
            return item.canonicalURL?.host ?? item.mediaKind.displayLabel
        }
        if items.allSatisfy({ $0.mediaKind == .image && $0.canonicalURL == nil }) { return "\(items.count) photos" }
        if items.allSatisfy({ $0.canonicalURL != nil }) { return "\(items.count) links" }
        return "\(items.count) items"
    }

    /// On the button that saves it.
    public static func title(isAmbientActive: Bool) -> String {
        "Save to \(isAmbientActive ? "Ambient" : "Yap")"
    }

    /// And once it has.
    public static func savedTitle(isAmbientActive: Bool) -> String {
        "Saved to \(isAmbientActive ? "Ambient" : "Yap")"
    }
}
