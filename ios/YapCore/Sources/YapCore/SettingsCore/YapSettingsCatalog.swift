import Foundation

/// Yap's settings, listed once. The order here is the order of every subtitle.
public enum YapSettingsCatalog {
    public typealias State = YapSettingsState

    /// Every setting there is a place to save, shown or not.
    public static let registry = YapSettingsRegistry<State>(
        settings: lookAndFeel + sound + keyboard + keyboardFineTune + keyboardStudio + silentTyping + dictation
            + ambientAndMeetings + vibes + mac + privacyAndStorage,
        destinations: pages + destinations + studioDestinations + silentDestinations,
        sections: targets.compactMapValues(\.section)
    )

    /// What Settings shows: search, the "N changed" labels and the rows are read from this one.
    public static let shown = YapSettingsRegistry<State>(
        settings: registry.settings.filter { !notReadByTheKeyboard.contains($0.id) && !notBuiltYet.contains($0.id) },
        destinations: registry.destinations,
        sections: targets.compactMapValues(\.section)
    )

    /// Saved, but the keyboard does not read them yet, so a control for one would do nothing.
    /// Take an ID out of here when the keyboard starts to read it, and give it a row and a target.
    public static let notReadByTheKeyboard: Set<String> = [
        "keyboard.feel", "keyboard.feel.soundLevel", "keyboard.feel.keyPop",
        "keyboard.autocorrect", "keyboard.autocorrect.aggressiveness",
        "keyboard.glideSensitivity", "keyboard.trailWidth"
    ]

    /// Saved, but what they switch is not in Yap yet. As above: out of here, with a row in
    /// `VibesSettingsView` and a target, once it is.
    public static let notBuiltYet: Set<String> = ["vibes.glimpse", "vibes.snapContext", "vibes.snapPaste"]

    // MARK: - Look & Feel, Sound

