import SwiftUI
import UIKit
import YapCore

/// Settings → Keyboard: everything about Yap Keyboard in one place, laid out like the
/// system's own keyboard settings.
///
///   Setup                     whether the keyboard is added and has Full Access
///   Keyboard Sandbox          the keyboard itself, full screen, to try out
///   Keyboard Mode             Voice-Only, the default, or Native Keyboard (Beta)
///   Theme                     what the keys look like, in Light and in Dark
///   Typing & Autocorrect      what happens to the letters as they are typed
///   Touch, Sound & Feedback   clicks, haptics, and the gestures on the keys
///   Voice & Layout            the voice bridge and the keyboard's bar
///   Reset                     the keyboard's dictionary, and these settings
///
/// The preferences are `YapKeyboardPreferences` in the shared store. Each change is saved
/// and announced to the keyboard (`keyboardPreferencesChanged`) as it is made.
struct KeyboardSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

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
            typingSection
            feedbackSection
            voiceSection
            resetSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Keyboard")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.snappy(duration: 0.2), value: prefs.hapticFeedbackEnabled)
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
            .accessibilityIdentifier("keyboard_pref_default_mode")
        } header: {
            Text("Keyboard Mode")
        } footer: {
            Text("Voice-Only is the default. Native Keyboard is in beta: a full letter keyboard whose Mic key is push-to-talk, so the letters never leave the screen. The typing and touch settings below apply to it.")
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

            toggle("Blend with Bottom Dock", \.blendWithBottomDock, id: "blend_dock")
        } footer: {
            Text("Sixteen looks for the keys, each with a Light and a Dark. \(themeAppearanceNote) Blend with Bottom Dock fades the theme’s background into the system’s strip under the keys. Turn it off for a solid background with a crisp edge.")
        }
    }

    private var themeAppearanceNote: String {
        switch prefs.themeAppearance {
        case .automatic: return "The theme follows Light and Dark with the app you are typing in."
        case .light: return "The theme stays Light in every app."
        case .dark: return "The theme stays Dark in every app."
        }
    }

    // MARK: - Typing & Autocorrect

    private var typingSection: some View {
        Section {
            toggle("Auto-Capitalization", \.autoCapitalization, id: "auto_capitalization")
            toggle("Auto-Correction", \.autoCorrection, id: "auto_correction")
            toggle("Check Spelling", \.checkSpelling, id: "check_spelling")
            toggle("Predictive Text Bar", \.predictiveTextBar, id: "predictive_bar")
            toggle("Enable Caps Lock", \.enableCapsLock, id: "caps_lock")
            toggle("Smart Punctuation", \.smartPunctuation, id: "smart_punctuation")
            toggle("“.” Shortcut", \.periodShortcut, id: "period_shortcut")
            toggle("Adaptive Hitboxes", \.adaptiveHitboxes, id: "adaptive_hitboxes")
            toggle("Slide to Type", \.glideTyping, id: "glide_typing")
        } header: {
            Text("Typing & Autocorrect")
        } footer: {
            Text("Double-tapping the space bar inserts a period followed by a space. Adaptive Hitboxes widens the touch area of the letters most likely to come next. Slide to Type lets you slide one finger from letter to letter to enter a word; the bar offers the other words it could have been, and Delete takes the whole word back out.")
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
            toggle("Long-Press Accents & Alternates", \.longPressAlternates, id: "alternates")
            toggle("One-Shot 123 & Shift Chords", \.slideChords, id: "slide_chords")
        } header: {
            Text("Touch, Sound & Feedback")
        } footer: {
            Text("Touch and hold the space bar to slide the cursor. With Spacebar Slide & Swipe Delete on, sliding along the space bar moves the cursor straight away, and sliding left from Delete removes whole words: slide back to restore them, or tap Undo afterwards. Hold 123 or Shift and slide onto a key to type a single symbol or capital, then snap back.")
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

            toggle("Show Catch-Up & Snippets Bar", \.showToolbarExtras, id: "toolbar_extras")
            toggle("Auto-Return 123 to ABC", \.autoReturnToLetters, id: "auto_return")
        } header: {
            Text("Voice & Layout")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let message = model.voiceBridgeMessage {
                    Text(message)
                        .foregroundStyle(YapTheme.danger)
                        .accessibilityIdentifier("voice_bridge_message")
                }
                Text("Voice Bridge lets you dictate in any app without opening Yap. The microphone stays on; audio is discarded unless you’re dictating. While Yap is open, the last second stays in memory so your first word isn’t cut off, unless Privacy Lock is on. Auto-Return switches back to letters after a space, Return or an apostrophe.")
            }
        }
    }

    // MARK: - Reset

    private var resetSection: some View {
        Section {
            Button("Reset Keyboard Dictionary", role: .destructive) {
                isConfirmingDictionaryReset = true
            }
            .accessibilityIdentifier("keyboard_reset_dictionary")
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
            .accessibilityIdentifier("keyboard_reset_settings")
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
            .accessibilityIdentifier("keyboard_pref_\(id)")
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
        .accessibilityIdentifier("voice_bridge_toggle")
    }

    private var status: String {
        guard let until = model.bridgeWarmUntil else { return "Off" }
        if model.isVoiceBridgeStarting { return "Turning on…" }
        guard model.isVoiceBridgeWarm else { return "Paused" }
        return "On until \(until.formatted(date: .omitted, time: .shortened))"
    }
}
