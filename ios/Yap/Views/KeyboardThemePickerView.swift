import SwiftUI
import UIKit
import YapCore

/// Settings → Keyboard → Theme: what the letter keys look like.
///
///   Preview       the keys themselves, at their real size, to press
///   Canvas        what the open space shows, under a theme that prints no letters
///   Keys          the seven function keys: tap one to give it a color and a finish of its own
///   Appearance    Auto, Light or Dark: follow the field, or hold the theme to one
///   Feel          whether the keys feel like the theme, and whether the swipe trail is its own
///   Collections   which themes are listed: all of them, or one of five groups
///   Themes        two to a row, by collection, each drawn as its own keycaps
///
/// Nothing here is a picture of a keyboard. The preview and every swatch are drawn by the
/// keyboard's own `YapKeycapRenderer` from its own `YapKeyboardSurfacePalette`, so a theme
/// looks here exactly as it does under the fingers.
///
/// A tap on a theme saves it to the shared store at once (`YapKeyboardPreferences`). The
/// keyboard in other apps wears it the next time it is drawn, and the sandbox straight away.
/// The same tap is felt as a key of that theme.
struct KeyboardThemePickerView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var canvas = YapBlankCanvasMode.clean
    /// The function key that is being styled. `nil` while the editor is closed.
    @State private var styledKey: YapFunctionKey?
    /// The themes that are listed. `nil` is all of them, which is how the page always opens.
    @State private var collection: YapKeyboardThemeCollection?
    /// The trail and whose it is: kept beside the preferences.
    @State private var trail = YapGlideTrailStyle.default
    @State private var trailFollowsTheme = true
    @StateObject private var bench = KeyboardHapticBench()

    private var prefs: YapKeyboardPreferences {
        model.keyboardPreferences
    }

    /// Whether the themes are shown in their Dark: the choice above them, or the system's.
    private var showsDark: Bool {
        prefs.themeAppearance.isDark(field: .default, fallbackIsDark: colorScheme == .dark)
    }

    private static let twoColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]
    /// Two cards to a row, and one where the type is too large for a name on half a screen.
    private var columns: [GridItem] {
        isLargeType ? [GridItem(.flexible())] : Self.twoColumns
    }

    private var isLargeType: Bool { dynamicTypeSize.isAccessibilitySize }

    /// Side by side, or under one another where the type is too large for that.
    private func line<Content: View>(
        spacing: CGFloat, alignment: VerticalAlignment = .center, @ViewBuilder _ content: () -> Content
    ) -> some View {
        let layout = isLargeType
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
            : AnyLayout(HStackLayout(alignment: alignment, spacing: spacing))
        return layout { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                preview
                if YapKeyboardTheme.variant(prefs.themeID, isDark: showsDark).hidesLetterLegends {
                    canvasPicker
                }
                KeyboardFunctionKeysCard(
                    variant: YapKeyboardTheme.variant(prefs.themeID, isDark: showsDark),
                    keys: prefs.customization.craft.functionKeys, selected: $styledKey
                ) { change in
                    model.updateKeyboardPreferences { change(&$0.customization.craft.functionKeys) }
                }
                appearancePicker
                feelCard
                collectionPills
                themes
                Text("Tap a theme to use it right away. It colors both Native Keyboard and Voice-Only. Auto follows Light and Dark with the app you are typing in; Light and Dark keep the theme there. Glass Blank, Phantom and Blank print no letters, for typing by touch; 123 still shows every number and symbol. On an iPhone without a Home button, Globe and the microphone under the keyboard are the system’s and keep its look.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(YapTheme.background.ignoresSafeArea())
        .navigationTitle("Theme")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            canvas = model.store.blankCanvasMode
            readTrail()
            bench.show(prefs.haptics, in: prefs, strength: model.settingsState.hapticStrength)
        }
        .onDisappear { bench.feedback.rest() }
    }

    // MARK: - Blank Canvas

    /// What shows where the letters would be. Saved at once, as a theme is.
    private var canvasPicker: some View {
        YapBlankCanvasStrip(
            look: YapStudioLook(prefs, isSystemDark: colorScheme == .dark),
            mode: Binding(
                get: { canvas },
                set: { mode in
                    model.store.blankCanvasMode = mode
                    canvas = model.store.blankCanvasMode
                }
            )
        )
        .padding(12)
        .background(YapTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityIdentifier("keyboard_theme_canvas")
    }

    // MARK: - Preview

    /// The chosen theme at full size: the real key deck, drawn for this width.
    private var preview: some View {
        let variant = YapKeyboardTheme.variant(prefs.themeID, isDark: showsDark)
        return VStack(alignment: .leading, spacing: 10) {
            KeyboardThemeDeck(theme: prefs.themeID, isDark: showsDark, blendsWithDock: prefs.blendWithBottomDock, style: .keyboard)
                .feeling { [feedback = bench.feedback, prefs] kind, isDown in
                    feedback.settings = .felt(prefs)
                    if isDown { feedback.keyDown(kind) } else { feedback.keyReleased(kind) }
                }
                .styling(prefs.customization.craft.functionKeys, selected: styledKey) { key in styledKey = key }
                .frame(height: KeyboardThemeDeckView.keyboardHeight)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 1 / 3)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(prefs.themeID.displayName) keyboard preview, \(showsDark ? "dark" : "light")")
                .accessibilityIdentifier("keyboard_theme_preview")

            line(spacing: 8, alignment: .firstTextBaseline) {
                Text(prefs.themeID.displayName)
                    .font(.headline)
                    .foregroundStyle(YapTheme.textPrimary)
                Text(variant.isDark ? "Dark" : "Light")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                if !isLargeType { Spacer(minLength: 0) }
                Text(prefs.themeID.summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(isLargeType ? nil : 1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("keyboard_theme_current")
        }
    }

    // MARK: - Auto | Light | Dark

    private var appearancePicker: some View {
        Picker("Appearance", selection: model.keyboardBinding(\.themeAppearance)) {
            ForEach(YapKeyboardThemeAppearance.allCases) { appearance in
                Text(appearance.shortTitle).tag(appearance)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("keyboard_theme_appearance")
    }

    // MARK: - Feel

    /// What a theme brings along beside its looks: its haptics and its swipe trail.
    private var feelCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            hapticsPart
            Divider()
            trailPart
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YapTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func readTrail() {
        let powerPack = model.store.loadKeyboardPowerPackPreferences()
        trail = powerPack.glideTrail
        trailFollowsTheme = powerPack.trailFollowsTheme
    }

    /// The trail as the keyboard draws it, and whose it is.
    private var trailPart: some View {
        let drawn = YapKeyboardTheme.trail(
            chosen: trail, followsTheme: trailFollowsTheme, on: prefs.themeID, color: prefs.glideTrailColor
        )
        return VStack(alignment: .leading, spacing: 10) {
            line(spacing: 10) {
                Text(trailFollowsTheme
                    ? "Swipe trail: \(drawn.style.shape.title) · \(drawn.color.title)"
                    : "Your own swipe trail: \(drawn.style.shape.title)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(YapTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if !isLargeType { Spacer(minLength: 0) }
                SwipeTrailPreview(
                    color: drawn.color, variant: YapKeyboardTheme.variant(prefs.themeID, isDark: showsDark), style: drawn.style
                )
                .frame(width: 116, height: 38)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("keyboard_theme_trail")
            HStack(spacing: 8) {
                NavigationLink("Customize Trail") { YapStudioCanvasView() }
                    .accessibilityIdentifier("keyboard_theme_customize_trail")
                if !trailFollowsTheme {
                    Button("Match Theme") {
                        guard (try? model.store.updateKeyboardPowerPackPreferences {
                            $0.glideTrail = .default
                            $0.trailFollowsTheme = true
                        }) != nil else { return }
                        model.updateKeyboardPreferences { $0.glideTrailColor = .themeAccent }
                        readTrail()
                    }
                    .accessibilityIdentifier("keyboard_theme_match_trail")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    /// Whether a theme brings its feel along, and the way to Keyboard Haptics.
    private var hapticsPart: some View {
        let matches = prefs.haptics.followTheme
        let isOn = prefs.hapticFeedbackEnabled
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: isOn && matches ? "checkmark.circle.fill" : "hand.tap")
                    .foregroundStyle(isOn && matches ? YapTheme.accent : YapTheme.textSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(!isOn ? "Haptic Feedback Is Off" : matches ? "Match Theme Haptics" : "Your Own Haptics: \(prefs.haptics.preset.title)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(YapTheme.textPrimary)
                    Text(!isOn ? "Turn it on in Keyboard settings to feel the themes."
                        : matches ? YapKeyboardTheme.haptics(for: prefs.themeID).textureLabel
                        : "The keys feel the same on every theme.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("keyboard_theme_haptics")
            HStack(spacing: 8) {
                NavigationLink("Customize Haptics") { KeyboardHapticsCustomizerView() }
                    .accessibilityIdentifier("keyboard_theme_customize_haptics")
                if isOn, !matches {
                    Button("Match Theme") {
                        model.updateKeyboardPreferences { $0.haptics.select(.matchTheme, on: $0.themeID) }
                        bench.feedback.demonstrate(prefs.themeID, in: prefs)
                    }
                    .accessibilityIdentifier("keyboard_theme_match_haptics")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    // MARK: - Collections

    /// All, and the five groups. A choice of what to look at, and not a setting: it is not saved.
    private var collectionPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                pill("All", nil)
                ForEach(YapKeyboardThemeCollection.allCases) { pill($0.title, $0) }
            }
            .padding(.vertical, 1)
        }
        .scrollClipDisabled()
        .yapWithoutScrollEdgeEffect()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Theme collections")
    }

    private func pill(_ title: String, _ shown: YapKeyboardThemeCollection?) -> some View {
        let isOn = collection == shown
        return Button {
            guard !isOn else { return }
            YapHaptics.light()
            collection = shown
        } label: {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isOn ? YapTheme.background : YapTheme.textPrimary)
                .padding(.horizontal, 14)
                .frame(minHeight: 34)
                .background(isOn ? YapTheme.textPrimary : YapTheme.surface, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("keyboard_theme_collection_\(shown?.rawValue ?? "all")")
    }

    // MARK: - Themes

    private var themes: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            if let collection {
                ForEach(collection.themes) { theme in card(theme) }
            } else {
                ForEach(YapKeyboardThemeCollection.allCases) { collection in
                    Section {
                        ForEach(collection.themes) { theme in card(theme) }
                    } header: {
                        line(spacing: 8, alignment: .firstTextBaseline) {
                            Text(collection.title)
                                .font(.headline)
                                .foregroundStyle(YapTheme.textPrimary)
                            Text(collection.caption)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .padding(.top, collection == .glass ? 0 : 10)
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                    }
                }
            }
        }
    }

    private func card(_ theme: YapKeyboardThemeID) -> some View {
        let isOn = prefs.themeID == theme
        let texture = YapKeyboardTheme.haptics(for: theme).textureLabel
        return Button {
            // Felt also when it is the one in use: that is how two are told apart.
            bench.feedback.demonstrate(theme, in: prefs)
            guard !isOn else { return }
            model.updateKeyboardPreferences { $0.themeID = theme }
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                KeyboardThemeDeck(theme: theme, isDark: showsDark, blendsWithDock: prefs.blendWithBottomDock, style: .swatch)
                    .aspectRatio(KeyboardThemeDeckView.swatchSize.width / KeyboardThemeDeckView.swatchSize.height, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color(uiColor: .separator).opacity(0.55), lineWidth: 1 / 3)
                    }
                    .allowsHitTesting(false)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .center, spacing: 6) {
                        Text(theme.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(YapTheme.textPrimary)
                            .lineLimit(isLargeType ? nil : 1)
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 0)
                        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundStyle(isOn ? YapTheme.accent : Color(uiColor: .tertiaryLabel))
                            .accessibilityHidden(true)
                    }
                    // Under the name at the card's full width, so it is never cut short.
                    Text(theme.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(isLargeType ? nil : 1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.horizontal, 3)
            }
            .padding(9)
            .background(YapTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(isOn ? YapTheme.textPrimary : Color.clear, lineWidth: 1.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(theme.displayName), \(theme.summary)")
        .accessibilityValue("Haptics: \(texture)")
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("keyboard_theme_\(theme.rawValue)")
    }
}

// MARK: - The Function Keys

/// How a function key looks away from the keyboard: a small keycap in Settings.
struct KeyboardKeycapLook: Equatable {
    var fill: YapThemeColor
    var legend: YapThemeColor
    var stroke: YapThemeColor?
    var strokeWidth = 1.0

    /// `key` as the keyboard draws it on `variant`.
    init(_ key: YapFunctionKey, style: YapFunctionKeyStyle, on variant: YapKeyboardThemeVariant, increaseContrast: Bool) {
        if let own = variant.keycap(key, style: style, increaseContrast: increaseContrast) {
            (fill, legend, stroke, strokeWidth) = (own.fill, own.legend, own.stroke, own.strokeWidth)
        } else {
            // A plain Return is one more function key where the theme does not accent it.
            let plain = key == .returnKey && !variant.accentsPlainReturn
            let cap = plain ? variant.modifier : variant.finish(for: key)
            (fill, legend) = (cap.fill, cap.legend(increaseContrast: increaseContrast))
        }
    }
}

struct KeyboardKeycapChip: View {
    let key: YapFunctionKey
    let look: KeyboardKeycapLook

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Group {
            if let symbol = key.symbolName {
                Image(systemName: symbol).font(.system(size: 14, weight: .medium))
            } else {
                Text(key.title).font(.system(size: 13, weight: .medium))
            }
        }
        .foregroundStyle(Color(uiColor: UIColor(look.legend)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: UIColor(look.fill)), in: shape)
        .overlay {
            // A pale cap on a pale card still has an edge.
            shape.strokeBorder(Color(uiColor: .separator).opacity(0.7), lineWidth: 0.5)
            if let stroke = look.stroke {
                shape.strokeBorder(Color(uiColor: UIColor(stroke)), lineWidth: look.strokeWidth)
            }
        }
    }
}

/// The seven function keys, and under them, while one is chosen, what it is made of: a color,
/// another theme's key, a finish. Closed until a key is tapped. Every pick is saved at once and
/// is on the preview above in the same pass.
private struct KeyboardFunctionKeysCard: View {
    let variant: YapKeyboardThemeVariant
    let keys: YapFunctionKeyCustomization
    @Binding var selected: YapFunctionKey?
    let change: ((inout YapFunctionKeyCustomization) -> Void) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var increaseContrast: Bool { contrast == .increased }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if dynamicTypeSize.isAccessibilitySize {
                chips
                if !keys.isDefault { resetAll }
            } else {
                HStack(spacing: 10) {
                    chips
                    if !keys.isDefault { resetAll }
                }
            }
            if let selected {
                editor(selected)
            } else {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YapTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keyboard_theme_keys")
    }

    private var note: String {
        let names = keys.customizedKeys.map(\.title)
        guard !names.isEmpty else { return "Tap a key to give it a color of its own." }
        return "\(names.formatted(.list(type: .and))) \(names.count == 1 ? "is" : "are") your own."
    }

    private var resetAll: some View {
        Button("Reset") {
            YapHaptics.light()
            change { $0.resetAll() }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .fixedSize()
        .accessibilityLabel("Reset all keys to the theme")
        .accessibilityIdentifier("keyboard_theme_keys_reset_all")
    }

    // MARK: The seven

    private var chips: some View {
        HStack(spacing: 6) {
            ForEach(YapFunctionKey.allCases) { key in chip(key) }
        }
    }

    private func chip(_ key: YapFunctionKey) -> some View {
        let style = keys[key]
        let isOpen = selected == key
        return Button {
            YapHaptics.light()
            selected = isOpen ? nil : key
        } label: {
            KeyboardKeycapChip(
                key: key, look: KeyboardKeycapLook(key, style: style, on: variant, increaseContrast: increaseContrast)
            )
            .frame(height: 34)
            .overlay(alignment: .topTrailing) {
                // The ring of the open one runs where its dot would be, and the editor under it says more.
                if !style.isMatchTheme, !isOpen {
                    Circle()
                        .fill(YapTheme.accent)
                        .frame(width: 5, height: 5)
                        .padding(1.5)
                        .background(YapTheme.surface, in: Circle())
                        .offset(x: 3, y: -3)
                }
            }
            .padding(3)
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isOpen ? YapTheme.textPrimary : Color.clear, lineWidth: 1.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 48)
        .accessibilityLabel("\(key.title) key")
        .accessibilityValue(Self.spoken(style))
        .accessibilityAddTraits(isOpen ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("keyboard_theme_key_\(key.rawValue)")
    }

    private static func spoken(_ style: YapFunctionKeyStyle) -> String {
        guard !style.isMatchTheme else { return "Matches the theme" }
        let color: String
        switch style.color {
        case .theme: color = "Theme color"
        case .borrowed(let theme): color = "From \(theme.displayName)"
        case .swatch(let swatch): color = swatch.title
        case .custom: color = "Custom color"
        }
        return "\(color), \(style.finish.title)"
    }

    // MARK: The editor

    private func editor(_ key: YapFunctionKey) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            Text(key.title)
                .font(.headline)
                .foregroundStyle(YapTheme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            colorRow(key)
            borrowRow(key)
            Picker("Finish", selection: Binding(
                get: { keys[key].finish },
                set: { finish in change { $0[key].finish = finish } }
            )) {
                ForEach(YapFunctionKeyFinish.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("keyboard_theme_key_finish")
            if !keys[key].isMatchTheme {
                HStack {
                    Spacer(minLength: 0)
                    Button("Reset Key") {
                        YapHaptics.light()
                        change { $0.reset(key) }
                    }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Reset \(key.title) to the theme")
                    .accessibilityIdentifier("keyboard_theme_key_reset")
                }
            }
        }
    }

    private func strip<Row: View>(@ViewBuilder _ row: () -> Row) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8, content: row)
                .padding(.vertical, 1)
                .padding(.horizontal, 12)
        }
        // From edge to edge of the card: what runs on is seen to run on.
        .padding(.horizontal, -12)
        .yapWithoutScrollEdgeEffect()
    }

    private func colorRow(_ key: YapFunctionKey) -> some View {
        let style = keys[key]
        return strip {
            Button {
                YapHaptics.light()
                change { $0[key].color = .theme }
            } label: {
                Text("Theme")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(YapTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(YapTheme.textPrimary, lineWidth: style.color == .theme ? 2 : 0)
                    }
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Match the theme")
            .accessibilityAddTraits(style.color == .theme ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("keyboard_theme_key_color_theme")

            ForEach(YapKeycapSwatch.allCases) { swatch in
                let isOn = style.color == .swatch(swatch)
                Button {
                    YapHaptics.light()
                    change { $0[key] = $0[key].picking(swatch) }
                } label: {
                    Circle()
                        .fill(Color(uiColor: UIColor(swatch.color(isDark: variant.isDark))))
                        .frame(width: 28, height: 28)
                        .overlay(Circle().strokeBorder(Color(uiColor: .separator), lineWidth: 0.5))
                        .padding(3)
                        .overlay { Circle().strokeBorder(YapTheme.textPrimary, lineWidth: isOn ? 2 : 0) }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(swatch.title)
                .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
                .accessibilityIdentifier("keyboard_theme_key_color_\(swatch.rawValue)")
            }

            ColorPicker("Custom key color", selection: Binding(
                get: { Color(uiColor: UIColor(customColor(of: key).opacity(1))) },
                set: { picked in
                    guard let tint = YapAccentTint(picked) else { return }
                    change { $0[key].color = .custom(hex: tint.hex) }
                }
            ), supportsOpacity: false)
            .labelsHidden()
            .frame(width: 34, height: 34)
            .accessibilityIdentifier("keyboard_theme_key_color_custom")
        }
    }

    /// Where the color well starts: the color that was picked, and not the cap made of it.
    private func customColor(of key: YapFunctionKey) -> YapThemeColor {
        switch keys[key].color {
        case .custom(let hex): return YapThemeColor(hex)
        case .swatch(let swatch): return swatch.color(isDark: variant.isDark)
        case .borrowed(let theme): return YapKeyboardTheme.variant(theme, isDark: variant.isDark).finish(for: key).fill
        case .theme: return variant.finish(for: key).fill
        }
    }

    private func borrowRow(_ key: YapFunctionKey) -> some View {
        let lender: YapKeyboardThemeID? = if case .borrowed(let theme) = keys[key].color { theme } else { nil }
        return VStack(alignment: .leading, spacing: 5) {
            strip {
                ForEach(lenders(of: key, keeping: lender)) { theme in
                    let isOn = lender == theme
                    Button {
                        YapHaptics.light()
                        change { $0[key].color = .borrowed(theme) }
                    } label: {
                        KeyboardKeycapChip(key: key, look: KeyboardKeycapLook(
                            key, style: YapFunctionKeyStyle(color: .borrowed(theme)), on: variant, increaseContrast: increaseContrast
                        ))
                        .frame(width: 34, height: 30)
                        .padding(3)
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(YapTheme.textPrimary, lineWidth: isOn ? 2 : 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("From \(theme.displayName)")
                    .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("keyboard_theme_key_borrow_\(theme.rawValue)")
                }
            }
            Text(lender.map { "From \($0.displayName)" } ?? "Take this key from another theme.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    /// The themes with something to lend: not a cap that is this theme's own already, and one of
    /// any two that are the same.
    private func lenders(of key: YapFunctionKey, keeping chosen: YapKeyboardThemeID?) -> [YapKeyboardThemeID] {
        struct Cap: Hashable {
            var fill: YapThemeColor
            var legend: YapThemeColor
        }
        func cap(_ variant: YapKeyboardThemeVariant) -> Cap {
            let finish = variant.finish(for: key)
            return Cap(fill: finish.fill, legend: finish.legend)
        }
        var seen: Set<Cap> = [cap(variant)]
        if let chosen { seen.insert(cap(YapKeyboardTheme.variant(chosen, isDark: variant.isDark))) }
        return YapKeyboardThemeCollection.allCases.flatMap(\.themes).filter { theme in
            guard theme != variant.themeID else { return false }
            return theme == chosen || seen.insert(cap(YapKeyboardTheme.variant(theme, isDark: variant.isDark))).inserted
        }
    }
}

// MARK: - The Row in Settings → Keyboard

/// Three chips in the theme's tray: a letter cap, a modifier and the accent. What the
/// "Theme" row shows beside the name of the theme in use.
struct KeyboardThemeChip: View {
    let variant: YapKeyboardThemeVariant

    var body: some View {
        HStack(spacing: 2.5) {
            if variant.hidesKeycaps {
                // Open glass, and the two dots on it.
                ForEach(0..<2, id: \.self) { _ in
                    Circle()
                        .fill(Color(uiColor: UIColor(variant.homingMark(increaseContrast: false))))
                        .frame(width: 3, height: 3)
                        .frame(width: 14.75, height: 12)
                }
            } else {
                chip(variant.alpha.fill)
                chip(variant.modifier.fill)
                chip(variant.themeID == .bramsOrange ? variant.space.fill : variant.action.fill)
            }
        }
        .padding(3)
        .background(
            Color(uiColor: UIColor(variant.tray ?? YapThemeColor(variant.isDark ? 0x202020 : 0xE2E3E8))),
            in: RoundedRectangle(cornerRadius: 5.5, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 1 / 3)
        }
        .accessibilityHidden(true)
    }

    private func chip(_ color: YapThemeColor) -> some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(Color(uiColor: UIColor(color)))
            .frame(width: 9, height: 12)
    }
}

// MARK: - The Keys, Drawn by the Keyboard's Own Renderer

/// A theme's keys in a SwiftUI view: the whole letter deck, or a swatch of fourteen keys.
struct KeyboardThemeDeck: UIViewRepresentable {
    enum Style {
        /// The letter deck at its real size. Keys press, Shift shifts and 123 turns over.
        case keyboard
        /// A few keys of each kind, scaled to the card they are on.
        case swatch
    }

    var theme: YapKeyboardThemeID
    var isDark: Bool
    /// Off, the tray behind the keys is the theme's whole color and not a tint of it.
    var blendsWithDock: Bool
    var style: Style
    /// The function keys the user styled. A swatch has none: a theme's card always shows the
    /// theme as it comes, so that they can be compared.
    var functionKeys = YapFunctionKeyCustomization.default
    /// The one that is being styled: it has a ring round it, and all seven are there to see.
    var selectedKey: YapFunctionKey?
    /// A function key was tapped while one is being styled.
    private var onSelect: ((YapFunctionKey) -> Void)?
    /// A key of the full preview went down, or came up.
    private var onKey: ((YapKeyFeedbackKind, _ isDown: Bool) -> Void)?

    init(theme: YapKeyboardThemeID, isDark: Bool, blendsWithDock: Bool, style: Style) {
        self.theme = theme
        self.isDark = isDark
        self.blendsWithDock = blendsWithDock
        self.style = style
    }

    func feeling(_ onKey: @escaping (YapKeyFeedbackKind, _ isDown: Bool) -> Void) -> KeyboardThemeDeck {
        var deck = self
        deck.onKey = onKey
        return deck
    }

    func styling(
        _ functionKeys: YapFunctionKeyCustomization, selected: YapFunctionKey?, onSelect: @escaping (YapFunctionKey) -> Void
    ) -> KeyboardThemeDeck {
        var deck = self
        deck.functionKeys = functionKeys
        deck.selectedKey = selected
        deck.onSelect = onSelect
        return deck
    }

    func makeUIView(context: Context) -> KeyboardThemeDeckView {
        KeyboardThemeDeckView(theme: theme, isDark: isDark, blendsWithDock: blendsWithDock, style: style)
    }

    func updateUIView(_ view: KeyboardThemeDeckView, context: Context) {
        view.onKey = onKey
        view.onSelect = onSelect
        view.show(
            theme: theme, isDark: isDark, blendsWithDock: blendsWithDock, functionKeys: functionKeys, selectedKey: selectedKey
        )
    }
}

/// The keyboard's `YapKeycapRenderer` in a view of its own, with no typing session behind
/// it: nothing is typed, only drawn.
@MainActor
final class KeyboardThemeDeckView: UIView {
    /// Room round the keys of the full preview, above and below.
    private static let keyboardPadding: CGFloat = 10
    /// The height of the full preview: four rows of keys and the room round them. The
    /// same at every phone width, since a key is 43 pt tall at all of them.
    static var keyboardHeight: CGFloat {
        let snapshot = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
        return snapshot.size.height - snapshot.accessoryBarFrame.maxY + keyboardPadding
    }

    /// The swatch before it is scaled to its card.
    static let swatchSize = CGSize(width: 258, height: 172)

    private let style: KeyboardThemeDeck.Style
    private var theme: YapKeyboardThemeID
    private var isDark: Bool
    private var blendsWithDock: Bool

    private let renderer = YapKeycapRenderer()
    /// Holds the renderer's two containers, moved and scaled as one.
    private let stage = YapStaticLayer()
    private var snapshot: YapKeyLayoutSnapshot?
    private var drawnWidth: CGFloat = 0

    /// A key went down, or came up. For the full preview.
    var onKey: ((YapKeyFeedbackKind, _ isDown: Bool) -> Void)?

    /// A function key was tapped while one is being styled. For the full preview.
    var onSelect: ((YapFunctionKey) -> Void)?

    // The full preview only.
    private var functionKeys = YapFunctionKeyCustomization.default
    private var selectedKey: YapFunctionKey?
    private var ring: CAShapeLayer?
    private var shift = YapShiftState.off
    private var shownLayer: YapKeyboardLayer?
    private var pressed: [ObjectIdentifier: YapKeyID] = [:]

    init(theme: YapKeyboardThemeID, isDark: Bool, blendsWithDock: Bool, style: KeyboardThemeDeck.Style) {
        self.theme = theme
        self.isDark = isDark
        self.blendsWithDock = blendsWithDock
        self.style = style
        super.init(frame: .zero)
        isOpaque = true
        clipsToBounds = true
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = style == .keyboard
        // A swatch is looked at, not typed on: it draws the caps it shows and no others.
        renderer.prewarms = style == .keyboard
        stage.anchorPoint = .zero
        stage.addSublayer(renderer.capsContainer)
        stage.addSublayer(renderer.glyphContainer)
        layer.addSublayer(stage)
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: KeyboardThemeDeckView, _: UITraitCollection) in
            view.redraw()
        }
        for name in [
            UIAccessibility.darkerSystemColorsStatusDidChangeNotification,
            UIAccessibility.boldTextStatusDidChangeNotification,
            UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            UIAccessibility.reduceMotionStatusDidChangeNotification,
            // An animation that runs for ever is gone when the app comes back.
            UIApplication.willEnterForegroundNotification
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(accessibilityChanged), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(
        theme: YapKeyboardThemeID, isDark: Bool, blendsWithDock: Bool,
        functionKeys: YapFunctionKeyCustomization = .default, selectedKey: YapFunctionKey? = nil
    ) {
        guard theme != self.theme || isDark != self.isDark || blendsWithDock != self.blendsWithDock
            || functionKeys != self.functionKeys || selectedKey != self.selectedKey else { return }
        self.functionKeys = functionKeys
        self.selectedKey = selectedKey
        self.theme = theme
        self.isDark = isDark
        self.blendsWithDock = blendsWithDock
        redraw()
    }

    @objc private func accessibilityChanged() {
        redraw()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width != drawnWidth else { return }
        redraw()
    }

    // MARK: Drawing

    private var palette: YapKeyboardSurfacePalette {
        // Not over the system's material: every fill is the solid one, as in the sandbox.
        YapKeyboardSurfacePalette.resolve(
            appearance: .default,
            fallbackIsDark: isDark,
            overSystemBackdrop: false,
            accessibility: .current,
            theme: theme,
            themeAppearance: isDark ? .dark : .light,
            blendsWithDock: blendsWithDock,
            craft: YapKeycapCraftConfig(functionKeys: functionKeys)
        )
    }

    private func redraw() {
        guard bounds.width > 0 else { return }
        drawnWidth = bounds.width
        let palette = palette
        backgroundColor = palette.sandboxBackdrop

        let snapshot: YapKeyLayoutSnapshot
        switch style {
        case .keyboard:
            snapshot = YapKeyLayoutEngine.layout(
                YapKeyLayoutRequest(
                    availableWidth: bounds.width, layer: shownLayer,
                    // The two keys that are the system's on most iPhones are there to be styled.
                    showsGlobe: selectedKey != nil, showsMic: selectedKey != nil
                )
            )
            // The bar is not part of the preview: the keys start just under its top edge.
            stage.setAffineTransform(.identity)
            stage.position = CGPoint(x: 0, y: Self.keyboardPadding / 2 - snapshot.deckFrame.minY)
        case .swatch:
            snapshot = Self.swatchSnapshot()
            let scale = bounds.width / Self.swatchSize.width
            stage.position = .zero
            stage.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        }
        self.snapshot = snapshot
        stage.bounds = CGRect(origin: .zero, size: snapshot.size)
        renderer.render(snapshot, state: YapKeycapRenderState(
            palette: palette,
            shiftState: shift,
            isShiftHeld: false,
            isUppercase: shift.isUppercase,
            pressed: Set(pressed.values),
            displayScale: max(traitCollection.displayScale, 1),
            voicePhase: .ready
        ))
        showRing(on: snapshot)
    }

    /// A ring round the key that is being styled, breathing slowly unless motion is reduced.
    private func showRing(on snapshot: YapKeyLayoutSnapshot) {
        guard let selectedKey,
              let key = snapshot.keys.first(where: { YapFunctionKey(role: $0.role, action: $0.action) == selectedKey }) else {
            ring?.removeFromSuperlayer()
            ring = nil
            return
        }
        let ring = self.ring ?? {
            let made = CAShapeLayer()
            made.fillColor = nil
            made.lineWidth = 2
            made.actions = ["path": NSNull(), "strokeColor": NSNull()]
            stage.addSublayer(made)
            self.ring = made
            return made
        }()
        ring.strokeColor = UIColor(YapTheme.accent).resolvedColor(with: traitCollection).cgColor
        ring.path = UIBezierPath(
            roundedRect: key.visualFrame.insetBy(dx: -2, dy: -2), cornerRadius: palette.cornerRadius + 2
        ).cgPath
        if UIAccessibility.isReduceMotionEnabled {
            ring.removeAnimation(forKey: "yap.breath")
        } else if ring.animation(forKey: "yap.breath") == nil {
            let breath = CABasicAnimation(keyPath: "opacity")
            breath.fromValue = 1
            breath.toValue = 0.55
            breath.duration = 0.8
            breath.autoreverses = true
            breath.repeatCount = .infinity
            breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ring.add(breath, forKey: "yap.breath")
        }
    }

    /// Fourteen keys that between them show every kind a theme draws: letters with the
    /// top row's corners, Shift, the two home keys, Delete, 123, Space and Return.
    private static func swatchSnapshot() -> YapKeyLayoutSnapshot {
        let base = YapKeyLayoutEngine.layout(YapKeyLayoutRequest(availableWidth: 390))
        let keyWidth: CGFloat = 34
        let keyHeight: CGFloat = 42
        let gap: CGFloat = 6
        let rowGap: CGFloat = 11
        let inset = CGPoint(x: 12, y: 12)
        var keys: [YapKeySpec] = []

        func add(_ id: YapKeyID, _ label: String, _ role: YapKeyRole, row: Int, x: CGFloat, width: CGFloat, output: String? = nil) {
            let frame = CGRect(
                x: inset.x + x, y: inset.y + CGFloat(row) * (keyHeight + rowGap), width: width, height: keyHeight
            )
            keys.append(YapKeySpec(
                id: id, label: label, shiftedLabel: output.map { $0.uppercased() }, output: output, role: role,
                visualFrame: frame, hitFrame: frame, row: row, column: keys.count
            ))
        }
        func letters(_ row: String, in index: Int, from column: Int) {
            for (offset, letter) in row.enumerated() {
                let output = String(letter)
                add(
                    .character(output), output, .character, row: index,
                    x: CGFloat(column + offset) * (keyWidth + gap), width: keyWidth, output: output
                )
            }
        }

        letters("qwerty", in: 0, from: 0)
        add(.shift, "shift", .shift, row: 1, x: 0, width: keyWidth)
        letters("fghj", in: 1, from: 1)
        add(.delete, "delete", .delete, row: 1, x: 5 * (keyWidth + gap), width: keyWidth)
        let wide: CGFloat = 54
        let full = 6 * keyWidth + 5 * gap
        add(.layerToggle, "123", .layerToggle(target: .numbers), row: 2, x: 0, width: wide)
        add(YapKeyID("fn:space"), "space", .space, row: 2, x: wide + gap, width: full - 2 * (wide + gap))
        add(YapKeyID("fn:return"), "return", .return, row: 2, x: full - wide, width: wide)

        return YapKeyLayoutSnapshot(
            request: base.request,
            metrics: base.metrics,
            layer: .letters,
            size: swatchSize,
            accessoryBarFrame: .zero,
            deckFrame: CGRect(origin: .zero, size: swatchSize),
            keys: keys,
            returnKey: YapReturnKeyState(),
            isCollapsed: false
        )
    }

    // MARK: Pressing the preview

    /// The key at a point of this view. The keys of a swatch are found where they are drawn.
    func key(at point: CGPoint) -> YapKeySpec? {
        guard let snapshot else { return nil }
        let scale = stage.affineTransform().a
        let inDeck = CGPoint(x: (point.x - stage.position.x) / scale, y: (point.y - stage.position.y) / scale)
        return snapshot.keys.first { $0.role != .blank && $0.hitFrame.contains(inDeck) }
    }

    func setPressed(_ isPressed: Bool, _ id: YapKeyID) {
        renderer.setPressed(isPressed, keyID: id)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let key = key(at: touch.location(in: self)) else { continue }
            pressed[ObjectIdentifier(touch)] = key.id
            renderer.setPressed(true, keyID: key.id)
            if let kind = KeyboardHapticPadView.kind(of: key.role) { onKey?(kind, true) }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        release(touches, acts: true)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        release(touches, acts: false)
    }

    private func release(_ touches: Set<UITouch>, acts: Bool) {
        var needsRedraw = false
        for touch in touches {
            guard let id = pressed.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            if !pressed.values.contains(id) {
                renderer.setPressed(false, keyID: id)
            }
            guard acts, let key = snapshot?.key(id) else { continue }
            if let kind = KeyboardHapticPadView.kind(of: key.role) { onKey?(kind, false) }
            if selectedKey != nil, let tapped = YapFunctionKey(role: key.role, action: key.action), tapped != selectedKey {
                onSelect?(tapped)
            }
            switch key.role {
            case .shift:
                // Off, one capital, Caps Lock, and round again: every state Shift is drawn in.
                switch shift {
                case .off, .manualSuppressed: shift = .manualOnce
                case .manualOnce, .autoOnce: shift = .capsLock
                case .capsLock: shift = .off
                }
                needsRedraw = true
            case .layerToggle(let target):
                shownLayer = target
                shift = .off
                needsRedraw = true
            case .character where shift == .manualOnce:
                shift = .off
                needsRedraw = true
            default:
                break
            }
        }
        if needsRedraw { redraw() }
    }
}
