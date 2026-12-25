import CryptoKit
import Foundation
import simd
#if canImport(YapCore)
import YapCore
#endif

// MARK: - Where something is

/// A place in a Space, in metres from its anchor: x to the right, y up, z towards whoever stands at the anchor.
public struct YapSpaceTransform: Codable, Equatable, Sendable {
    public static let reach: Float = 50
    public static let scales: ClosedRange<Float> = 0.05...10

    public private(set) var position: SIMD3<Float>
    public private(set) var rotation: simd_quatf
    public private(set) var scale: Float

    /// Whatever it is given, something comes out that can be drawn.
    public init(position: SIMD3<Float> = .zero, rotation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), scale: Float = 1) {
        func finite(_ value: Float) -> Float { value.isFinite ? min(max(value, -Self.reach), Self.reach) : 0 }
        self.position = SIMD3(finite(position.x), finite(position.y), finite(position.z))
        // One that has the right length stays as it is, to the last bit: what is read has to be what was written.
        let length = rotation.length
        self.rotation = !length.isFinite || length <= 0.000_1 ? simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
            : abs(length - 1) < 0.000_01 ? rotation : rotation.normalized
        self.scale = scale.isFinite ? min(max(scale, Self.scales.lowerBound), Self.scales.upperBound) : 1
    }

    /// From something that measures in metres. Its scale is not taken over: that is in how large a thing is.
    public init(_ matrix: simd_float4x4) {
        func axis(_ column: SIMD4<Float>) -> SIMD3<Float> { SIMD3(column.x, column.y, column.z) }
        let x = axis(matrix.columns.0), y = axis(matrix.columns.1), z = axis(matrix.columns.2)
        let isUsable = [x, y, z].allSatisfy { simd_length($0).isFinite && simd_length($0) > 0.000_1 }
        self.init(
            position: axis(matrix.columns.3),
            rotation: isUsable ? simd_quatf(simd_float3x3(simd_normalize(x), simd_normalize(y), simd_normalize(z))) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))
    }

    public func moved(by offset: SIMD3<Float>) -> YapSpaceTransform { .init(position: position + offset, rotation: rotation, scale: scale) }
    public func turned(by radians: Float) -> YapSpaceTransform {
        .init(position: position, rotation: simd_quatf(angle: radians, axis: [0, 1, 0]) * rotation, scale: scale)
    }
    public func scaled(to scale: Float) -> YapSpaceTransform { .init(position: position, rotation: rotation, scale: scale) }

    public var matrix: simd_float4x4 {
        var matrix = simd_float4x4(rotation)
        matrix.columns.0 *= scale
        matrix.columns.1 *= scale
        matrix.columns.2 *= scale
        matrix.columns.3 = SIMD4(position, 1)
        return matrix
    }

    public init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        var values: [Float] = []
        while !list.isAtEnd, values.count < 8 { values.append(try list.decode(Float.self)) }
        guard values.count == 8, list.isAtEnd else { throw YapSpaces.Failure.malformed }
        self.init(
            position: SIMD3(values[0], values[1], values[2]), rotation: simd_quatf(ix: values[3], iy: values[4], iz: values[5], r: values[6]),
            scale: values[7])
    }

    public func encode(to encoder: Encoder) throws {
        var list = encoder.unkeyedContainer()
        let turn = rotation.vector
        for value in [position.x, position.y, position.z, turn.x, turn.y, turn.z, turn.w, scale] { try list.encode(value) }
    }
}

public enum YapSpaceSurface: String, Codable, CaseIterable, Sendable {
    case wall
    case table
    case floating

    public var label: String {
        switch self {
        case .wall: return "On a Wall"
        case .table: return "On a Table"
        case .floating: return "Floating"
        }
    }

    public var symbol: String {
        switch self {
        case .wall: return "rectangle.portrait"
        case .table: return "table.furniture"
        case .floating: return "circle.dotted"
        }
    }
}

// MARK: - Files

/// A file, by what is in it.
public struct YapSpaceAsset: Codable, Equatable, Hashable, Sendable {
    public enum Format: String, Codable, Sendable, CaseIterable {
        case jpeg, png, mp4, mov, usdz, reality, splat, map, aac, yapscan

        public init?(fileExtension: String) {
            switch fileExtension.lowercased() {
            case "jpg", "jpeg": self = .jpeg
            case "ply": self = .splat
            case let other: self.init(rawValue: other)
            }
        }

        public var fileExtension: String { self == .splat ? "ply" : rawValue }
        public var isModel: Bool { self == .usdz || self == .reality }
        public var isVideo: Bool { self == .mp4 || self == .mov }
        public var isPicture: Bool { self == .jpeg || self == .png }

        /// What the file itself says at its beginning. A name can say anything.
        func fits(_ data: Data) -> Bool {
            func begins(_ bytes: [UInt8], at offset: Int = 0) -> Bool { data.dropFirst(offset).prefix(bytes.count).elementsEqual(bytes) }
            switch self {
            case .jpeg: return begins([0xFF, 0xD8, 0xFF])
            case .png: return begins([0x89, 0x50, 0x4E, 0x47])
            case .mp4, .mov: return begins(Array("ftyp".utf8), at: 4) || begins(Array("moov".utf8), at: 4) || begins(Array("wide".utf8), at: 4)
            case .usdz: return begins([0x50, 0x4B, 0x03, 0x04])
            case .splat: return begins(Array("ply".utf8))
            case .yapscan: return begins(Array("YSCN".utf8))
            case .aac: return begins([0xFF, 0xF1])
            case .reality, .map: return !data.isEmpty
            }
        }

        public var maxBytes: Int {
            switch self {
            case .jpeg, .png, .aac: return 12 * 1_024 * 1_024
            case .map: return 40 * 1_024 * 1_024
            case .mp4, .mov, .usdz, .reality: return 80 * 1_024 * 1_024
            case .splat, .yapscan: return 250 * 1_024 * 1_024
            }
        }
    }

    /// The SHA-256 of the file, in hex.
    public let hash: String
    public let bytes: Int
    public let format: Format

    public init(_ data: Data, _ format: Format) throws {
        guard data.count <= format.maxBytes else { throw YapSpaces.Failure.tooLarge }
        guard format.fits(data) else { throw YapSpaces.Failure.malformed }
        hash = YapSpaces.hex(Data(SHA256.hash(data: data)))
        bytes = data.count
        self.format = format
    }

    /// Whether this is that file.
    func isOf(_ data: Data) -> Bool { data.count == bytes && YapSpaces.hex(Data(SHA256.hash(data: data))) == hash && format.fits(data) }

    var isValid: Bool {
        hash.count == 64 && hash.allSatisfy { $0.isHexDigit && !$0.isUppercase } && (1...format.maxBytes).contains(bytes)
    }
}

/// Where something new goes before anybody has moved it: on the wall, on the table or in front of whoever looks, and
/// not on top of what is there already.
public enum YapSpacePlacement {
    /// A camera calls the place it was switched on zero, so the ground and the middle are asked of the room. What
    /// stands on nothing looks where the largest wall looks.
    static func middle(of planes: [YapSpacePlane]) -> (ground: SIMD3<Float>, facing: simd_quatf) {
        let still = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        let facing = planes.first { $0.kind == .wall && $0.part == nil }.map { wall -> simd_quatf in
            let out = wall.normal
            return hypot(out.x, out.z) > 0.01 ? simd_quatf(angle: atan2(out.x, out.z), axis: [0, 1, 0]) : still
        } ?? still
        if let floor = planes.first(where: { $0.kind == .floor }) { return (floor.place.position, facing) }
        let corners = planes.flatMap(\.corners)
        guard let first = corners.first else { return (.zero, facing) }
        let low = corners.reduce(first, simd_min), high = corners.reduce(first, simd_max)
        return ([(low.x + high.x) / 2, low.y, (low.z + high.z) / 2], facing)
    }

