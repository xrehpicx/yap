import SwiftUI
import YapCore

/// Settings → Ambient & Meetings: the Catch-Up window and when Ambient Listening starts by
/// itself, Privacy Lock, alerts, whether a meeting's audio is kept, what a squeeze of an AirPods
/// stem does, and under Fine-Tune what happens after a call and what a paired Mac's session
/// shows here.
struct AmbientSettingsView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @ObservedObject private var translation = YapOfflineTranslationService.shared
    @ObservedObject private var trace = YapTraceService.shared
    @ObservedObject private var headMotion = YapHeadphoneMotionService.shared

    var body: some View {
        Form {
            captureSection
            subtitlesSection
            privacySection
            traceSection
            alertsSection
            meetingAudioSection
            airPodsSection
            fineTuneSection
        }
        .yapSettingsPage()
        .navigationTitle("Ambient & Meetings")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Capture & Catch-Up

    private var captureSection: some View {
        Section {
            Picker("Default Catch-Up Window", selection: Binding(
                get: { model.settings.defaultCatchUpWindow },
                set: { model.setDefaultCatchUpWindow($0) }
            )) {
                ForEach(YapCatchUpWindow.allCases) { window in
                    Text(window.displayTitle).tag(window)
                }
            }
            .yapSettingRow("ambient_settings_catchup_window")

            Toggle(isOn: model.settingBinding(\.useAppleIntelligence)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use Apple Intelligence")
                    Text(YapCatchUpAppleEngine.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .yapSettingRow("ambient_settings_apple_intelligence")

            Toggle("Auto-Start on App Open", isOn: model.settingBinding(\.autoStartAmbientOnLaunch))
                .yapSettingRow("ambient_settings_auto_start")

            Toggle("Flip to Pause Ambient", isOn: model.settingBinding(\.flipToPauseAmbient))
                .yapSettingRow("ambient_settings_flip_to_pause")
        } header: {
            Text("Capture & Catch-Up")
        } footer: {
            Text("Quick Catch-Up sums up the last 5, 10 or 15 minutes, here, in Yap Keyboard and in the Live Activity. With Apple Intelligence it is written on this iPhone, and nothing leaves it; without, it quotes what was said. Ambient Listening waits while you dictate and carries on when you are done. Flip to Pause pauses it while your iPhone lies face down, and never pauses a meeting. With Privacy Lock on, it stays paused until you turn the lock off.")
        }
    }

    // MARK: - Subtitles

    private var subtitlesSection: some View {
        Section {
            Toggle("Offline Subtitles", isOn: $translation.subtitles.isEnabled)
                .disabled(!YapAppleOfflineTranslator.isSupported)
                .yapSettingRow("ambient_settings_subtitles")
            YapSubtitleRows()
        } header: {
            Text("Subtitles")
        } footer: {
            Text(YapAppleOfflineTranslator.isSupported
                ? "Shows a translation under what was said in another language, in Ambient and in meetings. It’s made on this iPhone with language packs you have installed, is never saved, and is gone when Privacy Lock is on."
                : "Translating on this iPhone needs iOS 18 or later.")
        }
    }

    // MARK: - Privacy

    private var privacySection: some View {
        Section {
            // The same switch as in Privacy & Data. It goes through the model, which stops
            // a summary being read aloud and redraws Live Activities the moment it is on.
            Toggle("Privacy Lock", isOn: Binding(
                get: { model.settings.privacyLockEnabled },
                set: { model.setPrivacyLockEnabled($0) }
            ))
            .accessibilityIdentifier("ambient_settings_privacy_lock")

            NavigationLink(value: YapSettingsRoute.privacy) {
                YapRowLabel("Privacy & Data", systemImage: "lock.shield")
            }
            .accessibilityIdentifier("ambient_settings_privacy_link")
        } header: {
            Text("Privacy")
        } footer: {
            Text(YapPrivacyLock.explanation)
        }
    }

    // MARK: - Trace

    private var traceSection: some View {
        Section {
            NavigationLink {
                TraceSettingsView()
            } label: {
                LabeledContent {
                    Text(trace.settings.isOn ? "On" : "Off")
                } label: {
                    YapRowLabel("Trace", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
            }
            .yapSettingRow("ambient_settings_trace")
        } header: {
            Text("Ambient Trace")
        } footer: {
            Text("Where you were and what you were working on around a moment. A trace, not a recording.")
        }
    }

    // MARK: - Alerts & Mentions

    private var alertsSection: some View {
        Section {
            NavigationLink {
                AmbientAlertsView()
            } label: {
                LabeledContent {
                    Text(alertsSummary)
                } label: {
                    YapRowLabel("Sound & Mention Notifications", systemImage: "bell.badge")
                }
            }
            .accessibilityIdentifier("settings_ambient_alerts")
        } header: {
            Text("Alerts & Mentions")
        } footer: {
            Text("A notification when your name or a sound like the doorbell is heard while Yap is listening.")
        }
    }

    private var alertsSummary: String {
        let alerts = model.settings.ambientAlerts
        switch (alerts.mentionAlertsEnabled, alerts.soundAlertsEnabled) {
        case (true, true): return "On"
        case (true, false): return "Mentions"
        case (false, true): return "Sounds"
        case (false, false): return "Off"
        }
    }

    // MARK: - Meeting Audio

    /// Whether a meeting's audio is kept, so its page can play it back. A section of its
    /// own, so the line under the switch is about this switch alone.
    private var meetingAudioSection: some View {
        Section {
            Toggle("Keep Meeting Audio", isOn: model.settingBinding(\.keepMeetingAudio))
                .yapSettingRow("ambient_settings_keep_meeting_audio")
        } header: {
            Text("Meeting Playback")
        } footer: {
            Text("Lets a meeting be played back from its page. Audio stays on this iPhone, out of sync and backups, and is deleted with its meeting. Off, new meetings keep only their transcript.")
                .accessibilityIdentifier("ambient_settings_keep_meeting_audio_footer")
        }
    }

    // MARK: - AirPods

    /// Off, Yap does not listen for a squeeze at all. What one does is only asked once it is on.
    private var airPodsSection: some View {
        let pinch = model.settings.airPodsStemPinch
        return Section {
            Toggle(YapAirPodsStemPinchConfig.title, isOn: model.settingBinding(\.airPodsStemPinchEnabled))
                .yapSettingRow("ambient_settings_stem_pinch")
            if pinch.isEnabled {
                Picker("Squeeze To", selection: Binding(
                    get: { model.settings.airPodsStemPinchMode },
                    set: { mode in
                        guard model.settings.airPodsStemPinchMode != mode else { return }
                        model.settings.airPodsStemPinchMode = mode
                        model.saveSettings()
                    }
                )) {
                    ForEach(YapAirPodsStemPinchMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .yapSettingRow("ambient_settings_stem_pinch_mode")
            }
            Toggle(YapNodToKeep.title, isOn: model.settingBinding(\.nodToKeepEnabled))
                .yapSettingRow("ambient_settings_nod_to_keep")
                // iOS asks for head motion now, and not in the middle of a meeting.
                .onChange(of: model.settings.nodToKeepEnabled) { _, isOn in
                    if isOn { headMotion.askForPermission() }
                }
        } header: {
            Text("AirPods")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(YapAirPodsStemPinchConfig.explanation)
                if pinch.isEnabled { Text(pinch.mode.explanation) }
                Text(YapNodToKeep.explanation)
                if model.settings.nodToKeepEnabled, headMotion.isDenied {
                    Text("Head motion is off for Yap. Turn on Motion & Fitness for Yap in the iPhone’s Settings.")
                        .foregroundStyle(YapTheme.danger)
                }
            }
            .accessibilityIdentifier("ambient_settings_stem_pinch_footer")
        }
        .animation(.snappy(duration: 0.22), value: pinch.isEnabled)
        .onAppear { headMotion.refreshPermission() }
    }

    // MARK: - Fine-Tune

    /// Calls are about other interruptions by iOS too. Dictating is not one: Ambient Listening
    /// always carries on after a dictation, whichever way that switch is set.
    private var fineTuneSection: some View {
        YapFineTuneSection(page: .ambientAndMeetings) {
            Toggle(
                YapAmbientResumePolicy.settingTitle,
                isOn: model.settingBinding(\.autoResumeAmbientAfterInterruption)
            )
            .yapSettingRow("ambient_settings_auto_resume")
            Toggle("Mac Remote Live Activity Mirroring", isOn: model.settingBinding(\.mirrorMacLiveActivity))
                .yapSettingRow("ambient_settings_mac_mirror")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(YapAmbientResumePolicy.settingExplanation)
                    .accessibilityIdentifier("ambient_settings_auto_resume_footer")
                Text(sync.isPaired
                    ? "Mirroring shows a Live Activity on your Lock Screen and in the Dynamic Island while a paired Mac is listening or recording a meeting."
                    : "With a paired Mac, mirroring shows a Live Activity on your Lock Screen and in the Dynamic Island while that Mac is listening or recording a meeting.")
            }
        }
    }
}
