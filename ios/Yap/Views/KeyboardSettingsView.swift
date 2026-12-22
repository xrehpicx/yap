import SwiftUI
import UIKit
import YapCore

/// Settings → Keyboard: everything about Yap Keyboard in one place, laid out like the
/// system's own keyboard settings.
///
///   Setup                     whether the keyboard is added and has Full Access
///   Keyboard Sandbox          the keyboard itself, full screen, to try out
///   Keyboard Mode             Voice-Only, the default, or Native Keyboard (Beta)
///   Theme                     what the keys look like, in Light and in Dark, and the
///                             color of the trail behind a swipe
///   Preset                    six of the switches below, set together in one tap
///   Typing & Autocorrect      what happens to the letters as they are typed
///   Touch, Sound & Feedback   clicks, haptics, and the gestures on the keys
///   Voice & Layout            the voice bridge
///   Fine-Tune                 the finer points of all three, closed until asked for
///   Reset                     the keyboard's dictionary, and these settings
///
/// The preferences are `YapKeyboardPreferences` in the shared store. Each change is saved
/// and announced to the keyboard (`keyboardPreferencesChanged`) as it is made.
struct KeyboardSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isConfirmingDictionaryReset = false
    @State private var isConfirmingSettingsReset = false

    private var prefs: YapKeyboardPreferences {
        model.keyboardPreferences
    }

    var body: some View {
        List {
            setupSection
            sandboxSection
            modeSection
            themeSection
            presetSection
            typingSection
            feedbackSection
            voiceSection
            fineTuneSection
            resetSection
        }
        .listStyle(.insetGrouped)
        .yapSettingsPage()
        .navigationTitle("Keyboard")
        .navigationBarTitleDisplayMode(.inline)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: prefs.hapticFeedbackEnabled)
        .onAppear {
            model.refreshKeyboardSetup()
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from the Settings app: it may be set up now.
            if phase == .active {
                model.refreshKeyboardSetup()
            }
        }
    }

    // MARK: - Setup & Full Access

    @ViewBuilder
    private var setupSection: some View {
        if model.keyboardSetup.isReady {
            Section {
                LabeledContent {
                    HStack(spacing: 5) {
                        Text("Ready")
                        Image(systemName: "checkmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(YapTheme.success)
                            .accessibilityHidden(true)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Yap Keyboard")
                        Text("Full Access enabled")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("keyboard_setup_ready")
            }
        } else {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Label(setupTitle, systemImage: "exclamationmark.circle")
                        .font(.body.weight(.medium))
                        .foregroundStyle(YapTheme.textPrimary)
                    Text(setupInstruction)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("keyboard_setup_instruction")
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("keyboard_setup_banner")

                Button {
                    openSystemSettings()
                } label: {
                    Label("Open iOS Settings", systemImage: "arrow.up.forward.app")
                }
                .accessibilityIdentifier("keyboard_open_settings_button")
            } header: {
                Text("Set Up")
            } footer: {
                Text("Allow Full Access lets Yap Keyboard reach Yap for on-device dictation and these settings. Nothing you type leaves this iPhone.")
            }
        }
    }

    private var setupTitle: String {
        model.keyboardSetup == .needsFullAccess ? "Full Access Is Off" : "Yap Keyboard Isn’t Added Yet"
    }

    /// Matches where "Open iOS Settings" lands: Yap's own page in Settings, which has a
    /// Keyboards row.
    private var setupInstruction: String {
        switch model.keyboardSetup {
        case .notAdded, .ready:
            return "Open Settings → Keyboards → turn on Yap Keyboard and Allow Full Access."
        case .needsFullAccess:
            return "Open Settings → Keyboards → turn on Allow Full Access, then switch to Yap Keyboard with the Globe key."
        }
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - Sandbox

    private var sandboxSection: some View {
        Section {
            NavigationLink(value: YapSettingsRoute.keyboardSandbox) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Try Keyboard Sandbox")
                            .foregroundStyle(YapTheme.textPrimary)
                        Text("Try the live keyboard, or preview both modes")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    YapSettingsBadge(systemImage: "hand.tap")
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("keyboard_try_sandbox")
        }
    }

    // MARK: - Keyboard Mode

    /// Which keyboard Yap Keyboard is. Chosen here and nowhere else: neither keyboard has
    /// a key that switches to the other. Voice-Only is the default; Native Keyboard is
    /// marked Beta wherever it is named.
    private var modeSection: some View {
        Section {
            Picker(selection: model.keyboardBinding(\.defaultDeckMode)) {
                ForEach(YapKeyboardDeckMode.allCases) { mode in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mode.displayTitle)
                        Text(mode.summary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .tag(mode)
                    .accessibilityIdentifier("keyboard_pref_mode_\(mode.rawValue)")
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .yapSettingRow("keyboard_pref_default_mode")
        } header: {
            Text("Keyboard Mode")
        } footer: {
            Text("Voice-Only is the default. Native Keyboard is in beta: a full letter keyboard with a push-to-talk microphone on the bar over the keys, so the letters never leave the screen. The typing and touch settings below apply to it.")
        }
    }

    // MARK: - Theme

    /// The theme the keys wear, with a chip of its colors: the way into the theme picker.
    /// Under it, whether its background fades out above the system's strip.
    private var themeSection: some View {
        Section {
            NavigationLink(value: YapSettingsRoute.keyboardThemes) {
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(prefs.themeID.displayName)
                        KeyboardThemeChip(variant: YapKeyboardTheme.variant(
                            prefs.themeID,
                            appearance: prefs.themeAppearance,
                            fallbackIsDark: colorScheme == .dark
                        ))
                    }
                } label: {
                    Label {
                        Text("Theme")
                            .foregroundStyle(YapTheme.textPrimary)
                    } icon: {
                        YapSettingsBadge(systemImage: "paintpalette")
                    }
                }
            }
            .accessibilityIdentifier("keyboard_theme_row")

            SwipeTrailColorRow(
                color: model.keyboardBinding(\.glideTrailColor),
                variant: YapKeyboardTheme.variant(
                    prefs.themeID, appearance: prefs.themeAppearance, fallbackIsDark: colorScheme == .dark
                ),
                isGlideOn: prefs.glideTyping
            )
            .yapSettingRow("keyboard_pref_trail_color")

            toggle("Blend with Bottom Dock", \.blendWithBottomDock, id: "blend_dock")
        } footer: {
            Text("Sixteen looks for the keys, each with a Light and a Dark. \(themeAppearanceNote) Blend with Bottom Dock fades the theme’s background into the system’s strip under the keys. Turn it off for a solid background with a crisp edge. Swipe Trail Color is the trail behind your finger when you slide to type.")
        }
    }

    private var themeAppearanceNote: String {
        switch prefs.themeAppearance {
        case .automatic: return "The theme follows Light and Dark with the app you are typing in."
        case .light: return "The theme stays Light in every app."
        case .dark: return "The theme stays Dark in every app."
        }
    }

    // MARK: - Preset

    /// The four presets, the one in effect ticked, or "Custom" when the switches are the
    /// user's own. A tap sets six switches, and nothing else on the page.
    private var presetSection: some View {
        let active = YapKeyboardPreset.active(in: prefs)
        return Section {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("Preset", value: active?.displayName ?? YapKeyboardPreset.customName)
                    .accessibilityIdentifier("keyboard_preset_active")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 8)], spacing: 8) {
                    ForEach(YapKeyboardPreset.allCases) { preset in
                        presetButton(preset, isActive: preset == active)
                    }
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)
            .yapSettingRow("keyboard_pref_presets")
        } footer: {
            Text(active?.summary ?? "Your own mix. Choosing a preset sets correction, capitals, punctuation, clicks and haptics, and leaves everything else alone.")
        }
    }

    private func presetButton(_ preset: YapKeyboardPreset, isActive: Bool) -> some View {
        Button {
            guard !isActive else { return }
            YapHaptics.light()
            model.updateKeyboardPreferences { preset.apply(to: &$0) }
        } label: {
            HStack(spacing: 6) {
                Text(preset.displayName)
                    .foregroundStyle(YapTheme.textPrimary)
                if isActive {
                    Image(systemName: "checkmark")
                        .foregroundStyle(YapTheme.accent)
                }
            }
            .font(.subheadline.weight(isActive ? .semibold : .regular))
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(YapTheme.accent, lineWidth: isActive ? 1.5 : 0)
            }
        }
        // Borderless: in a List a plain row of buttons is all pressed at once.
        .buttonStyle(.borderless)
        .accessibilityLabel(preset.displayName)
        .accessibilityHint(preset.summary)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("keyboard_preset_\(preset.rawValue)")
    }

    // MARK: - Typing & Autocorrect

    private var typingSection: some View {
        Section {
            toggle("Auto-Capitalization", \.autoCapitalization, id: "auto_capitalization")
            toggle("Auto-Correction", \.autoCorrection, id: "auto_correction")
            toggle("Predictive Text Bar", \.predictiveTextBar, id: "predictive_bar")
            toggle("Slide to Type", \.glideTyping, id: "glide_typing")
        } header: {
            Text("Typing & Autocorrect")
        } footer: {
            Text("Slide to Type lets you slide one finger from letter to letter to enter a word; the bar offers the other words it could have been, and Delete takes the whole word back out.")
        }
    }

    // MARK: - Touch, Sound & Feedback

    private var feedbackSection: some View {
        Section {
            toggle("Keyboard Clicks", \.keyboardClicks, id: "clicks")
            toggle("Haptic Feedback", \.hapticFeedbackEnabled, id: "haptics")
            if prefs.hapticFeedbackEnabled {
                toggle("Key Press Haptics", \.hapticKeyPress, id: "haptic_keys", indented: true)
                toggle("Modifier & Delete Haptics", \.hapticModifiers, id: "haptic_modifiers", indented: true)
                toggle("Trackpad Haptics", \.hapticTrackpad, id: "haptic_trackpad", indented: true)
            }
            toggle("Key Press Popup Callouts", \.keyPressCallouts, id: "callouts")
            toggle("Spacebar Cursor Trackpad", \.spacebarTrackpad, id: "trackpad")
            toggle("Spacebar Slide & Swipe Delete", \.gboardGestures, id: "gboard_gestures")
        } header: {
            Text("Touch, Sound & Feedback")
        } footer: {
            Text("Touch and hold the space bar to slide the cursor. With Spacebar Slide & Swipe Delete on, sliding along the space bar moves the cursor straight away, and sliding left from Delete removes whole words: slide back to restore them, or tap Undo afterwards.")
        }
    }

    // MARK: - Voice & Layout

    private var voiceSection: some View {
        Section {
            VoiceBridgeToggleRow()

            toggle("Auto-Listen on Keyboard Open", \.autoListenOnKeyboardOpen, id: "auto_listen")

            Picker("Stay Ready For", selection: Binding(
                get: { model.settings.bridgeKeepWarmMinutes },
                set: { model.setKeepWarmMinutes($0) }
            )) {
                ForEach(YapSettings.keepWarmChoices, id: \.self) { minutes in
                    Text(YapSettings.keepWarmLabel(minutes)).tag(minutes)
                }
            }
            .accessibilityIdentifier("keyboard_pref_keep_warm")
        } header: {
            Text("Voice & Layout")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let message = model.voiceBridgeMessage {
                    Text(message)
                        .foregroundStyle(YapTheme.danger)
                        .accessibilityIdentifier("voice_bridge_message")
                }
                Text("Voice Bridge lets you dictate in any app without opening Yap. The microphone stays on; audio is discarded unless you’re dictating. While Yap is open, the last second stays in memory so your first word isn’t cut off, unless Privacy Lock is on.")
            }
        }
    }

    // MARK: - Fine-Tune

    private var fineTuneSection: some View {
        YapFineTuneSection(page: .keyboard) {
            toggle("Check Spelling", \.checkSpelling, id: "check_spelling")
            toggle("Enable Caps Lock", \.enableCapsLock, id: "caps_lock")
            toggle("Smart Punctuation", \.smartPunctuation, id: "smart_punctuation")
            toggle("“.” Shortcut", \.periodShortcut, id: "period_shortcut")
            toggle("Adaptive Hitboxes", \.adaptiveHitboxes, id: "adaptive_hitboxes")
            toggle("Long-Press Accents & Alternates", \.longPressAlternates, id: "alternates")
            toggle("One-Shot 123 & Shift Chords", \.slideChords, id: "slide_chords")
            toggle("Show Catch-Up & Snippets Bar", \.showToolbarExtras, id: "toolbar_extras")
            toggle("Auto-Return 123 to ABC", \.autoReturnToLetters, id: "auto_return")
        } footer: {
            Text("“.” Shortcut: double-tapping the space bar inserts a period followed by a space. Adaptive Hitboxes widens the touch area of the letters most likely to come next. With One-Shot Chords, hold 123 or Shift and slide onto a key to type a single symbol or capital, then snap back. Auto-Return switches back to letters after a space, Return or an apostrophe.")
        }
    }

    // MARK: - Reset

    private var resetSection: some View {
        Section {
            Button("Reset Keyboard Dictionary", role: .destructive) {
                isConfirmingDictionaryReset = true
            }
            .yapSettingRow("keyboard_reset_dictionary")
            .confirmationDialog(
                "Reset Keyboard Dictionary?",
                isPresented: $isConfirmingDictionaryReset,
                titleVisibility: .visible
            ) {
                Button("Reset Dictionary", role: .destructive) {
                    model.resetKeyboardLearning()
                    YapHaptics.success()
                }
            } message: {
                Text("Yap Keyboard forgets the words it has learned and the corrections you turned down. Your settings, vocabulary and snippets stay.")
            }

            Button("Reset Keyboard Settings", role: .destructive) {
                isConfirmingSettingsReset = true
            }
            .disabled(prefs.isAtDefaults)
            .yapSettingRow("keyboard_reset_settings")
            .confirmationDialog(
                "Reset Keyboard Settings?",
                isPresented: $isConfirmingSettingsReset,
                titleVisibility: .visible
            ) {
                Button("Reset Settings", role: .destructive) {
                    model.resetKeyboardPreferences()
                    YapHaptics.success()
                }
            } message: {
                Text("Every setting on this page goes back to how it was when Yap Keyboard was first added.")
            }
        } header: {
            Text("Reset")
        } footer: {
            if let resetAt = prefs.dictionaryResetAt, prefs.dictionaryResetGeneration > 0 {
                Text("Dictionary last reset \(resetAt.formatted(date: .abbreviated, time: .shortened)).")
                    .accessibilityIdentifier("keyboard_reset_dictionary_status")
            }
        }
    }

    // MARK: - Rows

    private func toggle(
        _ title: String,
        _ keyPath: WritableKeyPath<YapKeyboardPreferences, Bool>,
        id: String,
        indented: Bool = false
    ) -> some View {
        Toggle(title, isOn: model.keyboardBinding(keyPath))
            .padding(.leading, indented ? 18 : 0)
            .yapSettingRow("keyboard_pref_\(id)")
    }
}