    /// - Parameters:
    ///   - planes: `surfaces` of the Space, the largest of each kind first.
    ///   - objects: its furniture. Nothing is hung behind it, nor on a door or a window.
    public static func next(
        _ content: YapSpacePin.Content, on surface: YapSpaceSurface, in planes: [YapSpacePlane], beside count: Int, around objects: [YapSpaceObject] = []
    ) -> YapSpaceTransform {
        let size = content.size, (ground, facing) = middle(of: planes)
        // 0, 1, -1, 2, -2: from the middle outwards.
        let step = Float((count % 5 + 1) / 2) * (count % 2 == 1 ? 1 : -1)
        let row = Float((count / 5) % 2)
        func on(_ plane: YapSpacePlane, _ x: Float, _ y: Float) -> SIMD3<Float> {
            let limit = SIMD2(max(0, plane.width / 2 - size.x / 2), max(0, plane.height / 2 - size.y / 2))
            let point = plane.place.matrix * SIMD4(min(max(x, -limit.x), limit.x), min(max(y, -limit.y), limit.y), 0.015, 1)
            return SIMD3(point.x, point.y, point.z)
        }
        switch surface {
        case .wall:
            guard let wall = planes.first(where: { $0.kind == .wall && $0.part == nil }) else { break }
            // Beside the middle first, then further out, and over all of it last.
            var places: [SIMD3<Float>] = []
            let reach = max(2, min(8, Int((wall.width - size.x) / 1.5)))
            func add(_ steps: ClosedRange<Int>, _ rows: [Float]) {
                for row in rows { for step in steps { for side: Float in step == 0 ? [1] : [1, -1] {
                    let place = on(wall, side * Float(step) * 0.75, row)
                    if !places.contains(place) { places.append(place) }
                } } }
            }
            add(0...2, [0.25, -0.35])
            if reach > 2 { add(3...reach, [0.25, -0.35]) }
            add(0...reach, [0.8])
            // As whoever stands in front of the wall sees it: how far to the side, how high, and how far out.
            let turn = wall.place.rotation.inverse, middle = wall.place.position
            var taken: [(low: SIMD3<Float>, high: SIMD3<Float>)] = []
            for corners in objects.map(\.corners) + planes.filter({ $0.part != nil }).map(\.corners) {
                let there = corners.map { turn.act($0 - middle) }
                let low = there.reduce(there[0], simd_min), high = there.reduce(there[0], simd_max)
                if low.z < 0.4, high.z > -0.2 { taken.append((low, high)) }
            }
            let half = SIMD2<Float>(size.x / 2, size.y / 2)
            let free = places.filter { (place: SIMD3<Float>) -> Bool in
                let at = turn.act(place - middle)
                for one in taken {
                    let isBeside = at.x + half.x <= one.low.x || at.x - half.x >= one.high.x
                    let isOver = at.y + half.y <= one.low.y || at.y - half.y >= one.high.y
                    if !isBeside, !isOver { return false }
                }
                return true
            }
            let open = free.isEmpty ? places : free
            return .init(position: open[count % open.count], rotation: wall.place.rotation)
        case .table:
            guard let table = planes.first(where: { $0.kind == .table }) else { break }
            return standing(content, at: on(table, step * 0.42, row * 0.22 - 0.05), facing: facing)
        case .floating: break
        }
        return .init(position: ground + facing.act([step * 0.6, 1.35 - row * 0.4, -0.7]), rotation: facing)
    }

    /// It stands there, leaning back a little.
    static func standing(_ content: YapSpacePin.Content, at point: SIMD3<Float>, facing: simd_quatf) -> YapSpaceTransform {
        .init(position: point + [0, content.size.y / 2, 0], rotation: facing * simd_quatf(angle: -0.12, axis: [1, 0, 0]))
    }
}

/// Where somebody put a finger on a wall or on a piece of furniture.
public struct YapSpaceSpot: Equatable, Sendable {
    public let surface: YapSpaceSurface
    let point: SIMD3<Float>
    let rotation: simd_quatf

    /// On a wall, right where the finger was.
    public init(on wall: YapSpacePlane, at point: SIMD3<Float>) {
        surface = .wall
        self.point = point - wall.normal * (simd_dot(point - wall.place.position, wall.normal) - 0.015)
        rotation = wall.place.rotation
    }

    /// On top of something, looking at whoever put it there.
    public init(on top: YapSpacePlane, seenFrom eye: SIMD3<Float>) {
        surface = .table
        point = top.place.position
        let way = eye - point
        rotation = simd_quatf(angle: atan2(way.x, way.z), axis: [0, 1, 0])
    }

    public func place(for content: YapSpacePin.Content) -> YapSpaceTransform {
        surface == .wall ? .init(position: point, rotation: rotation) : YapSpacePlacement.standing(content, at: point, facing: rotation)
    }
}

// MARK: - The Space

/// A flat part of a room.
public struct YapSpacePlane: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case floor, wall, table }
    /// What a piece of a wall is, if it is not just wall. A Yap that has not heard of it sees wall there.
    public enum Part: String, Codable, Sendable { case door, window }
    public let kind: Kind
    public let part: Part?
    /// Its middle. It lies in x and y of its own, and z is what sticks out of it.
    public let place: YapSpaceTransform
    public let width: Float
    public let height: Float

    public init(_ kind: Kind, _ place: YapSpaceTransform, width: Float, height: Float, part: Part? = nil) {
        self.kind = kind
        self.part = part
        self.place = place
        self.width = width.isFinite ? min(max(width, 0.05), YapSpaceTransform.reach) : 1
        self.height = height.isFinite ? min(max(height, 0.05), YapSpaceTransform.reach) : 1
    }

    private enum CodingKeys: String, CodingKey { case kind, part, place, width, height }

    /// By way of the limits: it may come from somebody nearby.
    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            try box.decode(Kind.self, forKey: .kind), try box.decode(YapSpaceTransform.self, forKey: .place),
            width: try box.decode(Float.self, forKey: .width), height: try box.decode(Float.self, forKey: .height),
            part: try box.decodeIfPresent(String.self, forKey: .part).flatMap(Part.init))
    }

    /// Out of it, into the room.
    public var normal: SIMD3<Float> { place.rotation.act([0, 0, 1]) }

    public var corners: [SIMD3<Float>] {
        [(-1, 1), (1, 1), (1, -1), (-1, -1)].map { x, y in
            let corner = place.matrix * SIMD4<Float>(Float(x) * width / 2, Float(y) * height / 2, 0, 1)
            return SIMD3(corner.x, corner.y, corner.z)
        }
    }

    /// A room as a box, for one that nobody walked through with a camera.
    public static func room(width: Float = 4, depth: Float = 4, height: Float = 2.6) -> [YapSpacePlane] {
        func turn(_ degrees: Float, _ axis: SIMD3<Float>) -> simd_quatf { simd_quatf(angle: degrees * .pi / 180, axis: axis) }
        return [
            .init(.floor, .init(position: [0, 0, 0], rotation: turn(-90, [1, 0, 0])), width: width, height: depth),
            .init(.wall, .init(position: [0, height / 2, -depth / 2]), width: width, height: height),
            .init(.wall, .init(position: [-width / 2, height / 2, 0], rotation: turn(90, [0, 1, 0])), width: depth, height: height),
            .init(.wall, .init(position: [width / 2, height / 2, 0], rotation: turn(-90, [0, 1, 0])), width: depth, height: height),
            .init(.table, .init(position: [0, 0.74, -depth * 0.12], rotation: turn(-90, [1, 0, 0])), width: 1.5, height: 0.8)
        ]
    }
}

