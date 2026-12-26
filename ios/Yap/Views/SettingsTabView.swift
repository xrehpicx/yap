import SwiftUI
import YapChangelog
import YapCore

/// The Settings tab: how Yap looks and sounds, and then a list of pages, one for each part of
/// Yap. Each row says in a word or two how its page is set.
///
///   Appearance              Hardware Deck Style: Monolith Disc · TE Composer · Alabaster
///   Camera                  Camera Theme
///   Sound Effects           On or off · Sound Pack
///   Features                Ambient & Meetings · Dictation & Correction · Keyboard · Vibes & Visual Capture
///   Connected & Compute     Paired Computers & Sync · Compute & Streaming · On-Device Models & Storage
///   People                  My Yapper ID
///   System & Privacy        Shortcuts, Controls & Widgets · Privacy & Data
///   About & Setup           What's New · Run Setup Guide, and the version
///
/// The bar at the top searches every setting (`YapSettingsCatalog.shown`): a switch can be
/// flipped in the results, and anything else opens its page at the row.
///
/// The pages are routes (`YapSettingsRoute`) on the model's `settingsPath`, so a link or a
/// button elsewhere can open one (`YapAppModel.openSettings`).
struct SettingsTabView: View {
    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager
    @YapSettingsMotionReader private var motion

    @State private var isShowingSetupGuide = false
    /// Compute, opened from the Compute & Sync widget.
    @State private var isShowingCompute = false
    @State private var searchText = ""
    @State private var isSearching = false
    /// A page search opened that has no route of its own.
    @State private var openedScreen: YapSettingsScreen?
    /// The row search led to, lit for a moment.
    @State private var focusedRow: String?

