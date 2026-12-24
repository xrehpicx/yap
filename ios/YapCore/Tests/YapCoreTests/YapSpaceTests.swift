import CoreGraphics
import CryptoKit
import ImageIO
import Network
import simd
import XCTest
@testable import YapCore
@testable import YapMesh
@testable import YapSpaces

/// Devices of made-up people for the tests of Spaces. Everything is in memory.
final class YapSpaceBench: @unchecked Sendable {
    let person: YapMeshBench.Person
    let keys: YapperMeshKeys
    let files = YapSpaceMemoryFiles()
    let secrets = YapperMemorySecrets()
    let isSavedLocked = YapMeshBench.Flag(false)
    let gate: YapSpaceGate
    let clock: YapMeshBench.Clock
    let engine: YapSpaceEngine

    init(_ person: YapMeshBench.Person, knows others: [YapMeshBench.Person] = [], clock: YapMeshBench.Clock = .init(), hasIdentity: Bool = true) throws {
        self.person = person
        self.clock = clock
        let keys = try person.keys(now: clock.now), saved = isSavedLocked
        self.keys = keys
        gate = YapSpaceGate { saved.isOn }
        gate.say(false)
        let cards = others.map(\.card)
        engine = YapSpaceEngine(
            gate: gate, files: files, secrets: secrets,
            people: { hasIdentity ? YapSpacePeople(keys: keys, contacts: cards) : nil }, now: { clock.now })
    }

    /// The same device, opened again.
    func again(knows others: [YapMeshBench.Person] = []) -> YapSpaceEngine {
        let keys = keys, cards = others.map(\.card), clock = clock
        return YapSpaceEngine(
            gate: gate, files: files, secrets: secrets, people: { YapSpacePeople(keys: keys, contacts: cards) }, now: { clock.now })
    }

    /// Goes to a host: what a visit does, without a network.
    func visit(_ host: YapSpaceBench) throws {
        func over(_ catalog: YapSpaceCatalog) throws -> YapSpaceCatalog { try YapSpaceCatalog(data: catalog.data) }
        let shown = try over(host.engine.catalog())
        try engine.take(shown)
        let mine = try engine.catalog(only: shown.spaceIDs)
        if !mine.spaces.isEmpty {
            try host.engine.take(over(mine))
            try engine.take(over(host.engine.catalog()))
            for (ticket, _, _) in try host.engine.missing() { if let file = try? engine.file(for: ticket) { try host.engine.take(file, for: ticket) } }
        }
        for (ticket, _, space) in try engine.missing() where shown.spaceIDs.contains(space) {
            if let file = try? host.engine.file(for: ticket) { try engine.take(file, for: ticket) }
        }
    }