/// A piece of furniture: what it is, where it stands and how large it is. Never what it looks like.
public struct YapSpaceObject: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case table, chair, sofa, bed, storage, television, fireplace, bathtub, toilet, sink, refrigerator, stove, dishwasher, washerDryer, oven
        case stairs, other

        /// Something a later Yap knows is still something that stands there.
        public init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }
    }

    public static let sides: ClosedRange<Float> = 0.02...20

    public let kind: Kind
    /// The middle of the box it fits into. y is up, and z is its front.
    public let place: YapSpaceTransform
    public let width: Float
    public let height: Float
    public let depth: Float

    public init(_ kind: Kind, _ place: YapSpaceTransform, width: Float, height: Float, depth: Float) {
        func side(_ value: Float) -> Float { value.isFinite ? min(max(value, Self.sides.lowerBound), Self.sides.upperBound) : 0.5 }
        self.kind = kind
        self.place = place
        (self.width, self.height, self.depth) = (side(width), side(height), side(depth))
    }

    private enum CodingKeys: String, CodingKey { case kind, place, width, height, depth }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            try box.decode(Kind.self, forKey: .kind), try box.decode(YapSpaceTransform.self, forKey: .place),
            width: try box.decode(Float.self, forKey: .width), height: try box.decode(Float.self, forKey: .height),
            depth: try box.decode(Float.self, forKey: .depth))
    }

    public var size: SIMD3<Float> { [width, height, depth] }

    /// What can be put on it.
    public var top: YapSpacePlane {
        .init(
            .table, .init(
                position: place.position + place.rotation.act([0, height * place.scale / 2, 0]),
                rotation: place.rotation * simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])),
            width: width * place.scale, height: depth * place.scale)
    }

    public var corners: [SIMD3<Float>] {
        (0..<8).map { index in
            let sign = SIMD3<Float>(index & 1 == 0 ? -0.5 : 0.5, index & 2 == 0 ? -0.5 : 0.5, index & 4 == 0 ? -0.5 : 0.5)
            let corner = place.matrix * SIMD4(sign * size, 1)
            return SIMD3(corner.x, corner.y, corner.z)
        }
    }
}

/// What a camera made out of a room, put in order: every wall looks into the room, the largest is first, and there
/// is no more of it than a Space holds. The app hands in what RoomPlan or ARKit found; nothing here knows either.
public struct YapSpaceScan: Equatable, Sendable {
    /// Something flat with its three sides, the thinnest of which sticks out of it.
    public struct Piece: Sendable {
        let kind: YapSpacePlane.Kind
        let part: YapSpacePlane.Part?
        let transform: simd_float4x4
        let size: SIMD3<Float>

        public init(_ kind: YapSpacePlane.Kind, _ transform: simd_float4x4, size: SIMD3<Float>, part: YapSpacePlane.Part? = nil) {
            self.kind = kind
            self.part = part
            self.transform = transform
            self.size = size
        }