    private var isShowingResults: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack(path: $model.settingsPath) {
            List {
                if isShowingResults {
                    resultsSection
                } else {
                    appearanceSection
                    cameraSection
                    soundSection
                    featuresSection
                    peopleSection
                    connectedSection
                    systemSection
                    aboutSection
                }
            }
            .listStyle(.insetGrouped)
            .yapSettingsPage()
            .searchable(
                text: $searchText, isPresented: $isSearching,
                placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Settings"
            )
            .autocorrectionDisabled()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(for: YapSettingsRoute.self) { route in
                destination(route)
            }
            .navigationDestination(isPresented: $isShowingCompute) {
                ComputeSettingsView()
            }
            .navigationDestination(item: $openedScreen) { screen in
                destination(screen)
            }
            .onAppear {
                model.refreshKeyboardSetup()
            }
        }
        .environment(\.yapFocusedSettingRow, focusedRow)
        .task(id: focusedRow) {
            guard focusedRow != nil else { return }
            try? await YapSettingsLanding.endHighlight(motion: motion, sleep: { try await Task.sleep(for: $0) }) { curve in
                withSettingsCurve(curve) { focusedRow = nil }
            }
        }
        // `yap://compute`. Asked for again when this tab is first drawn: a link that
        // launched Yap got here before the tab did.
        .onChange(of: model.widgetDestination, initial: true) { _, destination in
            guard destination == .compute else { return }
            model.widgetDestination = nil
            openedScreen = nil
            isShowingCompute = true
        }
        // A link to another page of Settings (`yap://settings/keyboard`) is not left
        // behind the Compute page a widget opened.
        .onChange(of: model.settingsPath) { _, path in
            if !path.isEmpty {
                isShowingCompute = false
                openedScreen = nil
            }
        }
        .fullScreenCover(isPresented: $isShowingSetupGuide) {
            OnboardingFlowView(isRerun: true)
                .environmentObject(model)
                .environmentObject(sync)
        }
    }

    @ViewBuilder
    private func destination(_ route: YapSettingsRoute) -> some View {
        switch route {
        case .ambient:
            AmbientSettingsView()
        case .dictation:
            DictationSettingsView()
        case .keyboard:
            KeyboardSettingsView()
        case .keyboardSandbox:
            KeyboardSandboxView()
        case .keyboardThemes:
            KeyboardThemePickerView()
        case .keyboardStickers:
            YapIOSStickerImportView()
        case .silentTyping:
            YapSilentTypingSettingsView()
        case .vibes:
            VibesSettingsView()
        case .macSync:
            MacSyncView()
        case .compute:
            ComputeSettingsView()
        case .models:
            ModelStorageSettingsView(storage: model.modelStorage)
        case .shortcuts:
            ShortcutsWidgetsGuideView()
        case .privacy:
            PrivacySettingsView()
        case .privacyLock:
            YapPrivacyLockDetailView()
        case .sounds:
            SoundPackSettingsView()
        case .camera:
            YapCameraThemeSettingsView()
        case .yapperID:
            YapYapperIDView(yapper: model.yapper, autoSync: model.yapperSync)
        }
    }

    /// The pages that are only ever pushed from another page, or by search.
    @ViewBuilder
    private func destination(_ screen: YapSettingsScreen) -> some View {
        switch screen {
        case .alerts:
            AmbientAlertsView()
        case .vocabulary:
            VocabularySettingsView()
        case .learnedCorrections:
            LearnedCorrectionsView()
        case .snippets:
            SnippetsSettingsView()
        case .keyboardHaptics:
            KeyboardHapticsCustomizerView()
        case .keyboardStudio:
            YapKeyboardStudioView()
        case .studioKeycaps:
            YapStudioCraftView()
        case .studioCanvas:
            YapStudioCanvasView()
        case .studioErgonomics:
            YapStudioErgonomicsView()
        case .studioCommandBar:
            YapStudioCommandBarView()
        case .studioVoice:
            YapStudioVoiceView()
        case .whatsNew:
            YapChangelogView(
                runningVersion: YapChangelogView.bundleVersion, runningBuild: YapChangelogView.bundleBuild,
                tracker: YapChangelogTracker()
            )
        default:
            EmptyView()
        }
    }

    // MARK: - Search

    @ViewBuilder
    private var resultsSection: some View {
        let matches = YapSettingsCatalog.shown.search(query: searchText)
        if matches.isEmpty {
            ContentUnavailableView.search(text: searchText)
                .listRowBackground(Color.clear)
        } else {
            Section {
                ForEach(matches) { match in
                    YapSettingsSearchRow(match: match) {
                        open(match)
                    }
                }
            }
        }
    }

    /// Opens the page a result is on, at its row. The results stay for the way back, unless
    /// the row is on this page, which they cover.
    private func open(_ match: YapSettingsMatch) {
        guard let target = YapSettingsCatalog.target(for: match.id) else { return }
        // The three finer haptic switches are only there while haptics are on.
        let isHidden = match.id.hasPrefix("keyboard.haptics.") && !model.keyboardPreferences.hapticFeedbackEnabled
        focusedRow = isHidden ? YapSettingsCatalog.target(for: "keyboard.haptics")?.row : target.row
        if let route = YapSettingsRoute(rawValue: target.screen.rawValue) {
            model.openSettings(route)
        } else if target.screen == .hub {
            searchText = ""
            isSearching = false
        } else if target.screen == .setupGuide {
            isShowingSetupGuide = true
        } else {
            openedScreen = target.screen
        }
    }

    // MARK: - Appearance

    /// Which hardware the camera, the Ambient tab, a live meeting and a saved conversation
    /// are drawn as. Chosen here, on three cards, and they follow at once, with the sounds
    /// and the keyboard theme that go with the deck.
    private var appearanceSection: some View {
        Section {
            YapDeckStylePicker()
                .yapSettingRow("settings_deck_style_picker")
            YapHardwareSetRow()
                .yapSettingRow("settings_hardware_set")
        } header: {
            Text("Appearance")
        } footer: {
            Text("Applies to Camera, Ambient, and Meetings. Each deck brings its own sounds and keyboard theme, except one you chose yourself.")
                .accessibilityIdentifier("settings_deck_style_footer")
        }
    }

    // MARK: - Camera

    /// What the camera's own controls are drawn as. Classic goes with the deck above.
    private var cameraSection: some View {
        Section {
            YapSettingsLink(
                .camera, "Camera Theme",
                systemImage: "camera",
                value: model.settings.cameraTheme.displayName,
                identifier: "settings_camera_theme"
            )
        } header: {
            Text("Camera")
        } footer: {
            Text("Classic matches your hardware deck. The other themes stay the same with any deck.")
        }
    }

    // MARK: - Sound Effects

    /// The switch, and the pack studio: always accessible so users can audition all packs
    /// and toggle live recording sounds from either screen.
    private var soundSection: some View {
        Section("Sound Effects") {
            Toggle(isOn: model.settingBinding(\.soundEffectsEnabled)) {
                Label {
                    Text("Play Sounds")
                } icon: {
                    YapSettingsBadge(systemImage: "speaker.wave.2")
                }
            }
            .yapSettingRow("settings_sound_effects")
            YapSettingsLink(
                .sounds, "Sound Pack",
                systemImage: "waveform.path",
                value: model.settings.soundEffectsEnabled
                    ? model.settings.soundPack.displayName
                    : "\(model.settings.soundPack.displayName) · Off",
                identifier: "settings_sound_pack"
            )
        }
    }

    // MARK: - Features

    private var featuresSection: some View {
        Section {
            YapSettingsLink(
                .ambient, "Ambient & Meetings",
                systemImage: "waveform",
                value: ambientSummary,
                identifier: "settings_ambient"
            )
            YapSettingsLink(
                .dictation, "Dictation & Correction",
                systemImage: "mic.fill",
                value: dictationSummary,
                identifier: "settings_dictation"
            )
            YapSettingsLink(
                .keyboard, "Keyboard",
                systemImage: "keyboard",
                value: keyboardSummary,
                identifier: "settings_keyboard"
            )
            YapSettingsLink(
                .vibes, "Vibes & Visual Capture",
                systemImage: "sparkles",
                value: vibesSummary,
                identifier: "settings_vibes"
            )
        } header: {
            Text("Features")
        }
    }

    /// "10 min · Alerts On".
    private var ambientSummary: String {
        let window = model.settings.defaultCatchUpWindow.displayTitle
        return model.settings.ambientAlerts.needsNotifications ? "\(window) · Alerts On" : window
    }

    /// "Auto-Paste", "Auto-Copy", or how much cleanup is on.
    private var dictationSummary: String {
        if model.pastesToMac { return "Auto-Paste" }
        if model.settings.autoCopyDictations { return "Auto-Copy" }
        return model.settings.neuralFormattingEnabled ? "Neural Formatting" : "Standard"
    }

    private var keyboardSummary: String {
        switch model.keyboardSetup {
        case .notAdded, .needsFullAccess:
            return "Needs Setup"
        case .ready:
            return model.isVoiceBridgeWarm ? "Ready · Bridge On" : "Ready"
        }
    }

    /// "Moods · Sounds", "Moods", "Sounds" or "Off".
    private var vibesSummary: String {
        var parts: [String] = []
        if model.settings.moodAnalysisEnabled { parts.append("Moods") }
        if model.settings.soundTaggingEnabled { parts.append("Sounds") }
        return parts.isEmpty ? "Off" : parts.joined(separator: " · ")
    }

    // MARK: - People

    private var peopleSection: some View {
        Section {
            // Not whether there is one, and not who: this row is there with Privacy Lock on too.
            YapSettingsLink(
                .yapperID, "My Yapper ID",
                systemImage: "person.text.rectangle",
                value: model.settings.privacyLockEnabled ? "Locked" : "",
                identifier: "settings_yapper_id"
            )
        } header: {
            Text("People")
        }
    }

    // MARK: - Connected & Compute

    private var connectedSection: some View {
        Section {
            YapSettingsLink(
                route: .macSync,
                title: "Paired Computers & Sync",
                systemImage: "macbook.and.iphone",
                identifier: "settings_mac_sync"
            ) {
                // Re-read every 30 s so "Synced 2m ago" keeps moving.
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(syncSummary(now: context.date))
                }
            }

            // Where a dictation is turned into text: a paired Mac, or this iPhone.
            YapSettingsLink(
                .compute, "Compute & Streaming",
                systemImage: "bolt.fill",
                value: sync.computeBadge,
                identifier: "settings_compute"
            )

            YapSettingsLink(
                route: .models,
                title: "On-Device Models & Storage",
                systemImage: "cpu",
                identifier: "settings_speech_models"
            ) {
                ModelStorageSummaryText(storage: model.modelStorage)
            }
        } header: {
            Text("Connected & Compute")
        }
    }

    private func syncSummary(now: Date) -> String {
        guard sync.isPaired else { return "Off" }
        switch sync.activity {
        case .syncing:
            return "Syncing…"
        case .failed:
            return "Not reachable"
        case .updateRequired(let requirement):
            return requirement.title
        case .idle:
            return YapSyncStatusFormatter.syncedLabel(lastSyncedAt: sync.state.lastSyncedAt, now: now)
        }
    }

    // MARK: - System & Privacy

    private var systemSection: some View {
        Section {
            YapSettingsLink(
                .shortcuts, "Shortcuts, Controls & Widgets",
                systemImage: "button.horizontal.top.press",
                value: "\(ShortcutsWidgetsGuideView.controls.count) Controls",
                identifier: "settings_shortcuts_widgets"
            )
            YapSettingsLink(
                .privacy, "Privacy & Data",
                systemImage: "lock.shield",
                value: model.settings.privacyLockEnabled ? "Lock On" : "On-Device",
                identifier: "settings_privacy"
            )
        } header: {
            Text("System & Privacy")
        }
    }

    // MARK: - About & Setup

    private var aboutSection: some View {
        Section {
            // Every build and what it brought. A dot on the row's badge until this build's
            // page has been opened.
            YapChangelogSettingsLink()

            Button {
                isShowingSetupGuide = true
            } label: {
                YapSettingsRowLabel("Run Setup Guide", systemImage: "checklist")
            }
            .accessibilityIdentifier("settings_run_setup_guide")
        } header: {
            Text("About & Setup")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("The setup guide walks through permissions, pairing a Mac, and the fastest ways to dictate.")
                Text("\(YapAppVersion.display) · \(model.store.isUsingAppGroupContainer ? "Shared with Yap Keyboard" : "This app only")")
                    .monospacedDigit()
                    .accessibilityIdentifier("settings_version_footer")
            }
        }
    }
}

