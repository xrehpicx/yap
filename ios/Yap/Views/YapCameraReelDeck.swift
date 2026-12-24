import SwiftUI
import YapCore

/// Reel: a black cradle the picture stands in, with the lens in use in a glass pill on its edge. Under
/// it a wide white bar, the shutter, has a red Record key at its right end, and under that runs a tape.
///
/// The tape is a clip: what has been recorded is blue and goes off to the left, where the last capture
/// is on the reel, and the grey on the right is what is left of the longest clip there is.
struct YapCameraReelDeck: View {
    let state: YapCameraDeckState
    let actions: YapCameraDeckActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private enum Size {
        static let side: CGFloat = 16
        static let bar = CGSize(width: 150, height: 64)
        static let seat: CGFloat = 46
        /// The rings round the last capture, across.
        static let reel: CGFloat = 62
        static let tape: CGFloat = 22
        /// From the middle of the reel to where the tape comes in.
        static let leadIn: CGFloat = 15
        /// Between the needle and the tape on either side of it.
        static let gap: CGFloat = 5
        /// Between the bar and the tape's row.
        static let drop: CGFloat = 12
    }

    private var idle: Color { .white.opacity(contrast == .increased ? 0.8 : 0.62) }
    private var reading: Color { .white.opacity(contrast == .increased ? 0.8 : 0.36) }

