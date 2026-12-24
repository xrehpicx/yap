import CoreImage
import CoreMedia
import ImageIO
import XCTest
@testable import YapCore
@testable import YapVision

/// The long exposure: how many frames of which size and when none at all, how frames are laid on each
/// other, what their average looks like in real pixels, and that Privacy Lock leaves nothing of it.
final class YapLongExposureOpticsTests: XCTestCase {

    // MARK: - How Long, How Many, How Large

    func testTheLengthsAreOneTwoAndFourSeconds() {
        XCTAssertEqual(YapLongExposureLength.choices.map(\.seconds), [1, 2, 4])
        XCTAssertEqual(YapLongExposureLength.allCases.map(\.label), ["Off", "1s", "2s", "4s"])
        XCTAssertEqual(YapLongExposureLength.choices.map(\.spoken), ["1 second", "2 seconds", "4 seconds"])
    }

    func testFramesAreLimitedByTimeAndHeat() {
        XCTAssertEqual(YapLongExposureLength.choices.map { YapLongExposurePolicy.frameLimit(for: $0, pressure: .nominal) }, [30, 60, 120])
        XCTAssertEqual(YapLongExposureLength.choices.map { YapLongExposurePolicy.frameLimit(for: $0, pressure: .fair) }, [15, 30, 60])
        XCTAssertEqual(YapLongExposurePolicy.frameLimit(for: .off, pressure: .nominal), 0)
        for hot in [YapCameraPressure.serious, .critical, .shutdown] {
            XCTAssertEqual(YapLongExposurePolicy.frameLimit(for: .four, pressure: hot), 0)
        }
        for length in YapLongExposureLength.choices {
            XCTAssertGreaterThan(YapLongExposurePolicy.frameLimit(for: length, pressure: .fair), YapLongExposurePolicy.minimumFrames)
        }
    }

    func testTheBuffersNeverTakeMoreThanTheirShare() throws {
        for (width, height) in [(1_920, 1_080), (3_840, 2_160), (1_440, 1_920), (4_032, 3_024), (4_000, 4_000), (640, 480), (1_921, 1_081), (32_768, 2)] {
            let size = try XCTUnwrap(YapLongExposurePolicy.size(width: width, height: height))
            let what = "\(width)x\(height) as \(size)"
            XCTAssertLessThanOrEqual(YapLongExposurePolicy.bufferBytes(width: size.width, height: size.height), YapLongExposurePolicy.maximumBufferBytes, what)
            XCTAssertLessThanOrEqual(max(size.width, size.height), YapLongExposurePolicy.longEdge, what)
            XCTAssertLessThanOrEqual(size.width, width, what)
            XCTAssertLessThanOrEqual(size.height, height, what)
            XCTAssertTrue(size.width.isMultiple(of: 2) && size.height.isMultiple(of: 2), what)
        }
        let frame = try XCTUnwrap(YapLongExposurePolicy.size(width: 1_920, height: 1_080))
        XCTAssertEqual([frame.width, frame.height], [1_920, 1_080], "a frame of the viewfinder as it is")
        for (width, height) in [(0, 1_080), (-1, 5), (1, 1), (40_000, 100)] { XCTAssertNil(YapLongExposurePolicy.size(width: width, height: height)) }
    }

    func testItIsRefusedWithoutFramesInTheHeatAndWithoutMemory() {
        let enough = YapLongExposurePolicy.minimumFreeBytes
        func refusal(_ givesFrames: Bool = true, _ pressure: YapCameraPressure = .nominal, _ free: UInt64? = 1 << 31) -> YapLongExposureRefusal? {
            YapLongExposurePolicy.refusal(givesFrames: givesFrames, pressure: pressure, freeBytes: free)
        }
        XCTAssertNil(refusal())
        XCTAssertNil(refusal(true, .fair, enough))
        XCTAssertNil(refusal(true, .nominal, nil), "there is no telling on the Simulator")
        XCTAssertEqual(refusal(false), .noFrames)
        for hot in [YapCameraPressure.serious, .critical, .shutdown] { XCTAssertEqual(refusal(true, hot), .tooWarm) }
        XCTAssertEqual(refusal(true, .nominal, enough - 1), .littleMemory)
        for why in [YapLongExposureRefusal.noFrames, .tooWarm, .littleMemory] { XCTAssertTrue(why.hint.hasSuffix("Took a photo."), why.hint) }
    }