/// One result: what it is, where it is, and its switch when that is all there is to it.
private struct YapSettingsSearchRow: View {
    let match: YapSettingsMatch
    let open: () -> Void

    @EnvironmentObject private var model: YapAppModel
    @EnvironmentObject private var sync: YapSyncManager

    var body: some View {
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 12) {
                    YapSettingsBadge(systemImage: match.page.symbolName)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(match.title)
                            .foregroundStyle(YapTheme.textPrimary)
                        Text(match.location)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if flip == nil {
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings_result_\(match.id)")

            if let flip {
                Toggle(match.title, isOn: flip)
                    .labelsHidden()
                    .accessibilityIdentifier("settings_result_switch_\(match.id)")
            }
        }
    }

    /// `nil` when the setting is not a switch, or its switch would do nothing just now: the page
    /// says why.
    private var flip: Binding<Bool>? {
        guard let setting = YapSettingsCatalog.shown.setting(id: match.id), setting.isSwitch else { return nil }
        if match.id == "dictation.autoPaste", !sync.isPaired { return nil }
        if match.id.hasPrefix("keyboard.haptics."), !model.keyboardPreferences.hapticFeedbackEnabled { return nil }
        return Binding(
            get: { setting.isOn(in: model.settingsState) ?? false },
            set: { isOn in model.changeSettings { setting.setOn(isOn, in: &$0) } }
        )
    }
}

private extension YapSettingsPage {
    /// The symbol its row has in Settings.
    var symbolName: String {
        switch self {
        case .lookAndFeel: return "paintbrush"
        case .sound: return "speaker.wave.2"
        case .keyboard: return "keyboard"
        case .dictation: return "mic.fill"
        case .ambientAndMeetings: return "waveform"
        case .vibes: return "sparkles"
        case .mac: return "macbook.and.iphone"
        case .privacyAndStorage: return "lock.shield"
        case .shortcutsAndWidgets: return "button.horizontal.top.press"
        case .about: return "info.circle"
        }
    }
}
