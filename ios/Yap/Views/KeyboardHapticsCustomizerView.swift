import SwiftUI
import UIKit
import YapCore

/// Settings → Keyboard → Keyboard Haptics: what a key press and a swipe feel like.
///
///   The pad          a few of the theme's own keys, to tap and to swipe over. It stays at the
///                    top, and feels like the keyboard does with what is set under it
///   Feel             Match Theme, which is how it comes, six presets, and Custom
///   Haptic Strength  how strongly a theme is felt. It is the feel's in `YapSettingsState`
///   Click Typing     how strong and how sharp a key is, its release, and the other keys
///   Swipe Typing     what is felt on the way from letter to letter, and as the word goes in
///
/// Moving a slider while the theme decides makes the feel the user's own, starting from the
/// theme's. The preferences are `YapKeyboardPreferences.haptics`; the pad plays them through the
/// keyboard's own `YapKeyboardFeedbackController`.
struct KeyboardHapticsCustomizerView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @StateObject private var bench = KeyboardHapticBench()

    private var prefs: YapKeyboardPreferences { model.keyboardPreferences }
    private var haptics: YapKeyboardHapticCustomization { bench.draft ?? prefs.haptics }
    private var theme: YapKeyboardThemeID { prefs.themeID }
    private var click: ClickHapticSpec { haptics.click(on: theme) }
    private var swipe: SwipeHapticSpec { haptics.swipe(on: theme) }
    private var strength: YapKeyboardHapticProfile { model.settingsState.hapticStrength }

    var body: some View {
        List {
            if !prefs.hapticFeedbackEnabled { switchedOffSection }
            presetSection
            strengthSection
            Group {
                clickSection
                swipeSection
            }
            .disabled(!prefs.hapticFeedbackEnabled)
            if haptics != .default { resetSection }
        }
        .listStyle(.insetGrouped)
        .yapSettingsPage()
        .safeAreaInset(edge: .top, spacing: 0) { pad }
        .navigationTitle("Keyboard Haptics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onAppear { bench.show(haptics, in: prefs, strength: strength) }
        .onChange(of: prefs) { _, prefs in bench.show(haptics, in: prefs, strength: strength) }
        .onChange(of: strength) { _, strength in bench.show(haptics, in: prefs, strength: strength) }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { bench.save(to: model) }
        }
        .onDisappear {
            bench.save(to: model)
            bench.feedback.rest()
        }
    }

    // MARK: - The Pad

    private var pad: some View {
        let isShort = verticalSizeClass == .compact
        let size = KeyboardThemeDeckView.swatchSize
        let height: CGFloat = isShort ? 116 : size.height
        return VStack(spacing: 6) {
            KeyboardHapticPad(
                theme: theme, isDark: prefs.themeAppearance.isDark(field: .default, fallbackIsDark: colorScheme == .dark),
                blendsWithDock: prefs.blendWithBottomDock, trailColor: prefs.glideTrailColor, feedback: bench.feedback
            )
            .frame(width: height * size.width / size.height, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 1 / 3)
            }
            .accessibilityIdentifier("keyboard_haptics_pad")
            if !isShort {
                Text("Tap a key, or swipe across the letters")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    // MARK: - Haptics Are Off

    private var switchedOffSection: some View {
        Section {
            Toggle(isOn: model.keyboardBinding(\.hapticFeedbackEnabled)) {
                YapStudioLabel(title: "Haptic Feedback", note: "It is off, so nothing here is felt.")
            }
            .accessibilityIdentifier("keyboard_haptics_master")
        }
    }

    // MARK: - Feel

    private var presetSection: some View {
        let chosen = haptics.preset
        let signature = YapKeyboardTheme.haptics(for: theme)
        return Section {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent("Feel", value: chosen.title)
                    YapStudioNote(text: chosen == .matchTheme ? "\(theme.displayName): \(signature.textureLabel)" : chosen.summary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("keyboard_haptics_current")
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(YapKeyboardHapticPreset.allCases) { preset in
                                tile(preset, isChosen: preset == chosen).id(preset)
                            }
                        }
                        .padding(2)
                    }
                    .onAppear { proxy.scrollTo(chosen, anchor: .center) }
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)
            .yapSettingRow("keyboard_haptics_preset")
        } footer: {
            Text(chosen == .matchTheme
                ? "\(signature.textureSummary) Pick another theme, and the keys feel like that one."
                : "Your keys feel like this on every theme. Choose Match Theme to have each theme bring its own feel.")
        }
        .disabled(!prefs.hapticFeedbackEnabled)
    }

    private func tile(_ preset: YapKeyboardHapticPreset, isChosen: Bool) -> some View {
        // What a tap on it would bring.
        var offered = haptics
        if !isChosen { offered.select(preset, on: theme) }
        let click = offered.click(on: theme), swipe = offered.swipe(on: theme)
        return Button {
            guard !isChosen else { return bench.feedback.demonstrateKey() }
            change(isContinuous: false) { haptics, theme in haptics.select(preset, on: theme) }
            bench.feedback.demonstrateKey()
        } label: {
            VStack(spacing: 5) {
                KeyboardHapticTexture(click: click, swipe: swipe)
                    .frame(width: 84, height: 48)
                    .background(
                        Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(YapTheme.accent, lineWidth: isChosen ? 1.5 : 0)
                    }
                Text(preset.shortTitle)
                    .font(.caption2.weight(isChosen ? .semibold : .regular))
                    .foregroundStyle(isChosen ? YapTheme.textPrimary : YapTheme.textSecondary)
                    .lineLimit(1)
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
            }
            .contentShape(Rectangle())
        }
        // Borderless: in a List a plain row of buttons is all pressed at once.
        .buttonStyle(.borderless)
        .accessibilityLabel(preset.title)
        .accessibilityHint(preset == .custom ? "Starts from how your theme feels" : preset.summary)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("keyboard_haptics_preset_\(preset.rawValue)")
    }

    // MARK: - Haptic Strength

    private var strengthSection: some View {
        Section {
            YapStudioPicker(
                "Haptic Strength", YapKeyboardHapticProfile.strengths(with: strength),
                selection: Binding(
                    get: { strength },
                    set: { new in
                        model.changeSettings { $0.hapticStrength = new }
                        bench.feedback.hapticProfile = new
                        bench.feedback.demonstrateKey()
                    }
                ),
                note: strengthNote, name: \.strengthTitle
            )
            .yapSettingRow("keyboard_haptics_strength")
        }
        // Off is off for a feel of the user's own too, so there it can still be turned on.
        .disabled(!prefs.hapticFeedbackEnabled || (!haptics.followTheme && strength != .off))
    }

    private var strengthNote: String {
        if strength == .off { return "Nothing is felt while this is off." }
        return haptics.followTheme
            ? "Turns every theme’s feel up or down"
            : "Only for Match Theme. Your own feel goes by the sliders here."
    }

    // MARK: - Click Typing

    private var clickSection: some View {
        Section {
            slider("Intensity", "How strong each tap is", click.intensity, \.click.intensity, plays: .character)
                .yapSettingRow("keyboard_haptics_intensity")
            slider(
                "Sharpness", "Soft thock on the left, crisp click on the right", click.sharpness, \.click.sharpness, plays: .character
            )
            .yapSettingRow("keyboard_haptics_sharpness")
            Toggle(isOn: binding(click.keyUpEnabled, \.click.keyUpEnabled)) {
                YapStudioLabel(title: "Key-Up Release", note: "A smaller tick as your finger lifts")
            }
            .yapSettingRow("keyboard_haptics_key_up")
            if click.keyUpEnabled {
                slider("Release Strength", nil, click.keyUpIntensity, \.click.keyUpIntensity, plays: .character)
                    .accessibilityIdentifier("keyboard_haptics_key_up_strength")
            }
            slider(
                "Function Key Accent", "Return, Delete, Shift and 123, next to a letter", click.modifierAccent,
                \.click.modifierAccent, in: ClickHapticSpec.weightRange, plays: .delete
            )
            .yapSettingRow("keyboard_haptics_accent")
            slider(
                "Spacebar Weight", "Crisp and light on the left, a deep thud on the right", click.spacebarWeight,
                \.click.spacebarWeight, in: ClickHapticSpec.weightRange, plays: .space
            )
            .accessibilityIdentifier("keyboard_haptics_spacebar")
            YapStudioPicker(
                "Basic Tap", YapKeyboardHapticStyle.allCases, selection: binding(click.fallbackStyle, \.click.fallbackStyle),
                note: "Stands in when iPhone can’t play the finer ones, as in Low Power Mode", name: \.hapticTitle
            )
            .accessibilityIdentifier("keyboard_haptics_fallback")
        } header: {
            Text("Click Typing")
        } footer: {
            if let missing = switchedOffKeys { Text(missing) }
        }
    }

    /// The switches for the kinds of key are on the page before this one.
    private var switchedOffKeys: String? {
        guard prefs.hapticFeedbackEnabled else { return nil }
        switch (prefs.hapticKeyPress, prefs.hapticModifiers) {
        case (true, true): return nil
        case (false, true): return "Key Press Haptics is off in Keyboard settings, so letters and Space aren’t felt."
        case (true, false): return "Modifier & Delete Haptics is off in Keyboard settings, so those keys aren’t felt."
        case (false, false): return "The switches for keys are off in Keyboard settings, so no key is felt."
        }
    }

    // MARK: - Swipe Typing

    private var swipeSection: some View {
        Section {
            // The one setting here that does not take the feel away from the theme.
            Toggle(isOn: Binding(
                get: { swipe.enabled },
                set: { isOn in change(isContinuous: false) { haptics, _ in haptics.swipe.enabled = isOn } }
            )) {
                YapStudioLabel(title: "Swipe Haptics", note: "Felt while you slide from letter to letter")
            }
            .yapSettingRow("keyboard_haptics_swipe")
            if swipe.enabled {
                YapStudioPicker(
                    "Swipe Style", [.silky, .grain, .detent, .commitOnly, .off], selection: binding(swipe.style, \.swipe.style),
                    note: swipe.style.summary, name: \.title
                )
                .accessibilityIdentifier("keyboard_haptics_style")
                Group {
                    slider("Glide Intensity", "How strong the ticks on the way are", swipe.glideIntensity, \.swipe.glideIntensity)
                        .accessibilityIdentifier("keyboard_haptics_glide_intensity")
                    slider(
                        "Glide Sharpness", "Velvet on the left, crisp grain on the right", swipe.glideSharpness, \.swipe.glideSharpness
                    )
                    .accessibilityIdentifier("keyboard_haptics_glide_sharpness")
                    VStack(alignment: .leading, spacing: 8) {
                        YapStudioLabel(title: "Key-Cross Cadence", note: "How close together the ticks may come")
                        Picker("Key-Cross Cadence", selection: binding(swipe.cadence, \.swipe.cadence)) {
                            ForEach(YapSwipeHapticCadence.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.vertical, 2)
                    .yapSettingRow("keyboard_haptics_cadence")
                }
                .disabled(!swipe.style.hasTrail)
                slider("Word Commit Pop", "As you lift and the word goes in", swipe.wordCommitIntensity, \.swipe.wordCommitIntensity) {
                    bench.feedback.demonstrateWord()
                }
                .disabled(swipe.style == .off)
                .yapSettingRow("keyboard_haptics_word_commit")
            }
        } header: {
            Text("Swipe Typing")
        } footer: {
            Text(prefs.glideTyping
                ? "A fast swipe is thinned out, so it never turns into a buzz."
                : "Slide to Type is off in Keyboard settings, so swipes are only felt on the pad here.")
        }
    }

    // MARK: - Reset

    private var resetSection: some View {
        Section {
            Button("Reset to Theme Default") {
                bench.change(haptics, in: prefs, to: .default)
                bench.save(to: model)
                bench.feedback.demonstrateKey()
            }
            .accessibilityIdentifier("keyboard_haptics_reset")
        } footer: {
            Text("Goes back to how \(theme.displayName) feels, with swipe haptics on.")
        }
    }

    // MARK: - Changing It

    private func change(
        isContinuous: Bool, _ edit: (inout YapKeyboardHapticCustomization, YapKeyboardThemeID) -> Void
    ) {
        var next = haptics
        edit(&next, theme)
        bench.change(haptics, in: prefs, to: next)
        if isContinuous { bench.saveSoon(to: model) } else { bench.save(to: model) }
    }

    /// `value` is what is in effect, the theme's or the user's own. A change makes it their own.
    private func binding<Value: Equatable>(
        _ value: Value, _ path: WritableKeyPath<YapKeyboardHapticCustomization, Value>, isContinuous: Bool = false
    ) -> Binding<Value> {
        Binding(
            get: { value },
            set: { new in
                guard new != value else { return }
                change(isContinuous: isContinuous) { haptics, theme in
                    haptics.customize(from: theme) { $0[keyPath: path] = new }
                }
            }
        )
    }

    private func slider(
        _ title: String, _ note: String?, _ value: Double, _ path: WritableKeyPath<YapKeyboardHapticCustomization, Double>,
        in range: ClosedRange<Double> = ClickHapticSpec.strengthRange, plays kind: YapKeyFeedbackKind? = nil,
        onEnd: @escaping () -> Void = {}
    ) -> some View {
        let saved = binding(value, path, isContinuous: true)
        return YapStudioSlider(
            title: title, note: note, value: "\(Int((value * 100).rounded()))%",
            position: Binding(get: { value }, set: { saved.wrappedValue = ($0 * 100).rounded() / 100 }),
            range: range,
            onEnd: {
                bench.save(to: model)
                if let kind { bench.feedback.demonstrateKey(kind) }
                onEnd()
            }
        )
    }
}

// MARK: - The Way In

/// The row that leads to Keyboard Haptics, with how it is set now.
struct KeyboardHapticsRow: View {
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        NavigationLink {
            KeyboardHapticsCustomizerView()
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keyboard Haptics")
                        .foregroundStyle(YapTheme.textPrimary)
                    Text("How each key and swipe feels under your finger")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("Now: \(model.keyboardPreferences.hapticsInWords)")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                }
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
                YapSettingsBadge(systemImage: "hand.tap")
            }
            .padding(.vertical, 2)
        }
        .accessibilityIdentifier("keyboard_haptics_row")
    }
}