        /// Upright when it is a wall and level when it is not, whichever way the camera had its sides.
        func plane(inside: SIMD3<Float>?) -> YapSpacePlane? {
            let numbers = [transform.columns.0, transform.columns.1, transform.columns.2, transform.columns.3]
            guard numbers.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }), size.x.isFinite, size.y.isFinite, size.z.isFinite
            else { return nil }
            func axis(_ index: Int) -> SIMD3<Float> { SIMD3(numbers[index].x, numbers[index].y, numbers[index].z) }
            let thin = size.z <= size.x && size.z <= size.y ? 2 : size.y <= size.x ? 1 : 0
            let (across, along) = thin == 2 ? (0, 1) : thin == 1 ? (0, 2) : (2, 1)
            let middle = axis(3), half = (axis(across) * size[across] / 2, axis(along) * size[along] / 2)
            let up = SIMD3<Float>(0, 1, 0)
            var out: SIMD3<Float>, high: SIMD3<Float>
            if kind == .wall {
                out = axis(thin)
                out.y = 0
                guard simd_length(out) > 0.01 else { return nil }
                out = simd_normalize(out)
                if let inside, simd_dot(out, inside - middle) < 0 { out = -out }
                high = up
            } else {
                out = up
                high = half.1
                high.y = 0
                guard simd_length(high) > 0.001 else { return nil }
                high = simd_normalize(high) * (thin == 1 ? -1 : 1)
            }
            let side = simd_cross(high, out)
            let width = 2 * (abs(simd_dot(half.0, side)) + abs(simd_dot(half.1, side)))
            let height = 2 * (abs(simd_dot(half.0, high)) + abs(simd_dot(half.1, high)))
            guard width > 0.05, height > 0.05 else { return nil }
            return .init(kind, .init(position: middle, rotation: simd_quatf(simd_float3x3(side, high, out))), width: width, height: height, part: part)
        }
    }

    public private(set) var planes: [YapSpacePlane] = []
    public private(set) var objects: [YapSpaceObject] = []

    public init() {}

    /// Of a room that is in order already.
    public init(planes: [YapSpacePlane], objects: [YapSpaceObject]) {
        (self.planes, self.objects) = (Array(planes.prefix(YapSpace.maxPlanes)), Array(objects.prefix(YapSpace.maxObjects)))
    }

    public init(_ pieces: [Piece], objects: [YapSpaceObject] = []) {
        // The middle of all there is, which is inside of any room that is not very odd.
        let all = pieces.filter { $0.part == nil }.compactMap { $0.plane(inside: nil)?.corners }.flatMap { $0 } + objects.map(\.place.position)
        let inside = all.first.map { first in (all.reduce(first, simd_min) + all.reduce(first, simd_max)) / 2 }
        func rank(_ plane: YapSpacePlane) -> Int { plane.part != nil ? 2 : plane.kind == .floor ? 0 : 1 }
        var found = pieces.compactMap { $0.plane(inside: inside) }
        if let floor = Self.floor(under: found) { found.append(floor) }
        planes = Array(found.sorted {
            (rank($0), -$0.width * $0.height) < (rank($1), -$1.width * $1.height)
        }.prefix(YapSpace.maxPlanes))
        self.objects = Array(objects.sorted { $0.width * $0.height * $0.depth > $1.width * $1.height * $1.depth }.prefix(YapSpace.maxObjects))
    }

    /// Between the walls, when nobody pointed the camera down.
    private static func floor(under planes: [YapSpacePlane]) -> YapSpacePlane? {
        let walls = planes.filter { $0.kind == .wall && $0.part == nil }
        guard !planes.contains(where: { $0.kind == .floor }), let first = walls.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        let turn = first.place.rotation, corners = walls.flatMap(\.corners).map { turn.inverse.act($0) }
        let low = corners.reduce(corners[0], simd_min), high = corners.reduce(corners[0], simd_max)
        guard high.x - low.x > 0.5, high.z - low.z > 0.5 else { return nil }
        let middle = turn.act([(low.x + high.x) / 2, low.y, (low.z + high.z) / 2])
        return .init(.floor, .init(position: middle, rotation: turn * simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])), width: high.x - low.x, height: high.z - low.z)
    }

    /// What ARKit takes something flat for.
    public enum Sight: Sendable { case floor, wall, door, window, table, seat, ceiling, unknown }

    /// From flat things alone, on an iPhone that cannot measure furniture. A table or a seat is one down to the
    /// ground; what nobody could name is kept only where a table would be. Co-planar horizontal patches that belong
    /// to the same cluttered tabletop are merged before small-area filtering.
    ///
    /// - Parameter flats: y sticks out of each, as ARKit has it.
    public init(flats: [(sight: Sight, transform: simd_float4x4, size: SIMD2<Float>)]) {
        func isLevel(_ transform: simd_float4x4) -> Bool { abs(transform.columns.1.y) > 0.7 }
        let usable = flats.filter {
            $0.sight != .ceiling && $0.size.x.isFinite && $0.size.y.isFinite && $0.size.x > 0.05 && $0.size.y > 0.05
        }
        let levelFlats = usable.filter { isLevel($0.transform) }
        let floorFlats = levelFlats.filter { $0.sight == .floor }
        let ground = (floorFlats.isEmpty ? levelFlats : floorFlats).map(\.transform.columns.3.y).min() ?? 0
        var pieces: [Piece] = [], objects: [YapSpaceObject] = []

        // Separate vertical walls from horizontal planes; merge fragmented horizontal patches at tabletop height
        // before applying the > 0.1 m² area floor so cluttered tables broken into pieces survive.
        struct HorizontalPatch {
            var sight: Sight
            var minX: Float, maxX: Float, minZ: Float, maxZ: Float
            var y: Float
            var areaSum: Float
            var transform: simd_float4x4
            var size: SIMD2<Float>
            var merged: Bool
        }
        var tablePatches: [HorizontalPatch] = []

        for (sight, transform, size) in usable {
            func piece(_ kind: YapSpacePlane.Kind, _ part: YapSpacePlane.Part? = nil) -> Piece { .init(kind, transform, size: [size.x, 0, size.y], part: part) }
            guard isLevel(transform) else {
                guard size.x * size.y > 0.1 else { continue }
                pieces.append(piece(.wall, sight == .door ? .door : sight == .window ? .window : nil))
                continue
            }
            let height = transform.columns.3.y - ground
            switch sight {
            case .seat where height > 0.2:
                guard size.x * size.y > 0.1, let top = piece(.table).plane(inside: nil) else { continue }
                let kind: YapSpaceObject.Kind = max(size.x, size.y) < 0.9 ? .chair : .sofa
                objects.append(.init(
                    kind, .init(position: top.place.position - [0, height / 2, 0], rotation: top.place.rotation * simd_quatf(angle: .pi / 2, axis: [1, 0, 0])),
                    width: top.width, height: height, depth: top.height))
            case .floor:
                guard size.x * size.y > 0.1 else { continue }
                pieces.append(piece(.floor))
            case _ where height < 0.2:
                guard size.x * size.y > 0.1 else { continue }
                pieces.append(piece(.floor))
            case .table where height > 0.22, _ where height > 0.22 && height < 1.35:
                guard let top = piece(.table).plane(inside: nil) else { continue }
                let corners = top.corners
                let minX = corners.map(\.x).min() ?? top.place.position.x
                let maxX = corners.map(\.x).max() ?? top.place.position.x
                let minZ = corners.map(\.z).min() ?? top.place.position.z
                let maxZ = corners.map(\.z).max() ?? top.place.position.z
                tablePatches.append(HorizontalPatch(
                    sight: sight, minX: minX, maxX: maxX, minZ: minZ, maxZ: maxZ,
                    y: transform.columns.3.y, areaSum: size.x * size.y, transform: transform, size: size, merged: false))
            default: continue
            }
        }

        // Merge co-planar adjacent horizontal patches (within 6 cm vertical, 18 cm horizontal gap).
        var clusters: [HorizontalPatch] = []
        for patch in tablePatches {
            if let idx = clusters.firstIndex(where: { existing in
                abs(existing.y - patch.y) <= 0.06
                    && existing.sight == patch.sight
                    && patch.minX <= existing.maxX + 0.18 && patch.maxX >= existing.minX - 0.18
                    && patch.minZ <= existing.maxZ + 0.18 && patch.maxZ >= existing.minZ - 0.18
            }) {
                var c = clusters[idx]
                let totalArea = c.areaSum + patch.areaSum
                c.y = (c.y * c.areaSum + patch.y * patch.areaSum) / max(0.001, totalArea)
                c.areaSum = totalArea
                c.minX = min(c.minX, patch.minX)
                c.maxX = max(c.maxX, patch.maxX)
                c.minZ = min(c.minZ, patch.minZ)
                c.maxZ = max(c.maxZ, patch.maxZ)
                c.merged = true
                clusters[idx] = c
            } else {
                clusters.append(patch)
            }
        }

        for cluster in clusters {
            let width = cluster.merged ? (cluster.maxX - cluster.minX) : cluster.size.x
            let depth = cluster.merged ? (cluster.maxZ - cluster.minZ) : cluster.size.y
            guard width * depth > 0.1 else { continue }
            let transform: simd_float4x4
            if cluster.merged {
                var m = matrix_identity_float4x4
                m.columns.3 = SIMD4((cluster.minX + cluster.maxX) / 2, cluster.y, (cluster.minZ + cluster.maxZ) / 2, 1)
                transform = m
            } else {
                transform = cluster.transform
            }
            let piece = Piece(.table, transform, size: [width, 0, depth])
            let height = cluster.y - ground
            if cluster.sight == .table, let top = piece.plane(inside: nil) {
                objects.append(.init(
                    .table, .init(position: top.place.position - [0, height / 2, 0], rotation: top.place.rotation * simd_quatf(angle: .pi / 2, axis: [1, 0, 0])),
                    width: top.width, height: height, depth: top.height))
            } else {
                pieces.append(piece)
            }
        }

        self.init(pieces, objects: objects)
    }

    public var isEmpty: Bool { planes.isEmpty && objects.isEmpty }

    public var wallCount: Int { planes.filter { $0.kind == .wall && $0.part == nil }.count }

    /// How many tables, desks, or counter-height surfaces have been captured.
    public var tableCount: Int {
        planes.filter { $0.kind == .table }.count
            + objects.filter { $0.kind == .table || ($0.kind == .storage && $0.height <= 1.35) }.count
    }

    /// "4 walls · 3 furniture", or what there is instead.
    public var summary: String {
        func count(_ kind: YapSpacePlane.Kind) -> Int { planes.filter { $0.kind == kind && $0.part == nil }.count }
        func words(_ count: Int, _ one: String, _ many: String) -> String? { count == 0 ? nil : "\(count) \(count == 1 ? one : many)" }
        let parts = [
            words(count(.wall), "wall", "walls"), words(count(.table), "table", "tables"), words(objects.count, "furniture", "furniture"),
            objects.isEmpty ? words(count(.floor), "floor", "floors") : nil
        ].compactMap { $0 }
        return parts.isEmpty ? "Nothing yet" : parts.joined(separator: " · ")
    }
}

// MARK: - Hybrid LiDAR Depth Tabletop Extraction & RoomPlan Fusion

/// Recovers cluttered tables, desks, coffee tables, and counters that RoomPlan misses or prunes during
/// `.beautifyObjects`, using a compact 2.5 cm 2.5D LiDAR height grid in the same world coordinate frame.
public enum YapSpaceTableFusion {
    /// Accumulates world-space 3D depth samples into a bounded 2.5 cm XZ grid during a room walk.
    public struct Accumulator: Sendable {
        public static let cellSize: Float = 0.025
        /// Supports up to ~125 m² of scanned room footprint without dropping mid-walk samples.
        public static let maxCells = 200_000

        private struct CellKey: Hashable, Sendable {
            let x: Int32
            let z: Int32
        }

        private struct CellBins: Sendable {
            /// Height in centimetres (quantized to 1 cm) -> sample count (saturated at 255).
            var bins: [Int16: UInt8] = [:]
            var minYCm: Int16 = .max
            var maxYCm: Int16 = .min
            var total: UInt16 = 0

