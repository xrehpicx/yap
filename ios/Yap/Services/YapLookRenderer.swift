import AVFoundation
import Combine
import CoreGraphics
import CoreImage
import Foundation
import YapCore

/// Draws a picture or a clip in a look (`YapDayLook`). Everything here ends on the screen or in a
/// copy that is shared: no file Yap keeps is ever written from it, and no text is read from it.
///
/// In the app and nowhere else: the extensions link YapCore, which has the recipe and the table and
/// none of the drawing.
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

    /// The filter for a look. A new one each time: a filter is not to be shared between threads.
    private static func filter(_ look: YapLookRecipe, _ space: CGColorSpace?) -> CIFilter? {
        guard let space, let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
        filter.setValue(YapDayLook.cubeSide, forKey: "inputCubeDimension")
        filter.setValue(YapDayLook.cubeData(look), forKey: "inputCubeData")
        filter.setValue(space, forKey: "inputColorSpace")
        return filter
    }

    /// `image` in `look`, or as it is without one, and when it cannot be drawn.
    static func image(_ image: CGImage, in look: YapLookRecipe?) -> CGImage {
        guard let look, let space = space(of: image), let filter = filter(look, space) else { return image }
        let source = CIImage(cgImage: image)
        filter.setValue(source, forKey: kCIInputImageKey)
        guard let output = filter.outputImage,
              let drawn = context.createCGImage(output, from: source.extent, format: .RGBA8, colorSpace: space) else { return image }
        return drawn
    }

    /// The JPEG of `image` in `look`, for a copy that leaves Yap.
    static func jpegData(_ image: CGImage, in look: YapLookRecipe) -> Data? {
        YapVisualImageProcessor.jpegData(self.image(image, in: look), quality: 0.92)
    }

    /// Plays a clip in `look`. The movie is not changed: each frame is drawn as it is shown.
    static func composition(for asset: AVAsset, in look: YapLookRecipe) async -> AVVideoComposition? {
        guard let filter = filter(look, CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        // Called for one frame at a time.
        let cube = YapClipCube(filter: filter)
        return try? await AVMutableVideoComposition.videoComposition(with: asset) { request in
            request.finish(with: cube.draw(request.sourceImage), context: nil)
        }
    }
}

private final class YapClipCube: @unchecked Sendable {
    private let lock = NSLock()
    private let filter: CIFilter

    init(filter: CIFilter) {
        self.filter = filter
    }

    func draw(_ frame: CIImage) -> CIImage {
        lock.withLock {
            filter.setValue(frame, forKey: kCIInputImageKey)
            return filter.outputImage ?? frame
        }
    }
}

/// The two switches a look goes by, for everything that draws one. It only says so when one of them
/// has changed, and not with every other setting.
@MainActor
final class YapLookSwitches: ObservableObject {
    static let shared = YapLookSwitches()

    @Published private(set) var rules = YapLookRules(YapSharedStore.shared.loadSettings())
    private var subscription: AnyCancellable?

    func attach(to app: YapAppModel) {
        subscription = app.$settings
            .map { YapLookRules($0) }
            .removeDuplicates()
            .sink { [weak self] rules in
                guard let self, self.rules != rules else { return }
                self.rules = rules
            }
    }
}
