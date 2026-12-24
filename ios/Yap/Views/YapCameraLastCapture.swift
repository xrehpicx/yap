import SwiftUI
import UIKit
import YapCore

// The app's. The locked camera has one of its own with the same name (`YapLockedCameraPieces`): it has
// nobody's photos but those that were just taken in it.

/// The last photo or clip taken, as a button that opens it. Empty until there is one.
struct YapCameraLastCapture<Shape: InsettableShape>: View {
    let state: YapCameraDeckState
    let action: () -> Void
    let width: CGFloat
    let height: CGFloat
    let radius: CGFloat
    let shape: Shape
    /// How far past the picture a touch still counts, for one smaller than 44 points. It takes no
    /// room, and the photo's page still grows out of the picture alone.
    var touchOutset = EdgeInsets()

    var body: some View {
        if let last = state.last {
            Button(action: action) {
                ZStack {
                    if last.isLocked {
                        // Never the thumbnail, which would still have the photo it was decoded for.
                        YapLockedMomentFace(moment: last, glyph: 13)
                            .frame(width: width, height: height)
                            .transition(.identity)
                    } else {
                        YapDeckVisualThumb(moment: last, width: width, height: height, radius: radius, showsDuration: false)
                            // Another photo, or this one with blocks, is another thumbnail.
                            .id(last.imageFilename)
                            .transition(.identity)
                    }
                }
                .clipShape(shape)
                .yapMediaZoomSource(last.id, group: state.zoomGroup, cornerRadius: radius)
                .contentShape(shape)
                .padding(touchOutset)
                .contentShape(touchOutset == EdgeInsets() ? AnyShape(shape) : AnyShape(Rectangle()))
            }
            .buttonStyle(YapDeckPressStyle())
            .padding(EdgeInsets(
                top: -touchOutset.top, leading: -touchOutset.leading, bottom: -touchOutset.bottom, trailing: -touchOutset.trailing))
            .transition(.identity)
            .accessibilityLabel(last.isVideo ? "Last Clip" : "Last Photo")
            .accessibilityHint("Shows it, with its words, Redact, Lock and Delete")
            .accessibilityIdentifier("camera_last_capture")
        } else if let sample = state.sampleLast {
            Image(uiImage: sample)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height)
                .clipShape(shape)
                .accessibilityHidden(true)
        } else {
            shape
                .fill(state.deck.dark ? Color.white.opacity(0.05) : Color.black.opacity(0.06))
                .frame(width: width, height: height)
                .overlay(
                    Image(systemName: "photo")
                        .font(.system(size: min(width, height) * 0.3, weight: .medium))
                        .foregroundStyle(state.deck.engrave.opacity(0.7))
                )
                .accessibilityHidden(true)
        }
    }
}
