import CoreGraphics
import Foundation
import ImageIO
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

    /// - Parameter supportsSplats: whether this device can draw a Gaussian splat (Metal GPU available).
    public static func choose(_ look: YapSpaceLook?, supportsSplats: Bool) -> YapSpaceWalk {
        guard let look else { return .plain }
        if supportsSplats, let splat = look.splat { return .splat(splat) }
        return look.photos.isEmpty ? .plain : .photos(look.photos)
    }
}

/// A Gaussian splat, read from or written to the binary `.ply` format that 3DGS trainers use.
/// Supports degree-0 (`f_dc_0..2`) and optional higher-order spherical harmonics (`f_rest_0..44`, degrees 1–3).
public struct YapSplatCloud: Equatable, Sendable {
    public static let maxPoints = 4_000_000
    public static let shC0: Float = 0.28209479177387814

    public private(set) var positions: [SIMD3<Float>] = []
    /// The logarithm of the size, as it was trained.
    public private(set) var scales: [SIMD3<Float>] = []
    /// x, y, z, w (unit quaternion).
    public private(set) var rotations: [SIMD4<Float>] = []
    /// Before the sigmoid.
    public private(set) var opacities: [Float] = []
    /// Degree-0 SH (`f_dc_0..2`).
    public private(set) var colors: [SIMD3<Float>] = []
    /// Spherical harmonic degree (0..3).
    public private(set) var shDegree: UInt8 = 0
    /// Interleaved higher-order SH coefficients `[r, g, b]` per coeff per splat (`count * shRestPerChannel * 3`).
    public private(set) var shRest: [Float] = []
    public var count: Int { positions.count }

    public var shRestPerChannel: Int {
        switch shDegree {
        case 1: return 3
        case 2: return 8
        case 3: return 15
        default: return 0
        }
    }

    private static let sizes = [
        "char": 1, "uchar": 1, "int8": 1, "uint8": 1, "short": 2, "ushort": 2, "int16": 2, "uint16": 2, "int": 4, "uint": 4, "int32": 4,
        "uint32": 4, "float": 4, "float32": 4, "double": 8, "float64": 8
    ]

    public init(
        positions: [SIMD3<Float>],
        scales: [SIMD3<Float>],
        rotations: [SIMD4<Float>],
        opacities: [Float],
        colors: [SIMD3<Float>],
        shDegree: UInt8 = 0,
        shRest: [Float] = []
    ) {
        self.positions = positions
        self.scales = scales
        self.rotations = rotations
        self.opacities = opacities
        self.colors = colors
        self.shDegree = shDegree
        self.shRest = shRest
    }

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

        var restCount = 0
        while offsets["f_rest_\(restCount)"] != nil { restCount += 1 }
        let parsedDegree: UInt8
        let restPerChan: Int
        switch restCount {
        case 9: (parsedDegree, restPerChan) = (1, 3)
        case 24: (parsedDegree, restPerChan) = (2, 8)
        case 45: (parsedDegree, restPerChan) = (3, 15)
        default: (parsedDegree, restPerChan) = (0, 0)
        }
        let restOffsets: [Int] = parsedDegree > 0 ? (0..<(restPerChan * 3)).compactMap { offsets["f_rest_\($0)"] } : []
        let hasRest = parsedDegree > 0 && restOffsets.count == restPerChan * 3

