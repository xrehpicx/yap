import CryptoKit
import XCTest
@testable import YapCore
@testable import YapMesh

/// Sessions between two devices, begun without a server.
final class YapMeshRatchetTests: XCTestCase {
    private struct Side {
        let keys: YapperMeshKeys
        var ratchet: YapMeshRatchet
        /// Seen from this side.
        let ends: YapMeshEnds
        var kept: [String: Data] = [:]

        var agree: YapMeshRatchet.Agree { { [keys] in try YapMesh.bytes(keys.agree(with: $0)) } }

        mutating func seal(_ text: String) throws -> YapMeshEnvelope {
            try YapMeshEnvelope.seal(Data(text.utf8), with: &ratchet, ends: ends, certificate: keys.certificate, now: YapMeshBench.start)
        }

        mutating func open(_ envelope: YapMeshEnvelope) throws -> String {
            let kept = kept
            let opened = try ratchet.open(
                envelope.header, envelope.body, associated: envelope.associated(ends.reversed), agree: agree,
                kept: { kept["\($0.hex)/\($1)"] })
            if let used = opened.used { self.kept["\(used.ratchet.hex)/\(used.number)"] = nil }
            for key in opened.skipped { self.kept["\(key.ratchet.hex)/\(key.number)"] = key.key }
            return String(decoding: try YapMeshPadding.unpad(opened.plain), as: UTF8.self)
        }
    }

    private func pair() throws -> (Side, Side) {
        let a = try YapMeshBench.Person("Ada").keys(), b = try YapMeshBench.Person("Ben").keys(.mac)
        let ends = YapMeshEnds(
            identity: a.card.identityKey, device: a.deviceID, otherIdentity: b.card.identityKey, otherDevice: b.deviceID)
        let first = try YapMeshRatchet(ends: ends, theirBox: b.certificate.boxPublicKey) { try YapMesh.bytes(a.agree(with: $0)) }
        let second = try YapMeshRatchet(
            answering: ends, opening: XCTUnwrap(first.opening), theirBox: a.certificate.boxPublicKey, myBox: b.certificate.boxPublicKey,
            agree: { try YapMesh.bytes(b.agree(with: $0)) })
        XCTAssertEqual(first.id, second.id)
        return (Side(keys: a, ratchet: first, ends: ends), Side(keys: b, ratchet: second, ends: ends.reversed))
    }

    func testThereAndBackAgain() throws {
        var (a, b) = try pair()
        XCTAssertFalse(b.ratchet.canSend, "nobody answers before they have been written to")
        for round in 0..<20 {
            for number in 0..<3 { XCTAssertEqual(try b.open(a.seal("a\(round).\(number)")), "a\(round).\(number)") }
            for number in 0..<2 { XCTAssertEqual(try a.open(b.seal("b\(round).\(number)")), "b\(round).\(number)") }
        }
        XCTAssertTrue(a.kept.isEmpty && b.kept.isEmpty)
    }

    func testEveryEnvelopeBringsTheCertificateUntilThereIsAnAnswer() throws {
        var (a, b) = try pair()
        XCTAssertNotNil(try a.seal("1").opening)
        let second = try a.seal("2")
        XCTAssertEqual(second.opening?.certificate, a.keys.certificate, "the first may have been lost")
        XCTAssertEqual(try b.open(second), "2")
        XCTAssertNil(try b.seal("3").opening)
        XCTAssertEqual(try a.open(b.seal("4")), "4")
        XCTAssertNil(try a.seal("5").opening)
    }

    func testOutOfOrderLostAndDoubled() throws {
        var (a, b) = try pair()
        let first = try (0..<10).map { try a.seal("a\($0)") }
        XCTAssertEqual(try b.open(first[7]), "a7")
        let answers = try (0..<3).map { try b.seal("b\($0)") }
        XCTAssertEqual(try a.open(answers[2]), "b2")
        // Another chain by now, and some of the old one still on their way.
        let later = try (0..<4).map { try a.seal("c\($0)") }
        XCTAssertEqual(try b.open(later[3]), "c3")
        for index in [9, 0, 3, 8] { XCTAssertEqual(try b.open(first[index]), "a\(index)") }
        XCTAssertEqual(try b.open(later[0]), "c0")
        XCTAssertEqual(try a.open(answers[0]), "b0")
        for twice in [first[7], first[0], later[3]] { XCTAssertMeshFailure(.notAuthentic, try b.open(twice)) }
        XCTAssertEqual(try b.open(first[1]), "a1", "one that was refused changed nothing")
    }

    func testAThousandMayBeMissingAndNotOneMore() throws {
        var (a, b) = try pair()
        var last = try a.seal("0")
        for number in 1...1_000 { last = try a.seal("\(number)") }
        var other = b
        XCTAssertEqual(try b.open(last), "1000")
        XCTAssertEqual(b.kept.count, 1_000)
        XCTAssertMeshFailure(.tooLarge, try other.open(a.seal("1001")))
        XCTAssertTrue(other.kept.isEmpty)
    }

    func testAnythingChangedIsNoticed() throws {
        var (a, b) = try pair()
        let envelope = try a.seal("hello")
        for index in stride(from: 0, to: envelope.data.count, by: 7) {
            var data = envelope.data
            data[index] ^= 0x10
            guard let changed = try? YapMeshEnvelope(data: data) else { continue }
            XCTAssertThrowsError(try b.open(changed), "byte \(index)")
        }
        XCTAssertEqual(try b.open(envelope), "hello")
    }

