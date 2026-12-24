import SwiftUI
import YapCore

// Plate and Slipstream: a black slab with a second plate laid over it. Plate's is dark and cut
// out round the shutter; Slipstream's is blasted silver, and cut on the diagonal so that the
// readouts stand beside it on the black.
//
//   Plate        look badge and its colours, the zoom's ruler, three readouts; under them the last
//                capture, the shutter in its scoop, Import and Flip, and the surfaces in a slot
//   Slipstream   the same badge and ruler on the black, the last capture, Import and the shutter
//                on the silver with a slider for Snap and Scan, and readouts, Flip and Pages beside

// MARK: - Shapes

/// The outline of the Plate's lower plate: a scoop in its top edge, with soft shoulders, and
/// corners at the bottom that follow the phone's own.
struct YapCameraScoopedPlate: InsettableShape {
    /// The scoop's middle, below the top edge, and how wide it is from there.
    var scoopCentre: CGFloat
    var scoopRadius: CGFloat
    var shoulder: CGFloat = 16
    var topRadius: CGFloat = 12
    var bottomRadius: CGFloat = 44
    var inset: CGFloat = 0

    func inset(by amount: CGFloat) -> YapCameraScoopedPlate {
        var copy = self
        copy.inset += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: inset, dy: inset)
        let radius = scoopRadius + inset
        let depth = scoopCentre - inset
        let round = max(1, shoulder - inset)
        let top = max(0, topRadius - inset), bottom = max(0, bottomRadius - inset)
        // Each shoulder is a circle that touches both the edge and the scoop.
        let reach = ((radius + round) * (radius + round) - (round - depth) * (round - depth)).squareRoot()
        let toScoop = atan2(depth - round, reach)
        let middle = CGPoint(x: rect.midX, y: rect.minY + depth)

        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.midX, y: rect.minY), radius: top)
        path.addArc(
            center: CGPoint(x: middle.x - reach, y: rect.minY + round), radius: round,
            startAngle: .degrees(-90), endAngle: .radians(toScoop), clockwise: false)
        path.addArc(
            center: middle, radius: radius,
            startAngle: .radians(.pi + toScoop), endAngle: .radians(-toScoop), clockwise: true)
        path.addArc(
            center: CGPoint(x: middle.x + reach, y: rect.minY + round), radius: round,
            startAngle: .radians(.pi - toScoop), endAngle: .degrees(270), clockwise: false)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.midY), radius: top)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.midX, y: rect.maxY), radius: bottom)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.midY), radius: bottom)
        path.closeSubpath()
        return path
    }
}

/// The outline of Slipstream's silver plate: its right side leans, as wide as `topWidth` above
/// and `bottomWidth` below.
struct YapCameraSlantedPlate: InsettableShape {
    var topWidth: CGFloat
    var bottomWidth: CGFloat
    var bottomRadius: CGFloat = 44
    var inset: CGFloat = 0

    func inset(by amount: CGFloat) -> YapCameraSlantedPlate {
        var copy = self
        copy.inset += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let left = rect.minX + inset, top = rect.minY + inset, foot = rect.maxY - inset
        let topRight = CGPoint(x: rect.minX + topWidth - inset * 1.2, y: top)
        let bottomRight = CGPoint(x: rect.minX + bottomWidth - inset * 1.2, y: foot)
        var path = Path()
        path.move(to: CGPoint(x: left, y: rect.midY))
        path.addArc(tangent1End: CGPoint(x: left, y: top), tangent2End: topRight, radius: max(0, 10 - inset))
        path.addArc(tangent1End: topRight, tangent2End: bottomRight, radius: 46)
        path.addArc(tangent1End: bottomRight, tangent2End: CGPoint(x: left, y: foot), radius: 3)
        path.addArc(tangent1End: CGPoint(x: left, y: foot), tangent2End: CGPoint(x: left, y: rect.midY), radius: max(0, bottomRadius - inset))
        path.closeSubpath()
        return path
    }
}

