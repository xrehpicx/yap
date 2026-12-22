import Foundation

/// Yap's settings, listed once. The order here is the order of every subtitle.
public enum YapSettingsCatalog {
    public typealias State = YapSettingsState

    /// Every setting there is a place to save, shown or not.
    public static let registry = YapSettingsRegistry<State>(
        settings: lookAndFeel + sound + keyboard + keyboardFineTune + dictation
            + ambientAndMeetings + vibes + mac + privacyAndStorage,
        destinations: pages + destinations,
        sections: targets.compactMapValues(\.section)
    )

    /// What Settings shows: search, the "N changed" labels and the rows are read from this one.
    public static let shown = YapSettingsRegistry<State>(
        settings: registry.settings.filter { !notReadByTheKeyboard.contains($0.id) },
        destinations: registry.destinations,
        sections: targets.compactMapValues(\.section)
    )

    /// Saved, but the keyboard does not read them yet, so a control for one would do nothing.
    /// Take an ID out of here when the keyboard starts to read it, and give it a row and a target.
    public static let notReadByTheKeyboard: Set<String> = [
        "keyboard.feel", "keyboard.feel.haptic", "keyboard.feel.soundLevel", "keyboard.feel.keyPop",
        "keyboard.autocorrect", "keyboard.autocorrect.aggressiveness",
        "keyboard.glideSensitivity", "keyboard.trailWidth"
    ]

    // MARK: - Look & Feel, Sound

    private static let lookAndFeel: [AnyYapSetting<State>] = [
        YapSetting<State, YapHardwareDeckStyle>(
            id: "look.deck", title: "Hardware Deck",
            keywords: ["appearance", "style", "set", "skin", "monolith", "disc", "te", "composer", "alabaster"],
            page: .lookAndFeel,
            get: { $0.settings.hardwareDeckStyle },
            set: { $0.selectDeck($1) },
            summary: { $0.settings.hardwareDeckStyle.displayName }
        ).erased()
    ]

    private static let sound: [AnyYapSetting<State>] = [
        YapSetting(
            id: "sound.effects", title: "Play Sounds",
            keywords: ["sound effects", "audio", "mute", "silent", "noise"],
            page: .sound, keyPath: \State.settings.soundEffectsEnabled,
            summary: { $0.settings.soundEffectsEnabled ? nil : "Off" }
        ).erased(),
        // Its value is the choice: nil is Match Deck, which is what a reset goes back to.
        YapSetting<State, String?>(
            id: "sound.pack", title: "Sound Pack",
            keywords: ["tone", "chime", "match deck", "preview", "audition", "waveform"] + YapSoundPack.allCases.map(\.displayName),
            page: .sound,
            get: { $0.overrides.soundPackOverride },
            set: { $0.selectSoundPackID($1) },
            summary: { $0.settings.soundEffectsEnabled ? $0.settings.soundPack.displayName : nil }
        ).erased()
    ]

    // MARK: - Keyboard