    func testEveryFrameCountsTheSameInTheEnd() {
        // As the average is made: a little of the new one, and the rest of what there was.
        let values = (0..<120).map { _ in Double.random(in: 0...1) }
        var mean = 0.0
        for (index, value) in values.enumerated() { mean += (value - mean) * YapLongExposurePolicy.weight(ofFrame: index + 1) }
        XCTAssertEqual(mean, values.reduce(0, +) / 120, accuracy: 1e-9)
        XCTAssertEqual(YapLongExposurePolicy.weight(ofFrame: 0), 1)
    }

    func testTheShutterOfEachFrameIsAsLongAsTheLightAllows() throws {
        // Indoors: 1/120 s at ISO 800 is as bright as 1/30 s at ISO 200.
        let indoors = try XCTUnwrap(YapLongExposurePolicy.shutter(duration: 1 / 120, iso: 800, minimumISO: 50, longestDuration: 1 / 30))
        XCTAssertEqual(indoors.duration, 1 / 30, accuracy: 1e-9)
        XCTAssertEqual(indoors.iso, 200, accuracy: 1e-6)
        // In the sun the sensor is at its least already.
        let sun = try XCTUnwrap(YapLongExposurePolicy.shutter(duration: 1 / 2_000, iso: 100, minimumISO: 50, longestDuration: 1 / 30))
        XCTAssertEqual(sun.duration, 1 / 1_000, accuracy: 1e-9)
        XCTAssertEqual(sun.iso, 50)
        for (duration, iso) in [(1.0 / 30, 400.0), (1.0 / 15, 800), (1.0 / 500, 50), (1.0 / 90, 60)] {
            let next = try XCTUnwrap(YapLongExposurePolicy.shutter(duration: duration, iso: iso, minimumISO: 50, longestDuration: 1 / 30))
            XCTAssertEqual(next.duration * next.iso, duration * iso, accuracy: 1e-9, "as bright as before")
            XCTAssertLessThanOrEqual(next.duration, max(duration, 1 / 30))
            XCTAssertGreaterThanOrEqual(next.iso, 50)
        }
        for bad in [Double.nan, 0, -1, .infinity] {
            XCTAssertNil(YapLongExposurePolicy.shutter(duration: bad, iso: 100, minimumISO: 50, longestDuration: 1 / 30))
            XCTAssertNil(YapLongExposurePolicy.shutter(duration: 1 / 60, iso: bad, minimumISO: 50, longestDuration: 1 / 30))
        }
    }

    /// A camera that does not say how far its frames are apart must not be given the sensor's longest, which
    /// is a second and more: next to no frames would come.
    func testTheShutterIsNeverOpenForLongerThanTheFramesAreApart() throws {
        XCTAssertEqual(YapLongExposurePolicy.longestShutter(frameDuration: 1 / 30, sensorLongest: 1), 1 / 30)
        XCTAssertEqual(YapLongExposurePolicy.longestShutter(frameDuration: 1 / 30, sensorLongest: 1 / 60), 1 / 60)
        for bad in [Double.nan, .infinity, -.infinity, 0, -1, CMTime.invalid.seconds, CMTime.indefinite.seconds, CMTime.positiveInfinity.seconds, CMTime.zero.seconds] {
            XCTAssertNil(YapLongExposurePolicy.longestShutter(frameDuration: bad, sensorLongest: 1), "\(bad)")
            XCTAssertNil(YapLongExposurePolicy.longestShutter(frameDuration: 1 / 30, sensorLongest: bad), "\(bad)")
        }
    }

    // MARK: - As It Runs

