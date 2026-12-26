import SwiftUI
import UIKit
import YapCore

/// Settings → Keyboard: everything about Yap Keyboard in one place, laid out like the
/// system's own keyboard settings.
///
///   Keyboard Studio           the keyboard as it is now, and the way to change all of it;
///                             under Setup for as long as there is something to set up
///   Setup                     whether the keyboard is added and has Full Access
///   Keyboard Sandbox          the keyboard itself, full screen, to try out
///   Keyboard Mode             Native Keyboard, the default, or Voice-Only
///   Silent & Fast Typing      typing without talking, and without looking: a page of its own
///   Theme                     what the keys look like, in Light and in Dark, the trail
///                             behind a swipe, and what a blank keyboard shows
///   Preset                    six of the switches below, set together in one tap
///   Typing & Autocorrect      what happens to the letters as they are typed
///   Touch, Sound & Feedback   clicks, haptics and how they feel, and the gestures on the keys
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
    @YapSettingsMotionReader private var motion

    @State private var isConfirmingDictionaryReset = false
    @State private var isConfirmingSettingsReset = false
    /// The trail's shape and the canvas, in words: they are kept beside the preferences.
    @State private var canvasAndTrail = ""
    /// The trail is the theme's own, and so is the color its "Theme" stands for.
    @State private var trailFollowsTheme = true

    private var prefs: YapKeyboardPreferences {
        model.keyboardPreferences
    }

    var body: some View {
        List {
            if model.keyboardSetup.isReady {
                studioSection
                setupSection
            } else {
                setupSection
                studioSection
            }
            sandboxSection
            modeSection
            silentTypingSection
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
        .animation(motion.curve(for: .haptics).map(Animation.init), value: prefs.hapticFeedbackEnabled)
        .onAppear {
            model.refreshKeyboardSetup()
            let powerPack = model.store.loadKeyboardPowerPackPreferences()
            trailFollowsTheme = powerPack.trailFollowsTheme
            let trail = YapKeyboardTheme.trail(
                chosen: powerPack.glideTrail, followsTheme: powerPack.trailFollowsTheme, on: prefs.themeID,
                color: prefs.glideTrailColor
            )
            canvasAndTrail = "\(model.store.blankCanvasMode.title) · \(trail.style.shape.title)"
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from the Settings app: it may be set up now.
            if phase == .active {
                model.refreshKeyboardSetup()
            }
        }
    }

    // MARK: - Keyboard Studio

    private var studioSection: some View {
        Section {
            YapKeyboardStudioHero()
                .yapSettingRow("keyboard_studio")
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
                        Text("Type on your keyboard here before you use it in other apps")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    YapSettingsBadge(systemImage: "hand.tap")
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("keyboard_try_sandbox")

            NavigationLink(value: YapSettingsRoute.keyboardStickers) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Saved Stickers")
                            .foregroundStyle(YapTheme.textPrimary)
                        Text("Import your saved iOS stickers, Memoji, or copied images into Yap Keyboard")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    YapSettingsBadge(systemImage: "star.square.fill")
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("keyboard_saved_stickers")
        }
    }

    // MARK: - Keyboard Mode

    /// Which keyboard Yap Keyboard is. Chosen here and nowhere else: neither keyboard has
    /// a key that switches to the other. Native Keyboard is the default; Voice-Only is
    /// available for dictation-first use.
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
            Text("Native Keyboard is the default: type as usual, or hold the microphone above the keys to talk. Choose Voice-Only if you mostly dictate: it swaps the letters for one large pad to hold and talk.")
        }
    }

    // MARK: - Silent & Fast Typing

    private var silentTypingSection: some View {
        Section {
            NavigationLink(value: YapSettingsRoute.silentTyping) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Silent & Fast Typing")
                            .foregroundStyle(YapTheme.textPrimary)
                        Text("Shorthand, eyes-free and sensor typing for when you can’t talk")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("Now: \(prefs.customization.silent.summary)")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                    }
                } icon: {
                    YapSettingsBadge(systemImage: "hand.draw")
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("keyboard_silent_typing")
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
                isGlideOn: prefs.glideTyping,
                themeColor: trailFollowsTheme ? YapKeyboardTheme.signatureTrail(for: prefs.themeID).color : .themeAccent
            )
            .yapSettingRow("keyboard_pref_trail_color")

            NavigationLink {
                YapStudioCanvasView()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Blank Canvas & Trails")
                        .foregroundStyle(YapTheme.textPrimary)
                    Text("What shows behind blank keys, and the ribbon behind a swipe")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("Now: \(canvasAndTrail)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("keyboard_canvas_and_trails")

            toggle(
                "Blend with Bottom Dock", "Fades the keyboard’s color into the strip with the Globe key. Off, it ends in a crisp edge.",
                \.blendWithBottomDock, id: "blend_dock"
            )
        } footer: {
            Text("A theme changes the color and shape of the keys. There are thirty-six, each with a Light, a Dark and a feel of its own. \(themeAppearanceNote)")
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
            Text(active?.summary ?? "Your own mix. A preset sets correction, capitals, punctuation, clicks and haptics in one tap, and leaves everything else alone.")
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
            toggle(
                "Auto-Capitalization", "Starts each sentence with a capital, and writes “I” for “i”",
                \.autoCapitalization, id: "auto_capitalization"
            )
            toggle(
                "Auto-Correction", "Fixes a likely typo when you tap Space or a punctuation mark",
                \.autoCorrection, id: "auto_correction"
            )
            toggle(
                "Predictive Text Bar",
                "Shows next-word suggestions above the keys right after typing or swiping. Swipe sideways across the suggestion bar to switch into Full-Sentence Prediction mode.",
                \.predictiveTextBar, id: "predictive_bar"
            )
            toggle(
                "Use Ambient Context for Predictions",
                "Lets Full-Sentence Prediction draw from your unlocked Ambient Mode moments and synced Mac context. On iPhone, iOS restricts keyboards from reading other apps’ screens.",
                \.useAmbientContextForPredictions, id: "ambient_predictions"
            )
            .disabled(!prefs.predictiveTextBar)
            toggle(
                "Follow-Up Suggestions",
                "Right after you send a message, offers what you might say next. Learned on this iPhone from what you type and dictate.",
                \.suggestsFollowUps, id: "follow_ups"
            )
            .disabled(!prefs.predictiveTextBar)
            toggle(
                "Slide to Type", "Swipe typing: glide one finger from letter to letter, then lift to type the word",
                \.glideTyping, id: "glide_typing"
            )
        } header: {
            Text("Typing & Autocorrect")
        } footer: {
            Text("After a swipe, the bar suggests the next word. Tap Delete once to remove the swiped word, and the bar shows other words it could have been.")
        }
    }

    // MARK: - Touch, Sound & Feedback

    private var feedbackSection: some View {
        Section {
            toggle("Keyboard Clicks", "Plays a click for every key you press", \.keyboardClicks, id: "clicks")
            toggle("Haptic Feedback", "Small taps you feel while typing", \.hapticFeedbackEnabled, id: "haptics")
            if prefs.hapticFeedbackEnabled {
                toggle("Key Press Haptics", "For letters and Space", \.hapticKeyPress, id: "haptic_keys", indented: true)
                toggle(
                    "Modifier & Delete Haptics", "For Shift, 123, Delete, Return and the microphone",
                    \.hapticModifiers, id: "haptic_modifiers", indented: true
                )
                toggle(
                    "Trackpad Haptics", "While you move the cursor with the space bar",
                    \.hapticTrackpad, id: "haptic_trackpad", indented: true
                )
                KeyboardHapticsRow()
            }
            toggle(
                "Key Press Popup Callouts", "Shows the letter in a bubble above your finger as you press it",
                \.keyPressCallouts, id: "callouts"
            )
            toggle(
                "Spacebar Cursor Trackpad", "Touch and hold Space, then drag to move the cursor",
                \.spacebarTrackpad, id: "trackpad"
            )
            toggle(
                "Spacebar Slide & Swipe Delete",
                "Slide along Space to move the cursor without waiting, or drag left from ⌫ to delete: slowly by the letter, quickly by the word",
                \.gboardGestures, id: "gboard_gestures"
            )
            deleteSwipeSensitivity
        } header: {
            Text("Touch, Sound & Feedback")
        } footer: {
            Text("Deleted too much with a swipe? Slide back to the right before you lift to restore it, or tap Undo above the keys.")
        }
    }

    private var deleteSwipeSensitivity: some View {
        let sensitivity = prefs.backspaceSwipeSensitivity
        return YapStudioSlider(
            title: "Delete Swipe Sensitivity",
            note: "Controls how far left you pull from ⌫ to delete each letter or word (lower = more precise, higher = faster).",
            value: Self.sensitivityLabel(sensitivity),
            position: Binding(
                get: { sensitivity },
                set: { position in
                    // The slider's own tenths are a hair off, and 1 has to be 1 to be the default.
                    let tenths = (position * 10).rounded() / 10
                    model.updateKeyboardPreferences { $0.backspaceSwipeSensitivity = tenths }
                }
            ),
            range: YapBackspaceSwipe.sensitivityRange,
            step: 0.1
        )
        .disabled(!prefs.gboardGestures)
        .yapSettingRow("keyboard_pref_backspace_sensitivity")
    }

    /// "Balanced · 1.0×".
    private static func sensitivityLabel(_ sensitivity: Double) -> String {
        let name: String
        switch sensitivity {
        case ..<0.85: name = "Gentle"
        case ..<1.25: name = "Balanced"
        default: name = "Fast"
        }
        let times = sensitivity.formatted(.number.precision(.fractionLength(1)))
        return "\(name) · \(times)×"
    }

    // MARK: - Voice & Layout

    private var voiceSection: some View {
        Section {
            VoiceBridgeToggleRow()

            toggle(
                "Auto-Listen on Keyboard Open", "Starts dictating as soon as the keyboard appears, while Voice Bridge is on",
                \.autoListenOnKeyboardOpen, id: "auto_listen"
            )

            YapStudioPicker("Stay Ready For", YapSettings.keepWarmChoices, selection: Binding(
                get: { model.settings.bridgeKeepWarmMinutes },
                set: { model.setKeepWarmMinutes($0) }
            ), note: "How long Voice Bridge stays on", name: { YapSettings.keepWarmLabel($0) })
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
                Text("Voice Bridge lets the keyboard’s microphone work in any app without opening Yap first. The microphone stays on; audio is discarded unless you’re dictating. While Yap is open, the last second stays in memory so your first word isn’t cut off, unless Privacy Lock is on.")
            }
        }
    }

    // MARK: - Fine-Tune

    private var fineTuneSection: some View {
        YapFineTuneSection(page: .keyboard) {
            toggle("Check Spelling", "Looks for misspelled words as you type", \.checkSpelling, id: "check_spelling")
            toggle("Enable Caps Lock", "Double-tap Shift to keep typing in capitals", \.enableCapsLock, id: "caps_lock")
            toggle(
                "Smart Punctuation", "Turns straight quotes into curly ones, and two hyphens into a dash",
                \.smartPunctuation, id: "smart_punctuation"
            )
            toggle("“.” Shortcut", "Double-tap Space to type a period and a space", \.periodShortcut, id: "period_shortcut")
            toggle(
                "Adaptive Hitboxes", "Makes the letters you are likely to type next easier to hit. The keys look the same.",
                \.adaptiveHitboxes, id: "adaptive_hitboxes"
            )
            toggle(
                "Long-Press Accents & Alternates", "Hold a key to pick an accented letter, number or symbol, such as é on E",
                \.longPressAlternates, id: "alternates"
            )
            toggle(
                "One-Shot 123 & Shift Chords",
                "Press Shift or 123, slide onto a key and lift: one capital or symbol, then back to letters",
                \.slideChords, id: "slide_chords"
            )
            toggle(
                "Show Catch-Up & Snippets Bar", "Buttons above the Voice-Only pad for a recap of what was said, and your saved text",
                \.showToolbarExtras, id: "toolbar_extras"
            )
            toggle(
                "Auto-Return 123 to ABC", "Goes back to letters after a space, Return or an apostrophe",
                \.autoReturnToLetters, id: "auto_return"
            )
        } footer: {
            Text("These are on from the start. Turn one off if it gets in your way.")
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
                Text("Yap Keyboard forgets the words, sentences and follow-ups it has learned, the corrections you turned down, and which emoji you pinned, picked lately and use most, with their skin tones. Your settings, vocabulary and snippets stay.")
            }

            Button("Reset Keyboard Settings", role: .destructive) {
                isConfirmingSettingsReset = true
            }
            .disabled(prefs.isAtDefaults && !model.settingsState.isHapticStrengthChanged)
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
        _ note: String,
        _ keyPath: WritableKeyPath<YapKeyboardPreferences, Bool>,
        id: String,
        indented: Bool = false
    ) -> some View {
        Toggle(isOn: model.keyboardBinding(keyPath)) {
            YapStudioLabel(title: title, note: note)
        }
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
    /// What "Theme" is drawn in: the theme's trail has a color of its own while it is followed.
    var themeColor = YapGlideTrailColor.themeAccent

    private func drawn(_ color: YapGlideTrailColor) -> YapGlideTrailColor { color == .themeAccent ? themeColor : color }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Swipe Trail Color")
                            .foregroundStyle(YapTheme.textPrimary)
                        Text(isGlideOn ? "The ribbon behind your finger: \(color.title)" : "\(color.title) · Slide to Type is off")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    YapSettingsBadge(systemImage: "scribble.variable")
                }
                Spacer(minLength: 8)
                SwipeTrailPreview(color: drawn(color), variant: variant)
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
            .yapWithoutScrollEdgeEffect()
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
                    colors: SwipeTrailPreview.colors(of: drawn(preset), on: variant), startPoint: .leading, endPoint: .trailing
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
            get: { SwipeTrailPreview.colors(of: drawn(color), on: variant).last ?? .orange },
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
/// it in: thin where the swipe began and broad under the finger, or in a shape of its own.
struct SwipeTrailPreview: View {
    let color: YapGlideTrailColor
    let variant: YapKeyboardThemeVariant
    /// The trail's shape, width and taper. `nil` is only about the color.
    var style: YapGlideTrailStyle?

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
            if let style {
                // Smaller than on the keys, and all of it: chalk's grain and mercury's beads need a
                // longer path than fits here at their real size.
                let scale: CGFloat = 0.6
                context.scaleBy(x: scale, y: scale)
                YapTrailPainter.draw(
                    YapTrailPainter.sample(style, in: CGSize(width: size.width / scale, height: size.height / scale)), style: style,
                    palette: YapGlideTrailPalette(
                        color: color, accent: variant.glideTrail(increaseContrast: false),
                        cap: variant.legendBackdrop(.alpha, increaseContrast: false), isDark: variant.isDark
                    ),
                    onLightCaps: variant.alpha.fill.luminance > 0.4, in: &context
                ) { Color(uiColor: UIColor($0)) }
                return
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
