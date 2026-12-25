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

    public static let defaultVoxelSize: Float = 0.018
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
        step: Int = 2,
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
                guard z.isFinite, z >= 0.25, z <= 4.20 else { continue }

                let zL = depth[dRow + x - 1]
                let zR = depth[dRow + x + 1]
                let zU = depth[dRowUp + x]
                let zD = depth[dRowDn + x]
                guard zL.isFinite, zR.isFinite, zU.isFinite, zD.isFinite else { continue }

                // Reject depth discontinuities (object edges) so silhouette floaters never form.
                let edgeLimit = max(0.055, 0.032 * z)
                let dzX = abs(zR - zL)
                let dzY = abs(zD - zU)
                if dzX > edgeLimit || dzY > edgeLimit || abs(zR - z) > edgeLimit || abs(zL - z) > edgeLimit || abs(zU - z) > edgeLimit || abs(zD - z) > edgeLimit {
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
                let smoothLimit = max(0.025, 0.018 * z)
                if dzX < smoothLimit && dzY < smoothLimit && z <= 3.2 {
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

        let logTangent = log(voxelSize * 0.98)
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
        return YapSplatCloud(positions: positions, scales: scales, rotations: rotations, opacities: opacities, colors: colors)
    }

    public func encodePLY() -> Data? { buildCloud()?.encodePLY() }
}