        positions.reserveCapacity(count)
        scales.reserveCapacity(count)
        rotations.reserveCapacity(count)
        opacities.reserveCapacity(count)
        colors.reserveCapacity(count)
        if hasRest {
            shDegree = parsedDegree
            shRest.reserveCapacity(count * restPerChan * 3)
        }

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
                if hasRest {
                    for k in 0..<restPerChan {
                        let r = value(restOffsets[k])
                        let g = value(restOffsets[restPerChan + k])
                        let b = value(restOffsets[2 * restPerChan + k])
                        shRest.append(r.isFinite ? r : 0)
                        shRest.append(g.isFinite ? g : 0)
                        shRest.append(b.isFinite ? b : 0)
                    }
                }
            }
        }
        guard !positions.isEmpty else { throw YapSpaces.Failure.malformed }
    }

    /// Encodes the splat cloud to standard binary little-endian `.ply` (interoperable with Brush, gsplat, SuperSplat).
    public func encodePLY() -> Data {
        let restPerChan = shRestPerChannel
        let hasRest = restPerChan > 0 && shRest.count == count * restPerChan * 3
        let floatsPerVertex = 14 + (hasRest ? restPerChan * 3 : 0)
        var header = "ply\nformat binary_little_endian 1.0\nelement vertex \(count)\n"
        header += "property float x\nproperty float y\nproperty float z\n"
        header += "property float f_dc_0\nproperty float f_dc_1\nproperty float f_dc_2\n"
        if hasRest {
            for k in 0..<(restPerChan * 3) { header += "property float f_rest_\(k)\n" }
        }
        header += "property float opacity\n"
        header += "property float scale_0\nproperty float scale_1\nproperty float scale_2\n"
        header += "property float rot_0\nproperty float rot_1\nproperty float rot_2\nproperty float rot_3\n"
        header += "end_header\n"

        var out = Data(capacity: header.utf8.count + count * floatsPerVertex * 4)
        out.append(contentsOf: header.utf8)

        let bodyBytes = count * floatsPerVertex * 4
        var body = Data(count: bodyBytes)
        body.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            @inline(__always)
            func put(_ v: Float) {
                var le = v.bitPattern.littleEndian
                memcpy(base.advanced(by: offset), &le, 4)
                offset += 4
            }
            for i in 0..<count {
                let p = positions[i], c = colors[i], s = scales[i], q = rotations[i]
                put(p.x); put(p.y); put(p.z)
                put(c.x); put(c.y); put(c.z)
                if hasRest {
                    let shBase = i * restPerChan * 3
                    for k in 0..<restPerChan { put(shRest[shBase + k * 3 + 0]) }
                    for k in 0..<restPerChan { put(shRest[shBase + k * 3 + 1]) }
                    for k in 0..<restPerChan { put(shRest[shBase + k * 3 + 2]) }
                }
                put(opacities[i])
                put(s.x); put(s.y); put(s.z)
                // PLY convention: rot_0 = w, rot_1 = x, rot_2 = y, rot_3 = z.
                put(q.w); put(q.x); put(q.y); put(q.z)
            }
        }
        out.append(body)
        return out
    }

    /// Detects uniform-scale SH0 LiDAR surfel clouds (such as Yap's real-time voxel builder or legacy scans)
    /// and computes per-splat 6-NN adaptive tangent radii while pruning isolated floaters.
    /// Externally trained 3DGS `.ply` clouds (varying scales or SH degree > 0) are returned untouched.
    public func refinedAdaptiveLiDARIfUniform() -> YapSplatCloud {
        guard shDegree == 0, count >= YapSplatBuilder.minVoxels else { return self }
        let probe = min(count, 64)
        var minSX = Float.greatestFiniteMagnitude, maxSX = -Float.greatestFiniteMagnitude
        var flatCount = 0
        for i in 0..<probe {
            let s = scales[i]
            if s.x < minSX { minSX = s.x }
            if s.x > maxSX { maxSX = s.x }
            if s.z < s.x - 0.5 { flatCount += 1 }
        }
        guard (maxSX - minSX) < 0.02, flatCount == probe else { return self }
        return refinedAdaptiveLiDAR()
    }

    /// Spatial-hash 6-NN per-splat scale refinement + isolated floater pruning.
    /// Keeps dense surfaces crisp while expanding sparse distant-wall surfels to bridge scanline gaps.
    public func refinedAdaptiveLiDAR() -> YapSplatCloud {
        let n = count
        guard n >= YapSplatBuilder.minVoxels else { return self }
        struct CellKey: Hashable { let x: Int32; let y: Int32; let z: Int32 }
        let cellSize: Float = 0.055
        let invCell: Float = 1.0 / cellSize
        let neighborLimitSq: Float = cellSize * cellSize

        var grid: [CellKey: [Int]] = [:]
        grid.reserveCapacity(n / 2)
        for i in 0..<n {
            let p = positions[i]
            let key = CellKey(
                x: Int32(floor(p.x * invCell)),
                y: Int32(floor(p.y * invCell)),
                z: Int32(floor(p.z * invCell))
            )
            grid[key, default: []].append(i)
        }

        var outPos: [SIMD3<Float>] = []
        var outScales: [SIMD3<Float>] = []
        var outRots: [SIMD4<Float>] = []
        var outOps: [Float] = []
        var outColors: [SIMD3<Float>] = []
        outPos.reserveCapacity(n); outScales.reserveCapacity(n); outRots.reserveCapacity(n)
        outOps.reserveCapacity(n); outColors.reserveCapacity(n)

        for i in 0..<n {
            let p = positions[i]
            let cx = Int32(floor(p.x * invCell))
            let cy = Int32(floor(p.y * invCell))
            let cz = Int32(floor(p.z * invCell))
            var k0: Float = 1e9, k1: Float = 1e9, k2: Float = 1e9
            var k3: Float = 1e9, k4: Float = 1e9, k5: Float = 1e9
            var neighborCount = 0
            for dx: Int32 in -1...1 {
                for dy: Int32 in -1...1 {
                    for dz: Int32 in -1...1 {
                        guard let bucket = grid[CellKey(x: cx + dx, y: cy + dy, z: cz + dz)] else { continue }
                        for j in bucket where j != i {
                            let d2 = simd_length_squared(positions[j] - p)
                            if d2 < 1e-7 { continue }
                            if d2 < neighborLimitSq { neighborCount += 1 }
                            if d2 < k5 {
                                if d2 < k0 { k5 = k4; k4 = k3; k3 = k2; k2 = k1; k1 = k0; k0 = d2 }
                                else if d2 < k1 { k5 = k4; k4 = k3; k3 = k2; k2 = k1; k1 = d2 }
                                else if d2 < k2 { k5 = k4; k4 = k3; k3 = k2; k2 = d2 }
                                else if d2 < k3 { k5 = k4; k4 = k3; k3 = d2 }
                                else if d2 < k4 { k5 = k4; k4 = d2 }
                                else { k5 = d2 }
                            }
                        }
                    }
                }
            }
            if neighborCount < 2 { continue }
            let spanDist: Float
            if k5 < 1e8 {
                spanDist = (sqrt(k3) + sqrt(k4) + sqrt(k5)) / 3.0
            } else if k3 < 1e8 {
                spanDist = sqrt(k3)
            } else if k1 < 1e8 {
                spanDist = sqrt(k1)
            } else {
                spanDist = sqrt(k0)
            }
            let sigmaT = min(max(spanDist * 0.72, 0.007), 0.052)
            let sigmaN = min(max(sigmaT * 0.20, 0.002), 0.009)
            let logT = log(sigmaT)
            outPos.append(p)
            outScales.append(SIMD3<Float>(logT, logT, log(sigmaN)))
            outRots.append(rotations[i])
            outOps.append(opacities[i])
            outColors.append(colors[i])
        }

        guard outPos.count >= YapSplatBuilder.minVoxels else { return self }
        return YapSplatCloud(
            positions: outPos,
            scales: outScales,
            rotations: outRots,
            opacities: outOps,
            colors: outColors,
            shDegree: shDegree,
            shRest: shRest
        )
    }
}

/// Fuses live LiDAR depth maps and full-resolution camera RGB frames from RoomPlan scanning into a clean,
/// surface-normal-oriented 3D Gaussian splat cloud in standard PLY Y-down coordinates.
public struct YapSplatBuilder: Sendable {
    public struct Sample: Sendable {
        public var position: SIMD3<Float>
        public var normal: SIMD3<Float>
        public var rgb: SIMD3<Float>
        public var weight: Float
        public var colorWeight: Float

        public init(position: SIMD3<Float>, normal: SIMD3<Float>, rgb: SIMD3<Float>, weight: Float, colorWeight: Float? = nil) {
            self.position = position
            self.normal = normal
            self.rgb = rgb
            self.weight = weight
            self.colorWeight = colorWeight ?? weight
        }
    }

