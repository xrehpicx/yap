import Foundation

// Stickers made by lifting the subject out of a photo, kept for Yap Keyboard.
//
// Vision finds the subject and the app draws the cutout; this file says how big to draw it
// (`YapStickerCanvasSpec`) and keeps the PNGs (`YapStickerCutoutVault`) in the App Group,
// where the keyboard can read them. They are never added to Apple Photos: nothing here can,
// and no record can say that one was.

// MARK: - Canvas

/// How a cutout sits on its sticker: whole, in proportion, with a clear margin around it so
/// that nothing touches the edge.
public struct YapStickerCanvasSpec: Equatable, Sendable {
    public static let maxSide = 512

    /// In pixels. The canvas is the content with the margin on every side.
    public struct Layout: Equatable, Sendable {
        public var canvasWidth: Int
        public var canvasHeight: Int
        /// Where the content's top left corner goes.
        public var contentX: Int
        public var contentY: Int
        public var contentWidth: Int
        public var contentHeight: Int
        /// From the subject's pixels to the sticker's.
        public var scale: Double
    }

    public let side: Int
    public let margin: Int

    public init(side: Int = YapStickerCanvasSpec.maxSide, margin: Int = 16) {
        self.side = min(Self.maxSide, max(16, side))
        self.margin = min(self.side / 4, max(0, margin))
    }

    /// The layout for a subject of this size. A small one is not blown up. `nil` for a size
    /// that is none.
    public func layout(subjectWidth: Double, subjectHeight: Double) -> Layout? {
        guard subjectWidth.isFinite, subjectHeight.isFinite, subjectWidth > 0, subjectHeight > 0 else { return nil }
        let room = Double(side - 2 * margin)
        let scale = min(1, room / max(subjectWidth, subjectHeight))
        // A pixel at least, for a subject that is one long line.
        func pixels(_ length: Double) -> Int { Int(min(room, max(1, (length * scale).rounded()))) }
        let width = pixels(subjectWidth)
        let height = pixels(subjectHeight)
        return Layout(
            canvasWidth: width + 2 * margin, canvasHeight: height + 2 * margin,
            contentX: margin, contentY: margin,
            contentWidth: width, contentHeight: height, scale: scale
        )
    }
}

// MARK: - Sticker

public struct YapStickerCutout: Codable, Equatable, Identifiable, Sendable, YapPrivateContent {
    public static let captionLimit = 40

    public let id: UUID
    public internal(set) var caption: String?
    public internal(set) var tag: String?
    public let createdAt: Date
    public internal(set) var lastUsedAt: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// The size of the PNG on disk. What the record says is only a note: the vault measures
    /// the file each time it reads one.
    public internal(set) var byteCount: Int

    /// Always `false`. Written in the record as well, and what a record says is not read.
    public var savedToPhotos: Bool { false }
    public var filename: String { Self.filename(for: id) }

    init(id: UUID, caption: String?, tag: String?, createdAt: Date, pixelWidth: Int, pixelHeight: Int, byteCount: Int) {
        self.id = id
        self.caption = Self.cleaned(caption)
        self.tag = Self.cleaned(tag)
        self.createdAt = createdAt
        self.lastUsedAt = createdAt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteCount = byteCount
    }

