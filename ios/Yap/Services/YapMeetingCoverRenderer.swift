import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import YapCore

/// Turns a cover recipe (`YapMeetingCoverArt`) into pixels.
///
/// Each pass of the recipe is drawn with Core Graphics into a clear square: fills, glows
/// and paths, each with its gradient. Core Image then blurs the pass and lays it over what
/// is there with the pass's blend mode. When every pass is down the whole cover gets what
/// a print would have: a little bloom around its lights, darker corners, and film grain.
///
/// Nothing here knows about meetings, and nothing here can draw a letter or load a
/// picture: a recipe has shapes and colors in it and nothing else.
///
/// A cover takes a few hundred milliseconds and is made off the main thread, once
/// (`YapMeetingArtworkGenerator` keeps the result).
enum YapMeetingCoverRenderer {
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Blends and blurs are done on the sRGB values themselves, as a paint program does:
    /// a screen of two lights looks the way it was composed to.
    private static func makeContext(software: Bool) -> CIContext {
        CIContext(options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull(),
            .useSoftwareRenderer: software,
            .cacheIntermediates: false,
            .priorityRequestLow: true,
        ])
    }

    private static let gpuContext = makeContext(software: false)
    private static let softwareContext = makeContext(software: true)

    /// - Parameter usesGPU: `false` while Yap is in the background, where iOS does not
    ///   let an app use the GPU.
    static func image(
        for recipe: YapMeetingCoverRecipe,
        pixels: Int = YapMeetingCoverArt.pixels,
        usesGPU: Bool = true
    ) -> CGImage? {
        let side = max(64, pixels)
        let extent = CGRect(x: 0, y: 0, width: side, height: side)
        let context = usesGPU ? gpuContext : softwareContext
        guard let canvas = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // A recipe is written in a unit square with its origin at the top left.
        canvas.translateBy(x: 0, y: CGFloat(side))
        canvas.scaleBy(x: CGFloat(side), y: -CGFloat(side))
        canvas.setShouldAntialias(true)
        canvas.setAllowsAntialiasing(true)
        canvas.interpolationQuality = .high

        var cover = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: extent)
        for pass in recipe.passes {
            canvas.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
            for layer in pass.layers {
                draw(layer, in: canvas)
            }
            guard let drawn = canvas.makeImage() else { return nil }
            var image = CIImage(cgImage: drawn, options: [.colorSpace: NSNull()])
            if pass.blur > 0 {
                image = image.clampedToExtent()
                    .applyingGaussianBlur(sigma: pass.blur * Double(side))
                    .cropped(to: extent)
            }
            if pass.opacity < 1 {
                image = image.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(max(0, pass.opacity))),
                ])
            }
            cover = blend(image, over: cover, pass.blend)
            // Flattened as it goes: a chain of forty filters is slower than forty images.
            guard let flat = context.createCGImage(cover, from: extent, format: .RGBA8, colorSpace: colorSpace) else {
                return nil
            }
            cover = CIImage(cgImage: flat, options: [.colorSpace: NSNull()])
        }

        return context.createCGImage(finish(cover, recipe: recipe, side: side), from: extent, format: .RGBA8, colorSpace: colorSpace)
    }

    /// The cover as a JPEG, for the disk: as good as fits in the room there is for each one,
    /// so that as many as are kept hold of do fit (`YapMeetingCoverFiles.maxPictureBytes`).
    static func jpegData(_ image: CGImage, maxBytes: Int = YapMeetingCoverFiles.maxPictureBytes) -> Data? {
        var smallest: Data?
        for quality in [0.9, 0.8, 0.7, 0.55, 0.4] {
            guard let data = jpegData(image, quality: quality) else { return nil }
            if data.count <= maxBytes { return data }
            smallest = data
        }
        return smallest
    }

    private static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: - Compositing

    private static func blend(_ image: CIImage, over background: CIImage, _ mode: YapCoverPass.Blend) -> CIImage {
        let filter: String
        switch mode {
        case .normal: return image.composited(over: background)
        case .screen: filter = "CIScreenBlendMode"
        case .add: filter = "CIAdditionCompositing"
        case .multiply: filter = "CIMultiplyBlendMode"
        case .softLight: filter = "CISoftLightBlendMode"
        case .overlay: filter = "CIOverlayBlendMode"
        case .hardLight: filter = "CIHardLightBlendMode"
        }
        return image.applyingFilter(filter, parameters: [kCIInputBackgroundImageKey: background])
            .cropped(to: background.extent)
    }

    /// What is done to the whole cover once it is composed.
    private static func finish(_ cover: CIImage, recipe: YapMeetingCoverRecipe, side: Int) -> CIImage {
        let extent = cover.extent
        let size = CGFloat(side)

        // Bloom: every light spills a little into what is around it.
        let bloom = cover.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(size) * 0.028)
            .cropped(to: extent)
            .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.2)])
        var image = bloom.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: cover])
            .cropped(to: extent)
        image = image.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.14, kCIInputContrastKey: 1.12, kCIInputBrightnessKey: -0.012,
        ])

        // The corners fall off, the way a lens leaves them.
        let fall = CGFloat(min(1, max(0, recipe.vignette)))
        let vignette = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: size / 2, y: size / 2),
            "inputRadius0": size * 0.42,
            "inputRadius1": size * 0.86,
            "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0.62 * fall),
        ])?.outputImage?.cropped(to: extent)
        if let vignette {
            image = vignette.composited(over: image)
        }

        // Grain: one channel of noise, softened a touch and laid over at the weight of a
        // fast film. Its middle gray leaves the picture as it is.
        let strength = CGFloat(0.07 + 0.08 * min(1, max(0, recipe.grain)))
        let shift = CGAffineTransform(
            translationX: -CGFloat(recipe.grainOffset.x) * 911 - 37, y: -CGFloat(recipe.grainOffset.y) * 877 - 53
        )
        if let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            let grain = noise
                .transformed(by: shift)
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: strength),
                ])
                .applyingGaussianBlur(sigma: Double(size) / 1024 * 0.55)
                .cropped(to: extent)
            image = grain.applyingFilter("CIOverlayBlendMode", parameters: [kCIInputBackgroundImageKey: image])
                .cropped(to: extent)
        }
        return image
    }

    // MARK: - Drawing A Layer

    private static func point(_ point: YapCoverPoint) -> CGPoint {
        CGPoint(x: point.x, y: point.y)
    }

    private static func gradient(_ stops: [YapCoverStop]) -> CGGradient? {
        guard !stops.isEmpty else { return nil }
        var components: [CGFloat] = []
        var locations: [CGFloat] = []
        for stop in stops {
            components += [CGFloat(stop.color.r), CGFloat(stop.color.g), CGFloat(stop.color.b), CGFloat(stop.alpha)]
            locations.append(CGFloat(min(1, max(0, stop.location))))
        }
        return CGGradient(colorSpace: colorSpace, colorComponents: components, locations: locations, count: stops.count)
    }

    private static func draw(_ layer: YapCoverLayer, in canvas: CGContext) {
        guard let gradient = gradient(layer.stops) else { return }
        let extends: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        canvas.saveGState()
        defer { canvas.restoreGState() }
        switch layer.shape {
        case .fill:
            canvas.clip(to: CGRect(x: 0, y: 0, width: 1, height: 1))
            canvas.drawLinearGradient(gradient, start: point(layer.from), end: point(layer.to), options: extends)
        case .glow(let center, let radius):
            canvas.drawRadialGradient(
                gradient, startCenter: point(center), startRadius: 0,
                endCenter: point(center), endRadius: CGFloat(max(0.0001, radius)), options: []
            )
        case .path(let points, let closed, let stroke, let smooth):
            guard points.count >= 2 else { return }
            canvas.addPath(path(points, closed: closed, smooth: smooth))
            if let stroke {
                canvas.setLineWidth(CGFloat(max(0.0004, stroke)))
                canvas.setLineCap(.round)
                canvas.setLineJoin(.round)
                canvas.replacePathWithStrokedPath()
            }
            canvas.clip()
            if layer.from == layer.to {
                // One color all over: the first stop.
                let stop = layer.stops[0]
                canvas.setFillColor(CGColor(
                    colorSpace: colorSpace,
                    components: [CGFloat(stop.color.r), CGFloat(stop.color.g), CGFloat(stop.color.b), CGFloat(stop.alpha)]
                ) ?? CGColor(gray: 0, alpha: 0))
                canvas.fill(CGRect(x: -1, y: -1, width: 3, height: 3))
            } else {
                canvas.drawLinearGradient(gradient, start: point(layer.from), end: point(layer.to), options: extends)
            }
        }
    }

    /// The points joined by straight lines, or by one curve that touches the middle of
    /// each stretch and bends at every point.
    private static func path(_ points: [YapCoverPoint], closed: Bool, smooth: Bool) -> CGPath {
        let path = CGMutablePath()
        let all = points.map(point)
        func middle(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        }
        guard smooth, all.count > 2 else {
            path.addLines(between: all)
            if closed { path.closeSubpath() }
            return path
        }
        if closed {
            path.move(to: middle(all[all.count - 1], all[0]))
            for index in all.indices {
                path.addQuadCurve(to: middle(all[index], all[(index + 1) % all.count]), control: all[index])
            }
            path.closeSubpath()
        } else {
            path.move(to: all[0])
            for index in 1..<(all.count - 1) {
                path.addQuadCurve(to: middle(all[index], all[index + 1]), control: all[index])
            }
            path.addLine(to: all[all.count - 1])
        }
        return path
    }
}