/// The slab under both, flat at the top and down to the edge of the screen.
private struct YapCameraSlab: View {
    let deck: YapDeck

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous)
    }

    var body: some View {
        shape
            .fill(deck.chassis)
            .overlay(YapCameraGrain(strength: 0.05).clipShape(shape))
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.2), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.12)),
                    lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.55), radius: 16, y: -5)
            .ignoresSafeArea(.container, edges: .bottom)
            .accessibilityHidden(true)
    }
}

// MARK: - Shared Faces

/// The badge of the look: a warm ring with the day in it, dark with no look on.
private struct YapCameraLookBadge: View {
    let look: YapCameraLookState?
    let size: CGFloat
    /// Only the upper half of the ring is seen: the plate covers the rest.
    var isArch = false

    var body: some View {
        let isLit = look?.isLit ?? false
        let from = isArch ? 0.5 : 0.31, to = isArch ? 1.0 : 1.19
        ZStack {
            if isLit {
                Circle()
                    .fill(RadialGradient(
                        colors: [Color(hex: 0x7A2F12), Color(hex: 0x3A1609), .clear],
                        center: .center, startRadius: 0, endRadius: size * 0.5))
            }
            ring(from, to).stroke(Color.white.opacity(0.13), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
            if isLit {
                ring(from, from + (to - from) * 0.8).stroke(
                    LinearGradient(colors: [Color(hex: 0xF0512A), Color(hex: 0xFFB13B)], startPoint: .leading, endPoint: .trailing),
                    style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                .shadow(color: YapCameraInk.plateOrange.opacity(0.55), radius: 4)
            }
            Text(look?.current.engraving ?? "–")
                .font(.system(size: size * 0.26, weight: .semibold))
                .foregroundStyle(.white.opacity(isLit ? 0.95 : 0.42))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, 5)
                // Over the edge of the plate that covers the lower half.
                .offset(y: isArch ? -size * 0.12 : 0)
        }
        .frame(width: size, height: size)
    }

    private func ring(_ from: Double, _ to: Double) -> some Shape {
        Circle().inset(by: 1.3).trim(from: 0, to: to - from).rotation(.degrees(from * 360))
    }
}

/// Four arcs round the ring, in the colours of the day that is on.
private struct YapCameraPaletteRing: View {
    let look: YapCameraLookState?
    let size: CGFloat
    var isArch = false

    var body: some View {
        let palette = look?.palette ?? []
        let colors: [Color] = palette.isEmpty ? Array(repeating: .white.opacity(0.2), count: 3) : palette
        let whole: Double = isArch ? 180 : 360
        let start: Double = isArch ? -90 : 0
        let each = whole / Double(colors.count)
        ZStack {
            Canvas { ctx, canvas in
                let dial = YapDeckDial(ctx: ctx, centre: CGPoint(x: canvas.width / 2, y: canvas.height / 2))
                let radius = min(canvas.width, canvas.height) / 2 - 1.3
                for (index, color) in colors.enumerated() {
                    let from = start + Double(index) * each
                    dial.arc(radius: radius, from: from + 9, to: from + each - 9, color, width: 2.6)
                    if !palette.isEmpty { dial.dot(from, radius: radius, size: 4.6, .white.opacity(0.9)) }
                }
            }
            Image(systemName: "camera.filters")
                .font(.system(size: size * 0.32, weight: .semibold))
                .foregroundStyle(.white.opacity(look == nil ? 0.25 : 0.62))
                .offset(y: isArch ? -size * 0.1 : 0)
        }
        .frame(width: size, height: size)
    }
}

/// The badge and the ring: one control. The badge switches the look, the ring opens the strip.
private struct YapCameraLookPair: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    let size: CGFloat
    var isArch = false

    var body: some View {
        HStack(spacing: isArch ? 16 : 9) {
            YapCameraLookKey(state: state, actions: actions) { YapCameraLookBadge(look: $0, size: size, isArch: isArch) }
            if !isArch {
                Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: size * 0.5)
            }
            Button(action: actions.chooseLook) {
                YapCameraPaletteRing(look: state.look, size: size, isArch: isArch)
                    .contentShape(Rectangle())
            }
            .buttonStyle(YapDeckPressStyle())
            .allowsHitTesting(state.look != nil && !state.isRecording)
            .accessibilityLabel("Choose a Look")
            .accessibilityHidden(state.look == nil)
            .accessibilityIdentifier("camera_look_choose")
        }
    }
}

