import SwiftUI
import YapCore

/// Light Meter: an amber display over two engraved dials. The left one has the looks on it and the
/// right one the lenses; both discs turn under an amber index between them. Under the dials are
/// Snap and Scan on a rocker, the white shutter, and three small keys with their names.
struct YapCameraLightMeterDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    var body: some View {
        let width = min(state.width, 460)
        let room = width - 32
        // The lens dial is the bigger one, and both give way on a narrow phone.
        let lens = min(138, room * 0.385), look = min(112, room * 0.315)
        VStack(spacing: 12) {
            display
                .frame(height: 82)
            HStack(spacing: 0) {
                YapCameraLookDialControl(state: state, actions: actions, size: look) { lookState, selected in
                    YapCameraLookDisc(look: lookState, selected: selected, size: look)
                }
                .frame(maxWidth: .infinity)
                indices
                lensDial(lens)
                    .frame(maxWidth: .infinity)
            }
            .frame(height: lens)
            keys
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, max(state.bottomInset, 12))
        .frame(width: width)
        .frame(maxWidth: .infinity)
        .yapCameraFlat(isOn: state.isOnStage)
        .background(sheet)
    }

    private var sheet: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous)
        return shape
            .fill(state.deck.chassis)
            .overlay(YapCameraGrain(strength: 0.06).clipShape(shape))
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.12)),
                    lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.55), radius: 16, y: -5)
            .ignoresSafeArea(.container, edges: .bottom)
            .accessibilityHidden(true)
    }

    // MARK: Display

    private var display: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return VStack(spacing: 7) {
            HStack(spacing: 0) {
                YapCameraZoomed { value(state.isBackCamera ? state.zoomLabel : "1×", "Zoom") }
                YapCameraZoomed {
                    value(state.isBackCamera ? state.readout.components(separatedBy: " ").first ?? "24" : "Front", state.isBackCamera ? "Millimeters" : "Camera")
                }
                if state.isRecording {
                    YapCameraClipClock(since: state.recordingStartedAt) { clock in value(clock, "Recording") }
                        .frame(maxWidth: .infinity)
                } else {
                    value(state.quality, "Clip")
                }
            }
            HStack(spacing: 8) {
                note("LOOK", state.look.map { $0.isLit ? $0.current.label.uppercased() : "OFF" } ?? "–")
                    .frame(maxWidth: .infinity, alignment: .leading)
                scale
                    .frame(width: 96, height: 12)
                note("CLIP", state.sound.title.uppercased())
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            shape.fill(
                LinearGradient(colors: [Color(hex: 0xF7BD45), Color(hex: 0xEBA526)], startPoint: .top, endPoint: .bottom)
                    .shadow(.inner(color: Color(hex: 0x6B4300).opacity(0.55), radius: 4, y: 2)))
        )
        .overlay(
            // The glass over it.
            LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .topLeading, endPoint: UnitPoint(x: 0.55, y: 0.6))
                .clipShape(shape)
                .allowsHitTesting(false)
        )
        .padding(2)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .yapRecessedEdge(RoundedRectangle(cornerRadius: 15, style: .continuous), light: 0.2)
    }

    private func value(_ text: String, _ name: String) -> some View {
        VStack(spacing: 1) {
            Text(text)
                .font(.system(size: 22, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(name)
                .font(.system(size: 10, weight: .medium))
                .opacity(0.74)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(YapCameraInk.amberInk)
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
    }

    private func note(_ name: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Text(name).opacity(0.66)
            Text(text).fontWeight(.bold)
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(YapCameraInk.amberInk)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityHidden(true)
    }

    /// The microphone's level while Yap is listening, and the zoom the rest of the time.
    @ViewBuilder
    private var scale: some View {
        if state.isListening {
            YapCameraLevels { scale(levels: $0, angle: 0) }
        } else {
            YapCameraZoomed { scale(levels: [], angle: state.dial.angle(forRawZoom: state.rawZoom)) }
        }
    }

    private func scale(levels: [Double], angle: Double) -> some View {
        let dial = state.dial
        return Canvas { ctx, size in
            let count = 21
            let pitch = size.width / CGFloat(count - 1)
            let ink = YapCameraInk.amberInk
            func bar(_ x: CGFloat, _ height: CGFloat, _ opacity: Double, _ width: CGFloat) {
                ctx.fill(
                    Path(CGRect(x: x - width / 2, y: (size.height - height) / 2, width: width, height: height)),
                    with: .color(ink.opacity(opacity)))
            }
            if !levels.isEmpty {
                for index in 0..<count {
                    let level = YapDeckLevelBars.level(at: index, of: count, in: levels, live: true)
                    bar(CGFloat(index) * pitch, max(2, CGFloat(level) * size.height), 0.85, 1.6)
                }
                return
            }
            for index in 0..<count { bar(CGFloat(index) * pitch, index % 10 == 0 ? 9 : 6, 0.42, 1) }
            if !dial.isEmpty { bar(YapCameraZoomRuler.x(angle, dial: dial, width: size.width), size.height, 1, 2.4) }
        }
        .accessibilityHidden(true)
    }

    // MARK: Dials

    /// What the two discs are read against.
    private var indices: some View {
        VStack(spacing: 14) {
            Capsule().frame(width: 13, height: 3.5).offset(x: 4)
            Capsule().frame(width: 13, height: 3.5).offset(x: -4)
        }
        .foregroundStyle(YapCameraInk.amber)
        .shadow(color: YapCameraInk.amber.opacity(0.6), radius: 3)
        .frame(width: 22)
        .accessibilityHidden(true)
    }

    private func lensDial(_ size: CGFloat) -> some View {
        YapCameraZoomControl(
            state: state, actions: actions, motion: .disc(size: size),
            touched: { point in
                // Which lens is under the finger, with the disc where it stands now.
                let touch = YapRotary.angle(x: point.x, y: point.y, centreX: size / 2, centreY: size / 2)
                let turned = YapRotary.signed(touch - YapCameraEngravedDisc.leftIndex)
                return state.dial.angle(forRawZoom: state.rawZoom) + turned
            }
        ) { angle in
            let activeID = state.activeLensID
            YapCameraEngravedDisc(
                marks: state.dial.stops.map {
                    .init(text: String($0.label.dropLast()), angle: $0.angle, isRed: false, isLit: $0.id == activeID)
                },
                turnedTo: angle, index: YapCameraEngravedDisc.leftIndex, size: size,
                empty: state.isBackCamera ? "1" : "F")
        }
        .frame(width: size, height: size)
    }

    // MARK: Keys

    private var keys: some View {
        ZStack {
            YapCameraShutter(state: state, actions: actions, ring: 81) {
                YapCameraShutterCap(state: state, diameter: 72, colors: [.white, Color(hex: 0xE4E4E1)])
            }
            HStack(spacing: 0) {
                rocker
                Spacer(minLength: 90)
                HStack(alignment: .top, spacing: 0) {
                    named("LAST") {
                        YapCameraLastCapture(
                            state: state, action: actions.openLast, width: 32, height: 32, radius: 16, shape: Circle(),
                            // Up more than down: the shutter's switch for sound is under it.
                            touchOutset: EdgeInsets(top: 11, leading: 6, bottom: 1, trailing: 6))
                    }
                    YapCameraFlipKey(state: state, actions: actions) {
                        named("FLIP") { cap("arrow.triangle.2.circlepath", isLit: !state.isBackCamera) }
                    }
                    if state.canScanPages {
                        YapCameraPagesKey(state: state, actions: actions) { named("PAGES") { cap("doc.viewfinder", isLit: state.isOnPages) } }
                    }
                }
            }
        }
        .frame(height: 82)
    }

    /// Snap or Scan: two halves of one key, the one in use pressed in and lit.
    private var rocker: some View {
        HStack(spacing: 0) {
            ForEach(YapCameraSurface.allCases) { surface in
                YapCameraSurfaceKey(state: state, actions: actions, surface: surface) { isSelected in
                    Image(systemName: surface.symbolName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isSelected ? YapCameraInk.amberInk : .white.opacity(0.62))
                        .frame(width: 48, height: 38)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(LinearGradient(
                                        colors: [Color(hex: 0xF9C24E), Color(hex: 0xEBA526)], startPoint: .top, endPoint: .bottom))
                                    .shadow(color: YapCameraInk.amber.opacity(0.4), radius: 6)
                            }
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 3)
        .background(Color(hex: 0x1D1D1F), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .yapRecessedEdge(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func cap(_ symbol: String, isLit: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isLit ? YapCameraInk.amber : .white.opacity(0.86))
            .frame(width: 32, height: 32)
            .background(
                LinearGradient(colors: [Color(hex: 0x4A4A4C), Color(hex: 0x303032)], startPoint: .top, endPoint: .bottom), in: Circle())
            .yapMachinedEdge(Circle(), light: 0.28, dark: 0.5)
    }

    private func named<Cap: View>(_ name: String, @ViewBuilder _ cap: () -> Cap) -> some View {
        VStack(spacing: 5) {
            cap()
            Text(name)
                .font(.system(size: 8.5, weight: .semibold))
                .kerning(0.4)
                .foregroundStyle(.white.opacity(0.5))
                .fixedSize()
                .accessibilityHidden(true)
        }
        // Room for the whole of what LAST is touched on.
        .padding(.vertical, 11)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}

// MARK: - Discs

/// A black disc with white engraving that turns under an index beside it, in a ring of dots.
struct YapCameraEngravedDisc: View {
    struct Mark: Equatable {
        let text: String
        /// Where it is on the disc, in degrees.
        let angle: Double
        let isRed: Bool
        let isLit: Bool
    }

    /// Nine o'clock, and three.
    static let leftIndex = 270.0
    static let rightIndex = 90.0

    let marks: [Mark]
    /// The angle on the disc that is under the index.
    let turnedTo: Double
    let index: Double
    let size: CGFloat
    /// What a disc with nothing on it says.
    var empty = "–"

    var body: some View {
        let r = size / 2
        ZStack {
            Circle()
                .fill(RadialGradient(
                    colors: [Color(hex: 0x1C1C1E), Color(hex: 0x0B0B0C)], center: UnitPoint(x: 0.5, y: 0.3), startRadius: 0, endRadius: r))
                .padding(size * 0.05)
                .yapMachinedEdge(Circle().inset(by: size * 0.05), light: 0.2, dark: 0.6)
            Canvas { ctx, canvas in
                let dial = YapDeckDial(ctx: ctx, centre: CGPoint(x: canvas.width / 2, y: canvas.height / 2))
                for step in 0..<60 { dial.dot(Double(step) * 6, radius: r - 1.4, size: 1.5, .white.opacity(step % 5 == 0 ? 0.85 : 0.34)) }
                // The engraving between the marks goes round with the disc.
                for step in 0..<40 {
                    let angle = Double(step) * 9 - turnedTo + index
                    dial.tick(angle, from: r * 0.4, to: r * 0.45, .white.opacity(0.2), width: 0.8)
                }
            }
            if marks.isEmpty {
                engraving(.init(text: empty, angle: turnedTo, isRed: false, isLit: true))
            }
            ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in engraving(mark) }
            Circle()
                .fill(LinearGradient(colors: [.white, Color(hex: 0xD9D9D6)], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.13, height: size * 0.13)
                .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
        }
        .frame(width: size, height: size)
    }

    /// Read from the index's side, as on a meter: the mark under the index is upright.
    private func engraving(_ mark: Mark) -> some View {
        let angle = index + mark.angle - turnedTo
        let reach = size * 0.345
        let radians = (angle - 90) * .pi / 180
        return Text(mark.text)
            .font(.system(size: max(9, size * 0.098), weight: mark.isLit ? .bold : .medium, design: .monospaced))
            .foregroundStyle(mark.isRed ? YapCameraInk.needle : .white.opacity(mark.isLit ? 1 : 0.6))
            .fixedSize()
            .rotationEffect(.degrees(angle - index))
            .offset(x: reach * CGFloat(cos(radians)), y: reach * CGFloat(sin(radians)))
    }
}

/// The looks round a disc: OFF in red, and then the days.
private struct YapCameraLookDisc: View {
    let look: YapCameraLookState?
    let selected: Int
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let options = look?.options ?? []
        let spacing = YapCameraLookDial.spacing(count: options.count)
        YapCameraEngravedDisc(
            marks: options.enumerated().map { index, option in
                .init(text: option.engraving, angle: Double(index) * spacing, isRed: option.day == nil, isLit: index == selected)
            },
            turnedTo: Double(selected) * spacing, index: YapCameraEngravedDisc.rightIndex, size: size
        )
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selected)
        .opacity(look == nil ? 0.5 : 1)
    }
}
