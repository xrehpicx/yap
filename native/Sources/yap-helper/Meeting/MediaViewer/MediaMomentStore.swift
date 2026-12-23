import CoreGraphics
import CryptoKit
import Foundation
import LocalAuthentication

// MARK: - Redacting and locking one photo or clip, on disk

/// Something to tell the user when a photo could not be redacted, locked or unlocked. Holds no
/// name, path or text of theirs.
enum MediaMomentError: LocalizedError, Equatable {
    case gone
    case unreadable
    case locked
    case notAPicture
    case writeFailed
    /// A test that named no folder of its own asked to change a real one.
    case refused

    var errorDescription: String? {
        switch self {
        case .gone: return "This picture isn’t on this Mac any more."
        case .unreadable: return "Yap couldn’t read this file."
        case .locked: return "Unlock this first."
        case .notAPicture: return "Only pictures can be redacted."
        case .writeFailed, .refused: return "Yap couldn’t save the change. Nothing was altered."
        }
    }
}

/// What a lock takes away with the picture itself: sealed under the same key.
struct MediaSealedDetails: Codable, Equatable, Sendable {
    /// The extension the picture or clip had.
    var fileExtension: String
    var isClip: Bool
    var caption: String?
    var ocrText: String?
    var displayName: String?
    var redaction: MediaRedactionRecipe?
}

/// `.<ID>.vault.json`: what opens `.<ID>.yapenc`. Everything readable in it is safe to read.
struct MediaVaultFile: Codable, Equatable, Sendable {
    var version = 1
    var envelope: AmbientVaultEnvelope
    /// `MediaSealedDetails`, sealed.
    var details: Data
    /// The colours of the placeholder.
    var palette: [String]
    /// What every version of an edited iPhone photo shares, so a new version is locked too.
    var momentId: String?
}

/// A locked photo or clip open in memory for one look. Dropping it is all it takes to lock it
/// again: nothing of it was written anywhere.
final class UnlockedMediaMoment: @unchecked Sendable {
    let itemID: String
    /// The untouched original.
    let data: Data
    let details: MediaSealedDetails

    init(itemID: String, data: Data, details: MediaSealedDetails) {
        self.itemID = itemID
        self.data = data
        self.details = details
    }

    /// The picture as it may be shown, copied and shared: what was redacted stays covered.
    func picture(maxPixels: Int) -> CGImage? {
        guard !details.isClip, let image = MediaImages.decode(data, maxPixels: maxPixels) else { return nil }
        guard let recipe = details.redaction else { return image }
        return MediaRedactionRenderer.flatten(image, rects: recipe.rects)
    }
}

/// The files beside a photo or clip that the viewer keeps. They are hidden, named for the same
/// UUID, and hold:
///
/// - `.<ID>.original`: a redacted picture as it was. The picture's own file is the redacted
///   copy, so the timeline, Quick Look, Finder and everything else that opens it shows, copies
///   and shares nothing that was covered.
/// - `.<ID>.redaction.json`: what was covered (`MediaRedactionRecipe`).
/// - `.<ID>.yapenc` and `.<ID>.vault.json`: a locked picture or clip, sealed with the Ambient
///   Vault's key. Its own file is then a drawn placeholder.
struct MediaMomentFiles: Equatable, Sendable {
    let id: String
    let directory: URL
    let media: URL

    init(id: String, media: URL) {
        self.id = id
        self.media = media
        directory = media.deletingLastPathComponent()
    }

    init(_ item: MediaViewerItem) {
        switch item.content {
        case .photo(let photo): self.init(id: photo.id, media: photo.imageURL)
        case .attachment(let attachment): self.init(id: attachment.id, media: attachment.fileURL)
        }
    }

    static let suffixes = [".original", ".redaction.json", ".yapenc", ".vault.json"]
    private func beside(_ suffix: String) -> URL { directory.appendingPathComponent(".\(id)\(suffix)", isDirectory: false) }
    var original: URL { beside(".original") }
    var recipe: URL { beside(".redaction.json") }
    var sealed: URL { beside(".yapenc") }
    var vault: URL { beside(".vault.json") }
    var sidecar: URL { directory.appendingPathComponent("\(id).json", isDirectory: false) }

    /// Anything at all under the vault file's name counts: in doubt it is locked.
    var isLocked: Bool {
        var info = stat()
        return lstat(vault.path, &info) == 0
    }