extension YapKeyboardPreferences {
    /// "Match Theme · Clear glass tap · Silky glide", "Crisp Glass", or "Off".
    var hapticsInWords: String {
        guard hapticFeedbackEnabled else { return "Off" }
        let preset = haptics.preset
        guard preset == .matchTheme else { return preset.title }
        return "\(preset.title) · \(YapKeyboardTheme.haptics(for: themeID).textureLabel)"
    }
}

private extension YapKeyboardHapticStyle {
    var hapticTitle: String {
        switch self {
        case .selection: return "Tick"
        case .soft: return "Soft"
        case .light: return "Light"
        case .medium: return "Medium"
        case .rigid: return "Rigid"
        case .heavy: return "Heavy"
        }
    }
}

private extension YapKeyboardHapticProfile {
    /// The ones to offer. Off is Haptic Feedback's to say, and only here for who has it saved.
    static func strengths(with saved: YapKeyboardHapticProfile) -> [YapKeyboardHapticProfile] {
        allCases.filter { $0 != .off || saved == .off }
    }

    /// Not `title`: two of those are also names of a feel.
    var strengthTitle: String {
        switch self {
        case .off: return "Off"
        case .whisper: return "Light"
        case .crisp: return "Standard"
        case .mechanical: return "Strong"
        }
    }
}

