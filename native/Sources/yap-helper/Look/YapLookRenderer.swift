import CoreGraphics
import CoreImage
import Foundation

/// Draws a picture in a look (`YapDayLook`). What comes out goes to the screen, the pasteboard or
/// a file the user asked for: a photo's own file is never written from it, and no text is read
/// from it.
enum YapLookRenderer {
    /// Safe to use from any thread, and costly to make. It keeps nothing of what it has drawn.
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The table is of the picture's own colours: one from an iPhone has more of them than sRGB, and
    /// would lose the strongest in it. Anything that is not plain red, green and blue goes by sRGB.
    private static func space(of image: CGImage) -> CGColorSpace? {
        if let own = image.colorSpace, own.model == .rgb, !CGColorSpaceUsesExtendedRange(own),
           !CGColorSpaceUsesITUR_2100TF(own) { return own }
        return CGColorSpace(name: CGColorSpace.sRGB)
    }

    /// `image` in `look`, or as it is without one, and when it cannot be drawn.
    static func image(_ image: CGImage, in look: YapLookRecipe?) -> CGImage {
        guard let look, let space = space(of: image), let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return image }
        let source = CIImage(cgImage: image)
        filter.setValue(YapDayLook.cubeSide, forKey: "inputCubeDimension")
        filter.setValue(YapDayLook.cubeData(look), forKey: "inputCubeData")
        filter.setValue(space, forKey: "inputColorSpace")
        filter.setValue(source, forKey: kCIInputImageKey)
        guard let output = filter.outputImage,
              let drawn = context.createCGImage(output, from: source.extent, format: .RGBA8, colorSpace: space)
        else { return image }
        return drawn
    }
}

extension AmbientSyncedPhoto {
    /// How it is shown. Nil for a photo that came without a look.
    ///
    /// The iPhone says whether there is something written on it. `words` are what is known to be
    /// written on a locked photo that is open, whose own record has none.
    func lookState(words: String? = nil) -> YapLookState? {
        look.map { YapLookBypass.state(of: $0, isDocument: isDocument($0, words: words)) }
    }

    /// What can be chosen for it.
    func lookOptions(words: String? = nil) -> [YapLookState] {
        look.map { YapLookBypass.options(for: $0, isDocument: isDocument($0, words: words)) } ?? []
    }

    private func isDocument(_ look: YapLookRecipe, words: String?) -> Bool {
        let text = (words ?? ocrText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return look.isDocument ?? YapLookBypass.isDocument(kind: kind.rawValue, hasText: !text.isEmpty)
    }

    /// The look to draw it in, or nil to draw it as it is.
    func drawnLook(words: String? = nil) -> YapLookRecipe? {
        guard case .look = lookState(words: words) else { return nil }
        return look
    }
}