    private struct VoxelKey: Hashable, Sendable {
        let x: Int32
        let y: Int32
        let z: Int32
    }

    private struct Voxel: Sendable {
        var sumPos: SIMD3<Float> = .zero
        var sumNormal: SIMD3<Float> = .zero
        var sumColor: SIMD3<Float> = .zero
        var weight: Float = 0
        var colorWeight: Float = 0
        var hits: UInt16 = 0
    }

    public static let defaultVoxelSize: Float = 0.014
    /// High ceiling with adaptive coarsening instead of silent dropping: covers full multi-room scans without missing walls.
    public static let maxVoxels = 550_000
    public static let minVoxels = 150

    public let maxVoxels: Int
    public private(set) var voxelSize: Float
    private var voxels: [VoxelKey: Voxel] = [:]
    public var count: Int { voxels.count }

    public init(voxelSize: Float = defaultVoxelSize, maxVoxels: Int = maxVoxels) {
        self.voxelSize = max(0.008, voxelSize)
        self.maxVoxels = max(Self.minVoxels, maxVoxels)
    }

    /// Extracts oriented RGB+depth surface samples from a single LiDAR depth map and YCbCr 420f camera image.
    /// Rejects depth discontinuities and grazing angles to prevent silhouette floaters, and supersamples RGB 2x2
    /// across smooth surfaces for crisp texture detail.
    public static func extractSamples(
        depthWidth: Int,
        depthHeight: Int,
        depthRowStride: Int,
        depth: UnsafePointer<Float32>,
        confidenceRowStride: Int = 0,
        confidence: UnsafePointer<UInt8>? = nil,
        imageWidth: Int,
        imageHeight: Int,
        lumaRowStride: Int,
        luma: UnsafePointer<UInt8>,
        chromaRowStride: Int,
        chroma: UnsafePointer<UInt8>,
        fx: Float,
        fy: Float,
        cx: Float,
        cy: Float,
        cameraToWorld: simd_float4x4,
        step: Int = 1,
        minConfidence: UInt8 = 1
    ) -> [Sample] {
        guard depthWidth > 4, depthHeight > 4, imageWidth > 4, imageHeight > 4,
              fx > 1, fy > 1, step >= 1 else { return [] }

        let camPos = SIMD3<Float>(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z)
        let rotMat = simd_float3x3(
            SIMD3<Float>(cameraToWorld.columns.0.x, cameraToWorld.columns.0.y, cameraToWorld.columns.0.z),
            SIMD3<Float>(cameraToWorld.columns.1.x, cameraToWorld.columns.1.y, cameraToWorld.columns.1.z),
            SIMD3<Float>(cameraToWorld.columns.2.x, cameraToWorld.columns.2.y, cameraToWorld.columns.2.z)
        )

        let invFx = 1.0 / fx
        let invFy = 1.0 / fy
        let imgScaleX = Float(imageWidth) / Float(depthWidth)
        let imgScaleY = Float(imageHeight) / Float(depthHeight)
        let maxImgX = imageWidth - 1
        let maxImgY = imageHeight - 1
        let maxChromaX = (imageWidth / 2) - 1
        let maxChromaY = (imageHeight / 2) - 1

        @inline(__always)
        func sampleRGB(depthX: Float, depthY: Float) -> SIMD3<Float> {
            let ix = min(max(Int((depthX * imgScaleX).rounded()), 0), maxImgX)
            let iy = min(max(Int((depthY * imgScaleY).rounded()), 0), maxImgY)
            let yVal = Float(luma[iy * lumaRowStride + ix]) * (1.0 / 255.0)
            let cxIdx = min(ix >> 1, maxChromaX)
            let cyIdx = min(iy >> 1, maxChromaY)
            let cOffset = cyIdx * chromaRowStride + cxIdx * 2
            let cb = Float(chroma[cOffset]) * (1.0 / 255.0) - 0.5
            let cr = Float(chroma[cOffset + 1]) * (1.0 / 255.0) - 0.5
            let r = min(max(yVal + 1.402 * cr, 0), 1)
            let g = min(max(yVal - 0.344136 * cb - 0.714136 * cr, 0), 1)
            let b = min(max(yVal + 1.772 * cb, 0), 1)
            return SIMD3<Float>(r, g, b)
        }

        @inline(__always)
        func unprojectCam(_ px: Float, _ py: Float, _ z: Float) -> SIMD3<Float> {
            SIMD3<Float>((px - cx) * z * invFx, -((py - cy) * z * invFy), -z)
        }

        var out: [Sample] = []
        let estCols = (depthWidth - 2) / step + 1
        let estRows = (depthHeight - 2) / step + 1
        out.reserveCapacity(estCols * estRows * 2)

        for y in stride(from: 1, to: depthHeight - 1, by: step) {
            let dRow = y * depthRowStride
            let dRowUp = (y - 1) * depthRowStride
            let dRowDn = (y + 1) * depthRowStride
            let cRow = y * confidenceRowStride
            for x in stride(from: 1, to: depthWidth - 1, by: step) {
                let confVal: UInt8 = confidence?[cRow + x] ?? 2
                if confidence != nil, confVal < minConfidence { continue }
                let z = depth[dRow + x]
                guard z.isFinite, z >= 0.25, z <= 5.00 else { continue }

                let zL = depth[dRow + x - 1]
                let zR = depth[dRow + x + 1]
                let zU = depth[dRowUp + x]
                let zD = depth[dRowDn + x]
                guard zL.isFinite, zR.isFinite, zU.isFinite, zD.isFinite else { continue }

                // Reject true depth discontinuities (silhouette steps via 2nd-derivative curvature & hard jumps)
                // while preserving flat walls viewed at oblique angles so walls never turn into black holes.
                let curvLimit = max(0.035, 0.020 * z)
                let jumpLimit = max(0.14, 0.075 * z)
                let lapX = abs(0.5 * (zL + zR) - z)
                let lapY = abs(0.5 * (zU + zD) - z)
                if lapX > curvLimit || lapY > curvLimit || abs(zR - z) > jumpLimit || abs(zL - z) > jumpLimit || abs(zU - z) > jumpLimit || abs(zD - z) > jumpLimit {
                    continue
                }

                let fxPos = Float(x), fyPos = Float(y)
                let pL = unprojectCam(fxPos - 1, fyPos, zL)
                let pR = unprojectCam(fxPos + 1, fyPos, zR)
                let pU = unprojectCam(fxPos, fyPos - 1, zU)
                let pD = unprojectCam(fxPos, fyPos + 1, zD)
                // Tangent +X (right) and +Y (up in ARKit camera space = pU - pD): cross gives outward +Z toward camera.
                let nCam = simd_cross(pR - pL, pU - pD)
                let nLen = simd_length(nCam)
                guard nLen > 1e-6 else { continue }
                var nWorld = rotMat * (nCam / nLen)
                let pCam = unprojectCam(fxPos, fyPos, z)
                let pWorld = camPos + rotMat * pCam
                let toCam = camPos - pWorld
                let toCamLen = simd_length(toCam)
                guard toCamLen > 1e-4 else { continue }
                let viewDir = toCam / toCamLen
                var cosIncidence = simd_dot(nWorld, viewDir)
                if cosIncidence < 0 {
                    nWorld = -nWorld
                    cosIncidence = -cosIncidence
                }
                // Drop extreme grazing angles where depth noise stretches across the wall.
                guard cosIncidence >= 0.18 else { continue }

                let confScale: Float = confVal >= 2 ? 1.0 : 0.45
                let baseWeight = (1.0 / max(0.25, z * z)) * max(0.25, cosIncidence) * confScale
                // Strongly prefer close, head-on views for crisp color without far/grazing washout.
                let viewQuality = cosIncidence / max(0.35, z)
                let q2 = viewQuality * viewQuality
                let colorWeight = q2 * q2 * confScale
                let smoothCurv = max(0.015, 0.010 * z)
                if lapX < smoothCurv && lapY < smoothCurv && z <= 4.0 {
                    // Smooth surface patch: 2x2 sub-pixel RGB supersampling anchored to local tangent plane.
                    let gradX = (zR - zL) * 0.5
                    let gradY = (zD - zU) * 0.5
                    let subOffsets: [(Float, Float)] = [(-0.26, -0.26), (0.26, -0.26), (-0.26, 0.26), (0.26, 0.26)]
                    for (ox, oy) in subOffsets {
                        let sz = z + gradX * ox + gradY * oy
                        let sx = fxPos + ox
                        let sy = fyPos + oy
                        let spWorld = camPos + rotMat * unprojectCam(sx, sy, sz)
                        let rgb = sampleRGB(depthX: sx, depthY: sy)
                        out.append(Sample(position: spWorld, normal: nWorld, rgb: rgb, weight: baseWeight, colorWeight: colorWeight))
                    }
                } else {
                    let rgb = sampleRGB(depthX: fxPos, depthY: fyPos)
                    out.append(Sample(position: pWorld, normal: nWorld, rgb: rgb, weight: baseWeight, colorWeight: colorWeight))
                }
            }
        }
        return out
    }

