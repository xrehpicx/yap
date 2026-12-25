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
    /// When the sticker was last tapped from the keyboard (used to order `RECENT` like iOS).
    public var lastUsedAt: Date?

    public init(
        id: UUID,
        content: Content,
        label: String,
        createdAt: Date,
        lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.content = content
        self.label = label
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }

    /// Timestamp used for `RECENT` ordering: most recently used, falling back to when it was added.
    public var recencyDate: Date {
        if let lastUsedAt { return max(lastUsedAt, createdAt) }
        return createdAt
    }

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
    /// The pictures would take more than `YapCustomStickerStore.maximumTotalImageBytes`.
    case storageFull
    case storage(YapDrawerStorageError)
}

public struct YapCustomStickerStore: Sendable {
    public static let maximumCount = 60
    /// Maximum stickers shown in the Emoji picker's `RECENT` section (4 columns × 2 rows, matching iOS).
    public static let recentLimit = 8
    public static let maximumImageBytes = 512 * 1_024
    /// All pictures together, counted from what is on disk and not from the list.
    public static let maximumTotalImageBytes = 16 * 1_024 * 1_024
    /// The longest side, in pixels. Messages' own largest sticker is 618.
    public static let maximumImageSide = 1_024
    public static let maximumTextCharacters = 280
    /// A character can carry any number of combining marks, so the bytes are bounded too.
    public static let maximumTextBytes = 2_048
    public static let maximumLabelCharacters = 40
    static let maximumLabelBytes = 512

    private let file: YapProtectedJSONFile<[YapCustomSticker]>
    private let isPrivacyLocked: @Sendable () -> Bool

    /// The stickers of a shared store, behind its Privacy Lock.
    public init(store: YapSharedStore) {
        self.init(containerURL: store.containerURL) { YapDrawerSharedFiles(store: store).isPrivacyLocked }
    }

    /// - Parameter isPrivacyLocked: asked again every time, so a lock that was just turned
    ///   on counts at once.
    public init(containerURL: URL, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        self.init(containerURL: containerURL, protector: .disk, isPrivacyLocked: isPrivacyLocked)
    }

    init(containerURL: URL, protector: YapDrawerProtector, isPrivacyLocked: @escaping @Sendable () -> Bool) {
        file = YapProtectedJSONFile(
            folder: YapDrawerFolder(root: containerURL, name: "KeyboardStickers", protector: protector),
            name: "stickers.json", maximumBytes: 1_024 * 1_024
        )
        self.isPrivacyLocked = isPrivacyLocked
    }

    // MARK: Reading

    var directory: URL { file.folder.url }

    /// In the user's order. Empty with Privacy Lock on, and when they cannot be read.
    public func stickers() -> [YapCustomSticker] {
        guard !isPrivacyLocked() else { return [] }
        let stickers = try? file.load { stored in
            isPrivacyLocked() ? [] : Array(stored.filter(Self.isWithinLimits).prefix(Self.maximumCount))
        }
        return (stickers ?? nil) ?? []
    }

    /// An image sticker's picture. `nil` for a text sticker, with Privacy Lock on, and for
    /// one whose picture is gone or is not the one that was added: it is checked again as it
    /// was then, and nothing is taken from the list on trust.
    public func imageData(for sticker: YapCustomSticker) -> Data? {
        guard !isPrivacyLocked(), let name = sticker.imageFilename,
              case .image(let format, let width, let height, let byteCount) = sticker.content else { return nil }
        let picture = try? file.folder.withLock(creating: false) { directory -> Data? in
            guard !isPrivacyLocked() else { return nil }
            return try directory.data(of: name, maximumBytes: Self.maximumImageBytes)
        }
        guard let data = (picture ?? nil) ?? nil, data.count == byteCount, let info = try? Self.validate(image: data),
              info == YapStickerImageInfo(format: format, pixelWidth: width, pixelHeight: height) else { return nil }
        return data
    }

    /// Orders stickers for the Emoji picker's `RECENT` section: most recently used or newly added
    /// first, preserving list order on ties, capped to `limit`.
    public static func orderedForRecents(
        _ stickers: [YapCustomSticker],
        limit: Int = recentLimit
    ) -> [YapCustomSticker] {
        guard limit > 0, !stickers.isEmpty else { return [] }
        return stickers
            .enumerated()
            .sorted { lhs, rhs in
                let leftDate = lhs.element.recencyDate
                let rightDate = rhs.element.recencyDate
                if leftDate != rightDate { return leftDate > rightDate }
                return lhs.offset < rhs.offset
            }
            .prefix(limit)
            .map(\.element)
    }

