import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import XCTest
@testable import YapCore

/// The photo of a Yapper ID and those of contacts: what is left of a picture, where it is kept, how it
/// gets to the user's other devices, and that nothing of it is there while Privacy Lock is on.
final class YapperPhotoTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    private final class MemoryFile: YapperFileStoring, @unchecked Sendable {
        var data: Data?
        var onWrite: () -> Void = {}
        func read() throws -> Data? { data }
        func write(_ data: Data) throws { self.data = data; onWrite() }
        func remove() throws { data = nil }
    }

    private final class MemoryPhotos: YapperPhotoStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String: Data] = [:]
        private var readCount = 0
        var fails = false
        var onRead: () -> Void = {}
        var files: [String: Data] { get { lock.withLock { kept } } set { lock.withLock { kept = newValue } } }
        var reads: Int { lock.withLock { readCount } }
        func photo(_ name: String) throws -> Data? {
            defer { onRead() }
            return try lock.withLock {
                readCount += 1
                if fails { throw YapperVault.Failure.unreadable }
                return kept[name]
            }
        }
        func writePhoto(_ data: Data, _ name: String) throws {
            if fails { throw YapperVault.Failure.notSaved }
            lock.withLock { kept[name] = data }
        }
        func removePhoto(_ name: String) throws {
            if fails { throw YapperVault.Failure.notSaved }
            lock.withLock { kept[name] = nil }
        }
        func photoNames() throws -> [String] { lock.withLock { kept.keys.sorted() } }
    }

    private final class Rig {
        let secrets = YapperMemorySecrets(), file = MemoryFile(), photos = MemoryPhotos(), locked = Flag(), shut = Flag()
        let vault: YapperVault
        init(_ kind: YapperDeviceKind = .iPhone) {
            let locked = locked, shut = shut
            vault = YapperVault(
                secrets: secrets, file: file, photos: photos, kind: kind, isLocked: { locked.isOn }, arePhotosShut: { shut.isOn },
                now: { YapperPhotoTests.now })
        }
        func set(_ photo: YapperPhotoChange) throws {
            let card = try vault.snapshot().card!
            try vault.edit(name: card.name, tagline: card.tagline, color: card.color, monogram: card.monogram, photo: photo)
        }
        func shown() throws -> Data? { try vault.snapshot().avatar.flatMap { try vault.photo($0) } }
        func add(_ name: String) throws -> YapperContact {
            try vault.take(YapperShare(card: YapperCard(root: YapperRoot(), name: name, revision: 1)), trust: .scannedInPerson).contact
        }
    }

    // MARK: - What is left of a picture

    func testNothingButThePictureIsLeft() throws {
        for type in ["public.jpeg", "public.heic", "public.png", "public.tiff"] {
            let taken = YapperPictures.file(YapperPictures.image(900, 600), as: type)
            if type != "public.png" {
                XCTAssertNotNil(YapperPictures.properties(taken)[kCGImagePropertyGPSDictionary], "\(type): there was something to take out")
            }
            let made = try YapperPhoto.make(from: taken), left = YapperPictures.properties(made)
            for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary,
                        kCGImagePropertyMakerAppleDictionary] {
                XCTAssertNil(left[key], "\(type) \(key)")
            }
            for word in ["Exif", "Secret", "2026:12", "http", "ICC_PROFILE", "Photoshop"] { XCTAssertNil(made.range(of: Data(word.utf8)), "\(type) \(word)") }
            let source = try XCTUnwrap(CGImageSourceCreateWithData(made as CFData, nil))
            XCTAssertNil(CGImageSourceCopyMetadataAtIndex(source, 0, nil).flatMap { CGImageMetadataCopyTags($0) as? [Any] }.flatMap { $0.isEmpty ? nil : $0 })
            XCTAssertTrue(YapperPhoto.isAcceptable(made))
            XCTAssertEqual(left[kCGImagePropertyPixelWidth] as? Int, 512)
            XCTAssertEqual(left[kCGImagePropertyPixelHeight] as? Int, 512)
        }
    }

    func testTheMiddleIsKeptTheRightWayUp() throws {
        // 1500 wide and 500 high: only the green third is in the square in the middle.
        let wide = try YapperPhoto.make(from: YapperPictures.file(YapperPictures.image(1_500, 500)))
        for x in [0.03, 0.5, 0.97] {
            let color = YapperPictures.color(wide, x: x)
            XCTAssertGreaterThan(color[1], 200, "\(x) \(color)")
            XCTAssertLessThan(color[0] + color[2], 80, "\(x) \(color)")
        }
        // Held on its side: what is red on the left of the file is at the top of the picture.
        let turned = try YapperPhoto.make(from: YapperPictures.file(YapperPictures.image(600, 600), orientation: 6))
        XCTAssertGreaterThan(YapperPictures.color(turned, x: 0.5, y: 0.1)[0], 200)
        XCTAssertGreaterThan(YapperPictures.color(turned, x: 0.5, y: 0.9)[2], 200)
        // A small one is not blown up, and a strip still makes a square.
        XCTAssertEqual(YapperPictures.properties(try YapperPhoto.make(from: YapperPictures.file(YapperPictures.image(90, 64))))[kCGImagePropertyPixelWidth] as? Int, 64)
        let strip = YapperPictures.properties(try YapperPhoto.make(from: YapperPictures.file(YapperPictures.image(12_000, 600))))
        XCTAssertEqual(strip[kCGImagePropertyPixelWidth] as? Int, 512)
        XCTAssertEqual(strip[kCGImagePropertyPixelHeight] as? Int, 512)
    }

    func testItIsNeverMoreThanAQuarterOfAMegabyte() throws {
        // Noise, which a JPEG can do nothing with.
        let made = try YapperPhoto.make(from: YapperPictures.file(YapperPictures.image(2_000, 1_600, noisy: true), as: "public.png"))
        XCTAssertLessThanOrEqual(made.count, YapperPhoto.maxBytes)
        XCTAssertGreaterThan(made.count, 100_000)
        XCTAssertTrue(YapperPhoto.isAcceptable(made))
        for (wrong, failure) in [(Data(), YapperPhoto.Failure.notAPicture), (Data("no picture".utf8), .notAPicture), (Data(count: YapperPhoto.maxSourceBytes + 1), .tooLarge)] {
            XCTAssertThrowsError(try YapperPhoto.make(from: wrong)) { XCTAssertEqual($0 as? YapperPhoto.Failure, failure) }
        }
    }

    func testAnythingAddedToAPhotoIsSeen() throws {
        let photo = YapperPictures.photo()
        XCTAssertEqual(YapperPhoto.bare(photo), photo)
        XCTAssertFalse(YapperPhoto.isAcceptable(photo + Data("after the end".utf8)))
        XCTAssertFalse(YapperPhoto.isAcceptable(Data(photo.dropLast(2))))
        var tagged = Data(photo.prefix(2)) + [0xFF, 0xE1, 0x00, 0x08] + Data("Exif\0\0".utf8) + photo.dropFirst(2)
        XCTAssertFalse(YapperPhoto.isAcceptable(tagged))
        XCTAssertEqual(YapperPhoto.bare(tagged), photo)
        tagged = Data(photo.dropLast(2)) + [0xFF, 0xFE, 0x00, 0x05, 0x61, 0x62, 0x63, 0xFF, 0xD9]
        XCTAssertFalse(YapperPhoto.isAcceptable(tagged), "a comment behind the picture")
        XCTAssertEqual(YapperPhoto.bare(tagged), photo)
        XCTAssertFalse(YapperPhoto.isAcceptable(YapperPictures.file(YapperPictures.image(600, 600))))
        // Lengths that lead out of the file.
        for wrong in [[0xFF, 0xD8], [0xFF, 0xD8, 0xFF], [0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF], [0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x00, 0xFF, 0xD9]] as [[UInt8]] {
            XCTAssertNil(YapperPhoto.bare(Data(wrong)))
        }
    }

    // MARK: - Which one is meant

    func testTheLaterOneIsMeantWhicheverWayRoundTheyAre() {
        let one = YapperAvatar(hash: YapperPhoto.hash(Data([1])), after: nil, now: Self.now)
        XCTAssertEqual(one.hash?.count, 32)
        // The clock was set back, and it is newer all the same.
        let two = YapperAvatar(hash: YapperPhoto.hash(Data([2])), after: one, now: .distantPast)
        XCTAssertEqual(two.revision, one.revision + 1)
        let gone = YapperAvatar(hash: nil, after: two, now: Self.now)
        for (a, b) in [(one, two), (two, one)] { XCTAssertEqual(YapperAvatar.later(a, b), two) }
        for (a, b) in [(two, gone), (gone, two)] { XCTAssertEqual(YapperAvatar.later(a, b), gone) }
        let same = YapperAvatar(hash: YapperPhoto.hash(Data([3])), after: nil, now: Self.now)
        XCTAssertEqual(YapperAvatar.later(one, same), YapperAvatar.later(same, one))
        XCTAssertEqual(YapperAvatar.later(nil, one), one)
        XCTAssertNil(YapperAvatar.later(nil, nil))
        XCTAssertNil(YapperAvatar.later(nil, YapperAvatar(hash: Data([1, 2]), after: nil, now: Self.now)), "not a hash")
    }

    // MARK: - The vault

    func testAPhotoIsKeptSealedChangedAndRemoved() throws {
        let rig = Rig(), first = YapperPictures.photo(1), second = YapperPictures.photo(2)
        try rig.vault.create(name: "Raj")
        let card = try rig.vault.snapshot().card, link = try rig.vault.snapshot().share?.link
        XCTAssertNil(try rig.vault.snapshot().avatar)
        try rig.set(.set(first))
        let one = try XCTUnwrap(rig.vault.snapshot().avatar)
        XCTAssertEqual(one.hash, Data(SHA256.hash(data: first)))
        XCTAssertEqual(try rig.shown(), first)
        // Nothing about it is in what is handed to others.
        XCTAssertEqual(try rig.vault.snapshot().card, card)
        XCTAssertEqual(try rig.vault.snapshot().share?.link, link)
        XCTAssertLessThanOrEqual(try XCTUnwrap(card).data.count, 162)
        XCTAssertEqual(rig.photos.files.count, 1)
        let file = try XCTUnwrap(rig.photos.files.values.first)
        XCTAssertNil(file.range(of: first.prefix(40)))
        XCTAssertFalse(YapperPhoto.isAcceptable(file))

        try rig.set(.set(first))
        XCTAssertEqual(try rig.vault.snapshot().avatar, one, "the same one again")
        try rig.set(.set(second))
        let two = try XCTUnwrap(rig.vault.snapshot().avatar)
        XCTAssertGreaterThan(two.revision, one.revision)
        XCTAssertEqual(try rig.shown(), second)
        XCTAssertNil(try rig.vault.photo(one), "nobody's any more")
        XCTAssertEqual(rig.photos.files.count, 1)
        try rig.vault.edit(name: "Raj S", tagline: "", color: 1, monogram: "R")
        XCTAssertEqual(try rig.shown(), second, "an edit that says nothing of it leaves it")

        try rig.set(.remove)
        XCTAssertNil(try rig.shown())
        XCTAssertEqual(rig.photos.files, [:])
        XCTAssertGreaterThan(try XCTUnwrap(rig.vault.snapshot().avatar).revision, two.revision, "for the other devices")
        XCTAssertThrowsError(try rig.set(.set(YapperPictures.file(YapperPictures.image(600, 600)))), "one that still says where it was taken")
        XCTAssertEqual(rig.photos.files, [:])
    }

    func testPhotosGoWithTheirContactAndWithTheIdentity() throws {
        let rig = Rig()
        try rig.vault.create(name: "Raj")
        try rig.set(.set(YapperPictures.photo(1)))
        let maya = try rig.add("Maya"), ben = try rig.add("Ben")
        try rig.vault.setPhoto(.set(YapperPictures.photo(2)), ofContact: maya.id)
        try rig.vault.setPhoto(.set(YapperPictures.photo(3)), ofContact: ben.id)
        XCTAssertEqual(rig.photos.files.count, 3)
        let avatar = try XCTUnwrap(rig.vault.snapshot().book.contact(maya.id)?.avatar)
        XCTAssertEqual(try rig.vault.photo(avatar), YapperPictures.photo(2))
        try rig.vault.changeBook { $0.remove(maya.id) }
        XCTAssertEqual(rig.photos.files.count, 2)
        XCTAssertNil(try rig.vault.photo(avatar))
        XCTAssertThrowsError(try rig.vault.setPhoto(.set(YapperPictures.photo(2)), ofContact: maya.id))
        XCTAssertEqual(try rig.vault.snapshot().book.contacts.count, 1)
        // Added again, they are somebody without a photo. The one another device still has is older.
        let again = try rig.vault.changeBook {
            try $0.take(YapperShare(card: maya.card), trust: .addedViaLink, you: nil, now: Self.now.addingTimeInterval(5)).contact
        }
        XCTAssertNil(again.avatar?.hash)
        XCTAssertEqual(YapperAvatar.later(again.avatar, avatar), again.avatar)
        // One photo of two people is there until neither has it.
        try rig.vault.setPhoto(.set(YapperPictures.photo(3)), ofContact: maya.id)
        try rig.vault.setPhoto(.remove, ofContact: ben.id)
        XCTAssertEqual(rig.photos.files.count, 2)
        try rig.vault.erase()
        XCTAssertEqual(rig.photos.files, [:])
        XCTAssertNil(rig.file.data)
    }

    func testAPhotoFollowsAContactWhoMoved() throws {
        let rig = Rig(), old = YapperRoot(), new = YapperRoot()
        try rig.vault.create(name: "Raj")
        let maya = try rig.vault.take(YapperShare(card: YapperCard(root: old, name: "Maya", revision: 1)), trust: .scannedInPerson).contact
        try rig.vault.setPhoto(.set(YapperPictures.photo(2)), ofContact: maya.id)
        let moved = YapperShare(
            card: try YapperCard(root: new, name: "Maya", revision: 2), moves: [try YapperMovedToCert(from: old, to: new, now: Self.now)])
        let now = try rig.vault.take(moved, trust: .addedViaLink).contact
        XCTAssertNotEqual(now.id, maya.id)
        XCTAssertEqual(try now.avatar.flatMap { try rig.vault.photo($0) }, YapperPictures.photo(2))
    }

    func testAFileFromBeforePhotosOpensAndADamagedPhotoCostsNothingElse() throws {
        let rig = Rig(), locked = rig.locked
        // As the Yap before this one keeps it: no word of a photo anywhere.
        try rig.vault.create(name: "Raj")
        _ = try rig.add("Maya")
        let old = YapperVault(secrets: rig.secrets, file: rig.file, kind: .iPhone, isLocked: { locked.isOn })
        XCTAssertEqual(try old.snapshot().book.contacts.map(\.name), ["Maya"])
        XCTAssertThrowsError(try old.edit(name: "Raj", tagline: "", color: 0, monogram: "R", photo: .set(YapperPictures.photo())))
        try rig.set(.set(YapperPictures.photo()))
        let name = try XCTUnwrap(rig.photos.files.keys.first)
        rig.photos.files[name] = Data(try XCTUnwrap(rig.photos.files[name]).dropLast())
        XCTAssertThrowsError(try rig.shown()) { XCTAssertEqual($0 as? YapperVault.Failure, .unreadable) }
        XCTAssertEqual(try rig.vault.snapshot().card?.name, "Raj")
        // One that somebody else put there under its name.
        rig.photos.files["stray"] = Data([1])
        try rig.set(.set(YapperPictures.photo(4)))
        XCTAssertEqual(rig.photos.files.count, 1)
    }

    // MARK: - Privacy Lock

    func testLockedNoPhotoIsReadKeptOrRemoved() throws {
        let rig = Rig()
        try rig.vault.create(name: "Raj")
        try rig.set(.set(YapperPictures.photo(1)))
        let maya = try rig.add("Maya"), avatar = try XCTUnwrap(rig.vault.snapshot().avatar), before = rig.photos.files, file = rig.file.data
        rig.locked.isOn = true
        let reads = rig.photos.reads
        let calls: [() throws -> Void] = [
            { _ = try rig.vault.photo(avatar) }, { try rig.vault.setPhoto(.set(YapperPictures.photo(2)), ofContact: maya.id) },
            { try rig.vault.setPhoto(.remove, ofContact: maya.id) }, { _ = try rig.vault.bundle() }, { _ = try rig.vault.stamp() },
            { try rig.vault.edit(name: "R", tagline: "", color: 0, monogram: "R", photo: .set(YapperPictures.photo(2))) },
            { try rig.vault.edit(name: "R", tagline: "", color: 0, monogram: "R", photo: .remove) }, { try rig.vault.erase() },
        ]
        for call in calls { XCTAssertThrowsError(try call()) { XCTAssertEqual($0 as? YapperVault.Failure, .locked) } }
        XCTAssertEqual(rig.photos.reads, reads)
        XCTAssertEqual(rig.photos.files, before)
        XCTAssertEqual(rig.file.data, file)
        // It comes on while the photo is being read.
        rig.locked.isOn = false
        rig.photos.onRead = { rig.locked.isOn = true }
        XCTAssertThrowsError(try rig.vault.photo(avatar)) { XCTAssertEqual($0 as? YapperVault.Failure, .locked) }
    }

    @MainActor
    func testLockingLetsGoOfEveryPhotoInTheSameTurn() async throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault)
        try rig.vault.create(name: "Raj")
        try rig.set(.set(YapperPictures.photo(1)))
        model.setLocked(false)
        model.reload()
        let avatar = try XCTUnwrap(model.snapshot.avatar)
        XCTAssertNil(model.picture(of: avatar))
        await model.loadPicture(of: avatar)
        XCTAssertNotNil(model.picture(of: avatar))
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        XCTAssertNotNil(model.draft?.picture)

        rig.locked.isOn = true
        model.setLocked(true)
        XCTAssertTrue(model.pictures.isEmpty)
        XCTAssertNil(model.picture(of: avatar))
        XCTAssertNil(model.draft)
        XCTAssertNil(model.snapshot.avatar)
        let reads = rig.photos.reads
        await model.loadPicture(of: avatar)
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        model.draftNoPhoto()
        XCTAssertEqual(rig.photos.reads, reads, "nothing is read")
        XCTAssertNil(model.draft)
        await assertSaves(model, "X", false)

        // The page says unlocked, and what is saved says locked: what is saved counts.
        rig.locked.isOn = false
        model.setLocked(false)
        rig.locked.isOn = true
        await model.loadPicture(of: avatar)
        XCTAssertTrue(model.isLocked)
        XCTAssertTrue(model.pictures.isEmpty)

        // It comes on, and goes off again, while one is being read: that one is not shown.
        rig.locked.isOn = false
        model.setLocked(false)
        let started = expectation(description: "reading")
        rig.photos.onRead = { started.fulfill(); Thread.sleep(forTimeInterval: 0.3) }
        let loading = Task { await model.loadPicture(of: avatar) }
        await fulfillment(of: [started], timeout: 10)
        rig.photos.onRead = {}
        model.lockForAMoment()
        await loading.value
        XCTAssertTrue(model.pictures.isEmpty)
        await model.loadPicture(of: avatar)
        XCTAssertNotNil(model.picture(of: avatar))
    }

    /// Privacy Mute on a Mac: names stay, and photos do not.
    @MainActor
    func testPhotosAloneCanBeShut() async throws {
        let rig = Rig(.mac), model = YapperModel(vault: rig.vault)
        try rig.vault.create(name: "Raj")
        try rig.set(.set(YapperPictures.photo(1)))
        model.setLocked(false)
        model.reload()
        let avatar = try XCTUnwrap(model.snapshot.avatar)
        await model.loadPicture(of: avatar)
        XCTAssertNotNil(model.picture(of: avatar))
        rig.shut.isOn = true
        model.photoPrivacyChanged()
        XCTAssertTrue(model.pictures.isEmpty)
        XCTAssertTrue(model.arePhotosHidden)
        XCTAssertEqual(model.snapshot.card?.name, "Raj")
        let reads = rig.photos.reads
        await model.loadPicture(of: avatar)
        XCTAssertEqual(rig.photos.reads, reads)
        XCTAssertThrowsError(try rig.vault.photo(avatar)) { XCTAssertEqual($0 as? YapperVault.Failure, .photosShut) }
        XCTAssertThrowsError(try rig.set(.remove))
        await assertSaves(model, "Raj S", true, "the rest can be changed")
        let bundle = try rig.vault.bundle(for: rig.vault.bundle())
        XCTAssertNil(bundle.photos)
        XCTAssertNil(bundle.wants)
        // Nobody has said so, and it is asked all the same.
        rig.shut.isOn = false
        model.photoPrivacyChanged()
        await model.loadPicture(of: avatar)
        XCTAssertNotNil(model.picture(of: avatar))
        rig.shut.isOn = true
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        XCTAssertTrue(model.pictures.isEmpty)
        XCTAssertNil(model.draft)
    }

    @MainActor
    func testADraftIsKeptOnlyWhenItIsSaved() async throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault)
        try rig.vault.create(name: "Raj")
        model.setLocked(false)
        model.reload()
        var edits = 0
        model.onEdited = { edits += 1 }
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        XCTAssertNotNil(model.draft)
        model.dropDraft()
        await assertSaves(model, "Raj", true)
        XCTAssertNil(model.snapshot.avatar)
        XCTAssertEqual(rig.photos.files, [:])
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        await assertSaves(model, "Raj", true)
        XCTAssertNotNil(model.picture(of: model.snapshot.avatar), "shown at once")
        XCTAssertNil(model.draft)
        model.draftNoPhoto()
        await assertSaves(model, "Raj", true)
        XCTAssertNil(model.snapshot.avatar?.hash)
        XCTAssertTrue(model.pictures.isEmpty)
        XCTAssertEqual(rig.photos.files, [:])
        await model.draft(photo: Data("no picture".utf8))
        XCTAssertNil(model.draft)
        XCTAssertEqual(model.problem, YapperPhoto.Failure.notAPicture.errorDescription)
        XCTAssertEqual(edits, 3)
        let maya = try rig.add("Maya")
        model.reload()
        await model.setPhoto(YapperPictures.file(YapperPictures.image(300, 300)), ofContact: maya.id)
        let avatar = model.snapshot.book.contact(maya.id)?.avatar
        await model.loadPicture(of: avatar)
        XCTAssertNotNil(model.picture(of: avatar))
        model.attempt { try $0.changeBook { $0.remove(maya.id) } }
        XCTAssertTrue(model.pictures.isEmpty)
        XCTAssertEqual(edits, 5)
    }

    // MARK: - The other device

    private final class Pair: @unchecked Sendable {
        let phone = Rig(.iPhone), mac = Rig(.mac)
        let tokens = YapInMemoryTokenStore(), macKey = YapperHandoff.PrivateKey()
        var paired = YapPairedMac(macName: "Studio", token: "secret", lastHost: "10.0.0.2")
        private let lock = NSLock()
        private var asked: [YapperHandoff.Operation] = []
        private var largest = 0
        /// A Yap from before photos: it knows none of the new words and sends none.
        var isOld = false
        /// Says it is who the iPhone is, and has not got the seed.
        var liesAbout: YapperCard?

        init() { paired.noteSealedPairing(key: macKey.publicKey.rawRepresentation) }

        func operations() -> [YapperHandoff.Operation] { lock.withLock { defer { asked = [] }; return asked } }
        var largestBody: Int { lock.withLock { largest } }

        private static func aged(_ bundle: YapperBundle) throws -> YapperBundle {
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(bundle)) as! [String: Any]
            for key in ["avatar", "wants", "photos"] { json[key] = nil }
            var book = json["book"] as! [String: Any]
            book["contacts"] = (book["contacts"] as! [[String: Any]]).map { $0.filter { $0.key != "avatar" } }
            json["book"] = book
            return try JSONDecoder().decode(YapperBundle.self, from: JSONSerialization.data(withJSONObject: json))
        }

        func answer(_ request: YapHTTPRequest) throws -> YapHTTPResponse {
            let phoneKey = YapSyncIdentity.key(in: tokens).publicKey.rawRepresentation, own = macKey.publicKey.rawRepresentation
            let asked = try JSONDecoder().decode(YapperHandoff.Request.self, from: request.body)
            var answer = YapperHandoff.Answer()
            if asked.operation == .status {
                answer.card = try liesAbout ?? mac.vault.snapshot().card
                if !isOld, answer.card != nil {
                    let stamp = try liesAbout == nil ? mac.vault.stamp() : YapperID.randomBytes(32)
                    answer.stamp = stamp
                    answer.proof = try liesAbout == nil
                        ? mac.vault.proof(of: stamp, for: YapperHandoff.question(nonce: asked.nonce, phone: phoneKey, mac: own)) : YapperID.randomBytes(32)
                }
            } else {
                var theirs = try YapperHandoff.open(XCTUnwrap(asked.envelope), .toMac, with: macKey, from: phoneKey, nonce: asked.nonce)
                if isOld { theirs = try Self.aged(theirs) }
                if asked.operation == .send { try mac.vault.adopt(theirs) } else { try mac.vault.merge(theirs) }
                var back = try mac.vault.bundle(for: theirs)
                if isOld { back = try Self.aged(back) }
                answer.envelope = try YapperHandoff.seal(back, .toPhone, from: macKey, to: phoneKey, nonce: asked.nonce)
            }
            let body = try JSONEncoder().encode(answer)
            lock.withLock {
                self.asked.append(asked.operation)
                largest = max(largest, request.body.count, body.count)
            }
            return YapHTTPResponse(status: 200, body: body)
        }

        private struct Wire: YapSyncTransport {
            let pair: Pair
            func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
                try pair.answer(request)
            }
        }

        var client: YapperHandoffClient {
            let locked = phone.locked
            return YapperHandoffClient(
                transport: Wire(pair: self), versions: YapMacVersionCheck(gate: .lenient), vault: phone.vault, tokens: tokens,
                isPrivacyLocked: { locked.isOn })
        }

        /// The same person on both.
        func join() async throws {
            try phone.vault.create(name: "Raj")
            try await client.send(client.begin(with: paired))
            _ = operations()
        }
    }

    func testAPhotoGoesToTheMacIsChangedThereAndIsRemovedOnBoth() async throws {
        let pair = Pair(), client = pair.client, first = YapperPictures.photo(1), second = YapperPictures.photo(2)
        try await pair.join()
        let settled = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertNotNil(settled)
        XCTAssertEqual(pair.operations(), [.status], "nothing to tell, and no seed sent")

        try pair.phone.set(.set(first))
        _ = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertEqual(try pair.mac.shown(), first)
        XCTAssertEqual(try pair.mac.vault.snapshot().avatar, try pair.phone.vault.snapshot().avatar)
        _ = pair.operations()
        _ = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertEqual(pair.operations(), [.status])

        try pair.mac.set(.set(second))
        _ = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertEqual(try pair.phone.shown(), second)
        XCTAssertEqual(pair.phone.photos.files.count, 1)

        try pair.phone.set(.remove)
        _ = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertNil(try pair.mac.shown())
        XCTAssertEqual(pair.mac.photos.files, [:])
        XCTAssertEqual(pair.phone.photos.files, [:])
        // Not brought back by whoever still had it.
        _ = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertNil(try pair.phone.shown())
        XCTAssertEqual(try pair.phone.vault.stamp(), try pair.mac.vault.stamp())
    }

    func testAPhotoGoesAlongWithAHandoffBothWays() async throws {
        let pair = Pair(), client = pair.client
        try pair.phone.vault.create(name: "Raj")
        try pair.phone.set(.set(YapperPictures.photo(1)))
        try await client.send(client.begin(with: pair.paired))
        XCTAssertEqual(try pair.mac.shown(), YapperPictures.photo(1))
    }

    func testPhotosOfManyContactsFollowAFewAtATime() async throws {
        let pair = Pair(), client = pair.client
        try await pair.join()
        // As large as they get: only a few fit into one request.
        let noise = (0..<9).map { try! YapperPhoto.make(from: YapperPictures.file(YapperPictures.image(512, 512, noisy: true, seed: UInt64($0 + 50)), as: "public.png")) }
        for (index, photo) in noise.enumerated() {
            let rig = index % 2 == 0 ? pair.phone : pair.mac
            let contact = try rig.add("Person \(index)")
            try rig.vault.setPhoto(.set(photo), ofContact: contact.id)
        }
        _ = try await client.keepPhotosInStep(with: pair.paired)
        for rig in [pair.phone, pair.mac] {
            XCTAssertEqual(try rig.vault.snapshot().book.contacts.count, 9)
            XCTAssertEqual(try rig.vault.snapshot().missingPhotos, [])
            XCTAssertEqual(rig.photos.files.count, 9)
        }
        XCTAssertGreaterThan(pair.operations().filter { $0 == .merge }.count, 1)
        XCTAssertLessThanOrEqual(pair.largestBody, YapperHandoff.maxBodyBytes)
        XCTAssertEqual(try pair.phone.vault.stamp(), try pair.mac.vault.stamp())
        // A contact who is removed on one is gone from both, photo and all.
        let gone = try pair.mac.vault.snapshot().book.sorted[0]
        try pair.mac.vault.changeBook { $0.remove(gone.id, now: Self.now.addingTimeInterval(5)) }
        _ = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertEqual(pair.phone.photos.files.count, 8)
    }

    func testAMacFromBeforePhotosIsLeftAloneAndLosesNothing() async throws {
        let pair = Pair(), client = pair.client
        pair.isOld = true
        try await pair.join()
        try pair.phone.set(.set(YapperPictures.photo(1)))
        let maya = try pair.phone.add("Maya")
        try pair.phone.vault.setPhoto(.set(YapperPictures.photo(2)), ofContact: maya.id)
        let step = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertNil(step)
        XCTAssertEqual(pair.operations(), [.status])
        // The user asks for it: contacts go over, and what the Mac knows nothing of stays here.
        try await client.merge(with: pair.paired)
        XCTAssertEqual(pair.operations(), [.merge])
        XCTAssertEqual(try pair.mac.vault.snapshot().book.contacts.map(\.name), ["Maya"])
        XCTAssertEqual(pair.mac.photos.files, [:])
        XCTAssertEqual(try pair.phone.shown(), YapperPictures.photo(1))
        XCTAssertNotNil(try pair.phone.vault.snapshot().book.contact(maya.id)?.avatar?.hash)
        XCTAssertEqual(pair.phone.photos.files.count, 2)
    }

    /// What a merge sends has the seed in it, and nobody is asked. A Mac that has the card has to show more.
    func testNothingIsSentToAMacThatOnlySaysItIsTheSamePerson() async throws {
        let pair = Pair(), client = pair.client
        try pair.phone.vault.create(name: "Raj")
        try pair.phone.set(.set(YapperPictures.photo(1)))
        pair.liesAbout = try pair.phone.vault.snapshot().card
        let step = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertNil(step)
        XCTAssertEqual(pair.operations(), [.status])
        // A proof is for one request: heard once, it is worth nothing the next time.
        let stamp = try pair.phone.vault.stamp(), one = YapperHandoff.question(nonce: Data([1]), phone: Data([2]), mac: Data([3]))
        let proof = try pair.phone.vault.proof(of: stamp, for: one)
        XCTAssertTrue(try pair.phone.vault.isProof(proof, of: stamp, for: one))
        XCTAssertFalse(try pair.phone.vault.isProof(proof, of: stamp, for: YapperHandoff.question(nonce: Data([9]), phone: Data([2]), mac: Data([3]))))
        XCTAssertFalse(try pair.phone.vault.isProof(proof, of: Data(count: 32), for: one))
        // Somebody else on the Mac.
        pair.liesAbout = nil
        try pair.mac.vault.create(name: "Raj too")
        let other = try await client.keepPhotosInStep(with: pair.paired)
        XCTAssertNil(other)
        XCTAssertEqual(pair.operations(), [.status])
        pair.phone.locked.isOn = true
        do { _ = try await client.keepPhotosInStep(with: pair.paired); XCTFail("locked") } catch { XCTAssertEqual(error as? YapperVault.Failure, .locked) }
        XCTAssertEqual(pair.operations(), [])
    }

    func testWhatAnotherDeviceSendsIsLookedAt() async throws {
        let pair = Pair()
        try await pair.join()
        var bundle = try pair.phone.vault.bundle()
        let tagged = YapperPictures.file(YapperPictures.image(400, 400)), unknown = YapperPictures.photo(7)
        bundle.avatar = YapperAvatar(hash: YapperPhoto.hash(tagged), after: nil, now: Self.now)
        bundle.photos = [tagged, unknown, Data(count: 600_000)]
        try pair.mac.vault.merge(bundle)
        XCTAssertEqual(pair.mac.photos.files, [:], "one that says where it was taken, one that is nobody's, and one too large")
        XCTAssertNil(try pair.mac.shown())
        XCTAssertEqual(try pair.mac.vault.snapshot().missingPhotos, [YapperPhoto.hash(tagged)])
    }

    /// It is tried once more, and then left until something is different.
    func testWhatCannotBeBroughtInStepIsNotTriedForEver() async throws {
        let pair = Pair(), client = pair.client
        try await pair.join()
        try pair.phone.set(.set(YapperPictures.photo(1)))
        pair.mac.shut.isOn = true
        var last: YapperHandoffClient.PhotoStep?
        for _ in 0..<3 { last = try await client.keepPhotosInStep(with: pair.paired, last: last) }
        _ = pair.operations()
        last = try await client.keepPhotosInStep(with: pair.paired, last: last)
        XCTAssertEqual(pair.operations(), [.status])
        XCTAssertNil(try pair.mac.vault.snapshot().missingPhotos.first.flatMap { _ in pair.mac.photos.files.values.first })
        pair.mac.shut.isOn = false
        _ = try await client.keepPhotosInStep(with: pair.paired, last: last)
        XCTAssertEqual(try pair.mac.shown(), YapperPictures.photo(1))
    }

    // MARK: - What the first review found

    /// Somebody else switched the lock on, and the page has not been told: what is saved counts everywhere.
    @MainActor
    func testTheSavedLockCountsBeforeThePageIsTold() async throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault)
        try rig.vault.create(name: "Raj")
        try rig.set(.set(YapperPictures.photo(1)))
        let maya = try rig.add("Maya"), picked = YapperPictures.file(YapperPictures.image(300, 300))
        let ways: [(String, @MainActor () async -> Void)] = [
            ("draft", { await model.draft(photo: picked) }), ("remove", { model.draftNoPhoto() }),
            ("load", { await model.loadPicture(of: maya.avatar) }), ("contact", { await model.setPhoto(picked, ofContact: maya.id) }),
            ("contact, none", { await model.setPhoto(nil, ofContact: maya.id) }), ("save", { await assertSaves(model, "X", false) }),
        ]
        for (name, way) in ways {
            rig.locked.isOn = false
            model.setLocked(false)
            model.reload()
            let avatar = try XCTUnwrap(model.snapshot.avatar)
            await model.loadPicture(of: avatar)
            await model.draft(photo: picked)
            XCTAssertNotNil(model.picture(of: avatar), name)
            XCTAssertNotNil(model.draftPicture, name)
            let files = rig.photos.files, reads = rig.photos.reads

            rig.locked.isOn = true
            XCTAssertFalse(model.arePhotosOpen, name)
            XCTAssertNil(model.picture(of: avatar), name)
            XCTAssertNil(model.draftPicture, name)
            await way()
            XCTAssertTrue(model.isLocked, name)
            XCTAssertTrue(model.pictures.isEmpty, name)
            XCTAssertNil(model.draft, name)
            XCTAssertNil(model.snapshot.card, name)
            XCTAssertEqual(rig.photos.files, files, name)
            XCTAssertEqual(rig.photos.reads, reads, name)
            // Whoever shows a photo asks again when they were let go of, and that must come to an end.
            let round = model.pictureRound
            await model.loadPicture(of: avatar)
            model.draftNoPhoto()
            XCTAssertEqual(model.pictureRound, round, name)
        }
    }

    /// The mute alone, which nobody has told of either.
    @MainActor
    func testTheMuteCountsBeforeThePageIsTold() async throws {
        let rig = Rig(.mac), model = YapperModel(vault: rig.vault)
        try rig.vault.create(name: "Raj")
        try rig.set(.set(YapperPictures.photo(1)))
        model.setLocked(false)
        model.reload()
        let avatar = model.snapshot.avatar
        await model.loadPicture(of: avatar)
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        rig.shut.isOn = true
        XCTAssertNil(model.picture(of: avatar))
        XCTAssertNil(model.draftPicture)
        // The vault refuses the photo, and what is held goes with that.
        await assertSaves(model, "Raj", false)
        XCTAssertTrue(model.arePhotosHidden)
        XCTAssertTrue(model.pictures.isEmpty)
        XCTAssertNil(model.draft)
        XCTAssertFalse(model.isLocked)
    }

    /// The lock is asked right before a picture is decoded, and again after.
    @MainActor
    func testAPictureIsNotDecodedOnceTheLockIsOn() async throws {
        for (asked, isDecoded) in [(1, false), (2, true)] {
            let counter = Counter(), rig = Rig(), locked = rig.locked
            try rig.vault.create(name: "Raj")
            // Comes on when it is asked for the first or the second time off the main thread.
            let vault = YapperVault(secrets: rig.secrets, file: rig.file, photos: rig.photos, kind: .iPhone, isLocked: {
                if !Thread.isMainThread, counter.next() == asked { locked.isOn = true }
                return locked.isOn
            })
            let model = YapperModel(vault: vault)
            model.setLocked(false)
            model.reload()
            // Decoding this would say that it is no picture. Of one that is, the second question is the last.
            await model.draft(photo: isDecoded ? YapperPictures.file(YapperPictures.image(300, 300)) : Data("no picture".utf8))
            XCTAssertEqual(counter.count, asked)
            XCTAssertTrue(model.isLocked)
            XCTAssertNil(model.problem)
            XCTAssertNil(model.draft)
        }
    }

    @MainActor
    func testASavedPhotoIsNotHeldWhenPhotosWereShutMeanwhile() async throws {
        let rig = Rig(.mac), model = YapperModel(vault: rig.vault), shut = rig.shut
        try rig.vault.create(name: "Raj")
        model.setLocked(false)
        model.reload()
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        rig.file.onWrite = { shut.isOn = true }
        await assertSaves(model, "Raj", true)
        XCTAssertNotNil(model.snapshot.avatar?.hash, "it was saved")
        XCTAssertTrue(model.pictures.isEmpty)
        XCTAssertTrue(model.arePhotosHidden)

        // The lock, on and off again while it is being written.
        rig.file.onWrite = {}
        shut.isOn = false
        model.photoPrivacyChanged()
        await model.draft(photo: YapperPictures.file(YapperPictures.image(400, 300)))
        let writing = expectation(description: "writing"), goOn = DispatchSemaphore(value: 0)
        rig.file.onWrite = { writing.fulfill(); goOn.wait() }
        let saving = Task { await model.edit(name: "Raj", tagline: "", color: 0, monogram: "R") }
        await fulfillment(of: [writing], timeout: 10)
        rig.file.onWrite = {}
        // Lets go of the pictures at once, and then waits for the vault: the file has to go on by itself.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { goOn.signal() }
        model.lockForAMoment()
        _ = await saving.value
        XCTAssertTrue(model.pictures.isEmpty)
    }

    @MainActor
    func testNoMorePhotosAreHeldThanThereIsRoomFor() async throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault)
        try rig.vault.create(name: "Raj")
        for index in 0..<YapperModel.pictureLimit {
            let contact = try rig.add("Person \(index)")
            try rig.vault.setPhoto(.set(YapperPictures.photo(UInt64(index + 1))), ofContact: contact.id)
        }
        model.setLocked(false)
        model.reload()
        for contact in model.snapshot.book.contacts { await model.loadPicture(of: contact.avatar) }
        XCTAssertEqual(model.pictures.count, YapperModel.pictureLimit)
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        await assertSaves(model, "Raj", true)
        XCTAssertEqual(model.pictures.count, YapperModel.pictureLimit)
        XCTAssertNotNil(model.picture(of: model.snapshot.avatar))
        XCTAssertNil(model.picture(of: model.snapshot.book.contacts[0].avatar), "the oldest made room")
    }

    @MainActor
    func testACardIsWrittenOffTheMainThreadAndOnce() async throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault), onMain = Flag(), writes = Counter()
        try rig.vault.create(name: "Raj")
        model.setLocked(false)
        model.reload()
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        rig.file.onWrite = {
            _ = writes.next()
            if Thread.isMainThread { onMain.isOn = true }
        }
        let first = Task { await model.edit(name: "Raj S", tagline: "", color: 0, monogram: "R") }
        let second = Task { await model.edit(name: "Raj S", tagline: "", color: 0, monogram: "R") }
        let results = [await first.value, await second.value]
        XCTAssertEqual(results, [true, false], "pressed twice")
        XCTAssertEqual(writes.count, 1)
        XCTAssertFalse(onMain.isOn)
        XCTAssertFalse(model.isSaving)
        XCTAssertEqual(model.snapshot.card?.name, "Raj S")
        XCTAssertNotNil(model.picture(of: model.snapshot.avatar))
    }

    func testAMuteThatComesOnWhilePhotosAreReadSendsNone() throws {
        let rig = Rig(.mac), other = Rig()
        try rig.vault.create(name: "Raj")
        try other.vault.adopt(rig.vault.bundle())
        try rig.set(.set(YapperPictures.photo(1)))
        let maya = try rig.add("Maya")
        try rig.vault.setPhoto(.set(YapperPictures.photo(2)), ofContact: maya.id)
        let asks = try other.vault.bundle()
        XCTAssertEqual(try rig.vault.bundle(for: asks).photos?.count, 2)
        let reads = rig.photos.reads
        rig.photos.onRead = { rig.shut.isOn = true }
        let bundle = try rig.vault.bundle(for: asks)
        XCTAssertNil(bundle.photos)
        XCTAssertNil(bundle.wants)
        XCTAssertEqual(rig.photos.reads, reads + 1, "and the next one is not even read")
        XCTAssertEqual(bundle.book.contacts.count, 1)
    }

    /// No file has been written on this device, so there is no key to seal a photo with yet.
    func testANewDeviceKeepsThePhotosItIsHandedAtOnce() throws {
        let rig = Rig(), new = Rig(.mac)
        try rig.vault.create(name: "Raj")
        try rig.set(.set(YapperPictures.photo(1)))
        var bundle = try rig.vault.bundle()
        bundle.photos = [YapperPictures.photo(1)]
        try new.vault.adopt(bundle)
        XCTAssertEqual(try new.shown(), YapperPictures.photo(1))
        XCTAssertEqual(try new.vault.snapshot().missingPhotos, [])
        XCTAssertEqual(new.photos.files.count, 1)
        // Read again from what was written, with the one key there is.
        new.vault.releaseMemory()
        XCTAssertEqual(try new.shown(), YapperPictures.photo(1))
    }

    /// The views of the app are in no test target. What they ask, and in which order, is looked up.
    func testTheAppAsksTheLockBeforeItTakesAPhotoIn() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sheets = try String(contentsOf: ios.appendingPathComponent("Yap/Views/YapYapperSheets.swift"), encoding: .utf8)
        let app = try String(contentsOf: ios.appendingPathComponent("Yap/Services/YapYapperID.swift"), encoding: .utf8)
        XCTAssertTrue(sheets.contains(#"Button("Remove Photo", role: .destructive) { if !isLocked() { onRemove() } }"#))
        try assertInOrder(["private func take(", "!isLocked() else", "await load()", "!isLocked() else", "await onPick(data)"], in: sheets)
        try assertInOrder(["didFinishPickingMediaWithInfo", "guard !isLocked() else", "jpegData("], in: sheets)
        XCTAssertEqual(sheets.components(separatedBy: ".onDisappear { photoWork?.cancel() }").count, 3, "the editor and the contact")
        try assertInOrder([".onChange(of: yapper.isLocked)", "work?.cancel()"], in: sheets)
        XCTAssertFalse(sheets.contains("draft?.picture)"), "only by way of `draftPicture`")
        try assertInOrder(["static func app(", "YapperHandoffClient(", "isPrivacyLocked: { lock.isLocked }"], in: app)
    }

    private func assertInOrder(_ parts: [String], in text: String, line: UInt = #line) throws {
        var from = text.startIndex
        for part in parts {
            from = try XCTUnwrap(text.range(of: part, range: from..<text.endIndex), "\(part) is missing, or comes too early", line: line).upperBound
        }
    }

    // MARK: - On disk

    func testThePhotosAreInAPrivateFolderOutOfBackups() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yapper-photos-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let photos = YapperPhotoFolder(directory: folder), vault = YapperVault(
            secrets: YapperMemorySecrets(), file: YapperFile(directory: folder), photos: photos, kind: .iPhone, isLocked: { false })
        XCTAssertEqual(try photos.photoNames(), [])
        XCTAssertNil(try photos.photo("none"))
        try vault.create(name: "Raj")
        try vault.edit(name: "Raj", tagline: "", color: 0, monogram: "R", photo: .set(YapperPictures.photo()))
        let name = try XCTUnwrap(photos.photoNames().first), home = folder.appendingPathComponent("photos")
        let file = home.appendingPathComponent(name)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: home.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try home.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertNil(try Data(contentsOf: file).range(of: Data("JFIF".utf8)))
        XCTAssertEqual(YapPrivateFolder.Protection.complete.rawValue, 1)
        // What a write that was cut short left behind goes as well.
        try Data([1]).write(to: home.appendingPathComponent("\(name).\(UUID().uuidString).tmp"))
        try vault.erase()
        XCTAssertEqual(try photos.photoNames(), [])
    }
}

