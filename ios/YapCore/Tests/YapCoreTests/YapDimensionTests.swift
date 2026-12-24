import XCTest
@testable import YapCore
@testable import YapMesh
@testable import YapSpaces

/// Who may look into what. A host has everything and can read nothing that is not for it.
final class YapDimensionTests: XCTestCase {
    private let place = YapSpaceTransform(position: [0, 1.4, -1.9])
    private let clock = YapMeshBench.Clock()
    /// With a hyphen, which Base64 never has: three letters turn up in a sealed parcel by chance.
    private static let ada = "Ada-Lovelace-Canary", ben = "Ben-Franklin-Canary"

    /// Ada's Mac hosts. Ben is in the group, Cat is a stranger, and Dan is in the group and does not know Ben.
    private struct Room {
        let mac, ben, cat, dan: YapSpaceBench
        let space: YapSpace
        let group: YapDimension
    }

    private func room() throws -> Room {
        let ada = try YapMeshBench.Person(Self.ada), ben = try YapMeshBench.Person(Self.ben), cat = try YapMeshBench.Person("Cat"), dan = try YapMeshBench.Person("Dan")
        let mac = try YapSpaceBench(ada, knows: [ben, dan], clock: clock)
        let space = try mac.engine.addSpace(name: "Living Room")
        let group = try mac.engine.addDimension("Movie Night", access: .group, members: [ben.card, dan.card], in: space.id)
        let room = Room(
            mac: mac, ben: try YapSpaceBench(ben, knows: [ada], clock: clock), cat: try YapSpaceBench(cat, knows: [ada], clock: clock),
            dan: try YapSpaceBench(dan, knows: [ada], clock: clock), space: space, group: group)
        for guest in [room.ben, room.cat, room.dan] {
            try guest.visit(mac)
            try guest.engine.keepOffer(space.id)
        }
        return room
    }

    private func titles(_ bench: YapSpaceBench, _ dimension: YapDimension) throws -> [String] { try bench.engine.pins(in: dimension.id).map(\.title).sorted() }

    func testAGroupIsOnlyForThoseInIt() throws {
        let room = try room()
        try room.mac.engine.addPin(.note("hunter2"), title: "Wi-Fi", surface: .wall, place: place, in: room.group.id) { $0.keepsInGroup = true }
        for guest in [room.ben, room.cat, room.dan] { try guest.visit(room.mac) }
        XCTAssertEqual(try titles(room.ben, room.group), ["Wi-Fi"])
        XCTAssertEqual(try titles(room.dan, room.group), ["Wi-Fi"])
        // Cat has the Space and is told nothing of the group, not even that there is one.
        XCTAssertEqual(try room.cat.engine.contents().rooms.map(\.dimensions), [[]])
        XCTAssertSpaceFailure(.notHere, try room.cat.engine.pins(in: room.group.id))
        let shown = try room.mac.engine.catalog().data
        for word in ["Movie Night", "hunter2", "Wi-Fi", Self.ada, Self.ben, room.ben.person.card.yapperID, room.mac.person.card.identityKey.base64EncodedString()] {
            XCTAssertNil(shown.range(of: Data(word.utf8)), word)
        }
    }

    func testAPersonalOneNeverLeaves() throws {
        let room = try room()
        let mine = try room.mac.engine.addDimension("Diary", access: .personal, in: room.space.id)
        let photo = try room.mac.engine.keep(YapSpaceBench.picture(), .jpeg)
        try room.mac.engine.addPin(.image(photo), title: "Private", surface: .wall, place: place, in: mine.id) { $0.keepsInGroup = true }
        let catalog = try room.mac.engine.catalog()
        XCTAssertEqual(catalog.parcels.map(\.access), [.group])
        for key in [nil, try YapDimensionState(name: "x", access: .group, members: [], space: room.space.id, people: .init(keys: room.mac.keys, contacts: []), now: clock.now).key] {
            XCTAssertThrowsError(try room.mac.engine.file(for: YapSpaceEngine.ticket(photo, key)))
        }
        // One that somebody sends all the same is not taken in.
        let state = try YapDimensionState(name: "Theirs", access: .personal, members: [], space: room.space.id, people: .init(keys: room.ben.keys, contacts: []), now: clock.now)
        try room.mac.engine.take(YapSpaceCatalog(spaces: room.ben.engine.catalog().spaces, parcels: [state.parcel()], beats: []))
        XCTAssertFalse(try room.mac.engine.contents().rooms[0].dimensions.contains { $0.name == "Theirs" })
    }

