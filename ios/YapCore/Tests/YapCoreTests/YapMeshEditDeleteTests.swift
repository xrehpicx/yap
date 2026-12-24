import XCTest
@testable import YapCore
@testable import YapMesh

/// Edit, delete, react, read, and what only one's own devices are told.
final class YapMeshEditDeleteTests: XCTestCase {
    private struct Four {
        let ada, ben: YapMeshBench.Person
        let phone, mac, theirs, theirMac: YapMeshBench.Device
        var all: [YapMeshBench.Device] { [phone, mac, theirs, theirMac] }
        func other(_ index: Int) -> YapMeshBench.Person { index < 2 ? ben : ada }
        func meetAll() throws { for _ in 0..<3 { for a in 0..<4 { for b in (a + 1)..<4 { try YapMeshBench.meet(all[a], all[b]) } } } }
    }

    private func four() throws -> Four {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock()
        let four = Four(
            ada: ada, ben: ben, phone: try .init(self, ada, [ben], clock: clock), mac: try .init(self, ada, [ben], clock: clock, kind: .mac),
            theirs: try .init(self, ben, [ada], clock: clock), theirMac: try .init(self, ben, [ada], clock: clock, kind: .mac))
        try four.meetAll()
        return four
    }

    func testTheLastEditWinsOnEveryDevice() throws {
        let four = try four(), id = try four.phone.say("On my way", to: four.ben)
        try four.meetAll()
        // Apart from each other, on both of her devices.
        try four.phone.room.edit(id, "On my way now")
        four.phone.clock.advance(5)
        try four.mac.room.edit(id, "On my way, ten minutes")
        try YapMeshBench.meet(four.phone, four.theirs)
        XCTAssertEqual(try four.theirs.texts(four.ada), ["On my way now"])
        try YapMeshBench.meet(four.mac, four.theirMac)
        try four.meetAll()
        for (index, device) in four.all.enumerated() {
            let messages = try device.messages(four.other(index))
            XCTAssertEqual(messages.map(\.words), ["On my way, ten minutes"], "an edit is not a message of its own")
            XCTAssertNotNil(messages[0].editedAt)
            XCTAssertEqual(messages[0].id, id)
        }
    }

    func testOnlyWhoeverWroteItMayChangeIt() throws {
        let four = try four(), id = try four.phone.say("mine", to: four.ben)
        try four.meetAll()
        XCTAssertMeshFailure(.gone, try four.theirs.room.edit(id, "yours"))
        XCTAssertMeshFailure(.gone, try four.theirs.room.delete(id))
        // One that does it all the same is kept in its place and does nothing.
        let chat = four.theirs.chat(four.ada)
        for (kind, rest) in [(YapMeshOpKind.edit, Data("yours".utf8)), (.delete, Data()), (.revoke, Data())] {
            _ = try four.theirs.room.change {
                try four.theirs.room.write(kind, in: chat, YapMeshAbout(id, rest).body, with: four.ada.card)
            }
        }
        try four.meetAll()
        for (index, device) in four.all.enumerated() {
            XCTAssertEqual(try device.texts(four.other(index)), ["mine"])
            XCTAssertEqual(try device.order(four.other(index)).count, 4)
        }
        XCTAssertMeshFailure(.empty, try four.phone.room.edit(id, "  "))
    }

    func testDeleteWinsOverALaterEditInEitherOrder() throws {
        for deleteFirst in [false, true] {
            let four = try four(), id = try four.phone.say("the owl flies", to: four.ben)
            try four.meetAll()
            try four.phone.room.delete(id)
            four.phone.clock.advance(60)
            try four.mac.room.edit(id, "the owl sleeps")
            // He hears of one before the other.
            for device in deleteFirst ? [four.phone, four.mac] : [four.mac, four.phone] { try YapMeshBench.meet(device, four.theirs) }
            XCTAssertEqual(try four.theirs.messages(four.ada).map(\.removal), [.deleted])
            try four.meetAll()
            for (index, device) in four.all.enumerated() {
                XCTAssertEqual(try device.messages(four.other(index)).map(\.body), [.removed(.deleted, nil)])
                XCTAssertEqual(try device.order(four.other(index)), try four.phone.order(four.ben))
                XCTAssertEqual(try device.count("SELECT COUNT(*) FROM ops WHERE kind IN (1, 3) AND stripped = 0"), 0, "neither says anything any more")
            }
            XCTAssertMeshFailure(.gone, try four.phone.room.edit(id, "back"))
        }
    }