    private static let keyboard: [AnyYapSetting<State>] = [
        YapSetting(
            id: "keyboard.mode", title: "Keyboard Mode",
            keywords: [
                "voice only", "native", "abc", "letters", "qwerty", "beta",
                "top bar", "dictation", "microphone", "push to talk", "hands-free"
            ],
            page: .keyboard, keyPath: \State.keyboard.defaultDeckMode
        ).erased(),
        YapSetting<State, String?>(
            id: "keyboard.theme", title: "Keyboard Theme",
            keywords: ["keycaps", "colors", "colours", "look", "match deck"]
                + YapKeyboardThemeID.allCases.map(\.displayName),
            page: .keyboard,
            get: { $0.overrides.keyboardThemeOverride },
            set: { $0.selectKeyboardThemeID($1) },
            summary: { $0.keyboard.themeID.displayName }
        ).erased(),
        // Its value is the preset chosen; the fine-tune values say for themselves when they moved.
        YapSetting<State, YapKeyboardFeelPreset?>(
            id: "keyboard.feel", title: "Keyboard Feel",
            keywords: ["vibration", "buzz", "taptic", "haptics", "haptic", "soft", "balanced", "crisp", "match deck"],
            page: .keyboard,
            get: { $0.chosenFeel },
            set: { $0.selectFeel($1) },
            summary: { $0.feelPreset.displayName }
        ).erased(),
        YapSetting(
            id: "keyboard.autocorrection", title: "Auto-Correction",
            keywords: ["autocorrect", "typo", "fix", "spelling"],
            page: .keyboard, keyPath: \State.keyboard.autoCorrection,
            summary: { $0.keyboard.autoCorrection ? nil : "Autocorrect Off" }
        ).erased(),
        YapSetting<State, YapAutocorrectPreset>(
            id: "keyboard.autocorrect", title: "Autocorrect",
            keywords: ["autocorrection", "typo", "gentle", "standard", "assertive", "aggressive"],
            page: .keyboard,
            get: { $0.chosenAutocorrect },
            set: { $0.selectAutocorrect($1) },
            summary: { $0.keyboard.autoCorrection ? "\($0.autocorrectPreset.displayName) Autocorrect" : nil }
        ).erased(),
        toggle("keyboard.autoListen", "Auto-Listen on Keyboard Open", ["microphone", "voice bridge", "start"],
               .keyboard, .primary, \.keyboard.autoListenOnKeyboardOpen),
        toggle("keyboard.blendDock", "Blend with Bottom Dock", ["background", "fade", "edge", "globe"],
               .keyboard, .primary, \.keyboard.blendWithBottomDock),
        YapSetting(
            id: "keyboard.trailColor", title: "Swipe Trail Color",
            keywords: ["glide", "slide to type", "colour", "ribbon"] + YapGlideTrailColor.presets.map(\.title),
            page: .keyboard, keyPath: \State.keyboard.glideTrailColor
        ).erased(),
        YapSetting(
            id: "keyboard.themeAppearance", title: "Theme Appearance", keywords: ["light", "dark", "auto"],
            page: .keyboard, keyPath: \State.keyboard.themeAppearance
        ).erased(),
        toggle("keyboard.predictiveBar", "Predictive Text Bar", ["suggestions", "quicktype"],
               .keyboard, .primary, \.keyboard.predictiveTextBar),
        toggle("keyboard.glideTyping", "Slide to Type", ["glide", "swipe", "gesture"],
               .keyboard, .primary, \.keyboard.glideTyping),
        toggle("keyboard.clicks", "Keyboard Clicks", ["sound", "key click", "noise"],
               .keyboard, .primary, \.keyboard.keyboardClicks),
        toggle("keyboard.haptics", "Haptic Feedback", ["vibration", "buzz", "haptics", "taptic"],
               .keyboard, .primary, \.keyboard.hapticFeedbackEnabled),
        toggle("keyboard.haptics.keys", "Key Press Haptics", ["vibration", "buzz"],
               .keyboard, .primary, \.keyboard.hapticKeyPress),
        toggle("keyboard.haptics.modifiers", "Modifier & Delete Haptics", ["vibration", "buzz"],
               .keyboard, .primary, \.keyboard.hapticModifiers),
        toggle("keyboard.haptics.trackpad", "Trackpad Haptics", ["vibration", "buzz"],
               .keyboard, .primary, \.keyboard.hapticTrackpad),
        toggle("keyboard.callouts", "Key Press Popup Callouts", ["magnified", "preview"],
               .keyboard, .primary, \.keyboard.keyPressCallouts),
        toggle("keyboard.trackpad", "Spacebar Cursor Trackpad", ["caret", "move cursor"],
               .keyboard, .primary, \.keyboard.spacebarTrackpad),
        toggle("keyboard.gestures", "Spacebar Slide & Swipe Delete", ["gboard", "gesture"],
               .keyboard, .primary, \.keyboard.gboardGestures)
    ]