/// One reading over its name, with a line between them.
private struct YapCameraReading: View {
    struct Part {
        let value: String
        let name: String
        var isDim = false
    }

    let parts: [Part]
    /// How much of the line is lit, from the left: how far a clip is along.
    var progress: Double = 0
    var line: Color = .white.opacity(0.5)
    var size: CGFloat = 15

    var body: some View {
        VStack(spacing: 3) {
            row { part in
                Text(part.value)
                    .font(.system(size: size, weight: .regular).width(.expanded).monospacedDigit())
                    .foregroundStyle(.white.opacity(part.isDim ? 0.45 : 0.92))
            }
            GeometryReader { geo in
                Rectangle().fill(line)
                Rectangle().fill(YapCameraInk.plateOrange)
                    .frame(width: geo.size.width * min(max(progress, 0), 1))
            }
            .frame(height: 1.2)
            row { part in
                Text(part.name)
                    .font(.system(size: size * 0.62, weight: .medium).width(.expanded))
                    .foregroundStyle(.white.opacity(part.isDim ? 0.36 : 0.6))
            }
        }
        .accessibilityHidden(true)
    }

    private func row<Text: View>(@ViewBuilder _ text: @escaping (Part) -> Text) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 { Spacer(minLength: 0) }
                text(part)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
            }
            if parts.count == 1 { Spacer(minLength: 0) }
        }
    }
}

private extension YapCameraDeckState {
    /// `24` and `MM`, or `Front` for the camera that has no lenses.
    var lensReading: YapCameraReading.Part {
        guard isBackCamera else { return .init(value: "F", name: "CAM") }
        let words = readout.components(separatedBy: " ")
        return .init(value: words.first ?? "24", name: "MM")
    }

    var zoomReading: YapCameraReading.Part {
        .init(value: isBackCamera ? zoomLabel : "1×", name: "ZOOM")
    }
}

/// The thumbnail tile in its dark bezel.
private struct YapCameraTile: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        YapCameraLastCapture(state: state, action: actions.openLast, width: width - 6, height: height - 6, radius: 9, shape: shape)
            .padding(3)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .yapRecessedEdge(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// The orange code pill: photos from the library.
private struct YapCameraCodePill: View {
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "photo.on.rectangle")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(YapCameraInk.plateOrange)
            Image(systemName: "plus")
                .font(.system(size: 9, weight: .heavy))
                .foregroundStyle(Color(hex: 0xFFE3D8))
                .frame(width: 17, height: 17)
                .background(YapCameraInk.plateOrange.opacity(0.42), in: Circle())
        }
        .frame(width: width, height: height)
        .background(Color(hex: 0x0B0B0C), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .yapRecessedEdge(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .contentShape(Rectangle())
    }
}

/// The round key in its black ring.
private struct YapCameraRingKey: View {
    let symbol: String
    let size: CGFloat
    var isLit = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.32, weight: .medium))
            .foregroundStyle(isLit ? YapCameraInk.plateOrange : .white.opacity(0.82))
            .frame(width: size - 9, height: size - 9)
            .background(
                LinearGradient(colors: [Color(hex: 0x3A3A3C), Color(hex: 0x28282A)], startPoint: .top, endPoint: .bottom),
                in: Circle())
            .yapMachinedEdge(Circle(), light: 0.22, dark: 0.4)
            .padding(4.5)
            .background(Color(hex: 0x060606), in: Circle())
            .yapRecessedEdge(Circle())
            .contentShape(Circle())
    }
}

// MARK: - Plate

