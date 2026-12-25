import CryptoKit
import Foundation
import XCTest
@testable import YapCore

/// Yapper ID. What is under test here is byte for byte what the Mac has, which its own tests check
/// (`native/Tests/yap-helper-tests/YapperIDTests.swift`), so the rules are only tried here.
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

    // MARK: - Cards

    private func person(_ name: String, revision: UInt32 = 1, root: YapperRoot = YapperRoot()) throws -> (root: YapperRoot, card: YapperCard) {
        (root, try YapperCard(root: root, name: name, revision: revision))
    }

    func testACardOfAnOrdinaryNameIsAboutAHundredAndSixtyBytes() throws {
        let card = try YapperCard(root: YapperRoot(), name: "Raj Sharma", tagline: "Making Yap", color: 3, revision: 1)
        XCTAssertLessThanOrEqual(card.data.count, 162)
        XCTAssertEqual(card.monogram, "RS")
        let longest = try YapperCard(
            root: YapperRoot(), name: String(repeating: "牛", count: 80), tagline: String(repeating: "é", count: 200),
            monogram: "🇮🇳🇮🇳🇮🇳", revision: .max)
        XCTAssertLessThanOrEqual(longest.data.count, YapperCard.maxBytes)
        XCTAssertEqual(try YapperCard(data: longest.data), longest)
        XCTAssertLessThanOrEqual(YapperShare(card: longest).link.absoluteString.utf8.count, YapperShare.maxLinkLength)
    }

    func testNoByteOfACardCanBeChanged() throws {
        let data = try person("Maya").card.data
        for index in data.indices {
            var changed = data
            changed[index] ^= 1
            XCTAssertThrowsError(try YapperCard(data: changed), "\(index)")
        }
        for wrong in [Data(), data.dropLast(), data + [0], Data([2]) + data.dropFirst()] { XCTAssertThrowsError(try YapperCard(data: wrong)) }
        XCTAssertThrowsError(try YapperCard(data: Data([2]) + data.dropFirst())) {
            XCTAssertEqual($0 as? YapperID.Failure, .unsupportedVersion)
        }
    }

    func testNamesAreCleanedAndADirtyOneIsNotTakenEvenWhenSigned() throws {
        XCTAssertEqual(YapperName.name("  Ma\u{202E}ya\n\u{0000}\u{200B} "), "Maya")
        XCTAssertEqual(YapperName.name(String(repeating: "a", count: 47) + "  b"), String(repeating: "a", count: 47))
        for raw in ["Maya", "  é  ", String(repeating: "👩‍👩‍👧 ", count: 40), "\u{202E}"] {
            XCTAssertEqual(YapperName.name(YapperName.name(raw)), YapperName.name(raw))
        }
        XCTAssertThrowsError(try YapperCard(root: YapperRoot(), name: " \n ", revision: 1))
        // Signed all right, with a mark in the name that turns text around.
        let root = YapperRoot(), key = try root.identityKey()
        var writer = YapperWriter()
        writer.byte(1)
        writer.raw(try root.identityPublicKey())
        writer.raw(try root.discoveryPublicKey())
        writer.number(UInt32(1))
        writer.byte(0)
        ["M", "Ma\u{202E}ya", ""].forEach { writer.short($0) }
        XCTAssertThrowsError(try YapperCard(data: writer.data + YapperID.sign(writer.data, with: key, for: "card"))) {
            XCTAssertEqual($0 as? YapperID.Failure, .malformed)
        }
    }

    func testASignatureForOneThingIsNotOneForAnother() throws {
        let root = YapperRoot(), key = try root.identityKey(), me = try root.identityPublicKey()
        let message = Data("the same bytes".utf8)
        let signature = try YapperID.sign(message, with: key, for: "card")
        XCTAssertTrue(YapperID.isSigned(message, signature, by: me, for: "card"))
        for other in ["moved-from", "moved-to", "device-cert"] { XCTAssertFalse(YapperID.isSigned(message, signature, by: me, for: other)) }
    }

    // MARK: - Links and files

    func testLinksAndFilesGoThereAndBack() throws {
        let share = YapperShare(card: try person("Maya Rao").card)
        XCTAssertTrue(share.webLink.absoluteString.hasPrefix("https://yap.raj.how/id#"))
        XCTAssertNil(share.webLink.query)
        for url in [share.link, share.webLink] {
            XCTAssertTrue(YapperShare.isLink(url))
            XCTAssertEqual(try YapperShare(url: url), share)
            XCTAssertEqual(try YapperShare(text: " \(url.absoluteString)\n"), share)
        }
        XCTAssertEqual(try YapperShare(file: share.file), share)
        // A slice does not begin at 0.
        XCTAssertEqual(try YapperShare(file: (Data([9]) + share.file).dropFirst()), share)
        XCTAssertEqual(share.fileName, "Maya Rao.yapper")
        XCTAssertEqual(YapperShare(card: try person("../a:b").card).fileName, "---a-b.yapper")
    }

    func testOtherLinksAreNotTaken() throws {
        let share = YapperShare(card: try person("Maya").card), code = YapperBase64.encode(share.data)
        for text in [
            "yap://id/", "yap://id", "yap://id/\(code)=", "yap://id/\(code)/x", "yap://id/\(code)?a=1", "yap://id/\(code)#x",
            "yap://id/%\(code)", "https://yap.raj.how/id", "https://yap.raj.how/id#", "https://yap.raj.how/id?c=\(code)",
            "https://yap.raj.how/id?x=1#\(code)", "https://u:p@yap.raj.how/id#\(code)", "https://yap.raj.how:8443/id#\(code)",
            "https://yap.raj.how.example.org/id#\(code)", "http://yap.raj.how/id#\(code)", "https://yap.raj.how/other#\(code)",
            "yap://settings/\(code)", "", code, "yap://id/" + String(repeating: "A", count: 5_000),
        ] { XCTAssertThrowsError(try YapperShare(text: text), text) }
        XCTAssertFalse(YapperShare.isLink(try XCTUnwrap(URL(string: "yap://settings"))))
        XCTAssertThrowsError(try YapperShare(file: share.data))
        XCTAssertThrowsError(try YapperShare(file: Data(count: 100_000)))
    }

    // MARK: - Moving

    func testAMoveTakesBothSignatures() throws {
        let old = YapperRoot(), new = YapperRoot(), other = YapperRoot()
        let cert = try YapperMovedToCert(from: old, to: new, now: clock)
        XCTAssertEqual(cert.data.count, 201)
        for index in cert.data.indices {
            var changed = cert.data
            changed[index] ^= 1
            XCTAssertThrowsError(try YapperMovedToCert(data: changed), "\(index)")
        }
        // The new key signs too, so nobody can say that they have become somebody else.
        let stolen = try YapperMovedToCert(from: old, to: other, now: clock).data
        var mixed = Data(cert.data.prefix(73))
        mixed.append(cert.data[73..<137])
        mixed.append(stolen[137...])
        XCTAssertThrowsError(try YapperMovedToCert(data: mixed))
        XCTAssertThrowsError(try YapperMovedToCert(from: old, to: old))
        // Not one that leads elsewhere.
        XCTAssertEqual(YapperShare(card: try person("O", root: other).card, moves: [cert]).moves, [])
    }

    func testOnlyMovesThatLeadToTheCardAreKept() throws {
        let roots = (0..<5).map { _ in YapperRoot() }
        let certs = try (0..<4).map { try YapperMovedToCert(from: roots[$0], to: roots[$0 + 1], now: clock.addingTimeInterval(Double($0))) }
        let share = YapperShare(card: try person("Last", root: roots[4]).card, moves: certs)
        XCTAssertEqual(share.moves, [certs[3], certs[2], certs[1]])
        let read = try YapperShare(url: share.link)
        XCTAssertEqual(read, share)
        // Back to an earlier one: no going round in circles.
        let back = try YapperMovedToCert(from: roots[1], to: roots[0], now: clock.addingTimeInterval(9))
        XCTAssertEqual(YapperShare(card: try person("First", root: roots[0]).card, moves: [certs[0], back]).moves, [back])
    }

    // MARK: - Devices

    func testACertificateIsForOneDeviceOfOnePersonForAYear() throws {
        let root = YapperRoot(), phone = YapperDeviceKeys(), mac = YapperDeviceKeys()
        let me = try root.identityPublicKey()
        let cert = try phone.certificate(kind: .iPhone, signedBy: root, now: clock)
        XCTAssertNoThrow(try cert.verify(identityKey: me, now: clock))
        XCTAssertEqual(try YapperDeviceCert(data: cert.data), cert)
        XCTAssertThrowsError(try cert.verify(identityKey: YapperRoot().identityPublicKey(), now: clock)) {
            XCTAssertEqual($0 as? YapperID.Failure, .notAuthentic)
        }
        for now in [clock.addingTimeInterval(366 * 86_400), clock.addingTimeInterval(-2 * 86_400)] {
            XCTAssertThrowsError(try cert.verify(identityKey: me, now: now)) { XCTAssertEqual($0 as? YapperID.Failure, .expired) }
        }
        for index in cert.data.indices {
            var changed = cert.data
            changed[index] ^= 1
            XCTAssertThrowsError(try YapperDeviceCert(data: changed).verify(identityKey: me, now: clock), "\(index)")
        }
        // Two devices of one person: one identity, and no key in common.
        let second = try mac.certificate(kind: .mac, signedBy: root, now: clock)
        XCTAssertNoThrow(try second.verify(identityKey: me, now: clock))
        XCTAssertTrue(Set([cert.signPublicKey, cert.boxPublicKey, cert.deviceID])
            .isDisjoint(with: [second.signPublicKey, second.boxPublicKey, second.deviceID, me, try root.discoveryPublicKey()]))
        XCTAssertEqual(try YapperDeviceKeys(data: phone.data).data, phone.data)
        let tooLong = try phone.certificate(kind: .iPhone, signedBy: root, now: clock, lifetime: 500 * 86_400)
        XCTAssertThrowsError(try tooLong.verify(identityKey: me, now: clock))
    }

    func testSecretsAreNotPrinted() throws {
        let root = YapperRoot(), keys = YapperDeviceKeys()
        var text = "\(root) \(String(reflecting: root)) \(keys)"
        dump(root, to: &text)
        dump(keys, to: &text)
        XCTAssertFalse(text.contains("SymmetricKey"))
        XCTAssertFalse(text.contains("bytes"))
        XCTAssertTrue(text.contains("redacted"))
    }

    // MARK: - Being seen

    func testVisibilityDefaultsToEveryoneAndStaysPublic() {
        XCTAssertEqual(YapperVisibility().mode(), .everyone)
        let open = YapperVisibility(.everyone, at: clock)
        XCTAssertEqual(open.mode(at: clock.addingTimeInterval(599)), .everyone)
        XCTAssertNil(open.publicUntil(now: clock))
        XCTAssertEqual(open.mode(at: clock.addingTimeInterval(600)), .everyone)
        XCTAssertEqual(open.mode(at: .distantFuture), .everyone)
        XCTAssertEqual(YapperVisibility(.contactsOnly, at: clock).mode(at: .distantFuture), .contactsOnly)
        XCTAssertEqual(YapperVisibility(.ghost, at: clock).mode(at: .distantFuture), .ghost)
    }

    func testALockedDeviceAndAGhostSayNothingButThatTheyListen() {
        for mode in YapperVisibility.Mode.allCases {
            let visibility = YapperVisibility(mode, at: clock)
            for locked in [true, nil] as [Bool?] {
                XCTAssertEqual(visibility.broadcast(isPrivacyLocked: locked, isAmbientRecording: false, now: clock), .nothing)
                XCTAssertEqual(visibility.broadcast(isPrivacyLocked: locked, isAmbientRecording: true, now: clock), .listeningOnly)
            }
        }
        let ghost = YapperVisibility(.ghost, at: clock)
        XCTAssertEqual(ghost.broadcast(isPrivacyLocked: false, isAmbientRecording: false, now: clock), .nothing)
        XCTAssertEqual(ghost.broadcast(isPrivacyLocked: false, isAmbientRecording: true, now: clock), .listeningOnly)
        XCTAssertEqual(YapperVisibility().broadcast(isPrivacyLocked: false, isAmbientRecording: true, now: clock), .everyone)
        XCTAssertEqual(
            YapperVisibility(.contactsOnly, at: clock).broadcast(isPrivacyLocked: false, isAmbientRecording: true, now: clock), .contacts)
        XCTAssertEqual(
            YapperVisibility(.everyone, at: clock).broadcast(isPrivacyLocked: false, isAmbientRecording: false, now: clock), .everyone)
    }

    func testContactsFindEachOtherAndNobodyElseDoes() throws {
        let me = try person("Me"), maya = try person("Maya"), stranger = try person("Stranger")
        let token = Data("yap-token".utf8)
        let sent = try YapperTag.tags(root: me.root, contacts: [maya.card], token: token, now: clock)
        XCTAssertEqual(sent.count, 16)
        XCTAssertTrue(sent.allSatisfy { $0.count == 4 })
        func finds(_ root: YapperRoot, _ after: TimeInterval = 0, _ token: Data = Data("yap-token".utf8)) -> Bool {
            !YapperTag.matches(sent, root: root, contacts: [me.card], token: token, now: clock.addingTimeInterval(after)).isEmpty
        }
        XCTAssertTrue(finds(maya.root))
        XCTAssertTrue(finds(maya.root, 600))
        XCTAssertFalse(finds(maya.root, 1_300))
        XCTAssertFalse(finds(maya.root, 0, Data("another".utf8)))
        // Has the card, and is not in the contacts.
        XCTAssertFalse(finds(stranger.root))
        XCTAssertThrowsError(try YapperTag.pairKey(me.root, Data(count: 32)), "a key that anybody could agree with")
    }

    func testTheNumberOfTagsSaysNothingAboutTheNumberOfContacts() throws {
        let me = YapperRoot(), card = try person("Maya").card
        for (contacts, tags) in [(0, 16), (16, 16), (17, 64), (64, 64), (65, 128), (128, 128), (129, 128)] {
            let sent = try YapperTag.tags(
                root: me, contacts: Array(repeating: card, count: contacts), token: Data(), now: clock)
            XCTAssertEqual(sent.count, tags, "\(contacts)")
        }
    }

    // MARK: - Recovery

    func testAKitOpensWithItsPassphraseAlone() throws {
        let me = try person("Raj"), share = YapperShare(card: me.card)
        let kit = try YapperRecovery.seal(me.root, share, passphrase: "  a long passphrase ")
        let opened = try YapperRecovery.open(kit, passphrase: "a long passphrase")
        XCTAssertEqual(opened.root.seedBytes, me.root.seedBytes)
        XCTAssertEqual(opened.share, share)
        XCTAssertNil(kit.range(of: me.root.seedBytes))
        XCTAssertThrowsError(try YapperRecovery.open(kit, passphrase: "a long passphrasf")) {
            XCTAssertEqual($0 as? YapperRecovery.Failure, .wrongPassphrase)
        }
        for index in [25, 60, kit.count - 1] {
            var damaged = kit
            damaged[index] ^= 1
            XCTAssertThrowsError(try YapperRecovery.open(damaged, passphrase: "a long passphrase"), "\(index)")
        }
        // Asks for one round, or for a day's worth of them.
        for count in [UInt32(1), .max] {
            var writer = YapperWriter()
            writer.byte(1)
            writer.number(count)
            XCTAssertThrowsError(try YapperRecovery.open(writer.data + kit.dropFirst(5), passphrase: "a long passphrase")) {
                XCTAssertEqual($0 as? YapperRecovery.Failure, .malformed)
            }
        }
        let text = YapperRecovery.text(kit)
        XCTAssertNil(URL(string: text).flatMap { YapperShare.isLink($0) ? $0 : nil })
        XCTAssertEqual(YapperRecovery.kit(inText: "Kept safe:\n" + text.enumerated().map { $0 % 40 == 39 ? "\($1)\n" : "\($1)" }.joined()), kit)
        XCTAssertNil(YapperRecovery.kit(inText: "nothing here"))
    }

    func testWeakPassphrasesAreRefusedAndSuggestedOnesAreNot() throws {
        for weak in ["", "short", "aaaaaaaaaaaaaaaa", "ababababababab"] {
            XCTAssertFalse(YapperRecovery.isStrong(weak), weak)
            XCTAssertThrowsError(try YapperRecovery.seal(YapperRoot(), YapperShare(card: person("A").card), passphrase: weak))
        }
        let one = YapperRecovery.suggestedPassphrase()
        XCTAssertTrue(YapperRecovery.isStrong(one))
        XCTAssertEqual(one.count, 24)
        XCTAssertNotEqual(one, YapperRecovery.suggestedPassphrase())
    }

    // MARK: - Contacts

    func testTrustOnlyGoesUpAndTheNewerCardIsKept() throws {
        var book = YapperBook()
        let maya = try person("Maya")
        guard case .added(let added, 0) = try book.take(YapperShare(card: maya.card), trust: .addedViaLink, you: nil) else { return XCTFail() }
        XCTAssertEqual(added.trust, .addedViaLink)
        guard case .unchanged = try book.take(YapperShare(card: maya.card), trust: .addedViaLink, you: nil) else { return XCTFail() }
        let newer = try YapperCard(root: maya.root, name: "Maya Rao", revision: 5)
        guard case .updated(let seen) = try book.take(YapperShare(card: newer), trust: .scannedInPerson, you: nil) else { return XCTFail() }
        XCTAssertEqual(seen.trust, .scannedInPerson)
        XCTAssertEqual(seen.name, "Maya Rao")
        // An old card in some chat changes nothing back.
        guard case .unchanged(let same) = try book.take(YapperShare(card: maya.card), trust: .addedViaLink, you: nil) else { return XCTFail() }
        XCTAssertEqual(same.name, "Maya Rao")
        try book.setVerified(true, seen.id)
        _ = try book.take(YapperShare(card: newer), trust: .addedViaLink, you: nil)
        XCTAssertEqual(book.contacts.map(\.trust), [.verifiedInPerson])
        try book.setVerified(false, seen.id)
        XCTAssertEqual(book.contacts.map(\.trust), [.addedViaLink])
        XCTAssertEqual(YapperTrust.allCases.map(\.label), ["Added via Link", "Scanned in Person", "Verified in Person ✓"])
    }

    func testAnotherKeyIsAnotherPersonUnlessTheOldOneSigned() throws {
        var book = YapperBook()
        let maya = try person("Maya"), imposter = try person("Maya"), new = try person("Maya", root: YapperRoot())
        let first = try book.take(YapperShare(card: maya.card), trust: .scannedInPerson, you: nil).contact
        try book.setVerified(true, first.id)
        let team = try book.saveTeam(name: "Climbing", members: [first.id, "nobody"])
        XCTAssertEqual(team.members, [first.id])

        // The same name with another key joins nobody, and says so.
        guard case .added(let other, 1) = try book.take(YapperShare(card: imposter.card), trust: .addedViaLink, you: nil) else { return XCTFail() }
        XCTAssertEqual(book.contact(first.id)?.trust, .verifiedInPerson)
        XCTAssertEqual(book.contacts.count, 2)
        book.remove(other.id)

        let share = YapperShare(card: new.card, moves: [try YapperMovedToCert(from: maya.root, to: new.root)])
        guard case .moved(let moved) = try book.preview(share, trust: .addedViaLink, you: nil) else { return XCTFail() }
        XCTAssertEqual(book.contacts.map(\.id), [first.id], "a preview changes nothing")
        _ = try book.take(share, trust: .addedViaLink, you: nil)
        XCTAssertEqual(book.contacts.map(\.id), [moved.id])
        XCTAssertEqual(moved.trust, .verifiedInPerson)
        XCTAssertEqual(book.teams[0].members, [moved.id])
        XCTAssertEqual(book.contact(first.id)?.id, moved.id, "what was linked to the old one is still found")

        // Whoever has the old key now is not taken for her.
        XCTAssertThrowsError(try book.take(YapperShare(card: maya.card), trust: .scannedInPerson, you: nil)) {
            XCTAssertEqual($0 as? YapperBook.Failure, .movedOn)
        }
        // She restored the old one, and the new one signed for that.
        let back = YapperShare(card: maya.card, moves: [try YapperMovedToCert(from: new.root, to: maya.root)])
        guard case .moved(let again) = try book.take(back, trust: .addedViaLink, you: nil) else { return XCTFail() }
        XCTAssertEqual(again.id, first.id)
        XCTAssertEqual(book.contacts.map(\.id), [first.id])
        XCTAssertFalse(again.formerKeys.contains(maya.card.identityKey))
    }

    func testOnesOwnCardAndACardWithAnotherDiscoveryKeyAreRefused() throws {
        var book = YapperBook()
        let me = try person("Me")
        XCTAssertThrowsError(try book.take(YapperShare(card: me.card), trust: .scannedInPerson, you: me.card.identityKey)) {
            XCTAssertEqual($0 as? YapperBook.Failure, .yourself)
        }
        // Signed by the right key, over a discovery key that did not come from the same seed.
        let maya = try person("Maya"), key = try maya.root.identityKey()
        _ = try book.take(YapperShare(card: maya.card), trust: .scannedInPerson, you: nil)
        var body = Data(maya.card.data.dropLast(64))
        body.replaceSubrange(33..<65, with: try YapperRoot().discoveryPublicKey())
        body.replaceSubrange(65..<69, with: Data([0, 0, 0, 9]))
        let odd = try YapperCard(data: body + YapperID.sign(body, with: key, for: "card"))
        XCTAssertThrowsError(try book.take(YapperShare(card: odd), trust: .scannedInPerson, you: nil)) {
            XCTAssertEqual($0 as? YapperBook.Failure, .keyChanged)
        }
        XCTAssertEqual(book.contacts.map(\.card), [maya.card])
    }

    func testTwoBooksOfOnePersonBecomeTheSameInEitherOrder() throws {
        func at(_ seconds: Double) -> Date { clock.addingTimeInterval(seconds) }
        let me = try person("Me"), maya = try person("Maya"), ben = try person("Ben"), gone = try person("Gone")
        var phone = YapperBook(), mac = YapperBook()
        _ = try phone.take(YapperShare(card: maya.card), trust: .scannedInPerson, you: nil, now: at(0))
        _ = try phone.take(YapperShare(card: gone.card), trust: .addedViaLink, you: nil, now: at(0))
        _ = try mac.take(YapperShare(card: gone.card), trust: .addedViaLink, you: nil, now: at(1))
        phone.remove(gone.card.yapperID, now: at(5))
        _ = try mac.take(YapperShare(card: YapperCard(root: maya.root, name: "Maya Rao", revision: 3)), trust: .addedViaLink, you: nil, now: at(2))
        _ = try mac.take(YapperShare(card: ben.card), trust: .addedViaLink, you: nil, now: at(2))
        // This Mac had the iPhone's owner as a contact, from before they were the same.
        _ = try mac.take(YapperShare(card: me.card), trust: .addedViaLink, you: nil, now: at(2))
        let team = try mac.saveTeam(name: "All", members: mac.contacts.map(\.id), now: at(3))
        var one = phone, other = mac
        one.merge(mac, you: me.card.identityKey)
        other.merge(phone, you: me.card.identityKey)
        XCTAssertEqual(one, other)
        XCTAssertEqual(one.sorted.map(\.name), ["Ben", "Maya Rao"])
        XCTAssertEqual(one.members(of: try XCTUnwrap(one.teams.first)).map(\.name), ["Ben", "Maya Rao"])
        var twice = one
        twice.merge(other, you: me.card.identityKey)
        XCTAssertEqual(twice, one)
        one.removeTeam(team.id, now: at(9))
        one.merge(other, you: nil)
        XCTAssertEqual(one.teams, [])
    }

    func testAMoveThatOneDeviceHeardOfIsNotUndoneByTheOther() throws {
        let old = try person("Maya"), new = try person("Maya")
        var phone = YapperBook(), mac = YapperBook()
        for index in 0..<2 {
            let share = YapperShare(card: old.card)
            if index == 0 { _ = try phone.take(share, trust: .scannedInPerson, you: nil, now: clock) } else { _ = try mac.take(share, trust: .addedViaLink, you: nil, now: clock) }
        }
        _ = try mac.saveTeam(name: "T", members: [old.card.yapperID], now: clock)
        _ = try phone.take(
            YapperShare(card: new.card, moves: [YapperMovedToCert(from: old.root, to: new.root)]), trust: .addedViaLink, you: nil,
            now: clock.addingTimeInterval(1))
        mac.merge(phone, you: nil)
        XCTAssertEqual(mac.contacts.map(\.id), [new.card.yapperID])
        XCTAssertEqual(mac.teams[0].members, [new.card.yapperID])
    }

    // MARK: - The vault

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    private final class MemoryFile: YapperFileStoring, @unchecked Sendable {
        var data: Data?
        var fails = false
        var reads = 0
        var onRead: () -> Void = {}
        var onWritten: () -> Void = {}
        func read() throws -> Data? {
            reads += 1
            onRead()
            if fails { throw YapperVault.Failure.unreadable }
            return data
        }
        func write(_ data: Data) throws {
            if fails { throw YapperVault.Failure.notSaved }
            self.data = data
            onWritten()
        }
        func remove() throws { data = nil }
    }

    private final class Rig {
        let secrets = YapperMemorySecrets(), file = MemoryFile(), locked = Flag()
        let vault: YapperVault
        init(_ kind: YapperDeviceKind = .iPhone, now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) }) {
            let locked = locked
            vault = YapperVault(secrets: secrets, file: file, kind: kind, isLocked: { locked.isOn }, now: now)
        }
        /// The app was started again.
        func again(now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) }) -> YapperVault {
            let locked = locked
            return YapperVault(secrets: secrets, file: file, kind: .iPhone, isLocked: { locked.isOn }, now: now)
        }
    }

    func testAnIdentityIsMadeOnceAndKeptWithNothingReadableInTheFile() throws {
        let rig = Rig()
        XCTAssertFalse(rig.vault.isInUse)
        XCTAssertNil(try rig.vault.snapshot().card)
        XCTAssertThrowsError(try rig.vault.create(name: "  "))
        try rig.vault.create(name: "Raj Sharma", tagline: "Hello")
        XCTAssertThrowsError(try rig.vault.create(name: "Raj")) { XCTAssertEqual($0 as? YapperVault.Failure, .alreadyThere) }
        XCTAssertTrue(rig.vault.isInUse)
        let shown = try rig.again().snapshot(), card = try XCTUnwrap(shown.card)
        XCTAssertEqual(card.name, "Raj Sharma")
        XCTAssertNoThrow(try XCTUnwrap(shown.certificate).verify(identityKey: card.identityKey, now: clock))
        let file = try XCTUnwrap(rig.file.data)
        for secret in [Data("Raj".utf8), card.identityKey, card.data, Data("contacts".utf8)] { XCTAssertNil(file.range(of: secret)) }
        let accounts = try rig.secrets.accounts()
        XCTAssertEqual(accounts, ["book", "device", "root.\(card.yapperID)"])
        for account in accounts { XCTAssertNil(file.range(of: try XCTUnwrap(rig.secrets.secret(account)))) }
    }

    func testAnEditIsANewerCardOfTheSameKeys() throws {
        let rig = Rig()
        try rig.vault.create(name: "Raj")
        let first = try XCTUnwrap(rig.vault.snapshot().card)
        try rig.vault.edit(name: "Raj", tagline: "", color: 0, monogram: first.monogram)
        XCTAssertEqual(try rig.vault.snapshot().card, first, "nothing was changed")
        try rig.vault.edit(name: "Raj S", tagline: "Hi", color: 4, monogram: "R")
        let second = try XCTUnwrap(rig.vault.snapshot().card)
        XCTAssertEqual(second.identityKey, first.identityKey)
        XCTAssertGreaterThan(second.revision, first.revision)
    }

    func testLockedNothingIsReadAndNothingIsChanged() throws {
        let rig = Rig()
        try rig.vault.create(name: "Raj")
        let share = YapperShare(card: try person("Maya").card), before = rig.file.data
        rig.vault.releaseMemory()
        rig.locked.isOn = true
        rig.file.reads = 0
        let kit = Data(count: 200)
        let calls: [(String, () throws -> Void)] = [
            ("snapshot", { _ = try rig.vault.snapshot() }), ("create", { try rig.vault.create(name: "A") }),
            ("edit", { try rig.vault.edit(name: "A", tagline: "", color: 0, monogram: "A") }),
            ("take", { try rig.vault.take(share, trust: .scannedInPerson) }), ("preview", { _ = try rig.vault.preview(share, trust: .addedViaLink) }),
            ("book", { try rig.vault.changeBook { $0.remove("x") } }), ("visibility", { try rig.vault.setVisibility(.everyone) }),
            ("kit", { _ = try rig.vault.recoveryKit(passphrase: "a long passphrase") }),
            ("restore", { try rig.vault.restore(kit: kit, passphrase: "a long passphrase") }), ("bundle", { _ = try rig.vault.bundle() }),
            ("erase", { try rig.vault.erase() }),
        ]
        for (name, call) in calls { XCTAssertThrowsError(try call(), name) { XCTAssertEqual($0 as? YapperVault.Failure, .locked, name) } }
        XCTAssertEqual(rig.file.reads, 0)
        XCTAssertEqual(rig.file.data, before)
        rig.locked.isOn = false
        XCTAssertEqual(try rig.vault.snapshot().book.contacts, [])
    }

    func testALockThatComesOnHalfwayWritesNothing() throws {
        let rig = Rig()
        try rig.vault.create(name: "Raj")
        rig.vault.releaseMemory()
        let before = rig.file.data
        rig.file.onRead = { rig.locked.isOn = true }
        XCTAssertThrowsError(try rig.vault.take(YapperShare(card: person("Maya").card), trust: .scannedInPerson)) {
            XCTAssertEqual($0 as? YapperVault.Failure, .locked)
        }
        XCTAssertEqual(rig.file.data, before)
        rig.locked.isOn = false
        rig.vault.releaseMemory()
        XCTAssertThrowsError(try rig.vault.snapshot()) { XCTAssertEqual($0 as? YapperVault.Failure, .locked) }
    }

    /// A Keychain during whose reading the lock comes on.
    private struct SlowSecrets: YapperSecretStoring {
        let inner: YapperMemorySecrets
        let onRead: @Sendable () -> Void
        func secret(_ account: String) throws -> Data? { defer { onRead() }; return try inner.secret(account) }
        func save(_ secret: Data, _ account: String) throws { try inner.save(secret, account) }
        func remove(_ account: String) throws { try inner.remove(account) }
        func accounts() throws -> [String] { defer { onRead() }; return try inner.accounts() }
    }

    func testALockThatComesOnHalfwayKeepsNoKeyAndRemovesNone() throws {
        let kept = YapperMemorySecrets(), file = MemoryFile(), locked = Flag()
        let slow = YapperVault(
            secrets: SlowSecrets(inner: kept) { locked.isOn = true }, file: file, kind: .iPhone, isLocked: { locked.isOn })
        XCTAssertThrowsError(try slow.create(name: "Raj")) { XCTAssertEqual($0 as? YapperVault.Failure, .locked) }
        XCTAssertEqual(try kept.accounts(), [])
        locked.isOn = false
        // Here the first key that is looked for is that of the file.
        XCTAssertThrowsError(try slow.setVisibility(.ghost)) { XCTAssertEqual($0 as? YapperVault.Failure, .locked) }
        XCTAssertEqual(try kept.accounts(), [])
        XCTAssertNil(file.data)

        let old = Rig(), rig = Rig()
        try old.vault.create(name: "Raj")
        let kit = try old.vault.recoveryKit(passphrase: "a long passphrase")
        try rig.vault.create(name: "New phone")
        rig.file.onWritten = { rig.locked.isOn = true }
        XCTAssertThrowsError(try rig.vault.restore(kit: kit, passphrase: "a long passphrase")) {
            XCTAssertEqual($0 as? YapperVault.Failure, .locked)
        }
        func roots() throws -> Int { try rig.secrets.accounts().filter { $0.hasPrefix("root.") }.count }
        XCTAssertEqual(try roots(), 2, "nothing is removed with the lock on")
        rig.file.onWritten = {}
        rig.locked.isOn = false
        try rig.vault.restore(kit: kit, passphrase: "a long passphrase")
        XCTAssertEqual(try roots(), 1)
        XCTAssertEqual(try rig.vault.snapshot().card?.name, "Raj")
    }

    func testAFileOrKeychainThatCannotBeReadIsNeverStartedOver() throws {
        let rig = Rig()
        try rig.vault.create(name: "Raj")
        let kept = rig.file.data
        // The Keychain does not answer, as before the first unlock.
        rig.secrets.fail(with: YapperKeychain.Failure(status: -25308))
        for vault in [rig.again()] {
            XCTAssertThrowsError(try vault.snapshot()) { XCTAssertEqual($0 as? YapperVault.Failure, .unreadable) }
            XCTAssertThrowsError(try vault.create(name: "Other"))
        }
        rig.secrets.fail(with: nil)
        rig.file.data = Data(kept!.dropLast()) + [kept!.last! ^ 1]
        XCTAssertThrowsError(try rig.again().create(name: "Other")) { XCTAssertEqual($0 as? YapperVault.Failure, .unreadable) }
        XCTAssertNotNil(rig.file.data)
        rig.file.fails = true
        XCTAssertThrowsError(try rig.again().snapshot())
        XCTAssertTrue(rig.again().isInUse, "when it cannot be told there is something to hide")
        rig.file.fails = false
        rig.file.data = kept
        XCTAssertEqual(try rig.again().snapshot().card?.name, "Raj")
    }

    func testTheKeychainOutlivingTheAppIsTheSamePerson() throws {
        let rig = Rig()
        try rig.vault.create(name: "Raj")
        let id = try rig.vault.snapshot().card?.yapperID
        rig.file.data = nil
        let new = rig.again()
        XCTAssertTrue(try new.snapshot().hasForgottenIdentity)
        try new.create(name: "Raj again")
        XCTAssertEqual(try new.snapshot().card?.yapperID, id)
        try new.erase()
        XCTAssertEqual(try rig.secrets.accounts(), ["erased"], "that it was done on purpose, and nothing else")
        XCTAssertNil(rig.file.data)
        XCTAssertFalse(try rig.again().snapshot().hasForgottenIdentity)
    }

    func testTheCertificateIsRenewedBeforeItEndsWithTheSameKeys() throws {
        let rig = Rig()
        try rig.vault.create(name: "Raj")
        let first = try XCTUnwrap(rig.vault.snapshot().certificate)
        let later = Date(timeIntervalSince1970: Golden.at + 320 * 86_400)
        let second = try XCTUnwrap(rig.again(now: { later }).snapshot().certificate)
        XCTAssertGreaterThan(second.expiresAt, first.expiresAt)
        XCTAssertEqual(second.signPublicKey, first.signPublicKey)
        XCTAssertEqual(second.deviceID, first.deviceID)
    }

    func testRestoringAKitIsTheSamePersonAndTheOneBeforeSignsForIt() throws {
        let old = Rig(), new = Rig()
        try old.vault.create(name: "Raj")
        let kit = try old.vault.recoveryKit(passphrase: "a long passphrase")
        let maya = try person("Maya")
        var hers = YapperBook()
        // A new iPhone, with an ID of its own by the time the kit was found.
        try new.vault.create(name: "Raj, new phone")
        try new.vault.take(YapperShare(card: maya.card), trust: .scannedInPerson)
        _ = try hers.take(XCTUnwrap(new.vault.snapshot().share), trust: .scannedInPerson, you: nil)
        XCTAssertThrowsError(try new.vault.restore(kit: kit, passphrase: "not that passphrase"))
        XCTAssertEqual(try new.vault.snapshot().card?.name, "Raj, new phone")
        try new.vault.restore(kit: kit, passphrase: "a long passphrase")
        let now = try new.vault.snapshot()
        XCTAssertEqual(now.card?.yapperID, try old.vault.snapshot().card?.yapperID)
        XCTAssertEqual(now.book.contacts.map(\.name), ["Maya"])
        XCTAssertEqual(try new.secrets.accounts().filter { $0.hasPrefix("root.") }.count, 1)
        XCTAssertNoThrow(try XCTUnwrap(now.certificate).verify(identityKey: XCTUnwrap(now.card).identityKey, now: clock))
        guard case .moved = try hers.take(XCTUnwrap(now.share), trust: .addedViaLink, you: nil) else { return XCTFail() }
        XCTAssertEqual(hers.contacts.map(\.name), ["Raj"])
    }

    // MARK: - Links while locked

    func testALinkOpenedWhileLockedWaitsAndChangesNothing() throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault)
        try rig.vault.create(name: "Raj")
        rig.vault.releaseMemory()
        let before = rig.file.data, maya = YapperShare(card: try person("Maya").card)
        rig.locked.isOn = true
        rig.file.reads = 0
        XCTAssertTrue(model.isLocked, "until the app has said otherwise")
        XCTAssertTrue(model.open(maya.link))
        XCTAssertTrue(model.isHolding)
        XCTAssertNil(model.question)
        XCTAssertNil(model.problem)
        XCTAssertEqual(rig.file.reads, 0)
        XCTAssertEqual(rig.file.data, before)
        // The page says unlocked, and what is saved says locked: what is saved counts.
        model.setLocked(false)
        XCTAssertTrue(model.isLocked)
        XCTAssertEqual(rig.file.data, before)

        rig.locked.isOn = false
        model.setLocked(false)
        XCTAssertFalse(model.isHolding)
        XCTAssertEqual(model.question?.card.name, "Maya")
        XCTAssertEqual(rig.file.data, before, "somebody new is asked about")
        model.answer(true)
        XCTAssertEqual(model.snapshot.book.contacts.map(\.trust), [.addedViaLink])
        XCTAssertNotNil(model.notice)

        // Locked again with a question open: nothing is left on the page, and the answer waits.
        model.open(YapperShare(card: try person("Ben").card).webLink)
        XCTAssertNotNil(model.question)
        rig.locked.isOn = true
        model.setLocked(true)
        XCTAssertNil(model.question)
        XCTAssertEqual(model.snapshot, YapperSnapshot())
        model.answer(true)
        rig.locked.isOn = false
        XCTAssertEqual(try rig.vault.snapshot().book.contacts.count, 1)
    }

    func testACardThatIsHeldEmptiesThePage() throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault)
        model.setLocked(false)
        XCTAssertNotNil(model.attempt { try $0.create(name: "Raj") })
        model.notice = "Something"
        XCTAssertNotNil(model.snapshot.card)
        var changes = 0
        model.onChanged = { changes += 1 }
        // The lock is on, and the page has not been told.
        rig.locked.isOn = true
        XCTAssertTrue(model.open(YapperShare(card: try person("Maya").card).link))
        XCTAssertTrue(model.isHolding)
        XCTAssertTrue(model.isLocked)
        XCTAssertEqual(model.snapshot, YapperSnapshot())
        XCTAssertNil(model.question)
        XCTAssertNil(model.notice)
        XCTAssertEqual(changes, 1, "whoever shows this person has to know")
        rig.locked.isOn = false
        model.setLocked(false)
        XCTAssertEqual(model.question?.card.name, "Maya")
        XCTAssertEqual(model.snapshot.card?.name, "Raj")

        // The same when the answer comes after the lock.
        rig.locked.isOn = true
        model.answer(true)
        XCTAssertTrue(model.isLocked)
        XCTAssertTrue(model.isHolding)
        XCTAssertNil(model.snapshot.card)
    }

    @MainActor
    func testWhatTakesAMomentEndsWithWhoeverWaitsForIt() async throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault)
        model.setLocked(false)
        let started = expectation(description: "started"), ended = expectation(description: "ended")
        let task = Task { @MainActor in
            await model.attemptSlowly { _ in
                started.fulfill()
                defer { ended.fulfill() }
                try await Task.sleep(for: .seconds(60))
            }
        }
        await fulfillment(of: [started], timeout: 10)
        task.cancel()
        await fulfillment(of: [ended], timeout: 10)
        let done: Void? = await task.value
        XCTAssertNil(done)
        XCTAssertNil(model.problem)
    }

    /// The safety code that was compared is that of the key on the screen.
    func testOnlyTheKeyThatWasComparedIsVerified() throws {
        let old = try person("Maya"), new = try person("Maya", revision: 2)
        var book = YapperBook()
        _ = try book.take(YapperShare(card: old.card), trust: .addedViaLink, you: nil)
        let moved = YapperShare(card: new.card, moves: [try YapperMovedToCert(from: old.root, to: new.root, now: clock)])
        guard case .moved = try book.take(moved, trust: .addedViaLink, you: nil) else { return XCTFail() }
        XCTAssertThrowsError(try book.setVerified(true, old.card.yapperID)) { XCTAssertEqual($0 as? YapperBook.Failure, .unknown) }
        // A page that was opened with the old one finds them, and has the one to verify.
        let contact = try XCTUnwrap(book.contact(old.card.yapperID))
        XCTAssertEqual(contact.trust, .addedViaLink)
        try book.setVerified(true, contact.id)
        XCTAssertEqual(book.contacts.map(\.trust), [.verifiedInPerson])
    }

    func testAnAnswerAndAScan() throws {
        let rig = Rig(), model = YapperModel(vault: rig.vault)
        model.setLocked(false)
        XCTAssertNotNil(model.attempt { try $0.create(name: "Raj") })
        model.open(YapperShare(card: try person("Ben").card).link)
        model.answer(false)
        XCTAssertEqual(model.snapshot.book.contacts, [])
        XCTAssertNil(model.scanned("https://example.org"))
        XCTAssertNil(model.problem)
        let maya = try XCTUnwrap(model.scanned(YapperShare(card: try person("Maya").card).link.absoluteString))
        XCTAssertEqual(maya.trust, .scannedInPerson)
        XCTAssertNil(model.scanned(try XCTUnwrap(model.snapshot.share).link.absoluteString))
        XCTAssertEqual(model.problem, "That’s your own card.")
        XCTAssertFalse(model.open(try XCTUnwrap(URL(string: "yap://settings/keyboard"))))
        XCTAssertTrue(model.open(try XCTUnwrap(URL(string: "yap://id/nonsense"))))
        XCTAssertNotNil(model.problem)
        rig.locked.isOn = true
        XCTAssertNil(model.scanned(YapperShare(card: try person("Late").card).link.absoluteString), "the saved lock counts")
        XCTAssertTrue(model.isLocked)
    }

    // MARK: - Handoff

    private final class Pair {
        let phone = Rig(.iPhone), mac = Rig(.mac)
        let tokens = YapInMemoryTokenStore(), macKey = YapperHandoff.PrivateKey()
        var paired = YapPairedMac(macName: "Studio", token: "secret", lastHost: "10.0.0.2")
        init() { paired.noteSealedPairing(key: macKey.publicKey.rawRepresentation) }
    }

    /// The Mac's side with a yes to everything, in as few lines as it takes: the real one is tested
    /// where it is.
    private struct Wire: YapSyncTransport {
        let answer: @Sendable (YapHTTPRequest) async throws -> YapHTTPResponse
        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            try await answer(request)
        }
    }

    private func client(_ pair: Pair, tampering: Bool = false) -> YapperHandoffClient {
        let phoneKey = YapSyncIdentity.key(in: pair.tokens).publicKey.rawRepresentation, macKey = pair.macKey, mac = pair.mac
        let locked = pair.phone.locked
        return YapperHandoffClient(
            transport: Wire { request in
                XCTAssertEqual(request.path, "/v1/sync/yapper-id")
                let asked = try JSONDecoder().decode(YapperHandoff.Request.self, from: request.body)
                if asked.operation == .status {
                    return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapperHandoff.Answer(card: mac.vault.snapshot().card)))
                }
                if let envelope = asked.envelope {
                    let bundle = try YapperHandoff.open(envelope, .toMac, with: macKey, from: phoneKey, nonce: asked.nonce)
                    if asked.operation == .merge { try mac.vault.merge(bundle) } else { try mac.vault.adopt(bundle) }
                }
                let nonce = tampering ? YapperID.randomBytes(16) : asked.nonce
                let envelope = try YapperHandoff.seal(mac.vault.bundle(), .toPhone, from: macKey, to: phoneKey, nonce: nonce)
                return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapperHandoff.Answer(envelope: envelope)))
            },
            versions: YapMacVersionCheck(gate: .lenient), vault: pair.phone.vault, tokens: pair.tokens, isPrivacyLocked: { locked.isOn })
    }

    func testTheIPhoneAndTheMacBecomeOnePersonWithBothTheirContacts() async throws {
        let pair = Pair(), client = client(pair)
        try pair.phone.vault.create(name: "Raj")
        try pair.phone.vault.take(YapperShare(card: person("Maya").card), trust: .scannedInPerson)
        try pair.mac.vault.create(name: "Raj on Mac")
        try pair.mac.vault.take(YapperShare(card: person("Ben").card), trust: .addedViaLink)
        let old = try XCTUnwrap(pair.mac.vault.snapshot().card)
        let known = try await client.status(of: pair.paired)
        XCTAssertEqual(known, old)

        try await client.send(client.begin(with: pair.paired))
        let phone = try pair.phone.vault.snapshot(), mac = try pair.mac.vault.snapshot()
        XCTAssertEqual(phone.card, mac.card)
        XCTAssertEqual(phone.card?.name, "Raj")
        XCTAssertEqual(phone.book, mac.book)
        XCTAssertEqual(phone.book.sorted.map(\.name), ["Ben", "Maya"])
        // Both can show those who knew the Mac's old ID where it went.
        XCTAssertEqual(phone.share?.formerKeys, [old.identityKey])
        XCTAssertEqual(mac.share?.formerKeys, [old.identityKey])
        // One identity, and a key of its own for each device.
        let one = try XCTUnwrap(phone.certificate), other = try XCTUnwrap(mac.certificate)
        XCTAssertEqual([one.kind, other.kind], [.iPhone, .mac])
        XCTAssertNotEqual(one.signPublicKey, other.signPublicKey)
        XCTAssertNoThrow(try other.verify(identityKey: XCTUnwrap(phone.card).identityKey, now: clock))
    }

    func testTheIPhoneTakesTheMacsOnlyWhenItAccepts() async throws {
        let pair = Pair(), client = client(pair)
        try pair.mac.vault.create(name: "Raj on Mac")
        try pair.phone.vault.create(name: "Raj")
        let mine = try pair.phone.vault.snapshot().card
        let received = try await client.fetch(client.begin(with: pair.paired))
        XCTAssertEqual(received.card.name, "Raj on Mac")
        XCTAssertEqual(try pair.phone.vault.snapshot().card, mine)
        XCTAssertFalse("\(received)".contains("seed"))
        try client.accept(received)
        try await client.merge(with: pair.paired)
        XCTAssertEqual(try pair.phone.vault.snapshot().card?.name, "Raj on Mac")
        XCTAssertEqual(try pair.mac.vault.snapshot().share?.formerKeys, [try XCTUnwrap(mine).identityKey])
    }

    func testAnAnswerForAnotherRequestOrAnUnprovenPairingIsRefused() async throws {
        let pair = Pair()
        try pair.phone.vault.create(name: "Raj")
        try pair.mac.vault.create(name: "Mac")
        do {
            _ = try await client(pair, tampering: true).fetch(client(pair).begin(with: pair.paired))
            XCTFail("an answer to another request")
        } catch { XCTAssertEqual(error as? YapperHandoffClient.Failure, .notAuthentic) }
        let legacy = YapPairedMac(macName: "Old", token: "secret", lastHost: "10.0.0.3")
        XCTAssertFalse(YapperHandoffClient.canHandOff(to: legacy))
        XCTAssertThrowsError(try client(pair).begin(with: legacy)) { XCTAssertEqual($0 as? YapperHandoffClient.Failure, .needsNewPairing) }
        pair.phone.locked.isOn = true
        do {
            _ = try await client(pair).status(of: pair.paired)
            XCTFail("locked")
        } catch { XCTAssertEqual(error as? YapperVault.Failure, .locked) }
    }

    func testAnEnvelopeOpensOnlyForItsTwoDevicesDirectionAndRequest() throws {
        let phone = YapperHandoff.PrivateKey(), mac = YapperHandoff.PrivateKey(), other = YapperHandoff.PrivateKey()
        func pub(_ key: YapperHandoff.PrivateKey) -> Data { key.publicKey.rawRepresentation }
        let me = try person("Raj"), nonce = YapperID.randomBytes(16)
        let bundle = YapperBundle(seed: me.root.seedBytes, card: me.card, moves: [], book: YapperBook())
        let sealed = try YapperHandoff.seal(bundle, .toMac, from: phone, to: pub(mac), nonce: nonce)
        XCTAssertNil(sealed.ciphertext.range(of: Data(me.root.seedBytes.base64EncodedString().utf8)))
        XCTAssertEqual(try YapperHandoff.open(sealed, .toMac, with: mac, from: pub(phone), nonce: nonce).card, me.card)
        XCTAssertThrowsError(try YapperHandoff.open(sealed, .toMac, with: other, from: pub(phone), nonce: nonce))
        XCTAssertThrowsError(try YapperHandoff.open(sealed, .toMac, with: mac, from: pub(other), nonce: nonce))
        XCTAssertThrowsError(try YapperHandoff.open(sealed, .toPhone, with: mac, from: pub(phone), nonce: nonce))
        XCTAssertThrowsError(try YapperHandoff.open(sealed, .toMac, with: mac, from: pub(phone), nonce: YapperID.randomBytes(16)))
        // A seed that is not that of the card.
        let wrong = YapperBundle(seed: YapperRoot().seedBytes, card: me.card, moves: [], book: YapperBook())
        let odd = try YapperHandoff.seal(wrong, .toMac, from: phone, to: pub(mac), nonce: nonce)
        XCTAssertThrowsError(try YapperHandoff.open(odd, .toMac, with: mac, from: pub(phone), nonce: nonce))
        let stranger = try person("X")
        let vault = Rig().vault
        try vault.create(name: "Me")
        XCTAssertThrowsError(try vault.merge(YapperBundle(seed: stranger.root.seedBytes, card: stranger.card, moves: [], book: YapperBook())))
    }

    // MARK: - In step, with nobody asked

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [YapperHandoff.Request] = []
        var onRequest: @Sendable (YapperHandoff.Operation) -> Void = { _ in }
        var requests: [YapperHandoff.Request] { lock.withLock { kept } }
        var operations: [YapperHandoff.Operation] { requests.map(\.operation) }
        /// Whether a seed left the iPhone or was asked for.
        var movedAnything: Bool { requests.contains { $0.operation != .status || $0.envelope != nil } }
        func note(_ request: YapperHandoff.Request) {
            lock.withLock { kept.append(request) }
            onRequest(request.operation)
        }
    }

    /// The Mac as `YapperHandoffEngine` answers, which is tested where it is.
    /// - Parameter isOld: one from before this. It cannot read `auto`, and says nothing of how it stands.
    private func automatic(_ pair: Pair, _ heard: Heard, isOld: Bool = false) -> YapperHandoffClient {
        let phoneKey = YapSyncIdentity.key(in: pair.tokens).publicKey.rawRepresentation, macKey = pair.macKey, mac = pair.mac
        let locked = pair.phone.locked
        @Sendable func refusal(_ status: Int, _ code: String) -> YapHTTPResponse {
            YapHTTPResponse(status: status, body: Data(#"{"error":"","code":"\#(code)"}"#.utf8))
        }
        return YapperHandoffClient(
            transport: Wire { request in
                let asked = try JSONDecoder().decode(YapperHandoff.Request.self, from: request.body)
                heard.note(asked)
                do {
                    if asked.operation == .status {
                        let standing = try mac.vault.standing()
                        return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapperHandoff.Answer(
                            card: standing.card, standing: isOld ? nil : .init(
                                digest: standing.digest, wasErased: standing.wasErased, forgottenID: standing.forgottenID))))
                    }
                    if isOld, asked.operation == .automatic { return refusal(400, "invalid") }
                    if let envelope = asked.envelope {
                        let bundle = try YapperHandoff.open(envelope, .toMac, with: macKey, from: phoneKey, nonce: asked.nonce)
                        if asked.operation == .merge { try mac.vault.merge(bundle) } else { try mac.vault.adoptIfNobody(bundle) }
                    }
                    let envelope = try YapperHandoff.seal(mac.vault.bundle(), .toPhone, from: macKey, to: phoneKey, nonce: asked.nonce)
                    return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapperHandoff.Answer(envelope: envelope)))
                } catch YapperVault.Failure.locked { return refusal(403, "privacy_locked") } catch YapperVault.Failure.erased {
                    return refusal(410, "not_allowed")
                } catch YapperVault.Failure.alreadyThere { return refusal(409, "not_allowed") }
            },
            versions: YapMacVersionCheck(gate: .lenient), vault: pair.phone.vault, tokens: pair.tokens, isPrivacyLocked: { locked.isOn })
    }

    private func assertOnePerson(_ pair: Pair, line: UInt = #line) throws {
        let phone = try pair.phone.vault.standing(), mac = try pair.mac.vault.standing()
        XCTAssertNotNil(phone.card, line: line)
        XCTAssertEqual(phone.card, mac.card, line: line)
        XCTAssertEqual(phone.digest, mac.digest, line: line)
    }

    func testAMacThatIsNobodyBecomesWhoTheIPhoneIs() async throws {
        let pair = Pair(), heard = Heard(), client = automatic(pair, heard)
        let nobody = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(nobody, .nobody)
        XCTAssertFalse(heard.movedAnything)

        try pair.phone.vault.create(name: "Raj")
        try pair.phone.vault.take(YapperShare(card: person("Maya").card), trust: .scannedInPerson)
        let step = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(step, .macJoined)
        try assertOnePerson(pair)
        let phone = try pair.phone.vault.snapshot(), mac = try pair.mac.vault.snapshot()
        XCTAssertEqual(mac.book.contacts.map(\.name), ["Maya"])
        // Each device has keys of its own.
        XCTAssertEqual([phone.certificate?.kind, mac.certificate?.kind], [.iPhone, .mac])
        XCTAssertNotEqual(phone.certificate?.signPublicKey, mac.certificate?.signPublicKey)
        XCTAssertEqual(mac.share?.formerKeys, [], "it was nobody before")

        // And then there is nothing to say, so no seed goes anywhere.
        let sent = heard.requests.count
        let again = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(again, .inStep)
        XCTAssertEqual(heard.requests.count, sent + 1)
        XCTAssertEqual(heard.operations.last, .status)
    }

    func testAnIPhoneThatIsNobodyBecomesWhoTheMacIs() async throws {
        let pair = Pair(), heard = Heard(), client = automatic(pair, heard)
        try pair.mac.vault.create(name: "Raj")
        try pair.mac.vault.take(YapperShare(card: person("Ben").card), trust: .addedViaLink)
        // Somebody may have contacts before they have an ID.
        try pair.phone.vault.take(YapperShare(card: person("Maya").card), trust: .scannedInPerson)
        let step = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(step, .phoneJoined)
        XCTAssertEqual(try pair.phone.vault.snapshot().book.sorted.map(\.name), ["Ben", "Maya"])
        let back = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(back, .merged)
        try assertOnePerson(pair)
        XCTAssertEqual(try pair.mac.vault.snapshot().book.contacts.count, 2)
        XCTAssertNotEqual(
            try pair.phone.vault.snapshot().certificate?.signPublicKey, try pair.mac.vault.snapshot().certificate?.signPublicKey)
    }

    func testEditsContactsAndTeamsGoBothWays() async throws {
        let pair = Pair(), client = automatic(pair, Heard())
        try pair.phone.vault.create(name: "Raj")
        _ = try await client.keepInStep(with: pair.paired)

        try pair.phone.vault.edit(name: "Raj S", tagline: "Hi", color: 4, monogram: "R")
        let maya = try pair.phone.vault.take(YapperShare(card: person("Maya").card), trust: .scannedInPerson).contact
        _ = try pair.mac.vault.take(YapperShare(card: person("Ben").card), trust: .addedViaLink)
        let first = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(first, .merged)
        try assertOnePerson(pair)
        XCTAssertEqual(try pair.mac.vault.snapshot().card?.tagline, "Hi")
        XCTAssertEqual(try pair.mac.vault.snapshot().book.sorted.map(\.name), ["Ben", "Maya"])

        let later = Date(timeIntervalSince1970: 1_800_000_100)
        _ = try pair.mac.vault.changeBook { try $0.saveTeam(name: "Band", members: [maya.id], now: later) }
        try pair.mac.vault.edit(name: "Raj from the Mac", tagline: "", color: 1, monogram: "R")
        let second = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(second, .merged)
        try assertOnePerson(pair)
        XCTAssertEqual(try pair.phone.vault.snapshot().card?.name, "Raj from the Mac")
        XCTAssertEqual(try pair.phone.vault.snapshot().book.teams.map(\.name), ["Band"])

        // Somebody who was taken out does not come back.
        try pair.phone.vault.changeBook { $0.remove(maya.id, now: later.addingTimeInterval(1)) }
        _ = try await client.keepInStep(with: pair.paired)
        try assertOnePerson(pair)
        XCTAssertEqual(try pair.mac.vault.snapshot().book.contacts.map(\.name), ["Ben"])
        let last = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(last, .inStep)
    }

    /// The clock of a card has minutes: two edits in one of them have the same revision.
    func testTwoEditsInTheSameMinuteEndAsOneCard() async throws {
        let pair = Pair(), client = automatic(pair, Heard())
        try pair.phone.vault.create(name: "Raj")
        _ = try await client.keepInStep(with: pair.paired)
        try pair.phone.vault.edit(name: "On the iPhone", tagline: "", color: 0, monogram: "R")
        try pair.mac.vault.edit(name: "On the Mac", tagline: "", color: 0, monogram: "R")
        XCTAssertEqual(try pair.phone.vault.snapshot().card?.revision, try pair.mac.vault.snapshot().card?.revision)
        _ = try await client.keepInStep(with: pair.paired)
        try assertOnePerson(pair)
        let after = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(after, .inStep)
    }

    func testTwoDifferentPeopleAreLeftAsTheyAre() async throws {
        let pair = Pair(), heard = Heard(), client = automatic(pair, heard)
        try pair.phone.vault.create(name: "Raj")
        try pair.mac.vault.create(name: "Raj on Mac")
        let before = (pair.phone.file.data, pair.mac.file.data), theirs = try XCTUnwrap(pair.mac.vault.snapshot().card)
        let step = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(step, .differs(theirs))
        XCTAssertFalse(heard.movedAnything, "no seed goes to somebody else")
        XCTAssertEqual(pair.phone.file.data, before.0)
        XCTAssertEqual(pair.mac.file.data, before.1)
        // The vault says no by itself as well, whoever asks it.
        XCTAssertThrowsError(try pair.mac.vault.adoptIfNobody(pair.phone.vault.bundle())) {
            XCTAssertEqual($0 as? YapperVault.Failure, .alreadyThere)
        }
    }

    /// An ID that is made here while the Mac's is on its way is the one that stays.
    func testAnIDMadeMeanwhileIsNotReplaced() async throws {
        let pair = Pair(), heard = Heard(), client = automatic(pair, heard)
        try pair.mac.vault.create(name: "Raj on Mac")
        let vault = pair.phone.vault
        heard.onRequest = { if $0 == .automatic { try? vault.create(name: "Made just now") } }
        do {
            _ = try await client.keepInStep(with: pair.paired)
            XCTFail("replaced")
        } catch { XCTAssertEqual(error as? YapperVault.Failure, .alreadyThere) }
        XCTAssertEqual(try vault.snapshot().card?.name, "Made just now")
    }

    func testAnIDThatWasDeletedDoesNotComeBackByItself() async throws {
        for erasedOnPhone in [true, false] {
            let pair = Pair(), heard = Heard(), client = automatic(pair, heard)
            try pair.phone.vault.create(name: "Raj")
            _ = try await client.keepInStep(with: pair.paired)
            let erased = erasedOnPhone ? pair.phone : pair.mac, seen = heard.requests.count
            try erased.vault.erase()
            XCTAssertEqual(try erased.secrets.accounts(), ["erased"], "the mark, and nothing of the ID")
            XCTAssertTrue(try erased.vault.snapshot().wasErased)
            XCTAssertFalse(try erased.vault.snapshot().hasForgottenIdentity)
            XCTAssertFalse(erased.vault.isInUse)
            let step = try await client.keepInStep(with: pair.paired)
            XCTAssertEqual(step, .declined)
            XCTAssertTrue(heard.requests.dropFirst(seen).allSatisfy { $0.operation == .status && $0.envelope == nil })
            XCTAssertNil(try erased.vault.snapshot().card)
            // Nor for a sender that does not look first, nor after Yap was started again.
            let kept = erasedOnPhone ? pair.mac : pair.phone
            XCTAssertThrowsError(try erased.again().adoptIfNobody(kept.vault.bundle())) {
                XCTAssertEqual($0 as? YapperVault.Failure, .erased)
            }
            // Until its owner wants it back.
            try erased.vault.takeBackErasure()
            let back = try await client.keepInStep(with: pair.paired)
            XCTAssertEqual(back, erasedOnPhone ? .phoneJoined : .macJoined)
            try assertOnePerson(pair)
        }
    }

    func testAnIDByHandEndsTheDeletion() throws {
        let source = Rig(), made = Rig(), handed = Rig(), restored = Rig()
        try source.vault.create(name: "Raj")
        for rig in [made, handed, restored] {
            try rig.vault.create(name: "Old")
            try rig.vault.erase()
        }
        try made.vault.create(name: "New")
        try handed.vault.adopt(source.vault.bundle())
        try restored.vault.restore(kit: source.vault.recoveryKit(passphrase: "a long passphrase"), passphrase: "a long passphrase")
        for rig in [made, handed, restored] {
            XCTAssertFalse(try rig.secrets.accounts().contains("erased"))
            XCTAssertFalse(try rig.vault.snapshot().wasErased)
        }
    }

    /// Yap was deleted and installed again: the seed is still in the Keychain.
    func testASeedFromAnEarlierInstallIsOnlyReplacedByItself() async throws {
        let pair = Pair(), heard = Heard(), client = automatic(pair, heard)
        try pair.phone.vault.create(name: "Raj")
        _ = try await client.keepInStep(with: pair.paired)
        pair.phone.file.data = nil
        pair.phone.vault.releaseMemory()
        XCTAssertTrue(try pair.phone.vault.snapshot().hasForgottenIdentity)
        let same = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(same, .phoneJoined, "the very same person")

        let other = Pair(), asked = Heard()
        try other.phone.vault.create(name: "Raj")
        try other.mac.vault.create(name: "Somebody else")
        other.phone.file.data = nil
        other.phone.vault.releaseMemory()
        let accounts = try other.phone.secrets.accounts()
        let step = try await automatic(other, asked).keepInStep(with: other.paired)
        XCTAssertEqual(step, .declined)
        XCTAssertFalse(asked.movedAnything)
        XCTAssertEqual(try other.phone.secrets.accounts(), accounts, "that seed is the only one there is")
    }

    func testLockedOnEitherSideNothingGoesOver() async throws {
        for (phoneHasIt, locksPhone) in [(true, true), (true, false), (false, true), (false, false)] {
            let pair = Pair(), heard = Heard(), client = automatic(pair, heard)
            try (phoneHasIt ? pair.phone : pair.mac).vault.create(name: "Raj")
            let empty = phoneHasIt ? pair.mac : pair.phone
            pair.phone.vault.releaseMemory()
            pair.mac.vault.releaseMemory()
            (locksPhone ? pair.phone : pair.mac).locked.isOn = true
            pair.phone.file.reads = 0
            do {
                _ = try await client.keepInStep(with: pair.paired)
                XCTFail("locked")
            } catch {
                if locksPhone { XCTAssertEqual(error as? YapperVault.Failure, .locked) } else {
                    XCTAssertEqual(error as? YapperHandoffClient.Failure, .macLocked)
                }
            }
            XCTAssertFalse(heard.movedAnything)
            if locksPhone {
                XCTAssertEqual(heard.requests.count, 0)
                XCTAssertEqual(pair.phone.file.reads, 0)
            }
            XCTAssertNil(empty.file.data)
            XCTAssertEqual(try empty.secrets.accounts(), [])
        }
        // It comes on while the Mac's ID is on its way.
        let pair = Pair(), heard = Heard(), locked = pair.phone.locked
        try pair.mac.vault.create(name: "Raj")
        heard.onRequest = { if $0 == .automatic { locked.isOn = true } }
        do {
            _ = try await automatic(pair, heard).keepInStep(with: pair.paired)
            XCTFail("locked meanwhile")
        } catch { XCTAssertEqual(error as? YapperVault.Failure, .locked) }
        XCTAssertNil(pair.phone.file.data)
        XCTAssertEqual(try pair.phone.secrets.accounts(), [])
    }

    func testAnOldPairingIsAskedNothing() async throws {
        let pair = Pair(), heard = Heard()
        try pair.phone.vault.create(name: "Raj")
        do {
            _ = try await automatic(pair, heard).keepInStep(with: YapPairedMac(macName: "Old", token: "secret", lastHost: "10.0.0.3"))
            XCTFail("in the clear")
        } catch { XCTAssertEqual(error as? YapperHandoffClient.Failure, .needsNewPairing) }
        XCTAssertEqual(heard.requests.count, 0)
    }

    /// One that cannot read `auto` is never sent it, and one that is the same person already is kept in step
    /// with what it does know.
    func testAMacFromBeforeThisIsStillKeptInStep() async throws {
        let pair = Pair(), heard = Heard(), client = automatic(pair, heard, isOld: true)
        try pair.phone.vault.create(name: "Raj")
        do {
            _ = try await client.keepInStep(with: pair.paired)
            XCTFail("it would have to ask somebody")
        } catch { XCTAssertEqual(error as? YapperHandoffClient.Failure, .macTooOld) }
        XCTAssertFalse(heard.movedAnything)
        try pair.mac.vault.adopt(pair.phone.vault.bundle())
        try pair.mac.vault.take(YapperShare(card: person("Ben").card), trust: .addedViaLink)
        let step = try await client.keepInStep(with: pair.paired)
        XCTAssertEqual(step, .merged)
        XCTAssertFalse(heard.operations.contains(.automatic))
        try assertOnePerson(pair)
    }

    func testWhatIsSaidIsReadByBothOldAndNew() throws {
        // As an older Yap wrote them.
        let nonce = Data(count: 16).base64EncodedString()
        let request = try JSONDecoder().decode(
            YapperHandoff.Request.self, from: Data(#"{"operation":"merge","nonce":"\#(nonce)"}"#.utf8))
        XCTAssertEqual(request.operation, .merge)
        XCTAssertNil(request.phone)
        XCTAssertNil(try JSONDecoder().decode(YapperHandoff.Answer.self, from: Data("{}".utf8)).standing)
        // And as an older one gets them: nothing new in what it knows.
        let old = String(decoding: try JSONEncoder().encode(YapperHandoff.Request(operation: .fetch, nonce: Data(count: 16))), as: UTF8.self)
        XCTAssertFalse(old.contains("phone"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(YapperHandoff.Answer()), as: UTF8.self).contains("standing"))
        XCTAssertEqual(YapperHandoff.Operation.automatic.rawValue, "auto")
    }

    @MainActor
    private func eventually(_ what: String, line: UInt = #line, _ isSo: () throws -> Bool) async rethrows {
        for _ in 0..<1_000 {
            if try isSo() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(what, line: line)
    }

    @MainActor
    func testThePageFollowsByItself() async throws {
        let pair = Pair(), heard = Heard(), busy = Flag(), model = YapperModel(vault: pair.phone.vault)
        try pair.mac.vault.create(name: "Raj")
        let sync = YapperAutoSync(model: model, client: automatic(pair, heard), delay: 0.01)
        sync.macs = { [pair.paired] }
        sync.isBusy = { busy.isOn }
        await sync.run()
        XCTAssertEqual(heard.requests.count, 0, "locked until the app has said otherwise")

        busy.isOn = true
        model.setLocked(false)
        await sync.run()
        XCTAssertEqual(heard.requests.count, 0, "nothing while somebody is dictating")
        busy.isOn = false

        // A page that is open shows it with nobody doing anything on it: the lock going off is enough.
        model.setLocked(true)
        model.setLocked(false)
        try await eventually("the Mac's ID") { model.snapshot.card?.name == "Raj" }
        await sync.run()
        XCTAssertEqual(sync.status, .idle)

        // An edit goes over by itself, and so does a card that was let in.
        XCTAssertNotNil(model.attempt { try $0.edit(name: "Raj S", tagline: "", color: 0, monogram: "R") })
        try await eventually("the edit") { try pair.mac.vault.snapshot().card?.name == "Raj S" }
        model.open(YapperShare(card: try person("Ben").card).link)
        model.answer(true)
        try await eventually("the contact") { try pair.mac.vault.snapshot().book.contacts.map(\.name) == ["Ben"] }

        // What changed on the Mac comes when its stamp is another one. The first only says where it stands.
        await sync.run()
        sync.note(stamps: [pair.paired.id: 7])
        try pair.mac.vault.edit(name: "From the Mac", tagline: "", color: 0, monogram: "R")
        sync.note(stamps: [pair.paired.id: 8])
        try await eventually("the Mac's edit") { model.snapshot.card?.name == "From the Mac" }

        pair.phone.locked.isOn = true
        model.setLocked(true)
        let asked = heard.requests.count
        sync.request(always: true)
        await sync.run()
        XCTAssertEqual(heard.requests.count, asked)
        XCTAssertNil(model.snapshot.card)
    }

    @MainActor
    func testADifferentIDIsShownAndGoesWithTheLock() async throws {
        let pair = Pair(), model = YapperModel(vault: pair.phone.vault)
        try pair.mac.vault.create(name: "Raj on Mac")
        try pair.phone.vault.create(name: "Raj")
        let theirs = try XCTUnwrap(pair.mac.vault.snapshot().card)
        let sync = YapperAutoSync(model: model, client: automatic(pair, Heard()), delay: 60)
        sync.macs = { [pair.paired] }
        sync.isBusy = { false }
        model.setLocked(false)
        await sync.run()
        XCTAssertEqual(sync.status, .differs(theirs, id: pair.paired.id, mac: "Studio"))
        XCTAssertEqual(try pair.phone.vault.snapshot().card?.name, "Raj")
        model.setLocked(true)
        XCTAssertEqual(sync.status, .idle, "in the same turn")
        // Nor with another Mac, or none.
        model.setLocked(false)
        sync.macs = { [] }
        await sync.run()
        XCTAssertEqual(sync.status, .idle)
    }

    /// Two Macs: what one of them has gets to the other by way of the iPhone, and one that is away keeps
    /// nobody waiting and is asked again once it is back.
    @MainActor
    func testEveryPairedMacIsKeptInStepAndOneThatWasAwayCatchesUp() async throws {
        let first = Pair(), second = Pair(), heard = Heard(), away = Flag(), model = YapperModel(vault: first.phone.vault)
        second.paired = {
            var mac = YapPairedMac(macName: "MacBook", token: "other", lastHost: "10.0.0.9")
            mac.noteSealedPairing(key: second.macKey.publicKey.rawRepresentation)
            return mac
        }()
        let phoneKey = YapSyncIdentity.key(in: first.tokens).publicKey.rawRepresentation
        let macs = ["10.0.0.2": (first.mac.vault, first.macKey), "10.0.0.9": (second.mac.vault, second.macKey)]
        struct Two: YapSyncTransport {
            let answer: @Sendable (YapHTTPRequest, String) throws -> YapHTTPResponse
            func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
                try answer(request, endpoint.name)
            }
        }
        let client = YapperHandoffClient(
            transport: Two { request, host in
                if host == "10.0.0.9", away.isOn { throw YapPeerSyncError.unreachable("") }
                let (vault, key) = macs[host]!, asked = try JSONDecoder().decode(YapperHandoff.Request.self, from: request.body)
                heard.note(asked)
                if asked.operation == .status {
                    let standing = try vault.standing()
                    return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapperHandoff.Answer(
                        card: standing.card, standing: .init(digest: standing.digest, wasErased: standing.wasErased))))
                }
                if let envelope = asked.envelope {
                    try vault.adoptIfNobody(YapperHandoff.open(envelope, .toMac, with: key, from: phoneKey, nonce: asked.nonce))
                }
                let back = try YapperHandoff.seal(vault.bundle(), .toPhone, from: key, to: phoneKey, nonce: asked.nonce)
                return YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapperHandoff.Answer(envelope: back)))
            },
            versions: YapMacVersionCheck(gate: .lenient), vault: first.phone.vault, tokens: first.tokens, isPrivacyLocked: { false })
        try first.mac.vault.create(name: "Raj")
        let sync = YapperAutoSync(model: model, client: client, delay: 0.01)
        sync.macs = { [first.paired, second.paired] }
        sync.isBusy = { false }
        model.setLocked(false)
        await sync.run()
        XCTAssertEqual(try second.mac.vault.standing().digest, try first.mac.vault.standing().digest)
        XCTAssertEqual(try second.mac.vault.snapshot().card?.name, "Raj")

        try second.mac.vault.take(YapperShare(card: person("Ben").card), trust: .addedViaLink)
        await sync.run()
        XCTAssertEqual(try first.mac.vault.snapshot().book.contacts.map(\.name), ["Ben"], "in the same go")

        away.isOn = true
        try first.mac.vault.edit(name: "Raj S", tagline: "", color: 0, monogram: "R")
        await sync.run()
        XCTAssertEqual(try second.mac.vault.snapshot().card?.name, "Raj")
        XCTAssertEqual(sync.status, .idle, "nothing is said of it")
        away.isOn = false
        sync.note(stamps: [second.paired.id: 1])
        try await eventually("back in reach") { try second.mac.vault.snapshot().card?.name == "Raj S" }
    }

    /// Macs by name, each of which can be made to answer as it likes.
    private final class Room: YapSyncTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: @Sendable (YapHTTPRequest) async throws -> YapHTTPResponse] = [:]
        private var counts: [String: Int] = [:]
        func answer(_ host: String, _ body: @escaping @Sendable (YapHTTPRequest) async throws -> YapHTTPResponse) {
            lock.withLock { answers[host] = body }
        }
        func asked(_ host: String) -> Int { lock.withLock { counts[host] ?? 0 } }
        func send(_ request: YapHTTPRequest, to endpoint: YapSyncEndpoint, timeout: TimeInterval) async throws -> YapHTTPResponse {
            let answer = lock.withLock {
                counts[endpoint.name, default: 0] += 1
                return answers[endpoint.name]
            }
            guard let answer else { throw YapPeerSyncError.unreachable("") }
            return try await answer(request)
        }
    }

    private func says(_ card: YapperCard?) -> @Sendable (YapHTTPRequest) async throws -> YapHTTPResponse {
        { _ in
            YapHTTPResponse(status: 200, body: try JSONEncoder().encode(YapperHandoff.Answer(
                card: card, standing: .init(digest: nil, wasErased: false))))
        }
    }

    private func mac(_ name: String, _ host: String) -> YapPairedMac {
        var mac = YapPairedMac(macName: name, token: name, lastHost: host)
        mac.noteSealedPairing(key: YapperHandoff.PrivateKey().publicKey.rawRepresentation)
        return mac
    }

    @MainActor
    private func autoSync(_ rig: Rig, _ room: Room, _ macs: [YapPairedMac], delay: TimeInterval = 0.01) -> (YapperAutoSync, YapperModel) {
        let model = YapperModel(vault: rig.vault), locked = rig.locked
        let sync = YapperAutoSync(model: model, client: YapperHandoffClient(
            transport: room, versions: YapMacVersionCheck(gate: .lenient), vault: rig.vault, tokens: YapInMemoryTokenStore(),
            isPrivacyLocked: { locked.isOn }), delay: delay)
        sync.macs = { macs }
        sync.isBusy = { false }
        return (sync, model)
    }

    /// The lock is on in what is saved, and nobody has told the page.
    @MainActor
    func testTheSavedLockStopsItAndShutsThePage() async throws {
        let rig = Rig(), room = Room(), studio = mac("Studio", "10.0.0.2"), theirs = try person("Raj on Mac").card
        try rig.vault.create(name: "Raj")
        room.answer("10.0.0.2", says(theirs))
        let (sync, model) = autoSync(rig, room, [studio], delay: 60)
        model.setLocked(false)
        model.reload()
        await sync.run()
        XCTAssertEqual(sync.status, .differs(theirs, id: studio.id, mac: "Studio"))

        rig.vault.releaseMemory()
        rig.locked.isOn = true
        rig.file.reads = 0
        sync.request(always: true)
        XCTAssertTrue(model.isLocked)
        XCTAssertNil(model.snapshot.card)
        XCTAssertEqual(sync.status, .idle, "in the same turn, and nothing of the Mac's card is left")
        await sync.run()
        XCTAssertEqual(room.asked("10.0.0.2"), 1)
        XCTAssertEqual(rig.file.reads, 0)

        // It goes on while the Mac answers.
        rig.locked.isOn = false
        model.setLocked(false)
        model.reload()
        let locked = rig.locked, answer = says(theirs)
        room.answer("10.0.0.2") { request in
            locked.isOn = true
            return try await answer(request)
        }
        await sync.run()
        XCTAssertEqual(sync.status, .idle)
        XCTAssertTrue(model.isLocked)
    }

    /// The vault found itself locked for a moment, and the lock says that it is off by now.
    @MainActor
    func testALockTheVaultMetShutsThePageToo() async throws {
        let rig = Rig(), room = Room(), seen = Flag(), studio = mac("Studio", "10.0.0.2")
        try rig.vault.create(name: "Raj")
        let vault = YapperVault(secrets: rig.secrets, file: rig.file, kind: .iPhone, isLocked: { seen.isOn })
        let model = YapperModel(vault: vault)
        let sync = YapperAutoSync(model: model, client: YapperHandoffClient(
            transport: room, versions: YapMacVersionCheck(gate: .lenient), vault: vault, tokens: YapInMemoryTokenStore(),
            isPrivacyLocked: { false }), delay: 60)
        sync.macs = { [studio] }
        sync.isBusy = { false }
        let theirs = try person("Raj on Mac").card
        room.answer("10.0.0.2", says(theirs))
        model.setLocked(false)
        model.reload()
        await sync.run()
        XCTAssertNotEqual(sync.status, .idle)
        seen.isOn = true
        await sync.run()
        XCTAssertTrue(model.isLocked)
        XCTAssertEqual(sync.status, .idle)
        XCTAssertEqual(room.asked("10.0.0.2"), 1)
    }

    /// A Mac that is there and fails says the same with every remote status, some seconds apart.
    @MainActor
    func testAMacThatFailsIsNotAskedWithEveryStatus() async throws {
        for answer in [YapHTTPResponse(status: 500, body: Data()), YapHTTPResponse(status: 200, body: Data("?".utf8))] {
            let rig = Rig(), room = Room(), studio = mac("Studio", "10.0.0.2")
            room.answer("10.0.0.2") { _ in answer }
            let (sync, model) = autoSync(rig, room, [studio], delay: 0)
            model.setLocked(false)
            await sync.run()
            try await Task.sleep(for: .milliseconds(100))
            let asked = room.asked("10.0.0.2")
            for _ in 0..<5 {
                sync.note(stamps: [studio.id: 7])
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertEqual(room.asked("10.0.0.2"), asked)
            // Something is new there: that is worth another try.
            sync.note(stamps: [studio.id: 8])
            await eventually("asked again") { room.asked("10.0.0.2") > asked }
        }
    }

    /// The remote status gets through and this does not: heard once is a reason to try, and not every time.
    @MainActor
    func testBeingHeardEndsAPauseOnlyOnce() async throws {
        let rig = Rig(), room = Room(), studio = mac("Studio", "10.0.0.2")
        let (sync, model) = autoSync(rig, room, [studio], delay: 0)
        model.setLocked(false)
        await sync.run()
        try await Task.sleep(for: .milliseconds(100))
        let asked = room.asked("10.0.0.2")
        sync.note(stamps: [studio.id: 7])
        await eventually("in reach again") { room.asked("10.0.0.2") > asked }
        await sync.run()
        let again = room.asked("10.0.0.2")
        for _ in 0..<5 {
            sync.note(stamps: [studio.id: 7])
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(room.asked("10.0.0.2"), again)
    }

    @MainActor
    func testAMacThatIsAwayDoesNotHoldUpAnother() async throws {
        let rig = Rig(), room = Room(), busy = Flag(), away = mac("Away", "10.0.0.2"), here = mac("Here", "10.0.0.3")
        room.answer("10.0.0.3", says(nil))
        let (sync, model) = autoSync(rig, room, [away, here], delay: 0)
        sync.isBusy = { busy.isOn }
        model.setLocked(false)
        await sync.run()
        sync.note(stamps: [here.id: 1])
        try await Task.sleep(for: .milliseconds(100))
        busy.isOn = true
        await sync.run()
        let asked = room.asked("10.0.0.3"), tried = room.asked("10.0.0.2")
        sync.note(stamps: [here.id: 1])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(room.asked("10.0.0.3"), asked, "still dictating")
        busy.isOn = false
        sync.note(stamps: [here.id: 1])
        await eventually("what was due") { room.asked("10.0.0.3") > asked }
        await sync.run()
        XCTAssertEqual(room.asked("10.0.0.2"), tried, "and the other is left alone meanwhile")
        let after = room.asked("10.0.0.3")
        sync.note(stamps: [here.id: 1])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(room.asked("10.0.0.3"), after, "nothing is due any more")
    }

    /// What is said of a Mac that is somebody else goes when it is not so any more, and not before.
    @MainActor
    func testTheConflictIsSaidForAsLongAsThereIsOne() async throws {
        let studio = mac("Studio", "10.0.0.2"), theirs = try person("Raj on Mac")
        func conflict() async throws -> (YapperAutoSync, YapperModel, Room) {
            let rig = Rig(), room = Room()
            try rig.vault.create(name: "Raj")
            room.answer("10.0.0.2", says(theirs.card))
            let (sync, model) = autoSync(rig, room, [studio], delay: 60)
            model.setLocked(false)
            model.reload()
            await sync.run()
            XCTAssertEqual(sync.status, .differs(theirs.card, id: studio.id, mac: "Studio"))
            return (sync, model, room)
        }
        let shown = YapperAutoSync.Status.differs(theirs.card, id: studio.id, mac: "Studio")
        // Out of reach, and then not asked for a while.
        let (away, _, room) = try await conflict()
        room.answer("10.0.0.2") { _ in throw YapPeerSyncError.unreachable("") }
        await away.run()
        XCTAssertEqual(away.status, shown)
        let asked = room.asked("10.0.0.2")
        await away.run()
        XCTAssertEqual(room.asked("10.0.0.2"), asked)
        XCTAssertEqual(away.status, shown)

        let (deleted, model, _) = try await conflict()
        XCTAssertNotNil(model.attempt { try $0.erase() })
        XCTAssertEqual(deleted.status, .idle)

        let (taken, other, _) = try await conflict()
        let bundle = YapperBundle(seed: theirs.root.seedBytes, card: theirs.card, moves: [], book: YapperBook())
        XCTAssertNotNil(other.attempt { try $0.adopt(bundle) })
        XCTAssertEqual(taken.status, .idle)

        // The Mac took this one, which changes nothing here. Also with automatic sync off.
        let (given, _, _) = try await conflict()
        given.isEnabled = { false }
        given.settled(with: studio)
        XCTAssertEqual(given.status, .idle)

        let (unpaired, _, _) = try await conflict()
        unpaired.forget([UUID()])
        XCTAssertEqual(unpaired.status, shown, "another Mac")
        unpaired.forget([studio.id])
        XCTAssertEqual(unpaired.status, .idle)

        // Unpaired while it is being asked.
        let (going, _, last) = try await conflict()
        let gone = Flag()
        last.answer("10.0.0.2") { _ in
            gone.isOn = true
            throw YapPeerSyncError.unreachable("")
        }
        going.macs = { gone.isOn ? [] : [studio] }
        await going.run()
        XCTAssertEqual(going.status, .idle)
    }

    private final class CountedSecrets: YapperSecretStoring, @unchecked Sendable {
        let kept = YapperMemorySecrets()
        var saved: [String] = []
        func secret(_ account: String) throws -> Data? { try kept.secret(account) }
        func save(_ secret: Data, _ account: String) throws {
            saved.append(account)
            try kept.save(secret, account)
        }
        func remove(_ account: String) throws { try kept.remove(account) }
        func accounts() throws -> [String] { try kept.accounts() }
    }

    func testTheSeedIsNotWrittenWithEverySyncAndOneThatIsGoneComesBack() throws {
        let secrets = CountedSecrets(), source = Rig()
        try source.vault.create(name: "Raj")
        let bundle = try source.vault.bundle(), seed = "root.\(bundle.card.yapperID)"
        let vault = YapperVault(secrets: secrets, file: MemoryFile(), kind: .iPhone, isLocked: { false }, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        try vault.adoptIfNobody(bundle)
        XCTAssertEqual(secrets.saved.filter { $0 == seed }.count, 1)
        try vault.adoptIfNobody(bundle)
        XCTAssertEqual(secrets.saved.filter { $0 == seed }.count, 1)
        try secrets.remove(seed)
        XCTAssertThrowsError(try vault.bundle())
        try vault.adoptIfNobody(bundle)
        XCTAssertNoThrow(try vault.bundle())
        // A kit mends one that is damaged.
        let kit = try source.vault.recoveryKit(passphrase: "a long passphrase")
        try secrets.kept.save(Data(count: 3), seed)
        try vault.restore(kit: kit, passphrase: "a long passphrase")
        XCTAssertNoThrow(try vault.bundle())
    }

    // MARK: - On disk, and people

    func testTheFileIsPrivateAndGone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yapper-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = YapperFile(directory: folder)
        XCTAssertNil(try file.read())
        try file.write(Data("one".utf8))
        try file.write(Data("two".utf8))
        XCTAssertEqual(try file.read(), Data("two".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [YapperFile.name])
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(YapperFile.name).path)[.posixPermissions]
        XCTAssertEqual(mode as? Int, 0o600)
        try file.remove()
        XCTAssertNil(try file.read())
    }

    func testAPersonIsLinkedToAContactOnThisIPhoneOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yapper-voices-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func voice(_ index: Int) -> [Float] { (0..<256).map { $0 == index ? 1 : 0 } }
        let store = YapVoiceprintStore(directory: folder)
        try store.optIn()
        let maya = try store.confirm(name: "Maya", embedding: voice(0)).profile, ben = try store.confirm(name: "Ben", embedding: voice(1)).profile
        try store.link(id: maya.id, toYapperID: "abc")
        let linked = try XCTUnwrap(YapVoiceprintStore(directory: folder).profiles(privacyLockEnabled: false).first { $0.id == maya.id })
        XCTAssertEqual(linked.linkedYapperID, "abc")
        XCTAssertEqual(linked.syncVersion, maya.syncVersion)
        XCTAssertEqual(linked.updatedAt, maya.updatedAt)
        XCTAssertNil(store.profiles(privacyLockEnabled: true).compactMap(\.linkedYapperID).first)
        // One contact is one person.
        try store.link(id: ben.id, toYapperID: "abc")
        XCTAssertEqual(store.profiles(privacyLockEnabled: false).map(\.linkedYapperID), ["abc", nil])
        // Also when the other one is linked to an ID they had before.
        try store.link(id: maya.id, toYapperID: "new", known: ["new", "abc"])
        XCTAssertEqual(store.profiles(privacyLockEnabled: false).compactMap(\.linkedYapperID), ["new"])
        try store.link(id: ben.id, toYapperID: "abc", known: ["new", "abc"])
        XCTAssertEqual(store.profiles(privacyLockEnabled: false).map(\.linkedYapperID), ["abc", nil])
        // Nobody else says who is who here.
        var theirs = try XCTUnwrap(YapVoiceprintProfile(displayName: "Cleo", centroid: voice(2)))
        theirs.linkedYapperID = "xyz"
        try store.merge(remote: [theirs])
        XCTAssertNil(store.profiles(privacyLockEnabled: false).first { $0.displayName == "Cleo" }?.linkedYapperID)
        try store.merge(ben.id, into: maya.id)
        XCTAssertEqual(store.profiles(privacyLockEnabled: false).first { $0.id == maya.id }?.linkedYapperID, "abc")
        try store.link(id: maya.id, toYapperID: nil)
        XCTAssertNil(store.profiles(privacyLockEnabled: false).compactMap(\.linkedYapperID).first)
    }
}