private extension YapperModel {
    func lockForAMoment() {
        setLocked(true)
        setLocked(false)
    }
}

/// Saves as the editor does, off the main thread.
@MainActor
private func assertSaves(
    _ model: YapperModel, _ name: String, _ expected: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
) async {
    let saved = await model.edit(name: name, tagline: "", color: 0, monogram: "R")
    XCTAssertEqual(saved, expected, message, file: file, line: line)
}

/// Pictures as a camera makes them, and what is left in a file.
enum YapperPictures {
    /// `noisy` ones cannot be made small. The left third is red, the middle green and the right third blue.
    static func image(_ width: Int, _ height: Int, noisy: Bool = false, seed: UInt64 = 1) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for (index, color) in [(1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)].enumerated() {
            context.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
            context.fill(CGRect(x: width * index / 3, y: 0, width: width / 3 + 1, height: height))
        }
        if noisy {
            let bytes = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
            var state = seed
            for index in 0..<width * height * 4 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes[index] = UInt8(truncatingIfNeeded: state >> 33)
            }
        }
        return context.makeImage()!
    }

    /// With where, when, and with what it was taken.
    static func file(_ image: CGImage, as type: String = "public.jpeg", orientation: Int = 1) -> Data {
        let data = NSMutableData(), destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:24 10:00:00", kCGImagePropertyExifLensModel: "SecretLens",
                kCGImagePropertyExifUserComment: "SecretComment"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 12.97, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 77.59, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "SecretMake", kCGImagePropertyTIFFModel: "SecretModel"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCByline: ["SecretName"]],
        ] as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    static func properties(_ data: Data) -> [CFString: Any] {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] } ?? [:]
    }

    /// Red, green and blue in the middle of the left edge, or at another place, from 0 to 1.
    static func color(_ data: Data, x: Double, y: Double = 0.5) -> [Int] {
        let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(data as CFData, nil)!, 0, nil)!
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(
            x: -x * Double(image.width - 1), y: -(1 - y) * Double(image.height - 1), width: Double(image.width), height: Double(image.height)))
        return pixel.prefix(3).map(Int.init)
    }

    /// A photo that is ready to be kept, another one for every seed.
    static func photo(_ seed: UInt64 = 1) -> Data {
        let size = 24 + Int(seed)
        return try! YapperPhoto.make(from: file(image(size, size, noisy: true, seed: seed)))
    }
}
