import Foundation
import ImageIO
import UIKit
import YapCore

/// The covers Yap composes on this iPhone for meetings that have no painted one, made
/// once and kept in `Caches/meeting-covers/`.
///
/// Each cover is two files named after its meeting: `<meeting>.jpg`, 1024 pixels square,
/// and `<meeting>.sig`, which says which of the meeting's covers the picture is, names the
/// recipe it was made from (`YapMeetingCoverArt.signature`) and keeps its three colors. A meeting whose signature has changed (it got another
/// mood once its last words were in, or the user asked for a new cover) is composed again
/// over the old file.
///
/// The directory is in Caches: iOS may empty it when space is short, it is never part of
/// a backup, and a cover that is gone is simply made again the next time it is looked at.
/// Yap keeps it under `maxImages` covers and `maxBytes`, and removes a meeting's cover
/// when the meeting is deleted.
///
/// The files themselves, and the rule that a cover whose meeting was deleted while it
/// was being drawn is never written, are `YapMeetingCoverFiles`. This draws the pictures
/// and keeps the decoded ones.
///
/// Nothing that was said is in a cover or in its name: a recipe is shapes and colors.
final class YapMeetingArtworkGenerator: Sendable {
    static let shared = YapMeetingArtworkGenerator()

    static let directoryName = YapMeetingCoverFiles.directoryName
    static let maxImages = YapMeetingCoverFiles.maxImages
    static let maxBytes = YapMeetingCoverFiles.maxBytes

    let files: YapMeetingCoverFiles
    var directory: URL { files.directory }
    private let decoded = DecodedCovers()

    /// The decoded covers: what a view may show without waiting.
    private final class DecodedCovers: @unchecked Sendable {
        private let images: NSCache<NSString, UIImage> = {
            let cache = NSCache<NSString, UIImage>()
            cache.countLimit = 96
            cache.totalCostLimit = 48 * 1024 * 1024
            return cache
        }()

        func image(_ key: String) -> UIImage? {
            images.object(forKey: key as NSString)
        }

        func setImage(_ image: UIImage, _ key: String) {
            let pixels = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
            images.setObject(image, forKey: key as NSString, cost: max(1, pixels * 4))
        }

        func removeImages() {
            images.removeAllObjects()
        }
    }

