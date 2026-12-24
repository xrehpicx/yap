import SwiftUI
import YapCore

/// Heritage: a matte black slab with two hairline capsules of keys over a silver shutter. The left one
/// has the lenses on it. The right one has the frame's shape and the film, and says what a clip is
/// recorded as, or how long one has been running. Natural is a pill beside the shutter.
///
/// One colour, and it means one thing: the next photo will not be the camera's own.
struct YapCameraHeritageDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private var hairline: Color { contrast == .increased ? .white.opacity(0.38) : Color(hex: 0x3A3A3C) }
    private var idle: Color { state.deck.ink.opacity(contrast == .increased ? 0.7 : 0.5) }
    private var reading: Color { state.deck.ink.opacity(contrast == .increased ? 0.7 : 0.42) }
    private var bright: Color { state.deck.ink.opacity(0.95) }

    var body: some View {
        let width = min(state.width, 460)
        let inner = width - 32
        // What stands on both sides of the shutter: two round keys, the gaps beside them, and two pills
        // that give way on a narrow phone.
        let pills = min(1, (inner - Self.shutterRoom - 112) / 160)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                YapCameraZoomed { lenses }
                optics
                    // Five lenses are still 36 wide each on the narrowest iPhone.
                    .frame(width: min(146, inner - 203))
            }
            .frame(height: 40)
            .padding(.bottom, 16)
            controls(pills)
                .frame(height: 84)
                .padding(.bottom, 6)
            surfaces
                .frame(height: 34)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, max(state.bottomInset - 6, 10))
        .frame(width: width)
        .frame(maxWidth: .infinity)
        .yapCameraFlat(isOn: state.isOnStage)
        .background(slab)
    }

    /// The shutter's well is 84 wide, and nothing comes nearer to it than 6.
    private static let shutterRoom: CGFloat = 96

    private var slab: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22, style: .continuous)
        return shape
            .fill(state.deck.chassis)
            .overlay(YapCameraGrain(strength: 0.07).clipShape(shape))
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.18), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.12)),
                    lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.55), radius: 16, y: -5)
            .ignoresSafeArea(.container, edges: .bottom)
            .accessibilityHidden(true)
    }

    private func legend(_ text: String, size: CGFloat = 12.5) -> some View {
        Text(text)
            .font(.system(size: size, weight: .semibold).width(.expanded).monospacedDigit())
            .kerning(0.4)
            .lineLimit(1)
    }

    // MARK: Capsules

    private func capsule<Cells: View>(@ViewBuilder _ cells: () -> Cells) -> some View {
        HStack(spacing: 1.5) { cells() }
            .padding(3)
            .background(Color(hex: 0x111113), in: Capsule())
            .yapRecessedEdge(Capsule())
            .overlay(Capsule().strokeBorder(hairline, lineWidth: 1.25).allowsHitTesting(false))
    }

    /// One cell of a capsule: drawn 34 tall, and touched on 44. Its outer end is round where it is the
    /// first or the last of them.
    private func cell<Legend: View>(isSelected: Bool = false, isLit: Bool = false, isFirst: Bool = false, isLast: Bool = false, @ViewBuilder _ legend: () -> Legend) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isFirst ? 17 : 3, bottomLeadingRadius: isFirst ? 17 : 3,
            bottomTrailingRadius: isLast ? 17 : 3, topTrailingRadius: isLast ? 17 : 3, style: .continuous)
        let fill = isLit ? [YapCameraInk.vermilionWell, YapCameraInk.vermilionWell]
            : isSelected ? [Color(hex: 0x2C2C2E), Color(hex: 0x232325)] : [Color(hex: 0x1D1D1F), Color(hex: 0x1D1D1F)]
        return legend()
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(LinearGradient(colors: fill, startPoint: .top, endPoint: .bottom), in: shape)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .padding(.vertical, -5)
    }

    private var lenses: some View {
        capsule {
            if state.lenses.isEmpty {
                cell(isSelected: true, isFirst: true, isLast: true) {
                    legend(state.isBackCamera ? "1×" : "FRONT").foregroundStyle(bright)
                }
                .accessibilityHidden(true)
            } else {
                ForEach(state.lenses) { option in
                    YapCameraLensKey(state: state, actions: actions, option: option) { isActive, label in
                        cell(isSelected: isActive, isFirst: option.id == state.lenses.first?.id, isLast: option.id == state.lenses.last?.id) {
                            legend(label)
                                .minimumScaleFactor(0.65)
                                .foregroundStyle(isActive ? bright : idle)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_lens_picker")
    }

    private var optics: some View {
        capsule {
            YapCameraShapeKey(state: state, actions: actions) { label, isOn in
                cell(isLit: isOn, isFirst: true) { lit(label, isOn: isOn) }
            }
            if state.hasRecipes {
                YapCameraFilmKey(state: state, actions: actions) { isOn in
                    cell(isLit: isOn) { lit("FILM", isOn: isOn) }
                }
            }
            // No key: what a clip is recorded as, and how long one has been.
            Group {
                if state.isRecording {
                    YapCameraClipClock(since: state.recordingStartedAt) { clock in
                        HStack(spacing: 3) {
                            YapDeckLED(deck: state.deck, color: YapCameraInk.vermilion, size: 4.5)
                            legend(clock, size: 10.5).foregroundStyle(bright)
                        }
                    }
                } else {
                    legend(state.quality, size: 11).foregroundStyle(reading)
                        .accessibilityHidden(true)
                }
            }
            .minimumScaleFactor(0.7)
            .frame(width: 44, height: 34)
        }
    }

    /// A lamp over the word, which has no room beside it.
    private func lit(_ text: String, isOn: Bool, size: CGFloat = 11.5) -> some View {
        legend(text, size: size)
            .minimumScaleFactor(0.75)
            .foregroundStyle(isOn ? YapCameraInk.vermilionText : idle)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .top) {
                if isOn { YapDeckLED(deck: state.deck, color: YapCameraInk.vermilion, size: 4.5).padding(.top, 4) }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isOn)
    }

    // MARK: Shutter

    private func controls(_ pills: CGFloat) -> some View {
        ZStack {
            HStack(spacing: 0) {
                YapCameraLastCapture(
                    state: state, action: actions.openLast, width: 78 * pills, height: 36, radius: 18, shape: Capsule(),
                    touchOutset: EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
                )
                .padding(2)
                .background(Color(hex: 0x060606), in: Capsule())
                .yapRecessedEdge(Capsule())
                .padding(.trailing, 10)
                YapCameraFlipKey(state: state, actions: actions) {
                    round("arrow.triangle.2.circlepath", ink: state.isBackCamera ? state.deck.ink.opacity(0.82) : YapCameraInk.vermilion)
                }
                Spacer(minLength: Self.shutterRoom)
                YapCameraSoundSwitch(state: state, action: actions.toggleSound) {
                    round(state.sound.symbolName, ink: state.deck.ink.opacity(state.sound.hasSound ? 0.82 : 0.42))
                }
                YapCameraNaturalKey(state: state, actions: actions) { natural($0, width: 82 * pills) }
                    .padding(.leading, 10)
            }
            shutter
        }
    }

    private func round(_ symbol: String, ink: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(ink)
            .frame(width: 44, height: 44)
            .background(key, in: Circle())
            .yapMachinedEdge(Circle(), light: 0.16, dark: 0.5)
            .contentShape(Circle())
    }

    private var key: LinearGradient {
        LinearGradient(colors: [Color(hex: 0x262626), Color(hex: 0x1C1C1C)], startPoint: .top, endPoint: .bottom)
    }

    private func natural(_ isOn: Bool, width: CGFloat) -> some View {
        lit("NATURAL", isOn: isOn, size: 10.5)
            .padding(.horizontal, 6)
            .frame(width: width, height: 40)
            .background(isOn ? AnyShapeStyle(YapCameraInk.vermilionWell) : AnyShapeStyle(key), in: Capsule())
            .yapMachinedEdge(Capsule(), light: isOn ? 0 : 0.16, dark: isOn ? 0 : 0.5)
            .overlay { if isOn { Capsule().strokeBorder(YapCameraInk.vermilion.opacity(0.55), lineWidth: 1) } }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
    }

    private var shutter: some View {
        YapCameraShutter(state: state, actions: actions, ring: 82, showsSound: false, ringTint: YapCameraInk.vermilion) {
            ZStack {
                Circle().fill(Color.black).frame(width: 84, height: 84)
                    .yapRecessedEdge(Circle())
                Circle().strokeBorder(Color(hex: 0x363636), lineWidth: 3).frame(width: 80, height: 80)
                YapCameraShutterCap(
                    state: state, diameter: 70, colors: [Color(hex: 0xC9CCC8), Color(hex: 0xA7ACA9)], glyph: YapCameraInk.vermilion)
            }
        }
    }

    // MARK: Surfaces

    private var surfaces: some View {
        YapCameraSurfaceKeys(state: state, actions: actions, spacing: 0) { title, _, isSelected in
            VStack(spacing: 5) {
                legend(title.uppercased(), size: 11.5)
                    .foregroundStyle(isSelected ? bright : idle)
                Capsule()
                    .fill(state.deck.ink.opacity(isSelected ? 0.42 : 0.12))
                    .frame(width: 14, height: 1.5)
            }
            .frame(width: 76, height: 34)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .padding(.vertical, -5)
        }
    }
}