    public mutating func ingest(_ samples: [Sample]) {
        guard !samples.isEmpty else { return }
        var inv = 1.0 / voxelSize
        for s in samples {
            guard s.weight > 0, s.weight.isFinite,
                  s.position.x.isFinite, s.position.y.isFinite, s.position.z.isFinite,
                  abs(s.position.x) < YapSpaceTransform.reach,
                  abs(s.position.y) < YapSpaceTransform.reach,
                  abs(s.position.z) < YapSpaceTransform.reach else { continue }
            var key = VoxelKey(
                x: Int32(floor(s.position.x * inv)),
                y: Int32(floor(s.position.y * inv)),
                z: Int32(floor(s.position.z * inv))
            )
            if voxels[key] == nil, voxels.count >= maxVoxels {
                let prev = voxelSize
                coarsen()
                if voxelSize == prev && voxels.count >= maxVoxels { continue }
                inv = 1.0 / voxelSize
                key = VoxelKey(
                    x: Int32(floor(s.position.x * inv)),
                    y: Int32(floor(s.position.y * inv)),
                    z: Int32(floor(s.position.z * inv))
                )
            }
            var voxel = voxels[key] ?? Voxel()
            let w = s.weight
            let cw = s.colorWeight > 0 && s.colorWeight.isFinite ? s.colorWeight : w
            voxel.sumPos += s.position * w
            voxel.sumNormal += s.normal * w
            voxel.sumColor += s.rgb * cw
            voxel.weight += w
            voxel.colorWeight += cw
            if voxel.hits < UInt16.max { voxel.hits &+= 1 }
            voxels[key] = voxel
        }
    }

    /// Adaptively coarsens the voxel grid when full so long scans never silently drop newly walked rooms or walls.
    private mutating func coarsen() {
        let nextSize = min(voxelSize * 1.22, 0.12)
        guard nextSize > voxelSize else { return }
        voxelSize = nextSize
        let inv = 1.0 / nextSize
        var merged: [VoxelKey: Voxel] = [:]
        merged.reserveCapacity((voxels.count * 3) / 4)
        for v in voxels.values where v.weight > 0 {
            let p = v.sumPos / v.weight
            let k = VoxelKey(
                x: Int32(floor(p.x * inv)),
                y: Int32(floor(p.y * inv)),
                z: Int32(floor(p.z * inv))
            )
            var dst = merged[k] ?? Voxel()
            dst.sumPos += v.sumPos
            dst.sumNormal += v.sumNormal
            dst.sumColor += v.sumColor
            dst.weight += v.weight
            dst.colorWeight += v.colorWeight
            let sumHits = Int(dst.hits) + Int(v.hits)
            dst.hits = UInt16(min(sumHits, Int(UInt16.max)))
            merged[k] = dst
        }
        voxels = merged
    }

