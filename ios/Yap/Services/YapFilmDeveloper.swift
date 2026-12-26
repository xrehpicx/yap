import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UIKit
import YapCore

/// What a photo is to become, settled as the shutter is pressed.
struct YapFilmOrder: Equatable, Sendable {
    /// The recipe that is chosen. `nil` without one.
    var recipe: YapFilmRecipe?
    var isNatural = false
    var ratio = YapCameraAspectRatio.native
    /// Optional archival film rebate or quartz date stamp.
    var rebate = YapFilmRebateStyle.none
    /// Short emulsion code printed in the rebate margin (e.g., `P400`, `800T`).
    var stockCode: String?
    /// Capture timestamp for optional quartz date stamp.
    var capturedAt = Date()
    /// What the viewfinder showed, for the lines.
    var viewport: YapFramelineViewport

    /// The photo is to be other than the camera takes it.
    var isAnything: Bool { recipe != nil || isNatural || ratio != .native || rebate != .none }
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
        guard film != nil || order.isNatural || order.ratio != .native || order.rebate != .none else { return nil }
        let fromSensor = sensor.flatMap { negative($0, order) }
        guard let (picture, own) = fromSensor ?? positive(file, order) else { return nil }

        // A table made for sRGB is used in it. Without one the photo keeps the colours it has.
        let space = film == nil ? own : self.space
        var drawn = picture
        if order.isNatural { drawn = apply(YapNaturalOpticsPlan.grade, to: drawn, in: space) }
        if let film {
            if film.halation > 0.01 {
                drawn = halation(film.halation, over: drawn)
            }
            drawn = apply(film, to: drawn, in: space)
            drawn = grain(film.grain, over: drawn, moved: CGPoint(x: .random(in: 0...4_096), y: .random(in: 0...4_096)))
        }
        guard var image = context.createCGImage(drawn, from: picture.extent, format: .RGBX8, colorSpace: space) else { return nil }
        if order.rebate != .none, let framed = applyRebate(order.rebate, stockCode: order.stockCode, date: order.capturedAt, to: image) {
            image = framed
        }
        guard let data = lossless(image) else { return nil }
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