// MARK: - Feeling It Here

/// What is being set, while it is being set: felt at once, and saved a moment after a slider
/// comes to rest.
@MainActor
final class KeyboardHapticBench: ObservableObject {
    /// Not saved yet. `nil` when what is on the page is what is kept.
    @Published private(set) var draft: YapKeyboardHapticCustomization?
    /// The keyboard's own, without its clicks.
    let feedback = YapKeyboardFeedbackController()
    private var waiting: Task<Void, Never>?

    /// Has the pad feel like the keyboard with these.
    func show(
        _ haptics: YapKeyboardHapticCustomization, in prefs: YapKeyboardPreferences, strength: YapKeyboardHapticProfile? = nil
    ) {
        var prefs = prefs
        prefs.haptics = haptics
        if let strength { feedback.hapticProfile = strength }
        feedback.settings = .felt(prefs)
        feedback.prepare()
    }

    func change(
        _ current: YapKeyboardHapticCustomization, in prefs: YapKeyboardPreferences, to next: YapKeyboardHapticCustomization
    ) {
        guard next != current else { return }
        draft = next
        show(next, in: prefs)
    }

    func saveSoon(to model: YapAppModel) {
        waiting?.cancel()
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.save(to: model)
        }
    }

    func save(to model: YapAppModel) {
        waiting?.cancel()
        waiting = nil
        guard let saved = draft else { return }
        model.updateKeyboardPreferences { $0.haptics = saved }
        draft = nil
    }
}