    /// A file that is lost here is asked of visitors, and that alone says that there is something.
    func testVisitorsAreNotAskedForWhatIsNotTheirs() throws {
        let mac = try YapSpaceBench(.init("Ada"), clock: clock)
        let shared = try mac.engine.addSpace(name: "Shared"), own = try mac.engine.addSpace(name: "Own")
        var hashes: [String: String] = [:]
        for (name, space, access, side) in [("open", shared, YapDimensionAccess.public, 90), ("diary", shared, .personal, 91), ("closed", own, .public, 92)] {
            let dimension = try mac.engine.addDimension(name, access: access, in: space.id), photo = try mac.engine.keep(YapSpaceBench.picture(side), .jpeg)
            try mac.engine.addPin(.image(photo), surface: .wall, place: place, in: dimension.id)
            hashes[name] = photo.hash
        }
        try mac.engine.setShared(own.id, false)
        for name in try mac.files.names() where name != YapSpaceEngine.indexName { try mac.files.remove(name) }
        XCTAssertEqual(try mac.engine.missing(onlyShared: true).map(\.asset.hash), [hashes["open"]])
        XCTAssertEqual(Set(try mac.engine.missing().map(\.asset.hash)), Set([hashes["open"], hashes["closed"]].compactMap { $0 }), "a personal one is asked of nobody")
    }

    func testWhatIsPublicIsForAnybody() throws {
        let room = try room()
        let open = try room.mac.engine.addDimension("Hello", access: .public, in: room.space.id)
        let photo = try room.mac.engine.keep(YapSpaceBench.picture(200), .jpeg)
        try room.mac.engine.addPin(.image(photo), title: "Menu", surface: .table, place: place, in: open.id)
        try room.cat.visit(room.mac)
        XCTAssertEqual(try titles(room.cat, open), ["Menu"])
        XCTAssertEqual(try room.cat.engine.data(of: photo), YapSpaceBench.picture(200))
        XCTAssertSpaceFailure(.notAllowed, try room.cat.engine.addPin(.preset(.star), surface: .wall, place: place, in: open.id), "to look at, not to write on")
        // It stays when Ada goes.
        clock.advance(3_600)
        room.cat.engine.settle()
        XCTAssertEqual(try titles(room.cat, open), ["Menu"])
    }

    // MARK: When somebody goes

    func testPinsOfAGroupGoWithTheirAuthor() throws {
        let room = try room()
        room.ben.engine.setHere(room.space.id, true)
        let song = try room.ben.engine.keep(YapSpaceBench.picture(300), .jpeg)
        let gone = try room.ben.engine.addPin(.image(song), title: "Tonight", surface: .table, place: place, in: room.group.id)
        try room.ben.engine.addPin(.note("hunter2"), title: "Wi-Fi", surface: .wall, place: place, in: room.group.id) { $0.keepsInGroup = true }
        try room.ben.visit(room.mac)
        try room.dan.visit(room.mac)
        XCTAssertEqual(try titles(room.mac, room.group), ["Tonight", "Wi-Fi"])
        XCTAssertEqual(try titles(room.dan, room.group), ["Tonight", "Wi-Fi"], "passed on by the host, from somebody Dan does not know")
        XCTAssertEqual(try room.dan.engine.author(of: gone, in: room.group.id)?.name, Self.ben)
        XCTAssertEqual(try room.dan.engine.data(of: song), YapSpaceBench.picture(300))
        // Ben goes home.
        room.ben.engine.setHere(room.space.id, false)
        clock.advance(YapSpacePresence.lifetime + 1)
        for bench in [room.mac, room.dan] {
            XCTAssertEqual(try titles(bench, room.group), ["Wi-Fi"], "also before anybody has tidied up")
            bench.engine.settle()
            XCTAssertFalse(bench.engine.isHere(song), "nor is its file kept")
            XCTAssertEqual(try titles(room.mac, room.group), ["Wi-Fi"])
        }
        XCTAssertFalse(try room.mac.again(knows: [room.ben.person]).pins(in: room.group.id).contains { $0.id == gone.id }, "it was never written down")
        XCTAssertEqual(try titles(room.ben, room.group), ["Tonight", "Wi-Fi"], "Ben still has his own")
        // And they are back when he is.
        room.ben.engine.setHere(room.space.id, true)
        try room.ben.visit(room.mac)
        XCTAssertEqual(try titles(room.mac, room.group), ["Tonight", "Wi-Fi"])
    }

