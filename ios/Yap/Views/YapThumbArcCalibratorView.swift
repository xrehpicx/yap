import SwiftUI
import YapCore

/// Keyboard Studio → Thumb Arc: one sweep of a thumb across the keys, and the letters bend to
/// follow it.
///
/// The keyboard stands at the bottom of the screen at its real size, where a thumb is when it
/// types. The sweep is taken in its own points, which is what `YapThumbArcGeometry` is fitted in
/// and what the layout engine bends the rows by.
struct YapThumbArcCalibratorView: View {
    @ObservedObject var session: YapStudioSession
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The sweep, in the keyboard's points.
    @State private var sweep: [CGPoint] = []
    @State private var fitted: YapThumbArcGeometry?
    @State private var isSweeping = false
    @State private var hasMissed = false

    private var saved: YapThumbArcGeometry? { session.customization.layout.thumbArc }
    private var shown: YapThumbArcGeometry? { fitted ?? (sweep.isEmpty ? saved : nil) }

    var body: some View {
        NavigationStack {
            GeometryReader { place in
                let painter = YapStudioPainter(look: look, width: place.size.width)
                let deck = CGPoint(x: 0, y: place.size.height - painter.size.height)
                ZStack(alignment: .top) {
                    YapStudioDeckLayers(
                        painter: painter, scale: 1, moment: YapStudioMoment(holdsStill: true), trail: YapGlideTrailGeometry()
                    )
                    .frame(width: painter.size.width, height: painter.size.height)
                    .opacity(isSweeping ? 0.45 : 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .accessibilityHidden(true)

                    Canvas { context, _ in
                        drawSweep(in: &context, deck: deck)
                    }
                    .contentShape(Rectangle())
                    .gesture(sweeping(deck: deck, width: place.size.width))
                    .accessibilityElement()
                    .accessibilityLabel("Keyboard")
                    .accessibilityValue(status)

                    instructions(width: place.size.width)
                        .padding(.horizontal, 28)
                        .padding(.top, 20)
                }
            }
            .background(YapTheme.background.ignoresSafeArea())
            .navigationTitle("Thumb Arc")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        session.change { $0.layout.thumbArc = fitted }
                        YapHaptics.success()
                        dismiss()
                    }
                    .disabled(fitted == nil)
                    .accessibilityIdentifier("thumb_arc_save")
                }
            }
        }
    }

    /// The keyboard with its letters bent the way the sweep went, together and not split: a
    /// split deck does not bend.
    private var look: YapStudioLook {
        var look = session.look(model: model, isSystemDark: colorScheme == .dark)
        look.customization.layout.splitsDeck = false
        look.customization.layout.thumbArc = shown
        look.canvas = .clean
        // On a keyboard with no letters there would be nothing to see bend.
        if look.customization.craft.variant(theme: look.theme, isDark: look.isDark).hidesLetterLegends {
            look.theme = .systemGlass
        }
        return look
    }

    // MARK: - Words

    private var status: String {
        if let fitted { return fitted.hand == .right ? "Right thumb, fitted" : "Left thumb, fitted" }
        if hasMissed { return "That sweep did not fit" }
        return saved == nil ? "No arc yet" : "Showing your saved arc"
    }

    private func instructions(width: CGFloat) -> some View {
        VStack(spacing: 10) {
            Text(headline)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if fitted != nil || hasMissed {
                    Button("Try Again") { clear() }
                        .accessibilityIdentifier("thumb_arc_retry")
                } else {
                    // For anyone who cannot sweep, or would rather not.
                    Menu("Use a Typical Arc") {
                        Button("Left Thumb") { fit(Self.typical(.left, width: width), width: width) }
                        Button("Right Thumb") { fit(Self.typical(.right, width: width), width: width) }
                    }
                }
                if saved != nil {
                    Button("Remove Arc", role: .destructive) {
                        session.change { $0.layout.thumbArc = nil }
                        YapHaptics.light()
                        clear()
                    }
                    .accessibilityIdentifier("thumb_arc_remove")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.top, 4)
        }
        .opacity(isSweeping ? 0.25 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: isSweeping)
        .allowsHitTesting(!isSweeping)
    }

    private var headline: String {
        if let fitted { return fitted.hand == .right ? "Right Thumb" : "Left Thumb" }
        return hasMissed ? "Let’s Try That Again" : "Sweep Your Thumb Once"
    }

    private var detail: String {
        if fitted != nil { return "The letters now follow the arc your thumb drew. Save it, or sweep again." }
        if hasMissed {
            return "That was too short, or too straight, to be a thumb’s arc. Keep your thumb on the screen from one side of the keys to the other."
        }
        return "Hold your iPhone as you do when you type with one hand. Swing your thumb across the keys, from one side to the other, in the arc that comes naturally."
    }

    // MARK: - The sweep

    private func sweeping(deck: CGPoint, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !isSweeping {
                    isSweeping = true
                    hasMissed = false
                    fitted = nil
                    sweep = []
                }
                let point = CGPoint(x: value.location.x - deck.x, y: value.location.y - deck.y)
                // A thumb that rests adds nothing, and would pull the circle toward where it did.
                if let last = sweep.last, hypot(point.x - last.x, point.y - last.y) < 3 { return }
                sweep.append(point)
            }
            .onEnded { _ in
                isSweeping = false
                // A tap is not a sweep that went wrong.
                guard sweep.count > 2 else {
                    sweep = []
                    return
                }
                fit(sweep, width: width)
            }
    }

    private func fit(_ samples: [CGPoint], width: CGFloat) {
        sweep = samples
        fitted = YapThumbArcGeometry(samples: samples, deckWidth: width)
        hasMissed = fitted == nil
        if fitted == nil { YapHaptics.warning() } else { YapHaptics.success() }
    }

    private func clear() {
        sweep = []
        fitted = nil
        hasMissed = false
    }

    /// About where most thumbs go: round a joint just off the bottom corner.
    private static func typical(_ hand: YapThumbHand, width: CGFloat) -> [CGPoint] {
        let center = CGPoint(x: hand == .right ? width * 0.96 : width * 0.04, y: 330)
        let radius = width * 0.62
        return stride(from: 0.16, through: 0.52, by: 0.02).map { turn in
            let angle = Double.pi * turn
            let across = CGFloat(cos(angle)) * radius
            return CGPoint(x: hand == .right ? center.x - across : center.x + across, y: center.y - CGFloat(sin(angle)) * radius)
        }
    }

    // MARK: - Drawing

    private func drawSweep(in context: inout GraphicsContext, deck: CGPoint) {
        func placed(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + deck.x, y: point.y + deck.y) }
        if sweep.count > 1 {
            var path = Path()
            path.addLines(sweep.map(placed))
            context.stroke(
                path, with: .color(YapTheme.textPrimary.opacity(fitted == nil ? 0.55 : 0.2)),
                style: StrokeStyle(lineWidth: fitted == nil ? 5 : 3, lineCap: .round, lineJoin: .round)
            )
        }
        guard let arc = shown else { return }
        var curve = Path()
        curve.addLines((0...60).map { placed(arc.point(at: Double($0) / 60)) })
        context.stroke(curve, with: .color(YapTheme.accent), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        for end in [0.0, 1.0] {
            let point = placed(arc.point(at: end))
            context.fill(Path(ellipseIn: CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)), with: .color(YapTheme.accent))
        }
    }
}