    func loadRecipe() -> MediaRedactionRecipe? {
        PhoneSyncFileStamp.read(recipe, limit: 256 * 1024)
            .flatMap { try? JSONDecoder().decode(MediaRedactionRecipe.self, from: $0) }
    }

    func loadVault() -> MediaVaultFile? {
        PhoneSyncFileStamp.read(vault, limit: 1024 * 1024)
            .flatMap { try? JSONDecoder().decode(MediaVaultFile.self, from: $0) }
    }

    func removeRedaction() {
        unlink(original.path)
        unlink(recipe.path)
    }

    func removeSeal() {
        // The sealed picture first: without it the vault file opens nothing, and still says locked.
        unlink(sealed.path)
        unlink(vault.path)
    }
}

/// What the store asks of this Mac. Tests bring their own.
struct MediaMomentEnvironment: Sendable {
    var backend: AmbientVaultKeyBackend = SecureEnclaveVaultBackend.shared
    var homeCovers: URL = PhoneSyncVibes.coversDirectory("home")
    var words: @Sendable (CGImage) -> [MediaRecognizedWord]? = { MediaVision.words(in: $0) }
}

/// Changes the files of one photo or clip. Each call is whole or not at all. Off the main thread.
///
/// A photo from an iPhone keeps its identifier. An attachment of this Mac is kept again under a
/// new one, as an edited iPhone photo is, so nothing that drew the old one goes on drawing it.
enum MediaMomentStore {
    private static func write(_ data: Data, to url: URL) -> Bool { PhoneSyncMediaFiles.write(data, to: url) }

    private static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private static func checked(_ item: MediaViewerItem) throws -> MediaMomentFiles {
        let files = MediaMomentFiles(item)
        guard !TestDataGuard.refusesToTouch(files.directory) else { throw MediaMomentError.refused }
        guard PhoneSyncFileStamp.of(files.media) != nil else { throw MediaMomentError.gone }
        return files
    }

    private static func target(of attachment: AmbientLocalAttachment) -> AmbientLocalAttachment.Target {
        if let meeting = attachment.meetingId {
            return .meeting(id: meeting, timestampSeconds: attachment.timestampSeconds ?? 0)
        }
        return .ambient(sessionId: attachment.sessionId)
    }

    /// Keeps `data` in place of `attachment`, with what `extras` writes beside it, and removes the
    /// old one. Until it is whole the old one stays. Returns the new one's identifier.
    private static func replace(
        _ attachment: AmbientLocalAttachment, with data: Data, ext: String, name: String,
        extras: (MediaMomentFiles) throws -> Void
    ) throws -> String {
        let root = attachment.fileURL.deletingLastPathComponent()
        let kept = try AmbientLocalAttachmentStore.ingest(
            data: data, fileExtension: ext, as: attachment.source, target: target(of: attachment),
            capturedAt: attachment.capturedAt, displayName: name, root: root, limit: .max)
        do {
            try extras(MediaMomentFiles(id: kept.id, media: kept.fileURL))
        } catch {
            AmbientLocalAttachmentStore.remove(id: kept.id, root: root)
            throw error
        }
        AmbientLocalAttachmentStore.remove(id: attachment.id, root: root)
        return kept.id
    }

    /// Removes the day cover painted from a photo: it shows what the photo showed.
    private static func withdrawCover(_ record: PhoneSyncMediaRecord, environment: MediaMomentEnvironment) {
        guard let cover = record.dayCoverFileName, !TestDataGuard.refusesToTouch(environment.homeCovers) else { return }
        var media = PhoneSyncMediaEnvironment()
        media.homeCovers = environment.homeCovers
        PhoneSyncMediaDayCover.withdraw(fileName: cover, dayKey: record.dateKey, environment: media)
    }

    private static func save(_ record: PhoneSyncMediaRecord, to files: MediaMomentFiles) -> Bool {
        PhoneSyncMediaFiles.encoded(record).map { write($0, to: files.sidecar) } ?? false
    }

    /// Changes a photo's sidecar and then its picture. When either cannot be written both are put
    /// back and `undo` runs.
    private static func commit(
        _ next: PhoneSyncMediaRecord, picture: Data, over old: PhoneSyncMediaRecord, files: MediaMomentFiles,
        undo: () -> Void
    ) throws {
        guard let before = MediaImages.read(files.media) else { undo(); throw MediaMomentError.unreadable }
        guard save(next, to: files), write(picture, to: files.media) else {
            _ = save(old, to: files)
            _ = write(before, to: files.media)
            undo()
            throw MediaMomentError.writeFailed
        }
    }

