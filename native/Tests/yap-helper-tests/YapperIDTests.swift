import CoreImage
import CryptoKit
import Foundation
import Network
import XCTest
@testable import yap_helper

/// Yapper ID on the Mac: that it is what the iPhone has, byte for byte and to the same golden vectors,
/// and what is the Mac's own. The rules themselves are tried in YapCore's `YapperIDTests`.
final class YapperIDTests: XCTestCase {
    // MARK: - Golden vectors

    private func hex(_ text: String) -> Data {
        let digits = Array(text.utf8)
        return Data(stride(from: 0, to: digits.count, by: 2).map {
            UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16)!
        })
    }

    private let clock = Date(timeIntervalSince1970: Golden.at)
    private func root(_ seed: String) throws -> YapperRoot { try YapperRoot(seed: hex(seed)) }

    func testKeysAreTheGoldenOnes() throws {
        let ada = try root(Golden.adaSeed)
        XCTAssertEqual(try ada.identityPublicKey(), hex(Golden.adaIdentity))
        XCTAssertEqual(try ada.discoveryPublicKey(), hex(Golden.adaDiscovery))
        XCTAssertEqual(ada.ownDevicesKey().withUnsafeBytes { Data($0) }, hex(Golden.adaOwnDevices))
        XCTAssertEqual(YapperID.id(of: hex(Golden.adaIdentity)), Golden.adaID)
    }

    func testCardsAreTheGoldenOnes() throws {
        let card = try YapperCard(data: hex(Golden.adaCard))
        XCTAssertEqual(card.name, "Ada Lövelace")
        XCTAssertEqual(card.tagline, "Notes on engines — 牛")
        XCTAssertEqual(card.monogram, "AL")
        XCTAssertEqual(card.revision, 7)
        XCTAssertEqual(card.color, 2)
        XCTAssertTrue(card.isOf(try root(Golden.adaSeed)))
        // The same down to the signature, which CryptoKit makes another one of every time.
        let made = try YapperCard(
            root: root(Golden.adaSeed), name: card.name, tagline: card.tagline, color: 2, monogram: "AL", revision: 7)
        XCTAssertEqual(made.data.dropLast(64), card.data.dropLast(64))
        XCTAssertNotEqual(made.data, card.data)
        XCTAssertEqual(try YapperCard(data: hex(Golden.benCard)).tagline, "")
        XCTAssertEqual(YapperBadge(identityKey: card.identityKey).cells.map { $0 ? "1" : "0" }.joined(), Golden.badge)
        XCTAssertEqual(
            YapperSafetyCode.code(card.identityKey, try YapperCard(data: hex(Golden.benCard)).identityKey), Golden.safetyCode)
    }

    func testLinksMovesAndCertificatesAreTheGoldenOnes() throws {
        let share = YapperShare(card: try YapperCard(data: hex(Golden.adaCard)))
        XCTAssertEqual(share.link.absoluteString, Golden.link)
        XCTAssertEqual(try YapperShare(url: XCTUnwrap(URL(string: Golden.link))), share)
        let moved = try YapperShare(data: hex(Golden.movedShare))
        XCTAssertEqual(moved.moves.map(\.data), [hex(Golden.moved)])
        XCTAssertEqual(moved.formerKeys, [hex(Golden.adaIdentity)])
        XCTAssertEqual(moved.data, hex(Golden.movedShare))
        let cert = try YapperDeviceCert(data: hex(Golden.deviceCert))
        XCTAssertEqual(cert.kind, .iPhone)
        XCTAssertNoThrow(try cert.verify(identityKey: hex(Golden.adaIdentity), now: clock))
        XCTAssertEqual(cert.data, hex(Golden.deviceCert))
    }

    func testTagsAreTheGoldenOnes() throws {
        let ada = try root(Golden.adaSeed), ben = try root(Golden.benSeed)
        let one = try YapperTag.pairKey(ada, ben.discoveryPublicKey()), other = try YapperTag.pairKey(ben, ada.discoveryPublicKey())
        XCTAssertEqual(one.withUnsafeBytes { Data($0) }, hex(Golden.pairKey))
        XCTAssertEqual(other.withUnsafeBytes { Data($0) }, hex(Golden.pairKey))
        let token = Data(Golden.token.utf8), bucket = YapperTag.bucket(clock)
        XCTAssertEqual(YapperTag.tag(one, sender: try ada.identityPublicKey(), token: token, bucket: bucket), hex(Golden.tagFromAda))
        XCTAssertEqual(YapperTag.tag(one, sender: try ben.identityPublicKey(), token: token, bucket: bucket), hex(Golden.tagFromBen))
        XCTAssertEqual(YapperTag.ownDeviceTag(root: ada, token: token, now: clock), hex(Golden.ownDeviceTag))
    }

    func testTheRecoveryKitIsTheGoldenOne() throws {
        let kit = hex(Golden.recoveryKit)
        let (ada, share) = try YapperRecovery.open(kit, passphrase: Golden.passphrase)
        XCTAssertEqual(ada.seedBytes, hex(Golden.adaSeed))
        XCTAssertEqual(share.card.data, hex(Golden.adaCard))
        XCTAssertEqual(
            try YapperRecovery.seal(
                ada, share, passphrase: Golden.passphrase, salt: Data(kit[5..<21]), nonce: Data(kit[21..<33])), kit)
    }

    func testTheHandoffDigitsAreTheGoldenOnes() throws {
        func key(_ from: UInt8) throws -> YapperHandoff.PrivateKey { try .init(rawRepresentation: Data((0..<32).map { from + $0 })) }
        XCTAssertEqual(
            YapperHandoff.matchCode(
                nonce: Data((0..<16).map { 0xC0 + $0 }), phone: try key(0x51).publicKey.rawRepresentation,
                mac: try key(0x71).publicKey.rawRepresentation), Golden.handoffCode)
    }

    // BEGIN GOLDEN VECTORS
    // From scripts/yapper-id-vectors.mjs. The same block is in both packages.
    private enum Golden {
        static let at: TimeInterval = 1800000000
        static let token = "yap-0a1b2c3d4e"
        static let passphrase = "correct horse battery"
        static let link = "yap://id/AdUTjBI5VxrgkHdmzZg5taSr4Y5q4jNZxaA7afVDo_a00JeOfbFLevV_l54eOLF8m0SVEfYrLL0al4UDyYJ6v3IAAAAHAgJBTA1BZGEgTMO2dmVsYWNlGE5vdGVzIG9uIGVuZ2luZXMg4oCUIOeJm_45dTVp7_EEnEn0DbIap0ZU0I1TDeMR6YACUPVWhuZAxm72fYaygYWF-BnDCWHEwpkMjiPsCxDPXryb8gUL-gc"
        static let safetyCode = "39321 20685 23018 81582"
        static let badge = "1000101110000000000001010"
        static let handoffCode = "0694"
        static let adaSeed = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
        static let benSeed = "8182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9fa0"
        static let catSeed = "4142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f60"
        static let adaIdentity = "d5138c1239571ae0907766cd9839b5a4abe18e6ae23359c5a03b69f543a3f6b4"
        static let adaDiscovery = "d0978e7db14b7af57f979e1e38b17c9b449511f62b2cbd1a978503c9827abf72"
        static let adaOwnDevices = "cc0b5e5fa7606e91df62efb201d8f9000ac680dd7039a13226726eb3d07c47c4"
        static let adaID = "bbe05bebb0e01df603f7fd46fa3f1216"
        static let adaCard = "01d5138c1239571ae0907766cd9839b5a4abe18e6ae23359c5a03b69f543a3f6b4d0978e7db14b7af57f979e1e38b17c9b449511f62b2cbd1a978503c9827abf72000000070202414c0d416461204cc3b676656c616365184e6f746573206f6e20656e67696e657320e2809420e7899bfe39753569eff1049c49f40db21aa74654d08d530de311e9800250f55686e640c66ef67d86b2818585f819c30961c4c2990c8e23ec0b10cf5ebc9bf2050bfa07"
        static let benCard = "01f4284fa8b6a76bb50e137c67f37ce75976d0f92acda3c83d75c8713a2b517da145397df400ae0883c49aeef93bd3f36bd36b08cf17571dae82f2eaa4f3b0e319000000010001420342656e00d0233488ad17ce65842c2ddd54c1deda023ec0aa80c530d1fbd15f3a41998adfaebe275c9c4b7e90f51d8b85c4abd2df426dfee699e2c4448b06e600cb4b5307"
        static let moved = "01d5138c1239571ae0907766cd9839b5a4abe18e6ae23359c5a03b69f543a3f6b4a06e18a10458ca7e0606a6ac81cc13736e6d23707df4acceca45a65bd780b3a2000000006b49d200cd19f2f0059374ad922824553011ac073e63292ba42bc6d48c1cdbb561b85e43e1a3563ba69cb2bce55eef64047c6ab1eed8e032462cbd5504cb92d399b437000a73c6db84e119b936f783b4aa7575797970386aca145bc2b798e98b0fa7e9ba075eeb299f16115a0d8585f5b6b8f85feead59b5e556b8db42e609ab70240d08"
        static let movedShare = "4d0101d5138c1239571ae0907766cd9839b5a4abe18e6ae23359c5a03b69f543a3f6b4a06e18a10458ca7e0606a6ac81cc13736e6d23707df4acceca45a65bd780b3a2000000006b49d200cd19f2f0059374ad922824553011ac073e63292ba42bc6d48c1cdbb561b85e43e1a3563ba69cb2bce55eef64047c6ab1eed8e032462cbd5504cb92d399b437000a73c6db84e119b936f783b4aa7575797970386aca145bc2b798e98b0fa7e9ba075eeb299f16115a0d8585f5b6b8f85feead59b5e556b8db42e609ab70240d0801a06e18a10458ca7e0606a6ac81cc13736e6d23707df4acceca45a65bd780b3a2f53fe74c17642c81c62802f71de9ec137dcd6e70bb5dd5554596b2ffeff64f4d000000090502414c0d416461204cc3b676656c6163650043330548f52d66f2d35ee02b7bdcd2ce0394567e9cc45e72eafae30534b6ff0c1ae8e40dacab34852480c576684cf650d588bcca8ff429d431d46a018b309b07"
        static let deviceCert = "0101a0a1a2a3a4a5a6a7a8a9aaabacadaeafe7f162a10bec559afea195e4dce84b69568d5d2cb0963eb446c0685e2b17f2f0244fe3b963e899dd295baffce248d3530f3a9a7479ba063002680ebfe7adad49000000006b49d200000000006d2b05804317ea431f7ca288bab9a1adf7424d343cc2ae2d6614ab62b7159703a3d0942f5cf5ebbc8f0d5c91ff7ec8335e5fbcf5857e5680e3b710c43492385cc001260a"
        static let pairKey = "836b3079810ebd8d487d4ffa3f498773d54375110359590d805131d1785165b4"
        static let tagFromAda = "c68daaff"
        static let tagFromBen = "92b559f1"
        static let ownDeviceTag = "833a87c5"
        static let recoveryKit = "01000927c0101112131415161718191a1b1c1d1e1f303132333435363738393a3b8ff4f245c1a0fc7ecf9fff8a4a5d8662d8b24a73a49e71d5b97e136a98375cad46e319dc58393a5b8a471f66ad9ef567eb0292de116c125909a667b707834c149860189b791ba9ab7f83e23a690abe82c360482248fcab4ecfbfc2eb82cbf214c98992709e210486b8d4faccb0cf804f0d7bb8b79e6ca965af3e7be3db480513f7d190b54bcfa24bdc788d3d57706ca062f441f238e4876e50f1e511a3d4a88d4f39f71526892e52ee26f62129186586354545d820afd4537368d4724f36521e1830d2e508e052ec6696c8c2d4d820b41b09e9405fb8a8effddb95eeccbf5f8a"
    }
    // END GOLDEN VECTORS

    // MARK: - The same on both sides

    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testBothSidesHoldTheSameCodeAndVectors() throws {
        let mine = repository.appendingPathComponent("native/Sources/yap-helper/YapperID")
        let theirs = repository.appendingPathComponent("ios/YapCore/Sources/YapCore/YapperID")
        guard FileManager.default.fileExists(atPath: theirs.path) else { throw XCTSkip("no iOS sources here") }
        let own: Set = ["YapperFile.swift", "YapperHandoffEngine.swift", "YapperMac.swift", "YapperPage.swift", "YapperSheets.swift"]
        func names(_ folder: URL) throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }
        let shared = try names(mine).subtracting(own)
        XCTAssertEqual(shared, try names(theirs).subtracting(["YapperFile.swift", "YapperHandoffClient.swift", "YapperAutoSync.swift"]))
        XCTAssertEqual(shared.count, 12)
        for name in shared {
            XCTAssertTrue(
                try Data(contentsOf: mine.appendingPathComponent(name)) == Data(contentsOf: theirs.appendingPathComponent(name)), name)
        }
        func vectors(_ url: URL) throws -> Substring {
            let text = try String(contentsOf: url, encoding: .utf8)
            let start = try XCTUnwrap(text.range(of: "// BEGIN GOLDEN" + " VECTORS"))
            return text[start.lowerBound..<(try XCTUnwrap(text.range(of: "// END GOLDEN" + " VECTORS"))).lowerBound]
        }
        XCTAssertEqual(
            try vectors(repository.appendingPathComponent("ios/YapCore/Tests/YapCoreTests/YapperIDTests.swift")),
            try vectors(URL(fileURLWithPath: #filePath)))
    }

    func testNamesAreCleanedAsNearbyMacsDoIt() {
        for raw in ["Maya", " Ma\u{202E}ya\n ", "\u{0000}\u{200B}", "Zoë  R", String(repeating: "x", count: 90), "牛 牛"] {
            XCTAssertEqual(YapperName.name(raw), CollabNames.sanitize(raw).trimmingCharacters(in: .whitespaces), raw)
        }
    }

    // MARK: - The Mac opens yap:// and .yapper

    func testTheLinkAndTheFileAreRegistered() throws {
        func plist(_ name: String) throws -> [String: Any] {
            let url = repository.appendingPathComponent("native/Resources/InfoPlist.d/\(name).plist")
            return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: Any])
        }
        let types = try XCTUnwrap(plist("links")["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertEqual(types.map { $0["CFBundleURLSchemes"] as? [String] }, [["yap"]])
        let documents = try plist("documents")
        let declared = try XCTUnwrap(documents["UTExportedTypeDeclarations"] as? [[String: Any]]).last
        XCTAssertEqual(declared?["UTTypeIdentifier"] as? String, YapperShare.typeIdentifier)
        XCTAssertEqual(
            (declared?["UTTypeTagSpecification"] as? [String: Any])?["public.filename-extension"] as? [String], [YapperShare.fileExtension])
        let handled = try XCTUnwrap(documents["CFBundleDocumentTypes"] as? [[String: Any]]).last
        XCTAssertEqual(handled?["LSItemContentTypes"] as? [String], [YapperShare.typeIdentifier])
        XCTAssertEqual(handled?["LSHandlerRank"] as? String, "Owner")
    }

    // MARK: - The lock

    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("yapper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func desk(_ gate: PeoplePrivacyGate, _ secrets: YapperMemorySecrets = YapperMemorySecrets()) -> YapperDesk {
        let file = YapperFile(directory: folder.appendingPathComponent("id"))
        return YapperDesk(gate: gate) { YapperVault(secrets: secrets, file: file, kind: .mac, isLocked: $0) }
    }

    func testTheRealIdentityIsOutOfReachOfATest() {
        XCTAssertThrowsError(try YapperFile().read())
        XCTAssertThrowsError(try YapperFile().write(Data()))
    }

    func testAnUnreadableVaultHidesAndTheFileIsPrivate() throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), desk = desk(gate)
        XCTAssertNil(desk.broadcast(isAmbientRecording: true), "no ID, nothing chosen")
        XCTAssertNotNil(desk.model.attempt { try $0.create(name: "Raj") })
        let path = folder.appendingPathComponent("id/\(YapperFile.name)").path
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
        let kept = try XCTUnwrap(FileManager.default.contents(atPath: path))
        XCTAssertNil(kept.range(of: Data("Raj".utf8)))
        XCTAssertEqual(desk.broadcast(isAmbientRecording: false), .everyone)
        // Another run of Yap that has not read it yet, or whose Keychain is another one.
        XCTAssertEqual(self.desk(gate).broadcast(isAmbientRecording: false), .nothing)
        XCTAssertEqual(self.desk(gate).broadcast(isAmbientRecording: true), .listeningOnly)
    }

    func testALinkOpenedWhileThisMacIsLockedWaits() throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), desk = desk(gate)
        let path = folder.appendingPathComponent("id/\(YapperFile.name)").path
        XCTAssertNotNil(desk.model.attempt { try $0.create(name: "Raj") })
        let before = FileManager.default.contents(atPath: path)
        let share = YapperShare(card: try YapperCard(root: YapperRoot(), name: "Maya", revision: 1))
        gate.setVaultOn(true)
        XCTAssertTrue(desk.model.isLocked)
        XCTAssertNil(desk.model.snapshot.card)
        XCTAssertTrue(desk.open(share.link))
        XCTAssertTrue(desk.wantsPage)
        XCTAssertTrue(desk.model.isHolding)
        XCTAssertNil(desk.model.question)
        XCTAssertEqual(FileManager.default.contents(atPath: path), before)
        XCTAssertEqual(desk.broadcast(isAmbientRecording: true), .listeningOnly)
        gate.authenticate = { $0(true) }
        gate.unlock()
        XCTAssertEqual(desk.model.question?.card.name, "Maya")
        desk.model.answer(true)
        XCTAssertEqual(desk.model.snapshot.book.contacts.map(\.name), ["Maya"])

        let file = folder.appendingPathComponent("Ben.yapper")
        try YapperShare(card: YapperCard(root: YapperRoot(), name: "Ben", revision: 1)).file.write(to: file)
        XCTAssertTrue(desk.open(file))
        XCTAssertEqual(desk.model.question?.card.name, "Ben")
        try Data(count: 1_000_000).write(to: file)
        XCTAssertTrue(desk.open(file))
        XCTAssertNotNil(desk.model.problem)
        for other in ["yap://settings", "https://example.org/id#x", "file:///tmp/x.txt"] {
            XCTAssertFalse(desk.open(try XCTUnwrap(URL(string: other))), other)
        }
    }

    // MARK: - The beacon

    func testTheBeaconSaysNoMoreThanWasChosen() {
        let settings = CollabService.makeDiscoverySettings(
            visible: true, hasPeerToPeerBrowseDemand: false, status: .solo, staticPublicKey: Data(count: 32), displayName: "Raj",
            ambientListening: true, ambientSessionToken: "abc", appVersion: "0.1.90")
        func record(_ settings: CollabDiscovery.Settings) -> [String: String] {
            CollabDiscovery.txtRecord(
                token: "yap-1", status: settings.status, staticPublicKey: settings.staticPublicKey, displayName: settings.displayName,
                ambientListening: settings.ambientListening, ambientSessionToken: settings.ambientSessionToken,
                appVersion: settings.appVersion, capabilities: settings.capabilities).dictionary
        }
        XCTAssertEqual(settings.limited(to: nil), settings)
        XCTAssertEqual(settings.limited(to: .everyone), settings)
        XCTAssertNil(record(settings.limited(to: .contacts))["n"])
        let ghost = settings.limited(to: .listeningOnly)
        XCTAssertTrue(ghost.visible)
        XCTAssertEqual(record(ghost), [
            "v": String(CollabProtocolConstants.version), "id": "yap-1", "st": "idle", "cap": "amb", "amb": "1", "ambSession": "abc",
        ])
        let silent = settings.limited(to: .nothing)
        XCTAssertFalse(silent.visible)
        XCTAssertFalse(silent.listenerIncludesPeerToPeer)
        XCTAssertNil(record(silent)["amb"])
        // Somebody who made this Mac invisible stays so.
        var hidden = settings
        hidden.visible = false
        XCTAssertFalse(hidden.limited(to: .listeningOnly).visible)
        // The members of a live room dial it by its beacon.
        var room = settings
        room.freezeToken = true
        XCTAssertTrue(room.limited(to: .nothing).visible)
        XCTAssertNil(room.limited(to: .nothing).displayName)
    }

    func testAnotherTokenWheneverMoreOrLessIsSaid() {
        let discovery = CollabDiscovery()
        func settings(_ allowed: YapperBroadcast?, inRoom: Bool = false, name: String = "Raj") -> CollabDiscovery.Settings {
            CollabService.makeDiscoverySettings(
                visible: true, hasPeerToPeerBrowseDemand: false, status: .idle, staticPublicKey: Data(count: 32), displayName: name,
                freezeToken: inRoom, ambientListening: true, ambientSessionToken: "abc").limited(to: allowed)
        }
        var seen = [discovery.currentToken]
        func update(_ next: CollabDiscovery.Settings, isNew: Bool, _ what: String) {
            discovery.update(next)
            let token = discovery.currentToken
            if isNew { XCTAssertFalse(seen.contains(token), what) } else { XCTAssertEqual(token, seen.last, what) }
            seen.append(token)
        }
        update(settings(.everyone), isNew: true, "a name and a tag")
        update(settings(.everyone, name: "Raj S"), isNew: false, "only another name")
        update(settings(.contacts), isNew: true, "Public has ended")
        update(settings(.listeningOnly), isNew: true, "a ghost, or locked")
        update(settings(.nothing), isNew: false, "both say nothing of who it is")
        update(settings(.contacts), isNew: true, "seen again")
        // The members of a room dial it by its token, so there it waits until the room is over.
        update(settings(.contacts, inRoom: true), isNew: false, "a room")
        update(settings(.everyone, inRoom: true), isNew: false, "in the room")
        update(settings(.contacts, inRoom: true), isNew: false, "in the room")
        update(settings(.contacts), isNew: true, "the room is over")
    }

    // MARK: - Connections

    private struct Nearby {
        let desk: YapperDesk, store: AppStore, service: CollabService, own = CollabIdentity.generate(), trusted: TrustedPeerStore
    }

    /// Nothing here reaches the network: discovery is never started.
    @MainActor
    private func nearby(_ mode: YapperVisibility.Mode?, _ gate: PeoplePrivacyGate? = nil) throws -> Nearby {
        let home = folder.appendingPathComponent("collab", isDirectory: true)
        let desk = desk(gate ?? PeoplePrivacyGate(isScreenLocked: false, observing: false))
        if let mode {
            XCTAssertNotNil(desk.model.attempt { try $0.create(name: "Raj") })
            XCTAssertNotNil(desk.model.attempt { try $0.setVisibility(mode) })
        }
        var config = Config()
        config.collabDisplayName = "Raj’s Mac"
        config.collabEnabled = false
        let store = AppStore(config: config, state: DaemonState())
        store.yapper = desk
        let service = CollabService(directory: home)
        service.attach(store: store)
        service.apply(config: config, discoveryAllowed: false)
        let nearby = Nearby(desk: desk, store: store, service: service, trusted: TrustedPeerStore(directory: home))
        service.identity = nearby.own
        desk.onPresenceChanged = { [weak service] in service?.presenceChanged() }
        return nearby
    }

    /// What somebody who connects gets to see.
    @MainActor
    private func connect(_ nearby: Nearby, _ intent: CollabIntent, as guest: CollabIdentity = .generate())
        async throws -> (host: CollabPeerInfo, channel: CollabSecureChannel, serving: Task<Void, Never>)
    {
        let (theirs, mine) = InMemoryCollabTransport.makePair()
        let serving = nearby.service.serveInbound(theirs, identity: nearby.own, trustedPeers: nearby.trusted)
        let channel = try await CollabSecureChannel.establish(role: .initiator, transport: mine, staticKey: guest.staticKey)
        let host = try await channel.exchangeHello(identity: guest, displayName: "Guest", intent: intent, appVersion: "test")
        return (host, channel, serving)
    }

    @MainActor
    func testWhoeverConnectsToAGhostLearnsNothingAndCanStillMuteThemselves() async throws {
        let nearby = try nearby(.ghost), service = nearby.service
        service.setAmbientListening(true)
        service.onInboundAmbientMuteRequest = { _, token in AmbientMuteAck(listenerPeerId: "", sessionToken: token ?? "", active: true) }
        let beacon = service.discoverySettings
        XCTAssertTrue(beacon.ambientListening)
        XCTAssertNil(beacon.displayName)
        XCTAssertNil(beacon.appVersion)
        XCTAssertNotEqual(beacon.staticPublicKey, nearby.own.staticPublicKey)

        let (host, channel, serving) = try await connect(nearby, .ambientPrivacy)
        XCTAssertNotEqual(host.deviceId, nearby.own.deviceId)
        XCTAssertNotEqual(host.staticPublicKey, nearby.own.staticPublicKey)
        XCTAssertNotEqual(host.signingPublicKey, nearby.own.signingPublicKey)
        XCTAssertEqual(host.displayName, "Nearby Mac")
        XCTAssertEqual(host.appVersion, "")
        // As the other Mac checks it before it sends a voice.
        var state = CollabService.PeerAmbientMuteState()
        state.advertisedTag = CollabDiscovery.tag(staticPublicKey: try XCTUnwrap(beacon.staticPublicKey), token: "yap-1")
        XCTAssertTrue(state.accepts(host, peerId: "yap-1"))
        let ack = try await AmbientPrivacyEngine.sendMuteRequest(
            AmbientMuteRequest(peerId: "x", displayName: "Guest", active: true, scope: .session), channel: channel)
        XCTAssertTrue(ack.active)
        XCTAssertEqual(ack.listenerPeerId, host.deviceId)
        XCTAssertEqual(ack.sessionToken, beacon.ambientSessionToken)
        await serving.value

        // For anything else there is nobody, whoever asks.
        let friend = CollabIdentity.generate()
        nearby.trusted.trust(
            deviceId: friend.deviceId, displayName: "Friend", staticPublicKey: friend.staticPublicKey,
            signingPublicKey: friend.signingPublicKey)
        for intent in [CollabIntent.voiceprintSync, .joinRoom, .catchUp] {
            let (host, channel, serving) = try await connect(nearby, intent, as: friend)
            XCTAssertNotEqual(host.staticPublicKey, nearby.own.staticPublicKey, intent.rawValue)
            XCTAssertEqual(host.displayName, "Nearby Mac")
            guard case .bye = try await channel.receiveMessage(timeout: 10) else { return XCTFail(intent.rawValue) }
            await serving.value
        }
        XCTAssertTrue(nearby.store.pendingPairingRequests.isEmpty)
    }

    @MainActor
    func testTheNameIsForThoseWhoKnowThisMac() async throws {
        let friend = CollabIdentity.generate()
        for (mode, stranger) in [(YapperVisibility.Mode?.some(.contactsOnly), "Nearby Mac"), (.everyone, "Raj’s Mac"), (nil, "Raj’s Mac")] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("id"))
            let nearby = try nearby(mode)
            nearby.trusted.trust(
                deviceId: friend.deviceId, displayName: "Friend", staticPublicKey: friend.staticPublicKey,
                signingPublicKey: friend.signingPublicKey)
            for (guest, name) in [(CollabIdentity.generate(), stranger), (friend, "Raj’s Mac")] {
                let (host, channel, serving) = try await connect(nearby, .ambientPrivacy, as: guest)
                XCTAssertEqual(host.displayName, name)
                XCTAssertEqual(host.staticPublicKey, nearby.own.staticPublicKey)
                await channel.close()
                await serving.value
            }
        }
    }

    @MainActor
    func testALockThatComesOnBeforeTheHandshakeSaysNothing() async throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), nearby = try nearby(.contactsOnly, gate)
        let (theirs, mine) = InMemoryCollabTransport.makePair()
        let serving = nearby.service.serveInbound(theirs, identity: nearby.own, trustedPeers: nearby.trusted) {
            await MainActor.run { gate.setScreenLocked(true) }
        }
        do {
            _ = try await CollabSecureChannel.establish(role: .initiator, transport: mine, staticKey: CollabIdentity.generate().staticKey)
            XCTFail("no key is shown any more")
        } catch {}
        await serving.value
    }

    func testARoomThatWasJoinedOnPurposeGoesOn() {
        for allowed in [YapperBroadcast.nothing, .listeningOnly] {
            let alone = CollabExposure(allowed: allowed), room = CollabExposure(allowed: allowed, isInLiveRoom: true)
            XCTAssertTrue(alone.isAnonymous)
            XCTAssertFalse(alone.dialsInBackground)
            XCTAssertFalse(room.isAnonymous)
            XCTAssertTrue(room.dialsInBackground)
            XCTAssertTrue(room.serves(.joinRoom))
            XCTAssertFalse(room.serves(.voiceprintSync), "no room needs that")
            XCTAssertEqual(room.name("Raj", toKnown: false), "")
            XCTAssertEqual(room.name("Raj", toKnown: true), "Raj")
        }
    }

    @MainActor
    func testAGhostDialsNobodyByItself() throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), nearby = try nearby(.ghost, gate)
        let service = nearby.service, host = CollabIdentity.generate()
        service.makeRoomManagerIfNeeded()
        let manager = try XCTUnwrap(service.roomManager)
        defer { service.shutdown() }
        // A finished room whose package this Mac still waits for.
        manager.ledger.upsert(CollabCatchUpEntry(
            roomId: "room", kind: .awaitingPackage, sessionId: "s", counterparts: [host.deviceId: host.staticPublicKey.hexString], createdAt: Date()))
        let snapshot = NearbySnapshot(
            peers: [NearbyPeer(
                id: "yap-host", status: .idle, protocolVersion: CollabProtocolConstants.version,
                tag: CollabDiscovery.tag(staticPublicKey: host.staticPublicKey, token: "yap-host"))], isBrowsing: true)
        service.receiveNearbySnapshot(snapshot)
        XCTAssertEqual(service.backgroundDialedAt, [:])
        XCTAssertNotNil(nearby.desk.model.attempt { try $0.setVisibility(.contactsOnly) })
        gate.setScreenLocked(true)
        service.receiveNearbySnapshot(snapshot)
        XCTAssertEqual(service.backgroundDialedAt, [:], "locked")
        gate.setScreenLocked(false)
        service.receiveNearbySnapshot(snapshot)
        XCTAssertEqual(Array(service.backgroundDialedAt.keys), [host.deviceId])
    }

    @MainActor
    func testAStretchThatGoesOnAsAGhostHasAnotherTokenAndKeepsItsMutes() throws {
        let nearby = try nearby(.contactsOnly), service = nearby.service
        var ended: [String?] = []
        service.onAmbientListeningSessionEnded = { ended.append($0) }
        service.setAmbientListening(true)
        let first = try XCTUnwrap(service.currentAmbientSessionToken)
        XCTAssertNotNil(nearby.desk.model.attempt { try $0.setVisibility(.ghost) })
        let second = try XCTUnwrap(service.currentAmbientSessionToken), passing = service.passingIdentity.deviceId
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(ended, [], "whoever muted themselves stays muted")
        service.presenceChanged()
        XCTAssertEqual(service.currentAmbientSessionToken, second)
        XCTAssertEqual(service.passingIdentity.deviceId, passing)
        XCTAssertNotNil(nearby.desk.model.attempt { try $0.setVisibility(.contactsOnly) })
        let third = try XCTUnwrap(service.currentAmbientSessionToken)
        XCTAssertFalse([first, second].contains(third))
        service.setAmbientListening(false)
        XCTAssertEqual(ended, [first, second, third])
    }

    // MARK: - Files

    func testOnlyAFileItselfIsRead() throws {
        let file = folder.appendingPathComponent("a.yapper"), link = folder.appendingPathComponent("b.yapper")
        let pipe = folder.appendingPathComponent("c.yapper")
        try Data("0123456789".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertEqual(YapperDesk.read(file, upTo: 20), Data("0123456789".utf8))
        XCTAssertEqual(YapperDesk.read(file, upTo: 4), Data("01234".utf8), "one more, so that it is seen to be too much")
        // Would wait for somebody to write to it.
        for other in [link, pipe, folder, folder.appendingPathComponent("none.yapper")] {
            XCTAssertEqual(YapperDesk.read(other, upTo: 20), Data(), other.lastPathComponent)
        }
    }

    // MARK: - People

    func testAPersonIsLinkedToAContactOnThisMacOnly() throws {
        func voice(_ index: Int) -> [Float] { (0..<256).map { $0 == index ? 1 : 0 } }
        let people = ["Maya", "Ben"].enumerated().map { index, name in
            SpeakerVoiceprintStore.Entry(id: name, name: name, samples: [.init(id: "s\(index)", label: "x", embedding: voice(index))])
        }
        try SpeakerVoiceprintStore.saveThrowing(people, root: folder)
        let maya = try XCTUnwrap(SpeakerVoiceprintStore.load(root: folder).first { $0.id == "Maya" })
        try SpeakerVoiceprintStore.linkYapperID("abc", toProfile: "Maya", root: folder)
        let linked = try XCTUnwrap(SpeakerVoiceprintStore.load(root: folder).first { $0.id == "Maya" })
        XCTAssertEqual(linked.linkedYapperID, "abc")
        XCTAssertEqual(linked.updatedAt, maya.updatedAt)
        XCTAssertEqual(PhoneSyncVoiceprintLedger.digest(linked), PhoneSyncVoiceprintLedger.digest(maya), "nothing to sync")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(VoiceprintSyncCard(entry: linked)), as: UTF8.self).contains("abc"))
        try SpeakerVoiceprintStore.linkYapperID("abc", toProfile: "Ben", root: folder)
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: SpeakerVoiceprintStore.load(root: folder).map { ($0.id, $0.linkedYapperID) }),
            ["Maya": nil, "Ben": "abc"])
        // Also when the other one is linked to an ID they had before, and when this one is right already.
        try SpeakerVoiceprintStore.linkYapperID("new", toProfile: "Maya", root: folder)
        try SpeakerVoiceprintStore.linkYapperID("new", toProfile: "Maya", known: ["new", "abc"], root: folder)
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: SpeakerVoiceprintStore.load(root: folder).map { ($0.id, $0.linkedYapperID) }),
            ["Maya": "new", "Ben": nil])
        try SpeakerVoiceprintStore.linkYapperID("abc", toProfile: "Ben", known: ["new", "abc"], root: folder)
        SpeakerVoiceprintStore.updateProfile(
            oldName: "Ben", newName: "Maya", role: nil, notes: nil, propagateToMeetings: false, root: folder)
        XCTAssertEqual(SpeakerVoiceprintStore.load(root: folder).map(\.linkedYapperID), ["abc"])
        // A file from before this, and somebody without a link, are written as they were.
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(maya), as: UTF8.self).contains("linkedYapperID"))
    }

    // MARK: - The handoff, against the engine itself

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [YapperHandoffQuestion] = []
        var answer = true
        var busy = false
        var onAsk: () -> Void = {}
        var questions: [YapperHandoffQuestion] { lock.withLock { kept } }
        func ask(_ question: YapperHandoffQuestion) -> Bool {
            lock.withLock { kept.append(question) }
            onAsk()
            return answer
        }
    }

    private final class Rig {
        let locked = PhoneSyncLiveFlag(false), asked = Asked(), phoneKey = YapperHandoff.PrivateKey()
        let vault: YapperVault, engine: PhoneSyncEngine, token: String

        /// `lasting`: paired over v2, which is how each has the other's key.
        init(_ folder: URL, lasting: Bool = true, offers: Bool = true, by theirs: ((YapperVault) -> YapperHandoffHost)? = nil) throws {
            let locked = locked, asked = asked
            vault = YapperVault(
                secrets: YapperMemorySecrets(), file: YapperFile(directory: folder.appendingPathComponent("id")), kind: .mac,
                isLocked: { locked.isOn }, now: { Date(timeIntervalSince1970: 1_800_000_000) })
            var host = PhoneSyncEngine.Host(readConfig: { Config() }, applyConfig: { _ in })
            host.historyURL = folder.appendingPathComponent("history.jsonl")
            host.now = { Date(timeIntervalSince1970: 1_800_000_000) }
            if let theirs { host.yapperID = theirs(vault) } else if offers { host.yapperID = YapperHandoffHost(vault: vault, approve: { asked.ask($0) }, isBusy: { asked.busy }) }
            engine = PhoneSyncEngine(
                host: host, devices: PhoneSyncDeviceStore(url: folder.appendingPathComponent("devices.json")),
                stateURL: folder.appendingPathComponent("state.json"),
                diagnosticLog: PhoneSyncDiagnosticLog(url: folder.appendingPathComponent("iphone.log")),
                telemetry: PhoneResourceTelemetryStore(root: folder.appendingPathComponent("telemetry")))
            token = try engine.devices.pair(
                deviceId: "IPHONE-1", deviceName: "Raj’s iPhone", sealedOnly: lasting,
                publicKey: lasting ? phoneKey.publicKey.rawRepresentation : nil)
        }

        let connection = PhoneSyncConnectionInfo(localHost: "192.168.1.20", port: 48391)

        /// As the iPhone's transport sends it: sealed with the pairing's key.
        func sealed(_ body: Data) async throws -> (status: Int, body: Data) {
            let keys = PhoneSyncE2EE.Keys(token: token)
            let header = PhoneSyncE2EE.Header(
                direction: .toMac, keys: keys, instance: engine.sealedWindow.instance, sequence: 1, timestamp: 1_800_000_000_000)
            var context = PhoneSyncE2EE.Context(method: "POST", target: YapperHandoff.path)
            let envelope = try PhoneSyncE2EE.seal(.init(body: body), header: header, context: context, keys: keys)
            context.requestSalt = header.salt
            let response = await engine.respond(
                to: PhoneSyncHTTPRequest(
                    method: "POST", path: YapperHandoff.path,
                    headers: ["authorization": PhoneSyncE2EE.Header.authorization(envelope.header)], body: envelope.body),
                connection: connection)
            let opened = try PhoneSyncE2EE.open(
                PhoneSyncE2EE.envelope(inAnswer: response.body), direction: .toPhone, context: context, keys: keys)
            return (opened.frame.status, opened.frame.body)
        }

        func ask(
            _ operation: YapperHandoff.Operation, _ bundle: YapperBundle? = nil, from key: YapperHandoff.PrivateKey? = nil,
            phone: YapperHandoff.Phone? = nil
        ) async throws -> (status: Int, answer: YapperHandoff.Answer?, received: YapperBundle?, nonce: Data)
        {
            let nonce = YapperID.randomBytes(16), mac = try engine.identity.key().publicKey.rawRepresentation
            let envelope = try bundle.map { try YapperHandoff.seal($0, .toMac, from: key ?? phoneKey, to: mac, nonce: nonce) }
            let (status, body) = try await sealed(
                JSONEncoder().encode(YapperHandoff.Request(operation: operation, nonce: nonce, envelope: envelope, phone: phone)))
            let answer = try? JSONDecoder().decode(YapperHandoff.Answer.self, from: body)
            let received = try answer?.envelope.map { try YapperHandoff.open($0, .toPhone, with: phoneKey, from: mac, nonce: nonce) }
            return (status, answer, received, nonce)
        }
    }

    private func bundle(_ name: String, contacts: [String] = []) throws -> YapperBundle {
        let root = YapperRoot(), now = Date(timeIntervalSince1970: Golden.at)
        var book = YapperBook()
        for contact in contacts {
            _ = try book.take(YapperShare(card: YapperCard(root: YapperRoot(), name: contact, revision: 1)), trust: .scannedInPerson, you: nil, now: now)
        }
        return YapperBundle(seed: root.seedBytes, card: try YapperCard(root: root, name: name, revision: 1), moves: [], book: book)
    }

    func testTheMacBecomesWhoTheIPhoneIsOnceSomebodySaysYes() async throws {
        let rig = try Rig(folder), theirs = try bundle("Raj", contacts: ["Maya"])
        try rig.vault.create(name: "Raj’s Mac")
        let old = try XCTUnwrap(rig.vault.snapshot().card)
        let status = try await rig.ask(.status)
        XCTAssertEqual(status.answer?.card, old)
        XCTAssertNil(status.answer?.envelope)
        XCTAssertEqual(rig.asked.questions, [], "nobody is bothered for that")

        rig.asked.answer = false
        let refused = try await rig.ask(.send, theirs)
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual(try rig.vault.snapshot().card, old)

        rig.asked.answer = true
        let done = try await rig.ask(.send, theirs)
        XCTAssertEqual(done.status, 200)
        let question = try XCTUnwrap(rig.asked.questions.last)
        XCTAssertEqual(question.kind, .adopt(theirs.card))
        XCTAssertEqual(question.deviceName, "Raj’s iPhone")
        XCTAssertEqual(
            question.matchCode,
            YapperHandoff.matchCode(
                nonce: done.nonce, phone: rig.phoneKey.publicKey.rawRepresentation, mac: try rig.engine.identity.key().publicKey.rawRepresentation))
        let now = try rig.vault.snapshot()
        XCTAssertEqual(now.card, theirs.card)
        XCTAssertEqual(now.book.contacts.map(\.name), ["Maya"])
        XCTAssertEqual(done.received?.moves.map(\.oldKey), [old.identityKey])
        XCTAssertEqual(now.certificate?.kind, .mac)
        XCTAssertNoThrow(try now.certificate?.verify(identityKey: theirs.card.identityKey, now: clock))

        // The same person by now: contacts go back and forth without a question.
        let asked = rig.asked.questions.count
        let merged = try await rig.ask(.merge, theirs)
        XCTAssertEqual(merged.status, 200)
        XCTAssertEqual(rig.asked.questions.count, asked)
        let other = try await rig.ask(.merge, bundle("Somebody else"))
        XCTAssertEqual(other.status, 403)
    }

    func testTheMacGivesItsOwnOnlyWhenSomebodySaysYes() async throws {
        let rig = try Rig(folder)
        let nobody = try await rig.ask(.fetch)
        XCTAssertEqual(nobody.status, 503)
        XCTAssertEqual(rig.asked.questions, [])
        try rig.vault.create(name: "Raj")
        rig.asked.answer = false
        let refused = try await rig.ask(.fetch)
        XCTAssertEqual(refused.status, 403)
        XCTAssertNil(refused.answer?.envelope)
        rig.asked.answer = true
        let given = try await rig.ask(.fetch)
        XCTAssertEqual(given.received?.card.name, "Raj")
        XCTAssertNoThrow(try given.received?.root())
        rig.asked.busy = true
        let busy = try await rig.ask(.fetch)
        XCTAssertEqual(busy.status, 503)
    }

    func testAYesIsToTheIDThatWasShown() async throws {
        let rig = try Rig(folder), other = try bundle("Somebody else")
        try rig.vault.create(name: "Raj")
        rig.asked.onAsk = { try? rig.vault.adopt(other) }
        let given = try await rig.ask(.fetch)
        XCTAssertEqual(given.status, 403)
        XCTAssertNil(given.answer?.envelope)
        XCTAssertEqual(try rig.vault.snapshot().card?.name, "Somebody else")
    }

    @MainActor
    func testThePageShowsWhatAHandoffChanged() async throws {
        let theirs = try bundle("Raj", contacts: ["Maya"]), gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        var made: YapperDesk?
        let rig = try Rig(folder) { vault in
            let desk = YapperDesk(gate: gate) { _ in vault }
            made = desk
            return desk.host
        }
        let desk = try XCTUnwrap(made)
        desk.onQuestion = { desk.answer(true) }
        let done = try await rig.ask(.send, theirs)
        XCTAssertEqual(done.status, 200)
        for _ in 0..<500 where desk.model.snapshot.card == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(desk.model.snapshot.card?.name, "Raj")
        // Nobody is asked about this one, and it is shown all the same.
        var more = theirs
        _ = try more.book.take(
            YapperShare(card: YapperCard(root: YapperRoot(), name: "Ben", revision: 1)), trust: .scannedInPerson, you: nil, now: clock)
        let merged = try await rig.ask(.merge, more)
        XCTAssertEqual(merged.status, 200)
        for _ in 0..<500 where desk.model.snapshot.book.contacts.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(desk.model.snapshot.book.sorted.map(\.name), ["Ben", "Maya"])
    }

    func testNothingButAPinnedSealedPairingGetsAnywhere() async throws {
        let body = try JSONEncoder().encode(YapperHandoff.Request(operation: .fetch, nonce: Data(count: 16)))
        XCTAssertTrue(PhoneSyncEngine.needsPairedDevice(YapperHandoff.path))
        // The token in the clear: refused by a pairing that seals, and by one that never has.
        for lasting in [true, false] {
            let home = folder.appendingPathComponent("\(lasting)")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let rig = try Rig(home, lasting: lasting)
            try rig.vault.create(name: "Raj")
            for headers in [["authorization": "Bearer \(rig.token)"], [:]] {
                let plain = PhoneSyncHTTPRequest(method: "POST", path: YapperHandoff.path, headers: headers, body: body)
                let answer = await rig.engine.respond(to: plain, connection: rig.connection)
                XCTAssertTrue([401, 403].contains(answer.status), "\(lasting) \(answer.status)")
            }
            if !lasting {
                // Sealed all right, by an iPhone whose own key nobody has proven.
                let unproven = try await rig.sealed(body)
                XCTAssertEqual(unproven.status, 403)
            }
            XCTAssertEqual(rig.asked.questions, [])
        }
        let none = try Rig(folder, offers: false)
        let missing = try await none.sealed(body)
        XCTAssertEqual(missing.status, 404)
    }

    func testLockedNobodyIsAskedAndALockWhileAskingWins() async throws {
        let rig = try Rig(folder)
        try rig.vault.create(name: "Raj")
        let mine = try rig.vault.snapshot().card
        rig.locked.set(true)
        for operation in [YapperHandoff.Operation.status, .fetch, .send, .merge] {
            let answer = try await rig.ask(operation, operation == .fetch || operation == .status ? nil : bundle("X"))
            XCTAssertEqual(answer.status, 403, operation.rawValue)
            XCTAssertNil(answer.answer?.card)
        }
        XCTAssertEqual(rig.asked.questions, [])
        rig.locked.set(false)
        rig.asked.onAsk = { rig.locked.set(true) }
        let given = try await rig.ask(.fetch)
        XCTAssertEqual(given.status, 403)
        XCTAssertNil(given.answer?.envelope)
        rig.locked.set(false)
        let taken = try await rig.ask(.send, bundle("Other"))
        XCTAssertEqual(taken.status, 403)
        rig.locked.set(false)
        XCTAssertEqual(try rig.vault.snapshot().card, mine)
    }

    func testAnEnvelopeOfAnotherDeviceAndAnUnpairingWhileAsking() async throws {
        let rig = try Rig(folder)
        let forged = try await rig.ask(.send, bundle("Raj"), from: YapperHandoff.PrivateKey())
        XCTAssertEqual(forged.status, 403)
        XCTAssertEqual(rig.asked.questions, [])
        rig.asked.onAsk = { rig.engine.devices.unpair(deviceId: "IPHONE-1") }
        let gone = try await rig.ask(.send, bundle("Raj"))
        XCTAssertEqual(gone.status, 403)
        XCTAssertNil(try rig.vault.snapshot().card)
    }

    // MARK: With nobody asked

    func testAMacThatIsNobodyBecomesWhoTheIPhoneIsWithNoQuestion() async throws {
        let rig = try Rig(folder), theirs = try bundle("Raj", contacts: ["Maya"])
        let status = try await rig.ask(.status, phone: .init(card: theirs.card))
        XCTAssertEqual(status.status, 200)
        XCTAssertNil(status.answer?.card)
        XCTAssertEqual(status.answer?.standing, .init(digest: nil, wasErased: false))
        let manual = try await rig.ask(.status)
        XCTAssertNil(manual.answer?.standing, "one from before this gets what it knows")

        let done = try await rig.ask(.automatic, theirs)
        XCTAssertEqual(done.status, 200)
        XCTAssertEqual(rig.asked.questions, [])
        let now = try rig.vault.snapshot()
        XCTAssertEqual(now.card, theirs.card)
        XCTAssertEqual(now.book.contacts.map(\.name), ["Maya"])
        XCTAssertEqual(now.certificate?.kind, .mac, "keys of its own")
        XCTAssertNoThrow(try now.certificate?.verify(identityKey: theirs.card.identityKey, now: clock))
        XCTAssertEqual(done.received?.card, theirs.card)

        // The same person from then on: what either has goes to the other.
        var more = theirs
        _ = try more.book.take(
            YapperShare(card: YapperCard(root: YapperRoot(), name: "Ben", revision: 1)), trust: .scannedInPerson, you: nil, now: clock)
        _ = try rig.vault.changeBook { try $0.saveTeam(name: "Band", members: $0.contacts.map(\.id), now: self.clock) }
        more.card = try YapperCard(root: theirs.root(), name: "Raj S", revision: 2)
        let merged = try await rig.ask(.automatic, more)
        XCTAssertEqual(merged.received?.book.sorted.map(\.name), ["Ben", "Maya"])
        XCTAssertEqual(merged.received?.book.teams.map(\.name), ["Band"])
        XCTAssertEqual(try rig.vault.snapshot().card?.name, "Raj S")
        XCTAssertEqual(rig.asked.questions, [])
        let after = try await rig.ask(.status, phone: .init(card: more.card))
        XCTAssertEqual(after.answer?.standing?.digest, try rig.vault.standing().digest)
        XCTAssertNotNil(after.answer?.standing?.digest)
    }

    func testAnIPhoneThatIsNobodyGetsTheMacsWithNoQuestion() async throws {
        let rig = try Rig(folder)
        let none = try await rig.ask(.automatic)
        XCTAssertEqual(none.status, 503)
        try rig.vault.create(name: "Raj")
        let given = try await rig.ask(.automatic)
        XCTAssertEqual(given.received?.card, try rig.vault.snapshot().card)
        XCTAssertNoThrow(try given.received?.root())
        XCTAssertEqual(rig.asked.questions, [])
        // By hand it is still asked about.
        _ = try await rig.ask(.fetch)
        XCTAssertEqual(rig.asked.questions.count, 1)
    }

    func testADifferentOrADeletedIDIsNeverReplacedByItself() async throws {
        let rig = try Rig(folder), theirs = try bundle("Raj")
        try rig.vault.create(name: "Raj’s Mac")
        let mine = try XCTUnwrap(rig.vault.snapshot().card)
        let other = try await rig.ask(.automatic, theirs)
        XCTAssertEqual(other.status, 409)
        XCTAssertNil(other.answer?.envelope)
        XCTAssertEqual(try rig.vault.snapshot().card, mine)
        // By hand, with a yes, it goes on as before.
        let byHand = try await rig.ask(.send, theirs)
        XCTAssertEqual(byHand.status, 200)
        XCTAssertEqual(rig.asked.questions.map(\.kind), [.adopt(theirs.card)])
        XCTAssertEqual(rig.asked.questions.first?.matchCode.count, 4)

        try rig.vault.erase()
        let status = try await rig.ask(.status, phone: .init(card: theirs.card))
        XCTAssertEqual(status.answer?.standing?.wasErased, true)
        let gone = try await rig.ask(.automatic, theirs)
        XCTAssertEqual(gone.status, 410)
        XCTAssertNil(try rig.vault.snapshot().card)
        try rig.vault.takeBackErasure()
        let back = try await rig.ask(.automatic, theirs)
        XCTAssertEqual(back.status, 200)
        XCTAssertEqual(try rig.vault.snapshot().card, theirs.card)
    }

    func testNothingGoesByItselfWhileLockedOrBusyOrToSomebodyElse() async throws {
        let theirs = try bundle("Raj"), saved = PhoneSyncLiveFlag(false), busy = PhoneSyncLiveFlag(false)
        let rig = try Rig(folder) { vault in
            YapperHandoffHost(vault: vault, approve: { _ in XCTFail("asked"); return true }, isBusy: { busy.isOn }, isLockedOnDisk: { saved.isOn })
        }
        func assertClosed(_ status: Int, line: UInt = #line) async throws {
            for (operation, bundle, phone) in [
                (YapperHandoff.Operation.status, nil, YapperHandoff.Phone(card: theirs.card)), (.automatic, theirs, nil), (.automatic, nil, nil),
            ] as [(YapperHandoff.Operation, YapperBundle?, YapperHandoff.Phone?)] {
                let answer = try await rig.ask(operation, bundle, phone: phone)
                XCTAssertEqual(answer.status, status, operation.rawValue, line: line)
                XCTAssertNil(answer.answer?.card, line: line)
                XCTAssertNil(answer.answer?.envelope, line: line)
            }
        }
        for hasOne in [false, true] {
            if hasOne { try rig.vault.create(name: "Mine") }
            let mine = try rig.vault.snapshot().card
            rig.locked.set(true)
            try await assertClosed(403)
            rig.locked.set(false)
            saved.set(true)
            try await assertClosed(403)
            saved.set(false)
            busy.set(true)
            try await assertClosed(503)
            busy.set(false)
            XCTAssertEqual(try rig.vault.snapshot().card, mine)
        }
        try rig.vault.erase()
        try rig.vault.takeBackErasure()
        let forged = try await rig.ask(.automatic, theirs, from: YapperHandoff.PrivateKey())
        XCTAssertEqual(forged.status, 403)
        XCTAssertNil(try rig.vault.snapshot().card)
    }

    private final class Phones: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [YapperPhone] = []
        var cards: [YapperCard?] { lock.withLock { kept.map(\.card) } }
        func note(_ phone: YapperPhone) { lock.withLock { kept.append(phone) } }
    }

    /// What is asked by hand, and `merge`, which nobody is asked about, are held to the saved lock as well.
    func testTheSavedLockCountsForEverything() async throws {
        let saved = PhoneSyncLiveFlag(false), busy = PhoneSyncLiveFlag(false), phones = Phones()
        let onAsk = PhoneSyncLiveFlag(false)
        let rig = try Rig(folder) { vault in
            YapperHandoffHost(
                vault: vault, approve: { _ in if onAsk.isOn { saved.set(true) }; return true }, isBusy: { busy.isOn },
                isLockedOnDisk: { saved.isOn }, onPhone: { phones.note($0) })
        }
        let theirs = try bundle("Raj")
        try rig.vault.adopt(theirs)
        var more = theirs
        _ = try more.book.take(
            YapperShare(card: YapperCard(root: YapperRoot(), name: "Ben", revision: 1)), trust: .scannedInPerson, you: nil, now: clock)
        let digest = try rig.vault.standing().digest
        saved.set(true)
        for (operation, bundle) in [
            (YapperHandoff.Operation.status, nil), (.merge, more), (.send, more), (.fetch, nil), (.automatic, more),
        ] as [(YapperHandoff.Operation, YapperBundle?)] {
            let answer = try await rig.ask(operation, bundle)
            XCTAssertEqual(answer.status, 403, operation.rawValue)
            XCTAssertNil(answer.answer?.card)
            XCTAssertNil(answer.answer?.envelope)
        }
        saved.set(false)
        busy.set(true)
        let merging = try await rig.ask(.merge, more)
        XCTAssertEqual(merging.status, 503)
        busy.set(false)
        XCTAssertEqual(try rig.vault.standing().digest, digest)
        XCTAssertEqual(phones.cards, [])

        // It goes on while somebody is asked.
        onAsk.set(true)
        for (operation, bundle) in [(.fetch, nil), (.send, try bundle("Other"))] as [(YapperHandoff.Operation, YapperBundle?)] {
            let late = try await rig.ask(operation, bundle)
            XCTAssertEqual(late.status, 403, operation.rawValue)
            XCTAssertNil(late.answer?.envelope)
            saved.set(false)
        }
        XCTAssertEqual(try rig.vault.standing().digest, digest)
        XCTAssertEqual(phones.cards, [])
    }

    func testALockThatComesOnWhileAStatusIsAnsweredWins() async throws {
        let saved = PhoneSyncLiveFlag(false), phones = Phones()
        let rig = try Rig(folder) { vault in
            YapperHandoffHost(
                vault: vault, approve: { _ in true }, isBusy: { saved.set(true); return false }, isLockedOnDisk: { saved.isOn },
                onPhone: { phones.note($0) })
        }
        try rig.vault.create(name: "Raj")
        let answer = try await rig.ask(.status, phone: .init(card: bundle("X").card))
        XCTAssertEqual(answer.status, 403)
        XCTAssertNil(answer.answer?.card)
        XCTAssertNil(answer.answer?.standing)
        XCTAssertEqual(phones.cards, [])
    }

    /// Whichever way the two became one, what this Mac knows of the iPhone follows.
    @MainActor
    func testTheConflictGoesOnceItIsSettled() async throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        var made: YapperDesk?
        let rig = try Rig(folder) { vault in
            let desk = YapperDesk(gate: gate) { _ in vault }
            made = desk
            return desk.host
        }
        let desk = try XCTUnwrap(made), devices = rig.engine.devices.devices
        desk.onQuestion = { desk.answer(true) }
        XCTAssertNotNil(desk.model.attempt { try $0.create(name: "Raj on Mac") })
        func eventually(_ what: String, _ isSo: () -> Bool) async throws {
            for _ in 0..<500 where !isSo() { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(isSo(), what)
        }
        // The Mac becomes who the iPhone is.
        let theirs = try bundle("Raj")
        _ = try await rig.ask(.status, phone: .init(card: theirs.card))
        try await eventually("a conflict") { desk.other(among: devices) != nil }
        let sent = try await rig.ask(.send, theirs)
        XCTAssertEqual(sent.status, 200)
        try await eventually("sent") { desk.model.snapshot.card == theirs.card && desk.other(among: devices) == nil }

        // The iPhone was somebody else, took the Mac's, and brings its contacts.
        for operation in [YapperHandoff.Operation.merge, .automatic] {
            _ = try await rig.ask(.status, phone: .init(card: bundle("Somebody else").card))
            try await eventually("another conflict") { desk.other(among: devices) != nil }
            let refused = try await rig.ask(operation, bundle("A third"))
            XCTAssertNotEqual(refused.status, 200)
            XCTAssertNotNil(desk.other(among: devices), "that settled nothing")
            let done = try await rig.ask(operation, theirs)
            XCTAssertEqual(done.status, 200)
            try await eventually(operation.rawValue) { desk.other(among: devices) == nil }
        }
    }

    func testAnOldOrOpenPairingGetsNothingByItself() async throws {
        let rig = try Rig(folder, lasting: false)
        try rig.vault.create(name: "Raj")
        for request in [
            YapperHandoff.Request(operation: .automatic, nonce: Data(count: 16)),
            YapperHandoff.Request(operation: .status, nonce: Data(count: 16), phone: .init()),
        ] {
            let body = try JSONEncoder().encode(request)
            let unproven = try await rig.sealed(body)
            XCTAssertEqual(unproven.status, 403)
            XCTAssertNil((try? JSONDecoder().decode(YapperHandoff.Answer.self, from: unproven.body))?.card)
            let plain = await rig.engine.respond(
                to: PhoneSyncHTTPRequest(
                    method: "POST", path: YapperHandoff.path, headers: ["authorization": "Bearer \(rig.token)"], body: body),
                connection: rig.connection)
            XCTAssertTrue([401, 403].contains(plain.status), "\(plain.status)")
        }
        let device = try XCTUnwrap(rig.engine.devices.devices.first)
        XCTAssertFalse(device.canCarryYapperID, "also once it has sealed something")
    }

    @MainActor
    func testTheOpenPageFillsAndSaysWhoIsDifferent() async throws {
        let theirs = try bundle("Raj"), gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        var made: YapperDesk?
        let rig = try Rig(folder) { vault in
            let desk = YapperDesk(gate: gate) { _ in vault }
            made = desk
            return desk.host
        }
        let desk = try XCTUnwrap(made), devices = rig.engine.devices.devices
        desk.onQuestion = { XCTFail("nobody is asked") }
        desk.model.reload()
        func note() -> YapperPhoneNote? { .of(devices, isRunning: true, phones: desk.phones, snapshot: desk.model.snapshot) }
        func eventually(_ what: String, _ isSo: () -> Bool) async throws {
            for _ in 0..<500 where !isSo() { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(isSo(), what)
        }
        let busy = try await rig.ask(.automatic, theirs)
        XCTAssertEqual(busy.status, 200)
        try await eventually("the page") { desk.model.snapshot.card?.name == "Raj" }
        XCTAssertNil(desk.other(among: devices))

        let somebody = try bundle("Somebody else")
        _ = try await rig.ask(.status, phone: .init(card: somebody.card))
        try await eventually("who it is") { desk.other(among: devices)?.card == somebody.card }
        XCTAssertNil(desk.other(among: []), "not paired any more")

        // Deleted here: it says so, and only the button has it come back.
        let stamp = try XCTUnwrap(desk.host.stamp())
        XCTAssertNotNil(desk.model.attempt { try $0.erase() })
        XCTAssertEqual(note(), .deleted("Raj’s iPhone", phoneHasOne: true))
        desk.useThePhones()
        XCTAssertGreaterThan(try XCTUnwrap(desk.host.stamp()), stamp)
        XCTAssertEqual(note(), .coming("Raj’s iPhone"))

        gate.setScreenLocked(true)
        XCTAssertEqual(desk.phones, [:], "in the same turn")
    }

    func testWhatThePageSaysOfThePairedIPhone() throws {
        func device(_ id: String, version: Int?, key: Data?) -> PhoneSyncDevice {
            PhoneSyncDevice(deviceId: id, deviceName: id, tokenHash: id, pairedAt: 0, lastSyncedAt: nil, e2eeVersion: version, publicKey: key)
        }
        let old = device("Old", version: nil, key: nil), sealing = device("Sealing", version: 2, key: nil)
        let new = device("New", version: 2, key: Data(count: 32)), card = try bundle("Raj").card
        func note(_ devices: [PhoneSyncDevice], _ phones: [String: YapperPhone] = [:], isRunning: Bool = true, _ change: (inout YapperSnapshot) -> Void = { _ in }) -> YapperPhoneNote? {
            var snapshot = YapperSnapshot()
            change(&snapshot)
            return .of(devices, isRunning: isRunning, phones: phones, snapshot: snapshot)
        }
        let has = ["New": YapperPhone(deviceID: "New", name: "New", card: card)]
        XCTAssertNil(note([]))
        XCTAssertNil(note([new], isRunning: false))
        XCTAssertEqual(note([old]), .pairAgain("Old"))
        XCTAssertEqual(note([sealing]), .pairAgain("Sealing"), "it seals, and neither has the other's proven key")
        XCTAssertEqual(note([old, new]), .waiting("New"))
        XCTAssertEqual(note([new], has), .coming("New"))
        XCTAssertEqual(note([new], ["New": YapperPhone(deviceID: "New", name: "New")]), .nobodyEither("New"))
        XCTAssertEqual(note([new], has) { $0.wasErased = true }, .deleted("New", phoneHasOne: true))
        XCTAssertEqual(note([new]) { $0.wasErased = true }, .deleted("New", phoneHasOne: nil))
        XCTAssertEqual(
            note([new], ["New": YapperPhone(deviceID: "New", name: "New")]) { $0.wasErased = true }, .deleted("New", phoneHasOne: false))
        XCTAssertEqual(note([new], has) { $0.forgottenID = "x" }, .another("New"))
        XCTAssertEqual(note([new], has) { $0.forgottenID = card.yapperID }, .coming("New"))
    }

    func testTheSavedVaultCountsAndDamageIsALock() throws {
        let file = folder.appendingPathComponent("config.json")
        XCTAssertEqual(YapperDesk.isVaultOn(savedIn: file), false, "never saved, so never switched on")
        for (text, expected) in [
            (#"{"history":true}"#, false), (#"{"ambientEncryptWithSecureEnclave":true}"#, true),
            (#"{"ambientEncryptWithSecureEnclave":"yes"}"#, nil), ("{", nil), ("", nil), ("[]", nil),
            (#"{"ambientEncryptWithSecureEnclave":null}"#, nil),
            (#"{"ambientEncryptWithSecureEnclave":false,"ambientEncryptWithSecureEnclave":true}"#, nil),
        ] as [(String, Bool?)] {
            try Data(text.utf8).write(to: file)
            XCTAssertEqual(YapperDesk.isVaultOn(savedIn: file), expected, text)
        }
        // There, and not to be read.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        XCTAssertNil(YapperDesk.isVaultOn(savedIn: file))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder.appendingPathComponent("gone"))
        XCTAssertNil(YapperDesk.isVaultOn(savedIn: file), "a link that leads nowhere")
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false)
        gate.authenticate = { $0(true) }
        func isLocked(_ saved: Bool?) -> Bool { YapperDesk(gate: gate, savedVault: { saved }).host.isLockedOnDisk() }
        XCTAssertFalse(isLocked(false))
        XCTAssertTrue(isLocked(nil))
        XCTAssertTrue(isLocked(true), "switched on outside the app, which has not heard of it")
        gate.setVaultOn(true)
        gate.unlock()
        XCTAssertFalse(gate.isShut)
        XCTAssertFalse(isLocked(true), "its owner has just opened it")
    }

    @MainActor
    func testAnIPhoneThatCameWhileBusyIsToldWhenItIsOver() async throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), desk = desk(gate)
        var busy = true
        desk.isBusy = { busy }
        let before = try XCTUnwrap(desk.host.stamp())
        let isBusy = await desk.host.isBusy()
        XCTAssertTrue(isBusy)
        busy = false
        for _ in 0..<1_500 where desk.host.stamp() == before { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(try XCTUnwrap(desk.host.stamp()), before)
    }

    func testAQuestionGoesAwayWhenTheMacLocks() async throws {
        let gate = PeoplePrivacyGate(isScreenLocked: false, observing: false), desk = desk(gate)
        let card = try bundle("Raj").card, host = desk.host
        let shown = expectation(description: "asked")
        desk.onQuestion = { shown.fulfill() }
        async let answer = host.approve(YapperHandoffQuestion(kind: .adopt(card), deviceName: "iPhone", matchCode: "0694"))
        await fulfillment(of: [shown], timeout: 5)
        await MainActor.run {
            XCTAssertEqual(desk.handoff?.matchCode, "0694")
            gate.setScreenLocked(true)
            XCTAssertNil(desk.handoff, "in the same turn")
        }
        let approved = await answer
        XCTAssertFalse(approved)
    }

    func testTheKitIsAPageThatCanBePrinted() throws {
        let kit = hex(Golden.recoveryKit), pdf = YapperKitPage.pdf(kit, name: "Ada Lövelace")
        XCTAssertEqual(pdf.prefix(5), Data("%PDF-".utf8))
        let page = try XCTUnwrap(CGDataProvider(data: pdf as CFData).flatMap(CGPDFDocument.init)?.page(at: 1))
        XCTAssertEqual(page.getBoxRect(.mediaBox).size, CGSize(width: 595, height: 842))
        // What is in the codes is read back by a detector that has nothing to do with this.
        for text in [YapperRecovery.text(kit), Golden.link] {
            let code = try XCTUnwrap(YapperQRCode.image(text)), size = code.width * 6
            let context = try XCTUnwrap(CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            context.interpolationQuality = .none
            context.draw(code, in: CGRect(x: 0, y: 0, width: size, height: size))
            let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
            let found = detector?.features(in: CIImage(cgImage: try XCTUnwrap(context.makeImage()))) as? [CIQRCodeFeature]
            XCTAssertEqual(found?.first?.messageString, text)
        }
    }
}
