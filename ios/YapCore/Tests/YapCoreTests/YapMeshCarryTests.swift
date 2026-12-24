import XCTest
@testable import YapCore
@testable import YapMesh

/// A message that goes by way of devices that cannot read it.
final class YapMeshCarryTests: XCTestCase {
    private struct Four {
        let ada, ben: YapMeshBench.Person
        let myPhone, myMac, herMac, herPhone: YapMeshBench.Device
        var all: [YapMeshBench.Device] { [myPhone, myMac, herMac, herPhone] }
    }

    /// Everybody has met once, so all know each other's devices.
    private func four() throws -> Four {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock()
        let four = Four(
            ada: ada, ben: ben, myPhone: try .init(self, ada, [ben], clock: clock), myMac: try .init(self, ada, [ben], clock: clock, kind: .mac),
            herMac: try .init(self, ben, [ada], clock: clock, kind: .mac), herPhone: try .init(self, ben, [ada], clock: clock))
        for _ in 0..<2 {
            for a in 0..<4 { for b in (a + 1)..<4 { try YapMeshBench.meet(four.all[a], four.all[b]) } }
        }
        return four
    }

    func testFromMyPhoneToHersByWayOfTwoMacs() throws {
        let four = try four()
        let id = try four.myPhone.say("I'm on the train", to: four.ben)
        XCTAssertEqual(try four.myPhone.messages(four.ben)[0].state, .waiting(on: .here))
        try YapMeshBench.meet(four.myPhone, four.myMac)
        XCTAssertEqual(try four.myPhone.messages(four.ben)[0].state, .waiting(on: .ownDevice))
        XCTAssertEqual(try four.myMac.texts(four.ben), ["I'm on the train"])

        // The Mac goes on to her Mac. What it holds for her iPhone it cannot open.
        let sent = try YapMeshBench.meet(four.myMac, four.herMac)
        XCTAssertFalse(sent.contains { $0.data.range(of: Data("train".utf8)) != nil })
        XCTAssertEqual(try four.herMac.texts(four.ada), ["I'm on the train"])
        XCTAssertEqual(try four.herPhone.texts(four.ada), [])

        let last = try YapMeshBench.meet(four.herMac, four.herPhone)
        XCTAssertEqual(try four.herPhone.texts(four.ada), ["I'm on the train"])
        XCTAssertEqual(last.filter { if case .envelope(let from, _) = $0 { return from == four.ada.card.identityKey } else { return false } }.count, 1,
            "the one that my iPhone sealed, and that both Macs carried")
        XCTAssertEqual(try four.herPhone.messages(four.ada)[0].id, id)

        // And the news goes back the other way round.
        XCTAssertFalse(try four.myPhone.messages(four.ben)[0].isDelivered)
        try YapMeshBench.meet(four.herPhone, four.myPhone, kind: .peerToPeer)
        guard case .delivered(over: .peerToPeer, _) = try four.myPhone.messages(four.ben)[0].state else { return XCTFail("not delivered") }
        try YapMeshBench.meet(four.myPhone, four.myMac)
        XCTAssertTrue(try four.myMac.messages(four.ben)[0].isDelivered)
    }

    func testTheyMayMeetInAnyOrder() throws {
        let meetings = [(0, 1), (1, 2), (2, 3), (0, 3)]
        func orders(_ rest: [(Int, Int)]) -> [[(Int, Int)]] {
            rest.isEmpty ? [[]] : rest.indices.flatMap { index -> [[(Int, Int)]] in
                var others = rest
                let first = others.remove(at: index)
                return orders(others).map { [first] + $0 }
            }
        }
        for order in orders(meetings) {
            let four = try four()
            try four.myPhone.say("one", to: four.ben)
            try four.herPhone.say("two", to: four.ada)
            for round in 0..<6 {
                for (a, b) in order { try YapMeshBench.meet(four.all[a], four.all[b]) }
                if round == 0 { try four.myMac.say("three", to: four.ben) }
            }
            for (index, device) in four.all.enumerated() {
                let other = index < 2 ? four.ben : four.ada
                XCTAssertEqual(Set(try device.texts(other)), ["one", "two", "three"], "\(order), device \(index)")
                XCTAssertEqual(try device.order(other), try four.myPhone.order(four.ben), "\(order), device \(index)")
                XCTAssertTrue(try device.messages(other).filter(\.isMine).allSatisfy(\.isDelivered), "\(order), device \(index)")
                XCTAssertEqual(try device.count("SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL"), 0, "\(order), device \(index)")
            }
        }
    }

