import Combine
import CoreGraphics
import Foundation

/// My Yapper ID, contacts and teams, as the pages show them. Main thread.
///
/// Locked, it holds nothing: every name, card and code is let go of in the same turn, and nothing is
/// read until the lock is off again. Only a card that was just opened waits (`YapperInbox`).
///
/// Photos are held apart from the rest, a few at a time, and are the first thing it lets go of.
public final class YapperModel: ObservableObject, @unchecked Sendable {
    /// A card that somebody new handed over: the user is asked.
    public struct Question: Equatable, Identifiable, Sendable {
        public let card: YapperCard
        public let trust: YapperTrust
        /// Contacts with that name already.
        public let namesakes: Int
        public var id: String { card.yapperID }
    }

    @Published public private(set) var isLocked = true
    @Published public private(set) var hasLoaded = false
    /// `snapshot` is what the vault says, read since the lock was last off. Until then nobody on it does
    /// not mean that this device is nobody: it may be that the vault cannot be read.
    @Published public private(set) var isRead = false
    @Published public private(set) var snapshot = YapperSnapshot()
    @Published public var question: Question?
    /// "Maya is a contact now."
    @Published public var notice: String?
    @Published public var problem: String?
    /// A card is waiting for the lock to go off. Says nothing about whose.
    @Published public private(set) var isHolding = false
    /// The photos that are on screen, by their hash. Ask `picture(of:)`.
    @Published private(set) var pictures: [Data: CGImage] = [:]
    /// What was picked in the editor and is not saved yet.
    @Published public private(set) var draft: YapperPhotoDraft?
    /// A card is being saved, and is not saved a second time meanwhile.
    @Published public private(set) var isSaving = false
    /// Photos are hidden although names are not (`YapperVault.arePhotosShut`): monograms are shown.
    @Published public private(set) var arePhotosHidden = false
    /// Goes up when the photos were let go of, so that whatever shows one asks for it again.
    @Published public private(set) var pictureRound = 0

    public let vault: YapperVault
    private let inbox: YapperInbox
    /// What is to be shown changed: the visibility, or whether there is an ID at all.
    public var onChanged: () -> Void = {}
    /// The card, a contact, a team or a photo was changed here, by the person in front of it. The owner's
    /// other devices do not know yet.
    public var onEdited: () -> Void = {}

    /// Of a photo on screen. The largest one is shown at a good 90 points.
    static let pictureSide = 288
    /// Older ones make room, and are read again when they are next on screen.
    static let pictureLimit = 96
    private var pictureOrder: [Data] = []
    /// Goes up whenever a draft is begun, dropped or saved: what was picked for one before is not for this.
    private var draftRound = 0

    public init(vault: YapperVault) {
        self.vault = vault
        inbox = YapperInbox(vault: vault)
    }

    // MARK: The lock

    public func setLocked(_ locked: Bool) {
        if locked { letGo() }
        guard locked != isLocked else { return }
        isLocked = locked
        if !locked {
            if hasLoaded || !inbox.isEmpty { reload() }
            show(inbox.resume())
        }
        onChanged()
    }

    /// Somebody else switched the lock on, and this has not been told yet.
    private func lockedMeanwhile() {
        letGo()
        guard !isLocked else { return }
        isLocked = true
        onChanged()
    }

    private func letGo() {
        // What is on screen first: the vault may be in the middle of something, and is waited for.
        letGoOfPictures()
        if isRead { isRead = false }
        snapshot = YapperSnapshot()
        question = nil
        notice = nil
        problem = nil
        vault.releaseMemory()
    }

    // MARK: Photos

    private func letGoOfPictures() {
        dropDraft()
        pictureOrder = []
        if !pictures.isEmpty { pictures = [:] }
        // Also with none here yet: one that is being read now is not for whoever comes after.
        pictureRound += 1
    }

    /// What `YapperVault.arePhotosShut` says may be another thing now.
    public func photoPrivacyChanged() {
        let hidden = vault.arePhotosShut()
        if hidden { letGoOfPictures() }
        guard hidden != arePhotosHidden else { return }
        arePhotosHidden = hidden
        if !hidden { pictureRound += 1 }
    }

