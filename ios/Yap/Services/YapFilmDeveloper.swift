import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import YapCore

/// What a photo is to become, settled as the shutter is pressed.
struct YapFilmOrder: Equatable, Sendable {
    /// The recipe that is chosen. `nil` without one.
    var recipe: YapFilmRecipe?
    var isNatural = false
    var ratio = YapCameraAspectRatio.native
    /// What the viewfinder showed, for the lines.
    var viewport: YapFramelineViewport

    /// The photo is to be other than the camera takes it.
    var isAnything: Bool { recipe != nil || isNatural || ratio != .native }
}

/// Puts a film recipe, Natural and the shape into a photo from the shutter, before Yap keeps it.
///
/// What comes out is as large as what is kept, so that nothing scales the grain away afterwards, and is
/// upright pixels and nothing else: where and when the photo was taken are not in it.
///
/// Not `YapLookRenderer`, which draws the day's look on the screen and changes no photo.
enum YapFilmDeveloper {
    /// Colours are worked on as they are written in the file, which is what the tables are made for.
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let wideSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    /// Made with the first photo that needs it.
    private static let context = CIContext(options: [.workingColorSpace: space, .cacheIntermediates: false])

    /// The photo as ordered, or `nil` when it cannot be done, and then the camera's own is kept.
    ///
    /// - Parameter file: the camera's file.
    /// - Parameter sensor: what the sensor saw, when that was asked for. One that cannot be developed is
    ///   left, and the camera's file is used.
    static func develop(_ file: Data, sensor: Data? = nil, _ order: YapFilmOrder) -> Data? {
        let startedAt = Date()
        // A recipe whose table is gone changes nothing, as the viewfinder shows it.
        let film = order.recipe.flatMap(YapFilmRecipeStore.grade)
        guard film != nil || order.isNatural || order.ratio != .native else { return nil }
        let fromSensor = sensor.flatMap { negative($0, order) }
        guard let (picture, own) = fromSensor ?? positive(file, order) else { return nil }

        // A table made for sRGB is used in it. Without one the photo keeps the colours it has.
        let space = film == nil ? own : self.space
        var drawn = picture
        if order.isNatural { drawn = apply(YapNaturalOpticsPlan.grade, to: drawn, in: space) }
        if let film {
            drawn = apply(film, to: drawn, in: space)
            drawn = grain(film.grain, over: drawn, moved: CGPoint(x: .random(in: 0...4_096), y: .random(in: 0...4_096)))
        }
        guard let image = context.createCGImage(drawn, from: picture.extent, format: .RGBX8, colorSpace: space),
              let data = lossless(image) else { return nil }
        yapLog(.app, "camera.developed", [
            "width": image.width, "height": image.height, "ms": Int(Date().timeIntervalSince(startedAt) * 1000)
        ])
        return data
    }

    // MARK: Steps

    /// How large the photo is to be decoded, for what is inside the lines to be as large as what is kept.
    private static func longEdge(width: Int, height: Int, _ order: YapFilmOrder) -> Int {
        let whole = max(width, height)
        let inside = order.ratio.crop(photoWidth: width, photoHeight: height, viewport: order.viewport).map { max($0.width, $0.height) } ?? Double(whole)
        let scale = Double(YapVisualImageProcessor.maxLongEdge) / max(1, inside)
        return min(whole, Int((Double(whole) * scale).rounded(.down)))
    }