    func testAReceiptThatSomebodyElseMadeDropsNothing() throws {
        let four = try four()
        try four.myPhone.say("still on its way", to: four.ben)
        try YapMeshBench.meet(four.myPhone, four.myMac)
        let held = "SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL"
        let before = try four.myMac.count(held)
        XCTAssertEqual(before, 2)
        let ids = try four.myMac.room.store.db.all("SELECT id FROM envelopes WHERE bytes IS NOT NULL") { $0.blob(0) }

        let mallory = try YapMeshBench.Person("Mallory").keys()
        let link = try four.myMac.room.begin(four.herMac.peer(), over: .lan)
        func hand(_ data: Data) throws {
            _ = try four.myMac.room.handle(.slip(YapMeshSlip(kind: .receipt, toward: four.ada.card.identityKey, data: data)), link)
        }
        // Signed by a stranger, by nobody, and by one of her devices for what was for the other.
        try hand(YapMeshReceipt(envelopes: ids, at: four.myMac.clock.now, keys: mallory).data)
        var changed = try YapMeshReceipt(envelopes: ids, at: four.myMac.clock.now, keys: four.herPhone.keys).data
        changed[changed.count - 1] ^= 1
        try hand(changed)
        XCTAssertEqual(try four.myMac.count(held), before)
        try hand(YapMeshReceipt(envelopes: ids, at: four.myMac.clock.now, keys: four.herMac.keys).data)
        XCTAssertEqual(try four.myMac.count(held), 1)
        try YapMeshBench.meet(four.myMac, four.herPhone)
        XCTAssertEqual(try four.herPhone.texts(four.ada), ["still on its way"])
    }

    func testAContactCannotHaveThisDeviceCarryForOthers() throws {
        let four = try four(), cat = try YapMeshBench.Person("Cat").keys()
        let ends = YapMeshEnds(
            identity: four.ben.card.identityKey, device: four.herMac.keys.deviceID, otherIdentity: cat.card.identityKey,
            otherDevice: cat.deviceID)
        var ratchet = try YapMeshRatchet(
            ends: ends, theirBox: cat.certificate.boxPublicKey, agree: { try YapMesh.bytes(four.herMac.keys.agree(with: $0)) })
        let envelope = try YapMeshEnvelope.seal(
            Data("x".utf8), with: &ratchet, ends: ends, certificate: four.herMac.keys.certificate, now: four.herMac.clock.now)
        let link = try four.myMac.room.begin(four.herMac.peer(), over: .lan)
        let before = try four.myMac.count("SELECT COUNT(*) FROM envelopes")
        _ = try four.myMac.room.handle(.envelope(from: YapMeshFrame.nobody, envelope.data), link)
        XCTAssertEqual(try four.myMac.count("SELECT COUNT(*) FROM envelopes"), before)
    }

    func testTheOldestThatIsCarriedGoesFirstAndNeverOnesOwn() throws {
        let four = try four()
        four.myMac.room.limits.carriedCount = 3
        for number in 0..<5 {
            try four.myPhone.say("phone \(number)", to: four.ben)
            four.myPhone.clock.advance(1)
        }
        for number in 0..<5 { try four.myMac.say("mac \(number)", to: four.ben) }
        try YapMeshBench.meet(four.myPhone, four.myMac)
        let phone = four.herPhone.keys.deviceID
        func held(_ origin: Int) throws -> Int64 {
            try four.myMac.room.store.db.int(
                "SELECT COUNT(*) FROM envelopes WHERE origin = ?1 AND for_device = ?2 AND bytes IS NOT NULL", [.int(Int64(origin)), .blob(phone)])
        }
        XCTAssertEqual(try held(2), 3)
        XCTAssertEqual(try held(1), 5)
        // What was let go of is not taken again, and is not lost either: she gets it once she says what she has.
        try YapMeshBench.meet(four.myPhone, four.myMac)
        XCTAssertEqual(try held(2), 3)
        try YapMeshBench.meet(four.myMac, four.herPhone)
        XCTAssertEqual(try four.herPhone.texts(four.ada).count, 10)

        four.myMac.room.limits.carriedBytes = 2_000
        for number in 5..<9 { try four.myPhone.say(String(repeating: "\(number)", count: 600), to: four.ben) }
        try YapMeshBench.meet(four.myPhone, four.myMac)
        XCTAssertEqual(try held(2), 1)
    }