/// "Swipe Trail Color": the trail as it will look on this theme's keys, the presets, and a
/// color well for any other. What is picked is on the keyboard at once.
struct SwipeTrailColorRow: View {
    @Binding var color: YapGlideTrailColor
    let variant: YapKeyboardThemeVariant
    let isGlideOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Swipe Trail Color")
                            .foregroundStyle(YapTheme.textPrimary)
                        Text(isGlideOn ? color.title : "\(color.title) · Slide to Type is off")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    YapSettingsBadge(systemImage: "scribble.variable")
                }
                Spacer(minLength: 8)
                SwipeTrailPreview(color: color, variant: variant)
                    .frame(width: 104, height: 34)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(YapGlideTrailColor.presets, id: \.self) { preset in
                        swatch(preset)
                    }
                    ColorPicker("Custom Swipe Trail Color", selection: customColor, supportsOpacity: false)
                        .labelsHidden()
                        .frame(width: 34, height: 34)
                        .accessibilityIdentifier("keyboard_trail_color_custom")
                }
                .padding(.horizontal, 3)
                .padding(.vertical, 3)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private func swatch(_ preset: YapGlideTrailColor) -> some View {
        let isChosen = color == preset
        return Button {
            guard !isChosen else { return }
            color = preset
            YapHaptics.light()
        } label: {
            Circle()
                .fill(LinearGradient(
                    colors: SwipeTrailPreview.colors(of: preset, on: variant), startPoint: .leading, endPoint: .trailing
                ))
                .frame(width: 28, height: 28)
                .overlay(Circle().strokeBorder(Color(uiColor: .separator), lineWidth: 0.5))
                .padding(3)
                .overlay {
                    Circle().strokeBorder(YapTheme.textPrimary, lineWidth: isChosen ? 2 : 0)
                }
                .contentShape(Circle())
        }
        // Borderless: in a List a plain row of buttons is all pressed at once.
        .buttonStyle(.borderless)
        .accessibilityLabel(preset.title)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("keyboard_trail_color_\(preset.storageValue)")
    }

    /// The color well: what is chosen now, and any color picked in it as a custom one.
    private var customColor: Binding<Color> {
        Binding(
            get: { SwipeTrailPreview.colors(of: color, on: variant).last ?? .orange },
            set: { picked in
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
                guard UIColor(picked).getRed(&red, green: &green, blue: &blue, alpha: nil) else { return }
                func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
                color = .custom(hex: byte(red) << 16 | byte(green) << 8 | byte(blue))
            }
        )
    }
}