    func testAnotherDeviceOfTheSamePersonOpensNothing() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        try a.say("for the iPhone", to: ben)
        let data = try XCTUnwrap(a.room.store.db.first("SELECT bytes FROM envelopes WHERE op IS NOT NULL") { $0.blob(0) })
        let envelope = try YapMeshEnvelope(data: data), other = try ben.keys(.mac)
        XCTAssertFalse(envelope.isRouted(to: other.deviceID))
        let ends = YapMeshEnds(
            identity: ada.card.identityKey, device: a.keys.deviceID, otherIdentity: ben.card.identityKey, otherDevice: other.deviceID)
        var ratchet = try YapMeshRatchet(
            answering: ends, opening: XCTUnwrap(envelope.opening).key, theirBox: a.keys.certificate.boxPublicKey,
            myBox: other.certificate.boxPublicKey, agree: { try YapMesh.bytes(other.agree(with: $0)) })
        XCTAssertNotEqual(ratchet.id, envelope.header.session)
        XCTAssertThrowsError(try ratchet.open(
            envelope.header, envelope.body, associated: envelope.associated(ends), agree: { try YapMesh.bytes(other.agree(with: $0)) },
            kept: { _, _ in nil }))
    }

    func testWhatIsKeptOfASessionIsAllOfIt() throws {
        var (a, b) = try pair()
        for number in 0..<5 {
            _ = try b.open(a.seal("\(number)"))
            _ = try a.open(b.seal("\(number)"))
            a.ratchet = try YapMeshRatchet(data: a.ratchet.data)
            b.ratchet = try YapMeshRatchet(data: b.ratchet.data)
        }
        XCTAssertFalse("\(a.ratchet)".contains(a.ratchet.id.hex))
        XCTAssertEqual("\(a.ratchet)", "YapMeshRatchet(redacted)")
        XCTAssertMeshFailure(.malformed, try YapMeshRatchet(data: a.ratchet.data.dropLast()))
    }

    // MARK: Between two stores

    func testBothBeginAtOnce() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        try a.say("from Ada", to: ben)
        try b.say("from Ben", to: ada)
        try YapMeshBench.meet(a, b)
        XCTAssertEqual(Set(try a.texts(ben)), ["from Ada", "from Ben"])
        XCTAssertEqual(try a.order(ben), try b.order(ada))
        XCTAssertEqual(try a.count("SELECT COUNT(*) FROM sessions"), 2)
        XCTAssertEqual(try b.count("SELECT COUNT(*) FROM sessions"), 2)
        XCTAssertEqual(
            try a.room.store.sendingRatchet(to: b.keys.deviceID)?.id, try b.room.store.sendingRatchet(to: a.keys.deviceID)?.id)
        for number in 0..<4 {
            try a.say("a\(number)", to: ben)
            try b.say("b\(number)", to: ada)
            try YapMeshBench.meet(a, b)
        }
        XCTAssertEqual(try a.order(ben), try b.order(ada))
        XCTAssertEqual(try a.texts(ben).count, 10)
    }

    /// The other device has lost its sessions: it says that it cannot open this, and gets it again.
    func testASessionThatWasLostIsBegunAgain() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        try a.say("one", to: ben)
        try b.say("two", to: ada)
        try YapMeshBench.meet(a, b)
        try b.room.store.db.execute("DELETE FROM sessions")
        for text in ["three", "four", "five"] { try a.say(text, to: ben) }
        try YapMeshBench.meet(a, b)
        XCTAssertEqual(try b.texts(ada).suffix(3), ["three", "four", "five"])
        XCTAssertTrue(try a.messages(ben).filter(\.isMine).allSatisfy(\.isDelivered))
        XCTAssertEqual(try a.order(ben), try b.order(ada))
    }

    /// However often it is sealed anew, that device cannot open it.
    func testSomethingThatIsRefusedAgainAndAgainIsNotSentForEver() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        let id = try a.say("hopeless", to: ben)
        for _ in 0..<10 {
            for (envelope, session) in try a.room.store.db.all(
                "SELECT id, session FROM envelopes WHERE bytes IS NOT NULL AND op IS NOT NULL", [], { ($0.blob(0), $0.blob(1)) }) {
                let reset = try YapMeshReset(session: session, envelope: envelope, at: a.clock.now, keys: b.keys)
                let link = try a.room.begin(b.peer(), over: .lan)
                _ = try a.room.handle(
                    .slip(YapMeshSlip(kind: .reset, toward: ada.card.identityKey, data: reset.data)), link)
            }
        }
        XCTAssertEqual(try a.messages(ben).first { $0.id == id }?.state, .notSent(.refused))
        XCTAssertEqual(try a.count("SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL AND op IS NOT NULL"), 0)
    }

    /// The numbers of a chain end one before the last there is, on this side as on the other.
    func testAChainThatIsUsedUpIsClosedOnBothSides() throws {
        var (a, b) = try pair()
        XCTAssertEqual(try b.open(a.seal("one")), "one")
        // sent (4) ‖ received (4) ‖ previous (4), at the end.
        func usedUp(_ ratchet: YapMeshRatchet, sent: Bool) throws -> YapMeshRatchet {
            var data = ratchet.data
            let start = data.count - (sent ? 12 : 8)
            data.replaceSubrange(start..<start + 4, with: Data(repeating: 0xFF, count: 4))
            return try YapMeshRatchet(data: data)
        }
        let next = try a.seal("two")
        a.ratchet = try usedUp(a.ratchet, sent: true)
        XCTAssertMeshFailure(.closed, try a.seal("three"))
        b.ratchet = try usedUp(b.ratchet, sent: false)
        let before = b.ratchet, header = YapMeshRatchetHeader(session: next.header.session, key: next.header.key, previous: 0, number: .max)
        XCTAssertMeshFailure(.closed, try b.ratchet.open(
            header, next.body, associated: next.associated(b.ends.reversed), agree: b.agree, kept: { _, _ in nil }))
        XCTAssertEqual(b.ratchet, before)
    }
}
