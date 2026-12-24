import CryptoKit
import Foundation

// What this device keeps of a Yapper ID, and everything that may be done with it.
//
//   Keychain   root.<id>   the seed
//              device      this device's own keys
//              book        the key of the file
//              erased      the ID was deleted here, on purpose. Says nothing of whose it was
//   file       who the user is to others, their contacts, teams and visibility, sealed with that key
//   photos     the user's photo and those they gave to contacts, each sealed with that key
//
// With Privacy Lock on nothing is read and nothing is changed. The lock is asked before anything is
// read, and again right before anything is written or handed out.
//
// A device that is nobody is one of three, and only the first takes over by itself who its owner's
// other device is (`adoptIfNobody`):
//
//   never had one   no file, no root, no mark
//   forgot it       Yap was deleted and installed again: a root and no file. Only the ID of that very
//                   root comes back by itself. Another would put an end to the root
//   deleted it      the mark. Nothing comes back by itself, until its owner makes an ID here, restores
//                   one, says yes to one that is handed over, or takes the deletion back

/// The one file. Each platform has its own way of keeping a private one (`YapperFile`).
public protocol YapperFileStoring: Sendable {
    func read() throws -> Data?
    /// In one piece, or not at all.
    func write(_ data: Data) throws
    func remove() throws
}

/// What is shown. Holds no secret.
public struct YapperSnapshot: Equatable, Sendable, YapperSecret {
    public var card: YapperCard?
    /// The card, and where its owner moved from.
    public var share: YapperShare?
    public var visibility = YapperVisibility()
    public var book = YapperBook()
    /// This device's certificate.
    public var certificate: YapperDeviceCert?
    /// There is a seed from an earlier install, and nothing else.
    public var hasForgottenIdentity = false
    /// Whose seed that is.
    public var forgottenID: String?
    /// Its owner deleted the ID that was here, and there has been none since.
    public var wasErased = false
    /// Which photo the user has. The photo itself is asked for when it is shown.
    public var avatar: YapperAvatar?
    /// Photos another device has and this one is still to be sent.
    public var missingPhotos: Set<Data> = []

    public init() {}

    var photos: Set<Data> { book.photos(and: avatar) }
}

/// Everything another device of the same person needs to be them too. Only ever sealed.
struct YapperBundle: Codable, Sendable, YapperSecret {
    var seed: Data
    var card: YapperCard
    var moves: [YapperMovedToCert]
    var book: YapperBook
    // None of these is there when it comes from a Yap that knows no photos.
    var avatar: YapperAvatar?
    /// The photos whoever sends this is to be sent.
    var wants: [Data]?
    var photos: [Data]?

    var share: YapperShare { YapperShare(card: card, moves: moves) }

    /// Throws unless the seed is that of the card.
    func root() throws -> YapperRoot {
        let root = try YapperRoot(seed: seed)
        guard card.isOf(root) else { throw YapperID.Failure.notAuthentic }
        return root
    }
}