    static func cleaned(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let line = String(YapOnDeviceText.oneLine(raw).prefix(captionLimit)).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    public static func filename(for id: UUID) -> String { "\(id.uuidString).png" }

    /// Only a name this file could have given: no folder, no "..", nothing else.
    public static func isValidFilename(_ name: String) -> Bool {
        id(ofFilename: name) != nil
    }

    static func id(ofFilename name: String) -> UUID? {
        guard name.utf8.count == 40, name.hasSuffix(".png"), let id = UUID(uuidString: String(name.dropLast(4))),
              filename(for: id) == name else { return nil }
        return id
    }

    /// Every word of the search begins a word of the caption or the tag.
    func matches(_ query: String) -> Bool {
        func words(_ text: String) -> [String] {
            YapOnDeviceText.words(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
        }
        let own = words([caption, tag].compactMap { $0 }.joined(separator: " "))
        return words(query).allSatisfy { wanted in own.contains { $0.hasPrefix(wanted) } }
    }

    private enum CodingKeys: String, CodingKey {
        case id, caption, tag, createdAt, lastUsedAt, pixelWidth, pixelHeight, byteCount, savedToPhotos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            caption: try c.decodeIfPresent(String.self, forKey: .caption),
            tag: try c.decodeIfPresent(String.self, forKey: .tag),
            createdAt: try c.decode(Date.self, forKey: .createdAt),
            pixelWidth: try c.decode(Int.self, forKey: .pixelWidth),
            pixelHeight: try c.decode(Int.self, forKey: .pixelHeight),
            byteCount: max(0, (try? c.decode(Int.self, forKey: .byteCount)) ?? 0)
        )
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt) ?? createdAt
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(caption, forKey: .caption)
        try c.encodeIfPresent(tag, forKey: .tag)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(lastUsedAt, forKey: .lastUsedAt)
        try c.encode(pixelWidth, forKey: .pixelWidth)
        try c.encode(pixelHeight, forKey: .pixelHeight)
        try c.encode(byteCount, forKey: .byteCount)
        try c.encode(savedToPhotos, forKey: .savedToPhotos)
    }
}

/// The part of a PNG that says it is one and how big it is.
public enum YapPNGHeader {
    private static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    /// The last chunk of every PNG. Without it the file was cut off.
    private static let end: [UInt8] = [0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]

    /// Width and height, or `nil` when `data` is not a whole PNG.
    public static func size(of data: Data) -> (width: Int, height: Int)? {
        // Signature, then the header chunk: length 13, "IHDR", width, height, ... and a checksum.
        guard data.count >= 33 + end.count else { return nil }
        let head = [UInt8](data.prefix(24))
        guard Array(head[0..<8]) == signature, Array(head[8..<16]) == [0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52],
              [UInt8](data.suffix(end.count)) == end else { return nil }
        func number(_ from: Int) -> Int { head[from..<(from + 4)].reduce(0) { $0 << 8 | Int($1) } }
        let size = (width: number(16), height: number(20))
        return size.width > 0 && size.height > 0 ? size : nil
    }
}

// MARK: - Vault

public enum YapStickerVaultError: Error, Equatable, Sendable {
    case notPNG
    /// Wider or taller than `YapStickerCanvasSpec.maxSide`, or too many bytes.
    case tooLarge
    case unknownSticker
    case storageUnavailable
}

/// The stickers in the App Group. Each is a PNG and a small record next to it, so the app
/// adding one and the keyboard noting that another was used never write the same file.
public final class YapStickerCutoutVault: @unchecked Sendable {
    public struct Limits: Equatable, Sendable {
        public var count: Int
        public var totalBytes: Int
        public var stickerBytes: Int

        public init(count: Int = 120, totalBytes: Int = 40 * 1024 * 1024, stickerBytes: Int = 2 * 1024 * 1024) {
            self.count = max(1, count)
            self.totalBytes = max(1, totalBytes)
            self.stickerBytes = max(1, min(stickerBytes, totalBytes))
        }
    }

    public static let directoryName = "sticker-cutouts"
    /// A PNG without a record is a sticker being saved until it is this old.
    private static let orphanAge: TimeInterval = 300

    public let directory: URL
    public let limits: Limits
    private let lock = NSLock()

    /// - Parameter containerURL: Yap's folder in the App Group (`YapSharedStore.containerURL`).
    public init(containerURL: URL, limits: Limits = Limits()) {
        self.directory = containerURL.appendingPathComponent(Self.directoryName, isDirectory: true)
        self.limits = limits
    }

    // MARK: Files

