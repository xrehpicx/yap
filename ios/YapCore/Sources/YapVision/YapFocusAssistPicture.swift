import CoreGraphics
import CoreImage
import Foundation
import YapCore

/// Peaking and zebras for a frame of the viewfinder, with nothing where there is nothing to say, to be laid
/// over the picture. With the filters iOS has, on a small copy.
///
/// Drawn in a context that works in sRGB as it is written, which the thresholds are in.
public enum YapFocusAssistPicture {
    /// Yap's orange, which few things in front of a camera are.
    static let peak = CIColor(red: 1, green: 0x5A / 255, blue: 0x1F / 255)
    static let zebra = CIColor(red: 0, green: 0, blue: 0, alpha: 0.82)
    static let zebraWidth = 5.0

    public static func draw(_ assist: YapFocusAssist, over frame: CIImage) -> CIImage {
        let small = reduced(frame)
        let whole = small.extent
        var drawn = CIImage(color: .clear).cropped(to: whole)
        guard assist.isAnything, !whole.isEmpty, !whole.isInfinite else { return drawn }
        let part = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        let light = small.clampedToExtent().applyingFilter("CIColorMatrix", parameters: ["inputRVector": part, "inputGVector": part, "inputBVector": part])
        if assist.showsZebras {
            let stripes = CIFilter(name: "CIStripesGenerator", parameters: [
                "inputColor0": zebra, "inputColor1": CIColor.clear, "inputWidth": zebraWidth, "inputSharpness": 1
            ])?.outputImage?.transformed(by: CGAffineTransform(rotationAngle: .pi / 4))
            if let stripes { drawn = laid(stripes, where: light, isOver: assist.thresholds.clip, on: drawn, whole) }
        }
        if assist.showsPeaks {
            let edges = light.applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 1])
            drawn = laid(CIImage(color: peak), where: edges, isOver: assist.thresholds.edge, on: drawn, whole)
        }
        return drawn.cropped(to: whole)
    }

    /// The middle of a frame and nothing else, for the loupe.
    public static func middle(of frame: CIImage, side: CGFloat) -> CIImage {
        let whole = frame.extent
        return frame.cropped(to: CGRect(x: whole.midX - side / 2, y: whole.midY - side / 2, width: side, height: side).integral.intersection(whole))
    }

    private static func laid(_ paint: CIImage, where picture: CIImage, isOver threshold: Double, on under: CIImage, _ whole: CGRect) -> CIImage {
        let mask = picture.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": threshold]).cropped(to: whole)
        return paint.cropped(to: whole).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: under, kCIInputMaskImageKey: mask
        ])
    }

    private static func reduced(_ frame: CIImage) -> CIImage {
        let longest = max(frame.extent.width, frame.extent.height)
        guard longest > CGFloat(YapFocusAssistPolicy.longEdge) else { return frame }
        let scale = CGFloat(YapFocusAssistPolicy.longEdge) / longest
        return frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }
}
