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

/// The sealed details of one version of a photo, with the envelope that opens them.
struct MediaSealedVersion: Codable, Equatable, Sendable {
    var envelope: AmbientVaultEnvelope
    /// `MediaSealedDetails`, sealed.
    var details: Data
}

/// The size and hash of a drawn placeholder: how a locked photo's own file is known to be one.
struct MediaPlaceholderMark: Codable, Equatable, Sendable {
    var bytes: Int
    var sha256: Data

    init(_ data: Data) {
        bytes = data.count
        sha256 = Data(SHA256.hash(data: data))
    }

    func matches(_ url: URL) -> Bool {
        guard PhoneSyncFileStamp.of(url)?.size == Int64(bytes), let data = MediaImages.read(url) else { return false }
        return MediaPlaceholderMark(data) == self
    }
}

/// `.<ID>.vault.json`: what opens `.<ID>.yapenc`. Everything readable in it is safe to read.
struct MediaVaultFile: Codable, Equatable, Sendable {
    var version = 1
    var envelope: AmbientVaultEnvelope
    /// `MediaSealedDetails`, sealed.
    var details: Data
    /// What the placeholder is drawn from: colours, and the shape of the picture.
    var palette: [String]
    var shape: CGSize
    var placeholder: MediaPlaceholderMark
    /// What every version of an edited iPhone photo shares, so a new version is locked too.
    var momentId: String?
    /// That something was covered before it was locked. Where is in `details`.
    var isRedacted: Bool
    /// The sealed details of earlier versions that were redacted when they were locked. A new
    /// version arrives while they cannot be read, so they come along sealed, and what they
    /// covered is covered in this one as soon as it is unlocked.
    var earlier: [MediaSealedVersion] = []
    /// The attachment this one was locked in place of, for a lock that was cut short before that
    /// one was removed.
    var replaces: String?

    /// What a newer version has to take over from this one.
    var redactedVersions: [MediaSealedVersion] {
        earlier + (isRedacted ? [MediaSealedVersion(envelope: envelope, details: details)] : [])
    }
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

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Anything at all under the vault file's name counts: in doubt it is locked.
    var isLocked: Bool { Self.exists(vault) }

    /// A redaction, readable or not.
    var hasRecipe: Bool { Self.exists(recipe) }
    var hasOriginal: Bool { Self.exists(original) }

    /// Whether the photo described by `<ID>.json` is locked.
    static func isLocked(sidecar: URL) -> Bool {
        MediaMomentFiles(id: sidecar.deletingPathExtension().lastPathComponent, media: sidecar).isLocked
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

    /// Takes a lock off a picture whose own file holds it again. The vault file goes first: while
    /// it is there the picture's own file counts as a placeholder, and may be drawn over.
    func removeSeal() {
        unlink(vault.path)
        unlink(sealed.path)
    }

    // MARK: What belongs to which photo

    /// The photo a hidden file is kept for: `.<ID>.original`, and a half-written
    /// `..<ID>.original.<x>.tmp`. `viewerOnly` leaves out what the endpoint itself was writing.
    private static func owner(ofHidden name: String, viewerOnly: Bool) -> String? {
        guard name.hasPrefix(".") else { return nil }
        let visible = name.drop { $0 == "." }
        let id = String(visible.prefix(36)), rest = visible.dropFirst(36)
        guard PhoneSyncMedia.canonicalID(id) == id, rest.hasPrefix(".") else { return nil }
        return !viewerOnly || suffixes.contains(where: rest.hasPrefix) ? id : nil
    }

    /// Every photo in `directory` that has something of the viewer's kept beside it.
    static func owners(in directory: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.compactMap { owner(ofHidden: $0, viewerOnly: true) })
    }

