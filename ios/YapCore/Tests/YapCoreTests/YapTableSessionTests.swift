import XCTest
@testable import YapCore
@testable import YapMesh
@testable import YapSpaces

/// People at one table, each with a device, and a room that carries what they say to each other. No radio and no
/// microphone. Each device can only reach those that it is linked with.
final class YapTableBench {
    final class Seat {
        let person: YapMeshBench.Person
        let keys: YapperMeshKeys
        let isSavedLocked = YapMeshBench.Flag(false)
        let gate: YapSpaceGate
        var session: YapTableSession!
        var chimes: [UInt32] = []
        var gone: [UUID] = []
        var guests: [YapperCard] = []
        var whole: [Bool] = []
        /// How far the clock of this device is ahead.
        var skew: TimeInterval = 0
        var isLinked = true
        var id: String { person.card.yapperID }

        init(_ name: String) throws {
            person = try .init(name)
            keys = try person.keys()
            let saved = isSavedLocked
            gate = YapSpaceGate { saved.isOn }
            gate.say(false)
        }
    }

    let clock = YapMeshBench.Clock()
    let seats: [Seat]
    /// Everything that was on its way, in the clear, as a link would open it.
    private(set) var log: [Data] = []
    private var queue: [(from: Seat, to: Seat, data: Data)] = []
    private var isRunning = false

    init(_ names: String...) throws {
        seats = try names.map { try Seat($0) }
        for seat in seats {
            let clock = clock
            seat.session = YapTableSession(
                gate: seat.gate, keys: { [weak seat] in
                    guard let seat, !seat.gate.isLocked else { throw YapSpaces.Failure.locked }
                    return seat.keys
                }, send: { [weak self, weak seat] data, devices in if let seat { self?.carry(data, from: seat, to: devices) } },
                now: { [weak seat] in clock.now + (seat?.skew ?? 0) })
            seat.session.playChime = { [unowned seat] in seat.chimes.append($0) }
            seat.session.onGone = { [unowned seat] in seat.gone += $0 }
            seat.session.onGuests = { [unowned seat] in seat.guests = $0 }
            seat.session.onWholeTable = { [unowned seat] in seat.whole.append($0) }
        }
        relink()
    }

    subscript(_ index: Int) -> YapTableSession { seats[index].session }

    func relink() {
        for seat in seats {
            seat.session.setNear(seats.filter { $0 !== seat && $0.isLinked && seat.isLinked }.map {
                .init(identity: $0.person.card.identityKey, device: $0.keys.deviceID)
            })
        }
    }

    func setLinked(_ index: Int, _ isLinked: Bool) {
        seats[index].isLinked = isLinked
        relink()
    }

    private func carry(_ data: Data, from: Seat, to devices: Set<Data>?) {
        log.append(data)
        for seat in seats where seat !== from && seat.isLinked && from.isLinked && devices?.contains(seat.keys.deviceID) != false {
            queue.append((from, seat, data))
        }
        guard !isRunning else { return }
        isRunning = true
        while !queue.isEmpty {
            let next = queue.removeFirst()
            next.to.session.receive(next.data, from: next.from.keys.deviceID)
        }
        isRunning = false
    }

    /// Everybody at the table, the first having begun it.
    func sit(_ group: String = "Dinner Club") throws {
        try self[0].start(title: "Friday Dinner", group: group, inviting: seats.dropFirst().map(\.person.card))
        for seat in seats.dropFirst() {
            let invitation = try XCTUnwrap(seat.session.invitations.first)
            try seat.session.knock(invitation)
            seat.session.heard(YapTableChime.synthesize(token: try XCTUnwrap(seats[0].chimes.last), sampleRate: 16_000))
        }
        pass(1)
    }

    /// Time goes by, with every device telling how loud it is there.
    func pass(_ seconds: TimeInterval, _ levels: [Double] = []) {
        for step in 0..<Int((seconds * 10).rounded()) {
            clock.advance(0.1)
            for (index, seat) in seats.enumerated() { seat.session.note(level: index < levels.count ? levels[index] : 0.05) }
            if step % 10 == 9 { seats.forEach { $0.session.tick() } }
        }
    }

    /// Somebody speaks for two seconds, and every device hears it, loudest at their own.
    @discardableResult
    func say(_ text: String, by speaker: Int, voices: [YapTableVoice]? = nil, sound: Data? = nil) -> [YapTableTurn?] {
        let start = clock.now
        pass(2, seats.indices.map { $0 == speaker ? 0.8 : 0.35 })
        let end = clock.now
        pass(1)
        return seats.enumerated().map { index, seat in
            seat.session.add(
                YapTableUtterance(text: text, start: start + seat.skew, end: end + seat.skew, voice: voices?[index] ?? .unknown), sound: { sound })
        }
    }

