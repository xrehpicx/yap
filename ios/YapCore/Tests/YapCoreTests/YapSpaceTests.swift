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

    // MARK: Rooms that were scanned

    private static func matrix(_ position: SIMD3<Float>, _ rotation: simd_quatf = .init(ix: 0, iy: 0, iz: 0, r: 1)) -> simd_float4x4 {
        YapSpaceTransform(position: position, rotation: rotation).matrix
    }

    /// As RoomPlan has it: measured from the hand that held the iPhone, turned to nothing, and half the walls looking out.
    static func scan(yaw: Float = 0.6) -> YapSpaceScan {
        let turn = simd_quatf(angle: yaw, axis: [0, 1, 0]), away: SIMD3<Float> = [1.4, -1.35, -2.1]
        func at(_ position: SIMD3<Float>, _ rotation: simd_quatf = .init(ix: 0, iy: 0, iz: 0, r: 1)) -> simd_float4x4 {
            matrix(away + turn.act(position), turn * rotation)
        }
        func quarter(_ count: Float) -> simd_quatf { .init(angle: count * .pi / 2, axis: [0, 1, 0]) }
        return YapSpaceScan([
            .init(.wall, at([0, 1.25, -2]), size: [5, 2.5, 0]), .init(.wall, at([0, 1.25, 2]), size: [5, 2.5, 0]),
            .init(.wall, at([-2.5, 1.25, 0], quarter(1)), size: [4, 2.5, 0]), .init(.wall, at([2.5, 1.25, 0], quarter(1)), size: [4, 2.5, 0]),
            .init(.wall, at([1.4, 1, 2]), size: [0.9, 2, 0], part: .door), .init(.wall, at([-2.5, 1.4, 0], quarter(1)), size: [1.4, 1.1, 0], part: .window),
            .init(.floor, at([0, 0, 0], .init(angle: -.pi / 2, axis: [1, 0, 0])), size: [5, 4, 0])
        ], objects: [
            .init(.chair, .init(at([1.2, 0.45, 0.4])), width: 0.5, height: 0.9, depth: 0.5),
            .init(.table, .init(at([0.4, 0.37, 0.2])), width: 1.4, height: 0.74, depth: 0.8),
            .init(.sofa, .init(at([-0.6, 0.4, -1.5])), width: 2.1, height: 0.8, depth: 0.9)
        ])
    }

    func testAPieceOfFurnitureHasLimits() throws {
        let wild = YapSpaceObject(.sofa, .init(position: [.nan, 0, 0]), width: .infinity, height: -4, depth: 9_999)
        XCTAssertEqual(wild.size, [0.5, YapSpaceObject.sides.lowerBound, YapSpaceObject.sides.upperBound])
        XCTAssertEqual(wild.place.position, .zero)
        for kind in YapSpaceObject.Kind.allCases {
            let one = YapSpaceObject(kind, .init(position: [1, 0.4, -2], rotation: .init(angle: 1.1, axis: [0, 1, 0])), width: 1.25, height: 0.8, depth: 0.6)
            XCTAssertEqual(try YapSpaces.decode(YapSpaceObject.self, YapSpaces.encode(one)), one)
        }
        // From somebody nearby, who writes what they like.
        func read(_ text: String) throws -> YapSpaceObject { try YapSpaces.decode(YapSpaceObject.self, Data(text.utf8)) }
        let place = "[0,0,0,0,0,0,1,1]"
        XCTAssertEqual(try read(#"{"kind":"table","place":\#(place),"width":1e30,"height":-1,"depth":1}"#).size, [20, 0.02, 1])
        XCTAssertEqual(try read(#"{"kind":"hologram","place":\#(place),"width":1,"height":1,"depth":1}"#).kind, .other)
        XCTAssertThrowsError(try read(#"{"kind":"table","place":\#(place),"width":1}"#))
        let plane = try YapSpaces.decode(YapSpacePlane.self, Data(#"{"kind":"wall","part":"hatch","place":\#(place),"width":1e30,"height":2}"#.utf8))
        XCTAssertEqual([plane.width, plane.height], [YapSpaceTransform.reach, 2])
        XCTAssertNil(plane.part)
        let top = YapSpaceObject(.table, .init(position: [1, 0.4, -2]), width: 1.2, height: 0.8, depth: 0.6).top
        XCTAssertEqual(simd_distance(top.place.position, [1, 0.8, -2]), 0, accuracy: 0.000_1)
        XCTAssertEqual(simd_distance(top.normal, [0, 1, 0]), 0, accuracy: 0.000_1)
    }

    func testASpaceHoldsOnlySoMuchFurniture() throws {
        let chair = YapSpaceObject(.chair, .init(), width: 0.5, height: 0.9, depth: 0.5), key = Curve25519.Signing.PrivateKey()
        func space(_ count: Int) throws -> YapSpace {
            try YapSpace(
                id: YapSpace.id(of: key.publicKey.rawRepresentation), name: "Hall", planes: [], objects: Array(repeating: chair, count: count),
                createdAt: YapMeshBench.start)
        }
        XCTAssertNoThrow(try space(YapSpace.maxObjects))
        XCTAssertSpaceFailure(.malformed, try space(YapSpace.maxObjects + 1))
        XCTAssertEqual(YapSpaceScan([], objects: Array(repeating: chair, count: 400)).objects.count, YapSpace.maxObjects)
    }

    /// The largest room there is goes into a record, at any angle.
    func testAFullRoomCanBeSigned() throws {
        let key = Curve25519.Signing.PrivateKey()
        for _ in 0..<40 {
            func place() -> YapSpaceTransform {
                .init(
                    position: .random(in: -49.9...49.9), rotation: simd_quatf(vector: SIMD4<Float>.random(in: -1...1)), scale: 1)
            }
            func side() -> Float { .random(in: 0.05...19) }
            let space = try YapSpace(
                id: YapSpace.id(of: key.publicKey.rawRepresentation), name: "Hall",
                planes: (0..<YapSpace.maxPlanes).map { _ in .init(.wall, place(), width: side(), height: side(), part: .window) },
                objects: (0..<YapSpace.maxObjects).map { _ in .init(.refrigerator, place(), width: side(), height: side(), depth: side()) },
                createdAt: YapMeshBench.start)
            XCTAssertEqual(try YapSpaceRecord(space, signedBy: key).read(), space)
        }
    }

    /// As Build 26 wrote it.
    func testASpaceFromBeforeThereWasFurnitureIsStillGood() throws {
        let key = Curve25519.Signing.PrivateKey(), id = YapSpace.id(of: key.publicKey.rawRepresentation)
        let body = Data(#"{"createdAt":1780000000000,"id":"\#(id)","name":"Living table","planes":[{"height":2.6,"kind":"wall","place":[0,1.3,-2,0,0,0,1,1],"width":4}],"revision":1}"#.utf8)
        struct Record: Encodable { let key, body, signature: Data }
        let written = Record(
            key: key.publicKey.rawRepresentation, body: body, signature: try key.signature(for: YapSpaces.label("space") + body))
        let space = try YapSpaces.decode(YapSpaceRecord.self, YapSpaces.encode(written)).read()
        XCTAssertEqual(space.name, "Living table")
        XCTAssertTrue(space.objects.isEmpty)
        XCTAssertEqual(space.planes.map(\.part), [nil])
        XCTAssertEqual(try YapSpaces.encode(space), body, "and written the same again")
        XCTAssertFalse(try space.changed(objects: Self.scan().objects).objects.isEmpty)
    }

    func testAScanIsPutInOrder() throws {
        for yaw: Float in [0, 0.6, 2.4, -1.9] {
            let scan = Self.scan(yaw: yaw), floor = try XCTUnwrap(scan.planes.first)
            XCTAssertEqual(scan.summary, "4 walls · 3 furniture")
            XCTAssertEqual(floor.kind, .floor)
            XCTAssertEqual(floor.normal.y, 1, accuracy: 0.000_1)
            XCTAssertEqual([floor.width, floor.height].max()!, 5, accuracy: 0.001)
            let walls = scan.planes.filter { $0.kind == .wall }
            XCTAssertEqual(walls.map(\.part), [nil, nil, nil, nil, .door, .window], "the largest first, and what is in them last")
            for wall in walls {
                XCTAssertGreaterThan(simd_dot(wall.normal, floor.place.position - wall.place.position), 0, "it looks into the room")
                XCTAssertEqual(wall.place.rotation.act([0, 1, 0]).y, 1, accuracy: 0.000_1, "and stands upright")
            }
            XCTAssertEqual(walls[0].width, 5, accuracy: 0.001)
            XCTAssertEqual(walls[0].height, 2.5, accuracy: 0.001)
            XCTAssertEqual(scan.objects.map(\.kind), [.sofa, .table, .chair])
        }
        // Nobody pointed it at the floor.
        let walls = (0..<4).map { index -> YapSpaceScan.Piece in
            let turn = simd_quatf(angle: Float(index) * .pi / 2 + 0.3, axis: [0, 1, 0])
            return .init(.wall, Self.matrix(turn.act([0, 0, -2]) + [0, -0.1, 0], turn), size: [4, 2.6, 0])
        }
        let floor = try XCTUnwrap(YapSpaceScan(walls).planes.first)
        XCTAssertEqual(floor.kind, .floor)
        XCTAssertEqual(floor.place.position.y, -1.4, accuracy: 0.001)
        XCTAssertEqual(floor.width, 4, accuracy: 0.01)
        var broken = matrix_identity_float4x4
        broken.columns.3.x = .nan
        XCTAssertTrue(YapSpaceScan([.init(.wall, broken, size: [1, 1, 0]), .init(.floor, matrix_identity_float4x4, size: [0, 0, 0])]).isEmpty)
        XCTAssertEqual(YapSpaceScan().summary, "Nothing yet")
    }

    /// An iPhone without LiDAR has flat things, with y sticking out of each.
    func testFlatThingsMakeARoom() throws {
        let up = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        func flat(_ sight: YapSpaceScan.Sight, _ position: SIMD3<Float>, _ size: SIMD2<Float>, _ turn: simd_quatf = .init(ix: 0, iy: 0, iz: 0, r: 1))
            -> (sight: YapSpaceScan.Sight, transform: simd_float4x4, size: SIMD2<Float>) { (sight, Self.matrix(position, turn), size) }
        let scan = YapSpaceScan(flats: [
            flat(.floor, [0, -1.4, 0], [4, 3]), flat(.wall, [0, -0.2, -1.5], [4, 2.4], up), flat(.table, [0.5, -0.66, 0], [1.2, 0.7]),
            flat(.seat, [-1, -0.95, 0], [0.5, 0.5]), flat(.unknown, [1.5, -0.5, 0], [0.6, 0.6]), flat(.ceiling, [0, 1.1, 0], [4, 3]),
            flat(.unknown, [0, 1.09, 0], [3, 3]), flat(.unknown, [2, 0, 0], [0.1, 0.1])
        ])
        XCTAssertEqual(scan.planes.map(\.kind), [.floor, .wall, .table], "no ceiling, and nothing tiny")
        XCTAssertEqual(scan.objects.map(\.kind), [.table, .chair])
        XCTAssertEqual(scan.objects[0].height, 0.74, accuracy: 0.001, "down to the ground")
        XCTAssertEqual(scan.objects[0].width, 1.2, accuracy: 0.001)
        XCTAssertEqual(scan.objects[0].top.place.position.y, -0.66, accuracy: 0.001)
        XCTAssertEqual(scan.planes[1].width, 4, accuracy: 0.001)
        XCTAssertEqual(scan.planes[1].height, 2.4, accuracy: 0.001)
        XCTAssertTrue(YapSpaceScan(flats: []).isEmpty)
    }

    /// The room is what was asked for. A Dimension that cannot come with it is no reason to say it was not kept.
    @MainActor
    func testAScanIsKeptAlsoWhenItsDimensionIsNot() throws {
        final class Disk: YapSpaceFiling, @unchecked Sendable {
            let files = YapSpaceMemoryFiles()
            /// How many more times something is written before the disk is full.
            var left = Int.max
            func read(_ name: String) throws -> Data? { try files.read(name) }
            func write(_ data: Data, _ name: String) throws {
                guard left > 0 else { throw CocoaError(.fileWriteOutOfSpace) }
                left -= 1
                try files.write(data, name)
            }
            func remove(_ name: String) throws { try files.remove(name) }
            func names() throws -> [String] { try files.names() }
        }
        let keys = try YapMeshBench.Person("Ada").keys(now: YapMeshBench.start), disk = Disk(), gate = YapSpaceGate { false }
        let engine = YapSpaceEngine(
            gate: gate, files: disk, secrets: YapperMemorySecrets(), people: { YapSpacePeople(keys: keys, contacts: []) }, now: { YapMeshBench.start })
        let desk = YapSpaceDesk(engine: engine, gate: gate, usesPeerToPeer: false) { true }
        desk.setLocked(false)
        defer { desk.setLocked(true) }
        let made = try XCTUnwrap(desk.add(Self.scan(), name: "Living Room", map: nil)), next = Self.scan(yaw: -1.2)
        try engine.removeDimension(XCTUnwrap(engine.contents().rooms.first?.dimensions.first).id)
        desk.reload()
        disk.left = 1
        XCTAssertTrue(desk.replace(made.id, with: next, map: nil))
        XCTAssertNil(desk.problem)
        XCTAssertEqual(desk.room(made.id)?.space.planes, next.planes)
        XCTAssertEqual(desk.room(made.id)?.dimensions, [])
        // The room itself could not be written: that is said, and it stays as it was.
        XCTAssertFalse(desk.replace(made.id, with: Self.scan(yaw: 2), map: nil))
        XCTAssertNotNil(desk.problem)
        XCTAssertEqual(desk.room(made.id)?.space.planes, next.planes)
        // With room for both there is one again.
        disk.left = .max
        XCTAssertTrue(desk.replace(made.id, with: Self.scan(), map: nil))
        XCTAssertEqual(desk.room(made.id)?.dimensions.map(\.name), [YapSpaceDesk.firstName])
    }

    func testAScannedRoomIsMadeWithADimensionInIt() throws {
        let ada = try YapMeshBench.Person("Ada"), ben = try YapMeshBench.Person("Ben"), clock = YapMeshBench.Clock()
        let phone = try YapSpaceBench(ada, clock: clock), mac = try YapSpaceBench(ben, clock: clock), scan = Self.scan()
        let map = try phone.engine.keep(Data("a map".utf8), .map)
        let space = try phone.engine.addSpace(name: "Living Room", planes: scan.planes, objects: scan.objects, map: map, personal: "Personal")
        let room = try XCTUnwrap(phone.again().contents().rooms.first)
        XCTAssertEqual(room.space.objects, scan.objects)
        XCTAssertEqual(room.dimensions.map(\.name), ["Personal"])
        XCTAssertEqual(room.dimensions.map(\.access), [.personal])
        // A table is something to put things on, right where it stands.
        let personal = room.dimensions[0].id, table = scan.objects[1]
        let gift = YapSpacePlacement.next(.preset(.gift), on: .table, in: space.surfaces, beside: 0)
        XCTAssertEqual(gift.position.y, table.top.place.position.y + 0.15, accuracy: 0.02)
        XCTAssertLessThan(simd_distance(gift.position, table.place.position), 1)
        let air = YapSpacePlacement.next(.preset(.star), on: .floating, in: space.surfaces, beside: 0)
        XCTAssertEqual(air.position.y - scan.planes[0].place.position.y, 1.35, accuracy: 0.001, "over the floor, and not over the hand")
        let pin = try phone.engine.addPin(.note("Hi"), surface: .wall, place: YapSpacePlacement.next(.note("Hi"), on: .wall, in: space.surfaces, beside: 0), in: personal)
        // It goes round like any other room.
        try mac.visit(phone)
        XCTAssertEqual(try mac.engine.contents().nearby.map(\.space), [space])
        // Walked through again, from another place.
        let next = Self.scan(yaw: -1.2), newer = try phone.engine.keep(Data("another map".utf8), .map)
        try phone.engine.changeSpace(space.id, planes: next.planes, objects: Array(next.objects.dropLast()), map: newer, movesPins: true)
        let changed = try XCTUnwrap(phone.again().contents().rooms.first)
        XCTAssertEqual(changed.space.planes, next.planes)
        XCTAssertEqual(changed.space.objects, Array(next.objects.dropLast()))
        XCTAssertEqual(changed.space.map, newer)
        XCTAssertEqual(changed.space.revision, 2)
        XCTAssertFalse(phone.engine.isHere(map), "the old one is of no use")
        let moved = try XCTUnwrap(phone.engine.pins(in: personal).first), wall = try XCTUnwrap(next.planes.first { $0.kind == .wall })
        XCTAssertEqual(moved.id, pin.id)
        XCTAssertEqual(abs(simd_dot(moved.place.position - wall.place.position, wall.normal)), 0.015, accuracy: 0.001, "on the wall as it is now")
        try phone.engine.changeSpace(space.id, map: .some(nil))
        XCTAssertNil(try phone.engine.contents().rooms[0].space.map)
        XCTAssertEqual(try phone.engine.contents().rooms[0].space.objects.count, 2, "the rest stays")
    }

    /// The room is there at once, and so is the Dimension once there is somebody whose it can be.
    func testWithoutAnIDTheFirstDimensionWaits() throws {
        final class Now: @unchecked Sendable { var people: YapSpacePeople? }
        let ada = try YapMeshBench.Person("Ada"), now = Now(), gate = YapSpaceGate { false }, files = YapSpaceMemoryFiles(), secrets = YapperMemorySecrets()
        gate.say(false)
        func engine() -> YapSpaceEngine { YapSpaceEngine(gate: gate, files: files, secrets: secrets, people: { now.people }) }
        let first = engine()
        try first.addSpace(name: "Room", planes: Self.scan().planes, personal: "Personal")
        XCTAssertTrue(try first.contents().rooms[0].dimensions.isEmpty)
        now.people = YapSpacePeople(keys: try ada.keys(now: Date()), contacts: [])
        first.reloadPeople()
        let made = try first.contents().rooms[0].dimensions
        XCTAssertEqual(made.map(\.name), ["Personal"])
        XCTAssertEqual(try engine().contents().rooms[0].dimensions, made, "once, and kept")
        try first.removeDimension(made[0].id)
        XCTAssertTrue(try engine().contents().rooms[0].dimensions.isEmpty, "gone when it is taken away")
    }

    /// Not behind the television, and not on the door.
    func testAPinGoesWhereTheWallIsFree() {
        let wall = YapSpacePlane(.wall, .init(position: [0, 1.3, -2]), width: 6, height: 2.6), note = YapSpacePin.Content.note("x")
        let door = YapSpacePlane(.wall, .init(position: [1.5, 1, -2]), width: 0.9, height: 2, part: .door)
        let television = YapSpaceObject(.television, .init(position: [0, 1.5, -1.95]), width: 1.2, height: 0.8, depth: 0.06)
        let table = YapSpaceObject(.table, .init(position: [-1.5, 1.5, 0]), width: 1.2, height: 0.8, depth: 0.6)
        func places(_ planes: [YapSpacePlane], _ objects: [YapSpaceObject]) -> [SIMD3<Float>] {
            (0..<4).map { YapSpacePlacement.next(note, on: .wall, in: planes, beside: $0, around: objects).position }
        }
        XCTAssertEqual(places([wall], []).map(\.x), [0, 0.75, -0.75, 1.5], "from the middle outwards")
        let free = places([wall, door], [television, table])
        XCTAssertEqual(Set(free.map { "\($0)" }).count, 4)
        for place in free {
            XCTAssertFalse(abs(place.x) < 0.85 && place.y > 0.94, "\(place)")
            XCTAssertFalse(abs(place.x - 1.5) < 0.7, "\(place)")
        }
        XCTAssertTrue(free.contains { $0.x == -1.5 }, "what stands in the room is not in the way")
        // Nothing is free: then where it always was.
        let shelf = YapSpaceObject(.storage, .init(position: [0, 1.3, -1.9]), width: 6, height: 2.6, depth: 0.3)
        XCTAssertEqual(places([wall], [shelf]), places([wall], []))
    }

    func testAFingerSaysWhere() {
        let wall = YapSpacePlane(.wall, .init(position: [0, 1.3, -2]), width: 4, height: 2.6)
        let onWall = YapSpaceSpot(on: wall, at: [0.7, 1.9, -2])
        XCTAssertEqual(onWall.surface, .wall)
        XCTAssertEqual(simd_distance(onWall.place(for: .note("x")).position, [0.7, 1.9, -1.985]), 0, accuracy: 0.000_1)
        let sofa = YapSpaceObject(.sofa, .init(position: [0, 0.4, 0]), width: 2, height: 0.8, depth: 0.9)
        let onTop = YapSpaceSpot(on: sofa.top, seenFrom: [3, 2, 0]).place(for: .preset(.star))
        XCTAssertEqual(onTop.position.y, 0.95, accuracy: 0.000_1)
        XCTAssertGreaterThan(onTop.rotation.act([0, 0, 1]).x, 0.9, "it looks at whoever put it there")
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

    func testSplatSH3RoundTripAndLiDARBuilderFusion() throws {
        // 1. SH3 round-trip encode -> decode preserves positions, rotations (w last), and all 45 f_rest coefficients.
        let restPerChan = 15
        let shRest = (0..<(2 * restPerChan * 3)).map { Float($0) * 0.01 - 0.3 }
        let original = YapSplatCloud(
            positions: [[1, -2, 3], [-0.5, 0.25, -1.5]],
            scales: [[-3.5, -3.5, -5.0], [-4.0, -4.0, -5.5]],
            rotations: [[0, 0, 0, 1], simd_normalize(SIMD4<Float>(0.1, -0.2, 0.3, 0.9))],
            opacities: [2.5, 3.1],
            colors: [[0.4, -0.2, 0.7], [-0.5, 0.1, 0.3]],
            shDegree: 3,
            shRest: shRest
        )
        let encoded = original.encodePLY()
        let decoded = try YapSplatCloud(ply: encoded)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded.shDegree, 3)
        XCTAssertEqual(decoded.shRest.count, 2 * 45)
        XCTAssertEqual(decoded.positions[0], original.positions[0])
        XCTAssertEqual(decoded.rotations[1].x, original.rotations[1].x, accuracy: 1e-5)
        XCTAssertEqual(decoded.rotations[1].w, original.rotations[1].w, accuracy: 1e-5)
        for i in 0..<shRest.count {
            XCTAssertEqual(decoded.shRest[i], shRest[i], accuracy: 1e-5)
        }

        // 2. LiDAR + RGB builder fuses flat wall depth + YCbCr color into oriented PLY surfels and skips edge jumps.
        let dw = 40, dh = 30
        var depth = [Float32](repeating: 2.0, count: dw * dh)
        let conf = [UInt8](repeating: 2, count: dw * dh)
        // Put a sharp depth discontinuity (object edge) along column 20 to verify edge rejection.
        for y in 0..<dh {
            for x in 20..<dw { depth[y * dw + x] = 3.5 }
        }
        let iw = 80, ih = 60
        let luma = [UInt8](repeating: 180, count: iw * ih)
        let chroma = [UInt8](repeating: 128, count: (iw / 2) * (ih / 2) * 2)
        let samples = depth.withUnsafeBufferPointer { dBuf in
            conf.withUnsafeBufferPointer { cBuf in
                luma.withUnsafeBufferPointer { yBuf in
                    chroma.withUnsafeBufferPointer { cbcrBuf in
                        YapSplatBuilder.extractSamples(
                            depthWidth: dw, depthHeight: dh, depthRowStride: dw, depth: dBuf.baseAddress!,
                            confidenceRowStride: dw, confidence: cBuf.baseAddress!,
                            imageWidth: iw, imageHeight: ih,
                            lumaRowStride: iw, luma: yBuf.baseAddress!,
                            chromaRowStride: iw, chroma: cbcrBuf.baseAddress!,
                            fx: 35, fy: 35, cx: 20, cy: 15,
                            cameraToWorld: matrix_identity_float4x4, step: 1, minConfidence: 2
                        )
                    }
                }
            }
        }
        XCTAssertGreaterThan(samples.count, 200)
        // Every extracted sample must sit near z = -2.0 or z = -3.5 in ARKit camera-world space (zero mid-air edge floaters!).
        for s in samples {
            let nearFront = abs(s.position.z - (-2.0)) < 0.05
            let nearBack = abs(s.position.z - (-3.5)) < 0.05
            XCTAssertTrue(nearFront || nearBack, "Unexpected edge floater at z=\(s.position.z)")
        }
        var builder = YapSplatBuilder(voxelSize: 0.02)
        builder.ingest(samples)
        let plyData = try XCTUnwrap(builder.encodePLY())
        let builtCloud = try YapSplatCloud(ply: plyData)
        XCTAssertGreaterThanOrEqual(builtCloud.count, YapSplatBuilder.minVoxels)

        // 2b. Medium confidence (1) is accepted by default so coverage does not drop out on dark/matte walls.
        let medConf = [UInt8](repeating: 1, count: dw * dh)
        let medSamples = depth.withUnsafeBufferPointer { dBuf in
            medConf.withUnsafeBufferPointer { cBuf in
                luma.withUnsafeBufferPointer { yBuf in
                    chroma.withUnsafeBufferPointer { cbcrBuf in
                        YapSplatBuilder.extractSamples(
                            depthWidth: dw, depthHeight: dh, depthRowStride: dw, depth: dBuf.baseAddress!,
                            confidenceRowStride: dw, confidence: cBuf.baseAddress!,
                            imageWidth: iw, imageHeight: ih,
                            lumaRowStride: iw, luma: yBuf.baseAddress!,
                            chromaRowStride: iw, chroma: cbcrBuf.baseAddress!,
                            fx: 35, fy: 35, cx: 20, cy: 15,
                            cameraToWorld: matrix_identity_float4x4, step: 1
                        )
                    }
                }
            }
        }
        XCTAssertEqual(medSamples.count, samples.count)

        // 2c. Adaptive coarsening preserves newly scanned walls instead of silently dropping past maxVoxels.
        var coarseBuilder = YapSplatBuilder(voxelSize: 0.02, maxVoxels: 200)
        var earlyWall: [YapSplatBuilder.Sample] = []
        var lateWall: [YapSplatBuilder.Sample] = []
        for i in 0..<260 {
            let x = Float(i % 20) * 0.025
            let y = Float(i / 20) * 0.025
            earlyWall.append(.init(position: [x, y, -1.0], normal: [0, 0, 1], rgb: [0.8, 0.2, 0.2], weight: 1))
            lateWall.append(.init(position: [x + 4.0, y, -1.0], normal: [0, 0, 1], rgb: [0.2, 0.2, 0.8], weight: 1))
        }
        coarseBuilder.ingest(earlyWall)
        coarseBuilder.ingest(lateWall)
        XCTAssertGreaterThan(coarseBuilder.voxelSize, 0.02, "Exceeding maxVoxels should coarsen the grid")
        XCTAssertLessThanOrEqual(coarseBuilder.count, 200)
        let coarseCloud = try XCTUnwrap(coarseBuilder.buildCloud())
        let hasLateWall = coarseCloud.positions.contains { $0.x > 3.5 }
        XCTAssertTrue(hasLateWall, "Late-scanned walls must survive adaptive coarsening instead of being dropped")

        // 3. Attaching the built splat during YapSpaceDesk.add() populates the first Dimension's look.splat.
        let ada = try YapSpaceBench(.init("Ada"))
        let desk = YapSpaceDesk(engine: ada.engine, gate: ada.gate, usesPeerToPeer: false) { false }
        desk.setLocked(false)
        let room = try XCTUnwrap(desk.add(YapSpaceScan(planes: YapSpacePlane.room(), objects: []), name: "Studio", map: nil, splat: plyData))
        let firstDim = try XCTUnwrap(desk.room(room.id)?.dimensions.first)
        let splatAsset = try XCTUnwrap(firstDim.look?.splat)
        let exportedURL = try YapSpaceTemporary.url(splatAsset, plyData, named: "Living Room / Main")
        XCTAssertEqual(exportedURL.pathExtension, "ply")
        XCTAssertEqual(exportedURL.lastPathComponent, "Living-Room---Main.ply")
        XCTAssertEqual(try Data(contentsOf: exportedURL), plyData)
        YapSpaceTemporary.empty()
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportedURL.path))

        // 4. Raw RGB-D scan bundle (.yapscan) round-trips, stays encrypted on disk, and is local-only (not shared over P2P).
        var recorder = YapScanCapture.Recorder()
        let encodedJPEG = try XCTUnwrap(
            luma.withUnsafeBufferPointer { yBuf in
                chroma.withUnsafeBufferPointer { cBuf in
                    YapScanCapture.encodeYCbCrToJPEG(
                        imageWidth: iw, imageHeight: ih,
                        lumaRowStride: iw, luma: yBuf.baseAddress!,
                        chromaRowStride: iw, chroma: cBuf.baseAddress!,
                        strideStep: 2
                    )
                }
            }
        )
        let packedDepth = depth.withUnsafeBufferPointer {
            YapScanCapture.packDepthMillimeters(width: dw, height: dh, rowStride: dw, depth: $0.baseAddress!)
        }
        let packedConf = conf.withUnsafeBufferPointer {
            YapScanCapture.packConfidence(width: dw, height: dh, rowStride: dw, confidence: $0.baseAddress!)
        }
        recorder.append(
            timestamp: 12.5,
            cameraToWorld: matrix_identity_float4x4,
            intrinsics: simd_float3x3(columns: ([140, 0, 0], [0, 140, 0], [80, 60, 1])),
            sourceWidth: iw, sourceHeight: ih,
            rgbWidth: encodedJPEG.width, rgbHeight: encodedJPEG.height, rgbJPEG: encodedJPEG.data,
            depthWidth: dw, depthHeight: dh, depthMillimeters: packedDepth, confidence: packedConf,
            isSmoothedDepth: true, trackingState: "normal", exposureDuration: 0.016, exposureOffset: 0.0
        )
        let bundleData = try XCTUnwrap(recorder.encode(planes: YapSpacePlane.room(), objects: [], voxelSize: 0.018, splatCount: builtCloud.count))
        let decodedBundle = try YapScanCapture.decode(bundleData)
        XCTAssertEqual(decodedBundle.manifest.frameCount, 1)
        XCTAssertEqual(decodedBundle.manifest.frames[0].depthWidth, dw)
        XCTAssertEqual(decodedBundle.manifest.frames[0].rgbWidth, iw / 2)
        let roomWithBundle = try XCTUnwrap(desk.add(YapSpaceScan(planes: YapSpacePlane.room(), objects: []), name: "Office", map: nil, splat: plyData, scanBundle: bundleData))
        let storedBundle = try XCTUnwrap(desk.scanBundle(for: roomWithBundle.id))
        XCTAssertEqual(storedBundle.format, .yapscan)
        XCTAssertEqual(desk.data(of: storedBundle), bundleData)
        XCTAssertNil(ada.files.bytes.range(of: Data("YSCN".utf8)), "Raw scan bundle must be encrypted at rest")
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

    // MARK: Hybrid Table Scanning & Clutter-Resilient Fusion

    /// Simulates a complex open-plan room like a cluttered home studio: split-level floor, long worktable
    /// covered in laptops/monitors/mugs with office chairs tucked around it, and a kitchen counter.
    func testTableFusionRecoversClutteredWorktableAndCounters() throws {
        let lowerFloor = YapSpacePlane(.floor, .init(position: [0, 0, 2.5], rotation: .init(angle: -.pi / 2, axis: [1, 0, 0])), width: 5, height: 4)
        let upperFloor = YapSpacePlane(.floor, .init(position: [0, 0.30, -2.0], rotation: .init(angle: -.pi / 2, axis: [1, 0, 0])), width: 5, height: 4)
        let backWall = YapSpacePlane(.wall, .init(position: [0, 1.5, -4.0]), width: 5, height: 3)

        var acc = YapSpaceTableFusion.Accumulator()
        var points: [SIMD3<Float>] = []

        // 1. Cluttered long worktable on upper floor (floorY = 0.30, tabletopY = 1.05 -> height = 0.75 m, size 2.2m x 1.0m)
        // centered around (0.0, 1.05, -2.0). Laptops, monitor, cups raise ~25% of cells by +4cm..+35cm.
        for ix in 0..<88 {
            for iz in 0..<40 {
                let x = -1.10 + Float(ix) * 0.025
                let z = -2.50 + Float(iz) * 0.025
                // Monitor stand / laptop clutter zones:
                let isLaptop = (x > -0.6 && x < -0.25 && z > -2.2 && z < -1.95) || (x > 0.2 && x < 0.55 && z > -2.25 && z < -2.0)
                let isMonitor = (x > 0.75 && x < 0.95 && z > -2.4 && z < -1.7)
                if isMonitor {
                    // Monitor raises points 30 cm above tabletop; table edge underneath still visible on neighboring cells.
                    points.append([x, 1.35, z])
                    points.append([x, 1.36, z])
                } else if isLaptop {
                    // Laptop base sits 3-6 cm above tabletop alongside tabletop samples.
                    points.append([x, 1.05, z])
                    points.append([x, 1.09, z])
                    points.append([x, 1.10, z])
                } else {
                    points.append([x, 1.05, z])
                    points.append([x, 1.052, z])
                }
            }
        }

        // 2. Low coffee table on lower floor (floorY = 0.0, tabletopY = 0.42 -> height = 0.42 m, size 1.1m x 0.6m)
        for ix in 0..<44 {
            for iz in 0..<24 {
                let x = -0.55 + Float(ix) * 0.025
                let z = 2.0 + Float(iz) * 0.025
                points.append([x, 0.42, z])
                points.append([x, 0.422, z])
            }
        }

        // 3. Vertical back wall column noise (must NOT be misclassified as a table!).
        for ix in 0..<60 {
            for iy in 0..<20 {
                let x = -1.5 + Float(ix) * 0.05
                let y = 0.35 + Float(iy) * 0.12
                points.append([x, y, -3.99])
                points.append([x, y, -3.98])
            }
        }

        acc.ingest(points)
        let extracted = acc.extractTables(floors: [lowerFloor, upperFloor], walls: [backWall])
        XCTAssertEqual(extracted.count, 2, "Should recover both the cluttered worktable and low coffee table without wall false positives")

        let desk = try XCTUnwrap(extracted.first { $0.place.position.z < 0 })
        XCTAssertEqual(desk.kind, .table)
        XCTAssertEqual(max(desk.width, desk.depth), 2.2, accuracy: 0.18)
        XCTAssertEqual(min(desk.width, desk.depth), 1.0, accuracy: 0.15)
        XCTAssertEqual(desk.height, 0.75, accuracy: 0.06, "Extruded cleanly to upper split-level floor")

        let coffee = try XCTUnwrap(extracted.first { $0.place.position.z > 0 })
        XCTAssertEqual(coffee.height, 0.42, accuracy: 0.05)

        // Fuse with a RoomPlan beautified scan that ONLY detected chairs tucked around the desk + sofa,
        // plus a raw/unbeautified scan that detected a kitchen counter (.storage, h = 0.90 m) dropped by beautify.
        let chairsAroundDesk = [
            YapSpaceObject(.chair, .init(position: [-0.4, 0.75, -1.45]), width: 0.55, height: 0.9, depth: 0.55),
            YapSpaceObject(.chair, .init(position: [0.4, 0.75, -2.55]), width: 0.55, height: 0.9, depth: 0.55),
        ]
        let beautified = YapSpaceScan(planes: [lowerFloor, upperFloor, backWall], objects: chairsAroundDesk)
        let droppedCounter = YapSpaceObject(.storage, .init(position: [2.2, 0.45, 1.5]), width: 1.6, height: 0.90, depth: 0.65)
        let raw = YapSpaceScan(planes: [lowerFloor, upperFloor, backWall], objects: chairsAroundDesk + [droppedCounter])

        let fused = YapSpaceTableFusion.fuse(beautified: beautified, raw: raw, live: nil, depthTables: extracted)
        // Must contain: 2 chairs + 1 rescued counter + 2 LiDAR-extracted tables (tucked-in chairs did NOT suppress desk!).
        XCTAssertEqual(fused.objects.filter { $0.kind == .table }.count, 2)
        XCTAssertEqual(fused.objects.filter { $0.kind == .storage }.count, 1)
        XCTAssertEqual(fused.tableCount, 3)

        // Counter-height .storage must also appear in YapSpace.surfaces for pinning.
        let ada = try YapSpaceBench(.init("Ada"))
        let space = try ada.engine.addSpace(name: "Studio", planes: fused.planes, objects: fused.objects)
        let tableSurfaces = space.surfaces.filter { $0.kind == .table }
        XCTAssertEqual(tableSurfaces.count, 3)
    }

    /// Non-LiDAR horizontal planes fragmented by clutter on a table merge before area filtering.
    func testFragmentedFlatTablePatchesMergeBeforeFiltering() {
        let patch1: (YapSpaceScan.Sight, simd_float4x4, SIMD2<Float>) = (.table, Self.matrix([0.0, 0.74, 0.0]), [0.3, 0.3])   // 0.09 m² alone (< 0.1)
        let patch2: (YapSpaceScan.Sight, simd_float4x4, SIMD2<Float>) = (.table, Self.matrix([0.36, 0.75, 0.0]), [0.3, 0.3])  // 0.09 m² alone (< 0.1)
        let floor: (YapSpaceScan.Sight, simd_float4x4, SIMD2<Float>) = (.floor, Self.matrix([0.0, 0.0, 0.0]), [4.0, 4.0])
        let scan = YapSpaceScan(flats: [floor, patch1, patch2])
        XCTAssertEqual(scan.objects.filter { $0.kind == .table }.count, 1)
        XCTAssertGreaterThan(scan.objects[0].width, 0.55)
    }

    /// Regression suite for bugs caught by replaying a real 55-second cluttered studio walkthrough:
    /// 1) lingering > 255 samples per cell must saturate (never wrap UInt8 to 0 and erase the table),
    /// 2) grid cap must cover large rooms (>= 100 m²),
    /// 3) sofas must block phantom seat tables even when backrest height >> seat height,
    /// 4) bare raised split-level floor slabs must not be promoted into giant tables,
    /// 5) rotated desks lock tightly to their true yaw via rotating calipers.
    func testTableFusionHandlesSaturationLargeRoomsSofasRaisedFloorsAndYaw() throws {
        XCTAssertGreaterThanOrEqual(YapSpaceTableFusion.Accumulator.maxCells, 200_000)

        let floor = YapSpacePlane(.floor, .init(position: [0, 0, 0], rotation: simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])), width: 12, height: 12)

        // 1. Lingering 260 samples per cell on a clean 1.0 x 0.6 m table must saturate at 255 and NOT vanish.
        var lingerAcc = YapSpaceTableFusion.Accumulator()
        var singlePass: [SIMD3<Float>] = []
        for ix in 0..<40 {
            for iz in 0..<24 {
                singlePass.append([Float(ix) * 0.025, 0.74, Float(iz) * 0.025])
            }
        }
        for _ in 0..<260 { lingerAcc.ingest(singlePass) }
        let lingeredTables = lingerAcc.extractTables(floors: [floor], walls: [])
        XCTAssertEqual(lingeredTables.count, 1, "Table must survive >= 256 samples per cell without UInt8 wrap")
        XCTAssertEqual(lingeredTables[0].height, 0.74, accuracy: 0.04)

        // 2. Bare raised floor platform (2.6 x 2.2 m at y = 0.32 m) must NOT be reported as a table when only lower floor exists.
        var raisedAcc = YapSpaceTableFusion.Accumulator()
        var slabPoints: [SIMD3<Float>] = []
        for ix in 0..<104 {
            for iz in 0..<88 {
                let x = -3.0 + Float(ix) * 0.025
                let z = -3.0 + Float(iz) * 0.025
                slabPoints.append([x, 0.32, z])
                slabPoints.append([x, 0.322, z])
            }
        }
        raisedAcc.ingest(slabPoints)
        XCTAssertTrue(raisedAcc.extractTables(floors: [floor], walls: []).isEmpty, "Raised floor slab must not become a table")

        // 3. Sofa (backrest top 0.85 m) must block phantom depth table extracted from its seat cushion (top 0.45 m).
        let sofa = YapSpaceObject(.sofa, .init(position: [0, 0.425, 0]), width: 2.2, height: 0.85, depth: 0.95)
        let sofaSeatCandidate = YapSpaceObject(.table, .init(position: [0, 0.225, 0.05]), width: 1.8, height: 0.45, depth: 0.65)
        let isolatedChair = YapSpaceObject(.chair, .init(position: [3.0, 0.45, 0]), width: 0.60, height: 0.90, depth: 0.60)
        let chairSeatCandidate = YapSpaceObject(.table, .init(position: [3.0, 0.23, 0]), width: 0.50, height: 0.46, depth: 0.50)
        let fused = YapSpaceTableFusion.fuse(
            beautified: YapSpaceScan(planes: [floor], objects: [sofa, isolatedChair]),
            depthTables: [sofaSeatCandidate, chairSeatCandidate]
        )
        XCTAssertEqual(fused.objects.filter { $0.kind == .table }.count, 0, "Sofa seat and isolated chair seat must not create phantom tables")

        // 4. Rotated desk (1.8 x 0.85 m at 32 deg yaw) with adjacent lower chair seats should keep tight bounds and accurate yaw.
        var rotAcc = YapSpaceTableFusion.Accumulator()
        let yawRad: Float = 32 * .pi / 180
        let c = cos(yawRad), s = sin(yawRad)
        var rotPts: [SIMD3<Float>] = []
        for ix in 0..<72 {
            for iz in 0..<34 {
                let lx = -0.9 + Float(ix) * 0.025
                let lz = -0.425 + Float(iz) * 0.025
                let wx = lx * c - lz * s
                let wz = lx * s + lz * c
                rotPts.append([wx, 0.75, wz])
                rotPts.append([wx, 0.752, wz])
            }
        }
        // Add tucked-in chair seat 28 cm below tabletop right alongside the desk edge (must not chain into desk).
        for ix in 0..<20 {
            for iz in 0..<20 {
                let lx = -0.25 + Float(ix) * 0.025
                let lz = 0.45 + Float(iz) * 0.025
                let wx = lx * c - lz * s
                let wz = lx * s + lz * c
                rotPts.append([wx, 0.47, wz])
                rotPts.append([wx, 0.472, wz])
            }
        }
        rotAcc.ingest(rotPts)
        let rotTables = rotAcc.extractTables(floors: [floor], walls: [])
        let desk = try XCTUnwrap(rotTables.first { $0.height > 0.65 })
        XCTAssertEqual(desk.width, 1.80, accuracy: 0.14)
        XCTAssertEqual(desk.depth, 0.85, accuracy: 0.14)
        let xDir = desk.place.rotation.act([1, 0, 0])
        var gotDeg = abs(atan2(xDir.z, xDir.x) * 180 / .pi)
        if gotDeg > 90 { gotDeg = 180 - gotDeg }
        XCTAssertEqual(gotDeg, 32, accuracy: 5, "Rotating calipers should recover true desk yaw within 5 degrees")
    }

    func testPinStylesRoundTripBackwardCompatAndFullEditing() throws {
        // 1. Default style omits all keys cleanly and reports isDefault.
        let def = YapSpacePinStyle()
        XCTAssertTrue(def.isDefault)
        let defJSON = try JSONEncoder().encode(def)
        XCTAssertEqual(String(data: defJSON, encoding: .utf8), "{}")
        XCTAssertEqual(try JSONDecoder().decode(YapSpacePinStyle.self, from: defJSON), def)

        // 2. Unknown future enum rawValues gracefully fall back to defaults instead of throwing.
        let futureJSON = Data(#"{"paper":"hologram","font":"comic","alignment":"justify","decoration":"neon","aspect":"ultra","frame":"gold","finish":"chrome","textScale":99.0,"accent":4294901760,"stickerBorder":true}"#.utf8)
        let decoded = try JSONDecoder().decode(YapSpacePinStyle.self, from: futureJSON)
        XCTAssertEqual(decoded.paper, .cream)
        XCTAssertEqual(decoded.font, .sans)
        XCTAssertEqual(decoded.alignment, .leading)
        XCTAssertEqual(decoded.decoration, .stripe)
        XCTAssertEqual(decoded.aspect, .wide)
        XCTAssertEqual(decoded.frame, .none)
        XCTAssertEqual(decoded.finish, .matte)
        XCTAssertEqual(decoded.textScale, YapSpacePinStyle.textScaleRange.upperBound, accuracy: 0.001)
        XCTAssertEqual(decoded.accent, 0xFF0000)
        XCTAssertTrue(decoded.stickerBorder)

        // 3. End-to-end engine creation, display sizes, persistence, full post-edit (text + title + style), and removal scrubbing.
        let ada = try YapSpaceBench(.init("Ada"))
        let space = try ada.engine.addSpace(name: "Studio")
        let dim = try ada.engine.addDimension("Personal", access: .personal, in: space.id)

        let bannerStyle = YapSpacePinStyle(aspect: .banner)
        XCTAssertEqual(YapSpacePin.displaySize(for: .note("hi"), style: bannerStyle), YapSpacePinStyle.Aspect.banner.noteSize)
        let polaroidStyle = YapSpacePinStyle(frame: .polaroid)
        let dummyAsset = try ada.engine.keep(YapSpaceBench.picture(), .jpeg)
        let polaroidSize = YapSpacePin.displaySize(for: .image(dummyAsset), style: polaroidStyle)
        XCTAssertGreaterThan(polaroidSize.y, YapSpacePin.Content.image(dummyAsset).size.y)
        let initialStyle = YapSpacePinStyle(
            paper: .blueprint, font: .mono, alignment: .center, decoration: .grid,
            aspect: .tall, textScale: 1.25, accent: 0x3B7DD8, frame: .none, finish: .matte, stickerBorder: false
        )
        let pin = try ada.engine.addPin(.note("Wi-Fi: yap-5g"), title: "Network", surface: .wall, place: place, in: dim.id) {
            $0.style = initialStyle
        }
        let reloaded = try XCTUnwrap(ada.again().pins(in: dim.id).first)
        XCTAssertEqual(reloaded.id, pin.id)
        XCTAssertEqual(reloaded.title, "Network")
        XCTAssertEqual(reloaded.content, .note("Wi-Fi: yap-5g"))
        XCTAssertEqual(reloaded.style, initialStyle)

        // Edit note body, title, and style completely after placement.
        let editedStyle = YapSpacePinStyle(
            paper: .glass, font: .handwritten, alignment: .trailing, decoration: .header,
            aspect: .square, textScale: 0.85, accent: 0x6B5BD2
        )
        try ada.engine.changePin(pin.id, in: dim.id) {
            $0.title = "Guest Wi-Fi"
            $0.content = .note("Wi-Fi: yap-guest-2026")
            $0.style = editedStyle
        }
        let edited = try XCTUnwrap(ada.again().pins(in: dim.id).first)
        XCTAssertEqual(edited.title, "Guest Wi-Fi")
        XCTAssertEqual(edited.content, .note("Wi-Fi: yap-guest-2026"))
        XCTAssertEqual(edited.style, editedStyle)
        XCTAssertEqual(edited.revision, 2)

        // Removal clears sensitive style & text metadata.
        try ada.engine.removePin(pin.id, in: dim.id)
        XCTAssertTrue(try ada.again().pins(in: dim.id).isEmpty)
    }

    func testUnreadableVaultDoesNotFalselyLockSpaces() throws {
        struct TransientVaultError: Error {}
        final class LockBox: @unchecked Sendable { var isOn = false }
        let box = LockBox()
        let gate = YapSpaceGate { box.isOn }
        gate.say(false)
        let files = YapSpaceMemoryFiles()
        let secrets = YapperMemorySecrets()
        let engine = YapSpaceEngine(gate: gate, files: files, secrets: secrets, people: { throw TransientVaultError() })

        // When Privacy Lock is off, a transient people/vault error throws `.unreadable`, not `.locked`,
        // so YapSpaceDesk never latches into a false-positive "Privacy Lock Is On" state.
        XCTAssertThrowsError(try engine.contents()) { error in
            XCTAssertEqual(error as? YapSpaces.Failure, .unreadable)
        }
        let desk = YapSpaceDesk(engine: engine, gate: gate, usesPeerToPeer: false) { false }
        desk.setLocked(false)
        XCTAssertFalse(desk.isLocked)

        // When Privacy Lock is actually on, the same failure still fails closed with `.locked`.
        box.isOn = true
        XCTAssertThrowsError(try engine.contents()) { error in
            XCTAssertEqual(error as? YapSpaces.Failure, .locked)
        }
        desk.reload()
        XCTAssertTrue(desk.isLocked)
    }

    func testSplatExtractionDefaultsToFullDensityToPreventScanlines() throws {
        let dw = 24, dh = 18
        let depth = [Float32](repeating: 3.5, count: dw * dh)
        let conf = [UInt8](repeating: 2, count: dw * dh)
        let iw = 48, ih = 36
        let luma = [UInt8](repeating: 160, count: iw * ih)
        let chroma = [UInt8](repeating: 128, count: (iw / 2) * (ih / 2) * 2)
        let defaultSamples = depth.withUnsafeBufferPointer { dBuf in
            conf.withUnsafeBufferPointer { cBuf in
                luma.withUnsafeBufferPointer { yBuf in
                    chroma.withUnsafeBufferPointer { cbcrBuf in
                        YapSplatBuilder.extractSamples(
                            depthWidth: dw, depthHeight: dh, depthRowStride: dw, depth: dBuf.baseAddress!,
                            confidenceRowStride: dw, confidence: cBuf.baseAddress!,
                            imageWidth: iw, imageHeight: ih,
                            lumaRowStride: iw, luma: yBuf.baseAddress!,
                            chromaRowStride: iw, chroma: cbcrBuf.baseAddress!,
                            fx: 28, fy: 28, cx: 12, cy: 9,
                            cameraToWorld: matrix_identity_float4x4
                        )
                    }
                }
            }
        }
        // With default step = 1 and 2x2 RGB sub-pixel supersampling (z <= 4.0 m), every interior pixel (22 * 16 = 352) emits 4 samples.
        XCTAssertEqual(defaultSamples.count, (dw - 2) * (dh - 2) * 4)
    }

    func testSplatAdaptiveRefinementAndObliqueWallPreservation() throws {
        // 1. Uniform LiDAR cloud (>= minVoxels) with a dense patch (1.5cm), a sparse distant wall (4.5cm), and 1 isolated floater.
        var positions: [SIMD3<Float>] = []
        var scales: [SIMD3<Float>] = []
        var rotations: [SIMD4<Float>] = []
        var opacities: [Float] = []
        var colors: [SIMD3<Float>] = []
        let uniformScale = SIMD3<Float>(log(0.0176), log(0.0176), log(0.004))
        // Dense close wall: 10x10 grid (100 splats) at 1.5 cm spacing
        for ix in 0..<10 {
            for iy in 0..<10 {
                positions.append([Float(ix) * 0.015, Float(iy) * 0.015, -1.0])
                scales.append(uniformScale)
                rotations.append([0, 0, 0, 1])
                opacities.append(2.8)
                colors.append([0.2, 0.2, 0.2])
            }
        }
        // Sparse distant wall: 10x10 grid (100 splats) at 4.5 cm spacing
        for ix in 0..<10 {
            for iy in 0..<10 {
                positions.append([2.0 + Float(ix) * 0.045, Float(iy) * 0.045, -3.5])
                scales.append(uniformScale)
                rotations.append([0, 0, 0, 1])
                opacities.append(2.8)
                colors.append([0.1, 0.1, 0.1])
            }
        }
        // Isolated mid-air floater 1 meter away from everything
        positions.append([0.5, 2.5, -2.0])
        scales.append(uniformScale)
        rotations.append([0, 0, 0, 1])
        opacities.append(2.8)
        colors.append([0.9, 0.9, 0.9])

        let uniformCloud = YapSplatCloud(
            positions: positions, scales: scales, rotations: rotations,
            opacities: opacities, colors: colors
        )
        let refined = uniformCloud.refinedAdaptiveLiDARIfUniform()
        // Floater pruned (200 wall splats remain, floater at y=2.5 dropped).
        XCTAssertEqual(refined.count, 200)
        XCTAssertFalse(refined.positions.contains { $0.y > 2.0 })
        // Sparse wall splats must expand larger than dense close splats to seal scanline gaps.
        let denseSigma = refined.positions.enumerated()
            .filter { $0.element.x < 0.5 }
            .map { exp(refined.scales[$0.offset].x) }
        let sparseSigma = refined.positions.enumerated()
            .filter { $0.element.x > 1.5 }
            .map { exp(refined.scales[$0.offset].x) }
        let avgDense = denseSigma.reduce(0, +) / Float(denseSigma.count)
        let avgSparse = sparseSigma.reduce(0, +) / Float(sparseSigma.count)
        XCTAssertGreaterThan(avgSparse, avgDense * 1.6, "Sparse distant walls must adaptively widen while dense close surfaces stay crisp")

        // 2. Externally trained multi-scale cloud is left completely untouched.
        let trainedScales = (0..<200).map { i in
            let s = log(0.005 + Float(i) * 0.0004)
            return SIMD3<Float>(s, s * 0.9, log(0.003))
        }
        let trainedPositions = (0..<200).map { i in SIMD3<Float>(Float(i) * 0.1, 0, -2.0) }
        let external = YapSplatCloud(
            positions: trainedPositions,
            scales: trainedScales,
            rotations: Array(repeating: [0, 0, 0, 1], count: 200),
            opacities: Array(repeating: 2.0, count: 200),
            colors: Array(repeating: [0.3, 0.3, 0.3], count: 200)
        )
        let untouched = external.refinedAdaptiveLiDARIfUniform()
        XCTAssertEqual(untouched.count, external.count)
        XCTAssertEqual(untouched.scales, external.scales)

        // 3. Oblique flat wall (depth ramps smoothly at 45° across columns) must NOT be deleted by the edge filter.
        let dw = 24, dh = 18
        var obliqueDepth = [Float32](repeating: 0, count: dw * dh)
        for y in 0..<dh {
            for x in 0..<dw {
                // Linear ramp z = 1.5 + 0.08 * x (1st derivative = 0.08/px > old threshold, 2nd derivative = 0)
                obliqueDepth[y * dw + x] = 1.5 + Float(x) * 0.08
            }
        }
        let conf = [UInt8](repeating: 2, count: dw * dh)
        let iw = 48, ih = 36
        let luma = [UInt8](repeating: 160, count: iw * ih)
        let chroma = [UInt8](repeating: 128, count: (iw / 2) * (ih / 2) * 2)
        let obliqueSamples = obliqueDepth.withUnsafeBufferPointer { dBuf in
            conf.withUnsafeBufferPointer { cBuf in
                luma.withUnsafeBufferPointer { yBuf in
                    chroma.withUnsafeBufferPointer { cbcrBuf in
                        YapSplatBuilder.extractSamples(
                            depthWidth: dw, depthHeight: dh, depthRowStride: dw, depth: dBuf.baseAddress!,
                            confidenceRowStride: dw, confidence: cBuf.baseAddress!,
                            imageWidth: iw, imageHeight: ih,
                            lumaRowStride: iw, luma: yBuf.baseAddress!,
                            chromaRowStride: iw, chroma: cbcrBuf.baseAddress!,
                            fx: 28, fy: 28, cx: 12, cy: 9,
                            cameraToWorld: matrix_identity_float4x4
                        )
                    }
                }
            }
        }
        // All interior pixels (22 * 16 = 352) survive, each emitting 2x2 supersampled surfels (z <= 3.34m < 4.0m).
        XCTAssertEqual(obliqueSamples.count, (dw - 2) * (dh - 2) * 4, "Oblique flat walls must be preserved by 2nd-derivative curvature filtering")
    }

    // MARK: Instant Space Recognition (Visual Prints + HMAC Place Presence)

    func testSpaceSignatureQuantizationPlacePresenceAndVisualMatching() throws {
        func syntheticEmbedding(seed: Int, dim: Int = 768) -> [Float] {
            var v = [Float](repeating: 0, count: dim)
            for i in 0..<dim {
                let angle = Float((i + 1) * (seed * 17 + 3)) * 0.137
                v[i] = sin(angle) + 0.5 * cos(angle * 1.7 + Float(seed))
            }
            return YapSpaceSignature.unitNormalize(v)!
        }

        let officeA = syntheticEmbedding(seed: 1)
        var officeSlightlyShifted = officeA
        for i in 0..<768 { officeSlightlyShifted[i] += (i % 2 == 0 ? 0.008 : -0.008) }
        officeSlightlyShifted = YapSpaceSignature.unitNormalize(officeSlightlyShifted)!

        let kitchen = syntheticEmbedding(seed: 2)
        let cafe = syntheticEmbedding(seed: 3)

        // 1. Packing quantization preserves cosine similarity tightly (772 bytes = 4-byte Float32 scale + 768 Int8)
        let packedOffice = try XCTUnwrap(YapSpaceSignature.pack(officeA))
        XCTAssertEqual(packedOffice.count, 4 + 768)
        let selfDist = try XCTUnwrap(YapSpaceSignature.cosineDistance(officeA, to: packedOffice))
        XCTAssertLessThan(selfDist, 0.001)
        let shiftedDist = try XCTUnwrap(YapSpaceSignature.cosineDistance(officeSlightlyShifted, to: packedOffice))
        XCTAssertLessThan(shiftedDist, 0.05)
        let kitchenDist = try XCTUnwrap(YapSpaceSignature.cosineDistance(kitchen, to: packedOffice))
        XCTAssertGreaterThan(kitchenDist, 0.5)

        // 2. Diversity deduplication & cap at maxVisualPrints (16)
        var sig = YapSpaceSignature()
        XCTAssertTrue(sig.mergeVisualPrint(officeA))
        XCTAssertFalse(sig.mergeVisualPrint(officeA), "Near-duplicate angle must be deduplicated")
        for s in 2...25 {
            _ = sig.mergeVisualPrint(syntheticEmbedding(seed: s))
        }
        XCTAssertEqual(sig.visualPrints.count, YapSpaceSignature.maxVisualPrints)

        // 3. Place presence (0 ms HMAC token intersection)
        let fixedNow = Date(timeIntervalSince1970: 1_766_740_000)
        var officeSig = YapSpaceSignature(visualPrints: [packedOffice], placeTokens: ["hmac_home_1", "hmac_home_2"], updatedAt: fixedNow)
        let kitchenSig = YapSpaceSignature(visualPrints: [try XCTUnwrap(YapSpaceSignature.pack(kitchen))], placeTokens: ["hmac_kitchen_1"], updatedAt: fixedNow)
        XCTAssertEqual(YapSpaceSignature.placePresence(currentTokens: ["hmac_home_2", "hmac_other"], signature: officeSig), .here)
        XCTAssertEqual(YapSpaceSignature.placePresence(currentTokens: ["hmac_work_9"], signature: officeSig), .away)
        XCTAssertEqual(YapSpaceSignature.placePresence(currentTokens: [], signature: officeSig), .unknown)
        XCTAssertEqual(YapSpaceSignature.placePresence(currentTokens: ["hmac_home_1"], signature: YapSpaceSignature()), .unknown)

        // 4. Visual matching across target + sibling spaces
        let officeID = "space-office", kitchenID = "space-kitchen"
        let allSigs = [officeID: officeSig, kitchenID: kitchenSig]
        let hit = YapSpaceSignature.matchVisual(officeSlightlyShifted, targetSpaceID: officeID, signatures: allSigs)
        if case .inSpace(let d) = hit {
            XCTAssertLessThan(d, YapSpaceSignature.matchThreshold)
        } else {
            XCTFail("Expected .inSpace for shifted viewpoint, got \(hit)")
        }

        let otherHit = YapSpaceSignature.matchVisual(kitchen, targetSpaceID: officeID, signatures: allSigs)
        if case .inOtherSpace(let matchedID, let d) = otherHit {
            XCTAssertEqual(matchedID, kitchenID)
            XCTAssertLessThan(d, YapSpaceSignature.otherSpaceThreshold)
        } else {
            XCTFail("Expected .inOtherSpace(kitchenID), got \(otherHit)")
        }

        let mismatch = YapSpaceSignature.matchVisual(cafe, targetSpaceID: officeID, signatures: allSigs)
        if case .notInSpace(let d) = mismatch {
            XCTAssertGreaterThanOrEqual(d, YapSpaceSignature.mismatchThreshold)
        } else {
            XCTFail("Expected .notInSpace for completely distinct cafe scene, got \(mismatch)")
        }

        // Empty target signature returns .uncertain
        XCTAssertEqual(YapSpaceSignature.matchVisual(officeA, targetSpaceID: "space-missing", signatures: [:]), .uncertain(distance: nil))

        // 5. Local-only encrypted persistence, P2P exclusion, Privacy Lock fail-closed, and delete cleanup
        let ada = try YapSpaceBench(.init("Ada"))
        let desk = YapSpaceDesk(engine: ada.engine, gate: ada.gate, usesPeerToPeer: false) { false }
        desk.setLocked(false)
        let room = try XCTUnwrap(desk.add(
            YapSpaceScan(planes: YapSpacePlane.room(), objects: []),
            name: "Office",
            map: nil,
            signature: officeSig
        ))
        // Persists across cold reload
        let reloaded = ada.again()
        let restored = try XCTUnwrap(reloaded.signature(for: room.id))
        XCTAssertEqual(restored, officeSig)
        XCTAssertEqual(try reloaded.allSignatures()[room.id], officeSig)

        // Never written in plaintext on disk
        XCTAssertNil(ada.files.bytes.range(of: Data("hmac_home_1".utf8)), "Place tokens must be encrypted at rest")

        // Never exposed in P2P catalog
        let catalogData = try ada.engine.catalog().data
        XCTAssertNil(catalogData.range(of: Data("hmac_home_1".utf8)), "Signatures must never leave the device over Mesh")

        // Merge updates place tokens + visual prints cleanly
        officeSig.mergePlaceTokens(["hmac_home_3"])
        try ada.engine.mergeSignature(visualPrints: [try XCTUnwrap(YapSpaceSignature.pack(cafe))], placeTokens: ["hmac_home_3"], for: room.id)
        let merged = try XCTUnwrap(ada.engine.signature(for: room.id))
        XCTAssertEqual(merged.visualPrints.count, 2)
        XCTAssertTrue(merged.placeTokens.contains("hmac_home_3"))

        // Privacy Lock fails closed on signature reads & writes
        ada.isSavedLocked.isOn = true
        desk.setLocked(true)
        XCTAssertThrowsError(try ada.engine.signature(for: room.id))
        XCTAssertThrowsError(try ada.engine.allSignatures())
        XCTAssertThrowsError(try ada.engine.mergeSignature(visualPrints: [], placeTokens: ["should_fail"], for: room.id))
        XCTAssertNil(desk.signature(for: room.id))
        XCTAssertTrue(desk.allSignatures().isEmpty)

        // Unlock & delete space wipes signature completely
        ada.isSavedLocked.isOn = false
        desk.setLocked(false)
        try ada.engine.removeSpace(room.id)
        XCTAssertNil(try ada.engine.signature(for: room.id))
        XCTAssertTrue(try ada.engine.allSignatures().isEmpty)
    }
}
