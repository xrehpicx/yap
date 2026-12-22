import Foundation

/// Which keyboard Yap Keyboard is: chosen in Settings → Keyboard, never on the keyboard
/// itself. Neither has a key that switches to the other.
public enum YapKeyboardDeckMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Voice-Only, the default: the dictation pad over one row of keys.
    case voice
    /// Native Keyboard, in beta: the letters, with a push-to-talk microphone on the bar.
    /// Stored as `abc`, the name it had when it was a deck of the voice keyboard.
    case abc

    public var id: String { rawValue }

    /// The mode a keyboard is in until the user chooses otherwise.
    public static let defaultMode: YapKeyboardDeckMode = .voice

    /// Still being finished: named "(Beta)" wherever it is offered.
    public var isBeta: Bool {
        self == .abc
    }

    /// The name without the beta mark.
    public var baseTitle: String {
        switch self {
        case .voice: return "Voice-Only"
        case .abc: return "Native Keyboard"
        }
    }

    /// As it is listed in Settings → Keyboard.
    public var displayTitle: String {
        isBeta ? "\(baseTitle) (Beta)" : baseTitle
    }

    /// The short name, for a segmented picker.
    public var shortTitle: String {
        switch self {
        case .voice: return "Voice"
        case .abc: return "Native (Beta)"
        }
    }

    /// One line under the name in Settings → Keyboard.
    public var summary: String {
        switch self {
        case .voice: return "A dictation pad with Space, Return, Delete and quick punctuation."
        case .abc: return "A full letter keyboard. Hold the microphone over the keys to talk; they stay on screen."
        }
    }

    /// The keyboard has a key that switches to the other mode. Never: the mode is a setting.
    public static let hasInKeyboardModeToggle = false
}

/// Everything about Yap Keyboard the user can set, kept in the shared store so the
/// keyboard extension reads what the app wrote (`YapSharedStore+KeyboardPreferences.swift`).
///
/// The defaults are the system keyboard's. Decoding is tolerant: a preference added later,
/// or one that cannot be read, falls back to its default without costing the others.
public struct YapKeyboardPreferences: Codable, Equatable, Sendable {
    public static let `default` = YapKeyboardPreferences()

    // MARK: - Typing & Autocorrect

    /// Capitalize the first word of a sentence, and "I".
    public var autoCapitalization: Bool
    /// Replace a likely typo when a space or punctuation follows it.
    public var autoCorrection: Bool
    /// Mark words that look misspelled.
    public var checkSpelling: Bool
    /// Show the three-slot predictive bar above the keys.
    public var predictiveTextBar: Bool
    /// Double-tapping Shift locks capitals.
    public var enableCapsLock: Bool
    /// Curly quotes for straight ones, and a dash for two hyphens.
    public var smartPunctuation: Bool
    /// Double-tapping Space types a period and a space.
    public var periodShortcut: Bool
    /// Nudge the edges between keys toward the letters likely to come next.
    public var adaptiveHitboxes: Bool

    // MARK: - Touch, Sound & Feedback

    /// Play the system key click.
    public var keyboardClicks: Bool
    /// The master switch for the three haptics below.
    public var hapticFeedbackEnabled: Bool
    /// A light tap for letters and Space.
    public var hapticKeyPress: Bool
    /// A tap for Shift, Delete, 123, Return, Globe and the microphone.
    public var hapticModifiers: Bool
    /// Taps while the space bar is moving the cursor.
    public var hapticTrackpad: Bool
    /// Show the magnified letter above a pressed key.
    public var keyPressCallouts: Bool
    /// Touch and hold Space to move the cursor.
    public var spacebarTrackpad: Bool
    /// Touch and hold a key for its accents and alternates.
    public var longPressAlternates: Bool
    /// Hold 123 or Shift, slide to a key and let go: one symbol or capital, then back.
    public var slideChords: Bool
    /// Slide a finger from letter to letter to type a whole word.
    public var glideTyping: Bool
    /// Slide along the space bar to move the cursor, and left from Delete to take out
    /// whole words.
    public var gboardGestures: Bool

    // MARK: - Voice & Layout

    /// The deck the keyboard opens on.
    public var defaultDeckMode: YapKeyboardDeckMode
    /// Start listening when the keyboard appears and the voice bridge is warm.
    public var autoListenOnKeyboardOpen: Bool
    /// Show Catch-Up and Snippets on the keyboard's bar.
    public var showToolbarExtras: Bool
    /// Go back from 123 to the letters after a space, Return or an apostrophe.
    public var autoReturnToLetters: Bool

    // MARK: - Theme