    /// Records that a sticker was used so it floats to the front of Emoji `RECENT` without
    /// scrambling the user's manual shelf order in the Stickers tab. Fail-closed under Privacy Lock.
    public func recordUsed(id: UUID, now: Date = Date()) throws {
        try requireUnlocked()
        try update { stickers in
            guard let index = stickers.firstIndex(where: { $0.id == id }) else { return }
            stickers[index].lastUsedAt = now
        }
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
                    id: existing.id, content: existing.content, label: added.label,
                    createdAt: existing.createdAt, lastUsedAt: now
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
        try change { stickers, directory in
            guard stickers.count < Self.maximumCount else { throw YapCustomStickerError.full }
            let used = try Self.removeOrphans(notIn: stickers, from: directory)
            guard used + data.count <= Self.maximumTotalImageBytes else { throw YapCustomStickerError.storageFull }
            // The picture first: a sticker in the list always has one.
            try directory.save(data, as: name)
            stickers.insert(sticker, at: 0)
            do {
                try file.save(stickers, in: directory)
            } catch {
                try? directory.remove(name)
                throw error
            }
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
        try change { stickers, directory in
            guard let index = stickers.firstIndex(where: { $0.id == id }) else { return }
            stickers.remove(at: index)
            try file.save(stickers, in: directory)
            // Its picture is one of these now.
            try Self.removeOrphans(notIn: stickers, from: directory)
        }
    }

    /// Takes back a sticker that was only just added, because Privacy Lock came on while it was being
    /// saved. Works with the lock on: it shows nothing. The picture goes first, and so it is gone also
    /// when the list cannot be changed.
    func withdraw(_ sticker: YapCustomSticker) throws {
        do {
            _ = try file.folder.withLock(creating: false) { directory in
                if let name = sticker.imageFilename { try directory.remove(name) }
                guard var stickers = try file.value(in: directory), stickers.contains(where: { $0.id == sticker.id }) else { return }
                stickers.removeAll { $0.id == sticker.id }
                try file.save(stickers, in: directory)
            }
        } catch let error as YapDrawerStorageError {
            throw YapCustomStickerError.storage(error)
        }
    }

    /// Deletes every sticker and every picture, also when the list cannot be read. Works
    /// with Privacy Lock on as well: it shows nothing.
    public func deleteAll() throws {
        do {
            _ = try file.folder.withLock(creating: false) { directory in
                try directory.remove(file.name)
                for entry in try directory.entries() where !entry.isDirectory { try directory.remove(entry.name) }
            }
        } catch let error as YapDrawerStorageError {
            throw YapCustomStickerError.storage(error)
        }
    }

    // MARK: Helpers

    private func requireUnlocked() throws {
        if isPrivacyLocked() { throw YapCustomStickerError.privacyLocked }
    }

    /// Changes the list alone.
    private func update(_ body: (inout [YapCustomSticker]) throws -> Void) throws {
        try change { stickers, directory in
            let stored = stickers
            try body(&stickers)
            if stickers != stored { try file.save(stickers, in: directory) }
        }
    }

    /// Reads the list and hands it to `body`, which saves it, with the folder's lock held.
    /// A list that cannot be read is an error, and no picture is touched.
    private func change(_ body: (inout [YapCustomSticker], YapDrawerDirectory) throws -> Void) throws {
        do {
            _ = try file.folder.withLock(creating: true) { directory in
                // Again, for one that was turned on while this waited for its turn.
                try requireUnlocked()
                var stickers = try file.value(in: directory) ?? []
                try body(&stickers, directory)
            }
        } catch let error as YapDrawerStorageError {
            throw YapCustomStickerError.storage(error)
        }
    }

    /// Deletes the pictures no sticker has, which a process that was ended between two steps
    /// can leave, and returns how many bytes all that stays takes. A link among them is
    /// deleted itself, and not what it leads to.
    @discardableResult
    private static func removeOrphans(
        notIn stickers: [YapCustomSticker], from directory: YapDrawerDirectory
    ) throws -> Int {
        let kept = Set(stickers.compactMap(\.imageFilename))
        var used = 0
        for entry in try directory.entries() where !entry.isDirectory {
            if isImageFilename(entry.name), !kept.contains(entry.name) {
                try directory.remove(entry.name)
            } else if entry.isRegularFile {
                used += entry.byteCount
            }
        }
        return used
    }

    /// Whether the list says of a picture what it could have said when it was added. A drawer
    /// is laid out by these numbers.
    private static func isWithinLimits(_ sticker: YapCustomSticker) -> Bool {
        guard case .image(_, let width, let height, let byteCount) = sticker.content else { return true }
        return (1...maximumImageSide).contains(width) && (1...maximumImageSide).contains(height)
            && (1...maximumImageBytes).contains(byteCount)
    }

    private static func isImageFilename(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && UUID(uuidString: String(parts[0])) != nil
            && YapStickerImageFormat.allCases.contains { $0.fileExtension == parts[1] }
    }

    private static func label(_ text: String) -> String {
        var label = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumLabelCharacters)
        while label.utf8.count > maximumLabelBytes { label.removeLast() }
        return String(label)
    }
}