    private static let lookAndFeel: [AnyYapSetting<State>] = [
        YapSetting<State, YapHardwareDeckStyle>(
            id: "look.deck", title: "Hardware Deck",
            keywords: ["appearance", "style", "set", "skin", "monolith", "disc", "te", "composer", "alabaster"],
            page: .lookAndFeel,
            get: { $0.settings.hardwareDeckStyle },
            set: { $0.selectDeck($1) },
            summary: { $0.settings.hardwareDeckStyle.displayName }
        ).erased(),
        // Classic is the deck's own camera, and says nothing the deck's name does not.
        YapSetting(
            id: "camera.theme", title: "Camera Theme",
            keywords: ["viewfinder", "shutter", "themes", "skin", "housing", "camera controls", "camera style"]
                + YapCameraThemeID.allCases.map(\.displayName),
            page: .lookAndFeel, keyPath: \State.settings.cameraTheme,
            summary: { $0.settings.cameraTheme == .classic ? nil : "\($0.settings.cameraTheme.displayName) Camera" }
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
            keywords: ["tone", "chime", "match deck", "preview", "audition", "waveform", "water", "bell", "departure board", "chiptune", "8-bit"]
                + YapSoundPack.allCases.map(\.displayName),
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
        toggle("keyboard.predictiveBar", "Predictive Text Bar", ["suggestions", "quicktype", "sentence mode", "full sentence", "next word"],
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
        YapSetting(
            id: "keyboard.hapticTexture", title: "Haptic Texture",
            keywords: ["match theme", "theme haptics", "feel", "preset", "customize", "customise"]
                + YapKeyboardHapticPreset.allCases.map(\.title),
            page: .keyboard, keyPath: \State.keyboard.haptics
        ).erased(),
        toggle("keyboard.callouts", "Key Press Popup Callouts", ["magnified", "preview"],
               .keyboard, .primary, \.keyboard.keyPressCallouts),
        toggle("keyboard.trackpad", "Spacebar Cursor Trackpad", ["caret", "move cursor"],
               .keyboard, .primary, \.keyboard.spacebarTrackpad),
        toggle("keyboard.gestures", "Spacebar Slide & Swipe Delete", ["gboard", "gesture"],
               .keyboard, .primary, \.keyboard.gboardGestures),
        YapSetting(
            id: "keyboard.backspaceSensitivity", title: "Delete Swipe Sensitivity",
            keywords: ["backspace", "swipe delete", "pull left", "distance", "gentle", "balanced", "fast", "sensitive", "words"],
            page: .keyboard, keyPath: \State.keyboard.backspaceSwipeSensitivity
        ).erased(),
        toggle("keyboard.holdSpaceLens", "Hold-Space Lens",
               ["canvas", "space bar", "trackpad", "move cursor", "magnifier", "loupe", "move word", "gears", "fix a word"],
               .keyboard, .primary, \.keyboard.holdSpaceLens),
        YapSetting(
            id: "keyboard.dragAnimation", title: "Drag & Scrub Animation",
            keywords: ["delete", "backspace", "swipe", "space bar", "slide", "cursor", "effect", "tape", "ruler", "glass"]
                + YapDragAnimationStyle.allCases.map(\.title),
            page: .keyboard, keyPath: \State.keyboard.dragAnimationStyle
        ).erased(),
        toggle("keyboard.ambientPredictions", "Use Ambient Context for Predictions",
               ["sentence", "suggestions", "dictations", "open loops", "memory", "personal"],
               .keyboard, .primary, \.keyboard.useAmbientContextForPredictions),
        toggle("keyboard.followUps", "Follow-Up Suggestions",
               ["next message", "send", "sent", "reply", "chips", "predict", "suggestions"],
               .keyboard, .primary, \.keyboard.suggestsFollowUps)
    ]

    private static let keyboardFineTune: [AnyYapSetting<State>] = [
        feel("keyboard.feel.haptic", "Haptic Strength", ["haptics", "vibration", "buzz", "tap", "stronger", "weaker"],
             tier: .primary, \.hapticProfile),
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

    // MARK: - Keyboard Studio

    /// What the Studio keeps in `YapKeyboardCustomization`. The Studio's own pages show them, and
    /// they are on the keyboard's page in everything else: its count of changes and its reset.
    private static let keyboardStudio: [AnyYapSetting<State>] = [
        studio("profile", "Cap Profile", ["keycaps", "shape", "flat glass", "sculpted", "bevel", "pbt", "dish", "hairline"], \.craft.profile),
        studio("rowSculpt", "Row Sculpt", ["keycaps", "tilt", "angle", "cherry", "sculpted"], \.craft.rowSculpt),
        studio("seams", "Seams & Corners", ["key gap", "spacing", "corner radius", "frost", "tint", "rounded"], \.craft.seams),
        studio("legendPack", "Legend Pack", ["font", "typeface", "letters", "monospaced", "rounded", "serif", "condensed", "din"], \.craft.legendFont),
        studio("letterCase", "Letter Case", ["capitals", "uppercase", "lowercase", "small caps", "legends"], \.craft.caseBehavior),
        studio("subLegends", "Sub-Legends", ["numbers", "symbols", "corner", "density", "hints"], \.craft.subLegends),
        studio("artisans", "Artisan Keys", ["brass", "resin", "shutter", "keycap", "knurled"], \.craft.artisans),
        studio("accents", "Edition Accents",
               ["color", "colour", "function keys", "action key", "space", "delete", "return", "shift", "123", "globe", "microphone"],
               \.craft.functionKeys),
        studio("reactiveInk", "Reactive Ink", ["bleed", "afterglow", "phosphor", "glow", "press"], \.craft.reactiveInk),
        studio("underglow", "Underglow", ["backlight", "light", "rgb", "glow", "listening"], \.craft.underglow),
        studio("spacebar", "Engraved Spacebar", ["space bar", "text", "language", "name", "hairline"], \.craft.spacebar),
        studio("callout", "Callout Style", ["popup", "balloon", "loupe", "split-flap", "nixie", "deep travel"], \.craft.callout),
        studio("suggestionDress", "Suggestion Bar Dress", ["pills", "underlines", "label maker", "predictive"], \.craft.suggestionDress),
        studio("hapticHoming", "Haptic Homing", ["home row", "f", "j", "bump", "tick"], \.craft.hapticHoming),
        studio("trailNodes", "Glide Trail Nodes", ["swipe", "slide to type", "letters", "bloom"], \.craft.glideTrailNodes),

        studio("blend", "Voice and Keys Blend", ["reed", "voice-only", "full qwerty", "slider", "posture"], \.fusion.blend),
        studio("letterLayout", "Letter Layout", ["alternate layouts", "alpha"] + YapKeyboardAlphaLayout.allCases.map(\.title), \.layout.alphaLayout),
        studio("thumbArc", "Thumb Arc", ["calibrate", "curve", "reach", "sweep", "one-handed", "ergonomic"], \.layout.thumbArc),
        studio("splitDeck", "Split Deck", ["pro max", "landscape", "center mic", "two thumbs", "ergonomic"], \.layout.splitsDeck),
        studio("height", "Keyboard Height", ["tall", "short", "size", "bigger keys"], \.layout.heightScale),
        studio("chinLift", "Chin-Lift", ["raise", "bottom", "space under", "height"], \.layout.chinLiftPt),
        studio("keySizeBias", "Key-Size Bias", ["touch area", "missed keys", "targets", "bigger"], \.layout.keySizeBias),
        studio("radialKey", "Radial Punctuation Key", ["8-way", "eight", "flick", "marks"], \.layout.radialKey),

        studio("waveform", "Waveform Instrument", ["vu needle", "led ladder", "dot matrix", "oscilloscope", "platter", "meter"], \.commandBar.waveform),
        studio("breathingBar", "Breathing Bar", ["slim", "shrink", "command bar"], \.commandBar.breathes),
        studio("selectionPills", "Selection Pills", ["cut", "copy", "bold", "selected text", "command bar"], \.commandBar.selectionPills),
        studio("drawerTabs", "Drawer Tabs", ["emoji", "kaomoji", "clipboard", "notes", "stickers", "order"], \.commandBar.drawerTabs),
        studio("gestureMap", "Gesture Map", ["flick", "two-finger", "undo", "redo", "sentence", "power gestures"], \.gestures),
        studio("spaceLeader", "Space-Leader Chords", ["macro", "hold space", "shortcut", "email", "address"], \.spaceLeader),

        studio("switchVoices", "Switch Voices", ["key sounds", "mechanical", "click", "typing sound"], \.switchVoice.isEnabled),
        studio("zoneMixer", "Zone Mixer", ["volume", "pitch", "level", "key sounds", "stereo pan"], \.switchVoice.mixer),
        studio("hush", "Recording-Aware Hush", ["silent", "meeting", "key sounds", "mute"], \.switchVoice.hushesWhileRecording),
        studio("headphonesOnly", "Headphones Only", ["key sounds", "airpods", "private"], \.switchVoice.headphonesOnly),
        studio("deleteGeiger", "Delete Geiger", ["backspace", "ticks", "hold delete"], \.switchVoice.deleteGeiger),
        studio("flowFade", "Flow Fade", ["softer", "quiet", "steady typing"], \.switchVoice.flowFade),
        studio("strikeProxy", "Strike Proxy", ["pressure", "force", "how hard"], \.switchVoice.strikeProxy),

        studio("fieldProfiles", "Suit the Field", ["field fingerprints", "chat", "search", "send", "relaxed"], \.fields.returnKeyProfiles),
        studio("meetingNotes", "Meeting-Notes Profile", ["bullets", "timestamp", "notes"], \.fields.meetingNotesProfile),
        studio("learningLamp", "Learning Indicator", ["privacy", "lamp", "light", "green dot", "brain"], \.fields.showsLearningLamp),
        studio("darkroom", "Darkroom Safelight", ["red", "night", "schedule", "dark"], \.fields.darkroom),
        studio("micShutter", "Close the Shutter with Privacy Lock", ["microphone", "mic cap"], \.fields.closesShutterWhenLocked),

        studio("voiceModifiers", "Voice Modifiers", ["hold shift", "title case", "digits", "code", "emoji", "speaking"], \.fusion.modifiers),
        studio("speakToPick", "Speak-to-Pick", ["choose", "suggestion", "say"], \.fusion.speakToPick),
        studio("toneDial", "Tone Dial", ["verbatim", "clean", "polished", "bullets", "knurled"], \.fusion.tone),
        studio("landing", "Dictation Landing", ["insert", "word by word", "proof strip", "all at once"], \.fusion.landing),
        studio("micCap", "Mic Cap", ["microphone", "record button", "shutter release", "lamp ring"], \.fusion.micCap),

        // Two values and a part of another, each one row.
        YapSetting<State, [YapBottomRowSlot?]>(
            id: "studio.spaceSlots", title: "Keys Beside Space",
            keywords: ["flanking", "bottom row", "comma", "period", "emoji", "undo", "timestamp"], page: .keyboard,
            get: { [$0.keyboard.customization.layout.leftOfSpace, $0.keyboard.customization.layout.rightOfSpace] },
            set: {
                $0.keyboard.customization.layout.leftOfSpace = $1.first ?? nil
                $0.keyboard.customization.layout.rightOfSpace = $1.last ?? nil
            }
        ).erased(),
        YapSetting<State, YapLegendStyle?>(
            id: "studio.legendPosition", title: "Legend Position",
            keywords: ["letters", "center", "top left", "cherry", "bottom", "side print", "front print"], page: .keyboard,
            keyPath: \State.keyboard.customization.craft.legendStyle
        ).erased(),
        YapSetting<State, [YapCommandBarSlot]>(
            id: "studio.modules", title: "Command Bar Modules",
            keywords: ["rail", "reorder", "toolbar", "tape undo", "cursor nudge", "math result", "clipboard peek"], page: .keyboard,
            get: { $0.keyboard.customization.commandBar.slots },
            set: { state, slots in
                for (index, slot) in slots.enumerated() {
                    state.keyboard.customization.commandBar.move(slot.module, to: index)
                    state.keyboard.customization.commandBar.set(slot.module, isOn: slot.isOn)
                }
            }
        ).erased()
    ]

    /// The rest of the Studio: what is kept somewhere else, is one side of a setting above, or
    /// does more than change a value.
    private static let studioDestinations: [YapSettingsDestination] = [
        .init(id: "studio", title: "Keyboard Studio",
              keywords: ["customize", "customise", "personalize", "keycaps", "design"], page: .keyboard),
        .init(id: "studio.colorway", title: "Colorway", keywords: ["colourway", "colors", "colours", "keycaps"], page: .keyboard),
        .init(id: "studio.patina", title: "Patina", keywords: ["shine", "wear", "worn", "keycaps"], page: .keyboard),
        .init(id: "studio.graduatedBlank", title: "Graduated Blank", keywords: ["fade", "learn", "touch type", "legends"], page: .keyboard),
        .init(id: "studio.canvas", title: "Blank Canvas",
              keywords: ["pure blank", "voice hairline", "vibes cover wash", "minimal clock", "typing rhythm", "topographic", "no letters"],
              page: .keyboard),
        .init(id: "studio.trailStyle", title: "Swipe Trail Style",
              keywords: ["glide", "slide to type", "minimal"] + YapGlideTrailShape.allCases.map(\.title), page: .keyboard),
        .init(id: "studio.trailSubtle", title: "Make the Trail Subtle", keywords: ["swipe", "quiet", "faint", "minimal"], page: .keyboard),
        .init(id: "studio.trailPhysics", title: "Trail Opacity, Decay & Taper", keywords: ["swipe", "glide", "fade", "length"], page: .keyboard),
        .init(id: "studio.reed", title: "Reed One-Row Mode", keywords: ["small keyboard", "compact", "one row", "strip"], page: .keyboard),
        .init(id: "studio.topRow", title: "Top Row",
              keywords: ["number row", "programmer row", "terminal row", "pinned keys", "extra row", "arrows", "escape"], page: .keyboard),
        .init(id: "studio.proofStrip", title: "Proof Strip", keywords: ["review", "dictation", "before inserting"], page: .keyboard),
        .init(id: "studio.profileOverride", title: "Shortcut or Focus Profile", keywords: ["override", "active", "automation"], page: .keyboard),
        .init(id: "studio.rememberedFields", title: "Remembered Fields",
              keywords: ["field fingerprints", "fields like this", "clear", "forget"], page: .keyboard),
        .init(id: "studio.reset", title: "Reset Keyboard Studio", keywords: ["defaults", "restore"], page: .keyboard, isDestructive: true)
    ]

    // MARK: - Silent & Fast Typing

    /// `YapKeyboardCustomization.silent`, on a page of its own under the keyboard's.
    private static let silentTyping: [AnyYapSetting<State>] = [
        silent("expand", "Expand Shorthand", ["short", "write out", "flick up on space", "abbreviation", "full sentence"], \.expand),
        silent("stubs", "Two-Letter Stubs", ["stubs", "short forms", "abbreviation", "tm", "learn"], \.stubs),
        silent("telegraph", "Dropped Vowels", ["telegraph", "vowels", "txt", "text speak", "abbreviation", "consonants"], \.telegraph),
        silent("initials", "First-Letter Taps", ["initials", "one letter per word", "acronym"], \.initials),
        silent("safetyChips", "Check Names, Times & “Not”", ["safety chips", "ask first", "confirm", "negation", "meaning"], \.safetyChips),
        silent("gist", "Gist", ["beats", "fragments", "notes to message", "full message", "slide up on return"], \.gist),

        silent("pocket", "Pocket Drafts", ["save for later", "prepared", "dictate ahead", "draft"], \.pocket),
        silent("pocketKeep", "Keep Drafts For", ["pocket", "expire", "one day", "one week", "until used"], \.pocketKeep),
        silent("burst", "Blind Burst", ["without looking", "eyes-free", "two-finger hold", "under the table"], \.burst),
        silent("burstTicks", "Doubt Ticks", ["burst", "haptic", "vibration", "unsure"], \.burstTicks),
        silent("replyPad", "Reply Pad", ["stance pad", "reply dial", "answer", "yes or no", "brief", "warm"], \.replyPad),
        silent("replyAmbient", "Use What Ambient Heard", ["reply", "context", "listening"], \.replyAmbient),

        silent("murmur", "Murmur", ["whisper", "ear", "like a call", "raise", "beta"], \.murmur),
        silent("murmurInhale", "Inhale Whisper", ["murmur", "breathe in", "quieter", "experimental"], \.murmurInhale),
        silent("lipTaps", "Lip Sync Taps", ["lip reading", "first letter", "beta"], \.lipTaps),
        silent("glance", "Glance Repair", ["eye tracking", "gaze", "look at a word", "lip reading", "beta"], \.glance),
        silent("backbeat", "Backbeat", ["back tap", "knock", "rear", "tap the back", "beta"], \.backbeat),
        silent("backbeatSensitivity", "Backbeat Sensitivity", ["back tap", "light", "hard", "threshold"], \.backbeatSensitivity)
    ]

    private static let silentDestinations: [YapSettingsDestination] = [
        .init(id: "silent", title: "Silent & Fast Typing",
              keywords: ["quiet", "discreet", "meeting", "can't talk", "cant talk", "shorthand", "eyes-free", "one-handed"], page: .keyboard),
        .init(id: "silent.calibrate", title: "Calibrate Backbeat", keywords: ["back tap", "grip", "learn"], page: .keyboard),
        .init(id: "silent.yourStubs", title: "Your Stubs", keywords: ["short forms", "abbreviations", "learned"], page: .keyboard),
        .init(id: "silent.pocketDrafts", title: "Pocket", keywords: ["drafts", "saved for later"], page: .keyboard),
        .init(id: "silent.emptyPocket", title: "Empty Pocket", keywords: ["delete drafts", "clear"], page: .keyboard, isDestructive: true),
        .init(id: "silent.reset", title: "Reset Silent & Fast Typing", keywords: ["defaults", "restore"],
              page: .keyboard, isDestructive: true)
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
        toggle("dictation.raiseToTalk", "Raise to Talk", ["ear", "lift", "gesture", "proximity", "hands-free"],
               .dictation, .primary, \.settings.raiseToTalk) { $0.settings.raiseToTalk ? "Raise to Talk" : nil },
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
        toggle("ambient.appleIntelligence", "Use Apple Intelligence", ["catch-up", "recap", "summary", "foundation models", "on-device ai", "opt out"],
               .ambientAndMeetings, .primary, \.settings.useAppleIntelligence),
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
        toggle("meetings.stemPinch", YapAirPodsStemPinchConfig.title, ["airpods", "squeeze", "stem", "mute", "headphones"],
               .ambientAndMeetings, .primary, \.settings.airPodsStemPinchEnabled) {
            $0.settings.airPodsStemPinchEnabled ? "AirPods Pinch" : nil
        },
        YapSetting(
            id: "meetings.stemPinchMode", title: "AirPods Squeeze Action",
            keywords: ["pinch", "stem", "mute", "mark moment", "double"],
            page: .ambientAndMeetings, keyPath: \State.settings.airPodsStemPinchMode
        ).erased(),
        toggle("meetings.nodToKeep", YapNodToKeep.title, ["airpods", "head", "gesture", "shake", "motion", "headphones"],
               .ambientAndMeetings, .primary, \.settings.nodToKeepEnabled) {
            $0.settings.nodToKeepEnabled ? "Nod to Keep" : nil
        },
        YapSetting(
            id: "ambient.alertSounds", title: "Alert Sounds",
            keywords: ["doorbell", "alarm", "baby", "categories"],
            page: .ambientAndMeetings, keyPath: \State.settings.ambientAlerts.soundCategories
        ).erased(),
        toggle("ambient.autoStart", "Auto-Start on App Open", ["launch", "always on", "listening"],
               .ambientAndMeetings, .primary, \.settings.autoStartAmbientOnLaunch),
        toggle("ambient.flipToPause", "Flip to Pause Ambient", ["face down", "turn over", "gesture", "mute"],
               .ambientAndMeetings, .primary, \.settings.flipToPauseAmbient),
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
               .vibes, .primary, \.settings.saveSnapsToPhotos),
        toggle("vibes.dayLook", "Day Look", ["filter", "colour", "color", "grade", "lut"],
               .vibes, .primary, \.settings.dayLookEnabled),
        toggle("vibes.lookOffDocuments", "Look Off for Documents", ["whiteboard", "receipt", "original", "filter"],
               .vibes, .primary, \.settings.lookOffForDocuments),
        toggle("vibes.liveQR", "Live QR Scanner in Camera", ["qr code", "barcode", "scan", "link", "wifi"],
               .vibes, .primary, \.settings.cameraLiveQREnabled),
        YapSetting(
            id: "vibes.defaultUPIApp", title: "Default UPI App",
            keywords: ["qr", "pay", "payment", "gpay"] + YapUPIApp.priority.map(\.name),
            page: .vibes, keyPath: \State.settings.defaultUPIApp
        ).erased(),
        toggle("vibes.glimpse", "Glimpse", ["motion", "live photo", "moving"],
               .vibes, .primary, \.settings.glimpseEnabled),
        toggle("vibes.snapContext", "Snap Context", ["people", "who", "meeting"],
               .vibes, .primary, \.settings.snapContextEnabled),
        toggle("vibes.snapPaste", "Snap Paste", ["scan", "clipboard", "keyboard", "text"],
               .vibes, .primary, \.settings.snapPasteEnabled),
        toggle("vibes.dayChord", "Day Chord", ["colour", "color", "palette", "rhythm", "day sheet"],
               .vibes, .primary, \.settings.showsDayChord)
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
        toggle("privacy.lock.allowMacs", "Allow Your Macs While Locked", ["privacy lock", "compute", "offload", "details"],
               .privacyAndStorage, .primary, \.settings.lockAllowsPairedMacs),
        toggle("privacy.lock.allowServers", "Allow Linux Servers While Locked", ["privacy lock", "compute", "remote", "gpu", "details"],
               .privacyAndStorage, .primary, \.settings.lockAllowsComputeServers),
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
        .init(id: "people.yapperID", title: "My Yapper ID",
              keywords: ["identity", "contact card", "contacts", "qr code", "teams", "recovery kit", "ghost", "nearby", "visibility"],
              page: .privacyAndStorage),
        .init(id: "look.set", title: "Hardware Set",
              keywords: ["match deck", "companion", "curated", "switcher", "sound pack", "keyboard theme"],
              page: .lookAndFeel),
        .init(id: "keyboard.presets", title: "Keyboard Presets",
              keywords: ["preset", "custom"] + YapKeyboardPreset.allCases.map(\.displayName), page: .keyboard),
        // Parts of "Haptic Texture", which is one value.
        .init(id: "keyboard.clickHaptics", title: "Click Typing Haptics",
              keywords: ["haptic", "tap", "key press", "intensity", "strength", "thock"], page: .keyboard),
        .init(id: "keyboard.hapticSharpness", title: "Haptic Sharpness",
              keywords: ["haptics", "soft", "crisp", "thock", "click"], page: .keyboard),
        .init(id: "keyboard.keyUpHaptics", title: "Key-Up Release",
              keywords: ["haptic", "haptics", "lift", "return tick"], page: .keyboard),
        .init(id: "keyboard.hapticWeight", title: "Function Key & Spacebar Weight",
              keywords: ["haptic", "haptics", "accent", "return", "delete", "shift", "space bar"], page: .keyboard),
        .init(id: "keyboard.swipeHaptics", title: "Swipe Typing Haptics",
              keywords: ["haptic", "glide", "slide to type", "vibration", "buzz"] + YapSwipeHapticStyle.allCases.filter { $0 != .off }.map(\.title),
              page: .keyboard),
        .init(id: "keyboard.swipeCadence", title: "Key-Cross Cadence",
              keywords: ["haptic", "haptics", "swipe", "glide", "sparse", "dense", "ticks"], page: .keyboard),
        .init(id: "keyboard.wordCommit", title: "Word Commit Pop",
              keywords: ["haptic", "haptics", "swipe", "glide", "snap", "lift"], page: .keyboard),
        .init(id: "keyboard.voiceBridge", title: "Voice Bridge",
              keywords: ["microphone", "dictation", "top bar", "background"], page: .keyboard),
        .init(id: "keyboard.resetSettings", title: "Reset Keyboard Settings", keywords: ["defaults", "restore"],
              page: .keyboard, isDestructive: true),
        .init(id: "keyboard.sandbox", title: "Try Keyboard Sandbox", keywords: ["test", "practice"], page: .keyboard),
        .init(id: "keyboard.resetDictionary", title: "Reset Keyboard Dictionary",
              keywords: ["forget", "learned words", "clear"], page: .keyboard, isDestructive: true),
        .init(id: "dictation.translation", title: "Translate My Dictations",
              keywords: ["translation", "translate", "language", "offline", "language pack", "hindi", "spanish", "bilingual"],
              page: .dictation),
        .init(id: "ambient.trace", title: "Ambient Trace",
              keywords: ["activity", "places", "location", "named places", "recall", "mac work", "timeline"],
              page: .ambientAndMeetings),
        .init(id: "ambient.subtitles", title: "Offline Subtitles",
              keywords: ["translation", "translate", "language", "bilingual", "captions", "language pack", "foreign"],
              page: .ambientAndMeetings),
        .init(id: "dictation.vocabulary", title: "Vocabulary", keywords: ["words", "names", "dictionary"], page: .dictation),
        .init(id: "dictation.learned", title: "Learned Corrections", keywords: ["fixes"], page: .dictation),
        .init(id: "dictation.snippets", title: "Snippets", keywords: ["text expansion", "phrases"], page: .dictation),
        .init(id: "mac.pairing", title: "Paired Computers & Sync", keywords: ["mac", "pair", "pin", "tailscale", "bonjour", "sync history", "revert"], page: .mac),
        .init(id: "mac.unpair", title: "Unpair This Mac", keywords: ["remove", "forget", "disconnect"],
              page: .mac, isDestructive: true),
        .init(id: "mac.compute", title: "Compute & Streaming", keywords: ["mac", "offload", "remote", "fallback"], page: .mac),
        .init(id: "mac.compute.makima", title: "Who Answers in Makima",
              keywords: ["makima", "lyla", "model", "priority", "private cloud compute", "apple intelligence", "on-device", "assistant", "ai"], page: .mac),
        .init(id: "mac.compute.streaming", title: "Thin-Client Streaming Offload", keywords: ["compute", "live"], page: .mac),
        .init(id: "mac.compute.eagerLoad", title: "Skip Eager iPhone Model Load", keywords: ["compute", "memory"], page: .mac),
        .init(id: "mac.compute.server", title: "Add Linux Server",
              keywords: ["compute", "gpu", "docker", "self-hosted", "yap server", "nvidia", "whisper", "ollama"], page: .mac),
        .init(id: "storage.models", title: "On-Device Models & Storage",
              keywords: ["download", "parakeet", "tier", "disk space"], page: .privacyAndStorage),
        .init(id: "privacy.ghost", title: "Ghost Mode",
              keywords: ["bluetooth", "nearby", "don’t record me", "stop recording", "announce", "people around"],
              page: .privacyAndStorage),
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

    private static func studio<Value: Equatable>(
        _ name: String, _ title: String, _ keywords: [String],
        _ keyPath: WritableKeyPath<YapKeyboardCustomization, Value>
    ) -> AnyYapSetting<State> {
        let path = (\State.keyboard.customization).appending(path: keyPath)
        return YapSetting(id: "studio.\(name)", title: title, keywords: keywords, page: .keyboard, keyPath: path).erased()
    }

    private static func silent<Value: Equatable>(
        _ name: String, _ title: String, _ keywords: [String],
        _ keyPath: WritableKeyPath<YapSilentTypingConfig, Value>
    ) -> AnyYapSetting<State> {
        let path = (\State.keyboard.customization.silent).appending(path: keyPath)
        return YapSetting(id: "silent.\(name)", title: title, keywords: keywords, page: .keyboard, keyPath: path).erased()
    }

    /// A value the feel preset decides: unchanged at what the chosen preset says.
    private static func feel<Value: Equatable>(
        _ id: String, _ title: String, _ keywords: [String], tier: YapSettingTier = .fineTune,
        _ keyPath: WritableKeyPath<YapKeyboardFeelTuning, Value>
    ) -> AnyYapSetting<State> {
        YapSetting<State, Value>(
            id: id, title: title, keywords: keywords, page: .keyboard, tier: tier,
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
