import XCTest
@testable import YapCore
@testable import YapMesh
@testable import YapSpaces

/// A table with a microphone that does as it is told.
final class YapTableDeskTests: XCTestCase {
    private final class Microphone: YapMeshMicrophone {
        var isOpen = false
        var starts = 0
        var cancels = 0
        var heard: ((Double, String) -> Void)?
        var lost: ((String) -> Void)?
        var samples: [Float] = []

        func start(heard: @escaping (Double, String) -> Void, lost: @escaping (String) -> Void) {
            (isOpen, self.heard, self.lost) = (true, heard, lost)
            starts += 1
        }

        func stop(_ recorded: @escaping ([Float]) -> Void, transcript: @escaping (YapMeshAttachment.Transcript?) -> Void) {
            isOpen = false
            recorded(samples)
        }

        func cancel() {
            isOpen = false
            cancels += 1
        }
    }

    private struct Rig {
        let table: YapTableBench
        let desk: YapTableDesk
        let microphone: Microphone
        let bench: YapSpaceBench

        func hear(_ seconds: Double, _ level: Double) {
            for _ in 0..<Int((seconds * 10).rounded()) {
                table.clock.advance(0.1)
                microphone.heard?(level, "")
            }
        }
    }

    private func rig() throws -> Rig {
        let table = try YapTableBench("Ada", "Ben"), clock = table.clock, microphone = Microphone()
        let bench = try YapSpaceBench(table.seats[0].person, clock: clock)
        let ear = YapTableEar(microphone: microphone, now: { clock.now }, after: { _, body in body() })
        let desk = YapTableDesk(session: table[0], engine: bench.engine, gate: table.seats[0].gate, ear: ear, after: { _, body in body() })
        try table.sit()
        desk.settle()
        addTeardownBlock {
            desk.setLocked(true)
            withExtendedLifetime(table) {}
        }
        return Rig(table: table, desk: desk, microphone: microphone, bench: bench)
    }

    func testWhatIsSaidBecomesATurn() async throws {
        let rig = try rig()
        XCTAssertTrue(rig.microphone.isOpen)
        rig.desk.recognize = { _ in .mine }
        var lengths: [Double] = []
        rig.desk.read = { lengths.append(Double($0.count) / 16_000); return "good evening" }
        rig.microphone.samples = [Float](repeating: 0.1, count: 16_000 * 10)
        rig.hear(3, 0.02)
        rig.hear(2, 0.6)
        rig.hear(1, 0.02)
        await eventually("it is written down") { rig.table.texts(1) == ["Ada: good evening"] }
        XCTAssertEqual(try XCTUnwrap(lengths.first), 2.6, accuracy: 0.3, "without the quiet around it")
        XCTAssertTrue(rig.microphone.isOpen, "and it goes on")
        XCTAssertEqual(rig.microphone.starts, 2)
    }

    func testWhatSomebodyElseSaysIsNotEvenRead() async throws {
        let rig = try rig()
        var reads = 0
        rig.desk.recognize = { _ in .somebodyElse }
        rig.desk.read = { _ in reads += 1; return "not mine" }
        rig.microphone.samples = [Float](repeating: 0.1, count: 16_000 * 10)
        rig.hear(1, 0.02)
        rig.hear(2, 0.6)
        rig.hear(1, 0.02)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(rig.table[0].turns.isEmpty)
    }

    /// The other half of Raj's rule: their own device stays out, and only theirs.
    func testTheMicrophoneOfAGhostIsShutAndTheOthersIsNot() throws {
        let rig = try rig()
        rig.table[1].setOut(true)
        rig.desk.settle()
        XCTAssertTrue(rig.microphone.isOpen, "Ben is the ghost, and Ada goes on")
        rig.table[0].setSomebodyNearbyOut(true)
        rig.desk.settle()
        XCTAssertTrue(rig.microphone.isOpen, "nor does a stranger’s stop her")
        rig.desk.setGhost(true)
        XCTAssertFalse(rig.microphone.isOpen)
        XCTAssertTrue(rig.table[0].isSeated && rig.table[1].isSeated)
        rig.desk.setGhost(false)
        XCTAssertTrue(rig.microphone.isOpen)
    }