    /// Deletes all that is hidden beside photo `id`. `keepingSeal` leaves the sealed copy and its
    /// vault file, which nobody can read, for after the photo itself is gone.
    static func removeHidden(of id: String, in directory: URL, keepingSeal: Bool = false) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where owner(ofHidden: name, viewerOnly: false) == id {
            if keepingSeal, name.hasSuffix(".yapenc") || name.hasSuffix(".vault.json") { continue }
            unlink(directory.appendingPathComponent(name, isDirectory: false).path)
        }
    }

    /// Deletes what is kept beside photos that are gone, wherever a removal was cut short. With
    /// `PhoneSyncMediaFiles.sidecarLock` held: everything here is written with it held.
    static func removeOrphans(in root: URL) {
        guard !TestDataGuard.refusesToTouch(root) else { return }
        for day in PhoneSyncMediaFiles.dayFolders(in: root) {
            let directory = root.appendingPathComponent(day, isDirectory: true)
            for id in owners(in: directory) where !exists(directory.appendingPathComponent("\(id).json")) {
                removeHidden(of: id, in: directory)
                rmdir(directory.path)
            }
        }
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

    // MARK: Look

    /// Keeps what the user chose for the look of a photo, in its sidecar. The photo's own file is
    /// not touched. Nothing for a photo without a look.
    static func setLook(_ item: MediaViewerItem, choice: YapLookChoice?) throws {
        let files = try checked(item)
        try PhoneSyncMediaFiles.withSidecarLock {
            var record = try record(of: files)
            guard let look = record.look, look.choice != choice else { return }
            record.look = look.choosing(choice)
            guard save(record, to: files) else { throw MediaMomentError.writeFailed }
        }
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
        // The words that are covered are not found from now on. What is left of them is indexed again.
        defer { YapGlobalSearchIndex.shared.removeVisualsSync(ids: [files.id]) }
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
                recipe.momentId = PhoneSyncMediaRevisions.moment(of: old)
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
        guard !files.isLocked else {
            if case .photo = item.content {
                _ = PhoneSyncMediaFiles.withSidecarLock {
                    finishLock(of: files.id, in: files.directory, environment: environment)
                }
            }
            return files.id
        }
        guard environment.backend.isAvailable else { throw AmbientVaultError.secureEnclaveUnavailable }
        // Its caption and words are not found once this returns. A picture that could not be locked is
        // indexed again.
        defer { YapGlobalSearchIndex.shared.removeVisualsSync(ids: [files.id]) }
        let recipe = files.loadRecipe()
        guard let shown = MediaImages.read(files.media),
              let original = recipe == nil ? shown : MediaImages.read(files.original)
        else { throw MediaMomentError.unreadable }
        // The colours come from what may be seen of it, and never from what was covered.
        let face = item.isClip ? MediaImages.firstFrame(of: files.media) : MediaImages.decode(shown, maxPixels: 320)
        let palette = MediaLockPlaceholder.palette(of: face)
        let shape = face.map { CGSize(width: $0.width, height: $0.height) } ?? MediaLockPlaceholder.defaultShape
        var details = MediaSealedDetails(
            fileExtension: recipe?.originalExtension ?? files.media.pathExtension, isClip: item.isClip, redaction: recipe)

        switch item.content {
        case .attachment(let attachment):
            details.displayName = attachment.displayName
            let cover = try placeholder(palette: palette, shape: shape, as: "jpg")
            return try replace(
                attachment, with: cover, ext: "jpg", name: item.isClip ? "Locked clip" : "Locked photo"
            ) { files in
                var seal = try makeSeal(
                    of: original, details: details, id: files.id, palette: palette, shape: shape, placeholder: cover,
                    environment: environment)
                seal.vault.replaces = attachment.id
                try install(seal, beside: files)
            }
        case .photo:
            let cover = try placeholder(palette: palette, shape: shape, as: files.media.pathExtension)
            try PhoneSyncMediaFiles.withSidecarLock {
                let old = try record(of: files)
                details.caption = old.caption
                details.ocrText = old.ocrText
                var seal = try makeSeal(
                    of: original, details: details, id: files.id, palette: palette, shape: shape, placeholder: cover,
                    environment: environment)
                seal.vault.momentId = PhoneSyncMediaRevisions.moment(of: old)
                // From here on it is locked, whatever its own file still holds: everything that
                // shows it draws the placeholder, and a lock cut short is finished by the sweep.
                do { try install(seal, beside: files) } catch {
                    files.removeSeal()
                    throw error
                }
                try commit(emptied(old, bytes: cover.count), picture: cover, over: old, files: files) { files.removeSeal() }
                files.removeRedaction()
                withdrawCover(old, environment: environment)
            }
            return files.id
        }
    }

    private static func placeholder(palette: [String], shape: CGSize, as ext: String) throws -> Data {
        guard let drawn = MediaLockPlaceholder.draw(palette: palette, shape: shape),
              let data = MediaImages.encode(drawn, as: ext)?.data
        else { throw MediaMomentError.writeFailed }
        return data
    }

    /// `record` as it is kept beside a placeholder: with nothing of what the picture held.
    private static func emptied(_ record: PhoneSyncMediaRecord, bytes: Int) -> PhoneSyncMediaRecord {
        var next = record
        next.caption = nil
        next.ocrText = nil
        next.bytes = bytes
        next.dayCoverFileName = nil
        return next
    }

    private struct Seal {
        var sealed: Data
        var vault: MediaVaultFile
    }

    /// Seals `original` and `details` under a key of their own, and opens the picture again to be
    /// sure of it. Writes nothing.
    private static func makeSeal(
        of original: Data, details: MediaSealedDetails, id: String, palette: [String], shape: CGSize, placeholder: Data,
        environment: MediaMomentEnvironment
    ) throws -> Seal {
        guard environment.backend.isAvailable else { throw AmbientVaultError.secureEnclaveUnavailable }
        let key = SymmetricKey(size: .bits256)
        let (keyId, publicKey) = try environment.backend.ensurePublicKey()
        let envelope = try AmbientVaultCrypto.wrapDEK(key, for: publicKey, keyId: keyId, sessionId: id)
        let sealed = try AmbientVaultCrypto.sealPayload(original, using: key, sessionId: id, fileName: "media")
        guard try AmbientVaultCrypto.openPayload(sealed, using: key, sessionId: id, fileName: "media") == original else {
            throw MediaMomentError.writeFailed
        }
        return Seal(sealed: sealed, vault: MediaVaultFile(
            envelope: envelope,
            details: try AmbientVaultCrypto.sealPayload(encoded(details), using: key, sessionId: id, fileName: "details"),
            palette: palette, shape: shape, placeholder: MediaPlaceholderMark(placeholder),
            isRedacted: details.redaction != nil))
    }

    /// Writes the sealed copy, reads it back, and only then the vault file that says it is locked.
    private static func install(
        _ seal: Seal, beside files: MediaMomentFiles, write: (Data, URL) -> Bool = { PhoneSyncMediaFiles.write($0, to: $1) }
    ) throws {
        guard write(seal.sealed, files.sealed), PhoneSyncFileStamp.read(files.sealed, limit: .max) == seal.sealed,
              write(try encoded(seal.vault), files.vault), files.loadVault() == seal.vault
        else { throw MediaMomentError.writeFailed }
    }

    /// Finishes a lock that was cut short: the picture's own file becomes the placeholder, and its
    /// words, its original and the day cover made from it go. True when it changed anything. With
    /// the sidecar lock held, so that a lock or an unlock under way is never taken for one.
    private static func finishLock(of id: String, in directory: URL, environment: MediaMomentEnvironment) -> Bool {
        let sidecar = directory.appendingPathComponent("\(id).json", isDirectory: false)
        guard let raw = PhoneSyncMediaFiles.recordAsWritten(at: sidecar), raw.id == id,
              raw.fileName == "\(id).jpg" || raw.fileName == "\(id).png"
        else { return false }
        let files = MediaMomentFiles(id: id, media: directory.appendingPathComponent(raw.fileName, isDirectory: false))
        // Without the sealed copy its own file may be all there is of it.
        guard var vault = files.loadVault(), PhoneSyncFileStamp.of(files.sealed) != nil else { return false }
        let isDrawn = vault.placeholder.matches(files.media)
        guard !isDrawn || raw != emptied(raw, bytes: vault.placeholder.bytes) || files.hasOriginal || files.hasRecipe else {
            return false
        }
        do {
            if !isDrawn {
                let cover = try placeholder(palette: vault.palette, shape: vault.shape, as: files.media.pathExtension)
                if MediaPlaceholderMark(cover) != vault.placeholder {
                    vault.placeholder = MediaPlaceholderMark(cover)
                    guard write(try encoded(vault), to: files.vault) else { return false }
                }
                guard write(cover, to: files.media) else { return false }
            }
        } catch { return false }
        guard save(emptied(raw, bytes: vault.placeholder.bytes), to: files) else { return false }
        files.removeRedaction()
        withdrawCover(raw, environment: environment)
        Log.info("media: finished a lock that was cut short")
        return true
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
        guard var decoded = try? JSONDecoder().decode(MediaSealedDetails.self, from: details) else {
            throw AmbientVaultError.decryptionFailed
        }
        // What was covered in the versions before this one. When that cannot be read, neither is
        // this one shown: it holds what they covered.
        var covered: [CGRect] = []
        for version in vault.earlier {
            let key = try environment.backend.unwrapDEK(
                envelope: version.envelope, reason: reason, allowAuthReuseSeconds: earlierReuseSeconds)
            let opened = try AmbientVaultCrypto.openPayload(
                version.details, using: key, sessionId: version.envelope.sessionId, fileName: "details")
            guard let earlier = try? JSONDecoder().decode(MediaSealedDetails.self, from: opened),
                  let recipe = earlier.redaction
            else { throw AmbientVaultError.decryptionFailed }
            covered += recipe.rects
        }
        if !covered.isEmpty {
            var recipe = decoded.redaction
                ?? MediaRedactionRecipe(rects: [], originalExtension: decoded.fileExtension, momentId: vault.momentId)
            recipe.rects += covered.filter { !recipe.rects.contains($0) }
            decoded.redaction = recipe
            // Its words were sealed as the iPhone sent them, with nobody able to say which to leave out.
            if decoded.ocrText != nil {
                let words = MediaImages.decode(data, maxPixels: MediaImages.fullPixels).flatMap(environment.words)
                decoded.ocrText = MediaRedactionText.stripped(decoded.ocrText, words: words, rects: recipe.rects)
            }
        }
        return UnlockedMediaMoment(itemID: item.id, data: data, details: decoded)
    }

    /// The earlier versions of a photo are opened with the same touch as the photo, where macOS
    /// allows it.
    private static let earlierReuseSeconds: TimeInterval = 10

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

    // MARK: A newer version from the iPhone

    /// How the earlier versions of a photo were protected.
    struct Inherited: Equatable, Sendable {
        /// What was covered in versions that are not locked.
        var rects: [CGRect] = []
        /// The vault file of a locked version, for its colours.
        var vault: MediaVaultFile?
        /// What was covered in versions that are locked, still sealed.
        var sealed: [MediaSealedVersion] = []
    }

    /// A newer version of a protected photo, ready to be kept: protected before any of it is
    /// written where it could be seen.
    struct Arrival: Sendable {
        let inherited: Inherited
        /// What its own file is to hold: the redacted copy, or a placeholder.
        let picture: Data
        let caption: String?
        let ocrText: String?
        fileprivate let hidden: @Sendable (MediaMomentFiles, (Data, URL) -> Bool) throws -> Void

        /// Writes what is kept beside it. Before its sidecar, and with the sidecar lock held.
        func install(beside files: MediaMomentFiles, write: (Data, URL) -> Bool) -> Bool {
            (try? hidden(files, write)) != nil
        }
    }

    /// What protects the versions kept of the photo `moment`, other than `id`. Nil when nothing
    /// does. Throws when one is protected in a way that cannot be read: then nobody can say what
    /// a newer version may show. Whichever iPhone sent them: this only ever hides more.
    static func inherited(moment: String, except id: String, root: URL) throws -> Inherited? {
        var found = Inherited()
        for day in PhoneSyncMediaFiles.dayFolders(in: root).sorted() {
            let directory = root.appendingPathComponent(day, isDirectory: true)
            for other in MediaMomentFiles.owners(in: directory).sorted() where other != id {
                let files = MediaMomentFiles(id: other, media: directory.appendingPathComponent("\(other).jpg"))
                let vault = files.loadVault(), recipe = files.loadRecipe()
                let kept = PhoneSyncMediaFiles.record(inSidecar: "\(other).json", of: directory)
                guard (kept.map(PhoneSyncMediaRevisions.moment(of:)) ?? vault?.momentId ?? recipe?.momentId) == moment else {
                    continue
                }
                if files.isLocked {
                    guard let vault else { throw MediaMomentError.unreadable }
                    found.vault = vault
                    found.sealed += vault.redactedVersions
                }
                if files.hasRecipe {
                    guard let recipe else { throw MediaMomentError.unreadable }
                    found.rects += recipe.rects
                }
            }
        }
        return found == Inherited() ? nil : found
    }

    /// Whether `inherited` is still what protects that photo: it may have been redacted, locked or
    /// unlocked while its newer version was being worked on.
    static func isStill(_ inherited: Inherited?, moment: String, except id: String, root: URL) -> Bool {
        do { return try self.inherited(moment: moment, except: id, root: root) == inherited } catch { return false }
    }

    /// Redacts or locks a newer version of a photo as the earlier ones were, in memory. Throws when
    /// it cannot, and then the newer version must not be kept.
    static func protect(
        _ photo: Data, id: String, fileExtension ext: String, moment: String, caption: String?, ocrText: String?,
        as inherited: Inherited, environment: MediaMomentEnvironment
    ) throws -> Arrival {
        let recipe = inherited.rects.isEmpty
            ? nil : MediaRedactionRecipe(rects: inherited.rects, originalExtension: ext, momentId: moment)
        var read = ocrText
        var flat: CGImage?
        if let recipe {
            guard let image = MediaImages.decode(photo, maxPixels: MediaImages.fullPixels),
                  let covered = MediaRedactionRenderer.flatten(image, rects: recipe.rects)
            else { throw MediaMomentError.unreadable }
            flat = covered
            if read != nil {
                read = PhoneSyncMedia.text(
                    MediaRedactionText.stripped(read, words: environment.words(image), rects: recipe.rects),
                    limit: PhoneSyncMedia.ocrLength)
            }
        }
        guard let vault = inherited.vault else {
            guard let recipe, let flat, let copy = MediaImages.encode(flat, as: ext), copy.ext == ext else {
                throw MediaMomentError.unreadable
            }
            let kept = try encoded(recipe)
            return Arrival(inherited: inherited, picture: copy.data, caption: caption, ocrText: read) { files, write in
                guard write(photo, files.original), write(kept, files.recipe) else { throw MediaMomentError.writeFailed }
            }
        }
        // The colours stay those of the version before: they were chosen from what it still showed.
        let shape = PhoneSyncMedia.pixelSize(of: photo).map { CGSize(width: $0.width, height: $0.height) } ?? vault.shape
        let cover = try placeholder(palette: vault.palette, shape: shape, as: ext)
        var seal = try makeSeal(
            of: photo,
            details: MediaSealedDetails(
                fileExtension: ext, isClip: false, caption: caption, ocrText: read, redaction: recipe),
            id: id, palette: vault.palette, shape: shape, placeholder: cover, environment: environment)
        seal.vault.momentId = moment
        seal.vault.earlier = inherited.sealed
        return Arrival(inherited: inherited, picture: cover, caption: nil, ocrText: nil) { [seal] files, write in
            try install(seal, beside: files, write: write)
        }
    }

    // MARK: After an interruption

    /// Puts right what a crash left in `SyncedMedia`: a lock that was not finished is, and what
    /// was kept beside a photo that is gone goes. Forget and every other removal delete that
    /// themselves (`PhoneSyncMediaFiles.remove`). Returns whether a photo that is shown changed.
    @discardableResult
    static func sweepSyncedMedia(
        root: URL = PhoneSyncMedia.rootDirectory, environment: MediaMomentEnvironment = MediaMomentEnvironment()
    ) -> Bool {
        guard !TestDataGuard.refusesToTouch(root) else { return false }
        return PhoneSyncMediaFiles.withSidecarLock {
            MediaMomentFiles.removeOrphans(in: root)
            var changed = false
            for day in PhoneSyncMediaFiles.dayFolders(in: root) {
                let directory = root.appendingPathComponent(day, isDirectory: true)
                for id in MediaMomentFiles.owners(in: directory) {
                    if finishLock(of: id, in: directory, environment: environment) { changed = true }
                }
            }
            return changed
        }
    }

    /// The same for what was attached on this Mac: one that was sealed under a new name, and not
    /// removed under its old one before Yap stopped, is removed. Returns whether any was.
    static func finishAttachmentLocks(root: URL = AmbientLocalAttachmentStore.rootDirectory) -> Bool {
        guard !TestDataGuard.refusesToTouch(root) else { return false }
        var changed = false
        for record in AmbientLocalAttachmentStore.records(in: root) {
            let files = MediaMomentFiles(id: record.id, media: root.appendingPathComponent("\(record.id).\(record.fileExtension)"))
            guard let old = files.loadVault()?.replaces, old != record.id, PhoneSyncFileStamp.of(files.sealed) != nil else {
                continue
            }
            if AmbientLocalAttachmentStore.remove(id: old, root: root) { changed = true }
        }
        return changed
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
    static let defaultShape = CGSize(width: 4, height: 3)
    private static let defaultPalette = ["#3A3F4B", "#262A33", "#565C6B"]

    /// The placeholder of a locked photo or clip, drawn from what its vault file says. Its own file
    /// is never read for it: a lock that was cut short may have left the picture there.
    static func draw(for files: MediaMomentFiles) -> CGImage? {
        let vault = files.loadVault()
        return draw(palette: vault?.palette ?? defaultPalette, shape: vault?.shape ?? defaultShape)
            ?? draw(palette: defaultPalette, shape: defaultShape)
    }

    static func palette(of image: CGImage?) -> [String] {
        guard let image, let colors = CoverColorPalette.extract(from: image) else { return defaultPalette }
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
