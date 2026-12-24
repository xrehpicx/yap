import SwiftUI
import YapCore

/// Settings → Keyboard → Silent & Fast Typing: writing when you can't talk, or can't look.
///
///   Shorthand                 a sentence typed short, and a message from fragments
///   Eyes-Free & One-Handed    drafts for later, typing blind, and answers by feel
///   Sensors (Beta)            the microphone at your ear, the camera, and the back of the iPhone
///   Gestures                  which key each is on, and where the Gesture Map has it otherwise
///   Reset
///
/// Everything here is `YapKeyboardCustomization.silent`, saved as the Studio saves the rest of it.
struct YapSilentTypingSettingsView: View {
    var body: some View {
        YapStudioHost { YapSilentTypingPage(session: $0) }
    }
}

private struct YapSilentTypingPage: View {
    @ObservedObject var session: YapStudioSession
    @EnvironmentObject private var model: YapAppModel
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var pocket = YapPocketService.shared
    @State private var isConfirmingEmpty = false
    @State private var isConfirmingReset = false
    /// Privacy Lock is off, and no settings were ever saved that say so: the user is asked.
    @State private var needsConfirmation = false

    private var config: YapSilentTypingConfig { session.customization.silent }

    var body: some View {
        YapStudioPage(title: "Silent & Fast Typing", session: session) {
            shorthandSection
            eyesFreeSection
            sensorSection
            gestureSection
            resetSection
        }
        .yapSettingsPage()
        .onAppear { checkLock() }
        .onChange(of: hasSensorOn) { checkLock() }
        .onChange(of: model.settings.privacyLockEnabled) { checkLock() }
        .onChange(of: scenePhase) { checkLock() }
    }

    // MARK: - Shorthand

    private var shorthandSection: some View {
        Section {
            toggle(.expand, "Expand Shorthand", "Flick up on Space to write out a sentence you typed short")
                .yapSettingRow("silent_expand")
            toggle(.stubs, "Two-Letter Stubs", "tm → tomorrow. Learns the words you use most")
                .yapSettingRow("silent_stubs")
            toggle(.telegraph, "Dropped Vowels", "cn u snd th rprt → Can you send the report")
                .yapSettingRow("silent_telegraph")
            toggle(.initials, "First-Letter Taps", "One letter per word; swipe the words that matter")
                .yapSettingRow("silent_initials")
            toggle(.safetyChips, "Check Names, Times & “Not”", "Asks before a guess that changes the meaning")
                .yapSettingRow("silent_safety_chips")
            toggle(.gist, "Gist", "Jot fragments, slide up on Return for a full message in your voice")
                .yapSettingRow("silent_gist")
        } header: {
            Text("Shorthand")
        } footer: {
            Text(config.isOn(.gist)
                ? "Delete, pressed once, brings back exactly what you typed. With Gist on, Return needs a clean tap: a finger that slides sends nothing."
                : "Delete, pressed once, brings back exactly what you typed.")
        }
    }

    // MARK: - Eyes-Free & One-Handed

    private var eyesFreeSection: some View {
        Section {
            toggle(.pocket, "Pocket Drafts", "Dictate when you’re alone; later type two letters of the name or topic to drop it in")
                .yapSettingRow("silent_pocket")
            YapStudioPicker("Keep Drafts For", YapPocketKeep.allCases, selection: session.binding(\.silent.pocketKeep), name: \.title)
                .disabled(!config.isOn(.pocket))
                .yapSettingRow("silent_pocket_keep")
            toggle(.burst, "Blind Burst", "Hold two fingers on the keys, type a sentence without looking, and Yap fixes it at once")
                .yapSettingRow("silent_burst")
            toggle(.burstTicks, "Doubt Ticks", "One tap you can feel for each word Yap isn’t sure of")
                .yapSettingRow("silent_burst_ticks")
            toggle(.replyPad, "Reply Pad", "Copy a message, tap Reply, slide between No and Yes, Brief and Warm")
                .yapSettingRow("silent_reply_pad")
            toggle(.replyAmbient, "Use What Ambient Heard", "Shows a line Ambient heard about the message. Plain and Warm replies can then name what it’s about")
                .yapSettingRow("silent_reply_ambient")
        } header: {
            Text("Eyes-Free & One-Handed")
        } footer: {
            Text(config.isOn(.replyAmbient)
                ? "Pocket Drafts and the Reply Pad need Full Access, and are put away while Privacy Lock is on. In other apps, a name, a day or a place that only Ambient heard is shown to you and never put in a reply."
                : "Pocket Drafts and the Reply Pad need Full Access, and are put away while Privacy Lock is on.")
        }
    }