    /// Still being read when Ghost Mode came on, and it is off again by the time that this is done.
    func testWhatWasBeingReadIsNotKeptAfterwards() async throws {
        let ways: [(String, (Rig) -> Void)] = [
            ("a ghost for a moment", { $0.desk.setGhost(true); $0.desk.setGhost(false) }), ("still a ghost", { $0.desk.setGhost(true) }),
            ("another table", { $0.table[0].leave(); try? $0.table[0].start(title: "Another", group: "", inviting: []) }),
        ]
        for (name, meanwhile) in ways {
            let rig = try rig()
            var waiting: CheckedContinuation<Void, Never>?
            rig.desk.recognize = { _ in .mine }
            rig.desk.read = { _ in await withCheckedContinuation { waiting = $0 }; return "before" }
            rig.microphone.samples = [Float](repeating: 0.1, count: 16_000 * 10)
            rig.hear(1, 0.02)
            rig.hear(2, 0.6)
            rig.hear(1, 0.02)
            await eventually("it is being read") { waiting != nil }
            rig.desk.add(photo: YapSpaceBench.picture(1_500))
            meanwhile(rig)
            waiting?.resume()
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertTrue(rig.table[0].turns.isEmpty && rig.table[1].turns.isEmpty, name)
            XCTAssertTrue(rig.table[0].photos.isEmpty && rig.table[1].photos.isEmpty, name)
            XCTAssertNil(rig.desk.problem, name)
        }
    }

    /// Chosen for a Mac that then does not answer: this device does not read it either.
    func testNothingIsReadHereOnceTheMacWasAskedAndTheTableIsGone() async throws {
        let rig = try rig()
        var reads = 0
        rig.desk.recognize = { _ in .mine }
        rig.desk.read = { _ in reads += 1; return "before" }
        var isAsked = false
        rig.table[1].readForOthers = { _ in isAsked = true; try? await Task.sleep(nanoseconds: 200_000_000); return nil }
        rig.table[1].setOffersMac(true)
        rig.table[0].setReader(rig.table.seats[1].id)
        rig.microphone.samples = [Float](repeating: 0.1, count: 16_000 * 10)
        rig.hear(1, 0.02)
        rig.hear(2, 0.6)
        rig.hear(1, 0.02)
        await eventually("the Mac is asked") { isAsked }
        rig.desk.leave()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(reads, 0)
    }

    func testTheLockShutsTheMicrophone() throws {
        let rig = try rig()
        rig.table.seats[0].isSavedLocked.isOn = true
        rig.desk.settle()
        XCTAssertFalse(rig.microphone.isOpen)
        XCTAssertFalse(rig.table[0].isSeated)
        XCTAssertTrue(rig.table[1].isSeated)
    }

