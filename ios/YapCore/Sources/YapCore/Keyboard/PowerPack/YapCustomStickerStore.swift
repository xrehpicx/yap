import Foundation

// The user's own stickers: a line of text they like to send, or a picture. Kept in the App
// Group, where Yap adds them and Yap Keyboard shows them. With Privacy Lock on there are
// none to see, and none can be added or moved.

// MARK: - Images

public enum YapStickerImageFormat: String, Codable, CaseIterable, Sendable {
    case png
    case jpeg
    case gif
    case webp

    public var fileExtension: String { self == .jpeg ? "jpg" : rawValue }

    /// What the pasteboard calls it.
    public var uniformTypeIdentifier: String {
        switch self {
        case .png: return "public.png"
        case .jpeg: return "public.jpeg"
        case .gif: return "com.compuserve.gif"
        case .webp: return "org.webmproject.webp"
        }
    }
}

/// What an image's first bytes say it is. Read without decoding it: a file of a few
/// kilobytes can unfold to hundreds of megabytes, which the keyboard would not survive.
public struct YapStickerImageInfo: Equatable, Sendable {
    public var format: YapStickerImageFormat
    public var pixelWidth: Int
    public var pixelHeight: Int

    /// `nil` for anything that is not one of the four formats, or whose header is cut short.
    public static func read(_ data: Data) -> YapStickerImageInfo? {
        data.withUnsafeBytes { read(bytes: $0) }
    }

    private static func read(bytes: UnsafeRawBufferPointer) -> YapStickerImageInfo? {
        func byte(_ offset: Int) -> Int { Int(bytes[offset]) }
        func big16(_ offset: Int) -> Int { byte(offset) << 8 | byte(offset + 1) }
        func big32(_ offset: Int) -> Int { big16(offset) << 16 | big16(offset + 2) }
        func little16(_ offset: Int) -> Int { byte(offset) | byte(offset + 1) << 8 }
        func little24(_ offset: Int) -> Int { little16(offset) | byte(offset + 2) << 16 }
        func has(_ text: StaticString, at offset: Int) -> Bool {
            guard offset + text.utf8CodeUnitCount <= bytes.count else { return false }
            return (0..<text.utf8CodeUnitCount).allSatisfy { bytes[offset + $0] == text.utf8Start[$0] }
        }

        if bytes.count >= 24, big32(0) == 0x8950_4E47, big32(4) == 0x0D0A_1A0A, has("IHDR", at: 12) {
            return YapStickerImageInfo(format: .png, pixelWidth: big32(16), pixelHeight: big32(20))
        }
        if bytes.count >= 10, has("GIF87a", at: 0) || has("GIF89a", at: 0) {
            return YapStickerImageInfo(format: .gif, pixelWidth: little16(6), pixelHeight: little16(8))
        }
        if bytes.count >= 30, has("RIFF", at: 0), has("WEBP", at: 8) {
            if has("VP8X", at: 12) {
                return YapStickerImageInfo(format: .webp, pixelWidth: little24(24) + 1, pixelHeight: little24(27) + 1)
            }
            if has("VP8L", at: 12), byte(20) == 0x2F {
                let packed = little16(21) | little16(23) << 16
                return YapStickerImageInfo(
                    format: .webp, pixelWidth: (packed & 0x3FFF) + 1, pixelHeight: (packed >> 14 & 0x3FFF) + 1
                )
            }
            if has("VP8 ", at: 12), byte(23) == 0x9D, byte(24) == 0x01, byte(25) == 0x2A {
                return YapStickerImageInfo(
                    format: .webp, pixelWidth: little16(26) & 0x3FFF, pixelHeight: little16(28) & 0x3FFF
                )
            }
            return nil
        }
        guard bytes.count >= 4, big16(0) == 0xFFD8 else { return nil }
        // JPEG: from segment to segment until the one that holds the size.
        var offset = 2
        while offset + 4 <= bytes.count {
            guard byte(offset) == 0xFF else { return nil }
            let marker = byte(offset + 1)
            if marker == 0xFF {
                offset += 1
                continue
            }
            if marker == 0x01 || (0xD0...0xD8).contains(marker) {
                offset += 2
                continue
            }
            // The picture itself, or the end, with no size before it.
            guard marker != 0xD9, marker != 0xDA else { return nil }
            let length = big16(offset + 2)
            guard length >= 2 else { return nil }
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                guard offset + 9 <= bytes.count else { return nil }
                return YapStickerImageInfo(
                    format: .jpeg, pixelWidth: big16(offset + 7), pixelHeight: big16(offset + 5)
                )
            }
            offset += 2 + length
        }
        return nil
    }
}

