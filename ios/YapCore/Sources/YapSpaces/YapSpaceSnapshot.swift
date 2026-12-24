import Foundation
import simd
#if canImport(YapCore)
import YapCore
#endif

/// What becomes of the pins of a Space in a snapshot for the Timeline.
public enum YapSpaceSnapshot {
    public enum Treatment: Equatable, Sendable {
        case picture
        /// Where something is, and not what.
        case outline
        case nothing
    }

    /// "Hide from snapshots" goes before everything else. Of what is view only there is an outline and no more,
    /// also when the one who takes the snapshot is its author: a snapshot goes on to other places.
    public static func treatment(of pin: YapSpacePin) -> Treatment {
        if pin.isRemoved || pin.hidesFromSnapshots { return .nothing }
        return pin.isViewOnly ? .outline : .picture
    }

    public static func plan(_ pins: [YapSpacePin]) -> [UUID: Treatment] {
        Dictionary(pins.map { ($0.id, treatment(of: $0)) }) { a, _ in a }
    }
}

/// Whether a room can be walked through in three dimensions here, or in photos.
public enum YapSpaceWalk: Equatable, Sendable {
    case splat(YapSpaceAsset)
    case photos([YapSpaceAsset])
    case plain

    /// - Parameter supportsSplats: iOS 27 or macOS 27, and built with an SDK that knows of them.
    public static func choose(_ look: YapSpaceLook?, supportsSplats: Bool) -> YapSpaceWalk {
        guard let look else { return .plain }
        if supportsSplats, let splat = look.splat { return .splat(splat) }
        return look.photos.isEmpty ? .plain : .photos(look.photos)
    }
}

/// A Gaussian splat, read from the `.ply` that trainers write. Colours of the first degree only: what is shown
/// from each side alike.
public struct YapSplatCloud: Equatable, Sendable {
    public static let maxPoints = 4_000_000
    public private(set) var positions: [SIMD3<Float>] = []
    /// The logarithm of the size, as it was trained.
    public private(set) var scales: [SIMD3<Float>] = []
    /// x, y, z, w.
    public private(set) var rotations: [SIMD4<Float>] = []
    /// Before the sigmoid.
    public private(set) var opacities: [Float] = []
    public private(set) var colors: [SIMD3<Float>] = []
    public var count: Int { positions.count }

    private static let sizes = [
        "char": 1, "uchar": 1, "int8": 1, "uint8": 1, "short": 2, "ushort": 2, "int16": 2, "uint16": 2, "int": 4, "uint": 4, "int32": 4,
        "uint32": 4, "float": 4, "float32": 4, "double": 8, "float64": 8
    ]

    public init(ply data: Data) throws {
        guard let end = data.prefix(64 * 1_024).range(of: Data("end_header\n".utf8)),
              let header = String(data: data[data.startIndex..<end.lowerBound], encoding: .ascii) else { throw YapSpaces.Failure.malformed }
        var count = 0, stride = 0, offsets: [String: Int] = [:], isVertex = false, isFirst = true, isBinary = false
        for line in header.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ").map(String.init)
            switch words.first {
            case "format": isBinary = words.dropFirst().first == "binary_little_endian"
            case "element":
                isVertex = words.count == 3 && words[1] == "vertex"
                // What comes before the points would have to be skipped, and nobody writes that.
                guard isVertex == isFirst else { throw YapSpaces.Failure.malformed }
                if isVertex { count = Int(words[2]) ?? 0 }
                isFirst = false
            case "property" where isVertex:
                guard words.count == 3, let size = Self.sizes[words[1]] else { throw YapSpaces.Failure.malformed }
                if words[1] == "float" || words[1] == "float32" { offsets[words[2]] = stride }
                stride += size
            default: break
            }
        }
        guard isBinary, (1...Self.maxPoints).contains(count), stride > 0, data.endIndex - end.upperBound >= count * stride
        else { throw YapSpaces.Failure.malformed }
        func offset(_ name: String) throws -> Int {
            guard let offset = offsets[name] else { throw YapSpaces.Failure.malformed }
            return offset
        }
        let place = try ["x", "y", "z"].map(offset), scale = try (0..<3).map { try offset("scale_\($0)") }
        let turn = try (0..<4).map { try offset("rot_\($0)") }, color = try (0..<3).map { try offset("f_dc_\($0)") }
        let opacity = try offset("opacity")
        positions.reserveCapacity(count)
        let start = end.upperBound - data.startIndex
        data.withUnsafeBytes { raw in
            for index in 0..<count {
                let base = start + index * stride
                func value(_ offset: Int) -> Float { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: base + offset, as: UInt32.self))) }
                func three(_ of: [Int]) -> SIMD3<Float> { SIMD3(value(of[0]), value(of[1]), value(of[2])) }
                let position = three(place), size = three(scale), alpha = value(opacity), tint = three(color)
                let spin = SIMD4(value(turn[1]), value(turn[2]), value(turn[3]), value(turn[0])), length = simd_length(spin)
                guard position.x.isFinite, position.y.isFinite, position.z.isFinite, size.x.isFinite, size.y.isFinite, size.z.isFinite,
                      alpha.isFinite, tint.x.isFinite, tint.y.isFinite, tint.z.isFinite, length.isFinite, length > 0 else { continue }
                positions.append(position)
                scales.append(size)
                rotations.append(spin / length)
                opacities.append(alpha)
                colors.append(tint)
            }
        }
        guard !positions.isEmpty else { throw YapSpaces.Failure.malformed }
    }
}
