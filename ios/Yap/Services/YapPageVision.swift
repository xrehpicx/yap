import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import Vision
import YapCore
import YapVision

/// What Apple Vision and Core Image do for a photo, on this iPhone: find the page in it, lay it
/// flat, find the lines and faces a block may be meant for, and paint the blocks.
///
/// In the app alone. Yap Keyboard, the widgets and the locked camera link none of this.
///
/// Everything here is slow enough to be kept off the main thread.
enum YapPageVision {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    /// The longest side a photo is laid flat at. The page is a part of it, and is scaled down to
    /// what Yap keeps afterwards.
    static let workingEdge = 4_032

    // MARK: Finding the Page

    /// A quick look at one frame of the viewfinder. Its corners are named as the frame lies in
    /// memory, which is on its side when the iPhone is upright.
    static func page(inFrame buffer: CVPixelBuffer) -> YapPageQuad? {
        let request = rectangles()
        try? VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:]).perform([request])
        return best(
            request.results ?? [],
            width: Double(CVPixelBufferGetWidth(buffer)), height: Double(CVPixelBufferGetHeight(buffer))
        )
    }

    /// The page in a photo, which is upright. Looked for again, and not taken from the
    /// viewfinder: the hand has moved since, and the photo shows more than the screen did.
    static func page(in image: CGImage) async -> YapPageQuad? {
        let width = Double(image.width), height = Double(image.height)
        // From iOS 26 the system's own document detector finds a page with a hand over one edge.
        if #available(iOS 26.0, *),
           let found = try? await DetectDocumentSegmentationRequest().perform(on: image), found.confidence > 0.7 {
            let quad = YapPageQuad(
                topLeft: flipped(found.topLeft.cgPoint), topRight: flipped(found.topRight.cgPoint),
                bottomRight: flipped(found.bottomRight.cgPoint), bottomLeft: flipped(found.bottomLeft.cgPoint)
            )
            if quad.isPlausiblePage(imageWidth: width, imageHeight: height) { return quad }
        }
        let request = rectangles()
        try? VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]).perform([request])
        return best(request.results ?? [], width: width, height: height)
    }

    private static func rectangles() -> VNDetectRectanglesRequest {
        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.4
        request.maximumAspectRatio = 1
        request.minimumSize = 0.3
        request.minimumConfidence = 0.65
        request.quadratureTolerance = 28
        request.maximumObservations = 4
        return request
    }

    /// The largest that can be a page: a slide with a box on it is the slide.
    private static func best(_ found: [VNRectangleObservation], width: Double, height: Double) -> YapPageQuad? {
        found
            .map {
                YapPageQuad(
                    topLeft: flipped($0.topLeft), topRight: flipped($0.topRight),
                    bottomRight: flipped($0.bottomRight), bottomLeft: flipped($0.bottomLeft)
                )
            }
            .filter { $0.isPlausiblePage(imageWidth: width, imageHeight: height) }
            .max { $0.area < $1.area }
    }

    /// Vision counts from the bottom left.
    private static func flipped(_ point: CGPoint) -> YapPagePoint {
        YapPagePoint(x: Double(point.x), y: 1 - Double(point.y))
    }

    // MARK: Laying It Flat

    static func flatten(_ image: CGImage, to quad: YapPageQuad) -> CGImage? {
        let input = CIImage(cgImage: image)
        let size = input.extent.size
        func corner(_ point: YapPagePoint) -> CGPoint {
            CGPoint(x: point.x * size.width, y: (1 - point.y) * size.height)
        }
        let filter = CIFilter.perspectiveCorrection()
        filter.inputImage = input
        filter.topLeft = corner(quad.topLeft)
        filter.topRight = corner(quad.topRight)
        filter.bottomRight = corner(quad.bottomRight)
        filter.bottomLeft = corner(quad.bottomLeft)
        guard let output = filter.outputImage, !output.extent.isInfinite, output.extent.width >= 64, output.extent.height >= 64 else {
            return nil
        }
        return context.createCGImage(output, from: output.extent.integral)
    }

    // MARK: Lines and Faces

    /// Every line of text in a photo, and the faces when they are asked for, with where they
    /// are. Origin at the top left.
    static func targets(in image: CGImage, faces: Bool) -> [YapRedactionTarget] {
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = true
        let people = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        // One at a time: faces that cannot be looked for do not cost the text.
        try? handler.perform([text])
        if faces { try? handler.perform([people]) }
        func rect(_ box: CGRect) -> YapRedactionRect {
            YapRedactionRect(x: Double(box.minX), y: 1 - Double(box.maxY), width: Double(box.width), height: Double(box.height))
        }
        let lines = (text.results ?? []).compactMap { found -> YapRedactionTarget? in
            guard let words = found.topCandidates(1).first?.string, !words.isEmpty else { return nil }
            return YapRedactionTarget(kind: .text, rect: rect(found.boundingBox), text: words)
        }
        return lines + (people.results ?? []).map { YapRedactionTarget(kind: .face, rect: rect($0.boundingBox)) }
    }

    // MARK: Blocks

    /// The photo with opaque black where the blocks are. Not a blur and not a mosaic: there is
    /// nothing under it to be worked back to. `nil` when it could not be painted, and then
    /// nothing is kept.
    static func paint(_ recipe: YapRedactionRecipe, on image: CGImage) -> CGImage? {
        guard let canvas = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        canvas.setBlendMode(.copy)
        canvas.setShouldAntialias(false)
        canvas.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in recipe.rects {
            guard let block = rect.pixels(width: image.width, height: image.height) else { continue }
            // The canvas counts from the bottom.
            canvas.fill(CGRect(x: block.x, y: image.height - block.y - block.height, width: block.width, height: block.height))
        }
        return canvas.makeImage()
    }

    /// The photo in coarse squares, for the editor to show through the blocks while they are
    /// being placed. Only ever on screen.
    static func mosaic(_ image: CGImage) -> CGImage? {
        let input = CIImage(cgImage: image)
        let filter = CIFilter.pixellate()
        filter.inputImage = input.clampedToExtent()
        filter.scale = Float(max(12, max(image.width, image.height) / 44))
        filter.center = .zero
        return filter.outputImage.flatMap { context.createCGImage($0, from: input.extent) }
    }
}
