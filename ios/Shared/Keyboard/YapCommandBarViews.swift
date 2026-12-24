import SwiftUI
import UIKit
import YapCore

// What the Customization Studio can put on the bar over the keys. `YapKeyboardView` lays them
// out, by the frames `YapCommandBarLayout.placements` gives; each of these draws one of them in
// the theme's colors and says what was tapped.

// MARK: - The palette by a safelight

extension YapKeyboardPalette {
    /// Everything by a red safelight, as `YapKeyboardSurfacePalette.safelit` has the keys.
    var safelit: YapKeyboardPalette {
        func red(_ color: Color) -> Color {
            Color(uiColor: UIColor(YapDarkroomSchedule.safelit(YapThemeColor(UIColor(color)))))
        }
        func tone(_ tone: YapKeycapTone?) -> YapKeycapTone? {
            guard var tone else { return nil }
            tone.fill = red(tone.fill)
            tone.pressedFill = red(tone.pressedFill)
            tone.label = red(tone.label)
            tone.caption = red(tone.caption)
            return tone
        }
        var lit = self
        for path in [
            \YapKeyboardPalette.key, \.keyPressed, \.functionKey, \.functionKeyPressed, \.keyShadow, \.label, \.secondaryLabel,
            \.keyLabel, \.keySecondaryLabel, \.functionKeyLabel, \.divider, \.candidateLabel, \.activeCandidateFill,
            \.activeCandidateLabel
        ] as [WritableKeyPath<YapKeyboardPalette, Color>] {
            lit[keyPath: path] = red(self[keyPath: path])
        }
        lit.backdrop = Color(uiColor: UIColor(YapKeyboardSurfacePalette.safelightTray))
        lit.spaceTone = tone(spaceTone)
        lit.deleteTone = tone(deleteTone)
        lit.returnTone = tone(returnTone)
        return lit
    }
}

// MARK: - The meter

/// The voice, on the instrument the user chose.
struct YapInstrumentView: View {
    let instrument: YapWaveformInstrument
    let level: Double
    let isActive: Bool
    let tint: Color
    let ink: Color

    /// Outside the view's state: it changes with every frame, and no frame is drawn for that.
    @MainActor
    private final class Box {
        var meter = YapInstrumentMeter()
        var last: Date?

        func advance(to date: Date, level: Double) -> YapInstrumentMeter {
            meter.advance(level: level, by: last.map { date.timeIntervalSince($0) } ?? 0)
            last = date
            return meter
        }
    }