    /// Builds a surface-normal-oriented 3D Gaussian splat cloud in standard PLY Y-down coordinates
    /// (matching Brush / Polycam / Scaniverse `.ply` convention, 180° around X from ARKit Y-up).
    public func buildCloud() -> YapSplatCloud? {
        guard voxels.count >= Self.minVoxels else { return nil }
        let n = voxels.count
        var positions: [SIMD3<Float>] = []
        var scales: [SIMD3<Float>] = []
        var rotations: [SIMD4<Float>] = []
        var opacities: [Float] = []
        var colors: [SIMD3<Float>] = []
        positions.reserveCapacity(n)
        scales.reserveCapacity(n)
        rotations.reserveCapacity(n)
        opacities.reserveCapacity(n)
        colors.reserveCapacity(n)

        let logTangent = log(voxelSize * 1.15)
        let logNormal = log(voxelSize * 0.18)
        let invC0 = 1.0 / YapSplatCloud.shC0
        let scaleVec = SIMD3<Float>(logTangent, logTangent, logNormal)

        for voxel in voxels.values {
            guard voxel.weight > 0 else { continue }
            let invW = 1.0 / voxel.weight
            let pArk = voxel.sumPos * invW
            let invCW = voxel.colorWeight > 0 ? (1.0 / voxel.colorWeight) : invW
            let rgb = simd_clamp(voxel.sumColor * invCW, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
            let rawN = voxel.sumNormal
            let nLen = simd_length(rawN)
            let nArk = nLen > 1e-5 ? (rawN / nLen) : SIMD3<Float>(0, 1, 0)

            // Convert ARKit Y-up to standard PLY Y-down via 180-deg X rotation: (x, -y, -z).
            let pPly = SIMD3<Float>(pArk.x, -pArk.y, -pArk.z)
            let nPly = simd_normalize(SIMD3<Float>(nArk.x, -nArk.y, -nArk.z))

            // Quaternion rotating local +Z (0, 0, 1) onto nPly, stored as (x, y, z, w).
            let q: SIMD4<Float>
            if nPly.z < -0.9999 {
                q = SIMD4<Float>(1, 0, 0, 0)
            } else {
                let rawQ = SIMD4<Float>(-nPly.y, nPly.x, 0, 1 + nPly.z)
                let qLen = simd_length(rawQ)
                q = qLen > 1e-6 ? (rawQ / qLen) : SIMD4<Float>(0, 0, 0, 1)
            }

            positions.append(pPly)
            scales.append(scaleVec)
            rotations.append(q)
            // Multi-hit voxels get solid 0.96 opacity; single-sweep voxels get 0.88.
            opacities.append(voxel.hits >= 2 ? 3.18 : 2.0)
            colors.append((rgb - SIMD3<Float>(repeating: 0.5)) * invC0)
        }

        guard positions.count >= Self.minVoxels else { return nil }
        let raw = YapSplatCloud(positions: positions, scales: scales, rotations: rotations, opacities: opacities, colors: colors)
        return raw.refinedAdaptiveLiDAR()
    }

    public func encodePLY() -> Data? { buildCloud()?.encodePLY() }
}

// MARK: - Raw RGB-D Scan Capture Bundle (.yapscan)

/// Self-contained binary bundle of real iPhone ARKit + LiDAR + RGB scan frames and RoomPlan geometry.
/// Format: `"YSCN"` (4 B) | version `UInt32` LE (4 B) | manifestLen `UInt32` LE (4 B) | UTF-8 JSON manifest | raw payload blob.
/// Stored encrypted on-device only (never synced over P2P) and exportable for offline 3DGS debugging and tuning.
public enum YapScanCapture {
    public static let magic = Data("YSCN".utf8)
    public static let formatVersion: UInt32 = 1
    public static let maxFrames = 240

    public struct FrameMeta: Codable, Equatable, Sendable {
        public let index: Int
        public let timestamp: Double
        /// Column-major 4x4 ARKit `camera.transform` (camera-to-world, Y-up).
        public let cameraToWorld: [Float]
        /// Column-major 3x3 ARKit `camera.intrinsics` for `sourceWidth x sourceHeight`.
        public let intrinsics: [Float]
        public let sourceWidth: Int
        public let sourceHeight: Int
        public let rgbWidth: Int
        public let rgbHeight: Int
        public let depthWidth: Int
        public let depthHeight: Int
        public let isSmoothedDepth: Bool
        public let trackingState: String
        public let exposureDuration: Double
        public let exposureOffset: Float
        public let rgbOffset: Int
        public let rgbLength: Int
        public let depthOffset: Int
        public let depthLength: Int
        public let depthFormat: String
        public let confOffset: Int
        public let confLength: Int
        public let confFormat: String
    }

    public struct Manifest: Codable, Equatable, Sendable {
        public let version: Int
        public let frameCount: Int
        public let voxelSize: Float
        public let splatCount: Int
        public let planes: [YapSpacePlane]
        public let objects: [YapSpaceObject]
        public let frames: [FrameMeta]
    }

    private struct StoredFrame: Sendable {
        let timestamp: Double
        let cameraToWorld: [Float]
        let intrinsics: [Float]
        let sourceWidth: Int
        let sourceHeight: Int
        let rgbWidth: Int
        let rgbHeight: Int
        let depthWidth: Int
        let depthHeight: Int
        let isSmoothedDepth: Bool
        let trackingState: String
        let exposureDuration: Double
        let exposureOffset: Float
        let rgbJPEG: Data
        let depthPayload: Data
        let depthFormat: String
        let confPayload: Data
        let confFormat: String
    }

    public struct Recorder: Sendable {
        private var frames: [StoredFrame] = []
        public var count: Int { frames.count }
        public var isFull: Bool { frames.count >= YapScanCapture.maxFrames }

        public init() {}

        public mutating func reset() { frames.removeAll(keepingCapacity: false) }

