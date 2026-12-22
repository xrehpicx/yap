import Foundation

// Where each row of the catalog is in the app, so that search opens the right page and lands on
// the right row. The names are the app's own: a page's is its `YapSettingsRoute`, and a row's is
// its accessibility identifier.

/// A page of Settings on the iPhone.
public enum YapSettingsScreen: String, CaseIterable, Sendable {
    /// The first page, where search itself is.
    case hub

    // The pages with a route. The names are the routes' own, as in `yap://settings/<name>`.
    case sounds
    case keyboard
    case keyboardSandbox = "keyboard-sandbox"
    case keyboardThemes = "keyboard-themes"
    case dictation
    case ambient
    case vibes
    case macSync = "mac-sync"
    case compute
    case models
    case shortcuts
    case privacy

    // The pages without one.
    case alerts
    case vocabulary
    case learnedCorrections
    case snippets
    case whatsNew
    case setupGuide

    public var hasRoute: Bool {
        switch self {
        case .hub, .alerts, .vocabulary, .learnedCorrections, .snippets, .whatsNew, .setupGuide: return false
        default: return true
        }
    }
}

public struct YapSettingsTarget: Equatable, Sendable {
    public let screen: YapSettingsScreen
    /// The row to scroll to and pulse. `nil` opens the page at its top.
    public let row: String?
    /// The heading the row is under.
    public let section: String?

    init(_ screen: YapSettingsScreen, _ row: String? = nil, section: String? = nil) {
        self.screen = screen
        self.row = row
        self.section = section
    }
}

public extension YapSettingsCatalog {
    /// Where a row of search leads. Everything in `shown` has one.
    static func target(for id: String) -> YapSettingsTarget? { targets[id] }

    /// The page whose Fine-Tune holds this row, or `nil` when the row is on a page itself.
    static func fineTunePage(ofRow row: String) -> YapSettingsPage? {
        shown.settings.first { $0.tier == .fineTune && target(for: $0.id)?.row == row }?.page
    }

