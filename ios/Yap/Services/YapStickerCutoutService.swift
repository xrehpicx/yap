import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
import YapCore

/// "Lift Sticker": Apple Vision finds what stands out in a photo, and it is cut out and drawn on a
/// sticker with a clear edge. All of it on this iPhone, with no Mac and no network.
enum YapStickerCutoutService {
    /// Cuts the subject out of `picture`, keeps it in the vault, and gives Yap Keyboard a copy.
    ///
    /// - Parameter picture: the photo as it is shown. Blocks are in its pixels, and stay black.
    /// Cancelled, it keeps nothing: the page was closed or turned, or the photo got a lock of its own.
    ///
    /// - Parameter isPrivacyLocked: asked before, in between and after.
    static func lift(
        _ picture: CGImage, caption: String?, store: YapSharedStore, isPrivacyLocked: @escaping @Sendable () -> Bool
    ) async throws -> YapStickerLift.Kept {
        let work = Task.detached(priority: .userInitiated) { () throws -> YapStickerLift.Kept in
            let mustStop: @Sendable () -> Bool = { Task.isCancelled || isPrivacyLocked() }
            guard !mustStop() else { throw YapStickerLiftError.privacyLocked }
            let subject = try subject(of: picture)
            guard !mustStop() else { throw YapStickerLiftError.privacyLocked }
            guard let png = sticker(of: subject, side: YapStickerCanvasSpec.maxSide) else { throw YapStickerLiftError.notSaved }
            return try YapStickerLift.keep(
                png, caption: caption, in: YapStickerCutoutVault(containerURL: store.containerURL),
                keyboard: YapCustomStickerStore(containerURL: store.containerURL, isPrivacyLocked: mustStop),
                isPrivacyLocked: mustStop
            ) {
                [384, 256].lazy.compactMap { sticker(of: subject, side: $0) }
                    .first { $0.count <= YapCustomStickerStore.maximumImageBytes }
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Everything in front, cut close, with nothing behind it.
    private static func subject(of picture: CGImage) throws -> CGImage {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: picture, orientation: .up, options: [:])
        try? handler.perform([request])
        guard let found = request.results?.first, !found.allInstances.isEmpty,
              let cut = try? found.generateMaskedImage(ofInstances: found.allInstances, from: handler, croppedToInstancesExtent: true)
        else { throw YapStickerLiftError.nothingToLift }
        let image = CIImage(cvPixelBuffer: cut)
        guard let subject = CIContext(options: [.cacheIntermediates: false]).createCGImage(image, from: image.extent) else {
            throw YapStickerLiftError.nothingToLift
        }
        return subject
    }

    private static func sticker(of subject: CGImage, side: Int) -> Data? {
        guard let layout = YapStickerCanvasSpec(side: side)
            .layout(subjectWidth: Double(subject.width), subjectHeight: Double(subject.height)),
            let canvas = CGContext(
                data: nil, width: layout.canvasWidth, height: layout.canvasHeight, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
        canvas.interpolationQuality = .high
        // The margin is the same on every side, so it does not matter that this counts from the bottom.
        canvas.draw(subject, in: CGRect(
            x: layout.contentX, y: layout.contentY, width: layout.contentWidth, height: layout.contentHeight
        ))
        let data = NSMutableData()
        guard let drawn = canvas.makeImage(),
              let file = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(file, drawn, nil)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }
}