    /// Whether a photo may be shown or taken in, by what is saved right now and not only by what this was
    /// told. Changes nothing, so a view may ask while it is being drawn.
    public var arePhotosOpen: Bool { !isLocked && !arePhotosHidden && vault.arePhotosOpen }

    /// The same, and lets go of everything when it finds that nobody has said so yet.
    private func mayShowPhotos() -> Bool {
        // First: letting go again and again would have the views ask again and again.
        guard !isLocked else { return false }
        if vault.isShut {
            lockedMeanwhile()
            return false
        }
        if vault.arePhotosShut() != arePhotosHidden { photoPrivacyChanged() }
        return !arePhotosHidden
    }

    /// The photo when it is here already: `loadPicture` gets it. Nil while locked, and the monogram is shown.
    public func picture(of avatar: YapperAvatar?) -> CGImage? {
        // The lock last, since it is read from a file: only for what would be shown.
        guard let hash = avatar?.hash, let picture = pictures[hash], arePhotosOpen else { return nil }
        return picture
    }

    /// The one that was picked and is not saved yet, by the same rule.
    public var draftPicture: CGImage? {
        guard let picture = draft?.picture, arePhotosOpen else { return nil }
        return picture
    }

    private func keep(_ picture: CGImage, _ hash: Data) {
        guard pictures[hash] == nil else { return }
        pictureOrder.append(hash)
        var next = pictures
        next[hash] = picture
        while pictureOrder.count > Self.pictureLimit { next[pictureOrder.removeFirst()] = nil }
        pictures = next
    }

    /// Reads a photo off the main thread. The lock is asked before it is read, after, and once more here.
    @MainActor
    public func loadPicture(of avatar: YapperAvatar?) async {
        guard mayShowPhotos(), let avatar, let hash = avatar.hash, pictures[hash] == nil else { return }
        let vault = vault, round = pictureRound
        let work = Task.detached(priority: .userInitiated) { () -> Result<CGImage?, Error> in
            Result { try vault.photo(avatar).flatMap { YapperPhoto.image($0, side: Self.pictureSide) } }
        }
        let result = await work.value
        // One that cannot be read is shown as a monogram, and there is nothing to say about it.
        guard mayShowPhotos(), round == pictureRound, !Task.isCancelled, snapshot.photos.contains(hash), let picture = try? result.get()
        else { return }
        keep(picture, hash)
    }

    /// The editor opens, or closes without saving.
    public func dropDraft() {
        draftRound += 1
        if draft != nil { draft = nil }
    }

    /// Makes a picture ready for the editor. It is not kept until `edit` is called.
    @MainActor
    public func draft(photo data: Data) async {
        guard mayShowPhotos() else { return }
        draftRound += 1
        let round = draftRound
        let made = await attemptSlowly(rereads: false) { vault -> (Data, CGImage) in
            let jpeg = try Self.make(from: data, for: vault)
            guard let picture = YapperPhoto.image(jpeg, side: Self.pictureSide) else { throw YapperPhoto.Failure.notAPicture }
            return (jpeg, picture)
        }
        guard let (jpeg, picture) = made, mayShowPhotos(), !Task.isCancelled, round == draftRound else { return }
        draft = YapperPhotoDraft(change: .set(jpeg), picture: picture)
    }

    /// The lock and the mute are asked before anything of it is decoded, and again after.
    private static func make(from data: Data, for vault: YapperVault) throws -> Data {
        try Task.checkCancellation()
        try vault.requirePhotosOpen()
        let jpeg = try YapperPhoto.make(from: data)
        try vault.requirePhotosOpen()
        return jpeg
    }

    public func draftNoPhoto() {
        guard mayShowPhotos() else { return }
        draftRound += 1
        draft = YapperPhotoDraft(change: .remove, picture: nil)
    }

