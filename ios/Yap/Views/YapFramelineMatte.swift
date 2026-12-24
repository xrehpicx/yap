import SwiftUI
import YapCore

/// The lines round what is kept of the picture, and the rest of it darkened. It goes by the same
/// arithmetic the photo is cut with (`YapCameraAspectRatio`).
struct YapFramelineMatte: View {
    let ratio: YapCameraAspectRatio
    let viewport: YapFramelineViewport
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let frame = ratio.frame(in: viewport) {
                let rect = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
                YapFramelineOutside(inside: rect)
                    .fill(Color.black.opacity(0.62), style: FillStyle(eoFill: true))
                Rectangle()
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 1)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .frame(width: viewport.width, height: viewport.height)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: ratio)
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Frame \(ratio.label)")
        .accessibilityHidden(ratio == .native)
        .accessibilityIdentifier("camera_framelines")
    }
}

/// All of the picture but one rectangle.
private struct YapFramelineOutside: Shape {
    var inside: CGRect

    var animatableData: CGRect.AnimatableData {
        get { inside.animatableData }
        set { inside.animatableData = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRect(inside)
        return path
    }
}