    @State private var box = Box()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.25 : 1.0 / 30, paused: !isActive)) { timeline in
            let meter = box.advance(to: timeline.date, level: isActive ? level : 0)
            Canvas { context, size in draw(meter, in: &context, size: size) }
        }
        .accessibilityHidden(true)
    }

    private func draw(_ meter: YapInstrumentMeter, in context: inout GraphicsContext, size: CGSize) {
        switch instrument {
        case .vuNeedle:
            let pivot = CGPoint(x: size.width / 2, y: size.height * 1.15)
            let reach = size.height * 1.05
            for step in 0...8 {
                let angle = Angle(degrees: -45 + 90 * Double(step) / 8 - 90)
                var tick = Path()
                tick.move(to: point(from: pivot, angle, reach * 0.86))
                tick.addLine(to: point(from: pivot, angle, reach * (step % 4 == 0 ? 1 : 0.94)))
                context.stroke(tick, with: .color(step >= 6 ? tint : ink.opacity(0.5)), lineWidth: 1)
            }
            var needle = Path()
            needle.move(to: point(from: pivot, Angle(degrees: meter.needleAngle - 90), reach * 0.2))
            needle.addLine(to: point(from: pivot, Angle(degrees: meter.needleAngle - 90), reach * 0.97))
            context.stroke(needle, with: .color(tint), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        case .ledLadder:
            let count = 12
            let ladder = meter.ladder(of: count)
            let pitch = size.width / CGFloat(count)
            for index in 0..<count {
                let lamp = CGRect(x: CGFloat(index) * pitch + 1, y: size.height * 0.25, width: pitch - 2, height: size.height * 0.5)
                let isLit = index < ladder.lit || index == ladder.peak
                context.fill(Path(roundedRect: lamp, cornerRadius: 1), with: .color(isLit ? tint : ink.opacity(0.15)))
            }
        case .dotMatrix:
            let rows = 5, columns = max(Int(size.width / 5), 1)
            let pitch = CGSize(width: size.width / CGFloat(columns), height: size.height / CGFloat(rows))
            for (column, lit) in meter.matrix(columns: columns, rows: rows).enumerated() {
                for row in 0..<rows {
                    let dot = CGRect(
                        x: CGFloat(column) * pitch.width + pitch.width / 2 - 1.25,
                        y: size.height - (CGFloat(row) + 0.5) * pitch.height - 1.25, width: 2.5, height: 2.5
                    )
                    context.fill(Path(ellipseIn: dot), with: .color(row < lit ? tint : ink.opacity(0.14)))
                }
            }
        case .oscilloscope:
            var trace = Path()
            let points = meter.trace(points: max(Int(size.width / 2), 2))
            trace.addLines(points.enumerated().map { index, value in
                CGPoint(
                    x: size.width * CGFloat(index) / CGFloat(max(points.count - 1, 1)),
                    y: size.height / 2 - CGFloat(value) * size.height * 0.46
                )
            })
            context.stroke(trace, with: .color(tint), lineWidth: 1.25)
        case .spinningPlatter:
            let side = min(size.width, size.height)
            let disc = CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
            context.fill(Path(ellipseIn: disc), with: .color(ink.opacity(0.85)))
            for groove in 1...2 {
                context.stroke(
                    Path(ellipseIn: disc.insetBy(dx: CGFloat(groove) * side * 0.13, dy: CGFloat(groove) * side * 0.13)),
                    with: .color(.white.opacity(0.14)), lineWidth: 0.5
                )
            }
            context.fill(Path(ellipseIn: disc.insetBy(dx: side * 0.36, dy: side * 0.36)), with: .color(tint))
            var mark = Path()
            let center = CGPoint(x: disc.midX, y: disc.midY)
            mark.move(to: point(from: center, Angle(degrees: meter.platterAngle), side * 0.18))
            mark.addLine(to: point(from: center, Angle(degrees: meter.platterAngle), side * 0.46))
            context.stroke(mark, with: .color(.white.opacity(0.8)), lineWidth: 1)
        }
    }

    private func point(from center: CGPoint, _ angle: Angle, _ distance: CGFloat) -> CGPoint {
        CGPoint(x: center.x + CGFloat(cos(angle.radians)) * distance, y: center.y + CGFloat(sin(angle.radians)) * distance)
    }
}

// MARK: - The microphone's cap

/// The microphone key as a record button, a shutter release or a warm lamp.
struct YapMicCapView: View {
    let personality: YapMicCapPersonality
    let phase: YapKeyboardVoicePhase
    let level: Double
    let ink: Color

    var body: some View {
        let lamp = personality.lamp(phase: phase, level: level)
        switch personality {
        case .recButton:
            Circle().strokeBorder(ink.opacity(0.35), lineWidth: 1.5)
                .overlay {
                    // Round at rest and square while it records, as on a camera.
                    RoundedRectangle(cornerRadius: phase.isListening ? 3 : 12, style: .continuous)
                        .fill(Color(red: 0.9, green: 0.2, blue: 0.17).opacity(0.7 + 0.3 * lamp))
                        .padding(phase.isListening ? 9 : 5)
                }
        case .shutterRelease:
            Circle()
                .fill(LinearGradient(colors: [Color(white: 0.95), Color(white: 0.62)], startPoint: .top, endPoint: .bottom))
                .overlay {
                    Circle()
                        .strokeBorder(lamp > 0 ? Color.red.opacity(min(lamp + 0.3, 1)) : Color.black.opacity(0.25), lineWidth: 1.5)
                        .padding(6)
                }
        case .warmthLampRing:
            Circle().strokeBorder(Color(red: 1, green: 0.64, blue: 0.29).opacity(0.2 + 0.8 * lamp), lineWidth: 3)
        }
    }

    /// Whether the cap says by itself what a press does. A cold microphone never does: its
    /// arrow out of the app is on every cap.
    static func hidesGlyph(_ personality: YapMicCapPersonality, phase: YapKeyboardVoicePhase) -> Bool {
        personality != .warmthLampRing && (phase == .ready || phase.isListening)
    }
}

// MARK: - The tone dial