struct YapCameraPlateDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    private enum Size {
        /// Of the black strip over the plate.
        static let strip: CGFloat = 78
        static let shutter: CGFloat = 80
        /// The shutter's middle, below the plate's top edge.
        static let shutterDrop: CGFloat = 14
        static let scoop: CGFloat = 54
    }

    var body: some View {
        let width = min(state.width, 460)
        // Everything beside the shutter gives way on a narrow phone. The shutter does not.
        let side = min(1, (width - 24) / 369)
        let foot = max(state.bottomInset - 2, 10)
        VStack(spacing: 0) {
            strip(width: width, side: side)
                .frame(height: Size.strip)
            VStack(spacing: 12) {
                HStack(spacing: 0) {
                    YapCameraTile(state: state, actions: actions, width: 104 * side, height: 54)
                    Spacer(minLength: Size.scoop * 2 + 8)
                    HStack(spacing: 8 * side) {
                        YapCameraImportKey(state: state, actions: actions) {
                            YapCameraCodePill(width: 56 * side, height: 44)
                        }
                        YapCameraFlipKey(state: state, actions: actions) {
                            YapCameraRingKey(symbol: "arrow.triangle.2.circlepath", size: 50 * side, isLit: !state.isBackCamera)
                        }
                    }
                }
                .frame(height: 54)
                selector
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, foot)
            .background(plate)
            .padding(.horizontal, 6)
        }
        .padding(.bottom, 6)
        .frame(width: width)
        .overlay(alignment: .top) {
            YapCameraShutter(state: state, actions: actions, ring: Size.shutter + 9) {
                YapCameraShutterCap(
                    state: state, diameter: Size.shutter, colors: [Color(hex: 0xD6D6D4), Color(hex: 0xA3A3A1)])
            }
            .offset(y: Size.strip + Size.shutterDrop - Size.shutter / 2)
        }
        .frame(maxWidth: .infinity)
        .yapCameraFlat(isOn: state.isOnStage)
        .background(YapCameraSlab(deck: state.deck))
    }

    private var plate: some View {
        let shape = YapCameraScoopedPlate(
            scoopCentre: Size.shutterDrop, scoopRadius: Size.scoop, bottomRadius: state.bottomInset > 0 ? 44 : 18)
        return shape
            .fill(LinearGradient(colors: [Color(hex: 0x323234), Color(hex: 0x242426)], startPoint: .top, endPoint: .bottom))
            .overlay(
                // The warmth of the orange pill's lamp, on the plate round it.
                RadialGradient(
                    colors: [YapCameraInk.plateOrange.opacity(state.look?.isLit == true ? 0.26 : 0.13), .clear],
                    center: UnitPoint(x: 0.3, y: 0.75), startRadius: 0, endRadius: 170)
                .clipShape(shape)
            )
            .overlay(YapCameraGrain(strength: 0.12).clipShape(shape))
            .yapMachinedEdge(shape, light: 0.3, dark: 0.5)
            .accessibilityHidden(true)
    }

    private func strip(width: CGFloat, side: CGFloat) -> some View {
        let ruler = 98 * side
        return ZStack {
            YapCameraZoomControl(
                state: state, actions: actions, motion: .ruler(length: ruler - 2 * YapCameraZoomRuler.inset),
                // The touch is as tall as a finger, and the ruler as slim as it is.
                touched: { YapCameraZoomRuler.angle(x: $0.x, dial: state.dial, width: ruler) }
            ) { angle in
                YapCameraZoomRuler(dial: state.dial, angle: angle)
                    .frame(width: ruler, height: 17)
                    .frame(height: 40)
            }
            .offset(y: -18)
            HStack(alignment: .center, spacing: 0) {
                YapCameraLookPair(state: state, actions: actions, size: 46 * side)
                Spacer(minLength: ruler + 12)
                HStack(alignment: .top, spacing: 10 * side) {
                    YapCameraZoomed { YapCameraReading(parts: [state.zoomReading, state.lensReading]) }
                        .frame(width: 73 * side)
                    YapCameraClipProgress(state: state) { progress, left in
                        YapCameraReading(
                            parts: [.init(value: state.isRecording ? left : state.quality, name: "CLIP", isDim: !state.isRecording)],
                            progress: progress, line: .white.opacity(0.24))
                    }
                    .frame(width: 36 * side)
                }
            }
            .padding(.horizontal, 19)
        }
    }

    /// Snap, Scan and Pages in one black slot.
    private var selector: some View {
        YapCameraSurfaceKeys(state: state, actions: actions, spacing: 0) { title, _, isSelected in
            Text(title.uppercased())
                .font(.system(size: 11.5, weight: .semibold).width(.expanded))
                .foregroundStyle(.white.opacity(isSelected ? 0.95 : 0.46))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background {
                    if isSelected {
                        Capsule()
                            .fill(LinearGradient(colors: [Color(hex: 0x4A4A4C), Color(hex: 0x38383A)], startPoint: .top, endPoint: .bottom))
                            .yapMachinedEdge(Capsule(), light: 0.28, dark: 0.4)
                    }
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .padding(.vertical, -6)
        }
        .padding(3)
        .background(Color(hex: 0x0B0B0C), in: Capsule())
        .yapRecessedEdge(Capsule())
        .padding(.horizontal, 10)
    }
}

