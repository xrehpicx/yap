import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import yap_helper

/// Photos of My Yapper ID on the Mac: its own files, its locks and Privacy Mute, and what a paired iPhone
/// gets from the engine itself. The rules are the shared ones, tried in YapCore's `YapperPhotoTests`.
final class YapperPhotoTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yapper-photo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private var home: URL { folder.appendingPathComponent("id", isDirectory: true) }

    private func files() throws -> [String] { try YapperPhotoFolder(directory: home).photoNames() }

    private func desk(_ gate: PeoplePrivacyGate, muted: PhoneSyncLiveFlag = PhoneSyncLiveFlag(false)) -> YapperDesk {
        let home = home
        let desk = YapperDesk(gate: gate) {
            YapperVault(
                secrets: YapperMemorySecrets(), file: YapperFile(directory: home), photos: YapperPhotoFolder(directory: home), kind: .mac,
                isLocked: $0, arePhotosShut: { muted.isOn })
        }
        desk.isPrivacyMuted = { muted.isOn }
        return desk
    }

    // MARK: - What is left of a picture

    func testNothingButASmallSquarePictureIsLeft() throws {
        let taken = YapperPictures.file(YapperPictures.image(1_800, 600))
        XCTAssertNotNil(YapperPictures.properties(taken)[kCGImagePropertyGPSDictionary])
        let made = try YapperPhoto.make(from: taken), left = YapperPictures.properties(made)
        for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary] {
            XCTAssertNil(left[key], "\(key)")
        }
        for word in ["Exif", "Secret", "2026:12", "http", "ICC_PROFILE"] { XCTAssertNil(made.range(of: Data(word.utf8)), word) }
        XCTAssertEqual(left[kCGImagePropertyPixelWidth] as? Int, 512)
        XCTAssertEqual(left[kCGImagePropertyPixelHeight] as? Int, 512)
        for x in [0.03, 0.97] { XCTAssertGreaterThan(YapperPictures.color(made, x: x)[1], 200, "the middle of it") }
        let noise = try YapperPhoto.make(from: YapperPictures.file(YapperPictures.image(1_400, 1_000, noisy: true), as: "public.png"))
        XCTAssertLessThanOrEqual(noise.count, YapperPhoto.maxBytes)
        XCTAssertFalse(YapperPhoto.isAcceptable(taken))
    }

    // MARK: - Files

    func testThePhotosAreInAPrivateFolderOutOfTimeMachine() throws {
        let photos = YapperPhotoFolder(directory: home), vault = YapperVault(
            secrets: YapperMemorySecrets(), file: YapperFile(directory: home), photos: photos, kind: .mac, isLocked: { false })
        try vault.create(name: "Raj")
        try vault.edit(name: "Raj", tagline: "", color: 0, monogram: "R", photo: .set(YapperPictures.photo()))
        let avatar = try XCTUnwrap(vault.snapshot().avatar)
        XCTAssertEqual(avatar.hash, Data(SHA256.hash(data: YapperPictures.photo())))
        XCTAssertEqual(try vault.photo(avatar), YapperPictures.photo())
        let name = try XCTUnwrap(files().first), inside = home.appendingPathComponent("photos"), file = inside.appendingPathComponent(name)
        XCTAssertEqual(try files().count, 1)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: inside.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try inside.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertNotEqual(try home.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "contacts are backed up as before")
        XCTAssertNil(try Data(contentsOf: file).range(of: Data("JFIF".utf8)))
        // What a write that was cut short left behind goes as well.
        try Data([1]).write(to: inside.appendingPathComponent(name + ".tmp"))
        try vault.edit(name: "Raj", tagline: "", color: 0, monogram: "R", photo: .remove)
        XCTAssertEqual(try files(), [])
        try vault.edit(name: "Raj", tagline: "", color: 0, monogram: "R", photo: .set(YapperPictures.photo(2)))
        try vault.erase()
        XCTAssertEqual(try files(), [])
    }

    func testTheRealPhotosAreOutOfReachOfATest() {
        XCTAssertThrowsError(try YapperPhotoFolder().photoNames())
        XCTAssertThrowsError(try YapperPhotoFolder().writePhoto(Data(), "x"))
    }

    // MARK: - The locks

    /// The screen, the Ambient Vault, and another user of this Mac.
    @MainActor
    func testEveryLockOfThisMacLetsGoOfThePhotosAtOnce() async throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), desk = desk(gate), model = desk.model
        gate.authenticate = { $0(true) }
        XCTAssertNotNil(model.attempt { try $0.create(name: "Raj") })
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        await assertSaves(model, "Raj", true)
        let avatar = try XCTUnwrap(model.snapshot.avatar)
        let locks: [(String, () -> Void, () -> Void)] = [
            ("screen", { gate.setScreenLocked(true) }, { gate.setScreenLocked(false) }),
            ("user", { gate.setUserAway(true) }, { gate.setUserAway(false) }),
            ("vault", { gate.setVaultOn(true) }, { gate.unlock() }),
        ]
        for (name, lock, unlock) in locks {
            await model.loadPicture(of: avatar)
            XCTAssertNotNil(model.picture(of: avatar), name)
            await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
            XCTAssertNotNil(model.draft, name)
            lock()
            XCTAssertTrue(model.pictures.isEmpty, name)
            XCTAssertNil(model.draft, name)
            XCTAssertNil(model.snapshot.avatar, name)
            await model.loadPicture(of: avatar)
            await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
            XCTAssertTrue(model.pictures.isEmpty, name)
            XCTAssertNil(model.draft, name)
            XCTAssertThrowsError(try model.vault.photo(avatar), name) { XCTAssertEqual($0 as? YapperVault.Failure, .locked) }
            unlock()
            XCTAssertEqual(model.snapshot.avatar, avatar, name)
        }
    }

    @MainActor
    func testPrivacyMuteTakesAwayThePhotosAndNotTheNames() async throws {
        let muted = PhoneSyncLiveFlag(false), desk = desk(PeoplePrivacyGate(isScreenLocked: false, observing: false), muted: muted), model = desk.model
        XCTAssertNotNil(model.attempt { try $0.create(name: "Raj") })
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        await assertSaves(model, "Raj", true)
        let avatar = try XCTUnwrap(model.snapshot.avatar)
        XCTAssertNotNil(model.picture(of: avatar))
        muted.set(true)
        model.photoPrivacyChanged()
        XCTAssertNil(model.picture(of: avatar))
        XCTAssertTrue(model.pictures.isEmpty)
        XCTAssertEqual(model.snapshot.card?.name, "Raj")
        await model.loadPicture(of: avatar)
        await model.draft(photo: YapperPictures.file(YapperPictures.image(300, 300)))
        XCTAssertNil(model.picture(of: avatar))
        XCTAssertNil(model.draft)
        muted.set(false)
        model.photoPrivacyChanged()
        await model.loadPicture(of: avatar)
        XCTAssertNotNil(model.picture(of: avatar))
    }

    /// The app wires the real switches, at the click and once the mute is in force.
    func testTheAppTellsThePageOfPrivacyMute() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/yap-helper/App.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("store.yapper.isPrivacyMuted = { [weak ambientController] in ambientController?.isPrivacyMutedOrAboutToBe ?? true }"))
        XCTAssertEqual(source.components(separatedBy: "yapper.model.photoPrivacyChanged()").count, 3)
        let mac = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/yap-helper/YapperID/YapperMac.swift"), encoding: .utf8)
        XCTAssertTrue(mac.contains("arePhotosShut: { mute.withLock { $0 }() }"))
    }

    // MARK: - The panel and what is dropped

    /// Stands in for the panel and the disk.
    @MainActor
    private final class Choosing {
        let picker = YapperPhotoPicker()
        private(set) var opened = 0, closed = 0
        private(set) var answer: (URL?) -> Void = { _ in }
        let reads = Reads()

        final class Reads: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var onRead: @Sendable () -> Void = {}
            var count: Int { lock.withLock { value } }
            func read() -> Data { lock.withLock { value += 1 }; onRead(); return Data([1]) }
        }

        init() {
            let reads = reads
            picker.read = { _ in reads.read() }
            picker.present = { [weak self] onDone in
                self?.opened += 1
                self?.answer = onDone
                return {
                    self?.closed += 1
                    // As the real one does when it is cancelled.
                    onDone(nil)
                }
            }
        }
    }

    /// Until everything that is under way on the main thread and off it has had its turn.
    @MainActor
    private func settle(_ isDone: () -> Bool = { false }) async {
        for _ in 0..<40 where !isDone() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @MainActor
    func testAnOpenPanelClosesWithEveryLockAndWhatItSaysThenIsForNobody() async throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), muted = PhoneSyncLiveFlag(false)
        let desk = desk(gate, muted: muted), model = desk.model, file = folder.appendingPathComponent("me.jpg")
        gate.authenticate = { $0(true) }
        XCTAssertNotNil(model.attempt { try $0.create(name: "Raj") })
        let locks: [(String, () -> Void, () -> Void)] = [
            ("screen", { gate.setScreenLocked(true) }, { gate.setScreenLocked(false) }),
            ("vault", { gate.setVaultOn(true) }, { gate.unlock() }),
            ("mute", { muted.set(true); model.photoPrivacyChanged() }, { muted.set(false); model.photoPrivacyChanged() }),
        ]
        for (name, lock, unlock) in locks {
            let choosing = Choosing(), picker = choosing.picker
            var picked = 0
            picker.choose(for: model) { _ in picked += 1 }
            XCTAssertEqual(choosing.opened, 1, name)
            lock()
            XCTAssertEqual(choosing.closed, 1, "\(name): in the same turn")
            choosing.answer(file)
            // Locked it does not open at all, and nothing can be dropped.
            picker.choose(for: model) { _ in picked += 1 }
            XCTAssertEqual(choosing.opened, 1, name)
            XCTAssertFalse(picker.drop([NSItemProvider(object: file as NSURL)], for: model) { _ in picked += 1 }, name)
            unlock()
            // A late answer to the panel from before is not one to a question from now.
            choosing.answer(file)
            await settle()
            XCTAssertEqual(choosing.reads.count, 0, name)
            XCTAssertEqual(picked, 0, name)
            picker.choose(for: model) { _ in picked += 1 }
            choosing.answer(file)
            await settle { picked > 0 }
            XCTAssertEqual(choosing.reads.count, 1, name)
            XCTAssertEqual(picked, 1, name)
            XCTAssertEqual(choosing.closed, 1, "\(name): it closed by itself")
        }
    }

    /// The mute is in force, and the page has not been told.
    @MainActor
    func testTheMuteIsAskedAfreshBeforeAnythingIsReadOrHandedOn() async throws {
        let muted = PhoneSyncLiveFlag(false), desk = desk(PeoplePrivacyGate(isScreenLocked: false, observing: false), muted: muted)
        let model = desk.model, file = folder.appendingPathComponent("me.jpg"), choosing = Choosing(), picker = choosing.picker
        XCTAssertNotNil(model.attempt { try $0.create(name: "Raj") })
        var picked = 0
        picker.choose(for: model) { _ in picked += 1 }
        muted.set(true)
        choosing.answer(file)
        await settle()
        XCTAssertEqual(choosing.reads.count, 0, "it came on while the panel was open")
        picker.choose(for: model) { _ in picked += 1 }
        XCTAssertEqual(choosing.opened, 1)
        XCTAssertFalse(picker.drop([NSItemProvider(object: file as NSURL)], for: model) { _ in picked += 1 })

        muted.set(false)
        choosing.reads.onRead = { muted.set(true) }
        picker.choose(for: model) { _ in picked += 1 }
        choosing.answer(file)
        await settle()
        XCTAssertEqual(choosing.reads.count, 1)
        XCTAssertEqual(picked, 0, "it came on while the file was being read")
    }

    @MainActor
    func testWhatIsDroppedIsForNobodyOnceALockCameOnOrTheWellIsGone() async throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), desk = desk(gate), model = desk.model
        XCTAssertNotNil(model.attempt { try $0.create(name: "Raj") })
        let file = folder.appendingPathComponent("me.jpg"), picture = YapperPictures.file(YapperPictures.image(90, 90))
        let image = NSItemProvider()
        image.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { $0(picture, nil); return nil }
        for (name, provider) in [("file", NSItemProvider(object: file as NSURL)), ("image", image)] {
            let choosing = Choosing(), picker = choosing.picker
            var picked = 0
            XCTAssertTrue(picker.drop([provider], for: model) { _ in picked += 1 }, name)
            await settle { picked > 0 }
            XCTAssertEqual(picked, 1, name)
            let reads = choosing.reads.count

            XCTAssertTrue(picker.drop([provider], for: model) { _ in picked += 1 }, name)
            gate.setScreenLocked(true)
            gate.setScreenLocked(false)
            await settle()
            XCTAssertEqual(picked, 1, name)
            XCTAssertTrue(picker.drop([provider], for: model) { _ in picked += 1 }, name)
            picker.stop()
            await settle()
            XCTAssertEqual(picked, 1, name)
            XCTAssertEqual(choosing.reads.count, reads, name)
        }
    }

    /// The shared rules, on this Mac's own files.
    func testAMacThatIsNobodyYetKeepsThePhotosItIsHandedAndAMuteHoldsThemBack() throws {
        let muted = PhoneSyncLiveFlag(false), own = folder.appendingPathComponent("phone")
        let phone = YapperVault(
            secrets: YapperMemorySecrets(), file: YapperFile(directory: own), photos: YapperPhotoFolder(directory: own), kind: .iPhone, isLocked: { false })
        // Asked for the photo it has got, it turns the mute on: that is after the reading has begun.
        let mac = YapperVault(
            secrets: YapperMemorySecrets(), file: YapperFile(directory: home), photos: MutingPhotos(YapperPhotoFolder(directory: home), muted),
            kind: .mac, isLocked: { false }, arePhotosShut: { muted.isOn })
        try phone.create(name: "Raj")
        let asks = try phone.bundle()
        try phone.edit(name: "Raj", tagline: "", color: 0, monogram: "R", photo: .set(YapperPictures.photo()))
        var bundle = try phone.bundle()
        bundle.photos = [YapperPictures.photo()]
        try mac.adopt(bundle)
        XCTAssertEqual(try mac.snapshot().missingPhotos, [])
        XCTAssertEqual(try files().count, 1)
        let back = try mac.bundle(for: asks)
        XCTAssertTrue(muted.isOn)
        XCTAssertNil(back.photos)
        XCTAssertNil(back.wants)
        muted.set(false)
        XCTAssertThrowsError(try mac.photo(XCTUnwrap(mac.snapshot().avatar))) { XCTAssertEqual($0 as? YapperVault.Failure, .photosShut) }
    }

    private struct MutingPhotos: YapperPhotoStoring {
        let folder: YapperPhotoFolder, muted: PhoneSyncLiveFlag
        init(_ folder: YapperPhotoFolder, _ muted: PhoneSyncLiveFlag) { (self.folder, self.muted) = (folder, muted) }
        func photo(_ name: String) throws -> Data? { defer { muted.set(true) }; return try folder.photo(name) }
        func writePhoto(_ data: Data, _ name: String) throws { try folder.writePhoto(data, name) }
        func removePhoto(_ name: String) throws { try folder.removePhoto(name) }
        func photoNames() throws -> [String] { try folder.photoNames() }
    }

    // MARK: - The iPhone, against the engine itself

    private struct Phone {
        let locked = PhoneSyncLiveFlag(false), key = YapperHandoff.PrivateKey(), mac: YapperVault, vault: YapperVault
        let engine: PhoneSyncEngine, token: String

        init(_ folder: URL) throws {
            let locked = locked, home = folder.appendingPathComponent("id", isDirectory: true), own = folder.appendingPathComponent("phone")
            mac = YapperVault(
                secrets: YapperMemorySecrets(), file: YapperFile(directory: home), photos: YapperPhotoFolder(directory: home), kind: .mac,
                isLocked: { locked.isOn }, now: { YapperPhotoTests.now })
            vault = YapperVault(
                secrets: YapperMemorySecrets(), file: YapperFile(directory: own), photos: YapperPhotoFolder(directory: own), kind: .iPhone,
                isLocked: { false }, now: { YapperPhotoTests.now })
            var host = PhoneSyncEngine.Host(readConfig: { Config() }, applyConfig: { _ in })
            host.historyURL = folder.appendingPathComponent("history.jsonl")
            host.now = { YapperPhotoTests.now }
            host.yapperID = YapperHandoffHost(vault: mac, approve: { _ in true })
            engine = PhoneSyncEngine(
                host: host, devices: PhoneSyncDeviceStore(url: folder.appendingPathComponent("devices.json")),
                stateURL: folder.appendingPathComponent("state.json"),
                diagnosticLog: PhoneSyncDiagnosticLog(url: folder.appendingPathComponent("iphone.log")),
                telemetry: PhoneResourceTelemetryStore(root: folder.appendingPathComponent("telemetry")))
            token = try engine.devices.pair(
                deviceId: "IPHONE-1", deviceName: "iPhone", sealedOnly: true, publicKey: key.publicKey.rawRepresentation)
        }

        func ask(_ operation: YapperHandoff.Operation, _ bundle: YapperBundle? = nil)
            async throws -> (status: Int, answer: YapperHandoff.Answer?, back: YapperBundle?, question: Data)
        {
            let nonce = YapperID.randomBytes(16), mac = try engine.identity.key().publicKey.rawRepresentation
            let envelope = try bundle.map { try YapperHandoff.seal($0, .toMac, from: key, to: mac, nonce: nonce) }
            let body = try JSONEncoder().encode(YapperHandoff.Request(operation: operation, nonce: nonce, envelope: envelope))
            let keys = PhoneSyncE2EE.Keys(token: token)
            let header = PhoneSyncE2EE.Header(
                direction: .toMac, keys: keys, instance: engine.sealedWindow.instance, sequence: 1, timestamp: 1_800_000_000_000)
            var context = PhoneSyncE2EE.Context(method: "POST", target: YapperHandoff.path)
            let sealed = try PhoneSyncE2EE.seal(.init(body: body), header: header, context: context, keys: keys)
            context.requestSalt = header.salt
            let response = await engine.respond(
                to: PhoneSyncHTTPRequest(
                    method: "POST", path: YapperHandoff.path,
                    headers: ["authorization": PhoneSyncE2EE.Header.authorization(sealed.header)], body: sealed.body),
                connection: PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391))
            let opened = try PhoneSyncE2EE.open(PhoneSyncE2EE.envelope(inAnswer: response.body), direction: .toPhone, context: context, keys: keys)
            let answer = try? JSONDecoder().decode(YapperHandoff.Answer.self, from: opened.frame.body)
            let back = try answer?.envelope.map { try YapperHandoff.open($0, .toPhone, with: key, from: mac, nonce: nonce) }
            return (opened.frame.status, answer, back, YapperHandoff.question(nonce: nonce, phone: key.publicKey.rawRepresentation, mac: mac))
        }

        /// As `YapperHandoffClient` does it.
        func merge() async throws {
            var next = try vault.bundle()
            for _ in 0..<3 {
                let answer = try await ask(.merge, next)
                XCTAssertEqual(answer.status, 200)
                let back = try XCTUnwrap(answer.back)
                try vault.merge(back)
                next = try vault.bundle(for: back)
                if next.photos?.isEmpty != false { return }
            }
        }

        static func shown(_ vault: YapperVault) throws -> Data? { try vault.snapshot().avatar.flatMap { try vault.photo($0) } }
        static func set(_ photo: YapperPhotoChange, _ vault: YapperVault) throws {
            try vault.edit(name: "Raj", tagline: "", color: 0, monogram: "R", photo: photo)
        }
    }

    func testTheEngineTakesGivesAndRemovesAPhoto() async throws {
        let phone = try Phone(folder)
        try phone.vault.create(name: "Raj")
        try Phone.set(.set(YapperPictures.photo(1)), phone.vault)
        let sent = try await phone.ask(.send, phone.vault.bundle())
        XCTAssertEqual(sent.status, 200)
        try phone.vault.merge(XCTUnwrap(sent.back))
        XCTAssertEqual(sent.back?.wants, [YapperPhoto.hash(YapperPictures.photo(1))], "the Mac asks for what it has not got")
        try await phone.merge()
        XCTAssertEqual(try Phone.shown(phone.mac), YapperPictures.photo(1))

        // Changed here.
        try Phone.set(.set(YapperPictures.photo(2)), phone.mac)
        try await phone.merge()
        XCTAssertEqual(try Phone.shown(phone.vault), YapperPictures.photo(2))
        try Phone.set(.remove, phone.vault)
        try await phone.merge()
        XCTAssertNil(try Phone.shown(phone.mac))
        XCTAssertEqual(try files(), [])

        // In step, and that this Mac is the same person is proven for this question only.
        let status = try await phone.ask(.status), stamp = try XCTUnwrap(status.answer?.stamp), proof = try XCTUnwrap(status.answer?.proof)
        XCTAssertEqual(stamp, try phone.vault.stamp())
        XCTAssertTrue(try phone.vault.isProof(proof, of: stamp, for: status.question))
        let other = try await phone.ask(.status)
        XCTAssertFalse(try phone.vault.isProof(proof, of: stamp, for: other.question))
    }

    /// Everything there is room for, sealed twice over, is still something the server takes.
    func testTheLargestRequestIsNotTooLargeForTheServer() throws {
        let phone = try Phone(folder)
        try phone.vault.create(name: "Raj")
        try phone.mac.adopt(phone.vault.bundle())
        for seed in 1...7 {
            let contact = try phone.vault.take(
                YapperShare(card: YapperCard(root: YapperRoot(), name: "Person \(seed)", revision: 1)), trust: .scannedInPerson).contact
            let noise = YapperPictures.file(YapperPictures.image(512, 512, noisy: true, seed: UInt64(seed)), as: "public.png")
            try phone.vault.setPhoto(.set(YapperPhoto.make(from: noise)), ofContact: contact.id)
        }
        let bundle = try phone.vault.bundle(for: phone.mac.bundle())
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(bundle.photos).count, 4)
        XCTAssertLessThan(try XCTUnwrap(bundle.photos).count, 7)
        let nonce = YapperID.randomBytes(16), mac = try phone.engine.identity.key().publicKey.rawRepresentation
        let body = try JSONEncoder().encode(YapperHandoff.Request(
            operation: .merge, nonce: nonce, envelope: YapperHandoff.seal(bundle, .toMac, from: phone.key, to: mac, nonce: nonce)))
        let keys = PhoneSyncE2EE.Keys(token: phone.token), header = PhoneSyncE2EE.Header(
            direction: .toMac, keys: keys, instance: phone.engine.sealedWindow.instance, sequence: 1, timestamp: 1_800_000_000_000)
        let sealed = try PhoneSyncE2EE.seal(
            .init(body: body), header: header, context: PhoneSyncE2EE.Context(method: "POST", target: YapperHandoff.path), keys: keys)
        let head = PhoneSyncHTTPRequest(
            method: "POST", path: YapperHandoff.path, headers: ["authorization": PhoneSyncE2EE.Header.authorization(sealed.header)], body: Data())
        XCTAssertLessThanOrEqual(sealed.body.count, phone.engine.bodyLimit(for: head))
        XCTAssertLessThanOrEqual(body.count, YapperHandoff.maxBodyBytes)
    }

    /// An iPhone that has not been updated sends no word of photos, and gets none it would have to understand.
    func testAnIPhoneFromBeforePhotosChangesNothing() async throws {
        let phone = try Phone(folder)
        try phone.vault.create(name: "Raj")
        let first = try await phone.ask(.send, phone.vault.bundle())
        XCTAssertEqual(first.status, 200)
        try Phone.set(.set(YapperPictures.photo(1)), phone.mac)
        let whole = try phone.vault.bundle()
        let old = YapperBundle(seed: whole.seed, card: whole.card, moves: whole.moves, book: whole.book)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["seed", "card", "moves", "book"], "as it always was")
        let answer = try await phone.ask(.merge, old)
        XCTAssertEqual(answer.status, 200)
        XCTAssertNil(answer.back?.photos)
        XCTAssertEqual(try Phone.shown(phone.mac), YapperPictures.photo(1))
        phone.locked.set(true)
        let locked = try await phone.ask(.status)
        XCTAssertEqual(locked.status, 403)
        XCTAssertNil(locked.answer?.stamp)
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