/// A stroke of the trail over the theme's own letter caps, in the colors the keyboard draws
/// it in: thin where the swipe began and broad under the finger.
struct SwipeTrailPreview: View {
    let color: YapGlideTrailColor
    let variant: YapKeyboardThemeVariant

    static func colors(of color: YapGlideTrailColor, on variant: YapKeyboardThemeVariant) -> [Color] {
        let accent = variant.glideTrail(increaseContrast: false)
        guard color != .themeAccent else { return [Color(uiColor: UIColor(accent)), Color(uiColor: UIColor(accent))] }
        let palette = YapGlideTrailPalette(
            color: color, accent: accent, cap: variant.legendBackdrop(.alpha, increaseContrast: false), isDark: variant.isDark
        )
        let ramp = palette.ramp.map { Color(uiColor: UIColor($0)) }
        return ramp.count > 1 ? ramp : ramp + ramp
    }

    var body: some View {
        Canvas { context, size in
            let gap: CGFloat = 4, keys = 3
            let width = (size.width - gap * CGFloat(keys + 1)) / CGFloat(keys)
            let cap = Color(uiColor: UIColor(variant.legendBackdrop(.alpha, increaseContrast: false)))
            for key in 0..<keys {
                let frame = CGRect(
                    x: gap + CGFloat(key) * (width + gap), y: gap, width: width, height: size.height - 2 * gap
                )
                context.fill(Path(roundedRect: frame, cornerRadius: 6, style: .continuous), with: .color(cap))
            }
            let steps = 160
            func point(_ step: Int) -> CGPoint {
                let t = CGFloat(step) / CGFloat(steps)
                return CGPoint(x: 12 + t * (size.width - 24), y: size.height / 2 + sin(t * 2 * .pi) * size.height * 0.2)
            }
            let colors = Self.colors(of: color, on: variant)
            for step in 0...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let half = max(0.6, 4 * t.squareRoot())
                let center = point(step)
                context.fill(
                    Path(ellipseIn: CGRect(x: center.x - half, y: center.y - half, width: 2 * half, height: 2 * half)),
                    with: .color(colors[Int((t * CGFloat(colors.count - 1)).rounded())].opacity(1))
                )
            }
        }
        .background(
            Color(uiColor: UIColor(variant.trayBackdrop)), in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .accessibilityHidden(true)
    }
}

/// The one control for the keyboard voice bridge: a switch that says what state it is in.
/// On: "On until 3:11 AM". The microphone was taken away: "Paused". Otherwise "Off".
struct VoiceBridgeToggleRow: View {
    @EnvironmentObject private var model: YapAppModel

    var body: some View {
        Toggle(isOn: Binding(
            get: { model.bridgeWarmUntil != nil },
            set: { isOn in
                guard isOn != (model.bridgeWarmUntil != nil) else { return }
                YapHaptics.light()
                if isOn {
                    model.startVoiceBridge()
                } else {
                    model.stopVoiceBridge()
                }
            }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Voice Bridge")
                // Re-read every 20 s so "Paused" and the end of the window show up unprompted.
                TimelineView(.periodic(from: .now, by: 20)) { _ in
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .yapSettingRow("voice_bridge_toggle")
    }

    private var status: String {
        guard let until = model.bridgeWarmUntil else { return "Off" }
        if model.isVoiceBridgeStarting { return "Turning on…" }
        guard model.isVoiceBridgeWarm else { return "Paused" }
        return "On until \(until.formatted(date: .omitted, time: .shortened))"
    }
}
