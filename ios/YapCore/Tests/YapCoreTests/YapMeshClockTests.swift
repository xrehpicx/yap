import XCTest
@testable import YapCore
@testable import YapMesh

/// The order of a chat, on devices that were apart and whose clocks do not agree.
final class YapMeshClockTests: XCTestCase {
    private let now = YapMeshBench.start

    func testTheClockGoesOnFromWhatItHasSeen() {
        let mine = YapMeshClock.hlc(now)
        XCTAssertEqual(YapMeshClock.next(after: nil, now: now), mine)
        XCTAssertEqual(YapMeshClock.next(after: mine - 5, now: now), mine)
        XCTAssertEqual(YapMeshClock.next(after: mine, now: now), mine + 1)
        XCTAssertEqual(YapMeshClock.next(after: mine + 40, now: now), mine + 41)
        XCTAssertEqual(YapMeshClock.date(mine), now)
        // Somebody whose clock is a year ahead moves this one by ten minutes at most.
        let far = YapMeshClock.hlc(now.addingTimeInterval(365 * 86_400))
        XCTAssertEqual(YapMeshClock.next(after: far, now: now), YapMeshClock.hlc(now.addingTimeInterval(600)))
    }

    func testTimeDependsOnlyOnTheOpAndWhatItCameAfter() {
        XCTAssertEqual(YapMeshClock.time(hlc: 10, after: []), 10)
        XCTAssertEqual(YapMeshClock.time(hlc: 10, after: [4, 9]), 10)
        XCTAssertEqual(YapMeshClock.time(hlc: 10, after: [4, 30, 9]), 31)
        XCTAssertEqual(YapMeshClock.depth(after: []), 1)
        XCTAssertEqual(YapMeshClock.depth(after: [3, 7]), 8)
    }

    /// Applies the same ops in many orders.
    func testTheOrderIsTheSameWhateverCameFirst() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada], clock: .init(now + 40))
        try YapMeshBench.meet(a, b)
        for round in 0..<4 {
            try a.say("a\(round)", to: ben)
            try b.say("b\(round)", to: ada)
            a.clock.advance(Double(round) * 13)
            if round % 2 == 1 { try YapMeshBench.meet(a, b) }
        }
        try YapMeshBench.meet(a, b)
        let ops = try a.order(ben).map { try XCTUnwrap(a.room.store.op($0.id)) }
        XCTAssertEqual(ops.count, 8)
        var generator = SeededGenerator(seed: 7)
        for _ in 0..<12 {
            let other = try YapMeshBench.Device(self, ada, [ben], kind: .mac)
            try YapMeshBench.meet(a, other, loses: { if case .known = $0 { return true } else { return false } })
            try deliver(ops.shuffled(using: &generator).map { YapMeshContent(op: $0.op, author: $0.certificate, peer: ben.card) }, from: a, to: other)
            XCTAssertEqual(try other.order(ben), try a.order(ben))
            XCTAssertEqual(try other.texts(ben), try a.texts(ben))
            XCTAssertEqual(try other.count("SELECT COUNT(*) FROM parked"), 0)
        }
    }

    /// Seals them for `other` as the device `a` would, and hands them over one by one.
    private func deliver(_ contents: [YapMeshContent], from a: YapMeshBench.Device, to other: YapMeshBench.Device) throws {
        let ends = YapMeshEnds(
            identity: a.person.card.identityKey, device: a.keys.deviceID, otherIdentity: other.person.card.identityKey,
            otherDevice: other.keys.deviceID)
        var ratchet = try YapMeshRatchet(
            ends: ends, theirBox: other.keys.certificate.boxPublicKey, agree: { try YapMesh.bytes(a.keys.agree(with: $0)) })
        let link = try other.room.begin(a.peer(), over: .lan)
        for content in contents {
            let envelope = try YapMeshEnvelope.seal(
                content.data, with: &ratchet, ends: ends, certificate: a.keys.certificate, now: a.clock.now)
            _ = try other.room.handle(.envelope(from: a.person.card.identityKey, envelope.data), link)
        }
    }

    func testAnAnswerComesAfterWhatItAnswersWithAClockADayBehind() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben])
        let b = try YapMeshBench.Device(self, ben, [ada], clock: .init(now - 86_400))
        try YapMeshBench.meet(a, b)
        try a.say("Are you coming?", to: ben)
        try YapMeshBench.meet(a, b)
        try b.say("On my way", to: ada)
        try YapMeshBench.meet(a, b)
        try a.say("Good", to: ben)
        try YapMeshBench.meet(a, b)
        for device in [try a.texts(ben), try b.texts(ada)] { XCTAssertEqual(device, ["Are you coming?", "On my way", "Good"]) }
    }

    func testAClockADayAheadMovesOnlyItsOwnAndWhatFollows() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben])
        let b = try YapMeshBench.Device(self, ben, [ada], clock: .init(now + 86_400))
        try YapMeshBench.meet(a, b)
        try b.say("from tomorrow", to: ada)
        // Written without having seen that one.
        try a.say("today", to: ben)
        a.clock.advance(60)
        try a.say("a minute later", to: ben)
        try YapMeshBench.meet(a, b)
        try a.say("after both", to: ben)
        try YapMeshBench.meet(a, b)
        for device in [try a.texts(ben), try b.texts(ada)] {
            XCTAssertEqual(device, ["today", "a minute later", "from tomorrow", "after both"])
        }
        XCTAssertEqual(try a.messages(ben)[0].date, now)
    }

    func testAnOpThatLiesAboutItsPlaceIsNotTaken() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Device(self, ada, [ben]), b = try YapMeshBench.Device(self, ben, [ada])
        try YapMeshBench.meet(a, b)
        let epoch = try b.room.store.epoch(), chat = a.chat(ben)
        func op(seq: UInt64, depth: UInt64, chat: Data) throws -> YapMeshContent {
            YapMeshContent(
                op: try YapMeshOp(
                    kind: .text, conversation: chat, seq: epoch + seq, hlc: YapMeshClock.hlc(now), depth: depth, prev: [],
                    body: YapMeshText("x").body, keys: b.keys), author: b.keys.certificate, peer: nil)
        }
        let stranger = try YapMeshBench.Person("Cat")
        let elsewhere = YapMesh.conversation(ben.card.identityKey, stranger.card.identityKey)
        try deliver([op(seq: 1, depth: 9, chat: chat), op(seq: 5, depth: 1, chat: chat), op(seq: 1, depth: 1, chat: elsewhere)], from: b, to: a)
        XCTAssertEqual(try a.texts(ben), [])
        XCTAssertEqual(try a.count("SELECT COUNT(*) FROM slips"), 0, "nobody is told that it arrived")
        try deliver([op(seq: 1, depth: 1, chat: chat)], from: b, to: a)
        XCTAssertEqual(try a.texts(ben), ["x"])
    }
}

/// The same numbers every time.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