/// A knurled wheel seen from the side: a drag turns it a notch at a time.
struct YapToneDialView: View {
    let tone: YapToneDialSetting
    let palette: YapKeyboardPalette
    let height: CGFloat
    let onTurn: (YapToneDialSetting, _ notches: Int) -> Void

    @State private var dial = YapToneDial()
    @State private var isTurning = false
    @State private var drift: CGFloat = 0

    var body: some View {
        VStack(spacing: 2) {
            Text(tone.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.label)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Canvas { context, size in
                Self.drawDial(in: &context, size: size, tone: tone, drift: drift, labelColor: palette.label)
            }
            .frame(height: 9)
            .background(palette.functionKey, in: RoundedRectangle(cornerRadius: 3))
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .frame(height: height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    if !isTurning {
                        isTurning = true
                        dial = YapToneDial(setting: tone)
                        dial.beginDrag()
                    }
                    drift = value.translation.width
                    let notches = dial.drag(translation: Double(value.translation.width))
                    if notches > 0 { onTurn(dial.setting, notches) }
                }
                .onEnded { _ in
                    dial.endDrag()
                    isTurning = false
                    drift = 0
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tone")
        .accessibilityValue(tone.title)
        .accessibilityAdjustableAction { direction in
            let all = YapToneDialSetting.allCases
            guard let index = all.firstIndex(of: tone) else { return }
            let next = direction == .increment ? min(index + 1, all.count - 1) : max(index - 1, 0)
            if next != index { onTurn(all[next], 1) }
        }
        .accessibilityIdentifier("yap_bar_tone_dial")
    }

    private static func drawDial(
        in context: inout GraphicsContext, size: CGSize, tone: YapToneDialSetting, drift: CGFloat, labelColor: Color
    ) {
        // Ribs closer together toward the ends: the wheel turns away from the eye there.
        let count = 15
        let driftOffset = (drift / 6).truncatingRemainder(dividingBy: 1)
        let halfWidth = size.width / 2
        for index in 0..<count {
            let fraction = (CGFloat(index) + driftOffset) / CGFloat(count)
            let turn = fraction * .pi
            let x = halfWidth - cos(turn) * halfWidth
            let opacity = 0.15 + 0.45 * sin(turn)
            let rect = CGRect(x: x - 0.5, y: 0, width: 1, height: size.height)
            context.fill(Path(rect), with: .color(labelColor.opacity(opacity)))
        }
        let toneIndex = CGFloat(YapToneDialSetting.allCases.firstIndex(of: tone) ?? 0)
        let maxIndex = CGFloat(max(YapToneDialSetting.allCases.count - 1, 1))
        let share = toneIndex / maxIndex
        let markerX = 3 + share * (size.width - 8)
        let markerRect = CGRect(x: markerX, y: 0, width: 2, height: size.height)
        context.fill(Path(markerRect), with: .color(YapTheme.accent))
    }
}

// MARK: - The blend

/// From a keyboard that is all microphone to one that is all keys, on the bar's top edge. Only
/// there for someone who has set the slider in the Studio.
struct YapBlendSlider: View {
    let blend: Double
    let palette: YapKeyboardPalette
    let onChange: (Double) -> Void
    let onPosture: () -> Void

    @State private var position: Double?
    @State private var posture: YapVoiceKeyBlend.Posture?

    private static let width: CGFloat = 132
    private static let thumb: CGFloat = 26

    var body: some View {
        let shown = position ?? blend
        ZStack(alignment: .leading) {
            Capsule().fill(palette.label.opacity(0.14)).frame(height: 2)
            Capsule().fill(palette.label.opacity(0.5))
                .frame(width: Self.thumb, height: 4)
                .offset(x: CGFloat(shown) * (Self.width - Self.thumb))
        }
        .frame(width: Self.width, height: 11)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    let moved = blend + Double(value.translation.width / (Self.width - Self.thumb))
                    let next = min(max(moved, 0), 1)
                    let before = posture ?? YapVoiceKeyBlend.posture(blend)
                    let now = YapVoiceKeyBlend.posture(next, current: before)
                    position = next
                    // A tick where one posture gives way to the next. The keyboard itself changes
                    // when the finger lifts: it would lay itself out for every point of the drag.
                    if now != before { onPosture() }
                    posture = now
                }
                .onEnded { _ in
                    if let position { onChange(position) }
                    position = nil
                    posture = nil
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Voice and Keys")
        .accessibilityValue("\(Int((shown * 100).rounded())) percent keys")
        .accessibilityAdjustableAction { direction in
            onChange(min(max(blend + (direction == .increment ? 0.25 : -0.25), 0), 1))
        }
        .accessibilityIdentifier("yap_bar_blend")
    }
}

// MARK: - Lamps

/// Whether Yap learns from this field: a small brain, green while it does, amber with a pause
/// mark while that is paused, and grey and struck out where it never does. A tap says so in words
/// and what can be done about it.
struct YapLearningLampView: View {
    let state: YapLearningLamp
    let palette: YapKeyboardPalette
    let height: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: Self.symbolName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .overlay { if state == .off { strike } }
                .frame(width: 20, height: 20)
                .background(Circle().fill(tint.opacity(state == .off ? 0 : 0.16)))
                .overlay(alignment: .bottomTrailing) { if state == .paused { pauseMark } }
                .frame(width: Self.width, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Learning Indicator")
        .accessibilityValue(value)
        .accessibilityHint("Says what this means, and lets you pause it or hide it")
        .accessibilityIdentifier("yap_bar_learning_lamp")
    }

    static let symbolName = "brain"
    static let width: CGFloat = 24

    private var tint: Color {
        switch state {
        case .active: return YapTheme.success
        case .paused: return YapTheme.warning
        case .off: return palette.secondaryLabel
        }
    }

    private var value: String {
        switch state {
        case .active: return "On in fields like this"
        case .paused: return "Paused in fields like this"
        case .off: return "Off here"
        }
    }

    /// Not by color alone: the mark is there for someone who does not see green from amber.
    private var pauseMark: some View {
        Image(systemName: "pause.circle.fill")
            .font(.system(size: 9, weight: .bold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(Color.black, tint)
            .offset(x: 2, y: 2)
    }

    private var strike: some View {
        Capsule()
            .fill(tint)
            .frame(width: 17, height: 1.5)
            .rotationEffect(.degrees(-45))
    }
}

/// Every key counts as it is pressed, and nothing is guessed.
struct YapExactLampView: View {
    let palette: YapKeyboardPalette
    let height: CGFloat

    var body: some View {
        Image(systemName: "scope")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.secondaryLabel)
            .frame(width: 20, height: height)
            .accessibilityLabel("Exact Mode")
            .accessibilityIdentifier("yap_bar_exact_lamp")
    }
}

// MARK: - A row of chips

/// One line of small keycaps that scrolls sideways where it does not fit, with a way out at
/// its end.
struct YapBarChips: View {
    struct Chip: Identifiable {
        let id: String
        var title: String
        var symbol: String?
        var isOn = false
        let action: () -> Void
    }

    var heading: String?
    let chips: [Chip]
    var emptyText = ""
    let palette: YapKeyboardPalette
    let height: CGFloat
    let feedback: YapKeyboardFeedbackController
    var onClose: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let heading {
                        Text(heading)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.secondaryLabel)
                            .fixedSize()
                    }
                    if chips.isEmpty {
                        Text(emptyText)
                            .font(.system(size: 13))
                            .foregroundStyle(palette.secondaryLabel)
                            .fixedSize()
                    }
                    ForEach(chips) { chip in
                        Button {
                            feedback.tap()
                            chip.action()
                        } label: {
                            HStack(spacing: 4) {
                                if let symbol = chip.symbol {
                                    Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                                }
                                if !chip.title.isEmpty {
                                    Text(chip.title).font(.system(size: 14, weight: chip.isOn ? .semibold : .regular)).lineLimit(1)
                                }
                            }
                            .foregroundStyle(chip.isOn ? palette.activeCandidateLabel : palette.label)
                            .padding(.horizontal, 10)
                            .frame(minWidth: 34)
                            .frame(maxWidth: 220)
                            .frame(height: max(height - 14, 24))
                            .background(chip.isOn ? palette.activeCandidateFill : palette.functionKey, in: Capsule())
                            .frame(height: height)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(chip.title.isEmpty ? chip.id : chip.title)
                        .accessibilityAddTraits(chip.isOn ? .isSelected : [])
                        .accessibilityIdentifier("yap_bar_chip_\(chip.id)")
                    }
                }
                .padding(.horizontal, 8)
            }
            .yapWithoutScrollEdgeEffect()
            if let onClose {
                Button {
                    feedback.tap()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.secondaryLabel)
                        .frame(width: 32, height: height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("yap_bar_panel_close")
            }
        }
        .frame(height: height)
    }
}