    /// The open folder, `nil` when there is none yet. Throws when it is not a real one, or a
    /// folder on the way to it is a link: then the vault reads, writes and deletes nothing.
    private func openFolder() throws -> YapPrivateFolder? {
        do { return try YapPrivateFolder.open(directory) } catch { throw YapStickerVaultError.storageUnavailable }
    }

    /// Where a sticker's PNG is. `nil` for any name that is not a sticker's, such as one
    /// that leads out of the folder, and when the PNG or a folder on the way to it is a link.
    /// That is looked at now and not when the file is opened, so prefer `pngData(for:)`.
    public func fileURL(filename: String) -> URL? {
        guard YapStickerCutout.isValidFilename(filename) else { return nil }
        do { _ = try openFolder()?.file(filename) } catch { return nil }
        return directory.appendingPathComponent(filename, isDirectory: false)
    }

    private static func recordName(_ id: UUID) -> String { "\(id.uuidString).json" }

    // MARK: Reading

    /// The stickers for the drawer, the last used first. None while Privacy Lock is on.
    public func stickers(matching query: String = "", privacyLockEnabled: Bool) -> [YapStickerCutout] {
        guard !privacyLockEnabled else { return [] }
        return lock.withLock { () -> [YapStickerCutout] in
            guard let folder = try? openFolder() else { return [] }
            return records(in: folder)
        }.filter { $0.matches(query) }
    }

    /// The PNG, or `nil` when there is none or Privacy Lock is on.
    public func pngData(for id: UUID, privacyLockEnabled: Bool) -> Data? {
        guard !privacyLockEnabled, let data = try? openFolder()?.read(YapStickerCutout.filename(for: id)),
              YapPNGHeader.size(of: data) != nil else { return nil }
        return data
    }