public final class YapperVault: @unchecked Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// Privacy Lock is on. Nothing was read and nothing was changed.
        case locked
        case noIdentity
        case alreadyThere
        /// The ID was deleted here on purpose, so none comes back without somebody saying so.
        case erased
        /// The file or a key is there and cannot be used. It is left as it is.
        case unreadable
        case notSaved
        case emptyName
        /// Photos are shut although the rest is open. None was read and none was changed.
        case photosShut
    }

    private struct State: Codable, Equatable {
        var card: YapperCard?
        var moves: [YapperMovedToCert] = []
        var certificate: Data?
        var visibility = YapperVisibility()
        var book = YapperBook()
        /// Nil in a file from before there were photos.
        var avatar: YapperAvatar?

        var photos: Set<Data> { book.photos(and: avatar) }
    }

    private static let fileKeyAccount = "book"
    private static let deviceAccount = "device"
    private static let erasedAccount = "erased"
    private static let rootPrefix = "root."
    private static let fileMark = Data("YAPBOOK1".utf8)
    private static let photoMark = Data("YAPFACE1".utf8)

    private let secrets: YapperSecretStoring
    private let file: YapperFileStoring
    private let photos: YapperPhotoStoring?
    private let kind: YapperDeviceKind
    private let isLocked: @Sendable () -> Bool
    /// Asked afresh as well. On a Mac: Privacy Mute, under which names stay and photos do not.
    let arePhotosShut: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var loaded: State?
    /// There may be photos that belong to nobody any more.
    private var hasStrayPhotos = true

    /// - Parameters:
    ///   - photos: nil for one that keeps none.
    ///   - isLocked: read afresh every time. True when it cannot be told.
    ///   - arePhotosShut: what holds back photos and nothing else, on top of `isLocked`.
    public init(
        secrets: YapperSecretStoring, file: YapperFileStoring, photos: YapperPhotoStoring? = nil, kind: YapperDeviceKind,
        isLocked: @escaping @Sendable () -> Bool, arePhotosShut: @escaping @Sendable () -> Bool = { false },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.secrets = secrets
        self.file = file
        self.photos = photos
        self.kind = kind
        self.isLocked = isLocked
        self.arePhotosShut = arePhotosShut
        self.now = now
    }

    /// Lets go of what was read.
    public func releaseMemory() { lock.withLock { loaded = nil } }

    /// Privacy Lock as it is right now.
    public var isShut: Bool { isLocked() }
    /// The same for photos.
    var arePhotosOpen: Bool { !isLocked() && !arePhotosShut() }

    // MARK: The file

    private func requireUnlocked() throws { if isLocked() { throw Failure.locked } }

    func requirePhotosOpen() throws {
        try requireUnlocked()
        if arePhotosShut() { throw Failure.photosShut }
    }

    /// A file that cannot be opened is never taken for an empty one: it would be written over.
    private func state() throws -> State {
        try requireUnlocked()
        if let loaded { return loaded }
        let sealed: Data?, key: Data?
        do {
            sealed = try file.read()
            key = sealed == nil ? nil : try secrets.secret(Self.fileKeyAccount)
        } catch { throw Failure.unreadable }
        guard let sealed else { return State() }
        guard let key, key.count == 32, sealed.starts(with: Self.fileMark),
              let box = try? ChaChaPoly.SealedBox(combined: Data(sealed.dropFirst(Self.fileMark.count))),
              let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: Self.fileMark),
              let state = try? JSONDecoder().decode(State.self, from: plain)
        else { throw Failure.unreadable }
        loaded = state
        return state
    }

    /// To seal the file and the photos with, made the first time.
    private func sealingKey() throws -> SymmetricKey {
        if let kept = try secrets.secret(Self.fileKeyAccount), kept.count == 32 { return SymmetricKey(data: kept) }
        let new = YapperID.randomBytes(32)
        try requireUnlocked()
        try secrets.save(new, Self.fileKeyAccount)
        return SymmetricKey(data: new)
    }

    private func write(_ state: State) throws {
        do {
            let plain = try JSONEncoder().encode(state)
            let sealed = try ChaChaPoly.seal(plain, using: sealingKey(), authenticating: Self.fileMark).combined
            // The last thing before it: the lock may have come on while this was being worked out.
            try requireUnlocked()
            try file.write(Self.fileMark + sealed)
        } catch let failure as Failure { throw failure } catch { throw Failure.notSaved }
        loaded = state
    }

    /// - Parameter then: what may only be done once it is written, still in the same turn.
    private func change<T>(_ body: (inout State) throws -> T, then: () throws -> Void = {}) throws -> T {
        try lock.withLock {
            let before = try state()
            var after = before
            let value = try body(&after)
            if after != before { try write(after) } else { try requireUnlocked() }
            if after.photos != before.photos { hasStrayPhotos = true }
            removeStrayPhotos(after)
            try then()
            return value
        }
    }

    // MARK: Reading

    /// Whether there is anything at all, without opening it. Also while locked, for what has to know that
    /// there is something to hide. True when it cannot be told.
    public var isInUse: Bool {
        do { return try file.read() != nil } catch { return true }
    }

    public func snapshot() throws -> YapperSnapshot {
        try lock.withLock {
            var state = try state()
            var snapshot = YapperSnapshot()
            if state.card != nil, try renew(&state) { try write(state) }
            snapshot.card = state.card
            snapshot.share = state.card.map { YapperShare(card: $0, moves: state.moves) }
            snapshot.visibility = state.visibility
            snapshot.book = state.book
            snapshot.certificate = state.certificate.flatMap { try? YapperDeviceCert(data: $0) }
            snapshot.avatar = state.avatar
            snapshot.missingPhotos = missingPhotos(state)
            removeStrayPhotos(state)
            if state.card == nil {
                snapshot.wasErased = try wasErased()
                snapshot.forgottenID = snapshot.wasErased ? nil : try forgottenID()
                snapshot.hasForgottenIdentity = snapshot.forgottenID != nil
            }
            try requireUnlocked()
            return snapshot
        }
    }

    // MARK: Keys

    private func roots() throws -> [String] {
        do { return try secrets.accounts().filter { $0.hasPrefix(Self.rootPrefix) } } catch { throw Failure.unreadable }
    }

    private func forgottenID() throws -> String? { try roots().first.map { String($0.dropFirst(Self.rootPrefix.count)) } }

    private func wasErased() throws -> Bool {
        do { return try secrets.accounts().contains(Self.erasedAccount) } catch { throw Failure.unreadable }
    }

    /// There is an ID again. One that stays behind, as when the lock came on just now, counts for nothing
    /// while there is.
    private func forgetErasure() {
        guard !isLocked() else { return }
        try? secrets.remove(Self.erasedAccount)
    }

    private func root(of card: YapperCard?) throws -> YapperRoot {
        guard let card else { throw Failure.noIdentity }
        return try root(account: Self.rootPrefix + card.yapperID)
    }

    private func root(account: String) throws -> YapperRoot {
        do {
            guard let seed = try secrets.secret(account) else { throw Failure.unreadable }
            return try YapperRoot(seed: seed)
        } catch { throw Failure.unreadable }
    }

    private func keep(_ root: YapperRoot) throws {
        try requireUnlocked()
        do {
            try secrets.save(root.seedBytes, Self.rootPrefix + YapperID.id(of: root.identityPublicKey()))
        } catch { throw Failure.notSaved }
    }

    /// This device's own keys, made the first time.
    private func deviceKeys() throws -> YapperDeviceKeys {
        do {
            if let kept = try secrets.secret(Self.deviceAccount) { return try YapperDeviceKeys(data: kept) }
            let new = YapperDeviceKeys()
            try requireUnlocked()
            try secrets.save(new.data, Self.deviceAccount)
            return new
        } catch Failure.locked { throw Failure.locked } catch { throw Failure.unreadable }
    }

    /// Has the root sign for this device when it has not, or not for long enough. Whether it did.
    private func renew(_ state: inout State, with root: YapperRoot? = nil) throws -> Bool {
        guard let card = state.card else { return false }
        if let kept = state.certificate.flatMap({ try? YapperDeviceCert(data: $0) }),
           (try? kept.verify(identityKey: card.identityKey, now: now())) != nil, !kept.needsRenewal(now: now()) { return false }
        let root = try root ?? self.root(of: card)
        state.certificate = try deviceKeys().certificate(kind: kind, signedBy: root, now: now()).data
        return true
    }

    /// Later than any this person has made, on whichever device and in whichever install: minutes since
    /// 1970, or one more than the last.
    private func nextRevision(after last: UInt32?) -> UInt32 {
        max(UInt32(clamping: YapperID.seconds(now()) / 60), (last ?? 0) &+ 1)
    }

    // MARK: Being somebody

    /// Makes an identity, or takes up the one an earlier install left in the Keychain.
    public func create(name: String, tagline: String = "", color: Int = 0, monogram: String = "") throws {
        guard !YapperName.name(name).isEmpty else { throw Failure.emptyName }
        try change({ state in
            guard state.card == nil else { throw Failure.alreadyThere }
            let root = try roots().first.map { try self.root(account: $0) } ?? YapperRoot()
            let card = try YapperCard(
                root: root, name: name, tagline: tagline, color: color, monogram: monogram, revision: nextRevision(after: nil))
            // First: a card whose seed could not be kept would be nobody's.
            try keep(root)
            state.card = card
            _ = try renew(&state, with: root)
        }, then: { forgetErasure() })
    }

    public func edit(
        name: String, tagline: String, color: Int, monogram: String, photo: YapperPhotoChange = .keep
    ) throws {
        guard !YapperName.name(name).isEmpty else { throw Failure.emptyName }
        try change { state in
            guard let old = state.card else { throw Failure.noIdentity }
            let new = try YapperCard(
                root: root(of: old), name: name, tagline: tagline, color: color, monogram: monogram,
                revision: nextRevision(after: old.revision))
            if (new.name, new.tagline, new.color, new.monogram) != (old.name, old.tagline, old.color, old.monogram) { state.card = new }
            // Not a reason for a newer card: there is nothing about a photo in one.
            state.avatar = try changed(state.avatar, photo)
        }
    }

    /// Becomes who `root` is. When this device was somebody else, that one signs that it has moved, and
    /// contacts who hear of it follow.
    ///
    /// - Parameter onlyIfNobody: throws instead of replacing anybody, or bringing back who was deleted.
    ///   Looked at in the turn in which it is written, so that nobody gets in between.
    private func become(_ root: YapperRoot, _ share: YapperShare, from bundle: YapperBundle?, onlyIfNobody: Bool = false) throws {
        let current = Self.rootPrefix + share.card.yapperID
        try change({ state in
            let old = state.card
            if onlyIfNobody, old?.identityKey != share.card.identityKey {
                guard old == nil else { throw Failure.alreadyThere }
                guard try !wasErased() else { throw Failure.erased }
                guard try roots().allSatisfy({ $0 == current }) else { throw Failure.alreadyThere }
            }
            // First: until the file says who this device is now, both seeds are needed. With nobody asked, which
            // is with every sync, the one that is there is not written again. By hand it is: a recovery kit has
            // to mend one that is damaged.
            if try !onlyIfNobody || old == nil || !roots().contains(current) { try keep(root) }
            if let old, old.identityKey == share.card.identityKey {
                state.card = YapperCard.later(old, share.card)
                state.avatar = YapperAvatar.later(state.avatar, bundle?.avatar)
            } else {
                // Theirs, as the card is. A kit has none, and an older Yap knows of none.
                state.avatar = YapperAvatar.later(bundle?.avatar, nil) ?? state.avatar
                if let old {
                    state.moves.append(try YapperMovedToCert(from: self.root(of: old), to: root, now: now()))
                }
                state.card = share.card
            }
            state.moves = Self.joined(state.moves, share.moves, share.card)
            if let bundle { state.book.merge(bundle.book, you: share.card.identityKey) }
            state.book.remove(share.card.yapperID, now: now())
            try take(bundle?.photos, for: state)
            _ = try renew(&state, with: root)
        }, then: {
            // The old seed has signed, and there is no other use for it. When the lock comes on before it is
            // gone that is said, and doing the same again removes it.
            for account in (try? roots()) ?? [] where account != current {
                try requireUnlocked()
                try? secrets.remove(account)
            }
            forgetErasure()
        })
    }

    /// Deletes the identity, its keys, the contacts and the teams from this device. What stays is the mark
    /// that this was done, or the owner's other device would bring all of it back with the next sync.
    public func erase() throws {
        try lock.withLock {
            try requireUnlocked()
            do {
                // Before anything goes: whatever happens next, it does not come back by itself.
                try secrets.save(Data([1]), Self.erasedAccount)
                // Then the file: without it nobody is anybody here.
                try file.remove()
                loaded = nil
                hasStrayPhotos = true
                // The keys go whatever becomes of the photos: without them those cannot be opened.
                let arePhotosGone = Result { try photos?.photoNames().forEach { try photos?.removePhoto($0) } }
                for account in try secrets.accounts() where account != Self.erasedAccount { try secrets.remove(account) }
                try arePhotosGone.get()
            } catch { throw Failure.notSaved }
        }
    }

    /// Its owner wants the ID of their other device here after all: it may come by itself again.
    public func takeBackErasure() throws {
        try lock.withLock {
            try requireUnlocked()
            do { try secrets.remove(Self.erasedAccount) } catch { throw Failure.notSaved }
        }
    }

    public func setVisibility(_ mode: YapperVisibility.Mode) throws {
        try change { $0.visibility = YapperVisibility(mode, at: now()) }
    }

    // MARK: Photos

    /// The JPEG. Nil when it is still to come from another device.
    public func photo(_ avatar: YapperAvatar) throws -> Data? {
        guard let hash = avatar.hash else { return nil }
        return try lock.withLock {
            guard try state().photos.contains(hash) else { return nil }
            try requirePhotosOpen()
            let photo = try open(hash)
            try requirePhotosOpen()
            return photo
        }
    }

    /// A photo for a contact, which nobody but the user gets to see.
    public func setPhoto(_ photo: YapperPhotoChange, ofContact id: String) throws {
        try change { state in
            guard let contact = state.book.contacts.first(where: { $0.id == id }) else { throw YapperBook.Failure.unknown }
            try state.book.setAvatar(changed(contact.avatar, photo), id)
        }
    }

    /// The photo is kept before anything says that there is one.
    private func changed(_ avatar: YapperAvatar?, _ photo: YapperPhotoChange) throws -> YapperAvatar? {
        switch photo {
        case .keep: return avatar
        case .remove:
            try requirePhotosOpen()
            return avatar?.hash == nil ? avatar : YapperAvatar(hash: nil, after: avatar, now: now())
        case .set(let jpeg):
            guard photos != nil else { throw Failure.notSaved }
            guard YapperPhoto.isAcceptable(jpeg) else { throw YapperPhoto.Failure.notAPicture }
            let hash = YapperPhoto.hash(jpeg)
            try keep(jpeg, hash)
            return hash == avatar?.hash ? avatar : YapperAvatar(hash: hash, after: avatar, now: now())
        }
    }

    private func photoKey() throws -> SymmetricKey {
        guard let key = try secrets.secret(Self.fileKeyAccount), key.count == 32 else { throw Failure.unreadable }
        return SymmetricKey(data: key)
    }

    private func keep(_ jpeg: Data, _ hash: Data) throws {
        guard let photos else { return }
        do {
            // Photos are kept before the file is, so there may be no key yet.
            let sealed = try ChaChaPoly.seal(jpeg, using: sealingKey(), authenticating: Self.photoMark + hash).combined
            try requirePhotosOpen()
            // Until something says whose it is, it is nobody's.
            hasStrayPhotos = true
            try photos.writePhoto(Self.photoMark + sealed, YapperPhoto.name(hash))
        } catch let failure as Failure { throw failure } catch { throw Failure.notSaved }
    }

    private func open(_ hash: Data) throws -> Data? {
        let sealed: Data?
        do { sealed = try photos?.photo(YapperPhoto.name(hash)) } catch { throw Failure.unreadable }
        guard let sealed else { return nil }
        guard sealed.starts(with: Self.photoMark),
              let box = try? ChaChaPoly.SealedBox(combined: Data(sealed.dropFirst(Self.photoMark.count))),
              let jpeg = try? ChaChaPoly.open(box, using: photoKey(), authenticating: Self.photoMark + hash),
              YapperPhoto.hash(jpeg) == hash else { throw Failure.unreadable }
        return jpeg
    }

    private func missingPhotos(_ state: State) -> Set<Data> {
        guard let photos, !state.photos.isEmpty else { return [] }
        // Names that cannot be read now are no reason to send for every photo.
        guard let names = try? Set(photos.photoNames()) else { return [] }
        return state.photos.filter { !names.contains(YapperPhoto.name($0)) }
    }

    /// Deletes the photos that belong to nobody any more. What cannot be deleted now is the next time.
    private func removeStrayPhotos(_ state: State) {
        guard hasStrayPhotos, let photos, !isLocked() else { return }
        let wanted = Set(state.photos.map(YapperPhoto.name))
        do {
            for name in try photos.photoNames() where !wanted.contains(name) { try photos.removePhoto(name) }
            hasStrayPhotos = false
        } catch {}
    }

    /// Keeps those that are somebody's and not here yet. One that cannot be kept is asked for again.
    private func take(_ sent: [Data]?, for state: State) throws {
        guard let sent, !sent.isEmpty, !arePhotosShut() else { return }
        let missing = missingPhotos(state)
        for jpeg in sent {
            let hash = YapperPhoto.hash(jpeg)
            guard missing.contains(hash), YapperPhoto.isAcceptable(jpeg) else { continue }
            do { try keep(jpeg, hash) } catch Failure.locked { throw Failure.locked } catch {}
        }
    }

    // MARK: Contacts

    public func preview(_ share: YapperShare, trust: YapperTrust) throws -> YapperBook.Outcome {
        try lock.withLock {
            let state = try state()
            return try state.book.preview(share, trust: trust, you: state.card?.identityKey, now: now())
        }
    }

    @discardableResult
    public func take(_ share: YapperShare, trust: YapperTrust) throws -> YapperBook.Outcome {
        try change { try $0.book.take(share, trust: trust, you: $0.card?.identityKey, now: now()) }
    }

    public func changeBook<T>(_ body: (inout YapperBook) throws -> T) throws -> T {
        try change { try body(&$0.book) }
    }

    /// The same on this device and on theirs, when each has the other's real key.
    public func safetyCode(with contact: YapperContact) throws -> String {
        try lock.withLock {
            guard let mine = try state().card else { throw Failure.noIdentity }
            return YapperSafetyCode.code(mine.identityKey, contact.card.identityKey)
        }
    }

    // MARK: Chats

    /// The keys of this device at work, for Chats. Throws `.locked` under Privacy Lock, and `.noIdentity`
    /// when this device is nobody's. Whoever asks lets go of them when the lock goes on.
    public func meshKeys() throws -> YapperMeshKeys {
        try lock.withLock {
            var state = try self.state()
            let root = try self.root(of: state.card)
            let device = try deviceKeys()
            // A certificate for keys that are gone from the Keychain is one for a device that is no more.
            if state.certificate.flatMap({ try? YapperDeviceCert(data: $0) })?.deviceID != device.deviceID { state.certificate = nil }
            if try renew(&state, with: root) { try write(state) }
            guard let card = state.card, let certificate = state.certificate.flatMap({ try? YapperDeviceCert(data: $0) }),
                  let keys = try? YapperMeshKeys(card: card, certificate: certificate, device: device, root: root)
            else { throw Failure.unreadable }
            try requireUnlocked()
            return keys
        }
    }

    // MARK: Recovery and other devices

    /// Takes a moment: not on the main thread.
    public func recoveryKit(passphrase: String) throws -> Data {
        let (root, share) = try lock.withLock { () -> (YapperRoot, YapperShare) in
            let state = try self.state()
            let root = try self.root(of: state.card)
            return (root, YapperShare(card: state.card!, moves: state.moves))
        }
        let kit = try YapperRecovery.seal(root, share, passphrase: passphrase)
        try requireUnlocked()
        return kit
    }

    /// Takes a moment: not on the main thread.
    public func restore(kit: Data, passphrase: String) throws {
        try requireUnlocked()
        let (root, share) = try YapperRecovery.open(kit, passphrase: passphrase)
        try become(root, share, from: nil)
    }

    /// - Parameter other: what the other device has sent. The photos that it has not got go along, as
    ///   many as there is room for: it asks for the rest again.
    func bundle(for other: YapperBundle? = nil) throws -> YapperBundle {
        try lock.withLock {
            let state = try self.state()
            let root = try self.root(of: state.card)
            var bundle = YapperBundle(
                seed: root.seedBytes, card: state.card!, moves: state.moves, book: state.book, avatar: state.avatar)
            if photos != nil, !arePhotosShut() { bundle.wants = Array(missingPhotos(state).prefix(YapperHandoff.maxWants)) }
            if let other, let wants = other.wants, !arePhotosShut() {
                bundle.photos = try given(state, Set(wants).union(state.photos.subtracting(other.book.photos(and: other.avatar))), beside: bundle)
            }
            try requireUnlocked()
            // The mute may have come on while they were being read.
            if arePhotosShut() { (bundle.wants, bundle.photos) = (nil, nil) }
            return bundle
        }
    }

    private func given(_ state: State, _ wanted: Set<Data>, beside bundle: YapperBundle) throws -> [Data] {
        // The user's own first.
        let hashes = [state.avatar?.hash].compactMap { $0 } + state.book.contacts.compactMap(\.avatar?.hash)
        var room = YapperHandoff.photoRoom(beside: try JSONEncoder().encode(bundle).count), given: [Data] = [], seen = Set<Data>()
        for hash in hashes where wanted.contains(hash) && seen.insert(hash).inserted {
            guard arePhotosOpen, let photo = try? open(hash), photo.count <= room else { continue }
            room -= photo.count
            given.append(photo)
        }
        return given
    }

    /// The same on two devices of one person when neither has anything to tell the other. Tells nothing
    /// to anybody who is not that person.
    func stamp() throws -> Data {
        struct Content: Encodable {
            var revision: UInt32?
            var moves: [Data]
            var book: YapperBook
            var avatar: YapperAvatar?
            var missing: [String]
            /// Another stamp once they are open, or what was held back until then would not be sent.
            var arePhotosShut: Bool
        }
        return try lock.withLock {
            let state = try self.state()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let content = try encoder.encode(Content(
                revision: state.card?.revision, moves: state.moves.map(\.data), book: state.book.inOneOrder, avatar: state.avatar,
                missing: missingPhotos(state).map(YapperPhoto.name).sorted(), arePhotosShut: arePhotosShut()))
            let key = try self.root(of: state.card).ownDevicesKey()
            try requireUnlocked()
            return Data(HMAC<SHA256>.authenticationCode(for: YapperID.label("handoff-stamp") + content, using: key))
        }
    }

    private static func proofInput(_ stamp: Data, _ question: Data) -> Data { YapperID.label("handoff-proof") + question + stamp }

    /// Shows whoever asked that this device has the seed, and that it did not hear the answer elsewhere.
    /// - Parameter question: which request of which two devices (`YapperHandoff.question`).
    func proof(of stamp: Data, for question: Data) throws -> Data {
        try lock.withLock {
            let key = try self.root(of: state().card).ownDevicesKey()
            try requireUnlocked()
            return Data(HMAC<SHA256>.authenticationCode(for: Self.proofInput(stamp, question), using: key))
        }
    }

    func isProof(_ proof: Data, of stamp: Data, for question: Data) throws -> Bool {
        try lock.withLock {
            let key = try self.root(of: state().card).ownDevicesKey()
            return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Self.proofInput(stamp, question), using: key)
        }
    }

    /// Becomes who the other device is.
    func adopt(_ bundle: YapperBundle) throws {
        try become(bundle.root(), bundle.share, from: bundle)
    }

    /// The same with nobody asked, so only when there is nothing to ask: this device is nobody and never
    /// was, or it is that person already. Throws `.alreadyThere` when it is somebody else, or still has the
    /// seed of somebody else, and `.erased` when its owner deleted their ID here.
    func adoptIfNobody(_ bundle: YapperBundle) throws {
        try become(bundle.root(), bundle.share, from: bundle, onlyIfNobody: true)
    }

    /// Who this device is, for keeping it in step with another.
    struct Standing: Sendable {
        var card: YapperCard?
        /// Of the card, the past, the contacts, the teams and the photos. Two devices of one person with the
        /// same one have nothing to tell each other. Nil when this device is nobody.
        var digest: Data?
        var wasErased = false
        /// The ID whose seed an earlier install left here, when there is nothing else.
        var forgottenID: String?
    }

    func standing() throws -> Standing {
        try lock.withLock {
            let state = try self.state()
            var standing = Standing(card: state.card)
            if let card = state.card {
                let moves = state.moves.map(\.data).sorted { $0.lexicographicallyPrecedes($1) }
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                let avatar = try state.avatar.map { try encoder.encode($0) } ?? Data()
                let missing = arePhotosShut() ? Data() : try encoder.encode(missingPhotos(state).map(YapperPhoto.name).sorted())
                standing.digest = try YapperID.hash(
                    "handoff-digest", card.data, moves.reduce(Data(), +), state.book.canonical(), avatar, missing)
            } else {
                standing.wasErased = try wasErased()
                standing.forgottenID = try forgottenID()
            }
            try requireUnlocked()
            return standing
        }
    }

    /// Takes over the contacts and the past of another device that is the same person by now. Its seed is
    /// the proof of that: with another one nothing is taken.
    func merge(_ bundle: YapperBundle) throws {
        _ = try bundle.root()
        try change { state in
            guard let card = state.card else { throw Failure.noIdentity }
            guard bundle.card.identityKey == card.identityKey else { throw YapperID.Failure.notAuthentic }
            state.card = YapperCard.later(card, bundle.card)
            state.moves = Self.joined(state.moves, bundle.moves, card)
            state.book.merge(bundle.book, you: card.identityKey)
            state.avatar = YapperAvatar.later(state.avatar, bundle.avatar)
            try take(bundle.photos, for: state)
        }
    }

    private static func joined(_ a: [YapperMovedToCert], _ b: [YapperMovedToCert], _ card: YapperCard) -> [YapperMovedToCert] {
        YapperShare(card: card, moves: a + b.filter { !a.contains($0) }).moves
    }
}