    func testTheWordsAreGoneFromTheFileItsLogAndItsFreePages() throws {
        let four = try four(), id = try four.phone.say(String(repeating: "the owl flies at midnight ", count: 300), to: four.ben)
        try four.phone.room.edit(id, "the owl sleeps")
        try four.phone.room.react(id, "🦉")
        try four.meetAll()
        for device in four.all {
            device.room.store.checkpoint()
            func pieces() throws -> [Data] {
                try ["signed_sealed FROM ops", "body_sealed FROM messages", "emoji_sealed FROM reactions"].flatMap {
                    try device.room.store.db.all("SELECT \($0)") { $0.blob(0) }
                }.filter { $0.count >= 32 }.flatMap { [$0.prefix(24).bytes, $0.suffix(24).bytes] }
            }
            let before = Set(try pieces())
            func files() throws -> [Data] {
                try ["mesh.db", "mesh.db-wal"].map { try Data(contentsOf: device.folder.appendingPathComponent($0)) }
            }
            let there = try files()
            for piece in before { XCTAssertTrue(there.contains { $0.range(of: piece) != nil }) }
            if device === four.phone { try four.phone.room.delete(id) } else { try YapMeshBench.meet(four.phone, device) }
            let gone = before.subtracting(try pieces())
            XCTAssertGreaterThanOrEqual(gone.count, 8)
            for file in try files() { for piece in gone { XCTAssertNil(file.range(of: piece)) } }
        }
    }

    /// The id and the place are left. They do not tell whether somebody guessed the words.
    func testWhatIsLeftOfAnOpDoesNotConfirmAGuess() throws {
        let ada = try YapMeshBench.Person("Ada").keys()
        func op(_ salt: Data) throws -> YapMeshOp {
            try YapMeshOp(
                kind: .text, conversation: Data(count: 16), seq: 1, hlc: 1, depth: 1, prev: [], body: YapMeshText("yes").body, keys: ada, salt: salt)
        }
        let one = try op(YapMesh.randomBytes(16)), other = try op(YapMesh.randomBytes(16))
        XCTAssertNotEqual(one.id, other.id)
        let left = try one.stripped()
        XCTAssertEqual(left.id, one.id)
        XCTAssertTrue(left.isSigned(by: ada.certificate))
        XCTAssertLessThan(left.data.count, one.data.count - 16)
        XCTAssertNil(left.data.range(of: one.data.suffix(YapMeshOp.saltBytes + 23).prefix(16).bytes), "the salt is gone as well")
    }

    func testOneReactionOfEachPerson() throws {
        let four = try four(), id = try four.phone.say("Hello", to: four.ben)
        try four.meetAll()
        try four.theirs.room.react(id, "❤️")
        four.phone.clock.advance(1)
        try four.theirMac.room.react(id, "👍")
        try four.phone.room.react(id, "😂")
        try four.meetAll()
        for (index, device) in four.all.enumerated() {
            let reactions = try device.messages(four.other(index))[0].reactions
            XCTAssertEqual(Set(reactions.map(\.emoji)), ["👍", "😂"])
            XCTAssertEqual(reactions.first { $0.isMine }?.emoji, index < 2 ? "😂" : "👍")
        }
        four.phone.clock.advance(1)
        try four.theirs.room.react(id, nil)
        try four.meetAll()
        for (index, device) in four.all.enumerated() { XCTAssertEqual(try device.messages(four.other(index))[0].reactions.map(\.emoji), ["😂"]) }
        XCTAssertMeshFailure(.malformed, try four.phone.room.react(id, "not one"))
        try four.phone.room.delete(id)
        try four.theirs.room.react(id, "😮")
        try four.meetAll()
        for (index, device) in four.all.enumerated() {
            XCTAssertEqual(try device.messages(four.other(index))[0].reactions, [])
            XCTAssertEqual(try device.count("SELECT COUNT(*) FROM reactions"), 0)
        }
    }

    // MARK: - Read