    /// What the letter keys look like. System Glass until the user picks another.
    public var themeID: YapKeyboardThemeID
    /// Whether that theme follows the field between its Light and its Dark, or is held to
    /// one of them.
    public var themeAppearance: YapKeyboardThemeAppearance
    /// "Blend with Bottom Dock": the theme's background fades out above the system's strip
    /// with Globe and the microphone. Off, it is solid down to a crisp edge there.
    public var blendWithBottomDock: Bool
    /// The color of the trail a finger leaves in Slide to Type: the theme's own, one of
    /// the presets, or any color.
    public var glideTrailColor: YapGlideTrailColor

    // MARK: - Dictionary Reset

    /// Goes up by one each time "Reset Keyboard Dictionary" is used. The keyboard keeps the
    /// number it last acted on and forgets what it has learned when this one is ahead.
    public var dictionaryResetGeneration: Int
    /// When that last happened.
    public var dictionaryResetAt: Date?

    /// How many of the fields above are settings the user sees. The two that follow the
    /// dictionary reset are not.
    public static let userConfigurableCount = 27

    public init(
        autoCapitalization: Bool = true,
        autoCorrection: Bool = true,
        checkSpelling: Bool = true,
        predictiveTextBar: Bool = true,
        enableCapsLock: Bool = true,
        smartPunctuation: Bool = true,
        periodShortcut: Bool = true,
        adaptiveHitboxes: Bool = true,
        keyboardClicks: Bool = true,
        hapticFeedbackEnabled: Bool = true,
        hapticKeyPress: Bool = true,
        hapticModifiers: Bool = true,
        hapticTrackpad: Bool = true,
        keyPressCallouts: Bool = true,
        spacebarTrackpad: Bool = true,
        longPressAlternates: Bool = true,
        slideChords: Bool = true,
        glideTyping: Bool = true,
        gboardGestures: Bool = true,
        defaultDeckMode: YapKeyboardDeckMode = YapKeyboardDeckMode.defaultMode,
        autoListenOnKeyboardOpen: Bool = true,
        showToolbarExtras: Bool = true,
        autoReturnToLetters: Bool = true,
        themeID: YapKeyboardThemeID = YapKeyboardThemeID.defaultTheme,
        themeAppearance: YapKeyboardThemeAppearance = YapKeyboardThemeAppearance.defaultAppearance,
        blendWithBottomDock: Bool = true,
        glideTrailColor: YapGlideTrailColor = .themeAccent,
        dictionaryResetGeneration: Int = 0,
        dictionaryResetAt: Date? = nil
    ) {
        self.autoCapitalization = autoCapitalization
        self.autoCorrection = autoCorrection
        self.checkSpelling = checkSpelling
        self.predictiveTextBar = predictiveTextBar
        self.enableCapsLock = enableCapsLock
        self.smartPunctuation = smartPunctuation
        self.periodShortcut = periodShortcut
        self.adaptiveHitboxes = adaptiveHitboxes
        self.keyboardClicks = keyboardClicks
        self.hapticFeedbackEnabled = hapticFeedbackEnabled
        self.hapticKeyPress = hapticKeyPress
        self.hapticModifiers = hapticModifiers
        self.hapticTrackpad = hapticTrackpad
        self.keyPressCallouts = keyPressCallouts
        self.spacebarTrackpad = spacebarTrackpad
        self.longPressAlternates = longPressAlternates
        self.slideChords = slideChords
        self.glideTyping = glideTyping
        self.gboardGestures = gboardGestures
        self.defaultDeckMode = defaultDeckMode
        self.autoListenOnKeyboardOpen = autoListenOnKeyboardOpen
        self.showToolbarExtras = showToolbarExtras
        self.autoReturnToLetters = autoReturnToLetters
        self.themeID = themeID
        self.themeAppearance = themeAppearance
        self.blendWithBottomDock = blendWithBottomDock
        self.glideTrailColor = glideTrailColor
        self.dictionaryResetGeneration = dictionaryResetGeneration
        self.dictionaryResetAt = dictionaryResetAt
    }