    /// What is emptied is published, and what is published settles the desk. Once, and not over and over.
    func testTheLockComesToRest() async throws {
        let rig = try rig()
        var changes = 0
        let watching = rig.desk.objectWillChange.sink { changes += 1 }
        defer { watching.cancel() }
        rig.table.seats[0].isSavedLocked.isOn = true
        rig.desk.settle()
        try await Task.sleep(nanoseconds: 100_000_000)
        let settled = changes
        XCTAssertLessThan(settled, 60)
        for _ in 0..<20 { rig.desk.settle() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(changes, settled, "there is nothing left to say")
    }

    func testAMicrophoneThatWasTakenIsAskedForAgain() throws {
        let rig = try rig()
        let before = rig.microphone.starts
        rig.microphone.lost?("The microphone was needed for something else.")
        XCTAssertEqual(rig.microphone.starts, before + 1)
        XCTAssertNotNil(rig.desk.problem)
        rig.hear(0.1, 0.1)
        XCTAssertNil(rig.desk.problem)
        rig.desk.setMuted(true)
        XCTAssertFalse(rig.microphone.isOpen)
    }

    // MARK: The end

    func testTheCardIsSharedUnlessSomebodyTurnsThatOff() async throws {
        for isShared in [true, false] {
            let rig = try rig()
            var shared: [YapTableRecord] = []
            rig.desk.share = { shared.append($0) }
            rig.table.say("one last thing", by: 1)
            rig.desk.askToEnd()
            XCTAssertEqual(rig.desk.ending?.isShared, true, "on by itself")
            XCTAssertEqual(rig.table[0].group, "Dinner Club")
            XCTAssertFalse(rig.microphone.isOpen)
            rig.desk.setShared(isShared)
            rig.desk.finish()
            XCTAssertEqual(shared.count, isShared ? 1 : 0)
            XCTAssertEqual(try rig.bench.engine.contents().tables.map { $0.turns.map(\.text) }, [["one last thing"]], "kept here either way")
            XCTAssertNil(rig.desk.ending)
            XCTAssertFalse(rig.table[0].isSeated)
            XCTAssertTrue(rig.table[1].wasEnded)
        }
    }

    /// The switch names those who get the card, and is not there when nobody would.
    func testTheSwitchSaysWhoGetsTheCard() throws {
        func desk(_ table: YapTableBench, _ index: Int) throws -> YapTableDesk {
            let ear = YapTableEar(microphone: Microphone(), now: { table.clock.now }, after: { _, _ in })
            let desk = YapTableDesk(
                session: table[index], engine: try YapSpaceBench(table.seats[index].person, clock: table.clock).engine, gate: table.seats[index].gate, ear: ear,
                after: { _, body in body() })
            addTeardownBlock { desk.setLocked(true) }
            return desk
        }
        let two = try YapTableBench("Ada Lovelace", "Ben Okri"), ada = try desk(two, 0), ben = try desk(two, 1)
        try two[0].start(title: "Planning", group: "", inviting: [two.seats[1].person.card])
        XCTAssertNil(ada.shareLabel, "nobody has joined")
        try two[1].knock(XCTUnwrap(two[1].invitations.first))
        two[1].heard(YapTableChime.synthesize(token: try XCTUnwrap(two.seats[0].chimes.last), sampleRate: 16_000))
        XCTAssertEqual(ada.shareLabel, "Share with Ben")
        XCTAssertEqual(ben.shareLabel, "Share with Ada", "whoever began it, and not Ben himself")
        two[1].leave()
        XCTAssertEqual(ada.shareLabel, "Share with Ben", "they were there")
        let three = try YapTableBench("Ada", "Ben", "Cat"), her = try desk(three, 0)
        try three.sit("")
        XCTAssertEqual(her.shareLabel, "Share with Ben and Cat")
        three[2].setOut(true)
        XCTAssertEqual(her.shareLabel, "Share with Ben", "whoever sits out gets nothing")
        three[1].setOut(true)
        XCTAssertNil(her.shareLabel)
        let four = try YapTableBench("Ada", "Ben", "Cat", "Dan"), all = try desk(four, 0)
        try four.sit("")
        XCTAssertEqual(all.shareLabel, "Share with Everybody")
        all.hasChat = { $0 != four.seats[3].id }
        XCTAssertEqual(all.shareLabel, "Share with Ben and Cat", "Dan is nobody she has a chat with")
        let team = try YapTableBench("Ada", "Ben"), club = try desk(team, 0)
        try team.sit()
        XCTAssertEqual(club.shareLabel, "Share with Dinner Club")
        XCTAssertEqual(YapSpaceWords.firstNames(["Sam Hill", "Sam Reid"]), "Sam Hill and Sam Reid")
    }

    func testNothingIsSharedWithNobody() throws {
        let rig = try rig()
        var shared = 0
        rig.desk.share = { _ in shared += 1 }
        rig.desk.hasChat = { _ in false }
        rig.table.say("hello", by: 0)
        rig.desk.askToEnd()
        XCTAssertNil(rig.desk.shareLabel)
        rig.desk.finish()
        XCTAssertEqual(shared, 0)
        XCTAssertEqual(try rig.bench.engine.contents().tables.count, 1, "and it is kept here all the same")
    }

    /// Whoever asked is gone before they answer. Without an end to that this device could never record on its own again.
    func testAKnockThatNobodyAnswersIsOver() throws {
        let table = try YapTableBench("Ada", "Ben"), microphone = Microphone()
        let ear = YapTableEar(microphone: microphone, now: { table.clock.now }, after: { _, body in
            microphone.samples = YapTableChime.synthesize(token: table.seats[0].chimes.last ?? 0, sampleRate: 16_000)
            table.setLinked(0, false)
            body()
        })
        var later: [() -> Void] = []
        let desk = YapTableDesk(
            session: table[1], engine: try YapSpaceBench(table.seats[1].person, clock: table.clock).engine, gate: table.seats[1].gate, ear: ear,
            after: { _, body in later.append(body) })
        addTeardownBlock { desk.setLocked(true) }
        try table[0].start(title: "Planning", group: "", inviting: [table.seats[1].person.card])
        desk.join(try XCTUnwrap(table[1].invitations.first))
        XCTAssertEqual(table[1].phase, .knocking)
        later.forEach { $0() }
        XCTAssertEqual(table[1].phase, .unheard)
        desk.setGhost(true)
        XCTAssertEqual(table[1].phase, .idle, "and nobody lets a ghost in")
    }

    /// Turning on Ghost Mode or Privacy Lock during the chime listen window cancels the microphone immediately.
    func testGhostModeAndPrivacyLockCancelChimeRecordingImmediately() throws {
        for isLock in [false, true] {
            let table = try YapTableBench("Ada", "Ben"), microphone = Microphone()
            var earLater: [() -> Void] = []
            let ear = YapTableEar(microphone: microphone, now: { table.clock.now }, after: { _, body in earLater.append(body) })
            let desk = YapTableDesk(
                session: table[1], engine: try YapSpaceBench(table.seats[1].person, clock: table.clock).engine, gate: table.seats[1].gate, ear: ear,
                after: { _, _ in })
            addTeardownBlock { desk.setLocked(true) }
            try table[0].start(title: "Planning", group: "", inviting: [table.seats[1].person.card])
            desk.join(try XCTUnwrap(table[1].invitations.first))
            XCTAssertEqual(table[1].phase, .knocking)
            XCTAssertTrue(microphone.isOpen)

            if isLock {
                desk.setLocked(true)
            } else {
                desk.setGhost(true)
            }
            XCTAssertEqual(table[1].phase, .idle)
            XCTAssertFalse(microphone.isOpen)
            XCTAssertEqual(microphone.cancels, 1)

            // Late lost/timer callbacks after cancel must be ignored and set no stale problem.
            microphone.lost?("taken")
            earLater.forEach { $0() }
            XCTAssertNil(desk.problem)
            XCTAssertEqual(table[1].phase, .idle)
        }
    }

    func testWhatIsTakenBackAfterTheEndWasAskedForIsNotKept() throws {
        let rig = try rig()
        rig.table.say("from Ada", by: 0)
        rig.table.say("from Ben", by: 1)
        rig.desk.askToEnd()
        rig.table[1].setOut(true)
        rig.desk.finish()
        let kept = try XCTUnwrap(rig.bench.engine.contents().tables.first)
        XCTAssertEqual(kept.turns.map(\.text), ["from Ada"])
        XCTAssertEqual(Array(kept.names.values), ["Ada"])
        let card = try XCTUnwrap(kept.card(me: rig.table.seats[0].id))
        XCTAssertEqual(card.names, ["Ada"])
        XCTAssertEqual(card.voices, 1)
        XCTAssertEqual(card.title, "Friday Dinner")
    }

    func testTheOthersAreAskedWhatToKeepAndDoNotShareItAgain() throws {
        let rig = try rig()
        rig.table.say("hello", by: 0)
        rig.table[1].end()
        rig.desk.settle()
        XCTAssertEqual(rig.desk.ending?.canShare, false)
        XCTAssertEqual(rig.desk.ending?.isShared, false)
        rig.desk.setShared(true)
        XCTAssertEqual(rig.desk.ending?.isShared, false)
        rig.desk.discard()
        XCTAssertTrue(try rig.bench.engine.contents().tables.isEmpty)
    }

    func testTheSoundOfTheWholeTableGoesWithTheFirstNo() throws {
        let rig = try rig()
        let sound = try XCTUnwrap(YapMeshVoiceCodec.encode([Float](repeating: 0.1, count: 16_000)))
        rig.table[0].add(tableSound: sound, start: rig.table.clock.now)
        XCTAssertTrue(rig.table[0].files.sounds.isEmpty, "nobody has said yes")
        rig.table[0].setAudio(.wholeTable)
        rig.table[1].setAudio(.wholeTable)
        rig.table[0].add(tableSound: sound, start: rig.table.clock.now)
        XCTAssertEqual(rig.table[0].files.sounds.count, 1)
        rig.table[1].setOut(true)
        XCTAssertTrue(rig.table[0].files.sounds.isEmpty)
    }
}
