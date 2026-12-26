import CryptoKit
import XCTest
@testable import yap_helper

/// Chats on the Mac: the same code as on the iPhone, and the same bytes.
final class MeshTwinTests: XCTestCase {
    // MARK: - The same on both sides

    private var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testBothSidesHoldTheSameCodeAndVectors() throws {
        let mine = repository.appendingPathComponent("native/Sources/yap-helper/Mesh")
        let theirs = repository.appendingPathComponent("ios/YapCore/Sources/YapMesh")
        guard FileManager.default.fileExists(atPath: theirs.path) else { throw XCTSkip("no iOS sources here") }
        func names(_ folder: URL) throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) }
        let shared = try names(mine).filter { $0.hasPrefix("YapMesh") }
        XCTAssertEqual(shared, try names(theirs).subtracting(["YapMeshFolder.swift"]))
        XCTAssertEqual(shared.count, 38)
        for name in shared {
            let source = try Data(contentsOf: mine.appendingPathComponent(name))
            XCTAssertTrue(source == (try Data(contentsOf: theirs.appendingPathComponent(name))), name)
            XCTAssertTrue(String(decoding: source, as: UTF8.self).contains("#if canImport(YapCore)\nimport YapCore\n#endif"), name)
        }
        func vectors(_ url: URL) throws -> Substring {
            let text = try String(contentsOf: url, encoding: .utf8)
            let start = try XCTUnwrap(text.range(of: "// BEGIN GOLDEN" + " VECTORS"))
            return text[start.lowerBound..<(try XCTUnwrap(text.range(of: "// END GOLDEN" + " VECTORS"))).lowerBound]
        }
        XCTAssertEqual(
            try vectors(repository.appendingPathComponent("ios/YapCore/Tests/YapCoreTests/YapMeshVectorTests.swift")),
            try vectors(URL(fileURLWithPath: #filePath)))
    }

    func testTheMacAsksForTheService() throws {
        let script = try String(contentsOf: repository.appendingPathComponent("scripts/build-native.mjs"), encoding: .utf8)
        XCTAssertTrue(script.contains("<string>\(YapMeshNetworkTransport.serviceType)</string>"))
    }

    // MARK: - Vectors

    private func hex(_ text: String) -> Data {
        let digits = Array(text.utf8)
        return Data(stride(from: 0, to: digits.count, by: 2).map {
            UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16)!
        })
    }

    private var clock: Date { Date(timeIntervalSince1970: Golden.at) }

    private func keys(_ seed: String, _ device: String, _ card: String, _ certificate: String) throws -> YapperMeshKeys {
        try YapperMeshKeys(
            card: YapperCard(data: hex(card)), certificate: YapperDeviceCert(data: hex(certificate)),
            device: YapperDeviceKeys(data: hex(device)), root: YapperRoot(seed: hex(seed)))
    }

    private func ada() throws -> YapperMeshKeys { try keys(Golden.adaSeed, Golden.adaDevice, Golden.adaCard, Golden.adaCert) }
    private func ben() throws -> YapperMeshKeys { try keys(Golden.benSeed, Golden.benDevice, Golden.benCard, Golden.benCert) }

    // MARK: - Noise

    private func x25519(_ text: String) throws -> Curve25519.KeyAgreement.PrivateKey { try .init(rawRepresentation: hex(text)) }

    /// From the cacophony vectors for XX and XXpsk3, and the snow vectors for XXpsk0+psk1+psk2+psk3: the
    /// published ones that use every rule of XXpsk0. Fields are as they are named there.
    private struct Published {
        let secrets: [Int: String]
        let prologue, initStatic, initEphemeral, respStatic, respEphemeral: String
        /// Payload and what goes over the wire, by turns.
        let messages: [(String, String)]
    }

    private func run(_ vector: Published) throws -> Data {
        func side(_ role: YapMeshNoise.Role, _ key: String, _ ephemeral: String) throws -> YapMeshNoise {
            let key = try x25519(key)
            return YapMeshNoise(
                role, secrets: vector.secrets.mapValues(hex), prologue: hex(vector.prologue), staticPublic: key.publicKey.rawRepresentation,
                agree: { try YapMesh.agree(key, $0) }, ephemeral: try x25519(ephemeral))
        }
        let a = try side(.initiator, vector.initStatic, vector.initEphemeral)
        let b = try side(.responder, vector.respStatic, vector.respEphemeral)
        for (index, message) in vector.messages.prefix(3).enumerated() {
            let (from, to) = index % 2 == 0 ? (a, b) : (b, a)
            let wire = try from.write(hex(message.0))
            XCTAssertEqual(wire, hex(message.1), "message \(index)")
            XCTAssertEqual(try to.read(wire), hex(message.0), "message \(index)")
        }
        XCTAssertTrue(a.isFinished && b.isFinished)
        XCTAssertEqual(a.hash, b.hash)
        var one = try a.split(), other = try b.split()
        for (index, message) in vector.messages.dropFirst(3).enumerated() {
            let plain = hex(message.0), wire = hex(message.1)
            if index % 2 == 0 {
                XCTAssertEqual(try other.send.seal(plain), wire, "message \(index + 3)")
                XCTAssertEqual(try one.receive.open(wire), plain, "message \(index + 3)")
            } else {
                XCTAssertEqual(try one.send.seal(plain), wire, "message \(index + 3)")
                XCTAssertEqual(try other.receive.open(wire), plain, "message \(index + 3)")
            }
        }
        return a.hash
    }

    func testPublishedNoiseXX() throws {
        let hash = try run(Published(
            secrets: [:],
            prologue: "4a6f686e2047616c74",
            initStatic: "e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1",
            initEphemeral: "893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a",
            respStatic: "4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893",
            respEphemeral: "bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b",
            messages: [
                ("4c756477696720766f6e204d69736573",
                 "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c79444c756477696720766f6e204d69736573"),
                ("4d757272617920526f746862617264",
                 "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f14480884381cbad1f276e038c48378ffce2b65285e08d6b68aaa3629a5a8639392490e5b9bd5269c2f1e4f488ed8831161f19b7815528f8982ffe09be9b5c412f8a0db50f8814c7194e83f23dbd8d162c9326ad"),
                ("462e20412e20486179656b",
                 "c7195ffacac1307ff99046f219750fc47693e23c3cb08b89c2af808b444850a80ae475b9df0f169ae80a89be0865b57f58c9fea0d4ec82a286427402f113e4b6ae769a1d95941d49b25030"),
                ("4361726c204d656e676572",
                 "96763ed773f8e47bb3712f0e29b3060ffc956ffc146cee53d5e1df"),
                ("4a65616e2d426170746973746520536179",
                 "3e40f15f6f3a46ae446b253bf8b1d9ffb6ed9b174d272328ff91a7e2e5c79c07f5"),
                ("457567656e2042f6686d20766f6e2042617765726b",
                 "eb3f3515110702e047a6c9da4478b6ead94873c11c0f2d710ddb3f09fce024b3a58502ae3f"),
            ]))
        XCTAssertEqual(hash.hex, "c8e5f64e846193be2a834104c2a009868d6c9f3bd3c186299888b488b2f1f58e")
    }

    func testPublishedNoiseXXpsk3() throws {
        let hash = try run(Published(
            secrets: [3: "54686973206973206d7920417573747269616e20706572737065637469766521"],
            prologue: "4a6f686e2047616c74",
            initStatic: "e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1",
            initEphemeral: "893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a",
            respStatic: "4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893",
            respEphemeral: "bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b",
            messages: [
                ("4c756477696720766f6e204d69736573",
                 "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c7944c9f5ff0e8079630cb7e270c20bbf480821b77a384a645c71a2fd9b3db1c16a5f"),
                ("4d757272617920526f746862617264",
                 "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843b123def17f71e6ae8e57e0e1dec5949c5f7415c6f33517398747d821a06dc23ad430aa1fd7381d46195c378a819fd574425462cbb2d4ca339e738a0b7001dc91423fbf55a99af0c6f1df21012ceb2f"),
                ("462e20412e20486179656b",
                 "52187316111b118d4c060364f7b975dc0809b2590779aff2d63113c564f11744493384db7bf32d5ae6686df6ab06d508d2e07caaf1d6afc010b978735fc78900e71ae1d314130d042e729a"),
                ("4361726c204d656e676572",
                 "eaedc672d4c21e0e2955758756fb98f194c4e90d5deb5b6cf30b27"),
                ("4a65616e2d426170746973746520536179",
                 "522d543c5fe799d09a3d9da7ff54d0dc03c8af1dc7751d2ff708339d2290943e98"),
                ("457567656e2042f6686d20766f6e2042617765726b",
                 "7d4e2c3873eef6a213b04e72f9df60a91666072d3544c5d96c34a09e2329b5030bee796741"),
            ]))
        XCTAssertEqual(hash.hex, "a477edf6a131bbdb54707f6ea30eab6cd935d9b560f0e5fd1f053a95a99669fb")
    }

    func testPublishedNoiseXXpsk0AndAllTheOthers() throws {
        let hash = try run(Published(
            secrets: [0: "17cc3d1f112717e7ff4d42ff244fb78b3d84061a51c66e3472bf9a3f7b1a171d", 1: "4b3e1d3320fbe1176ade108c70679de476bff861bb9004317d891b4265a05699", 2: "682d5945ab66026a7f8fc5ab278e25b28b7ce86aec3c0bbd9da2e6d314d19923", 3: "08a39a102ebc78a567145fc633669d790fd12ae4eb0b4d764ac063f4e392c526"],
            prologue: "5468657265206973206e6f20726967687420616e642077726f6e672e2054686572652773206f6e6c792066756e20616e6420626f72696e672e",
            initStatic: "8b596367daf667c908e61ae7fe171a154e75ef9c368a2994ec7e361b14a208eb",
            initEphemeral: "52c03c2da19ec3636cac69fca9a57b5ffbe89d9ca18319eeaae6f6e3d92dcb91",
            respStatic: "f24051173f59dffe365ec46be9c8ce66dba4a7987f2fc054812ab35bdbbc3636",
            respEphemeral: "2b1909d4503ae71d020e817f3c33e24b8b05caa518d8c46a39d97fe274fdb9d6",
            messages: [
                ("38b95543fe5126fa56cd07fe27c059ba937d3eea1c893c0fe44c60661c00d8a9",
                 "5e5d2e7eaf97c42e0c816b4fbb92374853c53e3c855cf2ab797a01c8495baf7ce1226a3a310244c863a990255b78d3d65ef91a7d62af73b56282ef45f25e572ab12985e4735b958d8c9146de219a642d"),
                ("7041da4dfd530c2cd8a6956c0e0961dd81d5e22110badca00201bdf97b289475",
                 "3e9d9ae9d483b4f547c285e21553f3f8ecf50fbf91656c7ec32ff09d41459547b0b1b9a96ed4bc229bec255d9c799b11e516245322b97975a2cae4b6cb1cc7998b6d3a8cdc0e6c2b6c1eec9a659f7f09e519f3fa66e3b270ac7cf011ff1f01207175c9911e1454a71fb05b4ef6859c02ee74dba95041c5c4c39d17e67f84f31e"),
                ("02e15770e7190cb50bb148fd93bf3df766c6e332b904bd4164f39a7e4d9478df",
                 "f01e0303866dad0edc9963c59574f1960b716473d27c8c394f76f0a8d9e0fb2fb4e15beb72c8d6f3f71e2de1d2326e57b8f4f106866a23eccc7fea08b5860ee51a2a5ba1d28064975b8356d10c5971124dbfd82d0ad361263fed1a2086bcf5ef"),
                ("194771fa7842aa88cb8ba788b8273308ef64ca37e8c37603a6e74e1e53f724a2",
                 "194018eecd2b63d80589f120a61717126c1302e351a20b50a2b0c6944709666c729d1b9f18ffd8a28e03dec19132a5ae"),
                ("2aeb83809bc438dcc2c01bf9d3754f8a9da4acbc512a9b82abb2d5dec597c295",
                 "4331b56ae900e14294ead62ad549fca974a221207c17ea95ccc3616a06d5753c33e0509ece532073a0952e90e1f35a41"),
            ]))
        XCTAssertEqual(hash.count, 32)
    }

    func testNoiseWithTheSecretOfTheTwoIsTheGoldenOne() throws {
        let words = ["Ludwig von Mises", "Murray Rothbard", "F. A. Hayek", "Carl Menger"].map { Data($0.utf8).hex }
        let vector = Published(
            secrets: [0: Golden.noiseSecret], prologue: YapMeshNoise.linkPrologue.hex,
            initStatic: "e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1",
            initEphemeral: "893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a",
            respStatic: "4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893",
            respEphemeral: "bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b",
            messages: Array(zip(words, [Golden.noise1, Golden.noise2, Golden.noise3, Golden.noise4])))
        XCTAssertEqual(try run(vector), hex(Golden.noiseHash))
    }

    // MARK: - Links

    func testTheSecretOfTheTwoAndItsHintAreTheGoldenOnes() throws {
        let ada = try ada(), ben = try ben()
        for (mine, theirs) in [(ada, ben), (ben, ada)] {
            let candidate = YapMeshCandidate(identityKey: theirs.card.identityKey, shared: try mine.pairKey(with: theirs.card))
            XCTAssertEqual(candidate.secret, hex(Golden.linkSecret))
            let ephemeral = try x25519("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a").publicKey.rawRepresentation
            XCTAssertEqual(candidate.hint(ephemeral), hex(Golden.linkHint))
        }
    }

    // MARK: - Ops, rosters, receipts

    func testAnOpIsTheGoldenOne() throws {
        let ada = try ada(), ben = try ben(), op = try YapMeshOp(data: hex(Golden.op))
        XCTAssertEqual(op.id, hex(Golden.opID))
        XCTAssertEqual(op.conversation, hex(Golden.conversation))
        XCTAssertEqual(YapMesh.conversation(ada.card.identityKey, ben.card.identityKey), op.conversation)
        XCTAssertEqual(YapMesh.conversation(ben.card.identityKey, ada.card.identityKey), op.conversation)
        XCTAssertTrue(op.isSigned(by: ada.certificate))
        XCTAssertFalse(op.isSigned(by: ben.certificate))
        XCTAssertEqual(try YapMeshText(body: op.body), YapMeshText("On my way — 牛"))
        XCTAssertEqual(op.number, 3)
        XCTAssertEqual(YapMeshClock.date(op.hlc), clock)
        // The same down to the signature, which CryptoKit makes another one of every time.
        let made = try YapMeshOp(
            kind: .text, conversation: op.conversation, seq: op.seq, hlc: op.hlc, depth: 5, prev: op.prev.reversed(),
            body: YapMeshText("On my way — 牛").body, keys: ada, salt: Data((0..<16).map { 0xc0 + $0 }))
        XCTAssertEqual(made.signed, op.signed)
        XCTAssertEqual(made.id, op.id)
        XCTAssertEqual(try op.stripped().data, hex(Golden.strippedOp))
        XCTAssertEqual(try YapMeshOp(data: hex(Golden.strippedOp)).id, op.id)
        XCTAssertTrue(try op.stripped(.expired).isSigned(by: ada.certificate))
        XCTAssertNil(try op.stripped().data.range(of: Data("On my way".utf8)))
        // Another body under the same signature.
        var changed = op.data
        changed[changed.count - 1] ^= 1
        XCTAssertThrowsError(try YapMeshOp(data: changed))
    }

    func testAnAttachmentAndItsPiecesAreTheGoldenOnes() throws {
        let ada = try ada(), read = try YapMeshAttachment(data: hex(Golden.attachment))
        XCTAssertEqual(read.data, hex(Golden.attachment))
        XCTAssertEqual(read.kind, .clip)
        XCTAssertEqual(read.waveform, (0..<48).map { UInt8($0 % 32) })
        XCTAssertEqual(read.transcript, .init(language: "en", engine: "Parakeet", lines: [.init(voice: 0, text: "Bring the tripod"), .init(text: "Yes")]))
        XCTAssertEqual(read.attribution.owner, ada.card.identityKey)
        XCTAssertEqual(read.attribution.title, "Trip planning")
        XCTAssertEqual([read.attribution.start, read.attribution.end, read.duration], [40, 52.5, 12.5])
        XCTAssertEqual(read.attribution.names, ["Ada", "Ben"])
        XCTAssertEqual(read.expires, clock.addingTimeInterval(86_400))
        let file = Data((0..<65_541).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let sealed = try YapMeshBlob.seal(file, id: read.id, key: read.key)
        XCTAssertEqual(sealed.pieces.last, hex(Golden.blobPiece))
        XCTAssertEqual(sealed.digest, hex(Golden.blobDigest))
        XCTAssertEqual(try sealed.pieces.enumerated().map { try YapMeshBlob.open($1, $0, of: read) }.reduce(Data(), +), file)
        XCTAssertThrowsError(try YapMeshBlob.open(sealed.pieces[1], 0, of: read), "not in another place")
    }

    func testARosterAReceiptAndAResetAreTheGoldenOnes() throws {
        let ada = try ada(), ben = try ben()
        let roster = try YapMeshRoster(data: hex(Golden.roster))
        XCTAssertEqual(roster.entries, [.init(certificate: ada.certificate, state: .inUse, since: YapMeshClock.hlc(clock))])
        XCTAssertEqual(roster.revision, YapMeshRoster.nextRevision(after: 0, now: clock))
        XCTAssertEqual(
            try YapMeshRoster(entries: roster.entries, revision: roster.revision, keys: ada).data.dropLast(64), roster.data.dropLast(64))
        let receipt = try YapMeshReceipt(data: hex(Golden.receipt))
        XCTAssertTrue(receipt.isSigned(by: ben.certificate))
        XCTAssertFalse(receipt.isSigned(by: ada.certificate))
        XCTAssertEqual(receipt.envelopes, [hex(Golden.firstEnvelopeID)])
        XCTAssertEqual(try YapMeshReceipt(envelopes: receipt.envelopes, at: clock, keys: ben).data.dropLast(64), receipt.data.dropLast(64))
        let reset = try YapMeshReset(data: hex(Golden.reset))
        XCTAssertTrue(reset.isSigned(by: ben.certificate))
        XCTAssertEqual(
            try YapMeshReset(session: hex(Golden.sessionID), envelope: hex(Golden.firstEnvelopeID), at: clock, keys: ben).data.dropLast(64),
            reset.data.dropLast(64))
    }

    // MARK: - A session

    private func ends(_ a: YapperMeshKeys, _ b: YapperMeshKeys) -> YapMeshEnds {
        YapMeshEnds(identity: a.card.identityKey, device: a.deviceID, otherIdentity: b.card.identityKey, otherDevice: b.deviceID)
    }

    /// Node sealed the first for Ben, and the answer for Ada.
    func testASessionBothWaysIsTheGoldenOne() throws {
        let ada = try ada(), ben = try ben()
        let first = try YapMeshEnvelope(data: hex(Golden.firstEnvelope)), ends = ends(ada, ben)
        XCTAssertEqual(first.id, hex(Golden.firstEnvelopeID))
        XCTAssertEqual(first.route, hex(Golden.route))
        XCTAssertTrue(first.isRouted(to: ben.deviceID))
        XCTAssertFalse(first.isRouted(to: ada.deviceID))
        XCTAssertEqual(first.opening?.certificate, ada.certificate)

        // Ada's side makes the same bytes from the same keys.
        var mine = try YapMeshRatchet(
            ends: ends, theirBox: ben.certificate.boxPublicKey, agree: { try YapMesh.bytes(ada.agree(with: $0)) },
            opening: .init(rawRepresentation: Data((0..<32).map { 0x41 + $0 })), ratchet: .init(rawRepresentation: Data((0..<32).map { 0x51 + $0 })))
        XCTAssertEqual(mine.id, hex(Golden.sessionID))
        let content = YapMeshContent(op: try YapMeshOp(data: hex(Golden.op)), author: ada.certificate, peer: nil)
        XCTAssertEqual(
            try YapMeshEnvelope.seal(content.data, with: &mine, ends: ends, certificate: ada.certificate, now: clock).data, first.data)

        // Ben's side opens them.
        var theirs = try YapMeshRatchet(
            answering: ends, opening: XCTUnwrap(first.opening).key, theirBox: ada.certificate.boxPublicKey,
            myBox: ben.certificate.boxPublicKey, agree: { try YapMesh.bytes(ben.agree(with: $0)) })
        let opened = try theirs.open(
            first.header, first.body, associated: first.associated(ends), agree: { try YapMesh.bytes(ben.agree(with: $0)) }, kept: { _, _ in nil })
        XCTAssertEqual(try YapMeshContent(data: YapMeshPadding.unpad(opened.plain)), content)

        let second = try YapMeshEnvelope(data: hex(Golden.replyEnvelope))
        XCTAssertNil(second.opening)
        let answer = try mine.open(
            second.header, second.body, associated: second.associated(ends.reversed), agree: { try YapMesh.bytes(ada.agree(with: $0)) },
            kept: { _, _ in nil })
        let reply = try YapMeshContent(data: YapMeshPadding.unpad(answer.plain)).op
        XCTAssertEqual(try YapMeshText(body: reply.body), YapMeshText("Bring the tripod", replyTo: hex(Golden.opID)))
        XCTAssertTrue(reply.isSigned(by: ben.certificate))
    }

    // BEGIN GOLDEN VECTORS
    // From scripts/yap-mesh-vectors.mjs. The same block is in both packages.
    private enum Golden {
        static let at: TimeInterval = 1800000000
        static let adaSeed = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
        static let benSeed = "8182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9fa0"
        static let adaDevice = "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf2122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f406162636465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f80"
        static let benDevice = "b0b1b2b3b4b5b6b7b8b9babbbcbdbebf3132333435363738393a3b3c3d3e3f404142434445464748494a4b4c4d4e4f509192939495969798999a9b9c9d9e9fa0a1a2a3a4a5a6a7a8a9aaabacadaeafb0"
        static let adaCard = "01d5138c1239571ae0907766cd9839b5a4abe18e6ae23359c5a03b69f543a3f6b4d0978e7db14b7af57f979e1e38b17c9b449511f62b2cbd1a978503c9827abf720000000100014103416461007a2bfcd9ac9f052648b691a715f7a689a8efd63d50dcf6969fbed0abac9caa4c2ae41c01be8f90f0f99a2fabce218e751f87202aacae66145a97da761ae87d04"
        static let benCard = "01f4284fa8b6a76bb50e137c67f37ce75976d0f92acda3c83d75c8713a2b517da145397df400ae0883c49aeef93bd3f36bd36b08cf17571dae82f2eaa4f3b0e319000000010001420342656e00d0233488ad17ce65842c2ddd54c1deda023ec0aa80c530d1fbd15f3a41998adfaebe275c9c4b7e90f51d8b85c4abd2df426dfee699e2c4448b06e600cb4b5307"
        static let adaCert = "0101a0a1a2a3a4a5a6a7a8a9aaabacadaeafe7f162a10bec559afea195e4dce84b69568d5d2cb0963eb446c0685e2b17f2f0244fe3b963e899dd295baffce248d3530f3a9a7479ba063002680ebfe7adad49000000006b49d200000000006d2b05804317ea431f7ca288bab9a1adf7424d343cc2ae2d6614ab62b7159703a3d0942f5cf5ebbc8f0d5c91ff7ec8335e5fbcf5857e5680e3b710c43492385cc001260a"
        static let benCert = "0102b0b1b2b3b4b5b6b7b8b9babbbcbdbebf6c28fd058c18c88c6cce2af981d2d11c851b123ed5b69b7876773ed099ea3f839cced751b301bbd16c4fb8deddd82f18925d71ed90c844fa0158f845b0fa7f4b000000006b49d200000000006d2b0580cea7e81d82131b9ce4c83a424f22bc6ca0c262096832f2b89826024f23f791b254175566248230fea27d11642df5b9c086b997a551504fca7179065588b17f00"
        static let linkSecret = "2ddb0ea626f04fe7cbccbaedd00d4fe8dde4df82c750ccc96f1ed45666818aef"
        static let linkHint = "d23a2b39"
        static let conversation = "f4d0d41db1665d440f157fa5bea8fe51"
        static let op = "0201f4d0d41db1665d440f157fa5bea8fe51a0a1a2a3a4a5a6a7a8a9aaabacadaeaf0d3df1000000000301a3185c50000007000000000000000502101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2fc4ba3d4fa61fc78e38f6fd4b56e7fb82f9aa43b49b57e330a503aac37e43c5179635cac9d17d52f3be8a0ebad1bfec07e83747c2d24e190f359884f1f6cf536d30d32a1cd6846ba9ca30c844b9454799540a19ecaf9c3c0f1a19a3b11f51900e01c0c1c2c3c4c5c6c7c8c9cacbcccdcecf00000021000000000000000000000000000000004f6e206d792077617920e2809420e7899b"
        static let opID = "cae4149d72bab7435fb54a9434317851"
        static let strippedOp = "0201f4d0d41db1665d440f157fa5bea8fe51a0a1a2a3a4a5a6a7a8a9aaabacadaeaf0d3df1000000000301a3185c50000007000000000000000502101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2fc4ba3d4fa61fc78e38f6fd4b56e7fb82f9aa43b49b57e330a503aac37e43c5179635cac9d17d52f3be8a0ebad1bfec07e83747c2d24e190f359884f1f6cf536d30d32a1cd6846ba9ca30c844b9454799540a19ecaf9c3c0f1a19a3b11f51900e00"
        static let attachment = "01e0e1e2e3e4e5e6e7e8e9eaebecedeeef04000100050bcbbea411a4428253230e95c04ec21d87c453073fa47216fbf987b19bf3b979d0d1d2d3d4d5d6d7d8d9dadbdcdddedfe0e1e2e3e4e5e6e7e8e9eaebecedeeef09617564696f2f6161630000000000000000000030d4000000000000001e00443214c74254b635cf84653a56d7c675be77df00443214c74254b635cf0000002b02656e08506172616b656574000200000000104272696e672074686520747269706f64ff00000003596573d5138c1239571ae0907766cd9839b5a4abe18e6ae23359c5a03b69f543a3f6b405000001a3185c5000010d5472697020706c616e6e696e6700009c400000cd140302034164610342656e000001a31d82ac0000"
        static let blobPiece = "af82ea0331dc44dfa357b9d700b710647a34934ce1"
        static let blobDigest = "0bcbbea411a4428253230e95c04ec21d87c453073fa47216fbf987b19bf3b979"
        static let route = "c4f4371c1574280b"
        static let sessionID = "535c47d8fcc58d70"
        static let firstEnvelope = "0103c4f4371c1574280b000001a3b2db180064b101b1d0be5a8704bd078f9895001fc03e8e9f9522f188dd128d9846d484660101a0a1a2a3a4a5a6a7a8a9aaabacadaeafe7f162a10bec559afea195e4dce84b69568d5d2cb0963eb446c0685e2b17f2f0244fe3b963e899dd295baffce248d3530f3a9a7479ba063002680ebfe7adad49000000006b49d200000000006d2b05804317ea431f7ca288bab9a1adf7424d343cc2ae2d6614ab62b7159703a3d0942f5cf5ebbc8f0d5c91ff7ec8335e5fbcf5857e5680e3b710c43492385cc001260a535c47d8fcc58d700233f006ef4bed144ea0a5bb46c7067c7c2acec5f8cc811f3df59fdcd5ac76140000000000000000e903f92a5e67d9e9b665180d7cc9b97e5790fc69d3ed8156c14e9fdf13ac9b29da27a4d515f40765daefa6466015834fc89c087b00279e2d34c9f28b125502cce3ea5b364da572e3fd885243328c58a3e3c7a8d515372af93c1ac02ffa415508443dc88543204ef795413683bc8e50a46f68451f0ab825331385dba5bc2508b772ba0ee58a4d7b219ff08dd35076354ea89bdd66a8b40c32ffbc51b594b01a6ef95c62fa6755a110e69277a073a500293a592476fd579a3a11cc5d8c54b7e34e331d5e174a8de52e6b1785aa852d2b369dab8c008bd7c06d72c8967535089f12d2768fb825aedf684668cdade1cf162c9970c3e443895f5246a2b889273eef88327a20f624dc7d5c53de94c666e7df442cce642d6af31be1b3c07670374a53f4e6ae246e36d2ba92277fac7a8149720716115cad4448ea9e0b05c6535d18a44ac0af4bd3c8b1e3f910de32e5664cecdfa2c1a41fe589a9bcb915b35cb772ea575b002959a22d01ecc73a95e91d54e17fb31fd2b9968c2096aba3fa553509c93b7be41e6f71efb92de49703cf58938e6c519fc8f2ae0e63a8ce444ad3a5f2f10ee381d42b99aa37ee20ed6feb44c9ad5798579231d5a5864be1d7ce7ae0610ca9b2c5b16696768026d2871a1d888e81357af39701eb318f0ae0ec257b60ca28f79b8d946b4bc8c09d9191bb26b39b9c750a4a38a7a342cb41c386815e222b7cf76067f3b33688fc7b1758bc8de2f3585c5e74a3f8d034b050ab89c5362d8833f14eb2b5ad5b38cc447a62479359c5cee361c4ac882c7629f476babbf3bab0b5a3d981cdb85f2f8b80aed34e8318e1035ca1c1fa06024c377dfa6d51d9f853ba1edbcc876307cd92a2938e87aafd23d4baf1e542214003e1d38ca809f85a3a3f23532f6858a22b6764c1852faf954f4d2b556c5108c52e1588e6ffd20bf0819c32eec63c3c4d582346a35c104b4f87c74e19ba4c6f58af45080e533431e0e5386630a668149d6d018089edeb33bc97f0820846e22607616e551ef538b140bef62a1c785de784eee2c348b5c215b39c89ea1c26312ccaa0f5250b9c5451182b292fee71c87bc1138360490a6d80dde753c51d83cd5a6c2a3c649e749a42fd51d4b464de397acd9024b7a47f33c111e344884b50181ac6e935bc474ad959d44308296fd20b310f97e38b3a7b13f9d799f9dda5f12ad3d045e339e2ebf4db41127480d7af7c8118857dee66a3416fc21d12e846fa6c4bfd8062f4d5731bac8ab147c5d7d8c30261d0a4d3cf8ff67eb77d533b6884f55bb9eb125649b662175be3ec0f4f8616f01136b6c5a2d2df6436ea5cae23f55cede8fce312e03f7a20d494570637363e149e14d4e7ad72a4180e4f425276d824202165499e839bb72e89f5bd0fc2662157e12d17a0a3316d1e9afb7e194005c169319cea6d9ae374795327b9a1b956ac5817809ad467b44ae1b30fc14d"
        static let firstEnvelopeID = "c6eb55cd2c8ed4f80997e2c6"
        static let replyEnvelope = "01016583a8aa1e6d7ff0000001a3b2db1800535c47d8fcc58d704d27bcee3135c4944b28d27dd809b07be10c35160d20131caa7e85575498d07c000000000000000031edd69d3bc98d6a58fe62e868f3ffd1743f82de0e6e736edaeeed93c61241e7e9acd93d667b77f2dfe8e5248e0d8ee06e30030c3a9f0cc84f4e66b0a25178034ea49cb558cef5cbab56c7f8949576d84a9d154ff3cdc7a9944c2c7417290a0a2d25e961f02ae8b07c6383c6fc4aa062085e56a0fd62381fe4e3fc3aba7660caa67120714d1825e655696bbb000f44396c0238c7c6d4c35d62a219bca24b3a1d6e5c503581301c5cc13816d0f4610cd60afb1aebe966e6092274e19a931f7d3e0733c0c3234b71521b27f28409a2adb5e76df36564e7b1792e811cb9e791cf2971ec6c4b81aed59bbf19d59a1e05a1b478d53f507354aa30ac688c3f52feb0d4c5e432bc318cec07d613db5acd30854a5b4bd52b02517dd1e7673f249ffc443e9d34f0dbbfe61298b3e48885d000867f6d25715dfdb02e87df04504fd16db3e0a6a221bf7431f4bfa57bff6711a53000102ed051c01bafcf42e2c90d3cd6fe332eb2986cfa9c52e8c3e76c1a1a2bcf9aafb8950f41125ea0d220b8ec74d95f75842db609a333342ca32d4b5d682ccb5daeb8919d3c244ec977577404b3b4478f4db0c0b0c582b34e3bf695d7834cf01f1f215b6773593eeb3eccf4480ef978a4a701497dec9c262df29afe47a278a87c90885f28fa46b9caae6ed105593258fddb6619311d39e483fce2fcd27de7f16c582da486be6e7b5307293f44aaf8df66016fd75beab4a29710d44be237082439803f101f75e1f96a4badab381c20330e332ea8f54fa76d713f29cd596413bf53c061e0548e67db3c145c62e6b2358143a31b5a2efad8c5162de574707b1cbcc0b5ec35dd43c9389d80433e73f58cbd3a5e685a4ff94617c7b366ea6bd1d96aae624db776c06f41d87af0eaea45be7fa932954d97bca87f1514ced896e9d2bdc4291fd874677ad93290f3d9957aa05d906d17720285bef6922edffbaeadcc36a747066844614cbd2580b431af574b131a3dd98ed9492edcff53f873a48c6785ee3175ed175c01530257a10958e44a3e616f9acf39d1f66627ea0e86ebed5a1a7c56cd1d3da1cae59f2ad70acfbfe6c79e0c5cddd1209744282390ca1527280f1f97692a533e08ce0578b1f7d9f4baea02ece4cefd1e48c14710103d087ddac4e035fc13449bd371bb0d5f1f645550d292c0e11d9d056b28efa8ebf2edb80bf955d0ee64644d2b0c7e2e03fc4ff693a5f32326e7fdb40b7b420a68029029d73d0beee6f2d722dc49417284096b47eab9410a9fc2c6fa6919f5ff2bb9f133c541b952f9461c2eb1eae00f43d305aa02b3e50566bbe597b3f4501cbd143ca932732c1d615a00c85573d484aabcab90201394a0c98a66f9d9c62af9a929a09d45e5e27724f40cf3ceb05a2b3ba7be98a61f3ac1715d0380ce7102d231be8f3f90c7b355051c81004861de1e360b23cf15730d027d211ad3c55726e306205c9fd2cdfa"
        static let roster = "01d5138c1239571ae0907766cd9839b5a4abe18e6ae23359c5a03b69f543a3f6b401c9c380010101a0a1a2a3a4a5a6a7a8a9aaabacadaeafe7f162a10bec559afea195e4dce84b69568d5d2cb0963eb446c0685e2b17f2f0244fe3b963e899dd295baffce248d3530f3a9a7479ba063002680ebfe7adad49000000006b49d200000000006d2b05804317ea431f7ca288bab9a1adf7424d343cc2ae2d6614ab62b7159703a3d0942f5cf5ebbc8f0d5c91ff7ec8335e5fbcf5857e5680e3b710c43492385cc001260a0101a3185c50000000d34a2b969de11c28ae29bf161b72f1ff8cb4ec7224e11e1723d56e1b9338e6cb0871983d22eb8f18e0fcdaf708fe1bbd270ee07602b9901ae1fa648df7a78304"
        static let receipt = "01b0b1b2b3b4b5b6b7b8b9babbbcbdbebf0001c6eb55cd2c8ed4f80997e2c6000001a3185c50007dee7fbe5f31dd2da588875d7f469868e763e0be345d54dadfe0a8996c2b4ee998a53093822ee4027495251938ac3e119e19c42aef60ba1ee78d18ee8a38d407"
        static let reset = "01b0b1b2b3b4b5b6b7b8b9babbbcbdbebf535c47d8fcc58d70c6eb55cd2c8ed4f80997e2c6000001a3185c5000a83139494ae75fe7bbf1aed1afdf8a99357fb18a761672db0039dbc338b24bf10fa8c6b17dbba3f0ebc0d86be4a62a26da41a9c9d100c5c1ceb18279f5eb6006"
        static let noiseSecret = "707172737475767778797a7b7c7d7e7f808182838485868788898a8b8c8d8e8f"
        static let noise1 = "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c7944a4ed3be2450e060a890737a5ba4e929225f522417632535a0ed968c7c21068c4"
        static let noise2 = "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843e203ebca1da7c89d202de66c4135239ed6a8b996d910aea0e2a2bc72e384aa2de007af387ad88a36926f579f0cd2e627fb480fdc2d5bf99ca22b9b820df1008df23d6956d820093fc0cb39b29f0cf7"
        static let noise3 = "f2b4d83be2c8258ee50dfcd65671bd8cbbc46b6d6721b949d0ccc981bb294b5326efe8c30db1042da226b9fc2aa4655c3617ea2d96da150d65553e56163790989d7b77f58e11dde7404a94"
        static let noise4 = "a1e96b2996b959b408936b372b04c4d7e8be6be4dd2d83ef822e1c"
        static let noiseHash = "725b66cd7a05a8ddb28629de0d5d7e71fb4520318df9b036ec00ccb45ac87b63"
    }
    // END GOLDEN VECTORS
}