    public init(from decoder: Decoder) throws {
        // Not even a keyed container: the defaults, rather than no preferences at all.
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            self = Self.default
            return
        }
        let d = Self.default
        func flag(_ key: CodingKeys, _ fallback: Bool) -> Bool {
            (try? c.decodeIfPresent(Bool.self, forKey: key)) ?? fallback
        }
        autoCapitalization = flag(.autoCapitalization, d.autoCapitalization)
        autoCorrection = flag(.autoCorrection, d.autoCorrection)
        checkSpelling = flag(.checkSpelling, d.checkSpelling)
        predictiveTextBar = flag(.predictiveTextBar, d.predictiveTextBar)
        enableCapsLock = flag(.enableCapsLock, d.enableCapsLock)
        smartPunctuation = flag(.smartPunctuation, d.smartPunctuation)
        periodShortcut = flag(.periodShortcut, d.periodShortcut)
        adaptiveHitboxes = flag(.adaptiveHitboxes, d.adaptiveHitboxes)
        keyboardClicks = flag(.keyboardClicks, d.keyboardClicks)
        hapticFeedbackEnabled = flag(.hapticFeedbackEnabled, d.hapticFeedbackEnabled)
        hapticKeyPress = flag(.hapticKeyPress, d.hapticKeyPress)
        hapticModifiers = flag(.hapticModifiers, d.hapticModifiers)
        hapticTrackpad = flag(.hapticTrackpad, d.hapticTrackpad)
        keyPressCallouts = flag(.keyPressCallouts, d.keyPressCallouts)
        spacebarTrackpad = flag(.spacebarTrackpad, d.spacebarTrackpad)
        longPressAlternates = flag(.longPressAlternates, d.longPressAlternates)
        slideChords = flag(.slideChords, d.slideChords)
        // Added after Build 10. Preferences saved before then have neither key: both are on.
        glideTyping = flag(.glideTyping, d.glideTyping)
        gboardGestures = flag(.gboardGestures, d.gboardGestures)
        // A deck this build does not know reads as the default one.
        defaultDeckMode = (try? c.decodeIfPresent(YapKeyboardDeckMode.self, forKey: .defaultDeckMode)) ?? d.defaultDeckMode
        autoListenOnKeyboardOpen = flag(.autoListenOnKeyboardOpen, d.autoListenOnKeyboardOpen)
        showToolbarExtras = flag(.showToolbarExtras, d.showToolbarExtras)
        autoReturnToLetters = flag(.autoReturnToLetters, d.autoReturnToLetters)
        // Saved before there were themes, or by a build with one this build does not have:
        // System Glass, following the field.
        themeID = (try? c.decodeIfPresent(YapKeyboardThemeID.self, forKey: .themeID)) ?? d.themeID
        themeAppearance = (try? c.decodeIfPresent(YapKeyboardThemeAppearance.self, forKey: .themeAppearance))
            ?? d.themeAppearance
        // Added in Build 12: on for everyone who has never seen the switch.
        blendWithBottomDock = flag(.blendWithBottomDock, d.blendWithBottomDock)
        // Added after it: the theme's own color, which is what the trail always had.
        glideTrailColor = (try? c.decodeIfPresent(YapGlideTrailColor.self, forKey: .glideTrailColor)) ?? d.glideTrailColor
        dictionaryResetGeneration = max(
            0,
            (try? c.decodeIfPresent(Int.self, forKey: .dictionaryResetGeneration)) ?? d.dictionaryResetGeneration
        )
        dictionaryResetAt = (try? c.decodeIfPresent(Date.self, forKey: .dictionaryResetAt)) ?? nil
    }

    // MARK: - What Is Really In Effect

    public var effectiveKeyPressHaptics: Bool { hapticFeedbackEnabled && hapticKeyPress }
    public var effectiveModifierHaptics: Bool { hapticFeedbackEnabled && hapticModifiers }
    public var effectiveTrackpadHaptics: Bool { hapticFeedbackEnabled && hapticTrackpad }

    /// Whether any haptic is felt at all.
    public var hasAnyHaptics: Bool {
        effectiveKeyPressHaptics || effectiveModifierHaptics || effectiveTrackpadHaptics
    }

    // MARK: - Resets

    /// "Reset Keyboard Dictionary": the same settings, with the generation moved on so the
    /// keyboard forgets the words and suppressions it has learned.
    public func resettingDictionary(now: Date = Date()) -> YapKeyboardPreferences {
        var next = self
        next.dictionaryResetGeneration = dictionaryResetGeneration + 1
        next.dictionaryResetAt = now
        return next
    }

    /// "Reset Keyboard Settings": every setting back to its default. What the keyboard has
    /// learned is left alone, so the generation and its date carry over.
    public func resettingSettings() -> YapKeyboardPreferences {
        var next = Self.default
        next.dictionaryResetGeneration = dictionaryResetGeneration
        next.dictionaryResetAt = dictionaryResetAt
        return next
    }

    /// Whether every setting is at its default, whatever has been reset.
    public var isAtDefaults: Bool {
        resettingSettings() == self
    }
}
