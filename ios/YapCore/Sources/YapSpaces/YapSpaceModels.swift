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
        let length = rotation.length
        self.rotation = length.isFinite && length > 0.000_1 ? rotation.normalized : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        self.scale = scale.isFinite ? min(max(scale, Self.scales.lowerBound), Self.scales.upperBound) : 1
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
        case jpeg, png, mp4, mov, usdz, reality, splat, map, aac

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
            case .aac: return begins([0xFF, 0xF1])
            case .reality, .map: return !data.isEmpty
            }
        }

        public var maxBytes: Int {
            switch self {
            case .jpeg, .png, .aac: return 12 * 1_024 * 1_024
            case .map: return 40 * 1_024 * 1_024
            case .mp4, .mov, .usdz, .reality: return 80 * 1_024 * 1_024
            case .splat: return 250 * 1_024 * 1_024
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
    public static func next(_ content: YapSpacePin.Content, on surface: YapSpaceSurface, in planes: [YapSpacePlane], beside count: Int) -> YapSpaceTransform {
        let size = content.size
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
            guard let wall = planes.first(where: { $0.kind == .wall }) else { break }
            return .init(position: on(wall, step * 0.75, 0.25 - row * 0.6), rotation: wall.place.rotation)
        case .table:
            guard let table = planes.first(where: { $0.kind == .table }) else { break }
            var place = on(table, step * 0.42, row * 0.22 - 0.05)
            // It stands there, leaning back a little.
            place.y += size.y / 2
            return .init(position: place, rotation: simd_quatf(angle: -0.12, axis: [1, 0, 0]))
        case .floating: break
        }
        return .init(position: [step * 0.6, 1.35 - row * 0.4, -0.7])
    }
}

// MARK: - The Space

/// A flat part of a room.
public struct YapSpacePlane: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case floor, wall, table }
    public let kind: Kind
    /// Its middle. It lies in x and y of its own, and z is what sticks out of it.
    public let place: YapSpaceTransform
    public let width: Float
    public let height: Float

    public init(_ kind: Kind, _ place: YapSpaceTransform, width: Float, height: Float) {
        self.kind = kind
        self.place = place
        self.width = width.isFinite ? min(max(width, 0.05), YapSpaceTransform.reach) : 1
        self.height = height.isFinite ? min(max(height, 0.05), YapSpaceTransform.reach) : 1
    }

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

/// A room, and nothing about who is in it. What it looks like (photos, a splat) is not in here: that is shown in
/// a Dimension, to those who may look into it.
public struct YapSpace: Codable, Equatable, Identifiable, Sendable {
    static let maxPlanes = 64

    /// Made from the key that signed it: two that are not the same Space never have the same one.
    public let id: String
    public private(set) var name: String
    public private(set) var planes: [YapSpacePlane]
    /// What ARKit finds the room by, if somebody walked through it.
    public private(set) var map: YapSpaceAsset?
    public let createdAt: Date
    public private(set) var revision: Int

    static func id(of key: Data) -> String { YapSpaces.hex(YapSpaces.hash("space-id", key).prefix(16)) }

    init(id: String, name: String, planes: [YapSpacePlane], map: YapSpaceAsset? = nil, createdAt: Date, revision: Int = 1) throws {
        self.id = id
        self.name = YapperName.name(name)
        self.planes = planes
        self.map = map
        self.createdAt = YapSpaces.whole(createdAt)
        self.revision = revision
        try check()
    }

    func check() throws {
        guard !name.isEmpty, name == YapperName.name(name), planes.count <= Self.maxPlanes, (1...1_000_000).contains(revision),
              map.map({ $0.isValid && $0.format == .map }) ?? true else { throw YapSpaces.Failure.malformed }
    }

    func changed(name: String? = nil, planes: [YapSpacePlane]? = nil, map: YapSpaceAsset? = nil) throws -> YapSpace {
        try YapSpace(
            id: id, name: name ?? self.name, planes: planes ?? self.planes, map: map ?? self.map, createdAt: createdAt, revision: revision + 1)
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
