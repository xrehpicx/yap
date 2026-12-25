import SwiftUI
import UIKit
import YapCore

// Focusing by hand, peaking, zebras and the long exposure, as they are on the screen: a second row under
// the button at the top, the wheel over the deck, the loupe, and how much of an exposure is left.

// MARK: - The Row

/// Under the row with Natural, the shapes and the recipes (`YapCameraCraftStrip`). Every key is 44 points
/// to the touch.
struct YapCameraAssistStrip: View {
    @ObservedObject var assist: YapCameraAssist
    /// This camera can be told where to put its lens.
    let canFocus: Bool
    /// The saved Privacy Lock, read again for every key.
    let isLockedNow: () -> Bool
    let toggleFocus: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                if canFocus {
                    key(YapFocusMode.manual.rawValue, isOn: assist.focus.isManual, action: toggleFocus)
                        .accessibilityLabel("Manual Focus")
                        .accessibilityIdentifier("camera_manual_focus")
                    mark
                }
                key("Peaking", isOn: assist.showsPeaks) { assist.showsPeaks.toggle() }
                    .accessibilityHint("Marks what is in focus")
                    .accessibilityIdentifier("camera_peaking")
                key("Zebras", isOn: assist.showsZebras) { assist.showsZebras.toggle() }
                    .accessibilityHint("Marks what is too bright")
                    .accessibilityIdentifier("camera_zebras")
                mark
                Image(systemName: "timer")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(assist.exposure == .off ? 0.72 : 1))
                    .padding(.leading, 9)
                    .accessibilityHidden(true)
                ForEach(YapLongExposureLength.choices, id: \.self) { length in
                    // The one that is on is switched off by its own key.
                    key(length.label, isOn: assist.exposure == length) { assist.exposure = assist.exposure == length ? .off : length }
                        .accessibilityLabel("Long Exposure, \(length.spoken)")
                        .accessibilityIdentifier("camera_exposure_\(length.label)")
                }
            }
            .padding(.horizontal, 6)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: 44)
        .clipShape(Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Focus and Exposure")
        .accessibilityIdentifier("camera_assist_strip")
    }

    private var mark: some View {
        Rectangle().fill(Color.white.opacity(0.2)).frame(width: 1, height: 18).accessibilityHidden(true)
    }

    private func key(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button {
            guard !isLockedNow() else { return }
            YapHaptics.light()
            action()
        } label: {
            Text(title)
                .lineLimit(1)
                .fixedSize()
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(isOn ? 1 : 0.72))
                .padding(.horizontal, 9)
                .frame(height: 34)
                .background(Color.white.opacity(isOn ? 0.24 : 0), in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - The Wheel

/// The focus, from Near to Far, in the materials of the camera's theme: it stands on the housing. AF on its
/// left gives the lens back to the camera, and the glass on its right is the loupe's switch.
struct YapFocusWheel: View {
    let theme: YapCameraThemeID
    let deck: YapDeck
    let position: Double
    let usesLoupe: Bool
    /// The lens can go back to the camera now: not in the middle of a clip.
    let canRelease: Bool
    let turn: (Double) -> Void
    let rest: () -> Void
    let release: () -> Void
    let toggleLoupe: () -> Void

    @GestureState private var isDown = false
    @State private var start: Double?
    @State private var click = UISelectionFeedbackGenerator()

    /// The needle, in the ink the theme has for it.
    private var needle: Color {
        switch theme {
        case .plate: return YapCameraInk.plateOrange
        case .lightMeter: return YapCameraInk.amber
        case .limeGrid: return YapCameraInk.lime
        case .heritage: return YapCameraInk.vermilion
        // As the one on its tape: its red is for clips, and its blue for what is on them.
        case .reel: return .white.opacity(0.92)
        case .classic, .slipstream, .glass, .dataBack: return Color(hex: 0xFF5A1F)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: release) {
                Text(YapFocusMode.auto.rawValue)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(deck.ink.opacity(canRelease ? 1 : 0.4))
                    .frame(width: 50, height: 52)
                    .contentShape(Rectangle())
            }
            .disabled(!canRelease)
            .accessibilityLabel("Autofocus")
            .accessibilityIdentifier("camera_autofocus")
            seam
            wheel
            seam
            Button(action: toggleLoupe) {
                Image(systemName: usesLoupe ? "plus.magnifyingglass" : "magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(usesLoupe ? needleOnDeck : deck.ink2)
                    .frame(width: 50, height: 52)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Focus Loupe")
            .accessibilityValue(usesLoupe ? "On" : "Off")
            .accessibilityHint("Magnifies the middle of the picture while you focus")
            .accessibilityIdentifier("camera_focus_loupe_toggle")
        }
        .buttonStyle(.plain)
        .frame(height: 52)
        .background(housing)
        .clipShape(shape)
        .overlay(shape.strokeBorder(deck.dark ? Color.white.opacity(0.16) : Color.black.opacity(0.14), lineWidth: 1).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .frame(maxWidth: 460)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("camera_focus_wheel")
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 15, style: .continuous) }

    /// Lime and amber are for black: on a light housing orange is the only one of them that can be seen.
    private var needleOnDeck: Color { deck.dark ? needle : Color(hex: 0xD63F0A) }

    /// Glass has no housing.
    @ViewBuilder
    private var housing: some View {
        if theme == .glass {
            shape.fill(.ultraThinMaterial).overlay(shape.fill(Color.black.opacity(0.28)))
        } else {
            shape.fill(deck.chassis).overlay(YapCameraGrain(strength: 0.06))
        }
    }

    private var seam: some View {
        Rectangle().fill(deck.ink.opacity(0.14)).frame(width: 1, height: 26).accessibilityHidden(true)
    }

    private var wheel: some View {
        Canvas { context, size in
            let middle = size.width / 2
            for mark in 0...YapFocusScale.marks {
                let x = middle + YapFocusScale.offset(ofMark: mark, at: position)
                guard x > -2, x < size.width + 2 else { continue }
                // They turn away towards the sides, as on a wheel.
                let away = Double(min(1, abs(x - middle) / middle))
                let isLong = mark.isMultiple(of: 5)
                let height: CGFloat = isLong ? 15 : 9
                let y: CGFloat = 27 - height / 2 + 6
                context.fill(
                    Path(CGRect(x: x - 0.75, y: y, width: 1.5, height: height)),
                    with: .color(deck.ink.opacity((isLong ? 0.85 : 0.45) * (1.0 - away * 0.75))))
            }
            context.fill(
                Path(roundedRect: CGRect(x: middle - 1.25, y: 21, width: 2.5, height: 24), cornerRadius: 1.25), with: .color(needleOnDeck))
        }
        .overlay(alignment: .top) {
            HStack {
                Text("Near")
                Spacer(minLength: 0)
                Text("Far")
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(deck.ink.opacity(0.72))
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($isDown) { _, isDown, _ in isDown = true }
                .onChanged { value in
                    let from = start ?? position
                    if start == nil {
                        start = from
                        click.prepare()
                    }
                    turn(YapFocusScale.position(from: from, draggedBy: value.translation.width))
                }
        )
        // Also when the touch is taken away and never ends.
        .onChange(of: isDown) { _, isDown in
            guard !isDown else { return }
            start = nil
            rest()
        }
        .onChange(of: YapFocusScale.mark(at: position)) {
            guard isDown else { return }
            click.selectionChanged()
            click.prepare()
        }
        .accessibilityElement()
        .accessibilityLabel("Focus")
        .accessibilityValue(YapFocusScale.spoken(position))
        .accessibilityAdjustableAction { direction in
            turn(YapFocusScale.clamped(position + (direction == .increment ? 1 : -1) * YapFocusScale.spokenStep))
            rest()
        }
        .accessibilityIdentifier("camera_focus_dial")
    }
}

// MARK: - The Loupe

/// The edge of the loupe, over what is drawn in it.
struct YapLoupeRim: View {
    var body: some View {
        Circle()
            .strokeBorder(Color.white.opacity(0.9), lineWidth: 1.5)
            .overlay(Circle().strokeBorder(Color.black.opacity(0.35), lineWidth: 1).padding(1.5))
            .overlay {
                // Where the middle is, without covering it.
                ForEach(0..<4) { quarter in
                    Rectangle().fill(Color.white.opacity(0.8)).frame(width: 1, height: 9)
                        .offset(y: -YapFocusLoupe.diameter / 2 + 11)
                        .rotationEffect(.degrees(Double(quarter) * 90))
                }
            }
            .overlay(alignment: .bottom) {
                Text("\(Int(YapFocusLoupe.magnification))×")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .offset(y: 9)
            }
    }
}

// MARK: - How Much Is Left

/// Over the deck while a long exposure is being taken. The shutter ends it early.
struct YapLongExposureProgress: View {
    let shot: YapLongExposureShot

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20)) { context in
            let past = min(shot.duration, max(0, context.date.timeIntervalSince(shot.startedAt)))
            HStack(spacing: 10) {
                Text(past < shot.duration ? "Hold still" : "Finishing").font(.footnote.weight(.semibold))
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(width: 96, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Color(hex: 0xFF5A1F)).frame(width: 96 * past / shot.duration, height: 4)
                    }
                Text(String(format: "%.1f", shot.duration - past) + "s")
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(Color.black.opacity(0.62), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Taking a long exposure of \(shot.length.spoken). Hold still.")
        .accessibilityIdentifier("camera_exposure_progress")
    }
}