    static func picture(_ side: Int = 64, _ gray: CGFloat = 0.5, exif: Bool = false) -> Data {
        let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for row in 0..<8 { for column in 0..<8 {
            context.setFillColor(CGColor(gray: (row + column) % 2 == 0 ? gray : 1 - gray, alpha: 1))
            context.fill(CGRect(x: column * side / 8, y: row * side / 8, width: side / 8, height: side / 8))
        } }
        let data = NSMutableData(), destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        let gps = [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.97, kCGImagePropertyGPSLatitudeRef: "N"]] as CFDictionary
        CGImageDestinationAddImage(destination, context.makeImage()!, exif ? gps : nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// As a trainer writes it.
    static func ply(_ count: Int = 3) -> Data {
        let names = ["x", "y", "z", "nx", "ny", "nz", "f_dc_0", "f_dc_1", "f_dc_2", "opacity", "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3"]
        var data = Data("ply\nformat binary_little_endian 1.0\nelement vertex \(count)\n".utf8)
        for name in names { data += Data("property float \(name)\n".utf8) }
        data += Data("end_header\n".utf8)
        for index in 0..<count {
            let values: [Float] = [Float(index), 1, -2, 0, 0, 0, 0.5, 0.25, -0.5, 2, -4, -4, -3, 2, 0, 0, 0]
            for value in values { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        }
        return data
    }
}

func XCTAssertSpaceFailure<T>(
    _ expected: YapSpaces.Failure, _ body: @autoclosure () throws -> T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
) {
    XCTAssertThrowsError(try body(), message, file: file, line: line) { XCTAssertEqual($0 as? YapSpaces.Failure, expected, message, file: file, line: line) }
}

/// The room itself: open, signed by nobody in particular, and passed on by anybody.
final class YapSpaceTests: XCTestCase {
    private let place = YapSpaceTransform(position: [0.5, 1.2, -1.9])

    func testWhereAPinIsStaysTheSame() throws {
        let turned = YapSpaceTransform(position: [1.25, -0.5, 3], rotation: .init(angle: 0.7, axis: [0, 1, 0]), scale: 2.5)
        let read = try YapSpaces.decode(YapSpaceTransform.self, YapSpaces.encode(turned))
        XCTAssertEqual(read.position, turned.position)
        XCTAssertEqual(read.scale, 2.5)
        XCTAssertEqual(simd_dot(read.rotation.vector, turned.rotation.vector), 1, accuracy: 0.000_01)
        let wild = YapSpaceTransform(position: [.nan, .infinity, 9_999], rotation: .init(ix: 0, iy: 0, iz: 0, r: 0), scale: -3)
        XCTAssertEqual(wild.position, [0, 0, YapSpaceTransform.reach])
        XCTAssertEqual(wild.scale, YapSpaceTransform.scales.lowerBound)
        XCTAssertEqual(wild.rotation.length, 1, accuracy: 0.000_1)
        XCTAssertThrowsError(try YapSpaces.decode(YapSpaceTransform.self, Data("[1,2,3]".utf8)))
    }

    func testARoomIsKeptWithWhatIsInIt() throws {
        let ada = try YapSpaceBench(.init("Ada"))
        let space = try ada.engine.addSpace(name: "Living Room")
        let mine = try ada.engine.addDimension("Mine", access: .personal, in: space.id)
        let photo = try ada.engine.keep(YapSpaceBench.picture(), .jpeg)
        let pin = try ada.engine.addPin(.image(photo), title: "Goa", surface: .wall, place: place, in: mine.id)
        let again = ada.again()
        XCTAssertEqual(try again.contents().rooms.map(\.space.name), ["Living Room"])
        XCTAssertEqual(try again.pins(in: mine.id), [pin])
        XCTAssertEqual(try again.data(of: photo), YapSpaceBench.picture())
        XCTAssertEqual(try again.pins(in: mine.id).first?.place.position, place.position)
    }

    func testNothingCanBeReadOnTheDisk() throws {
        let ada = try YapSpaceBench(.init("Ada"))
        let space = try ada.engine.addSpace(name: "Living Room"), mine = try ada.engine.addDimension("Secret Plans", access: .personal, in: space.id)
        try ada.engine.addPin(.note("the safe is behind the mirror"), surface: .wall, place: place, in: mine.id)
        _ = try ada.engine.keep(YapSpaceBench.picture(), .jpeg)
        let bytes = ada.files.bytes
        for word in ["Living Room", "Secret Plans", "mirror", "Ada", space.id] { XCTAssertNil(bytes.range(of: Data(word.utf8)), word) }
        XCTAssertNil(bytes.range(of: YapSpaceBench.picture().prefix(40)))
    }

    func testAFileWithoutItsKeyIsLeftAlone() throws {
        let ada = try YapSpaceBench(.init("Ada"))
        try ada.engine.addSpace(name: "Room")
        let before = ada.files.bytes
        try ada.secrets.remove(YapSpaceEngine.keyAccount)
        XCTAssertSpaceFailure(.unreadable, try ada.again().contents())
        XCTAssertSpaceFailure(.unreadable, try ada.again().addSpace(name: "Another"))
        XCTAssertEqual(ada.files.bytes, before)
    }

    func testOnlyWhoeverMadeASpaceChangesIt() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock()
        let mac = try YapSpaceBench(ada, knows: [ben], clock: clock), phone = try YapSpaceBench(ben, knows: [ada], clock: clock)
        let space = try mac.engine.addSpace(name: "Studio")
        try phone.visit(mac)
        XCTAssertEqual(try phone.engine.contents().nearby.map(\.space.name), ["Studio"], "offered, and not kept by itself")
        XCTAssertTrue(try phone.engine.contents().rooms.isEmpty)
        try phone.engine.keepOffer(space.id)
        XCTAssertEqual(try phone.engine.contents().rooms.map(\.isMine), [false])
        XCTAssertSpaceFailure(.notAllowed, try phone.engine.changeSpace(space.id, name: "Ben’s"))
        try mac.engine.changeSpace(space.id, name: "Big Studio")
        try phone.visit(mac)
        XCTAssertEqual(try phone.engine.contents().rooms.map(\.space.name), ["Big Studio"])
        // Somebody else's key gives another id, so there is no second one with this.
        XCTAssertThrowsError(try YapSpaceRecord(YapSpace(id: space.id, name: "Forged", planes: [], createdAt: clock.now, revision: 9), signedBy: .init()))
    }

    /// Received once it is there without the host, and anybody passes it on.
    func testASpaceStaysAndIsPassedOnByAnybody() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), cat = try YapMeshBench.Person("Cat"), clock = YapMeshBench.Clock()
        let mac = try YapSpaceBench(ada, clock: clock), phone = try YapSpaceBench(ben, clock: clock), third = try YapSpaceBench(cat, clock: clock)
        let space = try mac.engine.addSpace(name: "Cafe")
        try phone.visit(mac)
        try phone.engine.keepOffer(space.id)
        try third.visit(phone)
        XCTAssertEqual(try third.engine.contents().nearby.map(\.space), [space], "from somebody who never made it")
        try third.engine.keepOffer(space.id)
        XCTAssertEqual(try third.again().contents().rooms.map(\.space), [space])
        try phone.engine.setShared(space.id, false)
        XCTAssertTrue(try phone.engine.catalog().spaces.isEmpty)
    }

    func testALeaseIsSignedAndRunsOut() throws {
        let now = YapMeshBench.start, key = Curve25519.Signing.PrivateKey(), carrier = Curve25519.Signing.PrivateKey()
        let space = try YapSpace(id: YapSpace.id(of: key.publicKey.rawRepresentation), name: "Cafe", planes: [], createdAt: now)
        let record = try YapSpaceRecord(space, signedBy: key), other = try YapSpaceRecord(space.changed(name: "Bar"), signedBy: key)
        let lease = try YapSpaceLease(for: record, signedBy: carrier, now: now)
        XCTAssertTrue(lease.isGood(for: record, now: now + 60))
        XCTAssertTrue(try YapSpaces.decode(YapSpaceLease.self, YapSpaces.encode(lease)).isGood(for: record, now: now + 60))
        XCTAssertFalse(lease.isGood(for: other, now: now + 60), "for this one and no other")
        XCTAssertFalse(lease.isGood(for: record, now: now + YapSpaceLease.lifetime + 1))
        XCTAssertFalse(lease.isGood(for: record, now: now - 3_600))
        // It says nothing of who passes it on.
        let ada = try YapSpaceBench(.init("Ada"))
        try ada.engine.addSpace(name: "Cafe")
        let shown = try ada.engine.catalog().data
        for secret in [ada.person.card.yapperID, ada.person.card.identityKey.base64EncodedString(), "Ada"] {
            XCTAssertNil(shown.range(of: Data(secret.utf8)), secret)
        }
    }

    func testAnOfferGoesWithItsLease() throws {
        let clock = YapMeshBench.Clock()
        let mac = try YapSpaceBench(.init("Ada"), clock: clock), phone = try YapSpaceBench(.init("Ben"), clock: clock)
        let space = try mac.engine.addSpace(name: "Cafe")
        try phone.visit(mac)
        clock.advance(YapSpaceLease.lifetime + 1)
        phone.engine.settle()
        XCTAssertTrue(try phone.engine.contents().nearby.isEmpty)
        XCTAssertSpaceFailure(.notHere, try phone.engine.keepOffer(space.id))
    }

    /// The engine is there before somebody has an ID, and before they know anybody.
    func testANewIDAndANewContactAreSeen() throws {
        final class Now: @unchecked Sendable { var people: YapSpacePeople? }
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), now = Now(), gate = YapSpaceGate { false }
        gate.say(false)
        let engine = YapSpaceEngine(gate: gate, files: YapSpaceMemoryFiles(), secrets: YapperMemorySecrets(), people: { now.people })
        let space = try engine.addSpace(name: "Room")
        XCTAssertSpaceFailure(.noIdentity, try engine.addDimension("Mine", access: .personal, in: space.id))
        let keys = try ada.keys(now: Date())
        now.people = YapSpacePeople(keys: keys, contacts: [])
        engine.reloadPeople()
        XCTAssertNoThrow(try engine.addDimension("Mine", access: .personal, in: space.id))
        now.people = YapSpacePeople(keys: keys, contacts: [ben.card])
        engine.reloadPeople()
        XCTAssertNoThrow(try engine.addDimension("Us", access: .group, members: [ben.card], in: space.id))
        XCTAssertEqual(try engine.contents().rooms[0].dimensions.count, 2)
    }

    // MARK: Privacy Lock

    func testTheLockShutsEverything() throws {
        let ada = try YapSpaceBench(.init("Ada")), other = try YapSpaceBench(.init("Ben"))
        let space = try ada.engine.addSpace(name: "Room"), mine = try ada.engine.addDimension("Mine", access: .public, in: space.id)
        let photo = try ada.engine.keep(YapSpaceBench.picture(), .jpeg)
        try ada.engine.addPin(.image(photo), surface: .wall, place: place, in: mine.id)
        try ada.engine.setHostOn(true)
        try ada.engine.take(other.engine.catalog())
        XCTAssertTrue(ada.engine.isHolding)
        let before = ada.files.bytes
        func shut(_ why: String) {
            XCTAssertSpaceFailure(.locked, try ada.engine.contents(), why)
            XCTAssertSpaceFailure(.locked, try ada.engine.pins(in: mine.id), why)
            XCTAssertSpaceFailure(.locked, try ada.engine.data(of: photo), why)
            XCTAssertSpaceFailure(.locked, try ada.engine.catalog(), why)
            XCTAssertSpaceFailure(.locked, try ada.engine.file(for: YapSpaceEngine.ticket(photo, nil)), why)
            XCTAssertSpaceFailure(.locked, try ada.engine.addSpace(name: "Another"), why)
            XCTAssertSpaceFailure(.locked, try ada.engine.take(YapSpaceCatalog(spaces: [], parcels: [], beats: [])), why)
            XCTAssertNil(ada.engine.isHostOn, why)
            XCTAssertFalse(ada.engine.isHolding, why)
            XCTAssertEqual(ada.files.bytes, before, why)
        }
        ada.engine.lock()
        XCTAssertFalse(ada.engine.isHolding)
        shut("the app has said so")
        ada.engine.unlock()
        XCTAssertEqual(try ada.engine.pins(in: mine.id).count, 1)
        // Saved by somebody else, and nobody has told the engine.
        ada.isSavedLocked.isOn = true
        shut("what is saved says so")
        // Nobody has said anything yet.
        XCTAssertTrue(YapSpaceGate { false }.isLocked)
    }

    func testAHostIsOnlyThereWhenItMayBe() {
        XCTAssertTrue(YapSpaceHosting.isAllowed(isPrivacyLocked: false, isGhost: false, isHostOn: true))
        for (lock, ghost, host) in [(true, false, true), (nil, false, true), (false, true, true), (false, nil, true), (false, false, false), (false, false, nil)] as [(Bool?, Bool?, Bool?)] {
            XCTAssertFalse(YapSpaceHosting.isAllowed(isPrivacyLocked: lock, isGhost: ghost, isHostOn: host), "\([lock, ghost, host])")
        }
    }

    // MARK: Over the network

    func testAVisitOverTheNetwork() async throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock(Date())
        let mac = try YapSpaceBench(ada, knows: [ben], clock: clock), phone = try YapSpaceBench(ben, knows: [ada], clock: clock)
        let space = try mac.engine.addSpace(name: "Studio")
        let group = try mac.engine.addDimension("Crew", access: .group, members: [ben.card], in: space.id)
        let wifi = try mac.engine.keep(YapSpaceBench.picture(900), .jpeg)
        try mac.engine.addPin(.image(wifi), title: "Wi-Fi", surface: .wall, place: place, in: group.id) { $0.keepsInGroup = true }
        try mac.engine.setHostOn(true)
        let isOpen = YapMeshBench.Flag(true)
        let host = YapSpaceHost(engine: mac.engine, usesPeerToPeer: false) { isOpen.isOn && mac.engine.isHostOn == true }
        host.settle()
        defer { host.stop() }
        await eventually("it listens") { host.port.map { $0.rawValue != 0 } == true }
        let visitor = YapSpaceVisitor(engine: phone.engine, usesPeerToPeer: false) { true }
        let there = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(host.port))
        try await visitor.visit(there)
        XCTAssertEqual(try phone.engine.contents().nearby.map(\.dimensions), [1])
        try phone.engine.keepOffer(space.id)
        // Ben brings something, and takes along what is there.
        let own = try phone.engine.keep(YapSpaceBench.picture(500, 0.2), .jpeg)
        try phone.engine.addPin(.image(own), title: "Trip", surface: .table, place: place, in: group.id)
        phone.engine.setHere(space.id, true)
        try await visitor.visit(there)
        XCTAssertEqual(try phone.engine.data(of: wifi), YapSpaceBench.picture(900))
        XCTAssertEqual(try mac.engine.pins(in: group.id).map(\.title).sorted(), ["Trip", "Wi-Fi"])
        XCTAssertEqual(try mac.engine.data(of: own), YapSpaceBench.picture(500, 0.2))
        // The lock comes on: nobody is answered any more, and there is no port.
        isOpen.isOn = false
        do {
            try await visitor.visit(there)
            XCTFail("answered under the lock")
        } catch {}
        host.settle()
        XCTAssertFalse(host.isRunning)
    }

    func testWhatIsNotACatalogIsRefused() throws {
        XCTAssertThrowsError(try YapSpaceCatalog(data: Data("{}".utf8)))
        XCTAssertSpaceFailure(.tooLarge, try YapSpaceCatalog(data: Data(count: YapSpaceCatalog.maxBytes + 1)))
        for _ in 0..<500 { XCTAssertThrowsError(try YapSpaceCatalog(data: YapMesh.randomBytes(Int.random(in: 0...300)))) }
    }

    // MARK: Files

    func testAFileIsWhatItSaysItIs() throws {
        XCTAssertNoThrow(try YapSpaceAsset(YapSpaceBench.picture(), .jpeg))
        XCTAssertNoThrow(try YapSpaceAsset(Data([0x50, 0x4B, 0x03, 0x04, 1]), .usdz))
        XCTAssertNoThrow(try YapSpaceAsset(Data([0, 0, 0, 24]) + Data("ftypmp42".utf8), .mp4))
        XCTAssertSpaceFailure(.malformed, try YapSpaceAsset(Data("#!/bin/sh".utf8), .usdz))
        XCTAssertSpaceFailure(.malformed, try YapSpaceAsset(YapSpaceBench.picture(), .png))
        XCTAssertSpaceFailure(.malformed, try YapSpaceAsset(Data(), .reality))
        XCTAssertEqual(YapSpaceAsset.Format(fileExtension: "PLY"), .splat)
        XCTAssertNil(YapSpaceAsset.Format(fileExtension: "exe"))
    }

    func testFilesThatNothingShowsAreGone() throws {
        let ada = try YapSpaceBench(.init("Ada"))
        let space = try ada.engine.addSpace(name: "Room"), mine = try ada.engine.addDimension("Mine", access: .personal, in: space.id)
        let photo = try ada.engine.keep(YapSpaceBench.picture(), .jpeg)
        let pin = try ada.engine.addPin(.image(photo), surface: .wall, place: place, in: mine.id)
        try ada.engine.removePin(pin.id, in: mine.id)
        XCTAssertFalse(ada.engine.isHere(photo))
        XCTAssertTrue(try ada.engine.pins(in: mine.id).isEmpty)
        XCTAssertEqual(try ada.files.names(), [YapSpaceEngine.indexName])
    }

    // MARK: Splats

    func testASplatIsRead() throws {
        let cloud = try YapSplatCloud(ply: YapSpaceBench.ply())
        XCTAssertEqual(cloud.count, 3)
        XCTAssertEqual(cloud.positions[2], [2, 1, -2])
        XCTAssertEqual(cloud.scales[0], [-4, -4, -3])
        XCTAssertEqual(cloud.rotations[0], [0, 0, 0, 1], "w last, and of length one")
        XCTAssertEqual(cloud.opacities[0], 2)
        XCTAssertThrowsError(try YapSplatCloud(ply: YapSpaceBench.ply().dropLast(4) + Data()))
        XCTAssertThrowsError(try YapSplatCloud(ply: Data("ply\nformat ascii 1.0\nelement vertex 1\nend_header\n".utf8)))
        XCTAssertThrowsError(try YapSplatCloud(ply: YapSpaceBench.picture()))
    }

    func testPhotosAreTheWayRoundWhereThereAreNoSplats() throws {
        let splat = try YapSpaceAsset(YapSpaceBench.ply(), .splat), photo = try YapSpaceAsset(YapSpaceBench.picture(), .jpeg)
        XCTAssertEqual(YapSpaceWalk.choose(.init(splat: splat, photos: [photo]), supportsSplats: true), .splat(splat))
        XCTAssertEqual(YapSpaceWalk.choose(.init(splat: splat, photos: [photo]), supportsSplats: false), .photos([photo]))
        XCTAssertEqual(YapSpaceWalk.choose(.init(splat: splat), supportsSplats: false), .plain)
        XCTAssertEqual(YapSpaceWalk.choose(nil, supportsSplats: true), .plain)
    }

    func testThePhotosOfASplatAreKeptOnlyWhenSomebodySaidSo() throws {
        XCTAssertEqual(YapSplatPhotoChoice.preselected, .keepEncrypted)
        XCTAssertEqual(YapSplatPhotoChoice.keepEncrypted.label, "Keep, encrypted")
        let mac = try YapSpaceBench(.init("Ada"))
        let space = try mac.engine.addSpace(name: "Room"), open = try mac.engine.addDimension("Open", access: .public, in: space.id)
        XCTAssertNil(try mac.engine.contents().splatPhotos, "nobody was asked yet")
        try mac.engine.keepSources([YapSpaceBench.picture()], of: open.id)
        XCTAssertTrue(try mac.engine.sources(of: open.id).isEmpty)
        try mac.engine.setSplatPhotos(.keepEncrypted)
        try mac.engine.keepSources([YapSpaceBench.picture()], of: open.id)
        let kept = try XCTUnwrap(mac.engine.sources(of: open.id).first)
        XCTAssertEqual(try mac.engine.data(of: kept), YapSpaceBench.picture())
        XCTAssertNil(mac.files.bytes.range(of: YapSpaceBench.picture().prefix(40)))
        XCTAssertEqual(try mac.again().contents().splatPhotos, .keepEncrypted, "asked once")
        // They go to nobody, not even out of a public one.
        XCTAssertThrowsError(try mac.engine.file(for: YapSpaceEngine.ticket(kept, nil)))
    }

    // MARK: Snapshots

    func testASnapshotShowsNoMoreThanItMay() throws {
        let ada = try YapSpaceBench(.init("Ada"))
        let space = try ada.engine.addSpace(name: "Room"), mine = try ada.engine.addDimension("Mine", access: .personal, in: space.id)
        func pin(_ choose: (inout YapSpacePin) -> Void) throws -> YapSpacePin {
            try ada.engine.addPin(.preset(.star), surface: .floating, place: place, in: mine.id, choose)
        }
        let plain = try pin { _ in }, open = try pin { $0.isViewOnly = false }, hidden = try pin { $0.hidesFromSnapshots = true }
        let both = try pin { ($0.isViewOnly, $0.hidesFromSnapshots) = (false, true) }
        XCTAssertEqual(YapSpaceSnapshot.plan([plain, open, hidden, both]), [
            plain.id: .outline, open.id: .picture, hidden.id: .nothing, both.id: .nothing
        ])
        XCTAssertTrue(plain.isViewOnly && !plain.keepsInGroup && !plain.hidesFromSnapshots, "what a new one begins with")
    }

    func testACopyToLookAtSaysNothingOfWhereItWasTaken() throws {
        let original = YapSpaceBench.picture(3_000, exif: true)
        XCTAssertNotNil(CGImageSourceCreateWithData(original as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }?[kCGImagePropertyGPSDictionary])
        let copy = try XCTUnwrap(YapSpacePicture.displayCopy(original))
        XCTAssertLessThanOrEqual(copy.count, YapTablePhoto.maxBytes)
        let properties = try XCTUnwrap(CGImageSourceCreateWithData(copy as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] })
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertLessThanOrEqual(try XCTUnwrap(properties[kCGImagePropertyPixelWidth] as? Int), YapTablePhoto.side)
        XCTAssertNil(YapSpacePicture.displayCopy(Data("no picture".utf8)))
    }
}