extension YapKeyboardRuntimeSettings {
    /// These preferences for feeling them in Settings: silent, and with nothing of the Studio's.
    static func felt(_ prefs: YapKeyboardPreferences) -> YapKeyboardRuntimeSettings {
        var settings = YapKeyboardRuntimeSettings(preferences: prefs)
        settings.keyboardClicks = false
        settings.customization = .default
        return settings
    }
}

extension YapKeyboardFeedbackController {
    /// One whole key press, down and up.
    func demonstrateKey(_ kind: YapKeyFeedbackKind = .character) {
        keyDown(kind)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in self?.keyReleased(kind) }
    }

    /// The end of a swipe.
    func demonstrateWord() {
        glideBegan(at: .zero, over: nil, time: 0)
        glideCommitted()
    }

    /// What the keys of `theme` feel like by themselves, whatever the user has set up instead.
    /// Nothing with Haptic Feedback off.
    func demonstrate(_ theme: YapKeyboardThemeID, in prefs: YapKeyboardPreferences) {
        var prefs = prefs
        prefs.themeID = theme
        prefs.hapticKeyPress = true
        prefs.haptics.followTheme = true
        settings = .felt(prefs)
        demonstrateKey()
    }
}

// MARK: - A Feel, Drawn

/// A press and a swipe as marks along a line: a tall one for the key, wide where it is soft and
/// thin where it is sharp, a small one for its release, then the ticks of the swipe and its word.
private struct KeyboardHapticTexture: View {
    let click: ClickHapticSpec
    let swipe: SwipeHapticSpec