    /// The camera's file, upright, at that size, and cut.
    private static func positive(_ file: Data, _ order: YapFilmOrder) -> (CIImage, CGColorSpace)? {
        guard let source = CGImageSourceCreateWithData(file as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let wide = properties[kCGImagePropertyPixelWidth] as? Int, let high = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        // Lying on its side in the file, it is turned as it is decoded.
        let isTurned = (properties[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        let edge = longEdge(width: isTurned ? high : wide, height: isTurned ? wide : high, order)
        guard let image = YapVisualImageProcessor.decode(file, maxPixel: edge) else { return nil }
        return (cut(CIImage(cgImage: image), order), own(image.colorSpace))
    }

    /// What the sensor saw, with nothing added to it but what it needs to be a picture.
    private static func negative(_ data: Data, _ order: YapFilmOrder) -> (CIImage, CGColorSpace)? {
        guard let filter = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image"),
              let whole = filter.outputImage?.extent, !whole.isInfinite, !whole.isEmpty else { return nil }
        let edge = longEdge(width: Int(whole.width), height: Int(whole.height), order)
        // Never at its full size.
        filter.scaleFactor = Float(Double(edge) / Double(max(whole.width, whole.height)))
        filter.boostAmount = YapNaturalOpticsPlan.Develop.boostAmount
        if filter.isSharpnessSupported { filter.sharpnessAmount = YapNaturalOpticsPlan.Develop.sharpnessAmount }
        if filter.isLensCorrectionSupported { filter.isLensCorrectionEnabled = true }
        guard let picture = filter.outputImage, !picture.extent.isEmpty else { return nil }
        // Rounded, it can come out a pixel larger than what is kept.
        let excess = CGFloat(edge) / max(picture.extent.width, picture.extent.height)
        return (cut(excess < 1 ? picture.transformed(by: CGAffineTransform(scaleX: excess, y: excess)) : picture, order), wideSpace)
    }

    private static func own(_ space: CGColorSpace?) -> CGColorSpace {
        guard let space, space.model == .rgb, !CGColorSpaceUsesExtendedRange(space), !CGColorSpaceUsesITUR_2100TF(space) else { return self.space }
        return space
    }

    /// What is inside the lines, from the corner at nothing.
    private static func cut(_ image: CIImage, _ order: YapFilmOrder) -> CIImage {
        let whole = image.extent.integral.intersection(image.extent.insetBy(dx: -0.001, dy: -0.001))
        let size = CGSize(width: whole.width.rounded(.down), height: whole.height.rounded(.down))
        let part = order.ratio.crop(photoWidth: Int(size.width), photoHeight: Int(size.height), viewport: order.viewport)
        // It is in the middle, so it does not matter which way up the picture counts.
        let frame = part.map { CGRect(x: whole.minX + $0.x, y: whole.minY + $0.y, width: $0.width, height: $0.height) }
            ?? CGRect(origin: whole.origin, size: size)
        return image.cropped(to: frame).transformed(by: CGAffineTransform(translationX: -frame.minX, y: -frame.minY))
    }

    private static func apply(_ grade: YapFilmGrade, to image: CIImage, in space: CGColorSpace) -> CIImage {
        let filter = filter(for: grade, in: space)
        filter.setValue(image, forKey: kCIInputImageKey)
        return filter.outputImage ?? image
    }

    /// Also what the viewfinder is drawn with (`YapFilmStage`).
    static func filter(for grade: YapFilmGrade, in space: CGColorSpace? = nil) -> CIFilter {
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.cubeDimension = Float(grade.side)
        filter.cubeData = grade.table
        filter.colorSpace = space ?? self.space
        return filter
    }

    /// `YapCameraOpticsTests` measures the same steps against the size a photo may have.
    private static func grain(_ amount: Double, over picture: CIImage, moved: CGPoint) -> CIImage {
        let most = min(1, max(0, amount)) * YapFilmGrain.maxAmount
        // The noise is in every channel. The others are multiplied by this one, and it by nothing.
        let noise = CIVector(x: 0, y: 0, z: 0, w: most), middle = 0.5 - most / 2
        guard most > 0, let random = CIFilter(name: "CIRandomGenerator")?.outputImage else { return picture }
        return random
            .transformed(by: CGAffineTransform(translationX: -moved.x.rounded(), y: -moved.y.rounded()))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": noise, "inputGVector": noise, "inputBVector": noise, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: middle, y: middle, z: middle, w: 1)
            ])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: YapFilmGrain.radius])
            .applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: picture])
            .cropped(to: picture.extent)
    }

    /// Not packed: it is read again at once and thrown away.
    private static func lossless(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
