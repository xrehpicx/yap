import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif

// The vault: moments locked one by one, and the photos from before their redaction.
//
// Locking a moment takes everything of it out of the reach of whatever else reads the store:
//
//   Photo, clip   moved to `<uuid>.sealed`, a name nothing but this file opens, under complete
//                 data protection: the iPhone cannot read them itself while it is locked
//   Words         the caption and the text in the photo leave the record, and with it Catch-Up,
//                 search, widgets and Yap Keyboard. They are kept encrypted, under a key in the
//                 Keychain
//   Record        gets a new `imageFilename` that names no file. A view that draws the photo by
//                 its name finds none and shows the moment's colours, and a decoded picture kept
//                 under the old name is never asked for again
//   Mac           is not sent it (`goesToMac`), and is asked to drop what it has
//
// The record is what counts. It is written once everything is in the vault, in one step, and names
// in that same step what is still to be done (`YapVisualUnfinished`): the files that are to go and
// the copies a Mac may have. Yap can be ended anywhere in this. Before the record nothing has
// changed, and after it the rest is done when Yap next runs (`finishProtectingVisualMoments`).
//
// Opening one takes Face ID or the passcode. The app asks (`YapMomentAuthenticator`) and the
// answer is a grant in `YapMomentAccess`, without which nothing here gives anything back.
//
// It is a lock on this iPhone and is called that: "Locked with Face ID". The photo itself is
// protected by iOS's data protection and not by a cipher of Yap's own.

/// What is left to do once a moment's record says that it is locked, or covered. Written with that
/// record and taken out of it when it is done.
public struct YapVisualUnfinished: Codable, Equatable, Sendable {
    /// The files from before, which show the photo to whoever opens them.
    public var files: [String]
    /// The ids a Mac may have it under, and the Macs that may.
    public var ids: [UUID]
    public var macs: [UUID]

    public init(files: [String], ids: [UUID] = [], macs: [UUID] = []) {
        self.files = files
        self.ids = ids
        self.macs = macs
    }
}

/// What a moment has in the vault.
public struct YapVisualProtection: Codable, Equatable, Sendable {
    public var isLocked: Bool
    public var lockedAt: Date?
    /// The photo or poster of a locked moment.
    public var photo: String?
    /// The other picture of its page.
    public var other: String?
    public var clip: String?
    /// The caption and text of a locked moment, encrypted.
    public var words: String?
    /// The photo from before the blocks, and the other picture of its page. There whether or
    /// not the moment is locked.
    public var original: String?
    public var originalOther: String?
    /// What is still to be done about how it was before. `nil` once it is.
    public var unfinished: YapVisualUnfinished?

    public init(isLocked: Bool = false, lockedAt: Date? = nil) {
        self.isLocked = isLocked
        self.lockedAt = lockedAt
    }

    private enum CodingKeys: String, CodingKey {
        case isLocked, lockedAt, photo, other, clip, words, original, originalOther, unfinished
    }

    /// Without a word on whether it is locked, it is.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isLocked = (try? c.decodeIfPresent(Bool.self, forKey: .isLocked)) ?? true
        lockedAt = try? c.decodeIfPresent(Date.self, forKey: .lockedAt)
        func name(_ key: CodingKeys) -> String? {
            c.yapString(key).flatMap { Self.isValidFilename($0) ? $0 : nil }
        }
        photo = name(.photo)
        other = name(.other)
        clip = name(.clip)
        words = name(.words)
        original = name(.original)
        originalOther = name(.originalOther)
        unfinished = try? c.decodeIfPresent(YapVisualUnfinished.self, forKey: .unfinished)
    }

    public var filenames: [String] {
        [photo, other, clip, words, original, originalOther].compactMap { $0 }
    }

    public static func newFilename() -> String {
        "\(UUID().uuidString.lowercased()).sealed"
    }

    /// A UUID and `.sealed`, nothing else: no slash, no dot-dot.
    public static func isValidFilename(_ filename: String) -> Bool {
        guard filename.hasSuffix(".sealed"), filename.utf8.count == 43 else { return false }
        return UUID(uuidString: String(filename.dropLast(7))) != nil
    }
}