    private func records(in folder: YapPrivateFolder) -> [YapStickerCutout] {
        ((try? folder.names()) ?? []).compactMap { name -> YapStickerCutout? in
            YapStickerCutout.id(ofFilename: name).flatMap { record($0, in: folder) }
        }.sorted {
            if $0.lastUsedAt != $1.lastUsedAt { return $0.lastUsedAt > $1.lastUsedAt }
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    /// The record of a sticker whose PNG is there, with that PNG's real size.
    private func record(_ id: UUID, in folder: YapPrivateFolder) -> YapStickerCutout? {
        guard let picture = try? folder.file(YapStickerCutout.filename(for: id)), let data = try? folder.read(Self.recordName(id)),
              var sticker = try? JSONDecoder().decode(YapStickerCutout.self, from: data), sticker.id == id else { return nil }
        sticker.byteCount = picture.bytes
        return sticker
    }

    // MARK: Changing

    /// Keeps a cutout. When there is no room, the ones not used for longest go. When they
    /// cannot be deleted either, the new one is not kept.
    @discardableResult
    public func add(
        pngData: Data, caption: String? = nil, tag: String? = nil, now: Date = Date()
    ) throws -> YapStickerCutout {
        guard let size = YapPNGHeader.size(of: pngData) else { throw YapStickerVaultError.notPNG }
        guard max(size.width, size.height) <= YapStickerCanvasSpec.maxSide, pngData.count <= limits.stickerBytes else {
            throw YapStickerVaultError.tooLarge
        }
        let sticker = YapStickerCutout(
            id: UUID(), caption: caption, tag: tag, createdAt: now,
            pixelWidth: size.width, pixelHeight: size.height, byteCount: pngData.count
        )
        return try lock.withLock {
            guard let folder = try? YapPrivateFolder.open(directory, creating: true) else {
                throw YapStickerVaultError.storageUnavailable
            }
            do {
                // The picture first, so a record never points at one that is not there.
                try folder.write(pngData, to: sticker.filename, protection: .untilFirstUnlock)
                try write(sticker, in: folder)
            } catch {
                removeFiles(sticker.id, in: folder)
                throw YapStickerVaultError.storageUnavailable
            }
            guard makeRoom(in: folder, keeping: sticker.id, now: now) else {
                removeFiles(sticker.id, in: folder)
                throw YapStickerVaultError.storageUnavailable
            }
            return sticker
        }
    }

    /// The sticker was put in a message: it goes to the front.
    public func markUsed(_ id: UUID, now: Date = Date()) throws {
        try update(id) { $0.lastUsedAt = max($0.lastUsedAt, now) }
    }

    public func setCaption(_ caption: String?, tag: String?, for id: UUID) throws {
        try update(id) {
            $0.caption = YapStickerCutout.cleaned(caption)
            $0.tag = YapStickerCutout.cleaned(tag)
        }
    }

    /// Returns `false` when a file of it is still there, or there is no telling.
    @discardableResult
    public func delete(_ id: UUID) -> Bool {
        lock.withLock {
            do {
                guard let folder = try openFolder() else { return true }
                removeFiles(id, in: folder)
                return try folder.file(YapStickerCutout.filename(for: id)) == nil && folder.file(Self.recordName(id)) == nil
            } catch {
                return false
            }
        }
    }

    public func deleteAll() throws {
        try lock.withLock {
            do {
                guard let container = try YapPrivateFolder.open(directory.deletingLastPathComponent()),
                      let folder = try container.folder(Self.directoryName) else { return }
                // All that can go goes. When something could not, the folder is not empty.
                for name in try folder.names() { try? folder.remove(name) }
                try container.removeEmptyFolder(Self.directoryName)
            } catch {
                throw YapStickerVaultError.storageUnavailable
            }
        }
    }

    private func write(_ sticker: YapStickerCutout, in folder: YapPrivateFolder) throws {
        try folder.write(JSONEncoder().encode(sticker), to: Self.recordName(sticker.id), protection: .untilFirstUnlock)
    }

    private func update(_ id: UUID, _ change: (inout YapStickerCutout) -> Void) throws {
        try lock.withLock {
            guard let folder = try openFolder(), var sticker = record(id, in: folder) else { throw YapStickerVaultError.unknownSticker }
            change(&sticker)
            do { try write(sticker, in: folder) } catch { throw YapStickerVaultError.storageUnavailable }
        }
    }

    private func removeFiles(_ id: UUID, in folder: YapPrivateFolder) {
        // The record first: a picture without one is not shown.
        try? folder.remove(Self.recordName(id))
        try? folder.remove(YapStickerCutout.filename(for: id))
    }

    /// Brings the vault within its limits, by what is on disk. `false` when that did not work.
    private func makeRoom(in folder: YapPrivateFolder, keeping newest: UUID, now: Date) -> Bool {
        guard let names = try? folder.names() else { return false }
        let all = records(in: folder)
        // Half a sticker, from a save or a delete that was cut short, or one whose record is
        // damaged. It goes when it is old or too big to be a sticker. Until then it takes room.
        let known = Set(all.map(\.id))
        var bytes = 0
        for name in names {
            // The name of a file that is still being written begins with the id as well.
            guard let id = UUID(uuidString: String(name.prefix(36))),
                  !known.contains(id) || ![YapStickerCutout.filename(for: id), Self.recordName(id)].contains(name),
                  let file = try? folder.file(name) else { continue }
            if file.bytes > limits.stickerBytes || now.timeIntervalSince(file.modified) > Self.orphanAge {
                try? folder.remove(name)
            }
            bytes += (try? folder.file(name))?.bytes ?? 0
        }
        var count = 0
        // The new one is counted first, whatever the clock said when the others were used.
        for sticker in all.filter({ $0.id == newest }) + all.filter({ $0.id != newest }) {
            if sticker.id != newest, count >= limits.count || bytes + sticker.byteCount > limits.totalBytes {
                removeFiles(sticker.id, in: folder)
                // Gone, or still taking its room.
                bytes += (try? folder.file(sticker.filename))?.bytes ?? 0
            } else {
                count += 1
                bytes += sticker.byteCount
            }
        }
        return known.contains(newest) && bytes <= limits.totalBytes
    }
}