// MARK: - Slipstream

struct YapCameraSlipstreamDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    private enum Size {
        static let strip: CGFloat = 44
        static let plate: CGFloat = 156
        static let shutter: CGFloat = 86
    }

    var body: some View {
        let width = min(state.width, 460)
        let inner = width - 12
        let side = min(1, inner / 381)
        let height = Size.plate + max(state.bottomInset - 6, 8)
        // The silver plate's right side, above and below.
        let top = inner * 0.655, bottom = inner * 0.79
        ZStack(alignment: .topLeading) {
            arches(side: side)
                .padding(.leading, 16)
                .padding(.top, 12)
            ruler(width: 96 * side)
                .position(x: inner * 0.5, y: 24)
            ZStack(alignment: .topLeading) {
                silver(top: top, bottom: bottom)
                controls(inner: inner, side: side)
                slider
                    .rotationEffect(.degrees(slant(top: top, bottom: bottom, height: height)))
                    .position(x: inner * 0.665, y: Size.plate * 0.52)
            }
            .frame(width: inner, height: height)
            .offset(y: Size.strip)
            column
                .frame(width: inner * 0.215)
                .padding(.top, 16)
                .frame(width: inner - 14, alignment: .trailing)
        }
        .frame(width: inner, height: Size.strip + height, alignment: .topLeading)
        .padding(.horizontal, 6)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .yapCameraFlat(isOn: state.isOnStage)
        .background(YapCameraSlab(deck: state.deck))
    }

    private func slant(top: CGFloat, bottom: CGFloat, height: CGFloat) -> Double {
        -Double(atan2(bottom - top, height)) * 180 / .pi
    }

    /// The badge and the colours rise over the silver, which covers their lower half.
    private func arches(side: CGFloat) -> some View {
        YapCameraLookPair(state: state, actions: actions, size: 50 * side, isArch: true)
            .frame(height: Size.strip - 12, alignment: .top)
            .contentShape(Rectangle())
    }

    private func ruler(width: CGFloat) -> some View {
        YapCameraZoomControl(
            state: state, actions: actions, motion: .ruler(length: width - 2 * YapCameraZoomRuler.inset),
            touched: { YapCameraZoomRuler.angle(x: $0.x, dial: state.dial, width: width) }
        ) { angle in
            YapCameraZoomRuler(dial: state.dial, angle: angle)
                .frame(width: width, height: 17)
                .frame(height: 40)
        }
    }

    private func silver(top: CGFloat, bottom: CGFloat) -> some View {
        let shape = YapCameraSlantedPlate(
            topWidth: top, bottomWidth: bottom, bottomRadius: state.bottomInset > 0 ? 44 : 18)
        return shape
            .fill(LinearGradient(
                stops: [
                    .init(color: Color(hex: 0xB9B9B6), location: 0),
                    .init(color: Color(hex: 0xA5A5A2), location: 0.45),
                    .init(color: Color(hex: 0x8C8C89), location: 1)
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(YapCameraGrain(strength: 0.15).clipShape(shape))
            .yapMachinedEdge(shape, light: 0.85, dark: 0.35, width: 1.25)
            .shadow(color: .black.opacity(0.6), radius: 5, x: 2, y: -1)
            .accessibilityHidden(true)
    }

    private func controls(inner: CGFloat, side: CGFloat) -> some View {
        ZStack {
            YapCameraTile(state: state, actions: actions, width: 56 * side, height: 56 * side)
                .position(x: inner * 0.115, y: Size.plate * 0.36)
            YapCameraImportKey(state: state, actions: actions) {
                YapCameraCodePill(width: 56 * side, height: 40)
            }
            .position(x: inner * 0.115, y: Size.plate * 0.78)
            YapCameraShutter(state: state, actions: actions, ring: Size.shutter + 9) {
                ZStack {
                    Circle().fill(Color(hex: 0x0A0A0B)).frame(width: Size.shutter + 12, height: Size.shutter + 12)
                        .yapRecessedEdge(Circle(), light: 0.5)
                    YapCameraShutterCap(
                        state: state, diameter: Size.shutter, colors: [Color(hex: 0xE9E9E6), Color(hex: 0xB6B6B2)])
                    dots
                }
            }
            .position(x: inner * 0.41, y: Size.plate * 0.55)
        }
        .frame(width: inner, height: Size.plate)
    }

    /// Dots pressed into the shutter's rim, all the way round.
    private var dots: some View {
        Canvas { ctx, size in
            let dial = YapDeckDial(ctx: ctx, centre: CGPoint(x: size.width / 2, y: size.height / 2))
            for index in 0..<16 { dial.dot(Double(index) * 22.5, radius: size.width / 2 - 9, size: 2, .black.opacity(0.42)) }
        }
        .frame(width: Size.shutter, height: Size.shutter)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Snap above, Scan below, and the orange knob on the one that is on.
    private var slider: some View {
        VStack(spacing: 0) {
            ForEach(YapCameraSurface.allCases) { surface in
                YapCameraSurfaceKey(state: state, actions: actions, surface: surface) { isSelected in
                    Image(systemName: surface.symbolName)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(isSelected ? Color(hex: 0x1A0A05) : .white.opacity(0.5))
                        .frame(width: 34, height: 34)
                        .background {
                            if isSelected {
                                Circle()
                                    .fill(LinearGradient(
                                        colors: [Color(hex: 0xFF6A3D), Color(hex: 0xE2451F)], startPoint: .top, endPoint: .bottom))
                                    .yapMachinedEdge(Circle(), light: 0.5, dark: 0.3)
                            }
                        }
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
            }
        }
        .background(Color(hex: 0x0D0D0E), in: Capsule())
        .yapRecessedEdge(Capsule(), light: 0.5)
    }

    /// The readings and the two keys on the black beside the silver.
    private var column: some View {
        VStack(alignment: .trailing, spacing: 9) {
            YapCameraZoomed { YapCameraReading(parts: [state.zoomReading, state.lensReading], size: 14) }
            YapCameraClipProgress(state: state) { progress, left in
                YapCameraReading(
                    parts: [.init(value: state.isRecording ? left : state.quality, name: "CLIP", isDim: !state.isRecording)],
                    progress: progress, line: .white.opacity(0.24), size: 14)
            }
            .frame(width: 52)
            YapCameraFlipKey(state: state, actions: actions) {
                sideKey(symbol: "arrow.triangle.2.circlepath", isLit: !state.isBackCamera)
            }
            if state.canScanPages {
                YapCameraPagesKey(state: state, actions: actions) { sideKey(symbol: "doc.viewfinder", isLit: state.isOnPages) }
            }
        }
    }

    private func sideKey(symbol: String, isLit: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(isLit ? YapCameraInk.plateOrange : .white.opacity(0.7))
            .frame(width: 58, height: 42)
            .background(
                LinearGradient(colors: [Color(hex: 0x242425), Color(hex: 0x171718)], startPoint: .top, endPoint: .bottom), in: shape)
            .yapMachinedEdge(shape, light: 0.16, dark: 0.5)
            .contentShape(Rectangle())
    }
}