    private static let keyboardFineTune: [AnyYapSetting<State>] = [
        feel("keyboard.feel.haptic", "Haptic Strength", ["vibration", "buzz", "tap"], \.hapticProfile),
        feel("keyboard.feel.soundLevel", "Key Sound Level", ["volume", "loudness", "click"], \.soundLevelTrim),
        feel("keyboard.feel.keyPop", "Key Pop Size", ["popup", "callout", "magnified", "scale"], \.keyPopScale),
        autocorrect("keyboard.autocorrect.aggressiveness", "Autocorrect Strength",
                    ["aggressive", "threshold", "typo"], \.aggressiveness),
        autocorrect("keyboard.autoCapitalization", "Auto-Capitalization",
                    ["autocaps", "capitals", "uppercase", "shift"], tier: .primary, \.autoCapitalization),
        autocorrect("keyboard.periodShortcut", "“.” Shortcut",
                    ["double space", "period", "full stop"], \.doubleSpacePeriod),
        autocorrect("keyboard.glideSensitivity", "Glide Sensitivity",
                    ["swipe", "slide to type", "gesture"], \.glideSensitivity),

        YapSetting(
            id: "keyboard.trailWidth", title: "Trail Width",
            keywords: ["glide", "swipe", "slide to type", "ribbon"],
            page: .keyboard, tier: .fineTune, keyPath: \State.glideTrailWidth
        ).erased(),
        fineTune("keyboard.checkSpelling", "Check Spelling", ["spellcheck", "misspelled"], \.checkSpelling),
        fineTune("keyboard.capsLock", "Enable Caps Lock", ["shift", "capitals", "uppercase"], \.enableCapsLock),
        fineTune("keyboard.smartPunctuation", "Smart Punctuation", ["curly quotes", "dash"], \.smartPunctuation),
        fineTune("keyboard.adaptiveHitboxes", "Adaptive Hitboxes", ["touch area", "targets"], \.adaptiveHitboxes),
        fineTune("keyboard.alternates", "Long-Press Accents & Alternates", ["diacritics", "hold"], \.longPressAlternates),
        fineTune("keyboard.slideChords", "One-Shot 123 & Shift Chords", ["numbers", "symbols"], \.slideChords),
        fineTune("keyboard.toolbarExtras", "Show Catch-Up & Snippets Bar", ["toolbar"], \.showToolbarExtras),
        fineTune("keyboard.autoReturn", "Auto-Return 123 to ABC", ["numbers", "letters"], \.autoReturnToLetters)
    ]

    // MARK: - Dictation

    private static let dictation: [AnyYapSetting<State>] = [
        toggle("dictation.autoPaste", "Auto-Paste to Paired Mac", ["insert", "computer"],
               .dictation, .primary, \.settings.autoPasteToMacEnabled),
        toggle("dictation.autoCopy", "Copy Dictations to Clipboard", ["auto-copy", "pasteboard"],
               .dictation, .primary, \.settings.autoCopyDictations) { $0.settings.autoCopyDictations ? "Auto-Copy" : nil },
        toggle("dictation.neural", "Neural Formatting & Repair", ["cleanup", "ai", "model"],
               .dictation, .primary, \.settings.neuralFormattingEnabled) {
            $0.settings.neuralFormattingEnabled ? "Neural Formatting" : "Basic Formatting"
        },
        toggle("dictation.polish", "AI Dictation Polish", ["rewrite", "apple intelligence", "cleanup"],
               .dictation, .primary, \.settings.smartRewriteEnabled) { $0.settings.smartRewriteEnabled ? "AI Polish" : nil },
        YapSetting(
            id: "dictation.keepWarm", title: "Stay Ready For",
            keywords: ["keep warm", "microphone", "voice bridge", "minutes", "timeout"],
            page: .dictation, keyPath: \State.settings.bridgeKeepWarmMinutes
        ).erased(),
        toggle("dictation.fillers", "Remove Filler Words", ["um", "uh", "cleanup"],
               .dictation, .fineTune, \.settings.formatting.removeFillerWords),
        toggle("dictation.restarts", "Clean Up Restarts", ["self repair", "corrections", "wait no"],
               .dictation, .fineTune, \.settings.formatting.cleanSelfRepairs),
        toggle("dictation.punctuation", "Dictation Punctuation", ["smart punctuation", "commas"],
               .dictation, .fineTune, \.settings.formatting.smartPunctuation),
        toggle("dictation.capitalization", "Dictation Capitalization", ["auto-capitalization", "autocaps", "uppercase"],
               .dictation, .fineTune, \.settings.formatting.autoCapitalize)
    ]