    // MARK: - Sensors

    private var sensorSection: some View {
        Section {
            if needsConfirmation {
                VStack(alignment: .leading, spacing: 10) {
                    YapStudioLabel(
                        title: "Use Sensors?",
                        note: "Privacy Lock is off, so what you switch on here can listen and use the camera. Turn the lock on in Settings at any time to stop it."
                    )
                    Button("Use Sensors") { confirmLockIsOff() }
                        .buttonStyle(YapPrimaryButtonStyle())
                        .accessibilityIdentifier("silent_sensors_confirm")
                }
                .padding(.vertical, 4)
            }
            toggle(.murmur, "Murmur", "Hold the iPhone to your ear like a call and whisper. The words wait for Insert")
                .yapSettingRow("silent_murmur")
            toggle(.murmurInhale, "Inhale Whisper", "Whisper on the breath in, quieter still. Experimental")
                .yapSettingRow("silent_murmur_inhale")
            toggle(.lipTaps, "Lip Sync Taps", "In Lip-Reading, tap each word’s first letter to keep it on track")
                .yapSettingRow("silent_lip_taps")
            toggle(.glance, "Glance Repair", "In Lip-Reading, look at a wrong word and tap to change it")
                .yapSettingRow("silent_glance")
            toggle(.backbeat, "Backbeat", "Tap the back of the iPhone for Space")
                .yapSettingRow("silent_backbeat")
            YapStudioSlider(
                title: "Backbeat Sensitivity", value: "\(Int((config.backbeatSensitivity * 100).rounded()))%",
                position: session.binding(\.silent.backbeatSensitivity, isContinuous: true),
                range: YapSilentTypingConfig.sensitivityRange
            ) { session.flush() }
                .disabled(!config.isOn(.backbeat))
                .yapSettingRow("silent_backbeat_sensitivity")
            NavigationLink {
                YapBackbeatCalibrationView()
            } label: {
                YapStudioLabel(title: "Calibrate Backbeat", note: "10 taps to learn your grip")
            }
            .disabled(!config.isOn(.backbeat) || needsConfirmation)
            .yapSettingRow("silent_calibrate")
        } header: {
            Text("Sensors (Beta)")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Murmur and Backbeat need Full Access, and the microphone and motion sensor that only Yap has. In other apps they work while Voice Bridge or Ambient Listening is on.")
                if hasSensorOn, model.settings.privacyLockEnabled {
                    warning("None of these work while Privacy Lock is on.")
                }
                if needsConfirmation {
                    warning("None of these work until you tap Use Sensors at the top of this section.")
                }
                if config.isOn(.backbeat) {
                    warning("If Double Tap is set in iOS Settings → Accessibility → Touch → Back Tap, two quick taps do that as well as type a period. Turn it off there, or use Backbeat for single Spaces.")
                    Text("While the keyboard listens for Backbeat, Knock Twice to Mark is paused.")
                }
                if config.isOn(.lipTaps) || config.isOn(.glance) {
                    Text("Lip Sync Taps and Glance Repair are in Silent Lip-Read. Without a TrueDepth camera, tap a word there to change it.")
                }
            }
        }
    }

    private var hasSensorOn: Bool { [.murmur, .lipTaps, .glance, .backbeat].contains { config.isOn($0) } }

    /// The sensors go by a Privacy Lock that is saved as off. Where nothing is saved, on a new install or
    /// because it was lost, they stay off until the user has said so: a switch here never does.
    private func checkLock() {
        needsConfirmation = hasSensorOn && !model.settings.privacyLockEnabled && model.store.hasNeverSavedSettings
    }

    /// The user said that Privacy Lock is to be off.
    private func confirmLockIsOff() {
        if model.store.hasNeverSavedSettings, !model.settings.privacyLockEnabled { model.saveSettings() }
        checkLock()
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .accessibilityElement(children: .combine)
    }

    private func toggle(_ feature: YapSilentFeature, _ title: String, _ note: String) -> some View {
        Toggle(isOn: session.binding((\YapKeyboardCustomization.silent).appending(path: YapSilentTypingConfig.keyPath(of: feature)))) {
            YapStudioLabel(title: title, note: note)
        }
        .padding(.leading, feature.parent == nil ? 0 : 16)
        .disabled(feature.parent.map { !config.isOn($0) } ?? false)
    }

    // MARK: - Gestures

    private static let gestures: [(feature: YapSilentFeature, title: String, gesture: YapKeyboardGesture)] = [
        (.expand, "Expand Shorthand", .spaceUp), (.gist, "Gist", .returnSlideUp), (.burst, "Blind Burst", .twoFingerHold)
    ]
    /// Those that are on no key, and so on nobody else's.
    private static let motions: [(feature: YapSilentFeature, title: String, note: String)] = [
        (.murmur, "Murmur", "Raise to Your Ear"), (.backbeat, "Backbeat", "Tap on the Back")
    ]

    private var gestureSection: some View {
        Section {
            ForEach(Self.gestures, id: \.title) { row in
                YapStudioValueRow(title: row.title, note: note(for: row.feature, on: row.gesture), value: config.isOn(row.feature) ? "On" : "Off")
                    .accessibilityElement(children: .combine)
            }
            ForEach(Self.motions, id: \.title) { row in
                YapStudioValueRow(title: row.title, note: row.note, value: config.isOn(row.feature) ? "On" : "Off")
                    .accessibilityElement(children: .combine)
            }
            ForEach(conflicts, id: \.self) { conflict in
                Label(conflict, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("silent_gesture_conflict")
            }
            NavigationLink("Gesture Map") { YapStudioCommandBarView() }
                .accessibilityIdentifier("silent_gesture_map")
        } header: {
            Text("Gestures")
        } footer: {
            Text("A gesture you set yourself in the Gesture Map always comes first.")
        }
    }

    /// What is switched on and has lost its gesture to something else.
    private var conflicts: [String] {
        let map = session.customization.gestures
        return Self.gestures.compactMap { row in
            guard config.isOn(row.feature), !YapKeyboardGesture.allCases.contains(where: {
                YapGestureResolver.owner(of: $0, map: map, silent: config).silentFeature == row.feature
            }) else { return nil }
            return "\(row.gesture.studioTitle) does \(map[row.gesture].studioTitle), so nothing starts \(row.title). Change either in the Gesture Map."
        }
    }

    /// Where a feature is, or what the user has put there instead.
    private func note(for feature: YapSilentFeature, on gesture: YapKeyboardGesture) -> String {
        let map = session.customization.gestures
        if let own = YapKeyboardGesture.allCases.first(where: { map[$0].silentFeature == feature }) { return own.studioTitle }
        guard map[gesture] != .none else { return gesture.studioTitle }
        if feature == .gist, map[.returnHold] == .none {
            return "\(YapKeyboardGesture.returnHold.studioTitle), as \(gesture.studioTitle) is set to \(map[gesture].studioTitle)"
        }
        return "No gesture: \(gesture.studioTitle) is set to \(map[gesture].studioTitle)"
    }

    // MARK: - Reset

    private var resetSection: some View {
        Section {
            NavigationLink("Your Stubs") { YapStubListView() }
                .yapSettingRow("silent_your_stubs")
            NavigationLink("Pocket") { YapPocketDraftsView() }
                .yapSettingRow("silent_pocket_drafts")
            Button("Empty Pocket", role: .destructive) { isConfirmingEmpty = true }
                .disabled(pocket.count == 0)
                .yapSettingRow("silent_empty_pocket")
                .confirmationDialog("Empty Your Pocket?", isPresented: $isConfirmingEmpty, titleVisibility: .visible) {
                    Button("Empty Pocket", role: .destructive) { pocket.empty() }
                } message: {
                    Text("Every draft in it is deleted. This can’t be undone.")
                }
            Button("Reset Silent & Fast Typing", role: .destructive) { isConfirmingReset = true }
                .disabled(config == .default)
                .yapSettingRow("silent_reset")
                .confirmationDialog("Reset Silent & Fast Typing?", isPresented: $isConfirmingReset, titleVisibility: .visible) {
                    Button("Reset", role: .destructive) {
                        session.change { $0.silent = .default }
                        YapHaptics.success()
                    }
                } message: {
                    Text("Every switch on this page goes back to how it came. Your stubs, your Pocket, your Gesture Map and what Backbeat learned of your grip stay.")
                }
        } header: {
            Text("Reset")
        }
    }
}
