import SwiftUI
import YapCore

/// Lime Grid: a black panel divided by hairlines, a small lime name and a big value in each cell,
/// and one lime disc across four of them.
///
///     0.5 │  1  │  2
///      3  │  5  │ flip
///     LOOK│
///     LAST│  shutter
///     SNAP│SCAN │PAGES
struct YapCameraGridDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    private enum Size {
        static let row: CGFloat = 50
        static let shutter: CGFloat = 86
        static let foot: CGFloat = 44
    }

    /// The first five: no iPhone has more, and the sixth cell is Flip's.
    private var lenses: [YapCameraLensOption?] {
        let stops = state.lenses.prefix(5).map(Optional.some)
        return stops + Array(repeating: nil, count: 5 - stops.count)
    }

    var body: some View {
        let width = min(state.width, 480)
        let column = width / 3
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { lens($0).frame(width: column, height: Size.row) }
            }
            HStack(spacing: 0) {
                ForEach(3..<5, id: \.self) { lens($0).frame(width: column, height: Size.row) }
                flip.frame(width: column, height: Size.row)
            }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    look.frame(width: column, height: Size.row)
                    last.frame(width: column, height: Size.row)
                }
                shutter
                    .frame(width: column * 2, height: Size.row * 2)
            }
            YapCameraSurfaceKeys(state: state, actions: actions, spacing: 0) { title, _, isSelected in
                Text(title)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.white.opacity(isSelected ? 1 : 0.4))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topTrailing) {
                        if isSelected { Circle().fill(YapCameraInk.lime).frame(width: 4.5, height: 4.5).padding(8) }
                    }
                    .contentShape(Rectangle())
            }
            .frame(height: Size.foot)
        }
        .frame(width: width)
        .background { rules(column: column) }
        .padding(.bottom, max(state.bottomInset - 4, 4))
        .frame(maxWidth: .infinity)
        .yapCameraFlat(isOn: state.isOnStage)
        .background(
            Color.black
                .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.2)).frame(height: 1 / 3) }
                .ignoresSafeArea(.container, edges: .bottom)
                .accessibilityHidden(true)
        )
    }

    /// The hairlines, one pixel each.
    private func rules(column: CGFloat) -> some View {
        Canvas { ctx, size in
            let line: CGFloat = 1 / 3
            var path = Path()
            func across(_ y: CGFloat, from x: CGFloat = 0) {
                path.addRect(CGRect(x: x, y: y, width: size.width - x, height: line))
            }
            func down(_ x: CGFloat, _ top: CGFloat, _ bottom: CGFloat) {
                path.addRect(CGRect(x: x, y: top, width: line, height: bottom - top))
            }
            across(Size.row)
            across(Size.row * 2)
            path.addRect(CGRect(x: 0, y: Size.row * 3, width: column, height: line))
            across(Size.row * 4)
            down(column, 0, Size.row * 4)
            down(column * 2, 0, Size.row * 2)
            // As many cells at the foot as there are keys in it.
            let keys = state.canScanPages ? 3 : 2
            for key in 1..<keys { down(size.width * CGFloat(key) / CGFloat(keys), Size.row * 4, size.height) }
            ctx.fill(path, with: .color(.white.opacity(0.3)))
        }
        .accessibilityHidden(true)
    }

    // MARK: Cells

    /// A lime name in the corner, and the value in the middle.
    private func cell<Value: View>(_ name: String?, @ViewBuilder value: () -> Value) -> some View {
        value()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, name == nil ? 0 : 9)
            .overlay(alignment: .topLeading) {
                if let name { caption(name).padding(.leading, 7).padding(.top, 6) }
            }
            .contentShape(Rectangle())
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold))
            .kerning(0.2)
            .foregroundStyle(YapCameraInk.lime)
            .lineLimit(1)
            .accessibilityHidden(true)
    }

    private func number(_ text: String, isOn: Bool) -> some View {
        Text(text)
            .font(.system(size: 23, weight: .regular).monospacedDigit())
            .kerning(-0.6)
            .foregroundStyle(.white.opacity(isOn ? 1 : 0.36))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 6)
    }

    @ViewBuilder
    private func lens(_ index: Int) -> some View {
        if let option = lenses[index] {
            YapCameraLensKey(state: state, actions: actions, option: option) { isActive, label in
                cell(isActive ? state.readout.components(separatedBy: " · ").first?.uppercased() : nil) {
                    number(label, isOn: isActive)
                }
            }
        } else if index == 0, !state.isBackCamera {
            cell("CAMERA") { number("Front", isOn: true) }
                .accessibilityHidden(true)
        } else {
            Color.clear.accessibilityHidden(true)
        }
    }

    private var flip: some View {
        YapCameraFlipKey(state: state, actions: actions) {
            cell("FLIP") {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(state.isBackCamera ? .white : YapCameraInk.lime)
            }
        }
    }

    /// The look, and while a clip is recording its clock.
    @ViewBuilder
    private var look: some View {
        if state.isRecording {
            YapCameraClipClock(since: state.recordingStartedAt) { clock in
                cell("REC") { number(clock, isOn: true) }
                    .overlay(alignment: .topTrailing) {
                        Circle().fill(YapDeckInk.red).frame(width: 6, height: 6).padding(8)
                    }
            }
        } else {
            YapCameraLookKey(state: state, actions: actions) { look in
                cell("LOOK") { number(look?.current.engraving ?? "–", isOn: look?.isLit ?? false) }
                    .overlay(alignment: .topTrailing) { swatch(look?.palette ?? []) }
            }
        }
    }

    private func swatch(_ palette: [Color]) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(palette.enumerated()), id: \.offset) { _, color in
                color.frame(width: 6, height: 6)
            }
        }
        .padding(8)
    }

    private var last: some View {
        YapCameraLastCapture(
            state: state, action: actions.openLast, width: 62, height: 34, radius: 2,
            shape: RoundedRectangle(cornerRadius: 2, style: .continuous))
    }

    private var shutter: some View {
        YapCameraShutter(state: state, actions: actions, ring: Size.shutter + 8) {
            ZStack {
                Circle().fill(YapCameraInk.lime)
                    .scaleEffect(state.isBusy ? 0.93 : 1)
                if state.isRecording {
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Color.black).frame(width: 24, height: 24)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                } else {
                    // The crosshair of the finder.
                    Rectangle().fill(Color.black).frame(width: 24, height: 1.2)
                    Rectangle().fill(Color.black).frame(width: 1.2, height: 24)
                }
            }
            .frame(width: Size.shutter, height: Size.shutter)
            .animation(.easeOut(duration: 0.12), value: state.isBusy)
        }
    }
}