    func testReadIsToldToBothAndToOnesOwnOtherDevice() throws {
        let four = try four()
        for text in ["one", "two"] { try four.phone.say(text, to: four.ben) }
        try four.meetAll()
        let list = try four.theirMac.room.store.conversations(me: four.ben.card.identityKey)
        XCTAssertEqual(list.map(\.unreadCount), [2])
        XCTAssertEqual(try four.theirs.messages(four.ada).map(\.isUnread), [true, true])
        try four.theirs.room.markRead(four.theirs.chat(four.ada))
        try four.meetAll()
        XCTAssertEqual(try four.theirMac.room.store.conversations(me: four.ben.card.identityKey).map(\.unreadCount), [0])
        for device in [four.phone, four.mac] {
            for message in try device.messages(four.ben) { guard case .read = message.state else { return XCTFail("\(String(describing: message.state))") } }
        }
        // Nothing new, so nothing is said.
        let count = try four.theirs.order(four.ada).count
        try four.theirs.room.markRead(four.theirs.chat(four.ada))
        XCTAssertEqual(try four.theirs.order(four.ada).count, count)
    }

    /// Written earlier on the Mac, and brought later: nobody has seen it, whatever its time says.
    func testWhatCameAfterItWasReadIsNotRead() throws {
        let four = try four()
        let early = try four.mac.say("from the Mac, early", to: four.ben)
        four.phone.clock.advance(60)
        let late = try four.phone.say("from the iPhone, later", to: four.ben)
        try YapMeshBench.meet(four.phone, four.theirs)
        try four.theirs.room.markRead(four.theirs.chat(four.ada))
        try four.meetAll()
        let mine = try four.phone.messages(four.ben)
        XCTAssertEqual(mine.map(\.id), [early, late])
        guard case .read = mine[1].state, case .delivered = mine[0].state else { return XCTFail("\(mine.map(\.state))") }
        XCTAssertEqual(try four.theirs.messages(four.ada).map(\.isUnread), [true, false])
        XCTAssertEqual(try four.theirs.room.store.conversations(me: four.ben.card.identityKey)[0].unreadCount, 1)
    }

    // MARK: - Only for oneself

    func testPinMuteAndDraftGoToOnesOwnDevicesAndNobodyElse() throws {
        let four = try four()
        try four.phone.say("hi", to: four.ben)
        try four.meetAll()
        let chat = four.phone.chat(four.ben), before = try four.phone.order(four.ben)
        try four.phone.room.setPinned(chat, true)
        try four.phone.room.setMuted(chat, true)
        try four.phone.room.keepDraft("let's do", in: chat)
        try four.phone.room.keepDraft("let's do the lake", in: chat)
        try four.phone.room.tellDraft(chat)
        let said = try YapMeshBench.meet(four.phone, four.theirs)
        XCTAssertFalse(said.contains { if case .envelope = $0 { return true } else { return false } })
        try four.meetAll()
        for device in [four.phone, four.mac] {
            let list = try device.room.store.conversations(me: four.ada.card.identityKey)
            XCTAssertEqual(list.map(\.isPinned), [true])
            XCTAssertEqual(list.map(\.isMuted), [true])
            XCTAssertEqual(list.map(\.draft), ["let's do the lake"])
        }
        for device in [four.theirs, four.theirMac] {
            let list = try device.room.store.conversations(me: four.ben.card.identityKey)
            XCTAssertEqual([list[0].isPinned, list[0].isMuted, !list[0].draft.isEmpty], [false, false, false])
            XCTAssertEqual(try device.count("SELECT COUNT(*) FROM ops WHERE kind = 9"), 0)
        }
        XCTAssertEqual(try four.phone.order(four.ben), before, "it is nowhere in the chat")
        // The later one wins, and an old draft holds no words any more.
        four.phone.clock.advance(5)
        try four.mac.room.setMuted(chat, false)
        try four.mac.room.keepDraft("", in: chat)
        try four.mac.room.tellDraft(chat)
        try four.meetAll()
        for device in [four.phone, four.mac] {
            let list = try device.room.store.conversations(me: four.ada.card.identityKey)
            XCTAssertEqual([list[0].isMuted, list[0].draft.isEmpty], [false, true])
            XCTAssertEqual(try device.count("SELECT COUNT(*) FROM ops WHERE kind = 9 AND stripped = 1"), 1)
        }
    }