    func texts(_ index: Int) -> [String] { self[index].turns.map { "\(name($0.author)): \($0.text)" } }
    func name(_ id: String) -> String { seats.first { $0.id == id }?.person.card.name ?? "?" }
}

final class YapTableSessionTests: XCTestCase {
    // MARK: Sitting down

    func testWhoeverHearsTheChimeSitsDown() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table.sit()
        for index in 0..<3 {
            XCTAssertEqual(table[index].phase, .seated)
            XCTAssertEqual(Set(table[index].present.map(\.name)), ["Ada", "Ben", "Cat"], "\(index)")
            XCTAssertEqual(table[index].seats.first?.id, table.seats[index].id, "oneself first")
            XCTAssertEqual(table[index].title, "Friday Dinner")
            XCTAssertEqual(table[index].group, "Dinner Club")
        }
        XCTAssertEqual(Set(table.seats[1].guests.map(\.name)), ["Ada", "Cat"], "Ben may link with Cat for now, whom he does not know")
    }

    func testSomebodyWhoIsNotInTheRoomDoesNotGetIn() throws {
        let table = try YapTableBench("Ada", "Ben", "Eve")
        try table[0].start(title: "Dinner", group: "", inviting: [table.seats[1].person.card])
        XCTAssertTrue(table[2].invitations.isEmpty)
        let invitation = try XCTUnwrap(table[1].invitations.first)
        try table[1].knock(invitation)
        table[1].heard([Float](repeating: 0.01, count: 32_000))
        XCTAssertEqual(table[1].phase, .unheard)
        XCTAssertFalse(table[1].isSeated)
        XCTAssertEqual(table[0].guests.map(\.isUnheard), [true])
        XCTAssertEqual(table[0].seats.count, 1)
        // Another chime than the one that was played for him.
        try table[1].knock(invitation)
        table[1].heard(YapTableChime.synthesize(token: table.seats[0].chimes[0] ^ 1, sampleRate: 16_000))
        XCTAssertFalse(table[1].isSeated)
        XCTAssertNotEqual(table.seats[0].chimes[0], table.seats[0].chimes[1], "a new one every time")
        // Ada sees him sit there.
        table[0].letIn(try XCTUnwrap(table[0].guests.first))
        XCTAssertTrue(table[1].isSeated)
        XCTAssertTrue(table[0].guests.isEmpty)
    }

    func testAnInvitationOutlivesALinkThatBlinks() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table[0].start(title: "Dinner", group: "", inviting: [table.seats[1].person.card])
        table.setLinked(1, false)
        table.setLinked(1, true)
        XCTAssertEqual(table[1].invitations.count, 1)
        table.clock.advance(YapTableSession.invitationLifetime + 1)
        table.relink()
        XCTAssertTrue(table[1].invitations.isEmpty)
    }

    func testTheChimeIsHeardThroughARoom() throws {
        for token in [1, 0xDEAD_BEEF, UInt32.max] {
            var samples = [Float](repeating: 0, count: 8_000) + YapTableChime.synthesize(token: token, sampleRate: 16_000).map { $0 * 0.2 }
            samples += [Float](repeating: 0, count: 8_000)
            var noise = SystemRandomNumberGenerator()
            for index in samples.indices { samples[index] += Float.random(in: -0.02...0.02, using: &noise) }
            XCTAssertEqual(YapTableChime.detect(in: samples).first?.token, token)
        }
    }

    // MARK: What goes round

    func testEverybodyWritesTheirOwnWordsAndAllHaveTheSame() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table.sit()
        table.say("Shall we go by train?", by: 0)
        table.say("Only if there is a window seat.", by: 1)
        table.say("I will book.", by: 2)
        let all = ["Ada: Shall we go by train?", "Ben: Only if there is a window seat.", "Cat: I will book."]
        for index in 0..<3 { XCTAssertEqual(table.texts(index), all, "\(index)") }
    }

    func testNoSoundGoesRoundUnlessSomebodyChoseTo() throws {
        let table = try YapTableBench("Ada", "Ben"), sound = Data(repeating: 0xA5, count: 500)
        try table.sit()
        XCTAssertEqual(table[0].audio, .off)
        var asked = 0
        table.pass(2, [0.8, 0.3])
        table[0].add(.init(text: "words", start: table.clock.now - 2, end: table.clock.now, voice: .mine)) { asked += 1; return sound }
        XCTAssertEqual(asked, 0, "it is not even made")
        XCTAssertFalse(table.log.contains { $0.range(of: Data(sound.base64EncodedString().prefix(40).utf8)) != nil })
        table[1].setAudio(.ownWords)
        let turns = table.say("with sound", by: 1, sound: sound)
        let id = try XCTUnwrap(turns[1]?.id)
        XCTAssertNil(turns[0], "Ada’s device does not take down what Ben says")
        XCTAssertEqual(table[0].sound(of: id), sound)
    }

    func testTheWholeTableIsOnlyRecordedWhenEverybodyWantsThat() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table.sit()
        table[0].setAudio(.wholeTable)
        table[1].setAudio(.wholeTable)
        XCTAssertFalse(table[0].mayRecordWholeTable)
        table[2].setAudio(.ownWords)
        XCTAssertFalse(table[0].mayRecordWholeTable)
        table[2].setAudio(.wholeTable)
        for index in 0..<3 { XCTAssertTrue(table[index].mayRecordWholeTable) }
        table[1].setAudio(.off)
        for index in 0..<3 { XCTAssertFalse(table[index].mayRecordWholeTable, "one no is enough") }
        XCTAssertEqual(table.seats[0].whole.suffix(2), [true, false])
        table[1].setAudio(.wholeTable)
        table[2].setOut(true)
        XCTAssertFalse(table[0].mayRecordWholeTable, "whoever sits out has not said yes")
    }

    func testAPhotoGoesRoundAsACopy() throws {
        let table = try YapTableBench("Ada", "Ben"), original = YapSpaceBench.picture(3_000, exif: true)
        try table.sit()
        let copy = try XCTUnwrap(YapSpacePicture.displayCopy(original))
        try table[0].add(photo: copy, takenAt: table.clock.now)
        XCTAssertEqual(table[1].photos.map(\.jpeg), [copy])
        XCTAssertSpaceFailure(.tooLarge, try table[0].add(photo: Data(count: YapTablePhoto.maxBytes + 1), takenAt: table.clock.now))
    }

    // MARK: Ghost Mode

    /// Raj's rule: one person in Ghost Mode never pauses or disrupts the table for the others.
    func testAGhostAtTheTableDoesNotStopTheOthers() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table.sit()
        table.say("Before, from Ada", by: 0)
        table.say("Before, from Ben", by: 1)
        table[1].setOut(true)
        XCTAssertTrue(table[0].isSeated && table[2].isSeated)
        XCTAssertEqual(table[0].present.map(\.name).sorted(), ["Ada", "Cat"])
        XCTAssertEqual(table[0].absent, 1)
        for index in [0, 2] {
            XCTAssertEqual(table.texts(index), ["Ada: Before, from Ada"], "what was Ben’s is taken back")
            XCTAssertEqual(table.seats[index].gone.count, 1)
            XCTAssertNil(table[index].levels[table.seats[1].id])
        }
        // The others go on, and are heard.
        XCTAssertNotNil(table.say("Pass the salt", by: 0, voices: [.mine, .unknown, .somebodyElse])[0])
        XCTAssertNotNil(table.say("Here you are", by: 2, voices: [.somebodyElse, .unknown, .mine])[2])
        XCTAssertEqual(table.texts(2), ["Ada: Before, from Ada", "Ada: Pass the salt", "Cat: Here you are"])
        XCTAssertFalse(table.texts(1).contains { $0.hasPrefix("Ben") }, "nothing of Ben’s is left on his own device either")
    }

    func testAGhostsWordsBecomeNobodysAndNobodyElses() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table.sit()
        table[1].setOut(true)
        let count = table.log.count
        // Ben talks. His own device takes nothing down. At Ada's it is louder than at Cat's, and nobody knows the voice.
        let start = table.clock.now
        table.pass(2, [0.5, 0.9, 0.3])
        let turns = (0..<3).map { table[$0].add(.init(text: "what the ghost said", start: start, end: table.clock.now, voice: .unknown)) }
        XCTAssertEqual(turns, [nil, nil, nil])
        XCTAssertNil(table[0].add(.init(text: "what the ghost said", start: start, end: table.clock.now, voice: .somebodyElse)))
        XCTAssertFalse(table.log.dropFirst(count).contains { $0.range(of: Data("ghost".utf8)) != nil }, "nothing of it goes anywhere")
        // Nor does his device say how loud it is there.
        XCTAssertNil(table[0].levels[table.seats[1].id])
        XCTAssertThrowsError(try table[1].add(photo: Data([0xFF, 0xD8, 0xFF]), takenAt: start))
    }

    func testTheOthersAreNotToldWhy() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table.sit()
        table[1].setOut(true)
        for word in ["Ghost", "ghost", "privacy"] { XCTAssertFalse(table.log.contains { $0.range(of: Data(word.utf8)) != nil }) }
        XCTAssertFalse(YapSpaceWords.absent(1).contains("Ben"))
        XCTAssertFalse(YapSpaceWords.absent(1).lowercased().contains("ghost"))
    }

    func testAGhostComesBackWithNothingFromBefore() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table.sit()
        table.say("early", by: 1)
        table[1].setOut(true)
        table[1].setOut(false)
        table.say("late", by: 1)
        XCTAssertEqual(table.texts(0), ["Ben: late"])
        XCTAssertEqual(table[0].present.count, 2)
    }

    /// Going into Ghost Mode takes the radio away at once, so the word may not get out any more.
    func testAGhostWhoseLastWordIsLostIsNotShownEither() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table.sit()
        table.say("from Ben", by: 1)
        table.setLinked(1, false)
        table[1].setOut(true)
        table.pass(YapTableSession.patience + 2)
        XCTAssertEqual(table[0].absent, 1)
        XCTAssertEqual(table.texts(0), [], "nobody can tell why he is away, so nothing of his is shown")
        table.say("still going", by: 0, voices: [.mine, .unknown, .somebodyElse])
        XCTAssertEqual(table.texts(2), ["Ada: still going"])
        let record = try XCTUnwrap(table[0].record())
        XCTAssertEqual(record.turns.map(\.text), ["still going"])
        XCTAssertEqual(Array(record.names.values), ["Ada"])
        XCTAssertTrue(record.hasGaps)
    }

    /// Off and on again before anybody has missed him, and nobody ever got the word.
    func testWhatWasTakenBackUnheardStaysGone() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat"), sound = Data([0xFF, 0xF1, 1])
        try table.sit()
        for index in 0..<3 { table[index].setAudio(.wholeTable) }
        let said = try XCTUnwrap(table.say("before", by: 1, sound: sound)[1])
        try table[1].add(photo: XCTUnwrap(YapSpacePicture.displayCopy(YapSpaceBench.picture())), takenAt: table.clock.now)
        let began = table.clock.now
        table[0].add(tableSound: sound, start: began)
        XCTAssertEqual(table[0].files.sounds.count, 2)
        XCTAssertEqual(table[0].photos.count, 1)
        let old = try YapTableLetter(.turn(said), table: XCTUnwrap(table[0].id), at: table.clock.now, keys: table.seats[1].keys)
        table.setLinked(1, false)
        table[1].setOut(true)
        table.pass(2)
        XCTAssertEqual(table.texts(0), ["Ben: before"], "nobody knows yet")
        table[1].setOut(false)
        table.setLinked(1, true)
        for index in [0, 2] {
            XCTAssertEqual(table[index].present.count, 3)
            XCTAssertEqual(table.texts(index), [], "\(index)")
            XCTAssertTrue(table[index].photos.isEmpty && table[index].files.sounds.isEmpty, "\(index)")
            XCTAssertTrue(table.seats[index].gone.contains(said.id))
        }
        // What was still on its way does not bring it back.
        table[0].receive(old.data, from: table.seats[2].keys.deviceID)
        XCTAssertTrue(table[0].mayRecordWholeTable)
        table[0].add(tableSound: sound, start: began)
        table.pass(YapTableSession.patience + 6)
        XCTAssertEqual(table.texts(0), [])
        XCTAssertTrue(table[0].files.sounds.isEmpty)
        table.say("after", by: 1)
        for index in 0..<3 { XCTAssertEqual(table.texts(index), ["Ben: after"], "\(index)") }
    }

    func testAGhostWhoSitsDownAnewDoesNotFindTheirWordsThere() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table.sit()
        table.say("before", by: 1)
        table.setLinked(1, false)
        table[1].setOut(true)
        table[1].leave()
        table.pass(YapTableSession.patience + 2)
        table.setLinked(1, true)
        table[0].invite([table.seats[1].person.card])
        try table[1].knock(XCTUnwrap(table[1].invitations.first))
        table[1].heard(YapTableChime.synthesize(token: try XCTUnwrap(table.seats[0].chimes.last), sampleRate: 16_000))
        table.pass(5)
        XCTAssertEqual(table[0].present.count, 2)
        XCTAssertEqual(table.texts(0), [])
        // Taken back a second time without having said anything since.
        table[1].setOut(true)
        table[1].setOut(false)
        table.say("after", by: 1)
        XCTAssertEqual(table.texts(0), ["Ben: after"])
    }

    /// Written beforehand by everybody, and always later than whatever they said last.
    func testTheLastWordIsReadyBeforeItIsNeeded() throws {
        let table = try YapTableBench("Ada", "Ben")
        var ready: (data: Data?, to: Set<Data>) = (nil, [])
        table[1].onParting = { ready = ($0, $1) }
        try table.sit()
        table.say("before", by: 1)
        XCTAssertEqual(ready.to, [table.seats[0].keys.deviceID])
        let word = try XCTUnwrap(ready.data)
        // Ben's device is gone, and this is all that came of it.
        table.setLinked(1, false)
        table[0].receive(word, from: table.seats[1].keys.deviceID)
        XCTAssertEqual(table.texts(0), [])
        XCTAssertEqual(table[0].absent, 1)
        table[1].leave()
        XCTAssertNil(ready.data)
    }

    func testALettersClearedMarkCannotBeSwappedBetweenAbsentAndZero() throws {
        let table = try YapTableBench("Ada"), now = table.clock.now, id = UUID()
        func swapCleared(_ letter: YapTableLetter, to cleared: Double?) throws -> Data {
            let count = letter.data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            let headerData = Data(letter.data.dropFirst(4).prefix(count))
            let body = Data(letter.data.dropFirst(4 + count))
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: headerData) as? [String: Any])
            if let cleared { json["cleared"] = cleared } else { json.removeValue(forKey: "cleared") }
            let tampered = try JSONSerialization.data(withJSONObject: json)
            return withUnsafeBytes(of: UInt32(tampered.count).bigEndian) { Data($0) } + tampered + body
        }
        let absent = try YapTableLetter(.here(audio: .off, offersMac: false, isOut: false), table: id, at: now, cleared: nil, keys: table.seats[0].keys)
        XCTAssertNil(try YapTableLetter(data: absent.data, now: now).cleared)
        XCTAssertSpaceFailure(.notAuthentic, try YapTableLetter(data: swapCleared(absent, to: 0), now: now))

        let zero = try YapTableLetter(.here(audio: .off, offersMac: false, isOut: false), table: id, at: now, cleared: Date(timeIntervalSince1970: 0), keys: table.seats[0].keys)
        XCTAssertEqual(try YapTableLetter(data: zero.data, now: now).cleared, Date(timeIntervalSince1970: 0))
        XCTAssertSpaceFailure(.notAuthentic, try YapTableLetter(data: swapCleared(zero, to: nil), now: now))
    }

    func testSomebodyWhoOnlyLostTheNetworkIsBackWithWhatTheySaid() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table.sit()
        table.say("from Ben", by: 1)
        table.setLinked(1, false)
        table.pass(YapTableSession.patience + 2)
        XCTAssertEqual(table.texts(0), [])
        table.setLinked(1, true)
        table.pass(5)
        XCTAssertEqual(table.texts(0), ["Ben: from Ben"])
    }

    /// Whoever began the table is nobody special once people sit.
    func testTheOneWhoBeganItCanBeTheGhost() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table.sit()
        table[0].setOut(true)
        table.setLinked(0, false)
        table.pass(20)
        XCTAssertTrue(table[1].isSeated && table[2].isSeated)
        XCTAssertNotNil(table.say("without Ada", by: 1, voices: [.unknown, .mine, .somebodyElse])[1])
        XCTAssertEqual(table.texts(2), ["Ben: without Ada"])
    }

    func testAStrangerNearbyWhoAskedDoesNotStopTheTable() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table.sit()
        table.say("known voice", by: 0, voices: [.mine, .somebodyElse])
        let cutoff = table.clock.now
        table.say("by loudness alone", by: 0)
        XCTAssertEqual(table.texts(1).count, 2)
        table[0].setSomebodyNearbyOut(true, since: cutoff)
        XCTAssertTrue(table[0].isSeated)
        XCTAssertEqual(table.texts(1), ["Ada: known voice"], "it may have been the stranger’s")
        XCTAssertNil(table.say("the stranger", by: 0)[0])
        XCTAssertNotNil(table.say("Ada herself", by: 0, voices: [.mine, .somebodyElse])[0])
        table[0].setSomebodyNearbyOut(false)
        XCTAssertNotNil(table.say("by loudness again", by: 0)[0])
    }

    // MARK: Whose voice

    func testWhoseWordsTheyAre() {
        typealias Rule = YapTableAttribution
        for loudest in [nil, true, false] {
            for all in [true, false] {
                XCTAssertTrue(Rule.isMine(voice: .mine, isLoudest: loudest, isEverybodyListening: all))
                XCTAssertFalse(Rule.isMine(voice: .somebodyElse, isLoudest: loudest, isEverybodyListening: all))
                XCTAssertEqual(Rule.isMine(voice: .unknown, isLoudest: loudest, isEverybodyListening: all), loudest == true && all)
            }
        }
    }

    func testClocksThatDoNotAgree() throws {
        let table = try YapTableBench("Ada", "Ben")
        table.seats[1].skew = 40
        try table.sit()
        table.pass(10)
        table.say("one", by: 0)
        table.say("two", by: 1)
        table.say("three", by: 0)
        XCTAssertEqual(table.texts(0), ["Ada: one", "Ben: two", "Ada: three"])
        XCTAssertEqual(table.texts(1), ["Ada: one", "Ben: two", "Ada: three"])
    }

    // MARK: Who reads it

    func testAnotherMembersMacReadsOnlyWhenBothSaidSo() async throws {
        let table = try YapTableBench("Ada", "Ben"), sound = Data([1, 2, 3])
        try table.sit()
        var read: [Data] = []
        table[1].readForOthers = { read.append($0); return "hello there" }
        table[0].setReader(table.seats[1].id)
        XCTAssertNil(table[0].reader, "Ben has not offered it")
        let none = await table[0].readElsewhere(sound)
        XCTAssertNil(none)
        table[1].setOffersMac(true)
        XCTAssertNil(table[0].reader, "and an offer alone chooses nothing")
        table[0].setReader(table.seats[1].id)
        let text = await table[0].readElsewhere(sound)
        XCTAssertEqual(text, "hello there")
        XCTAssertEqual(read, [sound])
        table[1].setOffersMac(false)
        XCTAssertNil(table[0].reader)
        XCTAssertEqual(read.count, 1)
        // For this table only.
        table[1].setOffersMac(true)
        table[0].setReader(table.seats[1].id)
        table[0].leave()
        XCTAssertNil(table[0].reader)
    }

    // MARK: Privacy Lock

    func testTheLockLeavesNothing() throws {
        let table = try YapTableBench("Ada", "Ben", "Cat")
        try table.sit()
        table.say("a secret", by: 0)
        table.seats[0].isSavedLocked.isOn = true
        let count = table.log.count
        table[0].note(level: 0.5)
        XCTAssertFalse(table[0].isSeated)
        XCTAssertTrue(table[0].turns.isEmpty && table[0].seats.isEmpty && table[0].levels.isEmpty)
        XCTAssertNil(table[0].record())
        XCTAssertEqual(table.log.count, count, "and nothing is said")
        XCTAssertThrowsError(try table[0].start(title: "x", group: "", inviting: []))
        table.pass(20)
        XCTAssertTrue(table[1].isSeated)
        XCTAssertNotNil(table.say("the others go on", by: 1, voices: [.unknown, .mine, .somebodyElse])[1])
    }

    // MARK: Messages

    func testNobodySpeaksForSomebodyElse() throws {
        let table = try YapTableBench("Ada", "Ben", "Eve")
        try table[0].start(title: "Dinner", group: "", inviting: [table.seats[1].person.card])
        try table[1].knock(try XCTUnwrap(table[1].invitations.first))
        table[1].heard(YapTableChime.synthesize(token: table.seats[0].chimes[0], sampleRate: 16_000))
        let id = try XCTUnwrap(table[0].id), now = table.clock.now
        func turn(_ author: String) -> YapTableMessage { .turn(.init(id: UUID(), author: author, text: "forged", start: now, end: now)) }
        // Eve is linked and does not sit at the table.
        table[0].receive(try YapTableLetter(turn(table.seats[2].id), table: id, at: now, keys: table.seats[2].keys).data, from: table.seats[2].keys.deviceID)
        // Ben says that Ada said it.
        table[0].receive(try YapTableLetter(turn(table.seats[0].id), table: id, at: now, keys: table.seats[1].keys).data, from: table.seats[1].keys.deviceID)
        XCTAssertTrue(table[0].turns.isEmpty)
        let good = try YapTableLetter(turn(table.seats[1].id), table: id, at: now, keys: table.seats[1].keys)
        var bad = good.data
        bad[bad.count - 3] ^= 1
        XCTAssertThrowsError(try YapTableLetter(data: bad, now: now))
        XCTAssertThrowsError(try YapTableLetter(data: good.data, now: now + 3_600), "an old one")
        // Passed on by Eve it is still Ben's, and only counts once.
        table[0].receive(good.data, from: table.seats[2].keys.deviceID)
        table[0].receive(good.data, from: table.seats[1].keys.deviceID)
        XCTAssertEqual(table[0].turns.count, 1)
        for _ in 0..<500 { table[0].receive(YapMesh.randomBytes(Int.random(in: 0...200)), from: Data()) }
    }

    // MARK: The end

    func testTheEndIsForEverybodyAndTheRecordIsWhatWasShown() throws {
        let table = try YapTableBench("Ada", "Ben")
        try table.sit()
        table.say("so long, and thanks", by: 0)
        table[0].end()
        XCTAssertTrue(table[1].wasEnded)
        let record = try XCTUnwrap(table[1].record())
        XCTAssertEqual(record.title, "Friday Dinner")
        XCTAssertEqual(record.turns.map { record.name(of: $0) }, ["Ada"])
        XCTAssertFalse(record.hasGaps)
        let bench = try YapSpaceBench(table.seats[1].person)
        try bench.engine.keep(record)
        XCTAssertEqual(try bench.again().contents().tables, [record])
        XCTAssertNil(bench.files.bytes.range(of: Data("so long, and thanks".utf8)))
        table[1].clear()
        XCTAssertNil(table[1].record())
    }
}