            mutating func add(_ yCm: Int16) {
                guard bins.count < 24 || bins[yCm] != nil else { return }
                let cur = bins[yCm] ?? 0
                if cur < UInt8.max { bins[yCm] = cur + 1 }
                if yCm < minYCm { minYCm = yCm }
                if yCm > maxYCm { maxYCm = yCm }
                if total < UInt16.max { total += 1 }
            }
        }

        private var cells: [CellKey: CellBins] = [:]
        public private(set) var sampleCount = 0
        public var cellCount: Int { cells.count }

        public init() {}

        public var isEmpty: Bool { cells.isEmpty }

        /// Unprojects a LiDAR / metric depth buffer into ARKit world coordinates (`+X` right, `+Y` up, `-Z` forward)
        /// and ingests valid samples directly into the 2.5D grid. Shared between the live iOS scanner and offline replay tests.
        public mutating func ingestDepth(
            width: Int,
            height: Int,
            depthRowStride: Int,
            depth: UnsafePointer<Float32>,
            confidenceRowStride: Int = 0,
            confidence: UnsafePointer<UInt8>? = nil,
            fx: Float,
            fy: Float,
            cx: Float,
            cy: Float,
            cameraToWorld: simd_float4x4,
            step: Int = 4,
            offset: Int = 2,
            minConfidence: UInt8 = 1
        ) {
            guard width > 4, height > 4, fx > 1, fy > 1, step >= 1 else { return }
            let start = max(0, min(offset, height - 1))
            let endY = max(start, height - 2)
            let endX = max(start, width - 2)
            var points: [SIMD3<Float>] = []
            points.reserveCapacity(((endY - start) / step + 1) * ((endX - start) / step + 1))

            for y in stride(from: start, to: endY, by: step) {
                let dRow = y * depthRowStride
                let cRow = y * confidenceRowStride
                for x in stride(from: start, to: endX, by: step) {
                    if let confidence, confidence[cRow + x] < minConfidence { continue }
                    let z = depth[dRow + x]
                    guard z.isFinite, z >= 0.30, z <= 4.20 else { continue }
                    let camX = (Float(x) - cx) * z / fx
                    let camY = -((Float(y) - cy) * z / fy)
                    let world4 = cameraToWorld * SIMD4<Float>(camX, camY, -z, 1)
                    points.append(SIMD3<Float>(world4.x, world4.y, world4.z))
                }
            }
            if !points.isEmpty { ingest(points) }
        }

        public mutating func ingest(_ points: [SIMD3<Float>]) {
            let inv = 1.0 / Self.cellSize
            for p in points {
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite,
                      abs(p.x) < YapSpaceTransform.reach, abs(p.y) < YapSpaceTransform.reach, abs(p.z) < YapSpaceTransform.reach else { continue }
                let key = CellKey(x: Int32(floor(p.x * inv)), z: Int32(floor(p.z * inv)))
                if cells[key] == nil, cells.count >= Self.maxCells { continue }
                let yCm = Int16(clamping: Int((p.y * 100.0).rounded()))
                cells[key, default: CellBins()].add(yCm)
                sampleCount += 1
            }
        }

        /// Detects horizontal tabletop plateaus between 22 cm and 135 cm above the local floor,
        /// resilient to clutter (laptops, monitors, cups, papers) sitting on top of desks and tables.
        public func extractTables(floors: [YapSpacePlane], walls: [YapSpacePlane]) -> [YapSpaceObject] {
            guard cells.count >= 40 else { return [] }
            let defaultFloorY = Self.estimateFloorY(floors: floors, cells: cells)

            // 1. Identify horizontal surface height per cell in the tabletop band.
            var surfaceY: [CellKey: Float] = [:]
            surfaceY.reserveCapacity(cells.count / 3)

            for (key, bins) in cells where bins.total >= 2 {
                let wx = (Float(key.x) + 0.5) * Self.cellSize
                let wz = (Float(key.z) + 0.5) * Self.cellSize
                let localFloor = Self.localFloorY(atX: wx, z: wz, floors: floors, fallback: defaultFloorY)
                let minTableCm = Int16(clamping: Int(((localFloor + 0.22) * 100).rounded()))
                let maxTableCm = Int16(clamping: Int(((localFloor + 1.35) * 100).rounded()))

                // Reject vertical wall columns (points spanning > 65 cm continuously with many height bins).
                let wallSpanCm = Int(bins.maxYCm) - Int(bins.minYCm)
                if wallSpanCm > 65, bins.bins.count >= 12 { continue }

                // Reject cells lying directly on a known vertical wall plane (within 6 cm).
                if Self.isOnWall(x: wx, z: wz, walls: walls) { continue }

                // Collect height samples in the tabletop band; pick the densest 6 cm plateau so
                // laptops/monitors/cups on top don't shift height up.
                var bandSamples: [(y: Int16, w: Int)] = []
                var bandWeight = 0
                for (yCm, count) in bins.bins where yCm >= minTableCm && yCm <= maxTableCm {
                    bandSamples.append((yCm, Int(count)))
                    bandWeight += Int(count)
                }
                guard bandWeight >= 2 else { continue }
                bandSamples.sort { $0.y < $1.y }

                var bestWindowWeight = 0
                var bestWindowY: Int16 = bandSamples[0].y
                for i in 0..<bandSamples.count {
                    let base = bandSamples[i].y
                    var w = 0
                    var sumYW = 0
                    for j in i..<bandSamples.count where bandSamples[j].y <= base + 6 {
                        w += bandSamples[j].w
                        sumYW += Int(bandSamples[j].y) * bandSamples[j].w
                    }
                    // Prefer the lower plateau when clutter sits above a flat surface with similar density.
                    if w > bestWindowWeight || (w == bestWindowWeight && base < bestWindowY) {
                        bestWindowWeight = w
                        bestWindowY = Int16(clamping: sumYW / max(1, w))
                    }
                }
                // Check that this isn't a vertical surface slice passing through the tabletop band.
                guard Double(bestWindowWeight) / Double(bandWeight) >= 0.45 else { continue }
                surfaceY[key] = Float(bestWindowY) / 100.0
            }

            guard surfaceY.count >= 60 else { return [] }

            // 2. Clutter-bridging morphological close (fill 1-cell gaps surrounded by >= 4 co-planar neighbors)
            // so laptops/monitors/papers sitting on a desk don't split the tabletop into fragments.
            var filled = surfaceY
            var candidates = Set<CellKey>()
            for key in surfaceY.keys {
                for dx: Int32 in -1...1 {
                    for dz: Int32 in -1...1 where dx != 0 || dz != 0 {
                        let nb = CellKey(x: key.x + dx, z: key.z + dz)
                        if surfaceY[nb] == nil { candidates.insert(nb) }
                    }
                }
            }
            for gap in candidates {
                var neighborHeights: [Float] = []
                for dx: Int32 in -1...1 {
                    for dz: Int32 in -1...1 where dx != 0 || dz != 0 {
                        if let h = surfaceY[CellKey(x: gap.x + dx, z: gap.z + dz)] {
                            neighborHeights.append(h)
                        }
                    }
                }
                guard neighborHeights.count >= 4 else { continue }
                neighborHeights.sort()
                let median = neighborHeights[neighborHeights.count / 2]
                let consistent = neighborHeights.filter { abs($0 - median) <= 0.045 }
                if consistent.count >= 4 { filled[gap] = median }
            }

            // 3. Connected-component flood fill across height-consistent horizontal plateaus.
            // Deterministic key order + both local step (<= 4.5 cm) and component-mean (<= 8 cm) caps
            // prevent a desk at ~0.75 m from chaining down through tucked-in chair seats (~0.45 m)
            // without splitting a single desk based on random hash iteration order.
            var visited = Set<CellKey>()
            visited.reserveCapacity(filled.count)
            var foundTables: [YapSpaceObject] = []
            let orderedKeys = filled.keys.sorted { $0.x != $1.x ? $0.x < $1.x : $0.z < $1.z }

            for startKey in orderedKeys where !visited.contains(startKey) {
                guard let startY = filled[startKey] else { continue }
                var queue: [(CellKey, Float)] = [(startKey, startY)]
                var head = 0
                visited.insert(startKey)
                var component: [(x: Float, z: Float, y: Float)] = []
                var sumY: Float = startY
                var countY: Int = 1

                while head < queue.count {
                    let (cur, curY) = queue[head]
                    head += 1
                    component.append(((Float(cur.x) + 0.5) * Self.cellSize, (Float(cur.z) + 0.5) * Self.cellSize, curY))
                    let meanY = sumY / Float(countY)

                    for dx: Int32 in -2...2 {
                        for dz: Int32 in -2...2 where dx != 0 || dz != 0 {
                            let nb = CellKey(x: cur.x + dx, z: cur.z + dz)
                            guard !visited.contains(nb), let nbY = filled[nb],
                                  abs(nbY - curY) <= 0.045, abs(nbY - meanY) <= 0.08 else { continue }
                            visited.insert(nb)
                            sumY += nbY
                            countY += 1
                            queue.append((nb, nbY))
                        }
                    }
                }

                // Minimum footprint area: 0.16 m² (~256 cells at 2.5 cm).
                let cellArea = Self.cellSize * Self.cellSize
                let area = Float(component.count) * cellArea
                guard area >= 0.16 else { continue }

                if let table = Self.fitTable(component, cellArea: cellArea, floors: floors, defaultFloorY: defaultFloorY) {
                    foundTables.append(table)
                }
            }

            return foundTables.sorted { $0.width * $0.depth > $1.width * $1.depth }
        }

