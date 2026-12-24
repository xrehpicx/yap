import XCTest
@testable import YapCore
@testable import YapMesh

/// What somebody sends stays theirs: it goes when they say so, or when its time is over, on every device.
final class YapMeshOwnershipTests: XCTestCase {
    private let words = "bring the tripod if you can find it"

    private struct Four {
        let ada, ben: YapMeshBench.Person
        let clock: YapMeshBench.Clock
        let mine: [YapMeshBench.Device], theirs: [YapMeshBench.Device]
        var all: [YapMeshBench.Device] { mine + theirs }
        func other(_ device: YapMeshBench.Device) -> YapMeshBench.Person { mine.contains { $0 === device } ? ben : ada }
        func meetAll() throws { for _ in 0..<2 { for a in 0..<4 { for b in (a + 1)..<4 { try YapMeshBench.meet(all[a], all[b]) } } } }
    }

    private func four() throws -> Four {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock()
        let four = Four(
            ada: ada, ben: ben, clock: clock,
            mine: [try .init(self, ada, [ben], clock: clock), try .init(self, ada, [ben], clock: clock, kind: .mac)],
            theirs: [try .init(self, ben, [ada], clock: clock), try .init(self, ben, [ada], clock: clock, kind: .mac)])
        try four.meetAll()
        return four
    }

    /// The bytes of every file of a device, and of the sealed columns that held a message.
    private func assertNothingLeft(_ device: YapMeshBench.Device, _ sealed: [Data], _ what: String) throws {
        XCTAssertEqual(device.files, [], what)
        XCTAssertEqual(try device.count("SELECT COUNT(*) FROM attachments"), 0, what)
        for name in try FileManager.default.contentsOfDirectory(atPath: device.folder.path) where name.hasPrefix("mesh.db") {
            let data = try Data(contentsOf: device.folder.appendingPathComponent(name))
            for piece in sealed { XCTAssertNil(data.range(of: piece.suffix(48).prefix(32).bytes), "\(what), \(name)") }
        }
    }

    private func sealed(_ device: YapMeshBench.Device, _ id: Data) throws -> [Data] {
        let sealed = try device.room.store.db.all(
            "SELECT body_sealed FROM messages WHERE id = ?1 UNION ALL SELECT signed_sealed FROM ops WHERE id = ?1", [.blob(id)]) { $0.blob(0) }
        device.room.store.checkpoint()
        let file = try Data(contentsOf: device.folder.appendingPathComponent("mesh.db"))
        for piece in sealed where piece.count < 1_000 { XCTAssertNotNil(file.range(of: piece.suffix(48).prefix(32).bytes), "or this shows nothing") }
        return sealed
    }

    private func share(_ four: Four, expires: Date? = nil) throws -> Data {
        try four.mine[0].share(
            Data(repeating: 7, count: 150_000), to: four.ben, kind: .voice, caption: "listen", expires: expires,
            thumbnail: Data("thumb".utf8), transcript: .init(words, language: "en", engine: "Parakeet"))
    }

    func testTakeBackEmptiesEveryDeviceAndLeavesAStub() throws {
        let four = try four(), id = try share(four)
        try four.meetAll()
        for device in four.all { XCTAssertEqual(try device.messages(four.other(device)).last?.media?.transcript?.text, words) }
        let before = try four.all.map { try sealed($0, id) }
        try four.mine[1].room.delete(id)
        try four.meetAll()
        for (index, device) in four.all.enumerated() {
            let message = try XCTUnwrap(device.messages(four.other(device)).last)
            XCTAssertEqual(message.body, .removed(.takenBack, .voice), "device \(index)")
            XCTAssertEqual(message.isMine, index < 2)
            XCTAssertEqual(message.author, four.ada.card.yapperID, "whose it was stays")
            XCTAssertEqual(message.date, YapMeshBench.start, "and when")
            XCTAssertMeshFailure(.gone, try device.file(id))
            try assertNothingLeft(device, before[index], "device \(index)")
        }
    }

    func testTakeBackThatComesAWeekLateDoesTheSame() throws {
        let four = try four(), id = try share(four)
        try four.meetAll()
        let before = try sealed(four.theirs[0], id)
        try four.mine[0].room.delete(id)
        four.clock.advance(7 * 86_400)
        try four.mine[0].room.tidy()
        XCTAssertNotNil(try four.theirs[0].messages(four.ada).last?.media)
        try YapMeshBench.meet(four.mine[0], four.theirs[0])
        XCTAssertEqual(try four.theirs[0].messages(four.ada).last?.removal, .takenBack)
        try assertNothingLeft(four.theirs[0], before, "a week late")
    }