    private static func record(of files: MediaMomentFiles) throws -> PhoneSyncMediaRecord {
        guard let record = PhoneSyncMediaFiles.record(inSidecar: "\(files.id).json", of: files.directory) else {
            throw MediaMomentError.gone
        }
        return record
    }

    // MARK: Redaction

    /// Covers `rects` of a picture for good in every copy of it, and takes the covered words out
    /// of what is kept as read in it. No rectangles puts the original back. Returns the
    /// identifier it is kept under now.
    @discardableResult
    static func redact(
        _ item: MediaViewerItem, rects: [CGRect], environment: MediaMomentEnvironment = MediaMomentEnvironment()
    ) throws -> String {
        guard !item.isClip else { throw MediaMomentError.notAPicture }
        let files = try checked(item)
        guard !files.isLocked else { throw MediaMomentError.locked }
        let earlier = files.loadRecipe()
        guard let original = MediaImages.read(earlier == nil ? files.media : files.original),
              let image = MediaImages.decode(original, maxPixels: MediaImages.fullPixels)
        else { throw MediaMomentError.unreadable }
        let rects = rects.map(MediaRedactionGeometry.clamped).filter { $0.width > 0 && $0.height > 0 }
        let ext = earlier?.originalExtension ?? files.media.pathExtension

        if rects.isEmpty {
            guard earlier != nil else { return files.id }
            switch item.content {
            case .attachment(let attachment):
                return try replace(attachment, with: original, ext: ext, name: attachment.displayName) { _ in }
            case .photo:
                // Read again rather than remembered: nothing that was covered was written down.
                let read = environment.words(image).flatMap(MediaRedactionText.text)
                try PhoneSyncMediaFiles.withSidecarLock {
                    let old = try record(of: files)
                    var next = old
                    next.ocrText = PhoneSyncMedia.text(read, limit: PhoneSyncMedia.ocrLength)
                    next.bytes = original.count
                    try commit(next, picture: original, over: old, files: files) {}
                    files.removeRedaction()
                }
                return files.id
            }
        }

        guard let flat = MediaRedactionRenderer.flatten(image, rects: rects),
              let copy = MediaImages.encode(flat, as: files.media.pathExtension)
        else { throw MediaMomentError.unreadable }
        var recipe = MediaRedactionRecipe(rects: rects, originalExtension: ext)
        switch item.content {
        case .attachment(let attachment):
            return try replace(attachment, with: copy.data, ext: copy.ext, name: attachment.displayName) { new in
                guard write(original, to: new.original), write(try encoded(recipe), to: new.recipe) else {
                    throw MediaMomentError.writeFailed
                }
            }
        case .photo:
            let words = environment.words(image)
            try PhoneSyncMediaFiles.withSidecarLock {
                let old = try record(of: files)
                recipe.momentId = old.momentId ?? old.id
                // Changing a redaction starts from all this Mac can read, or a word that is no
                // longer covered would never come back.
                let base = earlier == nil ? old.ocrText : words.flatMap(MediaRedactionText.text)
                var next = old
                next.ocrText = PhoneSyncMedia.text(
                    MediaRedactionText.stripped(base, words: words, rects: rects), limit: PhoneSyncMedia.ocrLength)
                next.bytes = copy.data.count
                next.dayCoverFileName = nil
                let putBack = {
                    guard let earlier else { return files.removeRedaction() }
                    _ = (try? encoded(earlier)).map { write($0, to: files.recipe) }
                }
                guard earlier != nil || write(original, to: files.original), write(try encoded(recipe), to: files.recipe)
                else {
                    putBack()
                    throw MediaMomentError.writeFailed
                }
                try commit(next, picture: copy.data, over: old, files: files, undo: putBack)
                withdrawCover(old, environment: environment)
            }
            return files.id
        }
    }

    // MARK: Lock

