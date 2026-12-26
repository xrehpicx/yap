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
    case camera
    case keyboard
    case keyboardSandbox = "keyboard-sandbox"
    case keyboardThemes = "keyboard-themes"
    case keyboardStickers = "keyboard-stickers"
    case silentTyping = "silent-typing"
    case dictation
    case ambient
    case vibes
    case macSync = "mac-sync"
    case compute
    case models
    case shortcuts
    case privacy
    case privacyLock = "privacy-lock"
    case yapperID = "yapper-id"

    // The pages without one.
    case alerts
    case vocabulary
    case learnedCorrections
    /// How the keys and a swipe feel.
    case keyboardHaptics
    case snippets
    /// Keyboard Studio, and the pages in it.
    case keyboardStudio
    case studioKeycaps
    case studioCanvas
    case studioErgonomics
    case studioCommandBar
    case studioVoice
    case whatsNew
    case setupGuide

    public var hasRoute: Bool {
        switch self {
        case .hub, .alerts, .vocabulary, .learnedCorrections, .snippets, .whatsNew, .setupGuide, .keyboardHaptics,
             .keyboardStudio, .studioKeycaps, .studioCanvas, .studioErgonomics, .studioCommandBar, .studioVoice:
            return false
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

    private static let studioPages: [YapSettingsScreen: String] = [
        .keyboardStudio: "Keyboard Studio",
        .studioKeycaps: "Keycap Craft & Legends",
        .studioCanvas: "Blank Canvas & Trails",
        .studioErgonomics: "Ergonomics, Reed & Layouts",
        .studioCommandBar: "Command Bar & Gestures",
        .studioVoice: "Sound, Context & Voice"
    ]

    internal static let targets: [String: YapSettingsTarget] = {
        let appearance = "Appearance", typing = "Typing & Autocorrect", touch = "Touch, Sound & Feedback"
        let layout = "Voice & Layout", delivery = "Output & Delivery", cleanup = "Formatting & Repair"
        let shorthand = "Shorthand", eyesFree = "Eyes-Free & One-Handed", sensors = "Sensors (Beta)"
        let covers = "Day Covers & Visual Capture", audio = "Audio Intelligence"
        let snaps = "Look & Snaps", codes = "QR & UPI"
        func key(_ name: String, _ section: String?) -> YapSettingsTarget {
            YapSettingsTarget(.keyboard, "keyboard_pref_\(name)", section: section)
        }
        func feel(_ name: String) -> YapSettingsTarget {
            YapSettingsTarget(.keyboardHaptics, "keyboard_haptics_\(name)", section: "Keyboard Haptics")
        }
        // The heading is the page in the Studio, which says more than the one on that page.
        func studio(_ screen: YapSettingsScreen, _ name: String) -> YapSettingsTarget {
            YapSettingsTarget(screen, "studio_\(name)", section: studioPages[screen])
        }
        func silent(_ name: String, _ section: String) -> YapSettingsTarget {
            YapSettingsTarget(.silentTyping, "silent_\(name)", section: section)
        }
        return [
            "page.keyboard": .init(.keyboard),
            "page.dictation": .init(.dictation),
            "page.ambient": .init(.ambient),
            "page.vibes": .init(.vibes),
            "page.privacy": .init(.privacy),
            "people.yapperID": .init(.yapperID),

            "look.deck": .init(.hub, "settings_deck_style_picker", section: appearance),
            "look.set": .init(.hub, "settings_hardware_set", section: appearance),
            "camera.theme": .init(.camera),
            "sound.effects": .init(.hub, "settings_sound_effects", section: "Sound Effects"),
            "sound.pack": .init(.sounds),

            "studio": .init(.keyboardStudio),
            "studio.reset": studio(.keyboardStudio, "reset"),

            "studio.colorway": studio(.studioKeycaps, "colorway"),
            "studio.profile": studio(.studioKeycaps, "cap_profile"),
            "studio.rowSculpt": studio(.studioKeycaps, "row_sculpt"),
            "studio.seams": studio(.studioKeycaps, "seams"),
            "studio.patina": studio(.studioKeycaps, "patina"),
            "studio.legendPack": studio(.studioKeycaps, "legend_pack"),
            "studio.legendPosition": studio(.studioKeycaps, "legend_position"),
            "studio.letterCase": studio(.studioKeycaps, "letter_case"),
            "studio.subLegends": studio(.studioKeycaps, "sub_legends"),
            "studio.graduatedBlank": studio(.studioKeycaps, "graduated_blank"),
            "studio.artisans": studio(.studioKeycaps, "artisans"),
            "studio.accents": studio(.studioKeycaps, "accents"),
            "studio.reactiveInk": studio(.studioKeycaps, "reactive_ink"),
            "studio.underglow": studio(.studioKeycaps, "underglow"),
            "studio.spacebar": studio(.studioKeycaps, "spacebar"),
            "studio.callout": studio(.studioKeycaps, "callout"),
            "studio.suggestionDress": studio(.studioKeycaps, "suggestion_dress"),
            "studio.hapticHoming": studio(.studioKeycaps, "haptic_homing"),

            "studio.canvas": studio(.studioCanvas, "blank_canvas"),
            "studio.trailStyle": studio(.studioCanvas, "trail_style"),
            "studio.trailSubtle": studio(.studioCanvas, "trail_subtle"),
            "studio.trailPhysics": studio(.studioCanvas, "trail_physics"),
            "studio.trailNodes": studio(.studioCanvas, "trail_nodes"),

            "studio.reed": studio(.studioErgonomics, "reed"),
            "studio.blend": studio(.studioErgonomics, "blend"),
            "studio.letterLayout": studio(.studioErgonomics, "letter_layout"),
            "studio.topRow": studio(.studioErgonomics, "top_row"),
            "studio.thumbArc": studio(.studioErgonomics, "thumb_arc"),
            "studio.splitDeck": studio(.studioErgonomics, "split_deck"),
            "studio.height": studio(.studioErgonomics, "height"),
            "studio.chinLift": studio(.studioErgonomics, "chin_lift"),
            "studio.keySizeBias": studio(.studioErgonomics, "key_size_bias"),
            "studio.spaceSlots": studio(.studioErgonomics, "space_slots"),
            "studio.radialKey": studio(.studioErgonomics, "radial_key"),

            "keyboard.holdSpaceLens": studio(.studioErgonomics, "hold_space_lens"),
            "keyboard.dragAnimation": studio(.studioErgonomics, "drag_animation"),

            "studio.modules": studio(.studioCommandBar, "modules"),
            "studio.waveform": studio(.studioCommandBar, "waveform"),
            "studio.proofStrip": studio(.studioCommandBar, "proof_strip"),
            "studio.breathingBar": studio(.studioCommandBar, "breathing_bar"),
            "studio.selectionPills": studio(.studioCommandBar, "selection_pills"),
            "studio.drawerTabs": studio(.studioCommandBar, "drawer_tabs"),
            "studio.gestureMap": studio(.studioCommandBar, "gesture_map"),
            "studio.spaceLeader": studio(.studioCommandBar, "space_leader"),

            "studio.switchVoices": studio(.studioVoice, "switch_voices"),
            "studio.zoneMixer": studio(.studioVoice, "zone_mixer"),
            "studio.hush": studio(.studioVoice, "hush"),
            "studio.headphonesOnly": studio(.studioVoice, "headphones_only"),
            "studio.deleteGeiger": studio(.studioVoice, "delete_geiger"),
            "studio.flowFade": studio(.studioVoice, "flow_fade"),
            "studio.strikeProxy": studio(.studioVoice, "strike_proxy"),
            "studio.profileOverride": studio(.studioVoice, "profile_override"),
            "studio.fieldProfiles": studio(.studioVoice, "field_profiles"),
            "studio.rememberedFields": studio(.studioVoice, "remembered_fields"),
            "studio.meetingNotes": studio(.studioVoice, "meeting_notes"),
            "studio.learningLamp": studio(.studioVoice, "learning_lamp"),
            "studio.darkroom": studio(.studioVoice, "darkroom"),
            "studio.voiceModifiers": studio(.studioVoice, "voice_modifiers"),
            "studio.speakToPick": studio(.studioVoice, "speak_to_pick"),
            "studio.toneDial": studio(.studioVoice, "tone_dial"),
            "studio.landing": studio(.studioVoice, "landing"),
            "studio.micCap": studio(.studioVoice, "mic_cap"),
            "studio.micShutter": studio(.studioVoice, "mic_shutter"),

            "silent": .init(.silentTyping),
            "silent.expand": silent("expand", shorthand),
            "silent.stubs": silent("stubs", shorthand),
            "silent.telegraph": silent("telegraph", shorthand),
            "silent.initials": silent("initials", shorthand),
            "silent.safetyChips": silent("safety_chips", shorthand),
            "silent.gist": silent("gist", shorthand),
            "silent.pocket": silent("pocket", eyesFree),
            "silent.pocketKeep": silent("pocket_keep", eyesFree),
            "silent.burst": silent("burst", eyesFree),
            "silent.burstTicks": silent("burst_ticks", eyesFree),
            "silent.replyPad": silent("reply_pad", eyesFree),
            "silent.replyAmbient": silent("reply_ambient", eyesFree),
            "silent.murmur": silent("murmur", sensors),
            "silent.murmurInhale": silent("murmur_inhale", sensors),
            "silent.lipTaps": silent("lip_taps", sensors),
            "silent.glance": silent("glance", sensors),
            "silent.backbeat": silent("backbeat", sensors),
            "silent.backbeatSensitivity": silent("backbeat_sensitivity", sensors),
            "silent.calibrate": silent("calibrate", sensors),
            "silent.yourStubs": silent("your_stubs", "Reset"),
            "silent.pocketDrafts": silent("pocket_drafts", "Reset"),
            "silent.emptyPocket": silent("empty_pocket", "Reset"),
            "silent.reset": silent("reset", "Reset"),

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
            "keyboard.hapticTexture": feel("preset"),
            "keyboard.feel.haptic": feel("strength"),
            "keyboard.clickHaptics": feel("intensity"),
            "keyboard.hapticSharpness": feel("sharpness"),
            "keyboard.keyUpHaptics": feel("key_up"),
            "keyboard.hapticWeight": feel("accent"),
            "keyboard.swipeHaptics": feel("swipe"),
            "keyboard.swipeCadence": feel("cadence"),
            "keyboard.wordCommit": feel("word_commit"),
            "keyboard.callouts": key("callouts", touch),
            "keyboard.trackpad": key("trackpad", touch),
            "keyboard.gestures": key("gboard_gestures", touch),
            "keyboard.backspaceSensitivity": key("backspace_sensitivity", touch),
            "keyboard.ambientPredictions": key("ambient_predictions", typing),
            "keyboard.followUps": key("follow_ups", typing),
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
            "dictation.translation": .init(.dictation, "settings_dictation_translation", section: "Translation"),
            "dictation.raiseToTalk": .init(.dictation, "settings_raise_to_talk", section: "Raise to Talk"),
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
            "ambient.appleIntelligence": .init(.ambient, "ambient_settings_apple_intelligence", section: "Capture & Catch-Up"),
            "ambient.autoStart": .init(.ambient, "ambient_settings_auto_start", section: "Capture & Catch-Up"),
            "ambient.trace": .init(.ambient, "ambient_settings_trace", section: "Ambient Trace"),
            "ambient.subtitles": .init(.ambient, "ambient_settings_subtitles", section: "Subtitles"),
            "ambient.flipToPause": .init(.ambient, "ambient_settings_flip_to_pause", section: "Capture & Catch-Up"),
            "ambient.mentionAlerts": .init(.alerts, "alerts_mention_toggle", section: "Alerts & Mentions"),
            "ambient.soundAlerts": .init(.alerts, "alerts_sound_toggle", section: "Alerts & Mentions"),
            // Its rows are only there while Sound Alerts is on, and right under that switch.
            "ambient.alertSounds": .init(.alerts, "alerts_sound_toggle", section: "Alerts & Mentions"),
            "meetings.keepAudio": .init(.ambient, "ambient_settings_keep_meeting_audio", section: "Meeting Playback"),
            "meetings.stemPinch": .init(.ambient, "ambient_settings_stem_pinch", section: "AirPods"),
            // Only there while the switch is on, and right under it.
            "meetings.stemPinchMode": .init(.ambient, "ambient_settings_stem_pinch", section: "AirPods"),
            "meetings.nodToKeep": .init(.ambient, "ambient_settings_nod_to_keep", section: "AirPods"),
            "ambient.autoResume": .init(.ambient, "ambient_settings_auto_resume", section: "Calls & Interruptions"),
            "ambient.mirrorMac": .init(.ambient, "ambient_settings_mac_mirror", section: "Paired Mac Continuity"),

            "vibes.photoCovers": .init(.vibes, "vibes_settings_photo_covers", section: covers),
            "vibes.ocr": .init(.vibes, "vibes_settings_auto_ocr", section: covers),
            "vibes.syncPhotos": .init(.vibes, "vibes_settings_sync_media", section: covers),
            "vibes.saveToPhotos": .init(.vibes, "vibes_settings_save_to_photos", section: covers),
            "vibes.dayLook": .init(.vibes, "vibes_settings_day_look", section: snaps),
            "vibes.lookOffDocuments": .init(.vibes, "vibes_settings_look_off_documents", section: snaps),
            "vibes.dayChord": .init(.vibes, "vibes_settings_day_chord", section: snaps),
            "vibes.liveQR": .init(.vibes, "vibes_settings_live_qr", section: codes),
            "vibes.defaultUPIApp": .init(.vibes, "vibes_settings_default_upi_app", section: codes),
            "vibes.sounds": .init(.vibes, "vibes_settings_sound_tagging", section: audio),
            "vibes.moods": .init(.vibes, "vibes_settings_mood_analysis", section: audio),

            "mac.autoSync": .init(.macSync, section: "Paired Computers & Sync"),
            "mac.pairing": .init(.macSync),
            "mac.unpair": .init(.macSync, section: "Paired Computers & Sync"),
            "mac.compute": .init(.compute),
            "mac.compute.makima": .init(.compute, "compute_makima", section: "Makima in Chats"),
            "mac.compute.server": .init(.compute, "compute_add_server", section: "Linux Servers"),
            "mac.compute.streaming": .init(.compute, "compute_thin_client_streaming", section: "Streaming Offload"),
            "mac.compute.eagerLoad": .init(.compute, "compute_skip_eager_load", section: "Streaming Offload"),

            "privacy.lock": .init(.privacy, "settings_privacy_lock"),
            "privacy.lock.allowMacs": .init(.privacyLock, "privacy_lock_allow_macs", section: "Allow While Locked"),
            "privacy.lock.allowServers": .init(.privacyLock, "privacy_lock_allow_servers", section: "Allow While Locked"),
            "privacy.ghost": .init(.privacy, "settings_ghost_mode", section: "Ghost Mode"),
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