    /// He never had it, and gets the place alone.
    func testWhatIsTakenBackBeforeItArrivedNeverArrives() throws {
        let four = try four(), id = try share(four)
        try four.mine[0].room.delete(id)
        XCTAssertEqual(four.mine[0].files, [])
        let said = try YapMeshBench.meet(four.mine[0], four.theirs[0])
        XCTAssertFalse(said.contains { if case .blob = $0 { return true } else { return false } })
        XCTAssertEqual(try four.theirs[0].messages(four.ada).last?.removal, .takenBack)
        XCTAssertEqual(try four.theirs[0].count("SELECT COUNT(*) FROM attachments"), 0)
        try four.meetAll()
        XCTAssertEqual(try four.theirs[1].order(four.ada), try four.mine[0].order(four.ben))
    }

    func testWhatRunsOutGoesOnEveryDeviceWithoutBeingTold() throws {
        let four = try four(), id = try share(four, expires: YapMeshBench.start + 86_400)
        try four.meetAll()
        let before = try four.all.map { try sealed($0, id) }
        four.clock.advance(86_399)
        for device in four.all { XCTAssertNotNil(try device.room.expire(), "it says when") }
        for device in four.all { XCTAssertNotNil(try device.messages(four.other(device)).last?.media) }
        four.clock.advance(1)
        for (index, device) in four.all.enumerated() {
            XCTAssertMeshFailure(.gone, try device.file(id), "asked for in the very second")
            XCTAssertEqual(try device.messages(four.other(device)).last?.body, .removed(.expired, .voice))
            try assertNothingLeft(device, before[index], "device \(index)")
            XCTAssertNil(try device.room.expire())
        }
        // One that comes too late is not kept for a moment, and nobody is told that it came.
        let late = try YapMeshBench.Device(self, four.ben, [four.ada], clock: four.clock, kind: .iPad)
        try YapMeshBench.meet(four.mine[0], late)
        XCTAssertEqual(try late.messages(four.ada).last?.removal, .expired)
        XCTAssertEqual(late.files, [])
    }

    /// The lock is on when it runs out. The store is shut, so it goes as the store is opened, before anything is read.
    func testWhatRanOutUnderTheLockIsGoneBeforeTheListIsRead() async throws {
        let room = YapMeshLoopbackRoom(), ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben")
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: room))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room), kind: .mac)
        a.engine.unlock()
        b.engine.unlock()
        var photo = YapMeshOutgoing(kind: .photo, file: Data(repeating: 1, count: 70_000), mime: "image/jpeg", source: .camera, time: Date())
        photo.expires = Date().addingTimeInterval(2.5)
        try await a.engine.send(photo, to: ben.card)
        try await eventually("it is there") { try await b.messages(ada).last?.media?.standing == .here }
        b.engine.lock()
        let blobs = b.folder.appendingPathComponent("Blobs")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count, 1)
        try? await Task.sleep(nanoseconds: 2_600_000_000)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count, 1, "nothing is opened under lock")
        b.engine.unlock()
        let list = try await b.engine.conversations()
        XCTAssertEqual(list.first?.lastMessage?.removal, .expired)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count, 0)
        // And on the one that was open it went by itself.
        await eventually("the sender's own copy") {
            ((try? FileManager.default.contentsOfDirectory(atPath: a.folder.appendingPathComponent("Blobs").path)) ?? ["?"]).isEmpty
        }
    }

    /// Nobody can send something that says it is somebody else's.
    func testWhatSaysItIsSomebodyElsesIsNotTaken() throws {
        let four = try four(), from = four.theirs[0], to = four.mine[0]
        for (owner, isTaken) in [(four.ada.card.identityKey, false), (four.ben.card.identityKey, true)] {
            let attachment = YapMeshAttachment(
                kind: .photo, mime: "image/jpeg", bytes: 0, digest: Data(count: 32), key: Data(count: 32),
                attribution: .init(owner: owner, source: .camera, time: from.clock.now, device: .iPhone))
            let id = try from.room.say(.media, to: four.ada.card.identityKey) { YapMeshMediaBody(attachment, caption: "", replyTo: nil).body }
            try YapMeshBench.meet(from, to)
            XCTAssertEqual(try to.room.store.hasOp(id), isTaken)
            if !isTaken { try from.room.store.db.run("DELETE FROM ops WHERE id = ?1", [.blob(id)]) }
            if !isTaken { try from.room.store.db.run("DELETE FROM messages WHERE id = ?1", [.blob(id)]) }
        }
    }

    func testTheAttributionComesWithIt() throws {
        let four = try four()
        _ = try share(four)
        try four.meetAll()
        let attribution = try XCTUnwrap(four.theirs[1].messages(four.ada).last?.media?.attachment.attribution)
        XCTAssertEqual(attribution.ownerID, four.ada.card.yapperID)
        XCTAssertEqual(attribution.device, .iPhone)
        XCTAssertEqual(attribution.time, YapMeshBench.start)
        XCTAssertFalse(try XCTUnwrap(four.theirs[1].messages(four.ada).last?.media).attachment.maySave)
    }
}