    /// Seals one photo or clip with the Ambient Vault's key, which asks for nothing, and leaves a
    /// drawn placeholder where it was. Its caption, its words, its redaction and the original of
    /// it are sealed too. Nothing readable is removed before the sealed copy has been read back
    /// and opened. Returns the identifier it is kept under now.
    @discardableResult
    static func lock(
        _ item: MediaViewerItem, environment: MediaMomentEnvironment = MediaMomentEnvironment()
    ) throws -> String {
        let files = try checked(item)
        guard !files.isLocked else { return files.id }
        guard environment.backend.isAvailable else { throw AmbientVaultError.secureEnclaveUnavailable }
        let recipe = files.loadRecipe()
        guard let shown = MediaImages.read(files.media),
              let original = recipe == nil ? shown : MediaImages.read(files.original)
        else { throw MediaMomentError.unreadable }
        // The colours come from what may be seen of it, and never from what was covered.
        let face = item.isClip ? MediaImages.firstFrame(of: files.media) : MediaImages.decode(shown, maxPixels: 320)
        let palette = MediaLockPlaceholder.palette(of: face)
        let shape = face.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: 4, height: 3)
        var details = MediaSealedDetails(
            fileExtension: recipe?.originalExtension ?? files.media.pathExtension, isClip: item.isClip, redaction: recipe)

        func placeholder(_ ext: String) throws -> Data {
            guard let drawn = MediaLockPlaceholder.draw(palette: palette, shape: shape),
                  let data = MediaImages.encode(drawn, as: ext)?.data
            else { throw MediaMomentError.writeFailed }
            return data
        }
        func seal(into files: MediaMomentFiles, momentId: String?) throws {
            let key = SymmetricKey(size: .bits256)
            let (keyId, publicKey) = try environment.backend.ensurePublicKey()
            let envelope = try AmbientVaultCrypto.wrapDEK(key, for: publicKey, keyId: keyId, sessionId: files.id)
            let sealed = try AmbientVaultCrypto.sealPayload(original, using: key, sessionId: files.id, fileName: "media")
            let vault = MediaVaultFile(
                envelope: envelope,
                details: try AmbientVaultCrypto.sealPayload(
                    encoded(details), using: key, sessionId: files.id, fileName: "details"),
                palette: palette, momentId: momentId)
            guard write(sealed, to: files.sealed),
                  let back = PhoneSyncFileStamp.read(files.sealed, limit: .max),
                  try AmbientVaultCrypto.openPayload(back, using: key, sessionId: files.id, fileName: "media") == original,
                  write(try encoded(vault), to: files.vault), files.loadVault() == vault
            else { throw MediaMomentError.writeFailed }
        }