/// The words of a locked moment.
public struct YapSealedWords: Codable, Equatable, Sendable {
    public var caption: String?
    public var ocrText: String?
    public var subject: YapVisualSubject?
    public var context: YapSnapContext?

    public init(
        caption: String? = nil, ocrText: String? = nil, subject: YapVisualSubject? = nil, context: YapSnapContext? = nil
    ) {
        self.caption = caption
        self.ocrText = ocrText
        self.subject = subject
        self.context = context
    }

    /// One that cannot be read does not cost the others.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        caption = try c.decodeIfPresent(String.self, forKey: .caption)
        ocrText = try c.decodeIfPresent(String.self, forKey: .ocrText)
        subject = try? c.decodeIfPresent(YapVisualSubject.self, forKey: .subject)
        context = try? c.decodeIfPresent(YapSnapContext.self, forKey: .context)
    }
}

// MARK: - Access

/// Which locked moments are open right now.
///
/// A grant is for one moment, is given after Face ID or the passcode, and is gone as soon as
/// the moment is closed, locked again, Yap leaves the screen or Privacy Lock comes on. What was
/// decoded, copied or being played under it goes with it: every way of ending one returns the
/// moments to let go of.
public struct YapMomentAccess: Equatable, Sendable {
    public private(set) var open: Set<UUID> = []

    public init() {}

    /// Only after the user has been recognized.
    public mutating func grant(_ id: UUID) {
        open.insert(id)
    }

    /// Whether the content of `moment` may be shown: it is not locked, or it is open.
    public func allows(_ moment: YapVisualMoment) -> Bool {
        !moment.isLocked || open.contains(moment.id)
    }

    /// Whether the photo blocks are placed on may be shown. Of a photo that has blocks that is the
    /// one from before them, and takes a grant of its own, whether or not the moment is locked.
    ///
    /// Asked again once the photo has been decoded: Yap may have left the screen meanwhile, and
    /// the grant with it.
    public func allowsOriginal(of moment: YapVisualMoment) -> Bool {
        moment.isRedacted ? open.contains(moment.id) : allows(moment)
    }

    @discardableResult
    public mutating func close(_ id: UUID) -> Set<UUID> {
        open.remove(id).map { [$0] } ?? []
    }

    @discardableResult
    public mutating func closeAll() -> Set<UUID> {
        defer { open = [] }
        return open
    }
}

// MARK: - Key

/// Where the key to the words is kept.
public protocol YapMomentKeyStoring {
    /// The key, made if there is none yet and `creating` is on. `nil` when it cannot be read or
    /// kept: a moment is then not locked at all, rather than locked with its words lost.
    func key(creating: Bool) -> SymmetricKey?
}

#if canImport(Security)
/// One key in the Keychain, readable while the iPhone is unlocked. It moves to a new iPhone with
/// an encrypted backup, as the moments do.
public struct YapKeychainMomentKey: YapMomentKeyStoring {
    private let service: String
    private let account = "words"