    // MARK: - Ambient & Meetings, Vibes

    private static let ambientAndMeetings: [AnyYapSetting<State>] = [
        YapSetting(
            id: "ambient.catchUp", title: "Default Catch-Up Window",
            keywords: ["recap", "summary", "minutes"],
            page: .ambientAndMeetings, keyPath: \State.settings.defaultCatchUpWindow,
            summary: { $0.settings.defaultCatchUpWindow.displayTitle }
        ).erased(),
        // The words themselves are the user's own, and no reset touches them.
        toggle("ambient.mentionAlerts", "Mention Alerts", ["notifications", "name", "watch words"],
               .ambientAndMeetings, .primary, \.settings.ambientAlerts.mentionAlertsEnabled) {
            let alerts = $0.settings.ambientAlerts
            return alerts.mentionAlertsEnabled || alerts.soundAlertsEnabled ? "Alerts On" : nil
        },
        toggle("ambient.soundAlerts", "Sound Alerts", ["notifications", "doorbell", "alarm", "baby"],
               .ambientAndMeetings, .primary, \.settings.ambientAlerts.soundAlertsEnabled),
        toggle("meetings.keepAudio", "Keep Meeting Audio", ["recording", "playback"],
               .ambientAndMeetings, .primary, \.settings.keepMeetingAudio, resetsWithSection: false) {
            $0.settings.keepMeetingAudio ? nil : "Transcripts Only"
        },
        YapSetting(
            id: "ambient.alertSounds", title: "Alert Sounds",
            keywords: ["doorbell", "alarm", "baby", "categories"],
            page: .ambientAndMeetings, keyPath: \State.settings.ambientAlerts.soundCategories
        ).erased(),
        toggle("ambient.autoStart", "Auto-Start on App Open", ["launch", "always on", "listening"],
               .ambientAndMeetings, .primary, \.settings.autoStartAmbientOnLaunch),
        toggle("ambient.autoResume", YapAmbientResumePolicy.settingTitle, ["interruption", "phone call", "listening"],
               .ambientAndMeetings, .fineTune, \.settings.autoResumeAmbientAfterInterruption),
        toggle("ambient.mirrorMac", "Mac Remote Live Activity Mirroring", ["dynamic island", "lock screen"],
               .ambientAndMeetings, .fineTune, \.settings.mirrorMacLiveActivity)
    ]

    private static let vibes: [AnyYapSetting<State>] = [
        toggle("vibes.moods", "Mood Analysis", ["emotion", "feeling"],
               .vibes, .primary, \.settings.moodAnalysisEnabled) {
            if $0.settings.moodAnalysisEnabled { return "Moods" }
            return $0.settings.soundTaggingEnabled ? nil : "Off"
        },
        toggle("vibes.sounds", "Sound Tagging", ["laughter", "applause"],
               .vibes, .primary, \.settings.soundTaggingEnabled) { $0.settings.soundTaggingEnabled ? "Sounds" : nil },
        toggle("vibes.photoCovers", "Real-Photo Day Covers", ["album art", "pictures"],
               .vibes, .primary, \.settings.useRealPhotoDayCovers) { $0.settings.useRealPhotoDayCovers ? "Photo Covers" : nil },
        toggle("vibes.ocr", "Automatic Text Recognition (OCR)", ["whiteboard", "slides", "read text"],
               .vibes, .primary, \.settings.visualCaptureAutoOCR),
        toggle("vibes.syncPhotos", "Sync Visual Captures to Paired Mac", ["photos", "upload"],
               .vibes, .primary, \.settings.syncVisualMediaToMac),
        toggle("vibes.saveToPhotos", "Save Snaps to Photos", ["camera roll", "library"],
               .vibes, .primary, \.settings.saveSnapsToPhotos)
    ]