        switch item.content {
        case .attachment(let attachment):
            details.displayName = attachment.displayName
            return try replace(
                attachment, with: placeholder("jpg"), ext: "jpg", name: item.isClip ? "Locked clip" : "Locked photo"
            ) { try seal(into: $0, momentId: nil) }
        case .photo:
            let cover = try placeholder(files.media.pathExtension)
            try PhoneSyncMediaFiles.withSidecarLock {
                let old = try record(of: files)
                details.caption = old.caption
                details.ocrText = old.ocrText
                do { try seal(into: files, momentId: old.momentId ?? old.id) } catch {
                    files.removeSeal()
                    throw error
                }
                var next = old
                next.caption = nil
                next.ocrText = nil
                next.bytes = cover.count
                next.dayCoverFileName = nil
                try commit(next, picture: cover, over: old, files: files) { files.removeSeal() }
                files.removeRedaction()
                withdrawCover(old, environment: environment)
            }
            return files.id
        }
    }

    /// Opens a locked photo or clip in memory for one look. Asks for Touch ID every time.
    static func unlock(
        _ item: MediaViewerItem, reason: String, environment: MediaMomentEnvironment = MediaMomentEnvironment()
    ) throws -> UnlockedMediaMoment {
        let files = MediaMomentFiles(item)
        guard let vault = files.loadVault(), let sealed = PhoneSyncFileStamp.read(files.sealed, limit: .max) else {
            throw AmbientVaultError.corruptedEnvelope
        }
        guard vault.envelope.sessionId == files.id else { throw AmbientVaultError.corruptedEnvelope }
        let key = try environment.backend.unwrapDEK(envelope: vault.envelope, reason: reason, allowAuthReuseSeconds: 0)
        let data = try AmbientVaultCrypto.openPayload(sealed, using: key, sessionId: files.id, fileName: "media")
        let details = try AmbientVaultCrypto.openPayload(
            vault.details, using: key, sessionId: files.id, fileName: "details")
        guard let decoded = try? JSONDecoder().decode(MediaSealedDetails.self, from: details) else {
            throw AmbientVaultError.decryptionFailed
        }
        return UnlockedMediaMoment(itemID: item.id, data: data, details: decoded)
    }

    /// Puts an unlocked photo or clip back as it was before it was locked, still redacted if it
    /// was. The sealed copy goes last. Returns the identifier it is kept under now.
    @discardableResult
    static func removeLock(
        _ item: MediaViewerItem, unlocked: UnlockedMediaMoment
    ) throws -> String {
        let files = try checked(item)
        guard files.isLocked, unlocked.itemID == item.id else { throw MediaMomentError.locked }
        let details = unlocked.details
        var shown = (data: unlocked.data, ext: details.fileExtension)
        if details.redaction != nil {
            // A JPEG stays one; anything else that was redacted is a PNG.
            let keeps = { if case .photo = item.content { return files.media.pathExtension } else { return details.fileExtension } }()
            guard let flat = unlocked.picture(maxPixels: MediaImages.fullPixels),
                  let copy = MediaImages.encode(flat, as: keeps)
            else { throw MediaMomentError.unreadable }
            shown = copy
        }
        func keepRedaction(_ files: MediaMomentFiles) throws {
            guard let recipe = details.redaction else { return }
            guard write(unlocked.data, to: files.original), write(try encoded(recipe), to: files.recipe) else {
                throw MediaMomentError.writeFailed
            }
        }
        switch item.content {
        case .attachment(let attachment):
            return try replace(
                attachment, with: shown.data, ext: shown.ext, name: details.displayName ?? "", extras: keepRedaction)
        case .photo:
            try PhoneSyncMediaFiles.withSidecarLock {
                let old = try record(of: files)
                do { try keepRedaction(files) } catch {
                    files.removeRedaction()
                    throw error
                }
                var next = old
                next.caption = details.caption
                next.ocrText = details.ocrText
                next.bytes = shown.data.count
                try commit(next, picture: shown.data, over: old, files: files) { files.removeRedaction() }
                files.removeSeal()
            }
            return files.id
        }
    }

    // MARK: After Forget, and after an edit on the iPhone

    /// Deals with what the viewer kept beside photos that are gone (`SyncedMedia`): forgotten,
    /// taken back, or replaced by a newer version from the iPhone. The newer version of a
    /// redacted or locked photo is redacted or locked in the same way, for it arrives whole; the
    /// leftovers of any other are deleted. Returns whether any photo that is shown changed.
    @discardableResult
    static func sweepSyncedMedia(
        root: URL = PhoneSyncMedia.rootDirectory, environment: MediaMomentEnvironment = MediaMomentEnvironment()
    ) -> Bool {
        guard !TestDataGuard.refusesToTouch(root) else { return false }
        var changed = false
        var kept: [String: AmbientSyncedPhoto]?
        for day in PhoneSyncMediaFiles.dayFolders(in: root) {
            let directory = root.appendingPathComponent(day, isDirectory: true)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            var orphans = Set<String>()
            for name in names where name.hasPrefix(".") {
                guard let suffix = MediaMomentFiles.suffixes.first(where: name.hasSuffix) else { continue }
                let id = String(name.dropFirst().dropLast(suffix.count))
                if PhoneSyncMedia.canonicalID(id) == id, !names.contains("\(id).json") { orphans.insert(id) }
            }
            for id in orphans.sorted() {
                let files = MediaMomentFiles(id: id, media: directory.appendingPathComponent("\(id).jpg"))
                // Looked at again: it may have been read halfway through a save.
                guard PhoneSyncFileStamp.of(files.sidecar) == nil else { continue }
                let recipe = files.loadRecipe(), vault = files.loadVault()
                if let moment = vault?.momentId ?? recipe?.momentId {
                    if kept == nil { kept = newestByMoment(root: root) }
                    if let successor = kept?[moment] {
                        let item = MediaViewerItem(successor)
                        do {
                            if vault != nil { try lock(item, environment: environment) } else if let recipe {
                                try redact(item, rects: recipe.rects, environment: environment)
                            }
                            changed = true
                            // Agents may have been told of it whole.
                            if let session = successor.sessionId {
                                AmbientAgentContextBridge.clear(ifTellingOfPhotosOf: session)
                            }
                        } catch {
                            // Left where it is, so that the next sweep tries again.
                            Log.info("media: a newer version could not be protected (code=\(AmbientVault.failureCode(error)))")
                            continue
                        }
                    }
                }
                files.removeRedaction()
                files.removeSeal()
                rmdir(directory.path)
            }
        }
        return changed
    }

    private static func newestByMoment(root: URL) -> [String: AmbientSyncedPhoto] {
        var photos: [String: AmbientSyncedPhoto] = [:]
        for (record, directory) in AmbientTimelineStore.newestSyncedRecords(root: root) {
            if let photo = AmbientTimelineStore.syncedPhoto(record, in: directory) { photos[record.momentId ?? record.id] = photo }
        }
        return photos
    }
}