    func testAfterAMonthACarrierLetsGoAndTheSenderSealsAgain() throws {
        let four = try four()
        try four.myPhone.say("slow", to: four.ben)
        try YapMeshBench.meet(four.myPhone, four.myMac)
        four.myPhone.clock.advance(31 * 86_400)
        try four.myMac.room.tidy()
        XCTAssertEqual(try four.myMac.count("SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL"), 0)
        try four.myPhone.room.tidy()
        XCTAssertEqual(try four.myPhone.count("SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL AND op IS NOT NULL"), 2)
        try YapMeshBench.meet(four.myPhone, four.myMac)
        try YapMeshBench.meet(four.myMac, four.herPhone)
        XCTAssertEqual(try four.herPhone.texts(four.ada), ["slow"])
    }

    func testTenThousandMayWaitAndNoMore() throws {
        let four = try four()
        four.myPhone.room.limits.waiting = 3
        for number in 0..<3 { try four.myPhone.say("\(number)", to: four.ben) }
        XCTAssertMeshFailure(.tooManyWaiting, try four.myPhone.say("3", to: four.ben))
        try YapMeshBench.meet(four.myPhone, four.herMac)
        XCTAssertNoThrow(try four.myPhone.say("3", to: four.ben))
        XCTAssertEqual(YapMeshMailroom.Limits().waiting, 10_000)
    }

    func testWhatARemovedDeviceWritesAfterwardsCountsForNothing() throws {
        let four = try four()
        try four.myMac.say("before", to: four.ben)
        try YapMeshBench.meet(four.myMac, four.herMac)
        four.myMac.clock.advance(60)
        try four.myPhone.room.removeDevice(four.myMac.keys.deviceID)
        four.myMac.clock.advance(60)
        try four.myMac.say("after", to: four.ben)
        // Her Mac hears it before it hears that the device was removed, and her iPhone the other way round.
        try YapMeshBench.meet(four.myMac, four.herMac)
        XCTAssertEqual(try four.herMac.texts(four.ada), ["before", "after"])
        try YapMeshBench.meet(four.myPhone, four.herPhone)
        XCTAssertTrue(four.herPhone.room.isRemoved(four.myMac.keys.deviceID))
        try YapMeshBench.meet(four.myPhone, four.herMac)
        for _ in 0..<2 { try YapMeshBench.meet(four.herMac, four.herPhone) }
        XCTAssertEqual(try four.herMac.texts(four.ada), ["before"])
        XCTAssertEqual(try four.herPhone.texts(four.ada), ["before"])
        XCTAssertEqual(try four.herPhone.order(four.ada), try four.herMac.order(four.ada))
        // And nothing more is sealed for it.
        try four.herPhone.say("only for the iPhone", to: four.ada)
        XCTAssertEqual(try four.herPhone.room.store.db.int(
            "SELECT COUNT(*) FROM envelopes WHERE for_device = ?1 AND bytes IS NOT NULL", [.blob(four.myMac.keys.deviceID)]), 0)
        XCTAssertFalse(four.myPhone.room.isRemoved)
        try YapMeshBench.meet(four.myPhone, four.myMac)
        XCTAssertTrue(four.myMac.room.isRemoved, "it is told, and falls silent")
    }