    // MARK: - Mac, Privacy & Storage

    private static let mac: [AnyYapSetting<State>] = [
        toggle("mac.autoSync", "Sync Automatically", ["mac", "computer", "background"],
               .mac, .primary, \.settings.autoSyncEnabled) { $0.settings.autoSyncEnabled ? "Auto-Sync" : "Manual Sync" }
    ]

    private static let privacyAndStorage: [AnyYapSetting<State>] = [
        toggle("privacy.lock", "Privacy Lock", ["hide", "face id", "secure", "redact"],
               .privacyAndStorage, .primary, \.settings.privacyLockEnabled, resetsWithSection: false) {
            $0.settings.privacyLockEnabled ? "Lock On" : "Lock Off"
        },
        toggle("privacy.diagnostics", "Sync Diagnostic Logs to Mac", ["debug", "telemetry"],
               .privacyAndStorage, .primary, \.settings.syncDiagnosticLogsToMac)
    ]

    // MARK: - Destinations

    private static let pages: [YapSettingsDestination] = [
        .init(id: "page.keyboard", title: "Keyboard", page: .keyboard, isPage: true),
        .init(id: "page.dictation", title: "Dictation & Correction", page: .dictation, isPage: true),
        .init(id: "page.ambient", title: "Ambient & Meetings", keywords: ["listening"],
              page: .ambientAndMeetings, isPage: true),
        .init(id: "page.vibes", title: "Vibes & Visual Capture", keywords: ["camera", "photos"], page: .vibes, isPage: true),
        .init(id: "page.privacy", title: "Privacy & Data", keywords: ["security"], page: .privacyAndStorage, isPage: true)
    ]

    private static let destinations: [YapSettingsDestination] = [
        .init(id: "look.set", title: "Hardware Set",
              keywords: ["match deck", "companion", "curated", "switcher", "sound pack", "keyboard theme"],
              page: .lookAndFeel),
        .init(id: "keyboard.presets", title: "Keyboard Presets",
              keywords: ["preset", "custom"] + YapKeyboardPreset.allCases.map(\.displayName), page: .keyboard),
        .init(id: "keyboard.voiceBridge", title: "Voice Bridge",
              keywords: ["microphone", "dictation", "top bar", "background"], page: .keyboard),
        .init(id: "keyboard.resetSettings", title: "Reset Keyboard Settings", keywords: ["defaults", "restore"],
              page: .keyboard, isDestructive: true),
        .init(id: "keyboard.sandbox", title: "Try Keyboard Sandbox", keywords: ["test", "practice"], page: .keyboard),
        .init(id: "keyboard.resetDictionary", title: "Reset Keyboard Dictionary",
              keywords: ["forget", "learned words", "clear"], page: .keyboard, isDestructive: true),
        .init(id: "dictation.vocabulary", title: "Vocabulary", keywords: ["words", "names", "dictionary"], page: .dictation),
        .init(id: "dictation.learned", title: "Learned Corrections", keywords: ["fixes"], page: .dictation),
        .init(id: "dictation.snippets", title: "Snippets", keywords: ["text expansion", "phrases"], page: .dictation),
        .init(id: "mac.pairing", title: "Paired Computers & Sync", keywords: ["mac", "pair", "pin", "tailscale", "bonjour"], page: .mac),
        .init(id: "mac.unpair", title: "Unpair This Mac", keywords: ["remove", "forget", "disconnect"],
              page: .mac, isDestructive: true),
        .init(id: "mac.compute", title: "Compute & Streaming", keywords: ["mac", "offload", "remote", "fallback"], page: .mac),
        .init(id: "mac.compute.streaming", title: "Thin-Client Streaming Offload", keywords: ["compute", "live"], page: .mac),
        .init(id: "mac.compute.eagerLoad", title: "Skip Eager iPhone Model Load", keywords: ["compute", "memory"], page: .mac),
        .init(id: "storage.models", title: "On-Device Models & Storage",
              keywords: ["download", "parakeet", "tier", "disk space"], page: .privacyAndStorage),
        .init(id: "privacy.shareLog", title: "Share Diagnostic Log", keywords: ["debug", "support"], page: .privacyAndStorage),
        .init(id: "privacy.export", title: "Export History & Transcripts", keywords: ["backup", "markdown", "share"],
              page: .privacyAndStorage),
        .init(id: "privacy.clearHistory", title: "Clear Dictation History", keywords: ["delete", "erase"],
              page: .privacyAndStorage, isDestructive: true),
        .init(id: "privacy.clearTimeline", title: "Clear Ambient Timeline & Photos",
              keywords: ["delete", "erase", "audio", "recordings", "meetings"],
              page: .privacyAndStorage, isDestructive: true),
        .init(id: "shortcuts.guide", title: "Shortcuts, Controls & Widgets",
              keywords: ["action button", "control center", "siri", "lock screen"], page: .shortcutsAndWidgets),
        .init(id: "about.whatsNew", title: "What’s New", keywords: ["whats new", "changelog", "release notes", "version"], page: .about),
        .init(id: "about.setupGuide", title: "Run Setup Guide", keywords: ["onboarding", "walkthrough", "permissions"], page: .about)
    ]