        public mutating func append(
            timestamp: Double,
            cameraToWorld: simd_float4x4,
            intrinsics: simd_float3x3,
            sourceWidth: Int,
            sourceHeight: Int,
            rgbWidth: Int,
            rgbHeight: Int,
            rgbJPEG: Data,
            depthWidth: Int,
            depthHeight: Int,
            depthMillimeters: Data,
            confidence: Data?,
            isSmoothedDepth: Bool,
            trackingState: String,
            exposureDuration: Double,
            exposureOffset: Float
        ) {
            guard frames.count < YapScanCapture.maxFrames, !rgbJPEG.isEmpty, !depthMillimeters.isEmpty else { return }
            let c0 = cameraToWorld.columns.0, c1 = cameraToWorld.columns.1, c2 = cameraToWorld.columns.2, c3 = cameraToWorld.columns.3
            let pose = [
                c0.x, c0.y, c0.z, c0.w,
                c1.x, c1.y, c1.z, c1.w,
                c2.x, c2.y, c2.z, c2.w,
                c3.x, c3.y, c3.z, c3.w
            ]
            let k0 = intrinsics.columns.0, k1 = intrinsics.columns.1, k2 = intrinsics.columns.2
            let intr = [k0.x, k0.y, k0.z, k1.x, k1.y, k1.z, k2.x, k2.y, k2.z]

            let depthPayload: Data
            let depthFormat: String
            if let compressed = try? (depthMillimeters as NSData).compressed(using: .zlib) as Data {
                depthPayload = compressed
                depthFormat = "u16_mm_zlib"
            } else {
                depthPayload = depthMillimeters
                depthFormat = "u16_mm_raw"
            }

            let confPayload: Data
            let confFormat: String
            if let confidence, !confidence.isEmpty {
                if let compressed = try? (confidence as NSData).compressed(using: .zlib) as Data {
                    confPayload = compressed
                    confFormat = "u8_zlib"
                } else {
                    confPayload = confidence
                    confFormat = "u8_raw"
                }
            } else {
                confPayload = Data()
                confFormat = "none"
            }

            frames.append(StoredFrame(
                timestamp: timestamp,
                cameraToWorld: pose,
                intrinsics: intr,
                sourceWidth: sourceWidth,
                sourceHeight: sourceHeight,
                rgbWidth: rgbWidth,
                rgbHeight: rgbHeight,
                depthWidth: depthWidth,
                depthHeight: depthHeight,
                isSmoothedDepth: isSmoothedDepth,
                trackingState: trackingState,
                exposureDuration: exposureDuration,
                exposureOffset: exposureOffset,
                rgbJPEG: rgbJPEG,
                depthPayload: depthPayload,
                depthFormat: depthFormat,
                confPayload: confPayload,
                confFormat: confFormat
            ))
        }

        public func encode(planes: [YapSpacePlane], objects: [YapSpaceObject], voxelSize: Float, splatCount: Int) -> Data? {
            guard !frames.isEmpty else { return nil }
            var metas: [FrameMeta] = []
            metas.reserveCapacity(frames.count)
            var offset = 0
            for (i, f) in frames.enumerated() {
                let rgbOff = offset; offset += f.rgbJPEG.count
                let depthOff = offset; offset += f.depthPayload.count
                let confOff = offset; offset += f.confPayload.count
                metas.append(FrameMeta(
                    index: i,
                    timestamp: f.timestamp,
                    cameraToWorld: f.cameraToWorld,
                    intrinsics: f.intrinsics,
                    sourceWidth: f.sourceWidth,
                    sourceHeight: f.sourceHeight,
                    rgbWidth: f.rgbWidth,
                    rgbHeight: f.rgbHeight,
                    depthWidth: f.depthWidth,
                    depthHeight: f.depthHeight,
                    isSmoothedDepth: f.isSmoothedDepth,
                    trackingState: f.trackingState,
                    exposureDuration: f.exposureDuration,
                    exposureOffset: f.exposureOffset,
                    rgbOffset: rgbOff,
                    rgbLength: f.rgbJPEG.count,
                    depthOffset: depthOff,
                    depthLength: f.depthPayload.count,
                    depthFormat: f.depthFormat,
                    confOffset: confOff,
                    confLength: f.confPayload.count,
                    confFormat: f.confFormat
                ))
            }
            let manifest = Manifest(
                version: Int(YapScanCapture.formatVersion),
                frameCount: frames.count,
                voxelSize: voxelSize,
                splatCount: splatCount,
                planes: planes,
                objects: objects,
                frames: metas
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let manifestData = try? encoder.encode(manifest) else { return nil }
            var out = Data()
            out.reserveCapacity(12 + manifestData.count + offset)
            out.append(YapScanCapture.magic)
            var ver = YapScanCapture.formatVersion.littleEndian
            var mLen = UInt32(manifestData.count).littleEndian
            withUnsafeBytes(of: &ver) { out.append(contentsOf: $0) }
            withUnsafeBytes(of: &mLen) { out.append(contentsOf: $0) }
            out.append(manifestData)
            for f in frames {
                out.append(f.rgbJPEG)
                out.append(f.depthPayload)
                out.append(f.confPayload)
            }
            guard out.count <= YapSpaceAsset.Format.yapscan.maxBytes else { return nil }
            return out
        }
    }

    /// Packs a row-strided `Float32` meter depth map into contiguous little-endian `UInt16` millimeters (0 = invalid).
    public static func packDepthMillimeters(
        width: Int,
        height: Int,
        rowStride: Int,
        depth: UnsafePointer<Float32>
    ) -> Data {
        guard width > 0, height > 0, rowStride >= width else { return Data() }
        var out = Data(count: width * height * MemoryLayout<UInt16>.stride)
        out.withUnsafeMutableBytes { raw in
            guard let dst = raw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
            for y in 0..<height {
                let sRow = y * rowStride
                let dRow = y * width
                for x in 0..<width {
                    let z = depth[sRow + x]
                    if z.isFinite, z > 0, z < 65.535 {
                        dst[dRow + x] = UInt16((z * 1000.0).rounded()).littleEndian
                    } else {
                        dst[dRow + x] = 0
                    }
                }
            }
        }
        return out
    }

