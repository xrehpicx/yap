import SwiftUI
import YapCore

/// Glass: no housing. The lenses in a glass capsule, the surfaces as words with the one in use in
/// the middle, and under them the last capture, a ring shutter and Flip, straight on the picture.
struct YapCameraGlassDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            if !state.lenses.isEmpty { YapCameraZoomed { lenses } }
            words
            HStack(spacing: 0) {
                YapCameraLastCapture(
                    state: state, action: actions.openLast, width: 48, height: 48, radius: 24, shape: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.3), lineWidth: 1).allowsHitTesting(false))
                    .frame(maxWidth: .infinity)
                shutter
                YapCameraFlipKey(state: state, actions: actions) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(state.isBackCamera ? .white : YapDeckInk.orange)
                        .frame(width: 48, height: 48)
                        .yapCameraGlass(in: Circle(), isPlain: state.isOnStage)
                        .contentShape(Circle())
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: 460)
        .padding(.top, 18)
        .padding(.bottom, max(state.bottomInset - 2, 14))
        .frame(maxWidth: .infinity)
        .yapCameraFlat(isOn: state.isOnStage)
        .background {
            // Enough shade for white on a white wall, and nothing to see the edge of.
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.34), location: 0.4),
                    .init(color: .black.opacity(0.62), location: 1)
                ],
                startPoint: .top, endPoint: .bottom)
            .padding(.top, -40)
            .ignoresSafeArea(.container, edges: .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var lenses: some View {
        HStack(spacing: 4) {
            ForEach(state.lenses) { option in
                YapCameraLensKey(state: state, actions: actions, option: option) { isActive, label in
                    Text(label)
                        .font(.system(size: isActive ? 13 : 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(isActive ? YapDeckInk.orange : .white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .frame(width: isActive ? 38 : 30, height: isActive ? 38 : 30)
                        .background(Color.black.opacity(isActive ? 0.5 : 0.34), in: Circle())
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 4)
        .yapCameraGlass(in: Capsule(), isPlain: state.isOnStage)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: state.activeLensID)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_lens_picker")
    }

    /// Each as wide as the next, so that the one in use can stand in the middle.
    private var words: some View {
        let width: CGFloat = 78
        let count = CGFloat(state.canScanPages ? 3 : 2)
        let selected = state.isOnPages ? count - 1 : CGFloat(YapCameraSurface.allCases.firstIndex(of: state.surface) ?? 0)
        return YapCameraSurfaceKeys(state: state, actions: actions, spacing: 0) { title, _, isSelected in
            Text(title.uppercased())
                .font(.system(size: 13, weight: isSelected ? .bold : .medium))
                .kerning(0.5)
                .foregroundStyle(isSelected ? YapDeckInk.orange : .white)
                .shadow(color: .black.opacity(0.4), radius: 3)
                .lineLimit(1)
                .frame(width: width, height: 26)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
                .padding(.vertical, -9)
        }
        .offset(x: ((count - 1) / 2 - selected) * width)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: selected)
        .opacity(state.isRecording ? 0 : 1)
    }

    private var shutter: some View {
        YapCameraShutter(state: state, actions: actions, ring: 76) {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 4).opacity(state.isRecording ? 0 : 1)
                RoundedRectangle(cornerRadius: state.isRecording ? 7 : 32, style: .continuous)
                    .fill(state.isRecording ? YapDeckInk.red : .white)
                    .frame(width: state.isRecording ? 30 : 64, height: state.isRecording ? 30 : 64)
                    .scaleEffect(state.isBusy ? 0.92 : 1)
            }
            .frame(width: 78, height: 78)
            .background(Color.black.opacity(0.22), in: Circle())
            .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.8), value: state.isRecording)
            .animation(.easeOut(duration: 0.12), value: state.isBusy)
        }
    }
}