// MARK: - Stickers

public struct YapCustomSticker: Codable, Equatable, Identifiable, Sendable {
    public enum Content: Codable, Equatable, Sendable {
        case text(String)
        case image(format: YapStickerImageFormat, pixelWidth: Int, pixelHeight: Int, byteCount: Int)
    }

    public let id: UUID
    public var content: Content
    /// What the user calls it. May be empty.
    public var label: String
    public var createdAt: Date

    /// The text it types, for a text sticker.
    public var text: String? {
        if case .text(let text) = content { return text }
        return nil
    }

    public var isImage: Bool { text == nil }

    /// What its image file is called. `nil` for a text sticker.
    var imageFilename: String? {
        guard case .image(let format, _, _, _) = content else { return nil }
        return "\(id.uuidString).\(format.fileExtension)"
    }
}

public enum YapCustomStickerError: Error, Equatable, Sendable {
    case privacyLocked
    case emptyText
    case textTooLong
    /// Not a PNG, JPEG, GIF or WebP.
    case unsupportedImage
    case imageTooLarge(bytes: Int)
    case imageDimensionsTooLarge(width: Int, height: Int)
    /// There are `YapCustomStickerStore.maximumCount` already.
    case full
    case storage(YapDrawerStorageError)
}

public struct YapCustomStickerStore: Sendable {
    public static let maximumCount = 60
    public static let maximumImageBytes = 512 * 1_024
    /// The longest side, in pixels. Messages' own largest sticker is 618.
    public static let maximumImageSide = 1_024
    public static let maximumTextCharacters = 280
    /// A character can carry any number of combining marks, so the bytes are bounded too.
    public static let maximumTextBytes = 2_048
    public static let maximumLabelCharacters = 40

    public let directory: URL
    private let file: YapProtectedJSONFile<[YapCustomSticker]>
    private let protector: YapFileProtector
    private let isPrivacyLocked: @Sendable () -> Bool

    /// The stickers of a shared store, behind its Privacy Lock.
    public init(store: YapSharedStore) {
        self.init(containerURL: store.containerURL) { store.loadPrivacyLockEnabled() }
    }

    /// - Parameter isPrivacyLocked: asked again every time, so a lock that was just turned
    ///   on counts at once.
    public init(containerURL: URL, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        self.init(containerURL: containerURL, protector: .disk, isPrivacyLocked: isPrivacyLocked)
    }

    init(containerURL: URL, protector: YapFileProtector, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        directory = containerURL.appendingPathComponent("KeyboardStickers", isDirectory: true)
        file = YapProtectedJSONFile(url: directory.appendingPathComponent("stickers.json"), protector: protector)
        self.protector = protector
        self.isPrivacyLocked = isPrivacyLocked
    }

    // MARK: Reading

    /// In the user's order. Empty with Privacy Lock on.
    public func stickers() -> [YapCustomSticker] {
        guard !isPrivacyLocked() else { return [] }
        return ((try? file.load()) ?? nil) ?? []
    }