    /// Whether the card was saved, with the photo of the draft. Sealed and written off the main thread.
    @MainActor
    @discardableResult
    public func edit(name: String, tagline: String, color: Int, monogram: String) async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        let photo = draft?.change ?? .keep, picture = draft?.picture, round = pictureRound
        let done: Void? = await attemptSlowly(notifiesEdit: false) {
            try $0.edit(name: name, tagline: tagline, color: color, monogram: monogram, photo: photo)
        }
        guard done != nil else { return false }
        // Shown at once, and not when it has been read again. Unless photos were let go of meanwhile, or
        // another device's is meant by now.
        if let picture, case .set(let jpeg) = photo, mayShowPhotos(), round == pictureRound {
            let hash = YapperPhoto.hash(jpeg)
            if snapshot.photos.contains(hash) { keep(picture, hash) }
        }
        dropDraft()
        onEdited()
        return true
    }

    /// A photo for a contact, kept at once. Nil takes it away.
    @MainActor
    public func setPhoto(_ data: Data?, ofContact id: String) async {
        guard mayShowPhotos() else { return }
        let done: Void? = await attemptSlowly(notifiesEdit: false) { vault in
            guard let data else { return try vault.setPhoto(.remove, ofContact: id) }
            try vault.setPhoto(.set(Self.make(from: data, for: vault)), ofContact: id)
        }
        if done != nil { onEdited() }
    }

    // MARK: Reading and changing

    public func reload() {
        hasLoaded = true
        guard !isLocked else { return }
        guard let new = run({ try vault.snapshot() }) else {
            // It cannot be read: what was read before is not what it says now, and is not kept or shown.
            // The lock has let go of everything by itself.
            guard !isLocked else { return }
            if isRead { isRead = false }
            if snapshot != YapperSnapshot() { snapshot = YapperSnapshot() }
            letGoOfPictures()
            return
        }
        // Removed, or somebody else's by now.
        let gone = pictures.keys.filter { !new.photos.contains($0) }
        if !gone.isEmpty {
            pictures = pictures.filter { !gone.contains($0.key) }
            pictureOrder.removeAll(where: gone.contains)
        }
        // A photo that was missing may have come: whoever wanted it asks again.
        let hasNews = !snapshot.missingPhotos.subtracting(new.missingPhotos).isEmpty
        if new != snapshot { snapshot = new }
        if !isRead { isRead = true }
        if hasNews { pictureRound += 1 }
    }

    private func reloadAfterChange() {
        let before = snapshot
        reload()
        // Not read again: nothing is known to have changed.
        guard isRead else { return }
        if before.share != snapshot.share || before.book != snapshot.book || before.avatar != snapshot.avatar { onEdited() }
    }

    /// Runs a change, reads again, and says so when it could not be made.
    @discardableResult
    public func attempt<T>(_ body: (YapperVault) throws -> T) -> T? {
        guard !isLocked else { return nil }
        problem = nil
        guard let value = run({ try body(vault) }) else { return nil }
        reloadAfterChange()
        onChanged()
        return value
    }

    /// The same for what takes a moment, which is done off the main thread. It ends with the task that
    /// waits for it, and then there is nothing to say.
    @MainActor
    @discardableResult
    public func attemptSlowly<T: Sendable>(
        rereads: Bool = true, notifiesEdit: Bool = true, _ body: @escaping @Sendable (YapperVault) async throws -> T
    ) async -> T? {
        guard !isLocked else { return nil }
        problem = nil
        let vault = vault
        let work = Task.detached(priority: .userInitiated) { () -> Result<T, Error> in
            do { return .success(try await body(vault)) } catch { return .failure(error) }
        }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if Task.isCancelled, case .failure(let error) = result, error as? YapperVault.Failure != .locked { return nil }
        guard !isLocked, let value = run({ try result.get() }) else { return nil }
        guard rereads else { return value }
        if notifiesEdit { reloadAfterChange() } else { reload() }
        onChanged()
        return value
    }

    private func run<T>(_ body: () throws -> T) -> T? {
        do { return try body() } catch YapperVault.Failure.locked {
            lockedMeanwhile()
            return nil
        } catch is CancellationError { return nil } catch {
            // The mute came on, and this has not been told yet.
            if error as? YapperVault.Failure == .photosShut { photoPrivacyChanged() }
            problem = Self.text(for: error)
            return nil
        }
    }

    // MARK: Cards that are handed over

    /// Whether the link is one of these. Then it is dealt with here, and by nothing else.
    @discardableResult
    public func open(_ url: URL) -> Bool {
        guard YapperShare.isLink(url) else { return false }
        receive { try YapperShare(url: url) }
        return true
    }

    public func open(file: Data) { receive { try YapperShare(file: file) } }
    public func paste(_ text: String) { receive { try YapperShare(text: text) } }

    private func receive(_ read: () throws -> YapperShare) {
        notice = nil
        problem = nil
        do { show(inbox.receive(try read(), trust: .addedViaLink)) } catch {
            // Said once it is unlocked at the earliest: nothing is shown on a locked page.
            if !isLocked { problem = Self.text(for: error) }
        }
    }

    /// What the camera read off somebody's screen. They are standing there, so nobody is asked again.
    /// Nil, and nothing said, for a code that is not a Yapper ID.
    public func scanned(_ text: String) -> YapperContact? {
        guard !isLocked, let share = try? YapperShare(text: text) else { return nil }
        guard let outcome = attempt({ try $0.take(share, trust: .scannedInPerson) }) else { return nil }
        notice = Self.text(for: outcome)
        return outcome.contact
    }

    public func answer(_ accepts: Bool) {
        question = nil
        guard accepts else { return inbox.dismiss() }
        show(inbox.accept())
    }

    private func show(_ result: YapperInbox.Result?) {
        isHolding = result == .held
        switch result {
        case nil: break
        case .held: lockedMeanwhile()
        case .asks(let card, let trust, let namesakes): question = Question(card: card, trust: trust, namesakes: namesakes)
        case .done(let outcome):
            notice = Self.text(for: outcome)
            reloadAfterChange()
        case .refused(let failure): problem = Self.text(for: failure)
        case .failed: problem = Self.text(for: YapperVault.Failure.unreadable)
        }
    }

    // MARK: Words

    static func text(for outcome: YapperBook.Outcome) -> String {
        switch outcome {
        case .added(let contact, let namesakes):
            return namesakes == 0 ? "\(contact.name) is a contact now."
                : "\(contact.name) is a contact now. You know somebody else with that name."
        case .updated(let contact): return "\(contact.name) is up to date."
        case .unchanged(let contact): return "You already have \(contact.name)."
        case .moved(let contact): return "\(contact.name) has a new Yapper ID, signed with the old one."
        }
    }

    static func text(for error: Error) -> String {
        switch error {
        case YapperBook.Failure.yourself: return "That’s your own card."
        case YapperBook.Failure.keyChanged, YapperBook.Failure.movedOn:
            return "This card doesn’t match the contact you have. Nothing was changed. Ask them in person."
        case YapperBook.Failure.full: return "There’s no room for more."
        case YapperBook.Failure.emptyName, YapperVault.Failure.emptyName: return "Type a name."
        case YapperBook.Failure.unknown: return "They’re not a contact any more."
        case YapperID.Failure.unsupportedVersion: return "This was made by a newer Yap. Update Yap to open it."
        case is YapperID.Failure: return "That isn’t a valid Yapper ID."
        case YapperRecovery.Failure.weakPassphrase:
            return "Use a longer passphrase: \(YapperRecovery.minPassphraseLength) characters or more, not all the same."
        case YapperRecovery.Failure.wrongPassphrase: return "That passphrase doesn’t open this kit."
        case is YapperRecovery.Failure: return "That isn’t a recovery kit."
        case YapperVault.Failure.unreadable: return "Your Yapper ID can’t be read right now. Nothing was changed."
        case YapperVault.Failure.photosShut: return "Photos are hidden during Privacy Mute."
        case YapperVault.Failure.noIdentity: return "Make your Yapper ID first."
        case YapperVault.Failure.erased: return "You deleted your Yapper ID here, so it doesn’t come back by itself."
        default: return (error as? LocalizedError)?.errorDescription ?? "That couldn’t be saved. Try again."
        }
    }
}

/// A photo that was picked, or taken away, and is not saved yet.
public struct YapperPhotoDraft: @unchecked Sendable {
    let change: YapperPhotoChange
    /// Nil when it is to be removed.
    public let picture: CGImage?
}