/// Over the real links of Chats.
final class YapTableLinkTests: XCTestCase {
    func testAsidesGoOverALinkAndGuestsGetNothingElse() async throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), cat = try YapMeshBench.Person("Cat")
        let room = YapMeshLoopbackRoom()
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: room))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room))
        let c = try YapMeshBench.Yap(self, cat, [], YapMeshLoopbackTransport(room: room))
        let heard = Box()
        for yap in [a, b, c] {
            yap.engine.observeAsides { heard.add($0) }
            yap.engine.unlock()
        }
        await eventually("Ada and Ben are linked") { a.status.near.count == 1 && b.status.near.count == 1 }
        XCTAssertTrue(c.status.near.isEmpty, "a stranger")
        a.engine.tell(Data([7, 7]), topic: 1)
        await eventually("it came") { heard.all.contains { $0.data == Data([7, 7]) && $0.from.identity == ada.card.identityKey && $0.topic == 1 } }
        // Now they sit at one table.
        a.engine.setGuests([ben.card, cat.card])
        c.engine.setGuests([ada.card])
        await eventually("Cat is linked with Ada for now", within: 40) { a.status.near.contains { $0.isGuest } && c.status.near.contains { $0.isGuest } }
        XCTAssertEqual(a.status.linked, [ben.card.yapperID], "a guest is nobody to chat with")
        c.engine.tell(Data([8]), topic: 1)
        await eventually("from a guest") { heard.all.contains { $0.data == Data([8]) && $0.from.isGuest } }
        a.engine.setGuests([])
        await eventually("and no longer") { !a.status.near.contains { $0.isGuest } }
        // Under the lock nothing goes and nothing comes.
        a.engine.lock()
        let count = heard.all.count
        a.engine.tell(Data([9]), topic: 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(heard.all.count, count)
    }

    /// Two people at a table over real engines, held to Ghost Mode as the app holds them to it: it is saved first, and
    /// then said. Nobody's `tick` runs here, so nobody is taken for away because they were not heard from.
    @MainActor
    func testAGhostTakesTheirWordsAlongOverARealLink() async throws {
        for noticesFirst in [false, true] {
            let people = [try YapMeshBench.Person("Ada"), try YapMeshBench.Person("Ben")], room = YapMeshLoopbackRoom()
            let yaps = try [0, 1].map { try YapMeshBench.Yap(self, people[$0], [people[1 - $0]], YapMeshLoopbackTransport(room: room)) }
            let gate = YapSpaceGate { false }
            gate.say(false)
            var chimes: [UInt32] = []
            let sessions = yaps.map { yap in
                let session = YapTableSession(gate: gate, keys: { yap.keys }, send: { yap.engine.tell($0, topic: 1, to: $1) })
                session.onParting = { yap.engine.setParting($0, topic: 1, to: $1) }
                yap.engine.observeAsides { aside in DispatchQueue.main.async { session.receive(aside.data, from: aside.from.device) } }
                yap.engine.unlock()
                return session
            }
            sessions[0].playChime = { chimes.append($0) }
            func look() { for (yap, session) in zip(yaps, sessions) { session.setNear(yap.status.near.map { .init(identity: $0.identity, device: $0.device) }) } }
            await eventually("linked") { look(); return yaps.allSatisfy { $0.status.near.count == 1 } }
            look()
            try sessions[0].start(title: "Dinner", group: "", inviting: [people[1].card])
            await eventually("asked") { !sessions[1].invitations.isEmpty }
            try sessions[1].knock(XCTUnwrap(sessions[1].invitations.first))
            await eventually("chimed") { !chimes.isEmpty }
            sessions[1].heard(YapTableChime.synthesize(token: chimes[0], sampleRate: 16_000))
            await eventually("sits") { sessions[1].isSeated }
            let now = Date()
            XCTAssertNotNil(sessions[1].add(.init(text: "before", start: now - 2, end: now, voice: .mine)))
            await eventually("heard") { sessions[0].turns.map(\.text) == ["before"] }

            let ben = yaps[1]
            ben.conditions.set { $0.isGhostModeOn = true }
            // Something else has the engine look, before the app has said a word.
            if noticesFirst {
                ben.engine.tell(Data([1]), topic: 9)
                XCTAssertFalse(ben.engine.holdings.isRunning)
            }
            sessions[1].setOut(true)
            ben.engine.refresh()
            XCTAssertFalse(ben.engine.holdings.isRunning)
            await eventually("taken back, \(noticesFirst)", within: 10) { sessions[0].turns.isEmpty && sessions[0].absent == 1 }
            XCTAssertTrue(sessions[0].isSeated)
            await eventually("nothing is left of the link", within: 5) { ben.engine.holdings.links == 0 }

            ben.conditions.set { $0.isGhostModeOn = false }
            sessions[1].setOut(false)
            ben.engine.refresh()
            await eventually("back", within: 60) { look(); return sessions[0].present.count == 2 }
            XCTAssertTrue(sessions[0].turns.isEmpty, "and what was said before is not")
            let later = Date()
            XCTAssertNotNil(sessions[1].add(.init(text: "after", start: later, end: later, voice: .mine)))
            await eventually("goes on") { sessions[0].turns.map(\.text) == ["after"] }
        }
    }

    /// Only a ghost takes something back. Not somebody who turns Nearby off, nor Privacy Lock.
    func testTheLastWordIsOnlyForGhostMode() async throws {
        let ways: [(String, Bool, (YapMeshBench.Yap) -> Void)] = [
            ("Ghost Mode", true, { $0.conditions.set { $0.isGhostModeOn = true }; $0.engine.refresh() }),
            ("Ghost in My Yapper ID", true, { $0.conditions.set { $0.visibility = YapperVisibility(.ghost) }; $0.engine.refresh() }),
            ("Nearby", false, { $0.conditions.set { $0.isNearbyOn = false }; $0.engine.refresh() }),
            ("nobody can tell", false, { $0.conditions.set { $0.isGhostModeOn = nil }; $0.engine.refresh() }),
            ("Privacy Lock", false, { $0.engine.lock() }),
        ]
        for (name, isSaid, turn) in ways {
            let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), room = YapMeshLoopbackRoom(), heard = Box()
            let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshLoopbackTransport(room: room))
            let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshLoopbackTransport(room: room))
            a.engine.observeAsides { heard.add($0) }
            a.engine.unlock()
            b.engine.unlock()
            await eventually("linked before \(name)") { a.status.near.count == 1 && b.status.near.count == 1 }
            b.engine.setParting(Data([5]), topic: 1, to: [a.keys.deviceID])
            turn(b)
            await eventually("gone: \(name)") { a.status.near.isEmpty && b.engine.holdings.links == 0 }
            XCTAssertEqual(heard.all.map(\.data), isSaid ? [Data([5])] : [], name)
        }
    }

    /// Bonjour and TCP, where what was sent last can be lost when a connection is closed: Ada talks all the while.
    func testTheLastWordArrivesOverTheRealNetwork() async throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), heard = Box()
        let a = try YapMeshBench.Yap(self, ada, [ben], YapMeshNetworkTransport(usesPeerToPeer: false))
        let b = try YapMeshBench.Yap(self, ben, [ada], YapMeshNetworkTransport(usesPeerToPeer: false), kind: .mac)
        a.engine.observeAsides { heard.add($0) }
        a.engine.unlock()
        b.engine.unlock()
        for round in UInt8(1)...3 {
            await eventually("linked, round \(round)", within: 90) { a.status.near.count == 1 && b.status.near.count == 1 }
            let word = Data(repeating: round, count: 2_000)
            b.engine.setParting(word, topic: 1, to: [a.keys.deviceID])
            for _ in 0..<200 { a.engine.tell(Data(count: 1_000), topic: 1) }
            b.conditions.set { $0.isGhostModeOn = true }
            b.engine.refresh()
            XCTAssertFalse(b.engine.holdings.isRunning)
            for _ in 0..<200 { a.engine.tell(Data(count: 1_000), topic: 1) }
            await eventually("it came, round \(round)", within: 5) { heard.all.last?.data == word }
            await eventually("nothing is left, round \(round)", within: 5) { b.engine.holdings.links == 0 && a.status.near.isEmpty }
            b.conditions.set { $0.isGhostModeOn = false }
            b.engine.refresh()
        }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [YapMeshAside] = []
        var all: [YapMeshAside] { lock.withLock { list } }
        func add(_ aside: YapMeshAside) { lock.withLock { list.append(aside) } }
    }
}
