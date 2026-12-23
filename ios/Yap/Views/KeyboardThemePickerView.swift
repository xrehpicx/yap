import SwiftUI
import UIKit
import YapCore

/// Settings → Keyboard → Theme: what the letter keys look like.
///
///   Preview       the keys themselves, at their real size, to press
///   Canvas        what the open space shows, under a theme that prints no letters
///   Appearance    Auto, Light or Dark: follow the field, or hold the theme to one
///   Themes        all of them, two to a row, each drawn as its own keycaps
///
/// Nothing here is a picture of a keyboard. The preview and every swatch are drawn by the
/// keyboard's own `YapKeycapRenderer` from its own `YapKeyboardSurfacePalette`, so a theme
/// looks here exactly as it does under the fingers.
///
/// A tap on a theme saves it to the shared store at once (`YapKeyboardPreferences`). The
/// keyboard in other apps wears it the next time it is drawn, and the sandbox straight away.
struct KeyboardThemePickerView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var canvas = YapBlankCanvasMode.clean

    private var prefs: YapKeyboardPreferences {
        model.keyboardPreferences
    }

    /// Whether the themes are shown in their Dark: the choice above them, or the system's.
    private var showsDark: Bool {
        prefs.themeAppearance.isDark(field: .default, fallbackIsDark: colorScheme == .dark)
    }

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                preview
                if YapKeyboardTheme.variant(prefs.themeID, isDark: showsDark).hidesLetterLegends {
                    canvasPicker
                }
                appearancePicker
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(YapKeyboardThemeID.allCases) { theme in
                        card(theme)
                    }
                }
                Text("Tap a theme to use it right away. It colors both Native Keyboard and Voice-Only. Auto follows Light and Dark with the app you are typing in; Light and Dark keep the theme there. Glass Blank, Phantom and Blank print no letters, for typing by touch; 123 still shows every number and symbol.")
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
        .onAppear { canvas = model.store.blankCanvasMode }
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
                .frame(height: KeyboardThemeDeckView.keyboardHeight)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 1 / 3)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(prefs.themeID.displayName) keyboard preview, \(showsDark ? "dark" : "light")")
                .accessibilityIdentifier("keyboard_theme_preview")

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(prefs.themeID.displayName)
                    .font(.headline)
                    .foregroundStyle(YapTheme.textPrimary)
                Text(variant.isDark ? "Dark" : "Light")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                Spacer(minLength: 0)
                Text(prefs.themeID.summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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

    // MARK: - Themes

    private func card(_ theme: YapKeyboardThemeID) -> some View {
        let isOn = prefs.themeID == theme
        return Button {
            guard !isOn else { return }
            YapHaptics.light()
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
                            .lineLimit(1)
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
                        .lineLimit(1)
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
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("keyboard_theme_\(theme.rawValue)")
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

    func makeUIView(context: Context) -> KeyboardThemeDeckView {
        KeyboardThemeDeckView(theme: theme, isDark: isDark, blendsWithDock: blendsWithDock, style: style)
    }

    func updateUIView(_ view: KeyboardThemeDeckView, context: Context) {
        view.show(theme: theme, isDark: isDark, blendsWithDock: blendsWithDock)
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

    // The full preview only.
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
            UIAccessibility.boldTextStatusDidChangeNotification
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(accessibilityChanged), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(theme: YapKeyboardThemeID, isDark: Bool, blendsWithDock: Bool) {
        guard theme != self.theme || isDark != self.isDark || blendsWithDock != self.blendsWithDock else { return }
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
            blendsWithDock: blendsWithDock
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
                YapKeyLayoutRequest(availableWidth: bounds.width, layer: shownLayer)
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

    private func key(at point: CGPoint) -> YapKeySpec? {
        guard let snapshot else { return nil }
        let inDeck = CGPoint(x: point.x - stage.position.x, y: point.y - stage.position.y)
        return snapshot.keys.first { $0.role != .blank && $0.hitFrame.contains(inDeck) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let key = key(at: touch.location(in: self)) else { continue }
            pressed[ObjectIdentifier(touch)] = key.id
            renderer.setPressed(true, keyID: key.id)
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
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