    func testOnesOwnGroupPinsAreOnlyShownWhileOneIsThere() throws {
        let room = try room()
        try room.mac.engine.addPin(.preset(.heart), title: "Ada’s", surface: .floating, place: place, in: room.group.id)
        try room.ben.visit(room.mac)
        XCTAssertEqual(try titles(room.ben, room.group), [], "the Mac hosts, and Ada is not there")
        room.mac.engine.setHere(room.space.id, true)
        try room.ben.visit(room.mac)
        XCTAssertEqual(try titles(room.ben, room.group), ["Ada’s"])
    }

    /// The Mac at home hosts, and its owner walks in with their iPhone.
    func testOnesOwnIPhoneSaysThatOneIsThere() throws {
        let room = try room(), phone = try YapSpaceBench(room.mac.person, knows: [room.ben.person, room.dan.person], clock: clock)
        try phone.visit(room.mac)
        try phone.engine.keepOffer(room.space.id)
        try phone.engine.addPin(.preset(.star), title: "From the iPhone", surface: .table, place: place, in: room.group.id)
        try phone.visit(room.mac)
        try room.ben.visit(room.mac)
        XCTAssertEqual(try titles(room.ben, room.group), [])
        phone.engine.setHere(room.space.id, true)
        try phone.visit(room.mac)
        try room.ben.visit(room.mac)
        XCTAssertEqual(try titles(room.ben, room.group), ["From the iPhone"])
        clock.advance(YapSpacePresence.lifetime + 1)
        try room.dan.visit(room.mac)
        XCTAssertEqual(try titles(room.dan, room.group), [])
    }

    func testOnlyAPersonOfTheGroupCanSayThatTheyAreThere() throws {
        let room = try room()
        let state = try YapDimensionState(room.mac.engine.catalog().parcels[0], people: .init(keys: room.ben.keys, contacts: [room.mac.person.card]))
        let beat = try state.beat(people: .init(keys: room.ben.keys, contacts: []), now: clock.now)
        XCTAssertEqual(state.read(beat: beat, now: clock.now)?.author, room.ben.person.card.yapperID)
        XCTAssertNil(state.read(beat: beat, now: clock.now + YapSpacePresence.lifetime + 1), "an old one, played again")
        let stranger = try state.beat(people: .init(keys: room.cat.keys, contacts: []), now: clock.now)
        XCTAssertNil(state.read(beat: stranger, now: clock.now))
        XCTAssertNil(state.read(beat: YapMesh.randomBytes(200), now: clock.now))
    }

    // MARK: Who writes what

    func testNobodyWritesForSomebodyElse() throws {
        let room = try room()
        let pin = try room.mac.engine.addPin(.note("mine"), title: "Ada’s", surface: .wall, place: place, in: room.group.id) { $0.keepsInGroup = true }
        try room.ben.visit(room.mac)
        XCTAssertSpaceFailure(.notAllowed, try room.ben.engine.changePin(pin.id, in: room.group.id) { $0.title = "Ben’s" })
        XCTAssertSpaceFailure(.notAllowed, try room.ben.engine.removePin(pin.id, in: room.group.id))
        XCTAssertSpaceFailure(.notAllowed, try room.ben.engine.changeDimension(room.group.id, name: "Ben’s"))
        // With keys of his own he can sign that Ada said something, and nobody believes it.
        var state = try YapDimensionState(room.mac.engine.catalog().parcels[0], people: .init(keys: room.ben.keys, contacts: [room.mac.person.card]))
        XCTAssertSpaceFailure(.notAllowed, try state.put(pin, people: .init(keys: room.ben.keys, contacts: [])))
    }

