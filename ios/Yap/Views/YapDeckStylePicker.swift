import SwiftUI
import YapCore

/// Settings → Appearance: which hardware Yap's decks are drawn as. Three cards, each a
/// small drawing of its housing in its own colours, the same in Light and in Dark: what a
/// card shows is what the decks will look like. The chosen one is outlined and ticked, and
/// the camera, the Ambient tab, a live meeting and a saved conversation follow at once.
///
/// A deck is a set: its sound pack and keyboard theme come with it, unless one of them was
/// chosen separately. `YapHardwareSetRow` under the cards says which.
struct YapDeckStylePicker: View {
    @EnvironmentObject private var model: YapAppModel
    @YapSettingsMotionReader private var motion

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(YapHardwareDeckStyle.allCases) { style in
                card(style)
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings_deck_style_picker")
    }

    private func card(_ style: YapHardwareDeckStyle) -> some View {
        let isSelected = model.settings.hardwareDeckStyle == style
        return Button {
            guard !isSelected else { return }
            YapHaptics.light()
            withSettingsCurve(motion.curve(for: .deck)) {
                model.changeSettings { $0.selectDeck(style) }
            }
        } label: {
            VStack(spacing: 7) {
                YapDeckStyleSwatch(deck: YapDeck(style))
                    .aspectRatio(0.82, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(
                                isSelected ? YapTheme.accent : Color.primary.opacity(0.12),
                                lineWidth: isSelected ? 2.5 : 0.75
                            )
                    }
                    .overlay(alignment: .topTrailing) {
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, YapTheme.accent)
                                .padding(6)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                Text(style.displayName)
                    .font(.footnote.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style == .default ? "\(style.displayName), default" : style.displayName)
        .accessibilityValue(style.tagline)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("settings_deck_style_\(style.rawValue)")
    }
}

/// What goes with the deck just now, and the way back when a piece was chosen separately.
struct YapHardwareSetRow: View {
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        let state = model.settingsState
        let set = state.hardwareSet
        // Only what this row names. Of the feel the keyboard reads its strength, which has a row of
        // its own in Keyboard Haptics.
        let detached = state.overrides.detachedPieces.filter { $0 != .feel }
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hardware Set")
                    .foregroundStyle(YapTheme.textPrimary)
                Text("\(set.soundPack.displayName) sounds · \(set.keyboardTheme.displayName) keys")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if detached.isEmpty {
                Text("Matched")
                    .foregroundStyle(.secondary)
            } else {
                Button("Match Deck") {
                    YapHaptics.light()
                    model.changeSettings {
                        $0.selectSoundPack(nil)
                        $0.selectKeyboardTheme(nil)
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(YapTheme.accent)
                .accessibilityHint("Goes back to the deck’s own \(detached.map(\.displayName).joined(separator: " and "))")
                .accessibilityIdentifier("settings_match_deck")
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// A housing in small: its chassis, its platter or its screen, and its four keys.
private struct YapDeckStyleSwatch: View {
    let deck: YapDeck

    /// A level that looks like talk, the same every time it is drawn.
    private static let talk: [Double] = (0..<112).map { index in
        let phrase = 0.5 + 0.5 * sin(Double(index) * 0.21 + 2)
        let syllable = 0.5 + 0.5 * sin(Double(index) * 0.83 + 3.4)
        return max(0.08, min(1, phrase * (0.35 + 0.65 * syllable) * 1.2))
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                deck.chassis
                switch deck.style {
                case .monolith:
                    VStack(spacing: h * 0.07) {
                        YapDeckMonoPlatter(
                            deck: deck, size: w * 0.74, sweep: 236, hub: w * 0.25, quarters: nil,
                            outer: Self.talk, inner: Self.talk.reversed()
                        ) {
                            YapDeckLED(deck: deck, color: YapDeckInk.orange, on: true, size: 4)
                        }
                        keys(round: true, width: w)
                    }
                case .teComposer:
                    VStack(spacing: h * 0.05) {
                        YapDeckOLED(radius: 7) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 3) {
                                    YapDeckLED(deck: deck, color: YapDeckInk.orange, on: true, size: 3)
                                    Capsule().fill(YapDeckInk.orange).frame(width: w * 0.2, height: 2.5)
                                }
                                Text("42:18")
                                    .font(.system(size: w * 0.2, weight: .light).monospacedDigit())
                                    .foregroundStyle(YapDeckInk.glass)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.5)
                                YapDeckLevelBars(levels: Self.talk, color: YapDeckInk.glass, barWidth: 1.5, gap: 1.5, accentCount: 3)
                                    .frame(height: h * 0.1)
                            }
                            .padding(7)
                        }
                        .frame(width: w * 0.84, height: h * 0.5)
                        YapDeckGrille(deck: deck, pitch: 4.5, dot: 2.4)
                            .frame(width: w * 0.78, height: h * 0.07)
                        keys(round: false, width: w)
                    }
                case .alabaster:
                    ZStack(alignment: .bottom) {
                        UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12, style: .continuous)
                            .fill(LinearGradient(colors: [Color(hex: 0xFAFAF9), Color(hex: 0xF0F0EE)], startPoint: .top, endPoint: .bottom))
                            .frame(height: h * 0.52)
                            .padding(.horizontal, 3)
                        VStack(spacing: h * 0.045) {
                            YapDeckHaloDisc(deck: deck, size: w * 0.78, label: nil, levels: Self.talk) {
                                YapDeckHaloPin().scaleEffect(0.6)
                            }
                            Capsule().fill(Color.black)
                                .frame(width: w * 0.6, height: h * 0.09)
                                .overlay {
                                    YapDeckDotMatrix(text: "42:18", pitch: 1.25)
                                }
                            keys(round: true, width: w)
                        }
                        .padding(.bottom, h * 0.07)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// Four keys in small: the first in the housing's one bright colour.
    private func keys(round: Bool, width: CGFloat) -> some View {
        let side = width * 0.15
        return HStack(spacing: width * 0.055) {
            ForEach(0..<4, id: \.self) { index in
                let colors = index == 0 && deck.style != .monolith
                    ? YapDeckKeyTone.orange.cap(deck)
                    : (index == 3 && deck.style == .teComposer ? YapDeckKeyTone.ivory.cap(deck) : [deck.keyTop, deck.keyBottom])
                let fill = LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
                ZStack {
                    if round {
                        Circle().fill(deck.well).frame(width: side + 3, height: side + 3)
                        Circle().fill(fill).frame(width: side, height: side)
                        if index == 0, deck.style == .monolith {
                            Circle().fill(YapDeckInk.orange).frame(width: side * 0.3, height: side * 0.3)
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(deck.well).frame(width: side + 3, height: side + 3)
                        RoundedRectangle(cornerRadius: 2, style: .continuous).fill(fill).frame(width: side, height: side)
                    }
                }
            }
        }
    }
}