    var body: some View {
        let width = min(state.width, 460)
        VStack(spacing: 0) {
            edge
                .frame(height: 44)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            transport
                .frame(height: Size.bar.height)
                .padding(.horizontal, Size.side)
                .padding(.bottom, Size.drop)
            tape(width)
                .frame(height: Size.tape)
                .padding(.bottom, 8)
            surfaces
                .frame(height: 30)
        }
        .padding(.bottom, max(state.bottomInset - 8, 10))
        .frame(width: width)
        .frame(maxWidth: .infinity)
        .yapCameraFlat(isOn: state.isOnStage)
        .background {
            YapCameraReelCradle()
                .fill(Color.black)
                .padding(.top, -YapCameraReelCradle.rise)
                .ignoresSafeArea(.container, edges: .bottom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    // MARK: The Picture's Edge

    private var edge: some View {
        HStack(spacing: 0) {
            YapCameraFlipKey(state: state, actions: actions) {
                glyph("arrow.triangle.2.circlepath", ink: state.isBackCamera ? idle : .white.opacity(0.95))
            }
            Spacer(minLength: 0)
            YapCameraZoomed { lenses }
            Spacer(minLength: 0)
            YapCameraSoundSwitch(state: state, action: actions.toggleSound) {
                glyph(state.sound.symbolName, ink: state.sound.hasSound ? .white.opacity(0.95) : reading)
            }
        }
    }

    private func glyph(_ symbol: String, ink: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(ink)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .offset(y: 6)
    }

    private var lenses: some View {
        HStack(spacing: 0) {
            ForEach(state.lenses) { option in
                YapCameraLensKey(state: state, actions: actions, option: option) { isActive, label in
                    if isActive {
                        pill(label)
                    } else {
                        Text(label)
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                            .foregroundStyle(idle)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                            // On the black, and not on the picture's edge.
                            .offset(y: 6)
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: state.activeLensID)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_lens_picker")
    }

    private func pill(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 19, weight: .bold).monospacedDigit())
            .foregroundStyle(.white.opacity(0.95))
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .padding(.horizontal, 7)
            .frame(width: 62, height: 40)
            .background(reduceTransparency ? Color(hex: 0x0A0A0B) : .black.opacity(0.55), in: Capsule())
            .yapCameraGlass(in: Capsule(), isPlain: state.isOnStage || reduceTransparency)
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.1)], startPoint: .top, endPoint: .bottom), lineWidth: 1.25)
            )
            .shadow(color: .black.opacity(0.5), radius: 6, y: 3)
            .frame(height: 44)
            .contentShape(Rectangle())
    }

    // MARK: Transport

    private var transport: some View {
        ZStack {
            HStack(spacing: 0) {
                reel
                Spacer(minLength: 174)
                clock
            }
            bar
        }
    }

    private var bar: some View {
        YapCameraShutter(state: state, actions: actions, ring: Size.bar.height, showsSound: false, showsRing: false, touch: AnyShape(Capsule())) {
            Capsule()
                .fill(LinearGradient(colors: [Color(hex: 0xE2E2E0), Color(hex: 0xD2D2D0)], startPoint: .top, endPoint: .bottom))
                .yapMachinedEdge(Capsule(), light: 0.9, dark: 0.2)
                .overlay(alignment: .trailing) {
                    Circle().fill(Color.black.opacity(0.08))
                        .yapRecessedEdge(Circle(), light: 0.6, dark: 0.25)
                        .frame(width: Size.seat, height: Size.seat)
                        .padding(.trailing, (Size.bar.height - Size.seat) / 2)
                }
                .frame(width: Size.bar.width, height: Size.bar.height)
        }
        .overlay(alignment: .trailing) {
            YapCameraRecordKey(state: state, actions: actions) { isRecording in
                record(isRecording)
                    .frame(width: Size.seat, height: Size.seat)
                    .padding(.trailing, (Size.bar.height - Size.seat) / 2)
                    .frame(width: 58, height: Size.bar.height, alignment: .trailing)
                    .contentShape(Rectangle())
            }
        }
        .scaleEffect(state.isBusy ? 0.97 : 1)
        .animation(.easeOut(duration: 0.12), value: state.isBusy)
    }

    private func record(_ isRecording: Bool) -> some View {
        ZStack {
            if isRecording {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(YapCameraInk.coral)
                    .frame(width: 20, height: 20)
                    .transition(reduceMotion ? .identity : .scale(scale: 0.6).combined(with: .opacity))
            } else {
                YapCameraReelMark()
                    .fill(YapCameraInk.coral)
                    .frame(width: 30, height: 30)
                    .transition(reduceMotion ? .identity : .scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.8), value: isRecording)
    }

    /// The last capture, on the reel the tape goes to.
    private var reel: some View {
        ZStack {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !isTurning)) { context in
                rings.rotationEffect(.degrees(turned(at: context.date)))
            }
            YapCameraLastCapture(state: state, action: actions.openLast, width: 44, height: 44, radius: 22, shape: Circle())
        }
        .frame(width: Size.reel, height: Size.reel)
    }

    private var isTurning: Bool { state.isRecording && state.recordingStartedAt != nil && !reduceMotion }

    /// A twelfth of the way round in a second.
    private func turned(at date: Date) -> Double {
        guard isTurning, let since = state.recordingStartedAt else { return 0 }
        return (max(0, date.timeIntervalSince(since)) * 30).truncatingRemainder(dividingBy: 360)
    }

    private var rings: some View {
        Canvas { ctx, size in
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            for (ring, radius) in [25.5, 30].enumerated() {
                for third in 0..<3 {
                    // The gaps of one ring are beside the arcs of the other.
                    let start = Double(third) * 120 + Double(ring) * 60
                    let arc = Path {
                        $0.addArc(center: centre, radius: radius, startAngle: .degrees(start), endAngle: .degrees(start + 96), clockwise: false)
                    }
                    ctx.stroke(arc, with: .color(.white.opacity(0.3)), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var clock: some View {
        let type = Font.system(size: 15, weight: .semibold).monospacedDigit()
        if state.isRecording {
            YapCameraClipClock(since: state.recordingStartedAt) { clock in
                HStack(spacing: 6) {
                    Circle().fill(YapCameraInk.coral).frame(width: 7, height: 7)
                    Text(clock).font(type).foregroundStyle(.white)
                }
                .fixedSize()
            }
        } else {
            Text(state.quality)
                .font(type)
                .foregroundStyle(reading)
                .fixedSize()
                .accessibilityHidden(true)
        }
    }

    // MARK: Tape

    /// The tape under its needle, which comes down from the bar, and its way in from the reel.
    private func tape(_ width: CGFloat) -> some View {
        YapCameraClipProgress(state: state) { progress, _ in
            Canvas { ctx, size in
                draw(progress, in: ctx, width: size.width)
            }
        }
        // From the reel's lowest point, which is over this row, to where the needle ends under it.
        .padding(.top, -(Size.drop + 2))
        .padding(.bottom, -4)
        .frame(width: width)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func draw(_ progress: Double, in ctx: GraphicsContext, width: CGFloat) {
        let isClear = contrast == .increased
        let guide = GraphicsContext.Shading.color(Color(hex: isClear ? 0x4A4A4C : 0x1C1C1E))
        let left = GraphicsContext.Shading.color(Color(hex: isClear ? 0x6A6A6A : 0x383838))
        let cobalt = isClear ? Color(hex: 0x5C73FF) : YapCameraInk.cobalt
        let top = Size.drop + 2
        let y = top + Size.tape / 2
        let reel = Size.side + Size.reel / 2
        let needle = width / 2
        let start = reel + Size.leadIn, end = needle - Size.gap

        // The lead-in, round its rollers.
        var way = Path()
        way.move(to: CGPoint(x: reel, y: 0))
        way.addLine(to: CGPoint(x: reel, y: y - 10))
        way.addArc(center: CGPoint(x: reel + 10, y: y - 10), radius: 10, startAngle: .degrees(180), endAngle: .degrees(90), clockwise: true)
        way.addLine(to: CGPoint(x: end, y: y))
        ctx.stroke(way, with: guide, style: StrokeStyle(lineWidth: 2, lineCap: .round))
        for roller in [CGPoint(x: reel - 5.5, y: y - 11), CGPoint(x: reel + 7.5, y: y - 7.5)] {
            ctx.fill(Path(ellipseIn: CGRect(x: roller.x - 3, y: roller.y - 3, width: 6, height: 6)), with: guide)
        }

        func strip(from x: CGFloat, to end: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: x, y: y - 3, width: max(0, end - x), height: 6), cornerRadius: 3)
        }
        let recorded = YapCameraReelTape.recorded(progress: progress, length: Double(end - start))
        ctx.fill(strip(from: end - CGFloat(recorded), to: end), with: .color(cobalt.opacity(state.isPrivacyLocked ? 0.4 : 1)))
        let right = needle + Size.gap
        let remaining = YapCameraReelTape.remaining(progress: progress, length: Double(width - right))
        // It comes from off the deck: only the end at the needle is round while all of it is there.
        ctx.fill(strip(from: right, to: right + CGFloat(remaining)), with: left)

        let head = CGRect(x: needle - 1.25, y: 1, width: 2.5, height: top + Size.tape + 3)
        ctx.fill(Path(roundedRect: head, cornerRadius: 1.25), with: .color(.white.opacity(0.92)))
    }

    // MARK: Surfaces

    private var surfaces: some View {
        YapCameraSurfaceKeys(state: state, actions: actions, spacing: 0) { title, _, isSelected in
            Text(title.uppercased())
                .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                .kerning(0.6)
                .foregroundStyle(.white.opacity(isSelected ? 0.95 : contrast == .increased ? 0.8 : 0.45))
                .lineLimit(1)
                .frame(width: 76, height: 30)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
                .padding(.vertical, -7)
        }
    }
}

/// The black under the picture, going up a little along both of its sides, so that the picture ends in
/// round corners.
struct YapCameraReelCradle: Shape {
    static let radius: CGFloat = 34
    /// How far it goes up over the deck. The picture ends 14 points into it.
    static let rise: CGFloat = 20

    func path(in rect: CGRect) -> Path {
        let r = min(Self.radius, rect.width / 2, rect.height)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.minY), radius: r, startAngle: .degrees(180), endAngle: .degrees(90), clockwise: true)
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY + r))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.minY), radius: r, startAngle: .degrees(90), endAngle: .degrees(0), clockwise: true)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Record: four discs that run into each other.
struct YapCameraReelMark: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let radius = side * 0.3, out = side * 0.2
        var path = Path()
        for (x, y) in [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)] {
            path.addEllipse(in: CGRect(
                x: rect.midX + CGFloat(x) * out - radius, y: rect.midY + CGFloat(y) * out - radius, width: radius * 2, height: radius * 2))
        }
        return path
    }
}