    // MARK: - Making Them

    private static func toggle(
        _ id: String, _ title: String, _ keywords: [String],
        _ page: YapSettingsPage, _ tier: YapSettingTier,
        _ keyPath: WritableKeyPath<State, Bool>,
        resetsWithSection: Bool = true,
        summary: @escaping (State) -> String? = { _ in nil }
    ) -> AnyYapSetting<State> {
        YapSetting(
            id: id, title: title, keywords: keywords, page: page, tier: tier,
            resetsWithSection: resetsWithSection, keyPath: keyPath, summary: summary
        ).erased()
    }

    private static func fineTune<Value: Equatable>(
        _ id: String, _ title: String, _ keywords: [String],
        _ keyPath: WritableKeyPath<YapKeyboardPreferences, Value>
    ) -> AnyYapSetting<State> {
        let path = (\State.keyboard).appending(path: keyPath)
        return YapSetting(
            id: id, title: title, keywords: keywords, page: .keyboard, tier: .fineTune, keyPath: path
        ).erased()
    }

    /// A value the feel preset decides: unchanged at what the chosen preset says.
    private static func feel<Value: Equatable>(
        _ id: String, _ title: String, _ keywords: [String],
        _ keyPath: WritableKeyPath<YapKeyboardFeelTuning, Value>
    ) -> AnyYapSetting<State> {
        YapSetting<State, Value>(
            id: id, title: title, keywords: keywords, page: .keyboard, tier: .fineTune,
            get: { $0.feelTuning[keyPath: keyPath] },
            set: { $0.feelTuning[keyPath: keyPath] = $1 },
            baseline: { current, _ in current.chosenFeelTuning[keyPath: keyPath] }
        ).erased()
    }

    /// A value the autocorrect preset decides: unchanged at what the chosen preset says.
    private static func autocorrect<Value: Equatable>(
        _ id: String, _ title: String, _ keywords: [String], tier: YapSettingTier = .fineTune,
        _ keyPath: WritableKeyPath<YapAutocorrectTuning, Value>
    ) -> AnyYapSetting<State> {
        YapSetting<State, Value>(
            id: id, title: title, keywords: keywords, page: .keyboard, tier: tier,
            get: { $0.autocorrectTuning[keyPath: keyPath] },
            set: { $0.autocorrectTuning[keyPath: keyPath] = $1 },
            baseline: { current, _ in current.chosenAutocorrectTuning[keyPath: keyPath] }
        ).erased()
    }
}