        private static func fitTable(
            _ component: [(x: Float, z: Float, y: Float)], cellArea: Float, floors: [YapSpacePlane], defaultFloorY: Float
        ) -> YapSpaceObject? {
            // Find the dominant 5 cm height plateau inside the component and trim fringe cells
            // (e.g. tucked-in chair backs or armrests slightly lower/higher than the tabletop).
            var heightHist: [Int: Int] = [:]
            for pt in component {
                let cm = Int((pt.y * 100.0).rounded())
                heightHist[cm, default: 0] += 1
            }
            let sortedCm = heightHist.keys.sorted()
            var bestBandCount = 0
            var bestBandSum = 0
            for i in 0..<sortedCm.count {
                let base = sortedCm[i]
                var c = 0, s = 0
                for j in i..<sortedCm.count where sortedCm[j] <= base + 5 {
                    let w = heightHist[sortedCm[j]] ?? 0
                    c += w
                    s += sortedCm[j] * w
                }
                if c > bestBandCount {
                    bestBandCount = c
                    bestBandSum = s
                }
            }
            let modalY = Float(bestBandSum) / Float(max(1, bestBandCount)) / 100.0
            let trimmed = component.filter { abs($0.y - modalY) <= 0.065 }
            let pts = trimmed.count >= 220 ? trimmed : component
            let coreArea = Float(pts.count) * cellArea
            guard coreArea >= 0.16 else { return nil }

            // Compute 2D convex hull of the plateau points and run rotating-calipers minimum-area
            // bounding rectangle so straight tabletop edges lock the yaw instead of PCA skewing on chairs.
            let hull = convexHull2D(pts.map { SIMD2<Float>($0.x, $0.z) })
            let candidateAngles: [Float]
            if hull.count >= 3 {
                var angles: [Float] = []
                angles.reserveCapacity(hull.count)
                for i in 0..<hull.count {
                    let a = hull[i], b = hull[(i + 1) % hull.count]
                    let e = b - a
                    if simd_length_squared(e) > 1e-6 {
                        angles.append(atan2(e.y, e.x))
                    }
                }
                candidateAngles = angles.isEmpty ? [0] : angles
            } else {
                candidateAngles = [0]
            }

            let n = Float(pts.count)
            let meanX = pts.reduce(0) { $0 + $1.x } / n
            let meanZ = pts.reduce(0) { $0 + $1.z } / n

            var bestArea = Float.greatestFiniteMagnitude
            var bestAngle: Float = 0
            var bestMinU: Float = 0, bestMaxU: Float = 0
            var bestMinV: Float = 0, bestMaxV: Float = 0

            // Coarse hull-edge check on hull vertices first (O(H^2)), then refine top angles on trimmed points.
            var scoredAngles: [(angle: Float, hullArea: Float)] = []
            scoredAngles.reserveCapacity(candidateAngles.count)
            for angle in candidateAngles {
                let ca = cos(angle), sa = sin(angle)
                var loU = Float.greatestFiniteMagnitude, hiU = -Float.greatestFiniteMagnitude
                var loV = Float.greatestFiniteMagnitude, hiV = -Float.greatestFiniteMagnitude
                for p in hull {
                    let dx = p.x - meanX, dz = p.y - meanZ
                    let u = dx * ca + dz * sa
                    let v = -dx * sa + dz * ca
                    if u < loU { loU = u }; if u > hiU { hiU = u }
                    if v < loV { loV = v }; if v > hiV { hiV = v }
                }
                scoredAngles.append((angle, (hiU - loU) * (hiV - loV)))
            }
            scoredAngles.sort { $0.hullArea < $1.hullArea }

            let topAngles = scoredAngles.prefix(12).map(\.angle)
            var uVals: [Float] = [], vVals: [Float] = []
            uVals.reserveCapacity(pts.count)
            vVals.reserveCapacity(pts.count)

            for angle in topAngles {
                let ca = cos(angle), sa = sin(angle)
                uVals.removeAll(keepingCapacity: true)
                vVals.removeAll(keepingCapacity: true)
                for pt in pts {
                    let dx = pt.x - meanX, dz = pt.z - meanZ
                    uVals.append(dx * ca + dz * sa)
                    vVals.append(-dx * sa + dz * ca)
                }
                uVals.sort()
                vVals.sort()
                // Trim 3% outlier fringes on each edge for crisp table dimensions free of chair protrusions.
                let loIdx = min(uVals.count - 1, max(0, Int(Float(uVals.count) * 0.03)))
                let hiIdx = min(uVals.count - 1, max(loIdx, Int(Float(uVals.count) * 0.97)))
                let minU = uVals[loIdx], maxU = uVals[hiIdx]
                let minV = vVals[loIdx], maxV = vVals[hiIdx]
                let area = (maxU - minU + Self.cellSize) * (maxV - minV + Self.cellSize)
                if area < bestArea {
                    bestArea = area
                    bestAngle = angle
                    bestMinU = minU; bestMaxU = maxU
                    bestMinV = minV; bestMaxV = maxV
                }
            }

            var width = bestMaxU - bestMinU + Self.cellSize
            var depth = bestMaxV - bestMinV + Self.cellSize
            var angle = bestAngle
            var minU = bestMinU, maxU = bestMaxU, minV = bestMinV, maxV = bestMaxV
            // Canonicalize so width >= depth (major edge along local +X).
            if depth > width {
                swap(&width, &depth)
                angle += .pi / 2
                let oldMinU = minU, oldMaxU = maxU
                minU = minV; maxU = maxV
                minV = -oldMaxU; maxV = -oldMinU
            }

            guard min(width, depth) >= 0.28, max(width, depth) >= 0.40, max(width, depth) <= 6.0 else { return nil }

            // Fill ratio check rejects sparse noise arcs while allowing cluttered or L-shaped desks.
            let bboxArea = max(0.01, width * depth)
            let fill = coreArea / bboxArea
            guard fill >= 0.35 else { return nil }

            let axisU = SIMD2<Float>(cos(angle), sin(angle))
            let axisV = SIMD2<Float>(-sin(angle), cos(angle))
            let midU = (minU + maxU) / 2, midV = (minV + maxV) / 2
            let centerX = meanX + midU * axisU.x + midV * axisV.x
            let centerZ = meanZ + midU * axisU.y + midV * axisV.y

            // 35th percentile height tracks the flat tabletop even when laptops/items sit on top.
            let yVals = pts.map(\.y).sorted()
            let topY = yVals[min(yVals.count - 1, Int(Float(yVals.count) * 0.35))]
            let floorY = localFloorY(atX: centerX, z: centerZ, floors: floors, fallback: defaultFloorY)
            let height = topY - floorY
            guard height >= 0.22, height <= 1.35 else { return nil }

            // Reject bare raised floor slabs / split-level platforms that sit 22–55 cm above a lower floor
            // when only the lower floor plane was detected (huge low flat footprint).
            if height <= 0.55, (bboxArea >= 4.2 || (min(width, depth) >= 2.0 && coreArea >= 3.2)) {
                return nil
            }

            // Construct right-handed rotation with local +X along axisU, +Y up, +Z along -axisV.
            let xAxis = SIMD3<Float>(axisU.x, 0, axisU.y)
            let yAxis = SIMD3<Float>(0, 1, 0)
            let zAxis = simd_normalize(simd_cross(xAxis, yAxis))
            let rotation = simd_quatf(simd_float3x3(xAxis, yAxis, zAxis))
            return YapSpaceObject(
                .table,
                YapSpaceTransform(position: [centerX, floorY + height / 2, centerZ], rotation: rotation),
                width: width, height: height, depth: depth)
        }