    /// Packs a row-strided `UInt8` confidence map into contiguous bytes.
    public static func packConfidence(
        width: Int,
        height: Int,
        rowStride: Int,
        confidence: UnsafePointer<UInt8>
    ) -> Data {
        guard width > 0, height > 0, rowStride >= width else { return Data() }
        var out = Data(count: width * height)
        out.withUnsafeMutableBytes { raw in
            guard let dst = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<height {
                memcpy(dst.advanced(by: y * width), confidence.advanced(by: y * rowStride), width)
            }
        }
        return out
    }

    /// Downsamples a YCbCr 420f (`420f`/`420v`) camera image by `strideStep` (default 2 -> e.g. 960x720) and encodes to JPEG.
    public static func encodeYCbCrToJPEG(
        imageWidth: Int,
        imageHeight: Int,
        lumaRowStride: Int,
        luma: UnsafePointer<UInt8>,
        chromaRowStride: Int,
        chroma: UnsafePointer<UInt8>,
        strideStep: Int = 2,
        quality: Double = 0.84
    ) -> (data: Data, width: Int, height: Int)? {
        guard imageWidth >= 4, imageHeight >= 4, strideStep >= 1 else { return nil }
        let outW = imageWidth / strideStep
        let outH = imageHeight / strideStep
        guard outW >= 2, outH >= 2 else { return nil }

        let maxChromaX = (imageWidth / 2) - 1
        let maxChromaY = (imageHeight / 2) - 1
        var rgba = Data(count: outW * outH * 4)
        rgba.withUnsafeMutableBytes { raw in
            guard let dst = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for oy in 0..<outH {
                let sy = oy * strideStep
                let yRow = sy * lumaRowStride
                let cRow = min(sy >> 1, maxChromaY) * chromaRowStride
                let dRow = oy * outW * 4
                for ox in 0..<outW {
                    let sx = ox * strideStep
                    let yVal = Float(luma[yRow + sx])
                    let cOff = cRow + min(sx >> 1, maxChromaX) * 2
                    let cb = Float(chroma[cOff]) - 128.0
                    let cr = Float(chroma[cOff + 1]) - 128.0
                    let r = min(max(Int((yVal + 1.402 * cr).rounded()), 0), 255)
                    let g = min(max(Int((yVal - 0.344136 * cb - 0.714136 * cr).rounded()), 0), 255)
                    let b = min(max(Int((yVal + 1.772 * cb).rounded()), 0), 255)
                    let d = dRow + ox * 4
                    dst[d + 0] = UInt8(r)
                    dst[d + 1] = UInt8(g)
                    dst[d + 2] = UInt8(b)
                    dst[d + 3] = 255
                }
            }
        }

        guard let provider = CGDataProvider(data: rgba as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGImage(
                  width: outW,
                  height: outH,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: outW * 4,
                  space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else { return nil }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (out as Data, outW, outH)
    }

    /// Decodes the JSON manifest and payload byte offset from a `.yapscan` binary bundle.
    public static func decode(_ data: Data) throws -> (manifest: Manifest, payloadOffset: Int) {
        guard data.count >= 12, data.prefix(4) == magic else { throw YapSpaces.Failure.malformed }
        let version: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian }
        let manifestLen: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian }
        let payloadOffset = 12 + Int(manifestLen)
        guard version == formatVersion, payloadOffset <= data.count else { throw YapSpaces.Failure.malformed }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data[12..<payloadOffset])
        return (manifest, payloadOffset)
    }
}

/// Device-local encrypted fingerprint for instant Space recognition without waving the camera around.
///
/// Combines two privacy-preserving signals (never synced over P2P or Mesh, deleted when the Space is removed):
/// 1. Compact quantized Vision image feature prints (`visualPrints`, ~772 bytes per angle, up to 16 diverse views)
///    for single-frame (~12 ms) room recognition across lighting changes.
/// 2. Opaque HMAC geohash place tokens (`placeTokens`, ~150 m grid + 8 neighbors from Trace, zero raw coordinates)
///    for 0 ms away/here detection before the camera even opens.
public struct YapSpaceSignature: Codable, Equatable, Sendable {
    public enum PlacePresence: Equatable, Sendable {
        case here
        case away
        case unknown
    }

    public enum VisualVerdict: Equatable, Sendable {
        case inSpace(distance: Float)
        case inOtherSpace(spaceID: String, distance: Float)
        case notInSpace(distance: Float)
        case uncertain(distance: Float?)
    }

    public static let maxVisualPrints = 16
    /// Minimum cosine distance between stored prints so 16 slots cover diverse walls/lighting instead of duplicates.
    public static let minDiversitySeparation: Float = 0.055
    /// Calibrated on Apple Vision `VNGenerateImageFeaturePrintRequest` (same room pan/night ~0.05–0.14; different rooms ~0.27–0.45).
    public static let matchThreshold: Float = 0.19
    public static let otherSpaceThreshold: Float = 0.18
    public static let otherSpaceMargin: Float = 0.05
    public static let mismatchThreshold: Float = 0.26

    public var visualPrints: [Data]
    public var placeTokens: [String]
    public var updatedAt: Date

