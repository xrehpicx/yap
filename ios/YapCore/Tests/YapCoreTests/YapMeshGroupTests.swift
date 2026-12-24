import XCTest
@testable import YapCore
@testable import YapMesh

/// Groups: from hand to hand, nothing twice, and nothing to somebody who may not read it.
final class YapMeshGroupTests: XCTestCase {
    private struct Circle {
        let clock: YapMeshBench.Clock
        let ada, ben, cat, dan: YapMeshBench.Person
        /// Ada knows everybody, and everybody knows only her.
        let a, b, c, d: YapMeshBench.Device
    }

    private func circle() throws -> Circle {
        let clock = YapMeshBench.Clock(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let cat = try YapMeshBench.Person("Cat"), dan = try YapMeshBench.Person("Dan")
        return Circle(
            clock: clock, ada: ada, ben: ben, cat: cat, dan: dan, a: try .init(self, ada, [ben, cat, dan], clock: clock),
            b: try .init(self, ben, [ada], clock: clock), c: try .init(self, cat, [ada], clock: clock), d: try .init(self, dan, [ada], clock: clock))
    }

    private func isPost(_ frame: YapMeshFrame) -> Bool { if case .post = frame { return true } else { return false } }

    private func messages(_ device: YapMeshBench.Device, _ group: Data) throws -> [YapMeshMessage] {
        try device.room.store.messages(group, me: device.person.card.identityKey, limit: 10_000)
    }

    /// Without what happened.
    private func texts(_ device: YapMeshBench.Device, _ group: Data) throws -> [String] {
        try messages(device, group).compactMap { if case .text(let text) = $0.body { return text } else { return nil } }
    }

    private func events(_ device: YapMeshBench.Device, _ group: Data) throws -> [YapMeshEvent] {
        try messages(device, group).compactMap { if case .event(let event) = $0.body { return event } else { return nil } }
    }

    private func group(_ device: YapMeshBench.Device, _ id: Data) throws -> YapMeshGroup? {
        try device.room.store.conversations(me: device.person.card.identityKey).first { $0.id == id }?.group
    }

    @discardableResult
    private func say(_ text: String, _ device: YapMeshBench.Device, _ group: Data, replyTo: Data? = nil) throws -> Data {
        device.clock.advance(1)
        return try device.room.send(text, to: group, replyTo: replyTo)
    }

    private func heads(_ device: YapMeshBench.Device, _ group: Data) throws -> [Data] {
        try device.room.store.logs(of: group).flatMap { try device.room.store.heads($0.id).map(\.id) }.sorted { $0.hex < $1.hex }
    }

    // MARK: From hand to hand

    /// Ada goes home, and Ben and Cat, who are no contacts of each other, go on. She gets it from whichever she meets.
    func testAnybodyInItHandsOverWhatAnybodyWrote() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        let first = try say("Who brings the tent?", all.a, group)
        try YapMeshBench.meet(all.a, all.b)
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try events(all.b, group), [.groupJoined("Trip")])
        XCTAssertEqual(try events(all.a, group), [.groupMade("Trip")])
        let answer = try say("I do", all.b, group, replyTo: first)
        try all.c.room.joinGroup(group)
        try YapMeshBench.meet(all.b, all.c)
        try say("And I the stove", all.c, group)
        try all.b.room.react(answer, "👍")
        try YapMeshBench.meet(all.a, all.c)
        // Ben is not there: Cat handed over what he wrote, with the answer in its place.
        let read = try messages(all.a, group)
        XCTAssertEqual(try texts(all.a, group), ["Who brings the tent?", "I do", "And I the stove"])
        XCTAssertEqual(read.first { $0.id == answer }?.quote?.id, first)
        XCTAssertEqual(read.first { $0.id == answer }?.authorName, "Ben")
        XCTAssertEqual(read.first { $0.id == answer }?.author, all.ben.card.yapperID)
        XCTAssertTrue(try XCTUnwrap(read.first { $0.id == first }).isDelivered)
        try YapMeshBench.meet(all.a, all.b)
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try messages(all.c, group).first { $0.id == answer }?.reactions.map(\.emoji), ["👍"])
        for device in [all.a, all.b, all.c] { XCTAssertEqual(try heads(device, group), try heads(all.a, group)) }
    }

    func testWhoHasItAllSaysOneHashAndNothingElse() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
        for number in 0..<30 { try say("\(number)", all.a, group) }
        let first = try YapMeshBench.meet(all.a, all.b).filter(isPost).count
        XCTAssertEqual(first, 31, "each once, with the manifest")
        let again = try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(again.filter(isPost).count, 0)
        XCTAssertFalse(again.contains { if case .groupKnown = $0 { return true } else { return false } })
        XCTAssertTrue(again.contains { if case .tips(let tips) = $0 { return tips.count == 1 } else { return false } })
        // Nothing of it can be read on its way but by whoever has the key.
        try say("the owl flies at midnight", all.a, group)
        for frame in try YapMeshBench.meet(all.a, all.b) { XCTAssertNil(frame.data.range(of: Data("owl".utf8))) }
        XCTAssertEqual(try texts(all.b, group).last, "the owl flies at midnight")
    }

    func testALongWhileApartGoesPageByPage() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
        all.a.room.limits.posts = 40
        for number in 0..<230 { try say("\(number)", all.a, group) }
        XCTAssertEqual(try YapMeshBench.meet(all.a, all.b).filter(isPost).count, 231)
        XCTAssertEqual(try texts(all.b, group), (0..<230).map(String.init))
    }

    /// Three write, part and meet at random, with frames lost. In the end all have the same.
    func testAllEndWithTheSameWhateverWayItCame() throws {
        for seed in 0..<40 as Range<UInt64> {
            var generator = SeededGenerator(seed: seed)
            let all = try circle(), devices = [all.a, all.b, all.c], group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
            for other in [all.b, all.c] { try YapMeshBench.meet(all.a, other) }
            for device in [all.b, all.c] { try device.room.joinGroup(group) }
            var sent = 0
            for _ in 0..<20 {
                let index = Int.random(in: 0..<3, using: &generator)
                if Bool.random(using: &generator) {
                    try say("\(sent)", devices[index], group)
                    sent += 1
                } else {
                    let loss = Double.random(in: 0..<0.3, using: &generator), limit = Int.random(in: 3..<60, using: &generator)
                    try YapMeshBench.meet(
                        devices[index], devices[(index + 1) % 3], limit: limit, loses: { _ in Double.random(in: 0..<1, using: &generator) < loss })
                }
            }
            for _ in 0..<2 { for (x, y) in [(0, 1), (1, 2), (0, 2)] { try YapMeshBench.meet(devices[x], devices[y]) } }
            let want = try messages(devices[0], group).map(\.id)
            XCTAssertEqual(try texts(devices[0], group).count, sent, "seed \(seed)")
            for device in devices {
                XCTAssertEqual(try messages(device, group).map(\.id), want, "seed \(seed)")
                XCTAssertEqual(try device.count("SELECT COUNT(*) FROM parked"), 0, "seed \(seed)")
            }
        }
    }

    /// One link that stays up, as in a room: each writes in turn, and whatever crosses on its way.
    func testALinkThatStaysUpNeverStalls() throws {
        for seed in 0..<60 as Range<UInt64> {
            var generator = SeededGenerator(seed: seed)
            let all = try circle(), devices = [all.a, all.b], group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
            let links = [try all.a.room.begin(all.b.peer(), over: .lan), try all.b.room.begin(all.a.peer(), over: .lan)]
            var toward: [[YapMeshFrame]] = [[], []], sent = 0, said = 0
            func pump() throws { for side in 0...1 { toward[1 - side] += try devices[side].room.pump(links[side]) } }
            func step(_ side: Int) throws {
                guard !toward[side].isEmpty else { return }
                said += 1
                toward[1 - side] += try devices[side].room.handle(toward[side].removeFirst(), links[side]).frames
            }
            for _ in 0..<60 {
                let side = Int.random(in: 0...1, using: &generator)
                switch Int.random(in: 0..<4, using: &generator) {
                case 0 where try devices[side].room.store.groupIDs() == [group]:
                    try say("\(sent)", devices[side], group)
                    sent += 1
                case 1: try pump()
                default: try step(side)
                }
            }
            repeat {
                try pump()
                while let side = [0, 1].first(where: { !toward[$0].isEmpty }) { try step(side) }
                try pump()
                XCTAssertLessThan(said, 5_000, "seed \(seed)")
            } while said < 5_000 && toward.contains { !$0.isEmpty }
            for device in devices { XCTAssertEqual(try texts(device, group).count, sent, "seed \(seed)") }
            XCTAssertEqual(try heads(all.a, group), try heads(all.b, group), "seed \(seed)")
        }
    }

    // MARK: Who may read what

    func testSomebodyNewBeginsWhereTheyCameIn() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
        try say("before", all.a, group)
        try YapMeshBench.meet(all.a, all.b)
        let old = try XCTUnwrap(all.a.room.store.logs(of: group).first).id
        try all.a.room.changeGroup(group, adding: [all.cat.card.identityKey])
        try say("after", all.a, group)
        let said = try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try texts(all.c, group), ["after"])
        XCTAssertEqual(try self.group(all.c, group)?.epoch, 2)
        // Not even that there was something.
        XCTAssertFalse(said.contains { $0.data.range(of: old) != nil && { if case .tips = $0 { return true } else { return false } }($0) })
        try YapMeshBench.meet(all.a, all.b)
        try all.b.room.joinGroup(group)
        try all.c.room.joinGroup(group)
        try YapMeshBench.meet(all.b, all.c)
        XCTAssertEqual(try texts(all.c, group), ["after"], "nor from anybody else")
        XCTAssertEqual(try texts(all.b, group), ["before", "after"])
        XCTAssertEqual(try events(all.b, group).last, .groupAdded(["Cat"], sharesHistory: false))
        // Asked for by name, it is not given either.
        let link = try all.a.room.begin(all.c.peer(), over: .lan)
        XCTAssertEqual(try all.a.room.handle(.groupKnown([YapMeshKnown(conversation: old, streams: [:])]), link).frames, [])
    }

    func testTheAdminMayShareWhatWasBefore() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
        try say("before", all.a, group)
        try YapMeshBench.meet(all.a, all.b)
        try say("Ben's", all.b, group)
        try YapMeshBench.meet(all.a, all.b)
        try all.a.room.changeGroup(group, adding: [all.cat.card.identityKey], sharesHistory: true)
        try say("after", all.a, group)
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try texts(all.c, group), ["before", "Ben's", "after"])
        XCTAssertEqual(try events(all.a, group).last, .groupAdded(["Cat"], sharesHistory: true))
    }

    func testWhoIsTakenOutGetsNothingMoreAndIsHeardNoMore() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        try say("one", all.a, group)
        try YapMeshBench.meet(all.a, all.b)
        try YapMeshBench.meet(all.a, all.c)
        try all.b.room.joinGroup(group)
        try all.c.room.joinGroup(group)
        try all.a.room.changeGroup(group, removing: [all.cat.card.identityKey])
        try say("without Cat", all.a, group)
        // She does not know yet, and writes. Ben has heard of it.
        try say("still here?", all.c, group)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertFalse(all.b.room.isKnown(all.cat.card.identityKey), "Ben does not look for her any more")
        XCTAssertEqual(try YapMeshBench.meet(all.b, all.c).filter(isPost).count, 0)
        XCTAssertEqual(try YapMeshBench.meet(all.a, all.c).filter(isPost).count, 0)
        XCTAssertEqual(try texts(all.c, group), ["one", "still here?"])
        XCTAssertEqual(try self.group(all.c, group)?.isOver, true, "Ada has told her")
        XCTAssertMeshFailure(.notInGroup, try say("again", all.c, group))
        for device in [all.a, all.b] { XCTAssertEqual(try texts(device, group), ["one", "without Cat"]) }
        XCTAssertEqual(try events(all.b, group).last, .groupRemoved(["Cat"]))
        // And back in: from there on, without what was said meanwhile.
        try all.a.room.changeGroup(group, adding: [all.cat.card.identityKey])
        try say("welcome back", all.a, group)
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try self.group(all.c, group)?.isOver, false)
        XCTAssertEqual(try texts(all.c, group), ["one", "still here?", "welcome back"])
    }

    /// What she wrote after she was taken out reached Ben first, before he knew.
    func testWhatWasWrittenAfterwardsCountsForNothingWhoeverHasIt() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        for other in [all.b, all.c] { try YapMeshBench.meet(all.a, other) }
        for device in [all.b, all.c] { try device.room.joinGroup(group) }
        try say("counts", all.c, group)
        try YapMeshBench.meet(all.a, all.c)
        try all.a.room.changeGroup(group, removing: [all.cat.card.identityKey])
        try say("does not", all.c, group)
        try YapMeshBench.meet(all.b, all.c)
        XCTAssertEqual(try texts(all.b, group), ["counts", "does not"])
        try YapMeshBench.meet(all.a, all.b)
        for device in [all.a, all.b] { XCTAssertEqual(try texts(device, group), ["counts"]) }
        XCTAssertEqual(try heads(all.a, group), try heads(all.b, group))
    }

    func testEveryEpochHasKeysOfItsOwn() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        try say("one", all.a, group)
        let link = try all.a.room.begin(all.c.peer(), over: .lan)
        try YapMeshBench.meet(all.a, all.c)
        func key() throws -> YapMeshSenderKey? {
            try all.a.room.store.db.first("SELECT log, state_sealed FROM sender_keys", []) { ($0.blob(0), $0.blob(1)) }
                .map { try YapMeshSenderKey(data: all.a.room.store.db.open($0.1, "sender_keys", $0.0)) }
        }
        let old = try XCTUnwrap(key())
        try all.a.room.changeGroup(group, removing: [all.cat.card.identityKey])
        XCTAssertNil(try key(), "the old one is not used again, not even for what is old")
        try say("two", all.a, group)
        let frames = try YapMeshBench.meet(all.a, all.b)
        let new = try XCTUnwrap(key())
        XCTAssertNotEqual(new.id, old.id)
        // Everything that Ben got, against the key that Cat has.
        for case .post(let data) in frames {
            var hers = old
            XCTAssertThrowsError(try hers.open(YapMeshPost(data: data)))
        }
        XCTAssertEqual(try all.a.room.handle(.tips([]), link).frames, [])
    }

    func testASenderKeyMovesOnAndNeverBack() throws {
        var mine = YapMeshSenderKey(log: Data(count: 16), device: Data(count: 16)), theirs = mine
        let posts = try (0..<5).map { try mine.seal(Data("\($0)".utf8)) }
        XCTAssertEqual(try theirs.open(posts[1]), Data("1".utf8))
        XCTAssertThrowsError(try theirs.open(posts[1]), "not twice")
        XCTAssertThrowsError(try theirs.open(posts[0]), "nor one from before")
        XCTAssertEqual(try theirs.open(posts[4]), Data("4".utf8))
        var changed = try mine.seal(Data("x".utf8)).data
        changed[60] ^= 1
        let before = theirs
        XCTAssertThrowsError(try theirs.open(YapMeshPost(data: changed)))
        XCTAssertEqual(theirs, before, "and what does not open moves nothing")
        XCTAssertEqual(try YapMeshSenderKey(data: mine.data), mine)
    }

    // MARK: Who can do what

    func testNobodyElseCanChangeWhoIsInIt() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        for other in [all.b, all.c] { try YapMeshBench.meet(all.a, other) }
        XCTAssertMeshFailure(.notInGroup, try all.b.room.changeGroup(group, removing: [all.cat.card.identityKey]))
        XCTAssertMeshFailure(.notInGroup, try all.b.room.allowScreenshots(true, in: group, with: nil))
        // Ben makes one up all the same, signed by himself, with Ada as its admin.
        let real = try XCTUnwrap(all.b.room.store.chat(group)?.manifest)
        let forged = try YapMeshManifest(
            admin: real.admin, salt: real.salt, epoch: 2, before: real.log, name: "Mine",
            members: real.members.filter { $0.card.identityKey != all.cat.card.identityKey })
        let op = try YapMeshOp(
            kind: .manifest, conversation: forged.log, seq: 1 << 32 | 1, hlc: YapMeshClock.hlc(all.clock.now), depth: 1, prev: [], body: forged.data,
            keys: all.b.keys)
        try YapMeshBench.meet(all.a, all.b)
        var key = YapMeshSenderKey(log: forged.log, device: all.b.keys.deviceID)
        let link = try all.a.room.begin(all.b.peer(), over: .lan)
        link.keys[key.id] = key
        let post = try key.seal(YapMeshContent(op: op, author: all.b.keys.certificate, peer: nil).data)
        XCTAssertFalse(try all.a.room.handle(.post(post.data), link).hasChanged)
        XCTAssertEqual(try self.group(all.a, group)?.name, "Trip")
        XCTAssertEqual(try self.group(all.a, group)?.epoch, 1)
    }

    func testAStrangerCannotPutAnybodyIntoAGroup() throws {
        let all = try circle(), mallory = try YapMeshBench.Person("Mallory")
        let m = try YapMeshBench.Device(self, mallory, [all.ben], clock: all.clock)
        _ = try m.room.makeGroup("Prize", with: [all.ben.card.identityKey])
        try YapMeshBench.meet(m, all.b)
        XCTAssertEqual(try all.b.room.store.groupIDs(), [])
    }

    /// Those who are no contacts can tell that somebody is near only once that person said yes.
    func testNobodyIsMadeKnownToStrangersBeforeTheyJoin() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try self.group(all.b, group)?.hasJoined, false)
        XCTAssertFalse(all.b.room.isKnown(all.cat.card.identityKey))
        try all.b.room.joinGroup(group)
        XCTAssertTrue(all.b.room.isKnown(all.cat.card.identityKey))
        XCTAssertFalse(all.b.room.isContact(all.cat.card.identityKey))
        XCTAssertMeshFailure(.notAContact, try all.b.say("hello", to: all.cat), "a group is no way to write to somebody alone")
        try all.b.reopen()
        XCTAssertTrue(all.b.room.isKnown(all.cat.card.identityKey))
        try all.b.room.leaveGroup(group)
        XCTAssertFalse(all.b.room.isKnown(all.cat.card.identityKey))
    }

    func testLeavingIsToldAndTheAdminGoesOnWithout() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        for other in [all.b, all.c] { try YapMeshBench.meet(all.a, other) }
        try all.b.room.leaveGroup(group)
        XCTAssertEqual(try self.group(all.b, group)?.isOver, true)
        XCTAssertMeshFailure(.notInGroup, try say("?", all.b, group))
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try self.group(all.a, group)?.members.map(\.name).sorted(), ["Ada", "Cat"])
        XCTAssertEqual(try self.group(all.a, group)?.epoch, 2)
        XCTAssertEqual(try events(all.a, group).suffix(2), [.left, .groupRemoved(["Ben"])])
        try all.a.room.leaveGroup(group)
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try self.group(all.c, group)?.isOver, true)
    }

    /// Ada's Mac gets her groups from her iPhone, and says what she read.
    func testAnotherDeviceOfOnesOwnHasItToo() throws {
        let all = try circle(), mac = try YapMeshBench.Device(self, all.ada, [all.ben, all.cat], clock: all.clock, kind: .mac)
        let group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
        try YapMeshBench.meet(all.a, mac)
        try say("from the Mac", mac, group)
        try YapMeshBench.meet(mac, all.b)
        XCTAssertEqual(try texts(all.b, group), ["from the Mac"])
        XCTAssertEqual(try messages(all.b, group).last?.isMine, false)
        try say("Hello", all.b, group)
        try YapMeshBench.meet(all.a, all.b)
        try YapMeshBench.meet(all.a, mac)
        func unread(_ device: YapMeshBench.Device) throws -> Int? {
            try device.room.store.conversations(me: all.ada.card.identityKey).first { $0.id == group }?.unreadCount
        }
        XCTAssertEqual(try unread(mac), 1)
        try all.a.room.markRead(group)
        try YapMeshBench.meet(all.a, mac)
        XCTAssertEqual(try unread(mac), 0)
        // Changed on the Mac, and the iPhone follows.
        try mac.room.changeGroup(group, name: "Lake")
        try YapMeshBench.meet(all.a, mac)
        XCTAssertEqual(try self.group(all.a, group)?.name, "Lake")
    }

    func testWhatIsDeletedInAGroupIsGoneEverywhere() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        let id = try say("a secret", all.a, group)
        for other in [all.b, all.c] { try YapMeshBench.meet(all.a, other) }
        try all.a.room.delete(id)
        for other in [all.b, all.c] {
            try YapMeshBench.meet(all.a, other)
            XCTAssertEqual(try messages(other, group).first { $0.id == id }?.removal, .deleted)
        }
        // Deleted for oneself: whoever comes by has it from somebody else.
        let other = try say("for all but Ada", all.b, group)
        try YapMeshBench.meet(all.a, all.b)
        try all.a.room.hide(other)
        XCTAssertFalse(try messages(all.a, group).contains { $0.id == other })
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try messages(all.c, group).first { $0.id == other }?.removal, .missing)
        for device in [all.b, all.c] { try device.room.joinGroup(group) }
        try YapMeshBench.meet(all.b, all.c)
        XCTAssertEqual(try texts(all.c, group), ["for all but Ada"])
        // And clearing a group does not take it apart.
        try all.b.room.clear(group)
        XCTAssertEqual(try texts(all.b, group), [])
        try say("next", all.b, group)
        XCTAssertEqual(try texts(all.b, group), ["next"])
    }

    // MARK: Under the lock

    func testNothingIsMadeUnderTheLock() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
        try YapMeshBench.meet(all.a, all.b)
        all.a.room.isLocked = { true }
        let ops = try all.a.count("SELECT COUNT(*) FROM ops")
        XCTAssertMeshFailure(.locked, try all.a.room.makeGroup("Two", with: [all.ben.card.identityKey]))
        XCTAssertMeshFailure(.locked, try say("x", all.a, group))
        XCTAssertMeshFailure(.locked, try all.a.room.changeGroup(group, adding: [all.cat.card.identityKey]))
        XCTAssertMeshFailure(.locked, try all.a.room.leaveGroup(group))
        XCTAssertMeshFailure(.locked, try all.a.room.allowScreenshots(true, in: group, with: nil))
        XCTAssertEqual(try all.a.count("SELECT COUNT(*) FROM ops"), ops)
        XCTAssertEqual(try all.a.room.store.groupIDs().count, 1)
    }

    func testNamesAndKeysOfAGroupAreNotInTheClear() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Zanzibarplan", with: [all.ben.card.identityKey])
        try YapMeshBench.meet(all.a, all.b)
        let key = try XCTUnwrap(all.a.room.store.db.first("SELECT log, state_sealed FROM sender_keys", []) { ($0.blob(0), $0.blob(1)) })
        let chain = try YapMeshSenderKey(data: all.a.room.store.db.open(key.1, "sender_keys", key.0)).chain
        for name in ["mesh.db", "mesh.db-wal"] {
            let data = try Data(contentsOf: all.a.folder.appendingPathComponent(name))
            XCTAssertNil(data.range(of: Data("Zanzibarplan".utf8)), name)
            XCTAssertNil(data.range(of: chain), name)
        }
        let shown = try XCTUnwrap(self.group(all.a, group))
        XCTAssertFalse("\(shown) \(String(reflecting: shown))".contains("Zanzibarplan"))
    }

    // MARK: Screenshots

    func testScreenshotsAreOffUntilBothAllowThem() throws {
        let all = try circle(), chat = YapMesh.conversation(all.ada.card.identityKey, all.ben.card.identityKey)
        try all.a.say("hello", to: all.ben)
        try YapMeshBench.meet(all.a, all.b)
        for device in [all.a, all.b] { XCTAssertFalse(try device.room.store.allowsScreenshots(chat)) }
        try all.a.room.allowScreenshots(true, in: chat, with: all.ben.card)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try events(all.b, chat), [.screenshotsAllowed])
        for device in [all.a, all.b] { XCTAssertFalse(try device.room.store.allowsScreenshots(chat), "one of the two is not enough") }
        try all.b.room.allowScreenshots(true, in: chat, with: all.ada.card)
        try YapMeshBench.meet(all.a, all.b)
        for device in [all.a, all.b] { XCTAssertTrue(try device.room.store.allowsScreenshots(chat)) }
        // Nobody is told of one that is allowed.
        try all.b.room.tellOfScreenshot(in: chat)
        XCTAssertEqual(try events(all.b, chat).count, 2)
        try all.a.room.allowScreenshots(false, in: chat, with: all.ben.card)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertFalse(try all.b.room.store.allowsScreenshots(chat))
        try all.b.room.tellOfScreenshot(in: chat)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertEqual(try events(all.a, chat).last, .screenshotTaken)
        XCTAssertEqual(YapMeshWords.line(.screenshotTaken, isMine: false, name: "Ben"), "Ben took a screenshot.")
        XCTAssertEqual(try all.a.room.store.conversations(me: all.ada.card.identityKey).first?.unreadCount, 1)
        XCTAssertFalse(try all.a.room.store.allowsScreenshots(Data(count: 16)), "nor in a chat nobody knows of")
    }

    func testInAGroupItsAdminDecidesAndItHoldsInTheNextEpoch() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
        try all.a.room.allowScreenshots(true, in: group, with: nil)
        try YapMeshBench.meet(all.a, all.b)
        XCTAssertTrue(try all.b.room.store.allowsScreenshots(group))
        try all.a.room.changeGroup(group, adding: [all.cat.card.identityKey])
        for other in [all.b, all.c] {
            try YapMeshBench.meet(all.a, other)
            XCTAssertTrue(try other.room.store.allowsScreenshots(group))
        }
        try all.a.room.allowScreenshots(false, in: group, with: nil)
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertFalse(try all.c.room.store.allowsScreenshots(group))
        try all.c.room.tellOfScreenshot(in: group)
        try YapMeshBench.meet(all.a, all.c)
        XCTAssertEqual(try events(all.a, group).last, .screenshotTaken)
        XCTAssertEqual(try messages(all.a, group).last?.authorName, "Cat")
    }

    // MARK: Only people who were met

    func testNobodyFromALinkAloneIsPutIntoAGroup() throws {
        let all = try circle(), cards = [all.ben, all.cat, all.dan].map(\.card)
        let keys = cards.map(\.identityKey)
        // Cat came from a link. No page is asked: this is the call itself.
        all.a.room.setContacts(cards, met: [keys[0], keys[2]])
        XCTAssertMeshFailure(.notMet, try all.a.room.makeGroup("Trip", with: [keys[0], keys[1]]))
        XCTAssertEqual(try all.a.room.store.groupIDs(), [], "not even without her")
        let group = try all.a.room.makeGroup("Trip", with: [keys[0]])
        XCTAssertMeshFailure(.notMet, try all.a.room.changeGroup(group, adding: [keys[2], keys[1]]))
        XCTAssertEqual(try self.group(all.a, group)?.epoch, 1)
        XCTAssertEqual(try self.group(all.a, group)?.members.count, 2)
        // The two compare their codes.
        all.a.room.setContacts(cards, met: Set(keys))
        try all.a.room.changeGroup(group, adding: [keys[1]])
        // Known from a link again, as after her card was added anew: she is in it, and it goes on.
        all.a.room.setContacts(cards, met: [keys[0]])
        try all.a.room.changeGroup(group, name: "Lake")
        XCTAssertEqual(try self.group(all.a, group)?.members.map(\.name).sorted(), ["Ada", "Ben", "Cat"])
        try all.a.room.changeGroup(group, removing: [keys[1]])
        XCTAssertMeshFailure(.notMet, try all.a.room.changeGroup(group, adding: [keys[1]]))
    }

    func testTheEngineHearsWhenSomebodyWasMet() async throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let yap = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: .init()))
        yap.met = []
        yap.engine.unlock()
        do {
            _ = try await yap.engine.makeGroup("Trip", with: [ben.card])
            XCTFail("made with somebody from a link")
        } catch { XCTAssertEqual(error as? YapMesh.Failure, .notMet) }
        // The same contacts, and one of them compared codes.
        yap.met = [ben.card.identityKey]
        yap.engine.refresh()
        try await eventually("made") { (try? await yap.engine.makeGroup("Trip", with: [ben.card])) != nil }
    }

    func testTrustComesFromTheContacts() throws {
        let vault = YapperVault(secrets: YapperMemorySecrets(), file: YapperFile(directory: YapMeshBench.folder(self)), kind: .iPhone, isLocked: { false })
        try vault.create(name: "Ada")
        let people = try [YapperTrust.addedViaLink, .scannedInPerson, .verifiedInPerson].map { trust -> YapperCard in
            let person = try YapMeshBench.Person(trust.label)
            _ = try vault.take(YapperShare(card: person.card), trust: trust)
            return person.card
        }
        let read = try YapMeshPeople(keys: vault.meshKeys(), contacts: vault.snapshot().book.contacts)
        XCTAssertEqual(read.contacts.count, 3)
        XCTAssertEqual(read.met, Set(people.dropFirst().map(\.identityKey)))
    }

    // MARK: Bounds

    func testWhatIsRememberedOfALinkHasAnEnd() throws {
        var recent = YapMeshRecent()
        let ids = (0..<5_000).map { YapMesh.hash("test", Data("\($0)".utf8)) }
        for (index, id) in ids.enumerated() {
            XCTAssertTrue(recent.insert(id))
            XCTAssertFalse(recent.insert(id))
            XCTAssertLessThanOrEqual(recent.count, 1_000)
            // The latest are there, whatever else is not.
            XCTAssertTrue(recent.contains(ids[max(0, index - 400)]))
        }
        XCTAssertFalse(recent.contains(ids[0]))
        let all = try circle(), link = try all.a.room.begin(all.b.peer(), over: .lan), log = Data(count: 16)
        for id in ids { _ = link.tells(YapMeshKnown(conversation: log, streams: [:]), to: id) }
        XCTAssertLessThanOrEqual(link.knownTold.count, 1_000)
        XCTAssertFalse(link.tells(YapMeshKnown(conversation: log, streams: [:]), to: ids[4_999]), "not again to the same")
    }

    /// More than is remembered, over one link: all of it comes, and once.
    func testMoreThanIsRememberedStillComesOverOneLink() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben.card.identityKey])
        for number in 0..<1_300 { try say("\(number)", all.a, group) }
        XCTAssertEqual(try YapMeshBench.meet(all.a, all.b).filter(isPost).count, 1_301)
        XCTAssertEqual(try texts(all.b, group).count, 1_300)
        XCTAssertEqual(try heads(all.a, group), try heads(all.b, group))
    }

    func testOnlyWhatIsAuthenticIsRememberedAsHandedOver() throws {
        let all = try circle(), group = try all.a.room.makeGroup("Trip", with: [all.ben, all.cat].map(\.card.identityKey))
        for other in [all.b, all.c] { try YapMeshBench.meet(all.a, other) }
        let log = try XCTUnwrap(all.a.room.store.logs(of: group).first).id, link = try all.a.room.begin(all.b.peer(), over: .lan)
        var key = YapMeshSenderKey(log: log, device: all.b.keys.deviceID)
        link.keys[key.id] = key
        func post(_ op: YapMeshOp, _ author: YapperDeviceCert) throws -> Bool {
            try all.a.room.handle(.post(key.seal(YapMeshContent(op: op, author: author, peer: nil).data).data), link).hasChanged
        }
        // Said to be Cat's, and signed by Ben.
        let prev = try all.b.room.store.heads(log).map(\.id)
        let forged = try YapMeshOp(
            kind: .text, conversation: log, seq: 1 << 32 | 1, hlc: YapMeshClock.hlc(all.clock.now), depth: 2, prev: prev,
            body: YapMeshText("hers", replyTo: nil).body, keys: all.b.keys)
        XCTAssertFalse(try post(forged, all.c.keys.certificate))
        XCTAssertFalse(link.handed.contains(forged.id))
        XCTAssertEqual(link.handed.count, 0)
        let id = try say("his", all.b, group), (real, author) = try XCTUnwrap(all.b.room.store.op(id))
        XCTAssertTrue(try post(real, author))
        XCTAssertTrue(link.handed.contains(id))
        XCTAssertEqual(try texts(all.a, group), ["his"])
    }

    func testAFrameNamesOnlySoManyChats() throws {
        func known(_ count: Int) -> [YapMeshKnown] {
            (0..<count).map { YapMeshKnown(conversation: YapMesh.hash("chat", Data("\($0)".utf8)).prefix(16).bytes, streams: [:]) }
        }
        let most = known(YapMeshFrame.maxKnownChats), more = known(YapMeshFrame.maxKnownChats + 1)
        for frame in [YapMeshFrame.known(most), .groupKnown(most)] { XCTAssertEqual(try YapMeshFrame(data: frame.data), frame) }
        for frame in [YapMeshFrame.known(more), .groupKnown(more)] { XCTAssertMeshFailure(.tooLarge, try YapMeshFrame(data: frame.data)) }
    }

    // MARK: Bytes

    func testAManifestIsWrittenOneWay() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let made = try YapMeshManifest(
            admin: ada.card.identityKey, salt: YapMesh.randomBytes(16), epoch: 1, before: Data(count: 16), name: " Trip\n", members: [
                YapMeshMember(card: ben.card, since: 1), YapMeshMember(card: ada.card, since: 1)
            ])
        XCTAssertEqual(made.name, "Trip")
        XCTAssertEqual(try YapMeshManifest(data: made.data), made)
        XCTAssertThrowsError(try YapMeshManifest(data: made.data + [0]))
        for _ in 0..<500 { XCTAssertThrowsError(try YapMeshManifest(data: Data([1]) + YapMesh.randomBytes(Int.random(in: 0...400)))) }
        XCTAssertThrowsError(try YapMeshManifest(
            admin: ada.card.identityKey, salt: YapMesh.randomBytes(16), epoch: 1, before: Data(count: 16), name: "x",
            members: [YapMeshMember(card: ben.card, since: 1)]), "its admin is always in it")
        for frame in [
            YapMeshFrame.tips([YapMeshTip(log: YapMesh.randomBytes(16), hash: YapMesh.randomBytes(16))]), .groupKey(Data([1, 2])), .post(Data([3])),
            .keyless(YapMesh.randomBytes(8)), .parting(Data([4])), .pieceWant(YapMesh.randomBytes(16), [0, 7, 9]),
            .groupKnown([YapMeshKnown(conversation: YapMesh.randomBytes(16), streams: [.init(device: YapMesh.randomBytes(16), epoch: 3): 4])])
        ] { XCTAssertEqual(try YapMeshFrame(data: frame.data), frame) }
    }
}