        /// Andrew's monotone chain 2D convex hull in O(N log N).
        private static func convexHull2D(_ points: [SIMD2<Float>]) -> [SIMD2<Float>] {
            guard points.count >= 3 else { return points }
            let sorted = points.sorted { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
            func cross(_ o: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
                (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
            }
            var lower: [SIMD2<Float>] = []
            for p in sorted {
                while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                    lower.removeLast()
                }
                lower.append(p)
            }
            var upper: [SIMD2<Float>] = []
            for p in sorted.reversed() {
                while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                    upper.removeLast()
                }
                upper.append(p)
            }
            lower.removeLast()
            upper.removeLast()
            return lower + upper
        }

        private static func estimateFloorY(floors: [YapSpacePlane], cells: [CellKey: CellBins]) -> Float {
            if let lowest = floors.filter({ $0.kind == .floor }).map(\.place.position.y).min() { return lowest }
            let lows = cells.values.map { Float($0.minYCm) / 100.0 }.sorted()
            guard !lows.isEmpty else { return 0 }
            return lows[min(lows.count - 1, lows.count / 10)]
        }

        /// Supports split-level rooms by matching the nearest floor plane containing (x, z), falling back to defaultFloorY.
        private static func localFloorY(atX x: Float, z: Float, floors: [YapSpacePlane], fallback: Float) -> Float {
            let floorPlanes = floors.filter { $0.kind == .floor }
            guard !floorPlanes.isEmpty else { return fallback }
            var bestY = fallback
            var bestDist = Float.greatestFiniteMagnitude
            for floor in floorPlanes {
                let local = floor.place.rotation.inverse.act([x - floor.place.position.x, 0, z - floor.place.position.z])
                let halfW = floor.width / 2 + 0.35, halfH = floor.height / 2 + 0.35
                if abs(local.x) <= halfW, abs(local.y) <= halfH {
                    let dist = hypot(local.x, local.y)
                    if dist < bestDist {
                        bestDist = dist
                        bestY = floor.place.position.y
                    }
                }
            }
            return bestY
        }

        private static func isOnWall(x: Float, z: Float, walls: [YapSpacePlane]) -> Bool {
            for wall in walls where wall.kind == .wall && wall.part == nil {
                let delta = SIMD3<Float>(x - wall.place.position.x, 0, z - wall.place.position.z)
                let normalDist = abs(simd_dot(delta, wall.normal))
                guard normalDist < 0.06 else { continue }
                let local = wall.place.rotation.inverse.act(delta)
                if abs(local.x) <= wall.width / 2 + 0.05 { return true }
            }
            return false
        }
    }

    /// Merges RoomPlan's beautified scan with objects pruned by `.beautifyObjects` (from `raw`/`live`)
    /// plus tabletops recovered from LiDAR depth and ARKit horizontal planes.
    public static func fuse(
        beautified: YapSpaceScan,
        raw: YapSpaceScan? = nil,
        live: YapSpaceScan? = nil,
        depthTables: [YapSpaceObject] = [],
        flatTables: [YapSpaceObject] = []
    ) -> YapSpaceScan {
        let basePlanes: [YapSpacePlane]
        if !beautified.planes.isEmpty {
            basePlanes = beautified.planes
        } else if let raw, !raw.planes.isEmpty {
            basePlanes = raw.planes
        } else {
            basePlanes = live?.planes ?? []
        }

        var merged = beautified.objects

        // Step 1: Rescue .table and counter-height .storage pruned by RoomBuilder([.beautifyObjects]).
        let rescued = (raw?.objects ?? []) + (live?.objects ?? [])
        for candidate in rescued where candidate.kind == .table || (candidate.kind == .storage && candidate.height <= 1.35) {
            if !overlapsBlockingObject(candidate, in: merged, threshold: 0.28, verticalTolerance: 0.22) {
                merged.append(candidate)
            }
        }

        // Step 2: Add ARKit horizontal table planes and LiDAR depth plateaus that don't duplicate existing furniture.
        // Tucked-in chairs never block a full-size desk/table, while sofas/beds always block phantom seat/mattress tables.
        for candidate in flatTables + depthTables {
            if !overlapsBlockingObject(candidate, in: merged, threshold: 0.30, verticalTolerance: 0.25) {
                merged.append(candidate)
            }
        }

        let sorted = Array(merged.sorted { $0.width * $0.height * $0.depth > $1.width * $1.height * $1.depth }.prefix(YapSpace.maxObjects))
        return YapSpaceScan(planes: basePlanes, objects: sorted)
    }

    /// Furniture whose horizontal interior (seats, mattresses, basins, steps) must never be promoted into a separate table,
    /// even when the object's full bounding-box top (e.g. a sofa backrest at 0.85 m) sits well above the seat cushion (0.45 m).
    private static func isSeatingOrFixtureFootprint(_ kind: YapSpaceObject.Kind) -> Bool {
        switch kind {
        case .sofa, .bed, .bathtub, .stairs, .toilet, .washerDryer, .refrigerator, .stove, .oven, .dishwasher:
            return true
        default:
            return false
        }
    }