    func testRostersAreTheSameHoweverTheyArePutTogether() throws {
        let ada = try YapMeshBench.Person("Ada"), now = YapMeshBench.start
        let keys = try (0..<3).map { _ in try ada.keys() }
        func entry(_ index: Int, _ state: YapMeshRoster.State, _ since: UInt64) -> YapMeshRoster.Entry {
            .init(certificate: keys[index].certificate, state: state, since: since)
        }
        let a = [entry(0, .inUse, 5), entry(1, .inUse, 9)], b = [entry(1, .removed, 30), entry(2, .inUse, 7)], c = [entry(1, .removed, 20)]
        let one = YapMeshRoster.merged(YapMeshRoster.merged(a, b), c), other = YapMeshRoster.merged(c, YapMeshRoster.merged(b, a))
        XCTAssertEqual(one, other)
        XCTAssertEqual(one.map(\.state), [.inUse, .inUse, .removed])
        XCTAssertEqual(one.last?.since, 20)
        let roster = try YapMeshRoster(entries: one, revision: 4, keys: keys[0])
        XCTAssertNil(try roster.merging(a, keys: keys[0], now: now), "nothing new, so it is not signed again")
        XCTAssertEqual(try YapMeshRoster(data: roster.data), roster)
        var forged = roster.data
        forged[forged.count - 80] ^= 1
        XCTAssertThrowsError(try YapMeshRoster(data: forged))
        let ben = try YapMeshBench.Person("Ben").keys()
        XCTAssertMeshFailure(.notAuthentic, try YapMeshRoster(entries: [.init(certificate: ben.certificate, state: .inUse, since: 1)], revision: 1, keys: keys[0]))
        XCTAssertEqual(try YapMeshRoster(
            entries: (0..<11).map { _ in .init(certificate: try ada.keys().certificate, state: .inUse, since: 1) }, revision: 1, keys: keys[0]
        ).entries.count, 8)
    }

    /// The iPhone sealed it while its certificate still held, and by the time it gets there it does not.
    func testACertificateThatHasEndedBeginsNoSession() throws {
        let day: TimeInterval = 86_400
        for late in [false, true] {
            let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock()
            let phone = try YapMeshBench.Device(self, ada, [ben], clock: clock, keys: ada.keys(lifetime: 10 * day))
            let mac = try YapMeshBench.Device(self, ada, [ben], clock: clock, kind: .mac)
            let hers = try YapMeshBench.Device(self, ben, [ada], clock: clock)
            try YapMeshBench.meet(phone, hers)
            try YapMeshBench.meet(phone, mac)
            let id = try phone.say(late ? "too late" : "in time", to: ben)
            try YapMeshBench.meet(phone, mac)
            let data = try XCTUnwrap(mac.room.store.db.first(
                "SELECT bytes FROM envelopes WHERE for_device = ?1 AND origin = 2 AND bytes IS NOT NULL ORDER BY rowid DESC",
                [.blob(hers.keys.deviceID)]) { $0.blob(0) })
            let envelope = try YapMeshEnvelope(data: data)
            XCTAssertEqual(envelope.opening?.certificate, phone.keys.certificate)
            clock.advance(late ? 11 * day : 9 * day)
            XCTAssertGreaterThan(envelope.expires, YapMesh.milliseconds(clock.now), "the envelope itself is still good")
            let link = try hers.room.begin(mac.peer(), over: .lan)
            _ = try hers.room.handle(.envelope(from: YapMeshFrame.nobody, data), link)
            XCTAssertEqual(try hers.room.store.hasOp(id), !late)
            XCTAssertEqual(try hers.count("SELECT COUNT(*) FROM sessions"), late ? 0 : 1)
            XCTAssertEqual(try hers.count("SELECT COUNT(*) FROM slips WHERE kind = \(YapMeshSlip.Kind.reset.rawValue)"), late ? 1 : 0)
            // The Mac has the message as well, and a certificate that holds.
            try YapMeshBench.meet(mac, hers)
            XCTAssertTrue(try hers.texts(ada).contains(late ? "too late" : "in time"))
        }
    }