    func testAPinIsChangedAndRemovedForEverybody() throws {
        let room = try room()
        let pin = try room.mac.engine.addPin(.note("one"), title: "Note", surface: .wall, place: place, in: room.group.id) { $0.keepsInGroup = true }
        try room.ben.visit(room.mac)
        try room.mac.engine.changePin(pin.id, in: room.group.id) { ($0.title, $0.place) = ("Moved", self.place.moved(by: [1, 0, 0]).scaled(to: 2)) }
        try room.ben.visit(room.mac)
        XCTAssertEqual(try room.ben.engine.pins(in: room.group.id).map(\.place.scale), [2])
        try room.mac.engine.removePin(pin.id, in: room.group.id)
        try room.ben.visit(room.mac)
        XCTAssertEqual(try titles(room.ben, room.group), [])
        // Dan was away and still has it. It does not come back from him.
        try room.dan.visit(room.mac)
        XCTAssertEqual(try titles(room.mac, room.group), [])
    }

    func testWhoeverIsTakenOutReadsNothingNew() throws {
        let room = try room()
        try room.ben.visit(room.mac)
        try room.mac.engine.changeDimension(room.group.id, members: [room.dan.person.card])
        try room.mac.engine.addPin(.note("without Ben"), title: "New", surface: .wall, place: place, in: room.group.id) { $0.keepsInGroup = true }
        try room.ben.visit(room.mac)
        try room.dan.visit(room.mac)
        XCTAssertEqual(try titles(room.ben, room.group), [])
        XCTAssertEqual(try titles(room.dan, room.group), ["New"])
        XCTAssertNil(room.mac.engine.me.flatMap { _ in try? YapDimensionState(room.mac.engine.catalog().parcels[0], people: .init(keys: room.ben.keys, contacts: [room.mac.person.card])) })
    }

    func testAChangedParcelIsNotBelieved() throws {
        let room = try room(), parcel = try room.mac.engine.catalog().parcels[0]
        let people = YapSpacePeople(keys: room.ben.keys, contacts: [room.mac.person.card])
        XCTAssertNoThrow(try YapDimensionState(parcel, people: people))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: YapSpaces.encode(parcel)) as? [String: Any])
        for (key, value) in [("access", "public"), ("epoch", 2), ("space", "00"), ("id", UUID().uuidString)] as [(String, Any)] {
            let before = json[key]
            json[key] = value
            let changed = try YapSpaces.decode(YapDimensionParcel.self, JSONSerialization.data(withJSONObject: json))
            XCTAssertThrowsError(try YapDimensionState(changed, people: people), key)
            json[key] = before
        }
    }

    func testTheKeysInAParcelDoNotSayHowManyThereAre() throws {
        let room = try room(), others = try (0..<5).map { try YapMeshBench.Person("P\($0)") }
        let people = YapSpacePeople(keys: room.mac.keys, contacts: others.map(\.card))
        for (count, wraps) in [(1, 4), (3, 4), (4, 8), (5, 8)] {
            let state = try YapDimensionState(
                name: "G", access: .group, members: others.prefix(count).map(\.card), space: room.space.id, people: people, now: clock.now)
            XCTAssertEqual(try state.parcel().wraps.count, wraps)
        }
    }

    func testADimensionDeletedHereDoesNotComeBack() throws {
        let room = try room()
        try room.ben.engine.removeDimension(room.group.id)
        try room.ben.visit(room.mac)
        XCTAssertEqual(try room.ben.engine.contents().rooms[0].dimensions, [])
        XCTAssertEqual(try room.ben.again(knows: [room.mac.person]).contents().rooms[0].dimensions, [])
        XCTAssertEqual(try room.mac.engine.contents().rooms[0].dimensions.count, 1, "Ada still has it")
    }

    func testSomebodyWithoutAnIDHasRoomsAndNoDimensions() throws {
        let nobody = try YapSpaceBench(.init("Nobody"), hasIdentity: false), space = try nobody.engine.addSpace(name: "Room")
        XCTAssertSpaceFailure(.noIdentity, try nobody.engine.addDimension("Mine", access: .personal, in: space.id))
        XCTAssertEqual(try nobody.engine.contents().hasIdentity, false)
    }
}