    /// Warm crimson-orange highlight bloom emulating light bouncing off a film base without remjet backing.
    static func halation(_ amount: Double, over picture: CIImage, radiusScale: Double = 1.0) -> CIImage {
        let strength = min(1, max(0, amount))
        guard strength > 0.01 else { return picture }
        let extent = picture.extent
        let longEdge = max(extent.width, extent.height)
        let blurRadius = max(4.0, longEdge * 0.014 * radiusScale)
        // Isolate specular highlights above ~0.78 luminance and tint warm crimson-orange.
        let gain = 4.2 * strength
        let highlights = picture
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1.05 * gain, y: 0.45 * gain, z: 0.15 * gain, w: 0),
                "inputGVector": CIVector(x: 0.24 * gain, y: 0.12 * gain, z: 0.04 * gain, w: 0),
                "inputBVector": CIVector(x: 0.04 * gain, y: 0.02 * gain, z: 0.01 * gain, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: -1.32 * gain, y: -0.32 * gain, z: -0.06 * gain, w: 0)
            ])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: 0.92, y: 0.34, z: 0.12, w: 1)
            ])
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
            .cropped(to: extent)
        return highlights
            .applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: picture])
            .cropped(to: extent)
    }

    /// Applies an archival 35mm / 120 negative border or quartz data-back date imprint.
    private static func applyRebate(_ style: YapFilmRebateStyle, stockCode: String?, date: Date, to image: CGImage) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard w > 32, h > 32 else { return nil }
        let longEdge = max(w, h)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true

        switch style {
        case .none:
            return nil
        case .dateStamp:
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format)
            let ui = renderer.image { ctx in
                UIImage(cgImage: image).draw(in: CGRect(x: 0, y: 0, width: w, height: h))
                let stamp = YapFilmRebateStyle.quartzDateString(date)
                let fontSize = max(14, longEdge * 0.032)
                let font = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: UIColor(red: 1.0, green: 0.42, blue: 0.12, alpha: 0.92),
                    .kern: fontSize * 0.12
                ]
                let size = (stamp as NSString).size(withAttributes: attrs)
                let margin = longEdge * 0.038
                let origin = CGPoint(x: w - size.width - margin, y: h - size.height - margin * 0.85)
                ctx.cgContext.saveGState()
                ctx.cgContext.setShadow(
                    offset: .zero,
                    blur: max(3, fontSize * 0.28),
                    color: UIColor(red: 1.0, green: 0.26, blue: 0.04, alpha: 0.85).cgColor
                )
                (stamp as NSString).draw(at: origin, withAttributes: attrs)
                ctx.cgContext.restoreGState()
            }
            return ui.cgImage

        case .film35, .medium120:
            let padX = (style == .film35 ? longEdge * 0.032 : longEdge * 0.046).rounded()
            let padY = (style == .film35 ? longEdge * 0.072 : longEdge * 0.046).rounded()
            let canvas = CGSize(width: w + padX * 2, height: h + padY * 2)
            let renderer = UIGraphicsImageRenderer(size: canvas, format: format)
            let ui = renderer.image { ctx in
                let cg = ctx.cgContext
                UIColor(red: 0.055, green: 0.055, blue: 0.058, alpha: 1).setFill()
                cg.fill(CGRect(origin: .zero, size: canvas))

                let photoRect = CGRect(x: padX, y: padY, width: w, height: h)
                UIImage(cgImage: image).draw(in: photoRect)

                // Hairline archival negative gate rim
                UIColor.white.withAlphaComponent(0.10).setStroke()
                cg.setLineWidth(max(1, longEdge * 0.0012))
                cg.stroke(photoRect)

                let code = (stockCode?.isEmpty == false ? stockCode! : "YAP").uppercased()
                let markSize = max(10, padY * (style == .film35 ? 0.24 : 0.34))
                let markFont = UIFont.monospacedSystemFont(ofSize: markSize, weight: .semibold)
                let amber = UIColor(red: 0.92, green: 0.67, blue: 0.30, alpha: 0.82)
                let attrs: [NSAttributedString.Key: Any] = [.font: markFont, .foregroundColor: amber, .kern: markSize * 0.14]

                if style == .film35 {
                    // Subtle 35mm sprocket perforations along top & bottom rebate rails
                    let holeW = padY * 0.34, holeH = padY * 0.42
                    let step = holeW * 2.25
                    let holeColor = UIColor(red: 0.13, green: 0.13, blue: 0.14, alpha: 1)
                    holeColor.setFill()
                    var x = padX + holeW * 0.4
                    while x + holeW < canvas.width - padX {
                        let topHole = UIBezierPath(roundedRect: CGRect(x: x, y: (padY - holeH) * 0.32, width: holeW, height: holeH), cornerRadius: holeW * 0.22)
                        let botHole = UIBezierPath(roundedRect: CGRect(x: x, y: canvas.height - padY + (padY - holeH) * 0.68, width: holeW, height: holeH), cornerRadius: holeW * 0.22)
                        topHole.fill()
                        botHole.fill()
                        x += step
                    }
                    let topText = "YAP \(code) · SAFETY FILM" as NSString
                    let botText = "▲ 24A" as NSString
                    let topSz = topText.size(withAttributes: attrs)
                    let botSz = botText.size(withAttributes: attrs)
                    topText.draw(at: CGPoint(x: padX, y: padY - topSz.height - padY * 0.08), withAttributes: attrs)
                    botText.draw(at: CGPoint(x: canvas.width - padX - botSz.width, y: canvas.height - padY + padY * 0.08), withAttributes: attrs)
                } else {
                    let mark = "YAP 120 · \(code)" as NSString
                    let sz = mark.size(withAttributes: attrs)
                    mark.draw(at: CGPoint(x: padX, y: canvas.height - padY + (padY - sz.height) * 0.5), withAttributes: attrs)
                }
            }
            return ui.cgImage
        }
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