// MARK: - The proof strip

/// A dictation that waits: flick it down to insert it and left to throw it away, and tap a
/// word for what else it may have been.
struct YapProofStripView: View {
    @ObservedObject var studio: YapKeyboardStudio
    let palette: YapKeyboardPalette
    let height: CGFloat
    let feedback: YapKeyboardFeedbackController

    @State private var pull: CGSize = .zero

    private var replacing: Int? {
        if case .replacing(let word) = studio.proof.state { return word }
        return nil
    }

    var body: some View {
        HStack(spacing: 0) {
            if let replacing {
                YapBarChips(
                    chips: studio.replacements(for: replacing).map { text in
                        .init(id: text, title: text) { studio.replaceProofWord(with: text) }
                    },
                    emptyText: "No other guesses", palette: palette, height: height, feedback: feedback,
                    onClose: { studio.tapProofWord(replacing) }
                )
            } else {
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(studio.proof.words) { word in
                                Text(word.text)
                                    .font(.system(size: 15))
                                    .foregroundStyle(palette.label)
                                    .frame(height: height)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        feedback.tap()
                                        studio.tapProofWord(word.id)
                                    }
                                    .accessibilityAddTraits(.isButton)
                                    .id(word.id)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                    .onChange(of: studio.proof.words.count, initial: true) { _, count in
                        // The end of it: the newest words are the ones to check.
                        reader.scrollTo(count - 1, anchor: .trailing)
                    }
                }
                .yapWithoutScrollEdgeEffect()
                .offset(x: min(pull.width, 0) * 0.3, y: max(pull.height, 0) * 0.3)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { value in
                            // Along the strip it scrolls; only down is followed.
                            pull = value.translation.height > abs(value.translation.width) ? value.translation : .zero
                        }
                        .onEnded { value in
                            pull = .zero
                            guard value.translation.height > abs(value.translation.width) else { return }
                            feedback.barTap()
                            studio.flickProof(dx: value.translation.width, dy: value.translation.height)
                        }
                )
                button("trash", "Discard", "yap_bar_proof_discard") { studio.discardProof() }
                    // The flick to the left starts here: the words themselves scroll that way.
                    .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { value in
                        studio.flickProof(dx: value.translation.width, dy: value.translation.height)
                    })
                button("arrow.down.to.line", "Insert", "yap_bar_proof_insert") { studio.insertProof() }
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yap_bar_proof")
    }

    private func button(_ symbol: String, _ title: String, _ identifier: String, _ action: @escaping () -> Void) -> some View {
        Button {
            feedback.tap()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(palette.label)
                .frame(width: 36, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Names

extension YapSelectionPill {
    var title: String {
        switch self {
        case .cut: return "Cut"
        case .copy: return "Copy"
        case .cycleCase: return "Case"
        case .bold: return "Bold"
        case .inlineCode: return "Code"
        case .quote: return "Quote"
        case .bulletList: return "Bullets"
        case .checklist: return "Checklist"
        case .cleanLinks: return "Clean Links"
        case .speakEdit: return "Speak"
        }
    }

    var symbolName: String {
        switch self {
        case .cut: return "scissors"
        case .copy: return "doc.on.doc"
        case .cycleCase: return "textformat"
        case .bold: return "bold"
        case .inlineCode: return "chevron.left.forwardslash.chevron.right"
        case .quote: return "quote.opening"
        case .bulletList: return "list.bullet"
        case .checklist: return "checklist"
        case .cleanLinks: return "link"
        case .speakEdit: return "mic"
        }
    }
}

extension UIScrollView {
    /// The same for UIKit: from iOS 26 on the system blurs what is near the edges of a scroll view,
    /// and on a strip as low as the bar that is all of it.
    func yapHideScrollEdgeEffects() {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            for effect in [topEdgeEffect, bottomEdgeEffect, leftEdgeEffect, rightEdgeEffect] { effect.isHidden = true }
        }
        #endif
    }
}

extension View {
    /// Prevents iOS 26+ Liquid Glass scroll-edge blur from covering what scrolls in the keyboard:
    /// the strips on the bar (44 pt tall) and the lists in the drawers.
    @ViewBuilder
    func yapWithoutScrollEdgeEffect() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectHidden(true, for: .all)
        } else {
            self
        }
        #else
        self
        #endif
    }
}