    /// A contact who signs whatever comes to mind, for as long as they like.
    func testReceiptsForWhatNeverWasDoNotPileUp() throws {
        let four = try four(), mac = four.myMac
        try four.myPhone.say("real", to: four.ben)
        try YapMeshBench.meet(four.myPhone, mac)
        mac.room.limits.slips = 5
        mac.room.limits.tombstones = 20
        let held = try mac.count("SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL")
        XCTAssertGreaterThan(held, 0)
        let before = try mac.count("SELECT COUNT(*) FROM envelopes")
        let toOthers = try mac.count("SELECT COUNT(*) FROM slips WHERE toward <> X'\(four.ada.card.identityKey.hex)'")
        let link = try mac.room.begin(four.herMac.peer(), over: .lan)
        var last: [Data] = []
        for number in 0..<30 {
            last = (0..<7).map { _ in YapMesh.randomBytes(YapMeshEnvelope.idBytes) }
            // From both of her devices: it is counted by person.
            let keys = number.isMultiple(of: 2) ? four.herMac.keys : four.herPhone.keys
            let receipt = try YapMeshReceipt(envelopes: last, at: mac.clock.now, keys: keys)
            _ = try mac.room.handle(.slip(YapMeshSlip(kind: .receipt, toward: four.ada.card.identityKey, data: receipt.data)), link)
        }
        XCTAssertEqual(try mac.count("SELECT COUNT(*) FROM slips WHERE toward = X'\(four.ada.card.identityKey.hex)'"), 5)
        XCTAssertEqual(try mac.count("SELECT COUNT(*) FROM slips WHERE toward <> X'\(four.ada.card.identityKey.hex)'"), toOthers)
        XCTAssertLessThanOrEqual(try mac.count("SELECT COUNT(*) FROM envelopes"), before + 20)
        XCTAssertEqual(try mac.count("SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL"), held, "what is really on its way stays")
        for id in last {
            XCTAssertEqual(try mac.room.store.db.int("SELECT COUNT(*) FROM envelopes WHERE id = ?1", [.blob(id)]), 1, "the oldest go first")
        }
        // Nor do envelopes that cannot be opened.
        let after = try mac.count("SELECT COUNT(*) FROM envelopes")
        let ends = YapMeshEnds(
            identity: four.ben.card.identityKey, device: four.herMac.keys.deviceID, otherIdentity: four.ada.card.identityKey,
            otherDevice: mac.keys.deviceID)
        for _ in 0..<40 {
            var ratchet = try YapMeshRatchet(
                ends: ends, theirBox: mac.keys.certificate.boxPublicKey, agree: { try YapMesh.bytes(four.herMac.keys.agree(with: $0)) })
            let envelope = try YapMeshEnvelope.seal(
                Data([1]), with: &ratchet, ends: ends, certificate: four.herMac.keys.certificate, now: mac.clock.now)
            _ = try mac.room.handle(.envelope(from: YapMeshFrame.nobody, envelope.data), link)
        }
        XCTAssertLessThanOrEqual(try mac.count("SELECT COUNT(*) FROM envelopes"), after + 20)
        XCTAssertEqual(try mac.count("SELECT COUNT(*) FROM slips WHERE toward = X'\(four.ben.card.identityKey.hex)'"), 5)
        // And it all still arrives.
        try YapMeshBench.meet(mac, four.herPhone)
        XCTAssertEqual(try four.herPhone.texts(four.ada), ["real"])
    }

    /// More of them at once than are kept: what they would have said is known all the same.
    func testAReceiptThatWasLetGoIsNotMissed() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock()
        let a = try YapMeshBench.Device(self, ada, [ben], clock: clock), b = try YapMeshBench.Device(self, ben, [ada], clock: clock)
        try YapMeshBench.meet(a, b)
        b.room.limits.slips = 5
        for number in 0..<40 { try a.say("\(number)", to: ben) }
        try YapMeshBench.meet(a, b)
        XCTAssertEqual(try b.texts(ada).count, 40)
        XCTAssertGreaterThan(try a.count("SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL"), 0, "or this shows nothing")
        XCTAssertTrue(try a.messages(ben).allSatisfy(\.isDelivered))
        // What is still held here for want of a receipt is sealed once more after a month, and then it is over.
        clock.advance(31 * 86_400)
        try a.room.tidy()
        b.room.limits.slips = 2_000
        try YapMeshBench.meet(a, b)
        XCTAssertEqual(try a.count("SELECT COUNT(*) FROM envelopes WHERE bytes IS NOT NULL"), 0)
        XCTAssertEqual(try b.texts(ada).count, 40)
    }
}