    public init(visualPrints: [Data] = [], placeTokens: [String] = [], updatedAt: Date = Date()) {
        self.visualPrints = Array(visualPrints.prefix(Self.maxVisualPrints))
        self.placeTokens = placeTokens
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool { visualPrints.isEmpty && placeTokens.isEmpty }

    /// Normalizes a float embedding and packs it as `[Float32 scale LE][Int8...]` (~772 bytes for 768-D Vision print).
    public static func pack(_ rawVector: [Float]) -> Data? {
        guard !rawVector.isEmpty else { return nil }
        var sumSq: Float = 0
        for x in rawVector {
            guard x.isFinite else { return nil }
            sumSq += x * x
        }
        guard sumSq > 1e-12 else { return nil }
        let invNorm = 1.0 / sqrt(sumSq)
        var maxAbs: Float = 0
        for x in rawVector {
            let a = abs(x * invNorm)
            if a > maxAbs { maxAbs = a }
        }
        let scale = max(maxAbs, 1e-6) / 127.0
        let invScale = 1.0 / scale
        var out = Data(count: 4 + rawVector.count)
        out.withUnsafeMutableBytes { buf in
            var le = scale.bitPattern.littleEndian
            memcpy(buf.baseAddress!, &le, 4)
            let q = buf.baseAddress!.advanced(by: 4).assumingMemoryBound(to: Int8.self)
            for i in 0..<rawVector.count {
                let scaled = (rawVector[i] * invNorm) * invScale
                q[i] = Int8(clamping: Int(scaled.rounded()))
            }
        }
        return out
    }

    /// Normalizes a float vector in place (returns nil if degenerate or non-finite).
    public static func unitNormalize(_ rawVector: [Float]) -> [Float]? {
        guard !rawVector.isEmpty else { return nil }
        var sumSq: Float = 0
        for x in rawVector {
            guard x.isFinite else { return nil }
            sumSq += x * x
        }
        guard sumSq > 1e-12 else { return nil }
        let invNorm = 1.0 / sqrt(sumSq)
        return rawVector.map { $0 * invNorm }
    }

    /// Cosine distance (`0` = identical, `1` = orthogonal) between a unit-normalized float vector and a packed print.
    public static func cosineDistance(_ unitVector: [Float], to packed: Data) -> Float? {
        guard packed.count == 4 + unitVector.count, !unitVector.isEmpty else { return nil }
        return packed.withUnsafeBytes { buf in
            let bits = buf.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
            let scale = Float(bitPattern: bits)
            guard scale.isFinite, scale > 0 else { return nil }
            let q = buf.baseAddress!.advanced(by: 4).assumingMemoryBound(to: Int8.self)
            var dot: Float = 0
            for i in 0..<unitVector.count {
                dot += unitVector[i] * Float(q[i])
            }
            return max(0, min(2, 1.0 - dot * scale))
        }
    }

    /// Cosine distance between two packed prints.
    public static func cosineDistance(_ a: Data, _ b: Data) -> Float? {
        guard a.count == b.count, a.count > 4 else { return nil }
        let dim = a.count - 4
        return a.withUnsafeBytes { bufA in
            b.withUnsafeBytes { bufB in
                let scaleA = Float(bitPattern: bufA.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian)
                let scaleB = Float(bitPattern: bufB.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian)
                guard scaleA.isFinite, scaleB.isFinite, scaleA > 0, scaleB > 0 else { return nil }
                let qA = bufA.baseAddress!.advanced(by: 4).assumingMemoryBound(to: Int8.self)
                let qB = bufB.baseAddress!.advanced(by: 4).assumingMemoryBound(to: Int8.self)
                var dot: Float = 0
                for i in 0..<dim { dot += Float(qA[i]) * Float(qB[i]) }
                return max(0, min(2, 1.0 - dot * scaleA * scaleB))
            }
        }
    }

    /// Minimum cosine distance from `unitVector` to any stored angle of this Space.
    public func minVisualDistance(to unitVector: [Float]) -> Float? {
        var best: Float?
        for p in visualPrints {
            guard let d = Self.cosineDistance(unitVector, to: p) else { continue }
            if best == nil || d < best! { best = d }
        }
        return best
    }

    /// Appends a diverse visual print if it adds new coverage (different angle or lighting).
    @discardableResult
    public mutating func mergeVisualPrint(_ rawVector: [Float], now: Date = Date()) -> Bool {
        guard let unit = Self.unitNormalize(rawVector), let packed = Self.pack(unit) else { return false }
        return mergePackedVisualPrint(packed, now: now)
    }

    @discardableResult
    public mutating func mergePackedVisualPrint(_ packed: Data, now: Date = Date()) -> Bool {
        guard packed.count > 4 else { return false }
        for existing in visualPrints {
            if let d = Self.cosineDistance(existing, packed), d < Self.minDiversitySeparation {
                return false
            }
        }
        if visualPrints.count >= Self.maxVisualPrints {
            visualPrints.removeFirst()
        }
        visualPrints.append(packed)
        updatedAt = now
        return true
    }

    /// Merges HMAC place tokens (newest current cell first) without duplicating.
    public mutating func mergePlaceTokens(_ tokens: [String], now: Date = Date()) {
        guard !tokens.isEmpty else { return }
        var merged = tokens
        for existing in placeTokens where !merged.contains(existing) && merged.count < 18 {
            merged.append(existing)
        }
        placeTokens = merged
        updatedAt = now
    }

    /// Instant 0 ms presence check using privacy-preserving HMAC geohash tokens (~150 m grid).
    public static func placePresence(currentTokens: [String]?, signature: YapSpaceSignature?) -> PlacePresence {
        guard let current = currentTokens, !current.isEmpty,
              let saved = signature?.placeTokens, !saved.isEmpty else { return .unknown }
        let savedSet = Set(saved)
        return current.contains(where: { savedSet.contains($0) }) ? .here : .away
    }

    /// Evaluates a single live camera frame embedding against the opened Space and all other saved Spaces.
    public static func matchVisual(
        _ rawVector: [Float],
        targetSpaceID: String,
        signatures: [String: YapSpaceSignature]
    ) -> VisualVerdict {
        guard let unit = unitNormalize(rawVector) else { return .uncertain(distance: nil) }
        let targetDist = signatures[targetSpaceID]?.minVisualDistance(to: unit)

        var bestOtherID: String?
        var bestOtherDist: Float = .greatestFiniteMagnitude
        for (id, sig) in signatures where id != targetSpaceID && !sig.visualPrints.isEmpty {
            if let d = sig.minVisualDistance(to: unit), d < bestOtherDist {
                bestOtherDist = d
                bestOtherID = id
            }
        }

        if let otherID = bestOtherID, bestOtherDist <= otherSpaceThreshold {
            let effectiveTarget = targetDist ?? 1.0
            if bestOtherDist + otherSpaceMargin <= effectiveTarget {
                return .inOtherSpace(spaceID: otherID, distance: bestOtherDist)
            }
        }

        guard let targetDist else { return .uncertain(distance: nil) }
        if targetDist <= matchThreshold {
            return .inSpace(distance: targetDist)
        }
        if targetDist >= mismatchThreshold {
            return .notInSpace(distance: targetDist)
        }
        return .uncertain(distance: targetDist)
    }
}