    internal static let targets: [String: YapSettingsTarget] = {
        let appearance = "Appearance", typing = "Typing & Autocorrect", touch = "Touch, Sound & Feedback"
        let layout = "Voice & Layout", delivery = "Output & Delivery", cleanup = "Formatting & Repair"
        let covers = "Day Covers & Visual Capture", audio = "Audio Intelligence"
        func key(_ name: String, _ section: String?) -> YapSettingsTarget {
            YapSettingsTarget(.keyboard, "keyboard_pref_\(name)", section: section)
        }
        return [
            "page.keyboard": .init(.keyboard),
            "page.dictation": .init(.dictation),
            "page.ambient": .init(.ambient),
            "page.vibes": .init(.vibes),
            "page.privacy": .init(.privacy),

            "look.deck": .init(.hub, "settings_deck_style_picker", section: appearance),
            "look.set": .init(.hub, "settings_hardware_set", section: appearance),
            "sound.effects": .init(.hub, "settings_sound_effects", section: "Sound Effects"),
            "sound.pack": .init(.sounds),

            "keyboard.sandbox": .init(.keyboardSandbox),
            "keyboard.mode": key("default_mode", nil),
            "keyboard.theme": .init(.keyboardThemes),
            "keyboard.themeAppearance": .init(.keyboardThemes),
            "keyboard.trailColor": key("trail_color", "Theme"),
            "keyboard.blendDock": key("blend_dock", "Theme"),
            "keyboard.presets": key("presets", nil),
            "keyboard.autocorrection": key("auto_correction", typing),
            "keyboard.autoCapitalization": key("auto_capitalization", typing),
            "keyboard.predictiveBar": key("predictive_bar", typing),
            "keyboard.glideTyping": key("glide_typing", typing),
            "keyboard.checkSpelling": key("check_spelling", typing),
            "keyboard.capsLock": key("caps_lock", typing),
            "keyboard.smartPunctuation": key("smart_punctuation", typing),
            "keyboard.periodShortcut": key("period_shortcut", typing),
            "keyboard.adaptiveHitboxes": key("adaptive_hitboxes", typing),
            "keyboard.clicks": key("clicks", touch),
            "keyboard.haptics": key("haptics", touch),
            "keyboard.haptics.keys": key("haptic_keys", touch),
            "keyboard.haptics.modifiers": key("haptic_modifiers", touch),
            "keyboard.haptics.trackpad": key("haptic_trackpad", touch),
            "keyboard.callouts": key("callouts", touch),
            "keyboard.trackpad": key("trackpad", touch),
            "keyboard.gestures": key("gboard_gestures", touch),
            "keyboard.alternates": key("alternates", touch),
            "keyboard.slideChords": key("slide_chords", touch),
            "keyboard.voiceBridge": .init(.keyboard, "voice_bridge_toggle", section: layout),
            "keyboard.autoListen": key("auto_listen", layout),
            "keyboard.toolbarExtras": key("toolbar_extras", layout),
            "keyboard.autoReturn": key("auto_return", layout),
            "keyboard.resetDictionary": .init(.keyboard, "keyboard_reset_dictionary", section: "Reset"),
            "keyboard.resetSettings": .init(.keyboard, "keyboard_reset_settings", section: "Reset"),

            "dictation.autoCopy": .init(.dictation, "settings_auto_copy", section: delivery),
            "dictation.autoPaste": .init(.dictation, "settings_auto_paste", section: delivery),
            "dictation.keepWarm": .init(.dictation, "settings_keep_warm", section: delivery),
            "dictation.neural": .init(.dictation, "settings_neural_formatting", section: cleanup),
            "dictation.polish": .init(.dictation, "settings_ai_polish", section: cleanup),
            "dictation.fillers": .init(.dictation, "settings_stage_fillers", section: cleanup),
            "dictation.restarts": .init(.dictation, "settings_stage_restarts", section: cleanup),
            "dictation.punctuation": .init(.dictation, "settings_stage_punctuation", section: cleanup),
            "dictation.capitalization": .init(.dictation, "settings_stage_capitalization", section: cleanup),
            "dictation.vocabulary": .init(.vocabulary, section: "Personalization"),
            "dictation.learned": .init(.learnedCorrections, section: "Personalization"),
            "dictation.snippets": .init(.snippets, section: "Personalization"),

            "ambient.catchUp": .init(.ambient, "ambient_settings_catchup_window", section: "Capture & Catch-Up"),
            "ambient.autoStart": .init(.ambient, "ambient_settings_auto_start", section: "Capture & Catch-Up"),
            "ambient.mentionAlerts": .init(.alerts, "alerts_mention_toggle", section: "Alerts & Mentions"),
            "ambient.soundAlerts": .init(.alerts, "alerts_sound_toggle", section: "Alerts & Mentions"),
            // Its rows are only there while Sound Alerts is on, and right under that switch.
            "ambient.alertSounds": .init(.alerts, "alerts_sound_toggle", section: "Alerts & Mentions"),
            "meetings.keepAudio": .init(.ambient, "ambient_settings_keep_meeting_audio", section: "Meeting Playback"),
            "ambient.autoResume": .init(.ambient, "ambient_settings_auto_resume", section: "Calls & Interruptions"),
            "ambient.mirrorMac": .init(.ambient, "ambient_settings_mac_mirror", section: "Paired Mac Continuity"),

            "vibes.photoCovers": .init(.vibes, "vibes_settings_photo_covers", section: covers),
            "vibes.ocr": .init(.vibes, "vibes_settings_auto_ocr", section: covers),
            "vibes.syncPhotos": .init(.vibes, "vibes_settings_sync_media", section: covers),
            "vibes.saveToPhotos": .init(.vibes, "vibes_settings_save_to_photos", section: covers),
            "vibes.sounds": .init(.vibes, "vibes_settings_sound_tagging", section: audio),
            "vibes.moods": .init(.vibes, "vibes_settings_mood_analysis", section: audio),

            "mac.autoSync": .init(.macSync, section: "Paired Computers & Sync"),
            "mac.pairing": .init(.macSync),
            "mac.unpair": .init(.macSync, section: "Paired Computers & Sync"),
            "mac.compute": .init(.compute),
            "mac.compute.streaming": .init(.compute, "compute_thin_client_streaming", section: "Streaming Offload"),
            "mac.compute.eagerLoad": .init(.compute, "compute_skip_eager_load", section: "Streaming Offload"),

            "privacy.lock": .init(.privacy, "settings_privacy_lock"),
            "privacy.diagnostics": .init(.privacy, "privacy_sync_diagnostics", section: "Diagnostics"),
            "privacy.shareLog": .init(.privacy, "privacy_share_diagnostics", section: "Diagnostics"),
            "privacy.export": .init(.privacy, "privacy_export", section: "Your Data"),
            "privacy.clearHistory": .init(.privacy, "privacy_clear_history", section: "Your Data"),
            "privacy.clearTimeline": .init(.privacy, "privacy_clear_timeline", section: "Your Data"),
            "storage.models": .init(.models),

            "shortcuts.guide": .init(.shortcuts),
            "about.whatsNew": .init(.whatsNew),
            "about.setupGuide": .init(.setupGuide)
        ]
    }()
}