    public init(service: String = "com.yap-dictate.ios.moment-lock") {
        self.service = service
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func key(creating: Bool) -> SymmetricKey? {
        var reading = query
        reading[kSecReturnData as String] = true
        reading[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(reading as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        // Any other answer than "there is none" may hide a key that other words are under.
        guard creating, status == errSecItemNotFound else { return nil }
        let key = SymmetricKey(size: .bits256)
        var adding = query
        adding[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        adding[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        guard SecItemAdd(adding as CFDictionary, nil) == errSecSuccess else { return nil }
        return key
    }
}
#endif

// MARK: - Store

private extension YapDrawerProtector {
    /// `FileProtectionType.complete`, as the system calls it on an open file.
    static let completeClass: Int32 = 1

    static let complete = YapDrawerProtector { file in
        if fcntl(file, F_SETPROTECTIONCLASS, completeClass) == 0, fcntl(file, F_GETPROTECTIONCLASS) == completeClass {
            return true
        }
        // A Mac's disk, and so a Simulator's, may have no classes. An iPhone's has.
        return allowsDisksWithoutClasses
    }
}

private extension YapDrawerDirectory {
    /// A copy of `name` under a new name in the vault, protected before anything counts on it.
    /// `nil` when there is no such file.
    func sealCopy(of name: String) throws -> String? {
        let sealed = YapVisualProtection.newFilename()
        guard try copyOut(name, to: self, as: sealed) else { return nil }
        let file = openat(descriptor, sealed, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw YapDrawerStorageError.notSaved }
        defer { close(file) }
        guard YapDrawerProtector.complete.protect(file) else {
            unlinkat(descriptor, sealed, 0)
            throw YapDrawerStorageError.notSaved
        }
        return sealed
    }

    /// A copy out of the vault, as an ordinary file of this folder: written anew, since one that
    /// shares its bytes would keep the vault's protection.
    func openCopy(of sealed: String, as name: String) throws -> Bool {
        try copyOut(sealed, to: self, as: name, sharingBytes: false)
    }
}

public extension YapSharedStore {
    /// Locks a moment. The new record, or `nil` when it could not be done and nothing has
    /// changed.
    ///
    /// Everything is copied into the vault first, then the record is changed in one step, and
    /// only then do the files it named before go. Ended in the middle, the moment is there as it
    /// was or is locked, and never has lost anything; what is left over goes when Yap next runs.
    ///
    /// - Parameter macs: the Macs that may have a copy, besides those an upload was begun to
    ///   (`mediaUploads`). That they are to drop it is written down here
    ///   (`loadPendingMediaRemovals`), together with the lock.
    @discardableResult
    func lockVisualMoment(
        id: UUID, keys: YapMomentKeyStoring, macs: Set<UUID> = [], now: Date = Date()
    ) -> YapVisualMoment? {
        commitLock(of: id, keys: keys, macs: macs, now: now).map { finishProtecting($0) }
    }

    /// The lock up to its record, and nothing after it.
    internal func commitLock(
        of id: UUID, keys: YapMomentKeyStoring, macs: Set<UUID>, now: Date = Date()
    ) -> YapVisualMoment? {
        guard let before = loadVisualMomentRecords().first(where: { $0.id == id }), !before.isLocked,
              let key = keys.key(creating: true) else { return nil }
        var made: [String] = []
        var moment = before
        do {
            let sealed: YapVisualProtection? = try withSubfolder(Self.visualMomentsDirectoryName) { folder in
                func seal(_ name: String?) throws -> String? {
                    guard let name, let copy = try folder.sealCopy(of: name) else { return nil }
                    made.append(copy)
                    return copy
                }
                var protection = before.protection ?? YapVisualProtection()
                protection.isLocked = true
                // Whole seconds, which is what the store writes: the record read back is the one
                // that was written.
                protection.lockedAt = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
                protection.photo = try seal(before.imageFilename)
                protection.other = try seal(before.page?.otherFilename)
                protection.clip = try seal(before.video?.filename)
                // Without its picture there is nothing to lock, and nothing to open later.
                guard protection.photo != nil, before.video == nil || protection.clip != nil else {
                    throw YapDrawerStorageError.unreadable
                }
                let words = YapSealedWords(
                    caption: before.trimmedCaption, ocrText: before.trimmedOCRText, subject: before.subject,
                    context: before.context
                )
                protection.words = try Self.writeWords(words, key: key, in: folder)
                made.append(protection.words ?? "")
                return protection
            }
            guard let sealed else { return nil }
            moment.protection = sealed
        } catch {
            removeVisualMomentFiles(made)
            return nil
        }
        moment.imageFilename = YapVisualMoment.imageFilename(for: UUID())
        moment.page?.otherFilename = YapVisualMoment.imageFilename(for: UUID())
        moment.caption = nil
        moment.ocrText = nil
        moment.subject = nil
        moment.context = nil
        moment.glimpse = nil
        moment.useAsDayCover = false
        moment.settleCoverKind()
        moment.needsUploadAgain()
        let unfinished = unfinished(from: before, to: moment, macs: macs)
        moment.protection?.unfinished = unfinished
        return write(moment, made: made) ? moment : nil
    }

    /// Takes a moment out of the vault for good. Its words come back when the key is still
    /// there; without it the photo does all the same.
    @discardableResult
    func unlockVisualMoment(id: UUID, access: YapMomentAccess, keys: YapMomentKeyStoring) -> YapVisualMoment? {
        finishWhatWasBegun()
        guard let before = loadVisualMomentRecords().first(where: { $0.id == id }), before.isLocked,
              access.allows(before), let protection = before.protection, let photo = protection.photo else { return nil }
        let words = sealedWords(of: before, access: access, keys: keys)
        var made: [String] = []
        var moment = before
        moment.imageFilename = YapVisualMoment.imageFilename(for: UUID())
        moment.page?.otherFilename = YapVisualMoment.imageFilename(for: UUID())
        do {
            let isOut: Bool? = try withSubfolder(Self.visualMomentsDirectoryName) { folder in
                func open(_ sealed: String?, as name: String?) throws -> Bool {
                    guard let sealed, let name else { return false }
                    made.append(name)
                    return try folder.openCopy(of: sealed, as: name)
                }
                guard try open(photo, as: moment.imageFilename) else { return false }
                if try !open(protection.other, as: moment.page?.otherFilename) { moment.page = nil }
                return try moment.video == nil || open(protection.clip, as: moment.video?.filename)
            }
            guard isOut == true else { throw YapDrawerStorageError.unreadable }
        } catch {
            removeVisualMomentFiles(made)
            return nil
        }
        moment.caption = words?.caption
        moment.ocrText = words?.ocrText
        moment.subject = words?.subject
        moment.context = words?.context
        var left = YapVisualProtection()
        left.original = protection.original
        left.originalOther = protection.originalOther
        moment.protection = left.filenames.isEmpty ? nil : left
        moment.needsUploadAgain()
        return replace(before, with: moment, made: made)
    }

    /// The photo or poster of `moment`, wherever it is. `nil` for a locked one that is not open.
    func visualMomentImageData(for moment: YapVisualMoment, access: YapMomentAccess) -> Data? {
        guard access.allows(moment) else { return nil }
        guard moment.isLocked else { return visualMomentImageData(for: moment) }
        return moment.protection?.photo.flatMap(sealedData)
    }

    /// The caption and text of `moment`, wherever they are.
    func words(of moment: YapVisualMoment, access: YapMomentAccess, keys: YapMomentKeyStoring) -> YapSealedWords {
        guard moment.isLocked else {
            return YapSealedWords(
                caption: moment.trimmedCaption, ocrText: moment.trimmedOCRText, subject: moment.subject,
                context: moment.context
            )
        }
        return sealedWords(of: moment, access: access, keys: keys) ?? YapSealedWords()
    }

    /// Changes the words of a locked moment, where they are. For a caption or a text that was
    /// still on its way as the lock went on. Needs no Face ID: it shows nothing.
    @discardableResult
    func amendSealedWords(
        of id: UUID, keys: YapMomentKeyStoring, _ change: (inout YapSealedWords) -> Void
    ) -> Bool {
        guard let before = loadVisualMomentRecords().first(where: { $0.id == id }), before.isLocked,
              let key = keys.key(creating: false) else { return false }
        var access = YapMomentAccess()
        access.grant(id)
        guard var words = sealedWords(of: before, access: access, keys: keys) else { return false }
        change(&words)
        guard let name = (try? withSubfolder(Self.visualMomentsDirectoryName, {
            try Self.writeWords(words, key: key, in: $0)
        })) ?? nil else { return false }
        var moment = before
        moment.protection?.words = name
        return replace(before, with: moment, made: [name]) != nil
    }

    /// A copy of the photo or clip to play or to share, of an open moment. See
    /// `stageVisualMoment(_:inTemporary:)`.
    func stageVisualMoment(
        _ moment: YapVisualMoment, access: YapMomentAccess,
        inTemporary temporary: URL = FileManager.default.temporaryDirectory
    ) -> YapStagedMoment? {
        guard access.allows(moment) else { return nil }
        guard moment.isLocked else { return stageVisualMoment(moment, inTemporary: temporary) }
        guard let sealed = moment.isVideo ? moment.protection?.clip : moment.protection?.photo else { return nil }
        return (try? withSubfolder(Self.visualMomentsDirectoryName) {
            try YapStagedMoment(
                copying: sealed, as: moment.isVideo ? "mov" : "jpg", from: $0, inTemporary: temporary
            )
        }) ?? nil
    }

    // MARK: The Page

    /// Shows the other picture of a page: the original instead of the flat one, or back.
    @discardableResult
    func setVisualMomentFlattened(id: UUID, _ usesFlattened: Bool) -> YapVisualMoment? {
        guard let before = loadVisualMomentRecords().first(where: { $0.id == id }), !before.isLocked, !before.isRedacted,
              var page = before.page, page.usesFlattened != usesFlattened,
              hasVisualMomentImage(filename: page.otherFilename) else { return nil }
        var moment = before
        moment.imageFilename = page.otherFilename
        page.otherFilename = before.imageFilename
        page.usesFlattened = usesFlattened
        moment.page = page
        moment.needsUploadAgain()
        return replace(before, with: moment, made: [])
    }

    // MARK: Redaction

    /// Puts the photo with blocks in its pixels in the place of the one without, which goes to
    /// the vault, and the text that is left in the place of the text there was.
    ///
    /// - Parameters:
    ///   - flattened: the photo with `recipe` painted into it.
    ///   - visibleText: what the blocks leave to read.
    ///   - macs: the Macs that may have it without the blocks, as in `lockVisualMoment`.
    @discardableResult
    func redactVisualMoment(
        id: UUID, recipe: YapRedactionRecipe, flattened: Data, visibleText: String?, macs: Set<UUID> = []
    ) -> YapVisualMoment? {
        commitRedaction(of: id, recipe: recipe, flattened: flattened, visibleText: visibleText, macs: macs)
            .map { finishProtecting($0) }
    }

    /// The blocks up to the record, and nothing after it.
    internal func commitRedaction(
        of id: UUID, recipe: YapRedactionRecipe, flattened: Data, visibleText: String?, macs: Set<UUID>
    ) -> YapVisualMoment? {
        guard !recipe.isEmpty, !flattened.isEmpty,
              let before = loadVisualMomentRecords().first(where: { $0.id == id }), !before.isLocked, !before.isVideo else {
            return nil
        }
        var made: [String] = []
        var moment = before
        var protection = before.protection ?? YapVisualProtection()
        moment.imageFilename = YapVisualMoment.imageFilename(for: UUID())
        do {
            let saved: Void? = try withSubfolder(Self.visualMomentsDirectoryName) { folder in
                if protection.original == nil {
                    // The first blocks. Later ones are painted on the same original.
                    guard let original = try folder.sealCopy(of: before.imageFilename) else {
                        throw YapDrawerStorageError.unreadable
                    }
                    made.append(original)
                    protection.original = original
                    if let other = before.page?.otherFilename, let sealed = try folder.sealCopy(of: other) {
                        // The page's other picture shows the same words, without blocks.
                        made.append(sealed)
                        protection.originalOther = sealed
                    }
                }
                made.append(moment.imageFilename)
                try folder.save(flattened, as: moment.imageFilename, replacingLinks: true)
            }
            guard saved != nil else { return nil }
        } catch {
            removeVisualMomentFiles(made)
            return nil
        }
        moment.page?.otherFilename = YapVisualMoment.imageFilename(for: UUID())
        moment.protection = protection
        moment.redaction = recipe
        // It shows what the blocks cover.
        moment.glimpse = nil
        moment.ocrText = visibleText
        moment.needsUploadAgain()
        let unfinished = unfinished(from: before, to: moment, macs: macs)
        moment.protection?.unfinished = unfinished
        return write(moment, made: made) ? moment : nil
    }

    /// The photo from before its blocks. Only for an open moment, locked or not.
    func unredactedImageData(of moment: YapVisualMoment, access: YapMomentAccess) -> Data? {
        guard access.open.contains(moment.id) else { return nil }
        return moment.protection?.original.flatMap(sealedData)
    }

    /// Takes the blocks off again. Its text is to be read anew: `ocrText` is what they left.
    @discardableResult
    func removeRedaction(id: UUID, access: YapMomentAccess) -> YapVisualMoment? {
        finishWhatWasBegun()
        guard access.open.contains(id), let before = loadVisualMomentRecords().first(where: { $0.id == id }), !before.isLocked,
              let original = before.protection?.original else { return nil }
        var made: [String] = []
        var moment = before
        moment.imageFilename = YapVisualMoment.imageFilename(for: UUID())
        moment.page?.otherFilename = YapVisualMoment.imageFilename(for: UUID())
        do {
            let isOut: Bool? = try withSubfolder(Self.visualMomentsDirectoryName) { folder in
                made.append(moment.imageFilename)
                guard try folder.openCopy(of: original, as: moment.imageFilename) else { return false }
                guard let other = before.protection?.originalOther, let name = moment.page?.otherFilename else {
                    moment.page = nil
                    return true
                }
                made.append(name)
                if try !folder.openCopy(of: other, as: name) { moment.page = nil }
                return true
            }
            guard isOut == true else { throw YapDrawerStorageError.unreadable }
        } catch {
            removeVisualMomentFiles(made)
            return nil
        }
        moment.redaction = nil
        moment.protection = nil
        moment.needsUploadAgain()
        return replace(before, with: moment, made: made)
    }

    // MARK: Finishing

    /// Does what every lock and every redaction still has to do. Called as Yap starts and as it
    /// comes back: one that Yap was ended in the middle of leaves the photo from before lying
    /// there, and a copy on the Mac, that nothing else would ever come back for.
    ///
    /// The same for a deletion (`takeBackPhotosThatAreGone`), and for every photo that is here and
    /// went to a Mac that is not to have it, or not as it went: one that was called back on its way,
    /// or is locked, covered or held by now (`takeBackPhotosNotToBeOnAMac`).
    ///
    /// - Parameter hold: what is held, as far as it has been read.
    ///
    /// Returns whether there was anything.
    @discardableResult
    func finishProtectingVisualMoments(hold: YapCaptureHold = YapCaptureHold()) -> Bool {
        // First, as it takes what it writes down off the list the other goes by.
        let wereBegun = finishWhatWasBegun()
        return takeBackPhotosNotToBeOnAMac(held: hold.ids) || wereBegun
    }

    /// The locks, the blocks and the deletions.
    @discardableResult
    internal func finishWhatWasBegun() -> Bool {
        let wereGone = takeBackPhotosThatAreGone()
        let waiting = loadVisualMomentRecords().filter { $0.protection?.unfinished != nil }
        waiting.forEach { finishProtecting($0) }
        return wereGone || !waiting.isEmpty
    }

    /// Whether all that a lock or blocks were still to take back from a Mac is among what the Macs
    /// are asked for, on disk. Puts it there where it is not. Until then no record that says so may
    /// go: nothing else does.
    internal func queueUnfinishedRemovals() -> Bool {
        loadVisualMomentRecords().allSatisfy { moment in
            guard let unfinished = moment.protection?.unfinished else { return true }
            let macs = Set(unfinished.macs)
            return queueMediaRemovals(of: unfinished.ids, momentID: moment.id, from: macs, kind: moment.kind) == macs
        }
    }

    /// Deletes what the record names of before, puts the Macs' copies among what is to be taken
    /// back, and takes the note out of the record once both are seen to be so. What could not be
    /// done stays in it, for the next time.
    @discardableResult
    private func finishProtecting(_ moment: YapVisualMoment) -> YapVisualMoment {
        guard let unfinished = moment.protection?.unfinished else { return moment }
        // By name, and never one that any record still has.
        let named = Set(loadVisualMomentRecords().flatMap(\.filenames))
        let files = unfinished.files.filter {
            !named.contains($0) && (YapVisualMoment.isValidImageFilename($0) || YapVisualVideo.isValidFilename($0)
                || YapVisualProtection.isValidFilename($0))
        }
        removeVisualMomentFiles(files)
        let queued = queueMediaRemovals(
            of: unfinished.ids, momentID: moment.id, from: Set(unfinished.macs), kind: moment.kind
        )
        let left = YapVisualUnfinished(
            files: files.filter(hasVisualMomentFile),
            ids: unfinished.ids,
            macs: unfinished.macs.filter { !queued.contains($0) }
        )
        // They are on the other list now.
        forgetMediaUploads(of: moment.id, to: Set(unfinished.macs).subtracting(left.macs))
        var done = moment
        done.protection?.unfinished = left.files.isEmpty && left.macs.isEmpty ? nil : left
        guard done != moment, write(done, made: []) else { return moment }
        return done
    }

    private func unfinished(
        from before: YapVisualMoment, to after: YapVisualMoment, macs: Set<UUID>
    ) -> YapVisualUnfinished? {
        let kept = Set(after.filenames)
        let files = before.filenames.filter { !kept.contains($0) }
        // One that a lock or a redaction before this one never got to stays on the list.
        let earlier = before.protection?.unfinished
        // And every Mac an upload was begun to, whether or not whoever asks for this knows of it.
        let begun = mediaUploads(of: before.id)
        let ids = YapVisualMediaRemoval.ids(for: before)
        let all = YapVisualUnfinished(
            files: files + (earlier?.files ?? []).filter { !files.contains($0) },
            ids: ids + (begun.ids + (earlier?.ids ?? [])).filter { !ids.contains($0) },
            macs: macs.union(begun.macs).union(earlier?.macs ?? []).sorted { $0.uuidString < $1.uuidString }
        )
        return all.files.isEmpty && all.macs.isEmpty ? nil : all
    }

    private func hasVisualMomentFile(_ name: String) -> Bool {
        (try? withSubfolder(Self.visualMomentsDirectoryName) { $0.hasFile(name) }) ?? false
    }

    // MARK: Pieces

    /// Writes the record and sees that it was written. One that could not be leaves the record
    /// from before, and what was made for it goes.
    private func write(_ moment: YapVisualMoment, made: [String]) -> Bool {
        guard updateVisualMoment(moment), loadVisualMomentRecords().contains(where: { $0.id == moment.id && $0 == moment }) else {
            removeVisualMomentFiles(made)
            return false
        }
        return true
    }

    /// Writes the record, and deletes the files `before` named and `after` does not.
    private func replace(_ before: YapVisualMoment, with after: YapVisualMoment, made: [String]) -> YapVisualMoment? {
        guard write(after, made: made) else { return nil }
        let kept = Set(after.filenames)
        removeVisualMomentFiles(before.filenames.filter { !kept.contains($0) })
        return after
    }

    private func sealedData(_ name: String) -> Data? {
        guard YapVisualProtection.isValidFilename(name) else { return nil }
        return (try? withSubfolder(Self.visualMomentsDirectoryName) {
            try $0.data(of: name, maximumBytes: .max - 1)
        }) ?? nil
    }

    private func sealedWords(
        of moment: YapVisualMoment, access: YapMomentAccess, keys: YapMomentKeyStoring
    ) -> YapSealedWords? {
        guard access.allows(moment), let name = moment.protection?.words, let data = sealedData(name),
              let key = keys.key(creating: false), let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return try? JSONDecoder().decode(YapSealedWords.self, from: plain)
    }

    private static func writeWords(_ words: YapSealedWords, key: SymmetricKey, in folder: YapDrawerDirectory) throws -> String {
        guard let sealed = try AES.GCM.seal(JSONEncoder().encode(words), using: key).combined else {
            throw YapDrawerStorageError.notSaved
        }
        let name = YapVisualProtection.newFilename()
        try YapDrawerDirectory(descriptor: folder.descriptor, protector: .complete).save(sealed, as: name)
        return name
    }
}