    func testFiveChatsMayBePinned() throws {
        let ada = try YapMeshBench.Person("Ada"), others = try (0..<6).map { try YapMeshBench.Person("P\($0)") }
        let device = try YapMeshBench.Device(self, ada, others)
        for other in others {
            try device.say("hi", to: other)
            device.clock.advance(1)
        }
        for other in others.prefix(5) { try device.room.setPinned(device.chat(other), true) }
        XCTAssertMeshFailure(.tooManyPinned, try device.room.setPinned(device.chat(others[5]), true))
        XCTAssertNoThrow(try device.room.setPinned(device.chat(others[0]), true))
        try device.room.setPinned(device.chat(others[0]), false)
        try device.room.setPinned(device.chat(others[5]), true)
        XCTAssertEqual(try device.room.store.conversations(me: ada.card.identityKey).map(\.title), ["P5", "P4", "P3", "P2", "P1", "P0"])
    }

    func testDeletedForMeIsGoneOnMyDevicesAndStaysOnTheirs() throws {
        let four = try four()
        let mine = try four.phone.say("mine", to: four.ben), theirs = try four.theirs.say("theirs", to: four.ada)
        try four.meetAll()
        for id in [mine, theirs] { try four.phone.room.hide(id) }
        try four.meetAll()
        for device in [four.phone, four.mac] {
            XCTAssertEqual(try device.texts(four.ben), [])
            XCTAssertEqual(try device.room.store.conversations(me: four.ada.card.identityKey), [])
            XCTAssertEqual(try device.count("SELECT COUNT(*) FROM ops WHERE kind = 1 AND stripped = 0"), 0)
        }
        XCTAssertEqual(Set(try four.theirs.texts(four.ada)), ["mine", "theirs"])
        XCTAssertEqual(try four.theirs.order(four.ada), try four.phone.order(four.ben))
    }

    /// Hers is on its way still. She does not want to see it any more, and he is to get it.
    func testDeletedForMeStillGoesToWhomItWasSentTo() throws {
        let four = try four(), id = try four.phone.say("on its way", to: four.ben)
        try four.phone.room.hide(id)
        XCTAssertEqual(try four.phone.texts(four.ben), [])
        try YapMeshBench.meet(four.phone, four.theirs)
        XCTAssertEqual(try four.theirs.texts(four.ada), ["on its way"])
        try four.phone.room.tidy()
        XCTAssertEqual(try four.phone.count("SELECT COUNT(*) FROM ops WHERE kind = 1 AND stripped = 0"), 0, "and then it goes here too")
    }

    /// His new iPad meets her first, who has deleted it for herself. He gets the words from his Mac.
    func testAPlaceWithoutWordsIsFilledByWhoeverHasThem() throws {
        let four = try four(), id = try four.theirs.say("the owl flies", to: four.ada)
        try four.theirs.room.edit(id, "the owl sleeps")
        try four.meetAll()
        try four.phone.room.hide(id)
        let iPad = try YapMeshBench.Device(self, four.ben, [four.ada], clock: four.phone.clock, kind: .iPad)
        try YapMeshBench.meet(iPad, four.phone)
        XCTAssertEqual(try iPad.messages(four.ada).map(\.removal), [.missing])
        try YapMeshBench.meet(iPad, four.theirMac)
        XCTAssertEqual(try iPad.texts(four.ada), ["the owl sleeps"])
        XCTAssertEqual(try iPad.order(four.ada), try four.theirs.order(four.ada))
        // Deleted for everybody it does not come back that way.
        try four.theirs.room.delete(id)
        try YapMeshBench.meet(four.theirs, iPad)
        try YapMeshBench.meet(iPad, four.theirMac)
        XCTAssertEqual(try iPad.messages(four.ada).map(\.removal), [.deleted])
    }

    func testAChatThatWasDeletedComesBackWithTheNextMessage() throws {
        let four = try four()
        for text in ["one", "two"] { try four.phone.say(text, to: four.ben) }
        try four.theirs.share(Data(count: 2_000), to: four.ada)
        try four.meetAll()
        try four.mac.room.clear(four.mac.chat(four.ben))
        try four.meetAll()
        for device in [four.phone, four.mac] {
            XCTAssertEqual(try device.room.store.conversations(me: four.ada.card.identityKey), [])
            XCTAssertEqual(device.files, [])
        }
        XCTAssertEqual(try four.theirs.messages(four.ada).count, 3)
        try four.theirs.say("still there?", to: four.ada)
        try four.meetAll()
        for device in [four.phone, four.mac] { XCTAssertEqual(try device.texts(four.ben), ["still there?"]) }
        // A new device of hers does not bring back what she deleted.
        let new = try YapMeshBench.Device(self, four.ada, [four.ben], clock: four.phone.clock, kind: .iPad)
        for device in [four.theirs, four.mac] { try YapMeshBench.meet(new, device) }
        XCTAssertEqual(try new.texts(four.ben), ["still there?"])
    }

