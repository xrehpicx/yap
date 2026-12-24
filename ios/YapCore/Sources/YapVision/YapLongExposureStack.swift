import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import YapCore

/// The average of a long exposure's frames, each laid on the first (`YapFrameAligner`) before it counts.
///
/// There are two buffers and never a third, made with the first frame: the average so far, and the one
/// the next average is drawn into. No frame is held on to. Light is averaged as light is, and not as it
/// is written in a picture, so that a lamp that goes by leaves a line as bright as it was.
///
/// Used on one queue at a time.
final class YapLongExposureStack {
    /// More than what a screen or a photo can show is kept until the end.
    private static let light = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private static let grey = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
    static let previewEdge = 960

    let width: Int
    let height: Int
    private(set) var count = 0

    private let context: CIContext
    /// The frames' own colours, for the photo.
    private let space: CGColorSpace
    private var mean: CVPixelBuffer
    private var next: CVPixelBuffer
    private let small: CVPixelBuffer
    private let previews: CVPixelBufferPool
    private var aligner: YapFrameAligner?

    /// - Parameter frame: the first one, for its size. It is not added.
    init?(like frame: CVPixelBuffer) {
        guard let size = YapLongExposurePolicy.size(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame)),
              YapLongExposurePolicy.bufferBytes(width: size.width, height: size.height) <= YapLongExposurePolicy.maximumBufferBytes,
              let mean = Self.buffer(size, kCVPixelFormatType_64RGBAHalf), let next = Self.buffer(size, kCVPixelFormatType_64RGBAHalf),
              let small = Self.buffer(Self.fitted(size, into: YapFrameAligner.longEdge), kCVPixelFormatType_OneComponent8),
              let previews = Self.pool(Self.fitted(size, into: Self.previewEdge)) else { return nil }
        (width, height) = size
        (self.mean, self.next, self.small, self.previews) = (mean, next, small, previews)
        space = Self.photoSpace(of: CIImage(cvPixelBuffer: frame).colorSpace)
        context = CIContext(options: [.workingColorSpace: Self.light, .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
    }

    /// Adds a frame to the average, or leaves it out: `false` when it lies too far from the first, or when
    /// nothing could be laid on it as the first.
    func add(_ frame: CVPixelBuffer) -> Bool {
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        let picture = Self.scaled(CIImage(cvPixelBuffer: frame), to: whole.size)
        guard let plane = luma(of: picture) else { return false }
        guard let aligner else {
            // Everything after it is laid on this one.
            guard let aligner = YapFrameAligner(reference: plane) else { return false }
            self.aligner = aligner
            context.render(picture, to: mean, bounds: whole, colorSpace: Self.light)
            count = 1
            return true
        }
        guard let shift = aligner.shift(of: plane)?.scaled(x: Double(width) / Double(plane.width), y: Double(height) / Double(plane.height)) else {
            return false
        }
        let average = CIImage(cvPixelBuffer: mean, options: [.colorSpace: Self.light])
        // Back by as much as it has moved. Core Image counts up, and the rows of a frame go down. Where it
        // has nothing to say, at an edge, the average so far stands in for it.
        let laid = picture
            .transformed(by: CGAffineTransform(translationX: -shift.x, y: shift.y))
            .composited(over: average)
        let mixed = average.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: laid, kCIInputTimeKey: YapLongExposurePolicy.weight(ofFrame: count + 1)
        ])
        context.render(mixed.cropped(to: whole), to: next, bounds: whole, colorSpace: Self.light)
        swap(&mean, &next)
        count += 1
        return true
    }

    /// The average so far, small, for the viewfinder. A copy: the average is drawn over while this is shown.
    func preview() -> CVPixelBuffer? {
        guard count > 0 else { return nil }
        var made: CVPixelBuffer?
        // A viewfinder that is behind gets no further one, and memory does not grow.
        CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, previews, [kCVPixelBufferPoolAllocationThresholdKey: 4] as CFDictionary, &made)
        guard let made else { return nil }
        let size = CGSize(width: CVPixelBufferGetWidth(made), height: CVPixelBufferGetHeight(made))
        let picture = Self.scaled(CIImage(cvPixelBuffer: mean, options: [.colorSpace: Self.light]), to: size)
        CVBufferSetAttachment(made, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        context.render(picture, to: made, bounds: CGRect(origin: .zero, size: size), colorSpace: space)
        return made
    }

    /// The photo: upright, and nothing but its pixels. Not packed, since it is read again at once.
    func photo(turnedBy angle: CGFloat) -> Data? {
        guard count > 0 else { return nil }
        let picture = CIImage(cvPixelBuffer: mean, options: [.colorSpace: Self.light]).yapTurned(clockwise: angle)
        guard let image = context.createCGImage(picture, from: picture.extent, format: .RGBX8, colorSpace: space) else { return nil }
        let data = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(file, image, nil)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }

    // MARK: Steps

    private func luma(of picture: CIImage) -> YapLumaPlane? {
        let (width, height) = (CVPixelBufferGetWidth(small), CVPixelBufferGetHeight(small))
        let size = CGSize(width: width, height: height)
        context.render(Self.scaled(picture, to: size), to: small, bounds: CGRect(origin: .zero, size: size), colorSpace: Self.grey)
        CVPixelBufferLockBaseAddress(small, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(small, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(small) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(small)
        let pixels = [UInt8](unsafeUninitializedCapacity: width * height) { out, count in
            for y in 0..<height {
                memcpy(out.baseAddress! + y * width, base + y * row, width)
            }
            count = width * height
        }
        return YapLumaPlane(width: width, height: height, pixels: pixels)
    }

    /// Exactly this large, from the corner at nothing.
    private static func scaled(_ image: CIImage, to size: CGSize) -> CIImage {
        guard image.extent.size != size, image.extent.width > 0, image.extent.height > 0 else { return image }
        let (x, y) = (size.width / image.extent.width, size.height / image.extent.height)
        let whole = CGRect(origin: .zero, size: size)
        // Its edge goes on for ever, so that nothing dark is mixed into it.
        return image.clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: y, kCIInputAspectRatioKey: x / y])
            .cropped(to: whole)
    }

    private static func fitted(_ size: (width: Int, height: Int), into edge: Int) -> (width: Int, height: Int) {
        let scale = min(1, Double(edge) / Double(max(size.width, size.height)))
        return (max(2, Int((Double(size.width) * scale).rounded())), max(2, Int((Double(size.height) * scale).rounded())))
    }

    private static func attributes(_ size: (width: Int, height: Int), _ format: OSType) -> CFDictionary {
        [
            kCVPixelBufferWidthKey: size.width, kCVPixelBufferHeightKey: size.height, kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true
        ] as CFDictionary
    }

    private static func buffer(_ size: (width: Int, height: Int), _ format: OSType) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, size.width, size.height, format, attributes(size, format), &made)
        return made
    }

    private static func pool(_ size: (width: Int, height: Int)) -> CVPixelBufferPool? {
        var made: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes(size, kCVPixelFormatType_32BGRA), &made)
        return made
    }

    /// Wide colours stay wide.
    private static func photoSpace(of space: CGColorSpace?) -> CGColorSpace {
        let isWide = space.map { $0.isWideGamutRGB } ?? false
        return CGColorSpace(name: isWide ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
    }
}

extension CIImage {
    /// A frame of the camera lies as the sensor does. Turned by a quarter, a half or three.
    public func yapTurned(clockwise angle: CGFloat) -> CIImage {
        guard angle.isFinite else { return self }
        switch (Int(angle.rounded()) % 360 + 360) % 360 {
        case 90: return oriented(.right)
        case 180: return oriented(.down)
        case 270: return oriented(.left)
        default: return self
        }
    }
}