    func testARunSettlesTakesItsFramesAndEnds() {
        var run = YapLongExposureRun(length: .one, pressure: .nominal, now: 100)
        XCTAssertFalse(run.wants(frameAt: 100.1), "the press still shakes it")
        var time = 100 + YapLongExposurePolicy.settleTime
        var wanted = 0
        while !run.isOver(at: time), wanted < 500 {
            if run.wants(frameAt: time) {
                run.took(isKept: true)
                wanted += 1
            }
            time += 1.0 / 30
        }
        XCTAssertEqual(wanted, 30)
        XCTAssertEqual(run.kept, 30)
        XCTAssertFalse(run.isShort)
        XCTAssertFalse(run.wants(frameAt: time))
    }

    func testAFastCameraIsNotLookedAtMoreOften() {
        var run = YapLongExposureRun(length: .two, pressure: .fair, now: 0)
        var wanted = 0
        for index in 0..<400 {
            let time = 1 + Double(index) / 60
            if run.wants(frameAt: time) { run.took(isKept: true); wanted += 1 }
        }
        XCTAssertLessThanOrEqual(wanted, 30)
        XCTAssertGreaterThan(wanted, 24)
    }

    func testAShakenOrSlowRunIsShortAndStillEnds() {
        var shaken = YapLongExposureRun(length: .one, pressure: .nominal, now: 0)
        for index in 0..<30 where shaken.wants(frameAt: 1 + Double(index) / 30) { shaken.took(isKept: index < 10) }
        XCTAssertTrue(shaken.isShort)
        XCTAssertTrue(shaken.isOver(at: 2.1))
        var slow = YapLongExposureRun(length: .four, pressure: .nominal, now: 0)
        XCTAssertFalse(slow.isOver(at: 50), "not before its first frame")
        XCTAssertTrue(slow.wants(frameAt: 51))
        slow.took(isKept: true)
        XCTAssertTrue(slow.isOver(at: 55))
        XCTAssertTrue(slow.isShort)
        XCTAssertTrue(YapLongExposureRun(length: .four, pressure: .critical, now: 0).isOver(at: 0))
    }

    // MARK: - Laying Frames on Each Other

    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    /// Boxes of every grey, larger than the frame that looks at them.
    private func scene(contrast: Double = 0.4, boxes: Int = 260, width: Int = 2_240, height: Int = 1_320) throws -> CIImage {
        var random = Random(state: 0x9E37_79B9_7F4A_7C15)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for _ in 0..<boxes {
            context.setFillColor(CGColor(gray: 0.5 + .random(in: -contrast...contrast, using: &random), alpha: 1))
            context.fill(CGRect(
                x: .random(in: 0...Double(width), using: &random), y: .random(in: 0...Double(height), using: &random),
                width: .random(in: 12...190, using: &random), height: .random(in: 12...150, using: &random)))
        }
        return CIImage(cgImage: try XCTUnwrap(context.makeImage()))
    }

    private static let context = CIContext()