    // MARK: - All of it at once

    private var seeds: Range<UInt64> {
        // `YAP_MESH_SEED=186` for that one alone.
        if let one = ProcessInfo.processInfo.environment["YAP_MESH_SEED"].flatMap({ UInt64($0) }) { return one..<one + 1 }
        return 0..<(ProcessInfo.processInfo.environment["YAP_MESH_SEEDS"].flatMap { UInt64($0) } ?? 200)
    }

    /// Two people with two devices each write, edit, react, delete and read while they are apart. Once all have met, all show the same.
    func testAllDevicesEndWithTheSameWhateverWasDone() throws {
        let seeds = Array(seeds), lock = NSLock()
        var problems: [String] = []
        DispatchQueue.concurrentPerform(iterations: seeds.count) { index in
            autoreleasepool {
                guard lock.withLock({ problems.count < 5 }) else { return }
                do { if let problem = try problem(seeds[index]) { lock.withLock { problems.append("seed \(seeds[index]): \(problem)") } } } catch {
                    lock.withLock { problems.append("seed \(seeds[index]): \(error)") }
                }
            }
        }
        XCTAssertEqual(problems, [])
    }

    private func problem(_ seed: UInt64) throws -> String? {
        var generator = SeededGenerator(seed: seed)
        let people = [try YapMeshBench.Person("Ada"), try YapMeshBench.Person("Ben")]
        let devices = try (0..<4).map { index in
            try YapMeshBench.Device(
                nil, people[index / 2], [people[1 - index / 2]],
                clock: .init(YapMeshBench.start + Double.random(in: -40_000...40_000, using: &generator)), kind: index % 2 == 0 ? .iPhone : .mac)
        }
        defer {
            for device in devices {
                device.room.store.close()
                try? FileManager.default.removeItem(at: device.folder)
            }
        }
        func other(_ index: Int) -> YapMeshBench.Person { people[index < 2 ? 1 : 0] }
        for step in 0..<Int.random(in: 20...40, using: &generator) {
            let index = Int.random(in: 0..<4, using: &generator), device = devices[index]
            devices.forEach { $0.clock.advance(Double.random(in: 0...600, using: &generator)) }
            let messages = try device.messages(other(index)).filter { $0.removal == nil }
            let mine = messages.filter { $0.isMine }
            switch Int.random(in: 0..<16, using: &generator) {
            case 0..<4: try device.say("\(index).\(step)", to: other(index))
            case 4: try device.share(Data(repeating: UInt8(step), count: Int.random(in: 0...80_000, using: &generator)), to: other(index))
            case 5, 6:
                if let one = mine.filter({ $0.media == nil }).randomElement(using: &generator) { try device.room.edit(one.id, "edit \(index).\(step)") }
            case 7: if let one = mine.randomElement(using: &generator) { try device.room.delete(one.id) }
            case 8: if let one = messages.randomElement(using: &generator) { try device.room.react(one.id, ["❤️", "👍", nil].randomElement(using: &generator)!) }
            case 9: if let one = messages.randomElement(using: &generator) { try device.room.hide(one.id) }
            case 10: try device.reopen()
            case 11: if !messages.isEmpty { try device.room.markRead(device.chat(other(index))) }
            default:
                let with = (index + Int.random(in: 1..<4, using: &generator)) % 4
                let loss = Bool.random(using: &generator) ? 0 : Double.random(in: 0..<0.3, using: &generator)
                try YapMeshBench.meet(
                    device, devices[with], limit: Bool.random(using: &generator) ? Int.max : Int.random(in: 1..<40, using: &generator),
                    loses: { _ in Double.random(in: 0..<1, using: &generator) < loss })
            }
        }
        for _ in 0..<4 { for a in 0..<4 { for b in (a + 1)..<4 { try YapMeshBench.meet(devices[a], devices[b]) } } }
        struct Seen: Equatable {
            let id: Data, body: String, reactions: [String], isUnread: Bool
        }
        func seen(_ index: Int) throws -> [Seen] {
            try devices[index].messages(other(index)).map { message in
                Seen(
                    id: message.id, body: message.removal.map { "\($0)" } ?? message.media.map { "file \($0.standing)" } ?? message.words,
                    reactions: message.reactions.map { "\($0.author)\($0.emoji)" }.sorted(), isUnread: message.isUnread)
            }
        }
        let order = try devices[0].order(other(0))
        for index in 1..<4 where try devices[index].order(other(index)) != order { return "device \(index) has another order" }
        for (a, b) in [(0, 1), (2, 3)] {
            let one = try seen(a), two = try seen(b)
            if one != two { return "\(a) and \(b): \(zip(one, two).first { $0 != $1 }.map { "\($0)" } ?? "\(one.count), \(two.count)")" }
        }
        // What nobody has deleted for themselves is the same for both people.
        let ada = try seen(0), ben = try seen(2), shared = Set(ada.map(\.id)).intersection(ben.map(\.id))
        for id in shared {
            let one = ada.first { $0.id == id }!, two = ben.first { $0.id == id }!
            if one.body != two.body || one.reactions != two.reactions { return "\(one) and \(two)" }
        }
        for (index, device) in devices.enumerated() {
            if try device.count("SELECT COUNT(*) FROM parked") != 0 { return "device \(index) still waits for something" }
            if try device.count("SELECT COUNT(*) FROM refusals") != 0 { return "device \(index) had something refused" }
            if try device.count("SELECT COUNT(*) FROM messages WHERE hidden = 0 AND removed = 4") != 0 { return "device \(index) lacks words" }
            if try device.files.count != Int(device.count("SELECT COUNT(*) FROM attachments WHERE have > 0")) { return "device \(index) has files nobody knows" }
        }
        return nil
    }