    var body: some View {
        Canvas { context, size in
            let ink = GraphicsContext.Shading.color(Color(uiColor: .label))
            let quiet = GraphicsContext.Shading.color(Color(uiColor: .secondaryLabel))
            let room = size.height - 16
            func mark(_ x: CGFloat, _ strength: Double, _ sharpness: Double, _ shading: GraphicsContext.Shading) {
                let width = 1.5 + 5.5 * CGFloat(1 - sharpness)
                let height = max(3, room * CGFloat(strength))
                let bar = CGRect(x: x - width / 2, y: (size.height - height) / 2, width: width, height: height)
                context.fill(Path(roundedRect: bar, cornerRadius: width / 2, style: .continuous), with: shading)
            }
            mark(13, click.intensity, click.sharpness, ink)
            if click.keyUpEnabled { mark(23, click.keyUpIntensity, click.sharpness, ink) }
            guard swipe.style != .off else { return }
            if swipe.style.hasTrail {
                let gap: CGFloat
                switch swipe.style {
                case .grain: gap = 4.5
                case .detent: gap = 8
                default: gap = 13
                }
                for x in stride(from: CGFloat(34), to: size.width - 17, by: gap) {
                    mark(x, swipe.glideIntensity * 0.8, max(swipe.glideSharpness, 0.6), quiet)
                }
            }
            mark(size.width - 11, swipe.wordCommitIntensity, swipe.glideSharpness, ink)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - The Pad

/// Fourteen of the theme's keys, drawn by the keyboard's own renderer, that are felt and type
/// nothing. A swipe to the right over them is a swipe, and not the way back to the last page.
struct KeyboardHapticPad: UIViewRepresentable {
    var theme: YapKeyboardThemeID
    var isDark: Bool
    var blendsWithDock: Bool
    var trailColor: YapGlideTrailColor
    let feedback: YapKeyboardFeedbackController

    func makeUIView(context: Context) -> KeyboardHapticPadView {
        KeyboardHapticPadView(theme: theme, isDark: isDark, blendsWithDock: blendsWithDock, trailColor: trailColor, feedback: feedback)
    }

    func updateUIView(_ view: KeyboardHapticPadView, context: Context) {
        view.show(theme: theme, isDark: isDark, blendsWithDock: blendsWithDock, trailColor: trailColor)
    }
}

@MainActor
final class KeyboardHapticPadView: YapSwipeKeepingView {
    private let feedback: YapKeyboardFeedbackController
    private let deck: KeyboardThemeDeckView
    private let overlay: YapCalloutOverlayView

    /// The one finger that is followed.
    private var finger: UITouch?
    private var key: YapKeySpec?
    private var path: [CGPoint] = []
    private var travelled: CGFloat = 0
    private var isGliding = false

    init(
        theme: YapKeyboardThemeID, isDark: Bool, blendsWithDock: Bool, trailColor: YapGlideTrailColor,
        feedback: YapKeyboardFeedbackController
    ) {
        self.feedback = feedback
        deck = KeyboardThemeDeckView(theme: theme, isDark: isDark, blendsWithDock: blendsWithDock, style: .swatch)
        overlay = YapCalloutOverlayView(palette: Self.palette(theme, isDark, trailColor))
        super.init(frame: .zero)
        isMultipleTouchEnabled = false
        addSubview(deck)
        addSubview(overlay)
        isAccessibilityElement = true
        accessibilityLabel = "Haptic test pad"
        accessibilityHint = "Tap to feel a key. Swipe across to feel a swiped word."
        accessibilityTraits = .allowsDirectInteraction
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(theme: YapKeyboardThemeID, isDark: Bool, blendsWithDock: Bool, trailColor: YapGlideTrailColor) {
        deck.show(theme: theme, isDark: isDark, blendsWithDock: blendsWithDock)
        overlay.palette = Self.palette(theme, isDark, trailColor)
    }

    private static func palette(
        _ theme: YapKeyboardThemeID, _ isDark: Bool, _ trailColor: YapGlideTrailColor
    ) -> YapKeyboardSurfacePalette {
        YapKeyboardSurfacePalette.resolve(
            appearance: .default, fallbackIsDark: isDark, overSystemBackdrop: false, accessibility: .current,
            theme: theme, themeAppearance: isDark ? .dark : .light, glideTrailColor: trailColor
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        deck.frame = bounds
        overlay.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { drop() }
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard finger == nil, let touch = touches.first else { return }
        let point = touch.location(in: self)
        guard let key = deck.key(at: point), let kind = Self.kind(of: key.role) else { return }
        finger = touch
        self.key = key
        path = [point]
        travelled = 0
        deck.setPressed(true, key.id)
        feedback.keyDown(kind)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let finger, touches.contains(finger), key?.isLetter == true else { return }
        for sample in event?.coalescedTouches(for: finger) ?? [finger] {
            let point = sample.location(in: self)
            let over = deck.key(at: point)
            if isGliding {
                overlay.extendTrail(to: point, at: sample.timestamp)
                feedback.glideMoved(to: point, over: over?.id, time: sample.timestamp)
                continue
            }
            travelled += hypot(point.x - (path.last?.x ?? point.x), point.y - (path.last?.y ?? point.y))
            path.append(point)
            // As the keyboard tells a swipe from a tap that slipped.
            guard travelled > YapTouchArbiter.glideMinimumTravel, over?.id != key?.id else { continue }
            isGliding = true
            if let key { deck.setPressed(false, key.id) }
            overlay.beginTrail(points: path, reduceMotion: UIAccessibility.isReduceMotionEnabled, at: sample.timestamp)
            feedback.glideBegan(at: point, over: over?.id, time: sample.timestamp)
        }
        if isGliding { overlay.flushTrail() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let finger, touches.contains(finger) else { return }
        if isGliding {
            overlay.endTrail()
            feedback.glideCommitted()
        } else if let key, let kind = Self.kind(of: key.role) {
            feedback.keyReleased(kind)
        }
        letGo()
        feedback.prepareSoon()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let finger, touches.contains(finger) else { return }
        drop()
    }

    private func drop() {
        overlay.cancelTrail()
        feedback.glideCancelled()
        letGo()
    }

    private func letGo() {
        if let key { deck.setPressed(false, key.id) }
        finger = nil
        key = nil
        path = []
        isGliding = false
    }

    static func kind(of role: YapKeyRole) -> YapKeyFeedbackKind? {
        switch role {
        case .character: return .character
        case .space: return .space
        case .delete: return .delete
        case .shift, .layerToggle, .globe, .mic, .return: return .modifier
        case .blank: return nil
        }
    }
}