    /// What a camera sees that has moved, so that the picture lies `x` to the right and `y` further down.
    private func frame(
        of scene: CIImage, x: Double = 0, y: Double = 0, noise: Double = 0, seed: Double = 0, over: CIImage? = nil, width: Int = 1_920, height: Int = 1_080,
        format: OSType = kCVPixelFormatType_32BGRA
    ) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &made)
        let buffer = try XCTUnwrap(made)
        var picture = scene.transformed(by: CGAffineTransform(translationX: x - 160, y: -y - 120))
        if let over { picture = over.composited(over: picture) }
        if noise > 0 {
            // `seed` 0 is what the others are on average.
            let flat = CIColor(red: 0.5, green: 0.5, blue: 0.5, colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!)
            let part = CIVector(x: 0, y: 0, z: 0, w: 1)
            let grain = seed == 0 ? CIImage(color: try XCTUnwrap(flat)) : try XCTUnwrap(CIFilter(name: "CIRandomGenerator")?.outputImage)
                .transformed(by: CGAffineTransform(translationX: -(seed * 977).rounded(), y: -(seed * 613).rounded()))
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": part, "inputGVector": part, "inputBVector": part, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
                ])
            let whole = CGRect(x: 0, y: 0, width: width, height: height)
            picture = picture.cropped(to: whole).applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: grain.cropped(to: whole), kCIInputTimeKey: noise
            ])
        }
        Self.context.render(picture, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return buffer
    }

    private func plane(_ buffer: CVPixelBuffer) throws -> YapLumaPlane {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let (width, height, row) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), CVPixelBufferGetBytesPerRow(buffer))
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        var pixels: [UInt8] = []
        for y in 0..<height { for x in 0..<width { pixels.append(base[y * row + x * 4 + 1]) } }
        return try XCTUnwrap(YapLumaPlane(width: width, height: height, pixels: pixels))
    }

    private func small(_ scene: CIImage, x: Double = 0, y: Double = 0, noise: Double = 0, seed: Double = 0, over: CIImage? = nil) throws -> YapLumaPlane {
        try plane(frame(of: scene, x: x, y: y, noise: noise, seed: seed, over: over, width: 480, height: 270))
    }

    func testAShiftIsFoundToAPartOfAPixel() throws {
        let scene = try scene()
        let aligner = try XCTUnwrap(YapFrameAligner(reference: small(scene, noise: 0.06, seed: 1)))
        for (index, (x, y)) in [(0.0, 0.0), (3, -2), (0.5, 0.25), (-7.25, 4.5), (18, 9), (-18.5, -10)].enumerated() {
            let shift = try XCTUnwrap(aligner.shift(of: small(scene, x: x, y: y, noise: 0.06, seed: Double(index + 2))), "\(x), \(y)")
            XCTAssertEqual(shift.x, x, accuracy: 0.3, "\(x), \(y)")
            XCTAssertEqual(shift.y, y, accuracy: 0.3, "\(x), \(y)")
        }
    }

    func testAFrameThatMovedTooFarOrShowsSomethingElseIsLeftOut() throws {
        let scene = try scene()
        let aligner = try XCTUnwrap(YapFrameAligner(reference: small(scene)))
        // 4 % of 480 by 270 is 19.2 by 10.8.
        for (x, y) in [(24.0, 0.0), (0, 14), (-40, 30), (90, 0)] { XCTAssertNil(aligner.shift(of: try small(scene, x: x, y: y)), "\(x), \(y)") }
        XCTAssertNil(aligner.shift(of: try plane(frame(of: CIImage(color: .white), width: 480, height: 270))))
        let other = try plane(frame(of: scene, width: 240, height: 136))
        XCTAssertNil(aligner.shift(of: other), "another size")
        XCTAssertNil(YapFrameAligner(reference: try XCTUnwrap(YapLumaPlane(width: 8, height: 8, pixels: Array(repeating: 0, count: 64)))))
        XCTAssertNil(YapLumaPlane(width: 8, height: 8, pixels: []))
    }

    func testABlankWallIsStillWhateverItsNoise() throws {
        let wall = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
        let aligner = try XCTUnwrap(YapFrameAligner(reference: small(wall, noise: 0.12, seed: 1)))
        for seed in 2..<6 {
            let shift = try XCTUnwrap(aligner.shift(of: small(wall, noise: 0.12, seed: Double(seed))))
            XCTAssertLessThanOrEqual(max(abs(shift.x), abs(shift.y)), 1.5)
        }
        XCTAssertEqual(try XCTUnwrap(YapFrameAligner(reference: small(wall))).shift(of: small(wall)), YapFrameShift.none)
    }

    /// Someone in white walks through a fifth of the picture: the scene is followed, and not them.
    func testWhatMovesInFrontDoesNotMoveThePicture() throws {
        let scene = try scene()
        func walker(_ x: Double) -> CIImage { CIImage(color: .white).cropped(to: CGRect(x: x, y: 40, width: 120, height: 200)) }
        let aligner = try XCTUnwrap(YapFrameAligner(reference: small(scene, over: walker(60))))
        for (step, (x, y)) in [(2.0, -1.0), (6, 3), (-5, 2)].enumerated() {
            let shift = try XCTUnwrap(aligner.shift(of: small(scene, x: x, y: y, over: walker(90 + Double(step) * 60))))
            XCTAssertEqual(shift.x, x, accuracy: 0.6)
            XCTAssertEqual(shift.y, y, accuracy: 0.6)
        }
    }

    // MARK: - The Average, in Pixels

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }

    private func image(_ data: Data) throws -> CGImage {
        try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
    }

    private func image(_ frame: CVPixelBuffer) throws -> CGImage {
        let picture = CIImage(cvPixelBuffer: frame, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        return try XCTUnwrap(Self.context.createCGImage(picture, from: picture.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    }

    /// How far two pictures of one size are apart on average, away from their edges.
    private func distance(_ a: CGImage, _ b: CGImage, inset: Int = 90) throws -> Double {
        XCTAssertEqual([a.width, a.height], [b.width, b.height])
        let (one, two) = (try pixels(a), try pixels(b))
        var sum = 0, count = 0
        for y in inset..<(a.height - inset) {
            for x in inset..<(a.width - inset) {
                let index = (y * a.width + x) * 4 + 1
                sum += abs(Int(one[index]) - Int(two[index]))
                count += 1
            }
        }
        return Double(sum) / Double(count)
    }

    /// A hand that shakes: the average is as sharp as one frame, and quieter than any.
    func testAShakenExposureIsSharpAndCleanerThanAnyFrame() throws {
        let scene = try scene()
        let clean = try image(frame(of: scene, noise: 0.2))
        let shakes: [(Double, Double)] = [(0, 0), (5, -3), (-9.5, 6), (14, 11), (-22, -8), (3.25, 17), (30, -20), (-1, 2), (8, 8), (-15, 12)]
        let stack = try XCTUnwrap(YapLongExposureStack(like: frame(of: scene)))
        var unaligned: CIImage?
        for (index, (x, y)) in shakes.enumerated() {
            let shaken = try frame(of: scene, x: x, y: y, noise: 0.2, seed: Double(index + 1))
            XCTAssertTrue(stack.add(shaken), "\(x), \(y)")
            let picture = CIImage(cvPixelBuffer: shaken)
            unaligned = unaligned.map {
                $0.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: picture, kCIInputTimeKey: 1 / Double(index + 1)])
            } ?? picture
        }
        XCTAssertEqual(stack.count, shakes.count)
        let average = try image(try XCTUnwrap(stack.photo(turnedBy: 0)))
        XCTAssertEqual([average.width, average.height], [1_920, 1_080])
        let result = try distance(average, clean)
        let one = try distance(image(frame(of: scene, noise: 0.2, seed: 1)), clean)
        let smeared = try XCTUnwrap(unaligned)
        let blur = try distance(XCTUnwrap(Self.context.createCGImage(smeared, from: CGRect(x: 0, y: 0, width: 1_920, height: 1_080))), clean)
        XCTAssertLessThan(result, one * 0.55, "ten frames have less noise than one")
        XCTAssertLessThan(result, blur * 0.6, "and are not smeared as they are without being laid on each other")
    }

    /// What a moved frame does not show at an edge is filled in with what the others do.
    func testTheEdgesAreAsBrightAsTheRest() throws {
        let wall = CIImage(color: CIColor(red: 0.6, green: 0.6, blue: 0.6))
        let scene = try scene(contrast: 0.2).cropped(to: CGRect(x: 500, y: 400, width: 900, height: 500)).composited(over: wall)
        // Of a size that is scaled, and one that is not.
        for (width, height) in [(1_920, 1_080), (804, 1_748), (2_400, 1_350), (1_170, 2_532)] {
            let stack = try XCTUnwrap(YapLongExposureStack(like: frame(of: scene, width: width, height: height)))
            for (x, y) in [(0.0, 0.0), (6, 5), (-7.5, -4), (3, -8), (-5, 7.25)] {
                XCTAssertTrue(stack.add(try frame(of: scene, x: x, y: y, width: width, height: height)))
            }
            let photo = try image(try XCTUnwrap(stack.photo(turnedBy: 0))), bytes = try pixels(photo)
            func grey(_ x: Int, _ y: Int) -> Double { Double(bytes[(y * photo.width + x) * 4 + 1]) }
            for depth in 0..<6 {
                let (right, bottom) = (photo.width - 1 - depth, photo.height - 1 - depth)
                for (x, y) in [(depth, 20), (right, 20), (20, depth), (20, bottom), (depth, depth), (right, bottom)] {
                    XCTAssertEqual(grey(x, y), 153, accuracy: 3, "\(width)x\(height) at \(x), \(y)")
                }
            }
        }
    }

    /// A light that goes by is a trail, and each place it was in is as bright as its share of the time.
    func testWhatMovesLeavesATrail() throws {
        let scene = try scene(contrast: 0.12)
        func lamp(_ step: Int) -> CIImage { CIImage(color: .white).cropped(to: CGRect(x: 300 + step * 120, y: 500, width: 120, height: 60)) }
        let stack = try XCTUnwrap(YapLongExposureStack(like: frame(of: scene)))
        for step in 0..<10 { XCTAssertTrue(stack.add(try frame(of: scene, over: lamp(step)))) }
        let (trail, plain) = (try pixels(image(try XCTUnwrap(stack.photo(turnedBy: 0)))), try pixels(image(frame(of: scene))))
        for step in 0..<10 {
            // The middle of where it was, in rows from the top.
            let index = ((1_080 - 530) * 1_920 + 360 + step * 120) * 4 + 1
            func light(_ byte: UInt8) -> Double {
                let value = Double(byte) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            XCTAssertEqual(light(trail[index]), light(plain[index]) * 0.9 + 0.1, accuracy: 0.02, "step \(step): averaged as light")
        }
    }

    func testAFrameThatMovedTooFarChangesNothing() throws {
        let scene = try scene()
        let stack = try XCTUnwrap(YapLongExposureStack(like: frame(of: scene)))
        XCTAssertNil(stack.photo(turnedBy: 0))
        XCTAssertNil(stack.preview())
        XCTAssertTrue(stack.add(try frame(of: scene)))
        let before = try XCTUnwrap(stack.photo(turnedBy: 0))
        XCTAssertFalse(stack.add(try frame(of: scene, x: 200)))
        XCTAssertEqual(stack.count, 1)
        XCTAssertEqual(stack.photo(turnedBy: 0), before)
    }

    /// Too narrow for anything to be laid on it: not one frame is taken for the first.
    func testAFrameThatNothingCanBeLaidOnIsNotTheFirst() throws {
        let narrow = try frame(of: scene(), width: 1_920, height: 100)
        let stack = try XCTUnwrap(YapLongExposureStack(like: narrow))
        for _ in 0..<2 { XCTAssertFalse(stack.add(narrow)) }
        XCTAssertEqual(stack.count, 0)
        XCTAssertNil(stack.preview())
        XCTAssertNil(stack.photo(turnedBy: 0))
    }

    func testThePhotoIsUprightAndCarriesNothingButPixels() throws {
        let scene = try scene()
        // Red at the top left of the frame, as the sensor lies.
        let corner = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 1_000, width: 80, height: 80))
        let stack = try XCTUnwrap(YapLongExposureStack(like: frame(of: scene, over: corner)))
        XCTAssertTrue(stack.add(try frame(of: scene, over: corner)))
        for (angle, isRight, isBottom) in [(0.0, false, false), (90, true, false), (180, true, true), (270, false, true), (450, true, false)] {
            let data = try XCTUnwrap(stack.photo(turnedBy: angle)), turned = try image(data)
            let isUpright = Int(angle) % 180 == 90
            XCTAssertEqual([turned.width, turned.height], isUpright ? [1_080, 1_920] : [1_920, 1_080], "\(angle)")
            let bytes = try pixels(turned)
            let index = ((isBottom ? turned.height - 20 : 20) * turned.width + (isRight ? turned.width - 20 : 20)) * 4
            XCTAssertGreaterThan(bytes[index], 200, "\(angle)")
            XCTAssertLessThan(bytes[index + 1], 60, "\(angle)")
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
            XCTAssertNil((properties[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal])
        }
    }

    /// A viewfinder that never lets go of a picture does not make memory grow.
    func testThePicturesForTheViewfinderAreSmallAndFew() throws {
        let stack = try XCTUnwrap(YapLongExposureStack(like: frame(of: scene())))
        XCTAssertTrue(stack.add(try frame(of: scene())))
        var held: [CVPixelBuffer] = []
        for _ in 0..<20 { if let next = stack.preview() { held.append(next) } }
        XCTAssertLessThanOrEqual(held.count, 5)
        XCTAssertGreaterThanOrEqual(held.count, 2)
        XCTAssertEqual(CVPixelBufferGetWidth(try XCTUnwrap(held.first)), YapLongExposureStack.previewEdge)
        held = []
        XCTAssertNotNil(stack.preview())
    }

    // MARK: - The Engine and Privacy Lock

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        func change(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
    }

    /// Shows an engine frame after frame on a clock of its own, until it has ended.
    private func expose(
        _ length: YapLongExposureLength = .one, frames: Int = 60, isLocked: @escaping @Sendable () -> Bool = { false },
        each: (Int, YapLongExposureEngine, CVPixelBuffer) throws -> Void = { _, engine, frame in engine.see(frame) }
    ) throws -> (endings: [YapLongExposureEngine.Ending], engine: YapLongExposureEngine) {
        let clock = Box(10.0), endings = Box<[YapLongExposureEngine.Ending]>([])
        let ended = expectation(description: "ended")
        let engine = YapLongExposureEngine(length: length, pressure: .nominal, angle: 90, isLocked: isLocked, now: { clock.value }) { ending in
            endings.change { $0.append(ending) }
            ended.fulfill()
        }
        let frame = try frame(of: scene(), width: 240, height: 136)
        for index in 0..<frames where endings.value.isEmpty {
            clock.value = 10.3 + Double(index) / 30
            let before = engine.frames
            try each(index, engine, frame)
            // The camera shows it again until the engine is done with the one before.
            let deadline = Date().addingTimeInterval(5)
            while endings.value.isEmpty, engine.frames == before, index < length.rawValue * 30, Date() < deadline {
                usleep(200)
                engine.see(frame)
            }
        }
        if endings.value.isEmpty { engine.finish() }
        wait(for: [ended], timeout: 10)
        return (endings.value, engine)
    }

    func testAnExposureEndsWithOnePhotoAndNothingLeftToShow() throws {
        let sawPreview = Box(false)
        let (endings, engine) = try expose(each: { _, engine, frame in
            if engine.preview != nil { sawPreview.value = true }
            engine.see(frame)
        })
        XCTAssertEqual(endings.count, 1)
        guard case .photo(let data, let isShort)? = endings.first else { return XCTFail("\(endings)") }
        XCTAssertFalse(isShort)
        XCTAssertTrue(sawPreview.value, "it can be seen as it grows")
        XCTAssertEqual(engine.frames.kept, 30)
        let photo = try image(data)
        XCTAssertEqual([photo.width, photo.height], [136, 240])
        XCTAssertNil(engine.preview)
        engine.cancel()
        engine.finish()
    }

    /// The app's camera holds the engine, and what is told of the end holds the camera.
    func testOnceItHasEndedItHoldsOnToNobody() throws {
        final class Listener { var endings: [YapLongExposureEngine.Ending] = [] }
        for isCancelled in [true, false] {
            weak var gone: Listener?
            let ended = expectation(description: "ended")
            let engine = autoreleasepool { () -> YapLongExposureEngine in
                let listener = Listener()
                gone = listener
                let engine = YapLongExposureEngine(length: .one, pressure: .nominal, angle: 0, isLocked: { false }) { ending in
                    listener.endings.append(ending)
                    ended.fulfill()
                }
                XCTAssertFalse(engine.hasEnded)
                return engine
            }
            XCTAssertNotNil(gone)
            if isCancelled { engine.cancel() } else { engine.finish() }
            wait(for: [ended], timeout: 10)
            XCTAssertTrue(engine.hasEnded)
            let deadline = Date().addingTimeInterval(5)
            while gone != nil, Date() < deadline { usleep(1_000) }
            XCTAssertNil(gone, "cancelled: \(isCancelled)")
            engine.cancel()
        }
    }

    func testNoFramesIsNoPhoto() throws {
        XCTAssertEqual(try expose(frames: 0).endings, [.nothing])
    }

    func testCalledOffItShowsNothingFromThatLineOn() throws {
        let (endings, engine) = try expose(each: { index, engine, frame in
            engine.see(frame)
            guard index == 12 else { return }
            engine.cancel()
            XCTAssertNil(engine.preview)
            engine.see(frame)
            engine.finish()
        })
        XCTAssertEqual(endings, [.cancelled])
        XCTAssertNil(engine.preview)
    }

    func testTheLockLeavesNothingWheneverItComesOn() throws {
        // Before the first frame.
        let (first, engine) = try expose(isLocked: { true })
        XCTAssertEqual(first, [.cancelled])
        XCTAssertNil(engine.preview)
        XCTAssertEqual(engine.frames.kept, 0)
        // In the middle, and nobody has told the engine.
        let isOn = Box(false)
        let middle = try expose(isLocked: { isOn.value }) { index, engine, frame in
            if index == 9 { isOn.value = true }
            engine.see(frame)
        }
        XCTAssertEqual(middle.endings, [.cancelled])
        XCTAssertLessThanOrEqual(middle.engine.frames.kept, 9, "not one more frame")
        XCTAssertNil(middle.engine.preview)
        // While a frame is being added: it is asked before each, and again before what it adds is shown.
        let asked = Box(0)
        let within = try expose(isLocked: {
            asked.change { $0 += 1 }
            return asked.value >= 8
        })
        XCTAssertEqual(within.endings, [.cancelled])
        XCTAssertEqual(asked.value, 8)
        XCTAssertEqual(within.engine.frames.kept, 3, "the fourth is not counted, and not shown")
        XCTAssertNil(within.engine.preview)
        // After the last frame: it is asked again before the photo is made, and once more after it.
        for late in 1...2 {
            let asked = Box(0), isEnding = Box(false)
            let end = try expose(frames: 5, isLocked: {
                guard isEnding.value else { return false }
                asked.change { $0 += 1 }
                return asked.value >= late
            }) { index, engine, frame in
                engine.see(frame)
                guard index == 4 else { return }
                while engine.frames.kept < 5 { usleep(200) }
                isEnding.value = true
            }
            XCTAssertEqual(end.endings, [.cancelled], "asked \(late)")
            XCTAssertEqual(asked.value, late)
        }
    }

    /// The question the app hands the engine: settings that cannot be read are locked.
    func testTheSavedLockFailsClosed() throws {
        let suite = "yap-exposure-\(UUID().uuidString)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: folder)
            saved.removePersistentDomain(forName: suite)
        }
        let store = YapSharedStore(customContainerURL: folder, customDefaults: saved, enableDarwinNotifications: false)
        let isLocked: @Sendable () -> Bool = { !store.isPrivacyLockConfirmedOff() }
        XCTAssertEqual(try expose(isLocked: isLocked).endings, [.cancelled], "nothing saved says nothing")
        XCTAssertTrue(store.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        guard case .photo? = try expose(isLocked: isLocked).endings.first else { return XCTFail("it is off") }
        let other = YapSharedStore(customContainerURL: folder, customDefaults: saved, enableDarwinNotifications: false)
        XCTAssertTrue(other.saveSettings(YapSettings(privacyLockEnabled: true)))
        XCTAssertEqual(try expose(isLocked: isLocked).endings, [.cancelled])
        XCTAssertTrue(other.saveSettings(YapSettings(privacyLockEnabled: false), explicitUnlock: true))
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
            try Data("{ not settings".utf8).write(to: file)
        }
        XCTAssertEqual(try expose(isLocked: isLocked).endings, [.cancelled], "damaged settings are locked")
    }
}