    /// Something about a message that is not here yet, written without naming it as what came before. It is kept, and
    /// counts once the message is here.
    func testWhatWasSaidOfAMessageBeforeItCameCountsOnceItIsHere() throws {
        for (kind, rest) in [(YapMeshOpKind.delete, Data()), (.revoke, Data()), (.edit, Data("changed".utf8)), (.reaction, Data("👍".utf8))] {
            let four = try four(), isMedia = kind == .revoke, chat = four.theirs.chat(four.ada)
            // On her iPhone, which nobody meets for now.
            let id = isMedia ? try four.phone.share(Data(count: 900), to: four.ben) : try four.phone.say("first", to: four.ben)
            // Her Mac has not heard of it, and speaks of it.
            _ = try four.mac.room.change { try four.mac.room.write(kind, in: chat, YapMeshAbout(id, rest).body, with: four.ben.card) }
            // So does somebody who did not write it. That never counts.
            if kind == .delete || kind == .edit {
                let other = isMedia ? "" : "not yours"
                _ = try four.theirMac.room.change {
                    try four.theirMac.room.write(.edit, in: chat, YapMeshAbout(id, Data(other.utf8)).body, with: four.ada.card)
                }
            }
            try YapMeshBench.meet(four.mac, four.theirs)
            XCTAssertEqual(try four.theirs.messages(four.ada).count, 0)
            try four.meetAll()
            for (index, device) in four.all.enumerated() {
                let messages = try device.messages(four.other(index)), what = "\(kind.rawValue), device \(index)"
                XCTAssertEqual(messages.count, 1, what)
                switch kind {
                case .delete, .revoke:
                    XCTAssertEqual(messages.first?.removal, kind == .delete ? .deleted : .takenBack, what)
                    XCTAssertEqual(device.files, [], what)
                    XCTAssertEqual(try device.count("SELECT COUNT(*) FROM attachments"), 0, what)
                    XCTAssertEqual(try device.count("SELECT COUNT(*) FROM messages WHERE unread = 1 OR body_sealed IS NOT NULL"), 0, what)
                case .edit: XCTAssertEqual(messages.first?.words, "changed", what)
                default: XCTAssertEqual(messages.first?.reactions.map(\.emoji), ["👍"], what)
                }
            }
        }
    }
}