    private static func overlapsBlockingObject(
        _ candidate: YapSpaceObject, in existing: [YapSpaceObject], threshold: Float, verticalTolerance: Float
    ) -> Bool {
        let candRect = xzBounds(of: candidate)
        let candTop = candidate.place.position.y + candidate.height / 2
        let candArea = max(0.01, (candRect.maxX - candRect.minX) * (candRect.maxZ - candRect.minZ))

        for other in existing {
            let otherTop = other.place.position.y + other.height / 2
            let otherRect = xzBounds(of: other)
            let interW = max(0, min(candRect.maxX, otherRect.maxX) - max(candRect.minX, otherRect.minX))
            let interZ = max(0, min(candRect.maxZ, otherRect.maxZ) - max(candRect.minZ, otherRect.minZ))
            let interArea = interW * interZ
            guard interArea > 0 else { continue }
            let otherArea = max(0.01, (otherRect.maxX - otherRect.minX) * (otherRect.maxZ - otherRect.minZ))
            let iou = interArea / max(0.01, candArea + otherArea - interArea)
            let candCovered = interArea / candArea
            let minContainment = interArea / min(candArea, otherArea)

            if other.kind == .chair {
                // Tucked-in chairs never suppress a real desk/table, but DO suppress an isolated chair-seat blob.
                if candArea < 0.45, candidate.height < 0.62, (iou >= 0.30 || candCovered >= 0.55) {
                    return true
                }
                continue
            }

            if isSeatingOrFixtureFootprint(other.kind) {
                // Block any horizontal plateau inside a sofa/bed/fixture footprint at or below its top (+12 cm slack).
                if candTop <= otherTop + 0.12, (iou >= 0.22 || candCovered >= 0.45) {
                    return true
                }
                continue
            }

            guard abs(candTop - otherTop) <= verticalTolerance else { continue }
            if iou >= threshold || minContainment >= 0.55 { return true }
        }
        return false
    }

    private static func xzBounds(of object: YapSpaceObject) -> (minX: Float, maxX: Float, minZ: Float, maxZ: Float) {
        let corners = object.corners
        let xs = corners.map(\.x), zs = corners.map(\.z)
        return (xs.min() ?? 0, xs.max() ?? 0, zs.min() ?? 0, zs.max() ?? 0)
    }
}

/// A room, and nothing about who is in it. What it looks like (photos, a splat) is not in here: that is shown in
/// a Dimension, to those who may look into it.
public struct YapSpace: Codable, Equatable, Identifiable, Sendable {
    static let maxPlanes = 64
    static let maxObjects = 128

    /// Made from the key that signed it: two that are not the same Space never have the same one.
    public let id: String
    public private(set) var name: String
    public private(set) var planes: [YapSpacePlane]
    /// The furniture, if a camera saw any.
    public private(set) var objects: [YapSpaceObject]
    /// What ARKit finds the room by, if somebody walked through it.
    public private(set) var map: YapSpaceAsset?
    public let createdAt: Date
    public private(set) var revision: Int

    static func id(of key: Data) -> String { YapSpaces.hex(YapSpaces.hash("space-id", key).prefix(16)) }

    init(
        id: String, name: String, planes: [YapSpacePlane], objects: [YapSpaceObject] = [], map: YapSpaceAsset? = nil, createdAt: Date, revision: Int = 1
    ) throws {
        self.id = id
        self.name = YapperName.name(name)
        self.planes = planes
        self.objects = objects
        self.map = map
        self.createdAt = YapSpaces.whole(createdAt)
        self.revision = revision
        try check()
    }

    private enum CodingKeys: String, CodingKey { case id, name, planes, objects, map, createdAt, revision }

    /// Those made before there was furniture say nothing of it.
    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decode(String.self, forKey: .id)
        name = try box.decode(String.self, forKey: .name)
        planes = try box.decode([YapSpacePlane].self, forKey: .planes)
        objects = try box.decodeIfPresent([YapSpaceObject].self, forKey: .objects) ?? []
        map = try box.decodeIfPresent(YapSpaceAsset.self, forKey: .map)
        createdAt = try box.decode(Date.self, forKey: .createdAt)
        revision = try box.decode(Int.self, forKey: .revision)
    }

    /// A room without furniture is written as it always was, byte for byte: these bytes are what is signed.
    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(id, forKey: .id)
        try box.encode(name, forKey: .name)
        try box.encode(planes, forKey: .planes)
        if !objects.isEmpty { try box.encode(objects, forKey: .objects) }
        try box.encodeIfPresent(map, forKey: .map)
        try box.encode(createdAt, forKey: .createdAt)
        try box.encode(revision, forKey: .revision)
    }

    func check() throws {
        guard !name.isEmpty, name == YapperName.name(name), planes.count <= Self.maxPlanes, objects.count <= Self.maxObjects,
              (1...1_000_000).contains(revision), map.map({ $0.isValid && $0.format == .map }) ?? true else { throw YapSpaces.Failure.malformed }
    }

    /// Everything a pin can be put on: the flat parts of the room, the tables, and counter/desk-height storage.
    public var surfaces: [YapSpacePlane] {
        planes + objects.filter { $0.kind == .table || ($0.kind == .storage && $0.height <= 1.35) }
            .map(\.top).sorted { $0.width * $0.height > $1.width * $1.height }
    }

    /// - Parameter map: another one, `.some(nil)` for none any more, or nil for the one there is.
    func changed(name: String? = nil, planes: [YapSpacePlane]? = nil, objects: [YapSpaceObject]? = nil, map: YapSpaceAsset?? = nil) throws -> YapSpace {
        try YapSpace(
            id: id, name: name ?? self.name, planes: planes ?? self.planes, objects: objects ?? self.objects, map: map ?? self.map,
            createdAt: createdAt, revision: revision + 1)
    }
}

/// A Space as it goes round. Signed with a key that was made for it and for nothing else, so that nobody along the
/// way changes it, and nobody learns from it whose it is.
public struct YapSpaceRecord: Codable, Equatable, Sendable {
    let key: Data
    let body: Data
    let signature: Data

    init(_ space: YapSpace, signedBy key: Curve25519.Signing.PrivateKey) throws {
        self.key = key.publicKey.rawRepresentation
        body = try YapSpaces.encode(space)
        signature = try key.signature(for: YapSpaces.label("space") + body)
        guard try read() == space else { throw YapSpaces.Failure.malformed }
    }

    public func read() throws -> YapSpace {
        guard body.count <= 64 * 1_024, let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              signer.isValidSignature(signature, for: YapSpaces.label("space") + body) else { throw YapSpaces.Failure.notAuthentic }
        let space = try YapSpaces.decode(YapSpace.self, body)
        guard space.id == YapSpace.id(of: key) else { throw YapSpaces.Failure.notAuthentic }
        try space.check()
        return space
    }

    var digest: Data { YapSpaces.hash("space-record", key, body) }
}

/// Says that a device passes a Space on, for now. Anybody may: the Space is the community's. The key is made anew
/// for each Space on each device, so a lease can be told from another and says nothing of whose device it is.
public struct YapSpaceLease: Codable, Equatable, Sendable {
    public static let lifetime: TimeInterval = 30 * 60
    static let maxSkew: TimeInterval = 5 * 60

    let carrier: Data
    let record: Data
    let from: Date
    public let until: Date
    let signature: Data

    private static func message(_ carrier: Data, _ record: Data, _ from: Date, _ until: Date) -> Data {
        var writer = Data()
        for date in [from, until] {
            withUnsafeBytes(of: YapSpaces.milliseconds(date).bigEndian) { writer.append(contentsOf: $0) }
        }
        return YapSpaces.label("lease") + carrier + record + writer
    }

    init(for record: YapSpaceRecord, signedBy key: Curve25519.Signing.PrivateKey, now: Date) throws {
        from = YapSpaces.whole(now)
        until = from.addingTimeInterval(Self.lifetime)
        carrier = key.publicKey.rawRepresentation
        self.record = record.digest
        signature = try key.signature(for: Self.message(carrier, self.record, from, until))
    }

    /// Whether somebody passes on exactly this Space, now.
    public func isGood(for record: YapSpaceRecord, now: Date) -> Bool {
        let lasts = until.timeIntervalSince(from)
        guard self.record == record.digest, lasts > 0, lasts <= Self.lifetime + 1, now < until, now > from.addingTimeInterval(-Self.maxSkew),
              let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: carrier) else { return false }
        return signer.isValidSignature(signature, for: Self.message(carrier, self.record, from, until))
    }
}