    /// Where an image sticker's picture is. `nil` for a text sticker, for one whose picture
    /// is gone, and with Privacy Lock on.
    public func imageURL(for sticker: YapCustomSticker) -> URL? {
        guard !isPrivacyLocked(), let name = sticker.imageFilename else { return nil }
        let url = directory.appendingPathComponent(name, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func imageData(for sticker: YapCustomSticker) -> Data? {
        imageURL(for: sticker).flatMap { try? Data(contentsOf: $0) }
    }

    // MARK: Changing
    //
    // Every one of these throws a `YapCustomStickerError` and nothing else.

    /// Adds a text sticker at the front. One with the same text is moved there instead.
    @discardableResult
    public func addText(_ text: String, label: String = "", now: Date = Date()) throws -> YapCustomSticker {
        try requireUnlocked()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw YapCustomStickerError.emptyText }
        guard trimmed.utf8.count <= Self.maximumTextBytes, trimmed.count <= Self.maximumTextCharacters else {
            throw YapCustomStickerError.textTooLong
        }
        var added = YapCustomSticker(
            id: UUID(), content: .text(trimmed), label: Self.label(label), createdAt: now
        )
        try update { stickers in
            if let index = stickers.firstIndex(where: { $0.text == trimmed }) {
                let existing = stickers.remove(at: index)
                if added.label.isEmpty { added.label = existing.label }
                added = YapCustomSticker(
                    id: existing.id, content: existing.content, label: added.label, createdAt: existing.createdAt
                )
            }
            guard stickers.count < Self.maximumCount else { throw YapCustomStickerError.full }
            stickers.insert(added, at: 0)
        }
        return added
    }

    /// What an image has to be to be a sticker. Throws what is wrong with it.
    public static func validate(image data: Data) throws -> YapStickerImageInfo {
        guard data.count <= maximumImageBytes else {
            throw YapCustomStickerError.imageTooLarge(bytes: data.count)
        }
        guard let info = YapStickerImageInfo.read(data), info.pixelWidth > 0, info.pixelHeight > 0 else {
            throw YapCustomStickerError.unsupportedImage
        }
        guard max(info.pixelWidth, info.pixelHeight) <= maximumImageSide else {
            throw YapCustomStickerError.imageDimensionsTooLarge(width: info.pixelWidth, height: info.pixelHeight)
        }
        return info
    }

    /// Adds an image sticker at the front.
    @discardableResult
    public func addImage(_ data: Data, label: String = "", now: Date = Date()) throws -> YapCustomSticker {
        try requireUnlocked()
        let info = try Self.validate(image: data)
        let sticker = YapCustomSticker(
            id: UUID(),
            content: .image(
                format: info.format, pixelWidth: info.pixelWidth, pixelHeight: info.pixelHeight, byteCount: data.count
            ),
            label: Self.label(label), createdAt: now
        )
        guard let name = sticker.imageFilename else { throw YapCustomStickerError.unsupportedImage }
        let url = directory.appendingPathComponent(name, isDirectory: false)
        do {
            // The picture first: a sticker in the list always has one.
            try update { stickers in
                guard stickers.count < Self.maximumCount else { throw YapCustomStickerError.full }
                try YapProtectedFiles.write(data, to: url, protector: protector)
                stickers.insert(sticker, at: 0)
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return sticker
    }

    public func rename(id: UUID, to label: String) throws {
        try requireUnlocked()
        try update { stickers in
            guard let index = stickers.firstIndex(where: { $0.id == id }) else { return }
            stickers[index].label = Self.label(label)
        }
    }

    /// Moves a sticker to `index` in the list as it is afterwards. An index past either end
    /// is that end.
    public func move(id: UUID, to index: Int) throws {
        try requireUnlocked()
        try update { stickers in
            guard let from = stickers.firstIndex(where: { $0.id == id }) else { return }
            let sticker = stickers.remove(at: from)
            stickers.insert(sticker, at: min(max(index, 0), stickers.count))
        }
    }

    /// Puts the stickers in the order of `ids`. Any it does not name, one added meanwhile
    /// say, keep their order after them.
    public func reorder(_ ids: [UUID]) throws {
        try requireUnlocked()
        try update { stickers in
            var remaining = stickers
            var ordered: [YapCustomSticker] = []
            for id in ids {
                guard let index = remaining.firstIndex(where: { $0.id == id }) else { continue }
                ordered.append(remaining.remove(at: index))
            }
            stickers = ordered + remaining
        }
    }

    /// Deletes a sticker and its picture.
    public func delete(id: UUID) throws {
        try requireUnlocked()
        var picture: String?
        try update { stickers in
            guard let index = stickers.firstIndex(where: { $0.id == id }) else { return }
            picture = stickers.remove(at: index).imageFilename
        }
        if let picture {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(picture, isDirectory: false))
        }
    }

    /// Deletes every sticker and every picture. Works with Privacy Lock on as well: it
    /// shows nothing.
    public func deleteAll() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            throw YapCustomStickerError.storage(.notSaved)
        }
    }

    // MARK: Helpers

    private func requireUnlocked() throws {
        if isPrivacyLocked() { throw YapCustomStickerError.privacyLocked }
    }

    private func update(_ change: (inout [YapCustomSticker]) throws -> Void) throws {
        do {
            try file.update(default: [], change)
        } catch let error as YapDrawerStorageError {
            throw YapCustomStickerError.storage(error)
        }
    }

    private static func label(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumLabelCharacters))
    }
}