extension Notification.Name {
    /// A photo changed on disk behind the lists that show it: they are read again.
    static let yapMediaMomentsChanged = Notification.Name("yapMediaMomentsChanged")
}

// MARK: - The placeholder, and what a lock is called

/// What stands in for a locked photo or clip everywhere: its three main colours running into each
/// other, and a lock. Drawn from the colours alone. There is no picture in it, blurred or not.
enum MediaLockPlaceholder {
    static let longestSide: CGFloat = 960

    static func palette(of image: CGImage?) -> [String] {
        guard let image, let colors = CoverColorPalette.extract(from: image) else { return ["#3A3F4B", "#262A33", "#565C6B"] }
        return [colors.dominant, colors.secondary, colors.accent].map(\.hex)
    }

    static func draw(palette: [String], shape: CGSize) -> CGImage? {
        guard shape.width > 0, shape.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let scale = longestSide / max(shape.width, shape.height)
        let size = CGSize(width: max(64, shape.width * scale).rounded(), height: max(64, shape.height * scale).rounded())
        guard let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let colors = palette.compactMap(CoverColorPalette.RGBColor.init(hex:)).map {
            // Deep enough for the white lock to show on any of them.
            $0.blended(with: CoverColorPalette.darkCanvasReference, fraction: 0.35)
        }.map { CGColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1) }
        guard colors.count >= 2, let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) else {
            return nil
        }
        context.drawLinearGradient(
            gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

        let unit = min(size.width, size.height) * 0.16
        let body = CGRect(x: size.width / 2 - unit / 2, y: size.height / 2 - unit * 0.55, width: unit, height: unit * 0.76)
        context.setFillColor(CGColor(gray: 1, alpha: 0.92))
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.92))
        context.addPath(CGPath(roundedRect: body, cornerWidth: unit * 0.14, cornerHeight: unit * 0.14, transform: nil))
        context.fillPath()
        context.setLineWidth(unit * 0.12)
        let radius = unit * 0.29
        context.move(to: CGPoint(x: body.midX - radius, y: body.maxY - 1))
        context.addLine(to: CGPoint(x: body.midX - radius, y: body.maxY + unit * 0.14))
        context.addArc(
            center: CGPoint(x: body.midX, y: body.maxY + unit * 0.14), radius: radius, startAngle: .pi, endAngle: 0,
            clockwise: true)
        context.addLine(to: CGPoint(x: body.midX + radius, y: body.maxY - 1))
        context.strokePath()
        return context.makeImage()
    }
}

/// The words for a lock: what really opens it on this Mac.
enum MediaLockCopy {
    enum Key: Equatable {
        case touchID
        /// The key is in the Secure Enclave, and this Mac's password opens it.
        case password
        /// This Mac has no Secure Enclave: nothing can be locked.
        case none
    }

    static func currentKey() -> Key {
        guard AmbientVault.isHardwareAvailable else { return .none }
        let context = LAContext()
        let canTouch = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return canTouch && context.biometryType == .touchID ? .touchID : .password
    }

    static func status(_ key: Key) -> String {
        switch key {
        case .touchID: return "Locked with Touch ID"
        case .password: return "Locked with this Mac’s password"
        case .none: return "Locked with another key"
        }
    }

    static func detail(_ key: Key) -> String {
        switch key {
        case .touchID, .password: return "Encrypted with a key in this Mac’s Secure Enclave."
        case .none: return "This Mac has no Secure Enclave to open it with."
        }
    }

    static func lockHelp(_ key: Key) -> String {
        switch key {
        case .touchID: return "Lock with Touch ID"
        case .password: return "Lock with this Mac’s password"
        case .none: return "This Mac has no Secure Enclave, so nothing can be locked"
        }
    }

    static func unlockTitle(_ key: Key) -> String { key == .touchID ? "Unlock with Touch ID" : "Unlock…" }
}