    init(directory: URL? = nil) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        files = YapMeetingCoverFiles(
            directory: directory ?? caches.appendingPathComponent(Self.directoryName, isDirectory: true)
        )
    }

    // MARK: - Names

    static func fileName(for meetingID: String) -> String {
        YapMeetingCoverFiles.fileName(for: meetingID)
    }

    func coverURL(for meetingID: String) -> URL {
        files.coverURL(for: meetingID)
    }

    // MARK: - Reading

    /// The cover a meeting has on disk.
    struct Stored: Equatable, Sendable {
        /// Which of the meeting's generated covers it is.
        var variant: Int
        /// The recipe it was made from.
        var signature: String
        /// Its own colors.
        var palette: YapVibesPalette

        /// `2:9f3ac01b22d4e611:#1B2A3C:#0A0C12:#D8A24A`.
        var record: String {
            "\(variant):\(signature):\(palette.dominant.hex):\(palette.secondary.hex):\(palette.accent.hex)"
        }

        init(variant: Int, signature: String, palette: YapVibesPalette) {
            self.variant = variant
            self.signature = signature
            self.palette = palette
        }

        init?(record: String) {
            let parts = record.split(separator: ":").map(String.init)
            guard parts.count == 5, let variant = Int(parts[0]), variant >= 0, !parts[1].isEmpty,
                  let dominant = YapVibesRGBColor(hex: parts[2]), let secondary = YapVibesRGBColor(hex: parts[3]),
                  let accent = YapVibesRGBColor(hex: parts[4]) else { return nil }
            self.init(
                variant: variant, signature: parts[1],
                palette: YapVibesPalette(dominant: dominant, secondary: secondary, accent: accent)
            )
        }
    }

    /// The cover on disk for a meeting, or `nil` when it has none. Read from disk once and
    /// remembered.
    func storedCover(for meetingID: String) -> Stored? {
        files.record(for: meetingID).flatMap(Stored.init(record:))
    }

    /// Where the cover for `signature` is, when it has been made.
    func coverURL(for meetingID: String, signature: String) -> URL? {
        storedCover(for: meetingID)?.signature == signature ? coverURL(for: meetingID) : nil
    }

    private static func imageKey(_ url: URL, _ signature: String, _ maxPixel: Int) -> String {
        "\(url.lastPathComponent)|\(signature)|\(maxPixel)"
    }

    /// A cover that is already decoded at this size, without waiting.
    func memoryImage(at url: URL, signature: String, maxPixel: Int) -> UIImage? {
        decoded.image(Self.imageKey(url, signature, maxPixel))
    }

    /// The cover decoded no larger than `maxPixel` on a side: a row's sleeve does not
    /// need a megapixel. `nil` for a cover whose meeting was deleted while it was read:
    /// its picture is not kept in memory either.
    func image(at url: URL, signature: String, maxPixel: Int) async -> UIImage? {
        let key = Self.imageKey(url, signature, maxPixel)
        if let ready = decoded.image(key) { return ready }
        // The file is named after its meeting.
        let name = url.deletingPathExtension().lastPathComponent
        let token = files.token(for: name)
        let files = self.files
        let decoded = self.decoded
        return await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixel),
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let image = UIImage(cgImage: cgImage)
            let kept = files.ifCurrent(token, for: name) {
                decoded.setImage(image, key)
            }
            return kept ? image : nil
        }.value
    }

    // MARK: - Composing

    /// Taken at the moment a cover is decided on, and handed to `cover`: a cover decided
    /// on before its meeting was deleted is not made after it.
    func token(for meetingID: String) -> YapMeetingCoverFiles.Token {
        files.token(for: meetingID)
    }

    /// `false` once the meeting's cover has been removed since `token` was taken.
    func isCurrent(_ token: YapMeetingCoverFiles.Token, for meetingID: String) -> Bool {
        files.isCurrent(token, for: meetingID)
    }

    /// Makes the cover for a meeting if the one on disk is not it, and returns where it
    /// is. `nil` when it could not be drawn or saved, or when the meeting was deleted
    /// meanwhile; the sleeve keeps its gradient.
    ///
    /// - Parameters:
    ///   - token: from `token(for:)`, taken when the cover was decided on.
    ///   - usesGPU: `false` while Yap is not in front.
    func cover(
        for fingerprint: YapMeetingCoverFingerprint,
        variant: Int,
        usesGPU: Bool,
        token: YapMeetingCoverFiles.Token
    ) async -> URL? {
        let meetingID = fingerprint.meetingID
        guard files.isCurrent(token, for: meetingID) else { return nil }
        let signature = YapMeetingCoverArt.signature(for: fingerprint, variant: variant)
        if let ready = coverURL(for: meetingID, signature: signature) { return ready }
        let record = Stored(
            variant: max(0, variant), signature: signature,
            palette: YapMeetingCoverArt.palette(for: fingerprint, variant: variant).vibesPalette
        ).record
        let made = await files.make(meetingID: meetingID, signature: signature, record: record, token: token) {
            // Deleted while this waited its turn.
            guard !Task.isCancelled else { return nil }
            let startedAt = CFAbsoluteTimeGetCurrent()
            let recipe = YapMeetingCoverArt.recipe(for: fingerprint, variant: variant)
            guard let image = YapMeetingCoverRenderer.image(for: recipe, usesGPU: usesGPU),
                  let data = YapMeetingCoverRenderer.jpegData(image) else {
                yapLog(.app, "cover.failed", ["style": recipe.style.rawValue, "gpu": usesGPU])
                return nil
            }
            // Which composition and how long it took. Never whose meeting it is.
            yapLog(.app, "cover.made", [
                "style": recipe.style.rawValue,
                "variant": recipe.variant,
                "bytes": data.count,
                "ms": Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000),
            ])
            // One a Mac had painted under this number is gone.
            YapMacStudio.forgetPainted(meetingID, variant: variant)
            return data
        }
        if made != nil {
            // The picture under this name is another one now.
            decoded.removeImages()
        }
        return made
    }

    /// Keeps a picture that was not composed here under a meeting's cover, as `cover` does.
    func keep(
        for meetingID: String, signature: String, variant: Int, palette: YapVibesPalette,
        token: YapMeetingCoverFiles.Token, picture: @escaping @Sendable () async -> Data?
    ) async -> URL? {
        let record = Stored(variant: max(0, variant), signature: signature, palette: palette).record
        let made = await files.make(meetingID: meetingID, signature: signature, record: record, token: token, draw: picture)
        if made != nil { decoded.removeImages() }
        return made
    }

    // MARK: - Kept

    /// The covers that are never removed to make room, the most wanted first: the ones
    /// composed unasked. Without this, a cover composed for a meeting could be pushed
    /// out by the next one, found missing, and composed again.
    func keep(_ meetingIDs: [String]) {
        files.keep(meetingIDs)
    }

    /// The same for the covers of days.
    func keep(days ids: [String]) {
        files.keep(days: ids)
    }

    // MARK: - Removing

    /// The meeting was deleted: its cover goes with it, now. One that is being drawn for
    /// it, or read into memory, is not kept when it is done.
    func remove(meetingID: String) {
        files.remove(meetingID: meetingID)
        decoded.removeImages()
    }

    /// Every cover, now. None that was asked for before this is kept when it is done.
    func removeAll() {
        files.removeAll()
        decoded.removeImages()
    }

    /// How many covers are on disk.
    func count() -> Int {
        files.count()
    }
}
