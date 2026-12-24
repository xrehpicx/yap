import CoreGraphics
import Foundation

/// Which keyboard Yap Keyboard is: chosen in Settings → Keyboard, never on the keyboard
/// itself. Neither has a key that switches to the other.
public enum YapKeyboardDeckMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Native Keyboard, the default: the full letter keyboard, with a push-to-talk
    /// microphone on the bar. Stored as `abc`, the name it had when it was a deck of the
    /// voice keyboard.
    case abc
    /// Voice-Only: the dictation pad over one row of keys.
    case voice

    public var id: String { rawValue }

    /// The mode a keyboard is in until the user chooses otherwise.
    public static let defaultMode: YapKeyboardDeckMode = .abc

    /// Native Keyboard is out of beta and is now the default.
    public var isBeta: Bool {
        false
    }

    /// The name without any beta mark.
    public var baseTitle: String {
        switch self {
        case .abc: return "Native Keyboard"
        case .voice: return "Voice-Only"
        }
    }

    /// As it is listed in Settings → Keyboard.
    public var displayTitle: String {
        isBeta ? "\(baseTitle) (Beta)" : baseTitle
    }

    /// The short name, for a segmented picker.
    public var shortTitle: String {
        switch self {
        case .abc: return "Native"
        case .voice: return "Voice"
        }
    }

    /// One line under the name in Settings → Keyboard.
    public var summary: String {
        switch self {
        case .abc: return "A full letter keyboard. Hold the microphone over the keys to talk; they stay on screen."
        case .voice: return "A dictation pad with Space, Return, Delete and quick punctuation."
        }
    }

    /// The keyboard has a key that switches to the other mode. Never: the mode is a setting.
    public static let hasInKeyboardModeToggle = false
}

/// How far a finger slides left from Delete for each word, as the user has set it: one number
/// for the full deck and for Reed.
public enum YapBackspaceSwipe {
    public static let defaultSensitivity = 1.0
    public static let sensitivityRange: ClosedRange<Double> = 0.4...2.0

    /// Brought into the range. What is not a number is the default.
    public static func clamped(_ sensitivity: Double) -> Double {
        guard sensitivity.isFinite else { return defaultSensitivity }
        return min(max(sensitivity, sensitivityRange.lowerBound), sensitivityRange.upperBound)
    }

    /// `distance` as it is at this sensitivity: itself at 1, half of it at 2, and five thirds
    /// at 0.5. It grows by less than it shrinks, or a word would take more room than there is
    /// between Delete and the other side of an iPhone.
    static func scaled(_ distance: CGFloat, by sensitivity: Double) -> CGFloat {
        let sensitivity = clamped(sensitivity)
        guard sensitivity < 1 else { return distance / CGFloat(sensitivity) }
        let extra = (1 - sensitivity) * 4 / 3
        return distance * CGFloat(1 + extra)
    }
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
    /// Finish sentences with what was heard in Ambient Listening and dictated lately.
    public var useAmbientContextForPredictions: Bool
    /// Offer what to say next right after a message was sent.
    public var suggestsFollowUps: Bool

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
    /// How little of a slide to the left from Delete takes out a word: 1 is Yap's own, under
    /// it the finger goes further for each word, over it less far. From 0.4 to 2.
    public var backspaceSwipeSensitivity: Double {
        didSet { backspaceSwipeSensitivity = YapBackspaceSwipe.clamped(backspaceSwipeSensitivity) }
    }
    /// Holding Space opens a lens over the keys with the text round the cursor in it. Off, it is
    /// the plain trackpad.
    public var holdSpaceLens: Bool
    /// What is drawn while a finger drags from Delete or along Space. `nil` goes by the theme:
    /// `YapDragAnimationStyle.themeDefault(isBlankGlass:)`.
    public var dragAnimationStyle: YapDragAnimationStyle?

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

    // MARK: - Customization Studio

    /// Keycaps, layouts, the bar, gestures, sound, fields and voice: one value with a default
    /// of its own, not one of the settings counted below. Saved only once something in it was
    /// changed, so what a keyboard nobody customized saves is what it always was.
    public var customization: YapKeyboardCustomization

    /// How the keys and a swipe feel: with the theme, or the user's own way. Like
    /// `customization`, one value that is saved only once it was changed.
    public var haptics: YapKeyboardHapticCustomization

    // MARK: - Dictionary Reset

    /// Goes up by one each time "Reset Keyboard Dictionary" is used. The keyboard keeps the
    /// number it last acted on and forgets what it has learned when this one is ahead.
    public var dictionaryResetGeneration: Int
    /// When that last happened.
    public var dictionaryResetAt: Date?

    /// How many of the fields above are settings the user sees in Settings → Keyboard. The
    /// studio's `customization`, `haptics` and the two that follow the dictionary reset are not.
    public static let userConfigurableCount = 32

    public init(
        autoCapitalization: Bool = true,
        autoCorrection: Bool = true,
        checkSpelling: Bool = true,
        predictiveTextBar: Bool = true,
        enableCapsLock: Bool = true,
        smartPunctuation: Bool = true,
        periodShortcut: Bool = true,
        adaptiveHitboxes: Bool = true,
        useAmbientContextForPredictions: Bool = true,
        suggestsFollowUps: Bool = true,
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
        backspaceSwipeSensitivity: Double = YapBackspaceSwipe.defaultSensitivity,
        holdSpaceLens: Bool = true,
        dragAnimationStyle: YapDragAnimationStyle? = nil,
        defaultDeckMode: YapKeyboardDeckMode = YapKeyboardDeckMode.defaultMode,
        autoListenOnKeyboardOpen: Bool = true,
        showToolbarExtras: Bool = true,
        autoReturnToLetters: Bool = true,
        themeID: YapKeyboardThemeID = YapKeyboardThemeID.defaultTheme,
        themeAppearance: YapKeyboardThemeAppearance = YapKeyboardThemeAppearance.defaultAppearance,
        blendWithBottomDock: Bool = true,
        glideTrailColor: YapGlideTrailColor = .themeAccent,
        customization: YapKeyboardCustomization = .default,
        haptics: YapKeyboardHapticCustomization = .default,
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
        self.useAmbientContextForPredictions = useAmbientContextForPredictions
        self.suggestsFollowUps = suggestsFollowUps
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
        // Observers do not run in an initializer.
        self.backspaceSwipeSensitivity = YapBackspaceSwipe.clamped(backspaceSwipeSensitivity)
        self.holdSpaceLens = holdSpaceLens
        self.dragAnimationStyle = dragAnimationStyle
        self.defaultDeckMode = defaultDeckMode
        self.autoListenOnKeyboardOpen = autoListenOnKeyboardOpen
        self.showToolbarExtras = showToolbarExtras
        self.autoReturnToLetters = autoReturnToLetters
        self.themeID = themeID
        self.themeAppearance = themeAppearance
        self.blendWithBottomDock = blendWithBottomDock
        self.glideTrailColor = glideTrailColor
        self.customization = customization
        self.haptics = haptics
        self.dictionaryResetGeneration = dictionaryResetGeneration
        self.dictionaryResetAt = dictionaryResetAt
    }

    /// How "whatever suits the theme" is written.
    private static let themeDragAnimation = "theme"

    private enum CodingKeys: String, CodingKey {
        case autoCapitalization
        case autoCorrection
        case checkSpelling
        case predictiveTextBar
        case enableCapsLock
        case smartPunctuation
        case periodShortcut
        case adaptiveHitboxes
        case useAmbientContextForPredictions
        case suggestsFollowUps
        case keyboardClicks
        case hapticFeedbackEnabled
        case hapticKeyPress
        case hapticModifiers
        case hapticTrackpad
        case keyPressCallouts
        case spacebarTrackpad
        case longPressAlternates
        case slideChords
        case glideTyping
        case gboardGestures
        case backspaceSwipeSensitivity
        case holdSpaceLens
        case dragAnimationStyle
        case defaultDeckMode
        case autoListenOnKeyboardOpen
        case showToolbarExtras
        case autoReturnToLetters
        case themeID
        case themeAppearance
        case blendWithBottomDock
        case glideTrailColor
        case customization
        case haptics
        case dictionaryResetGeneration
        case dictionaryResetAt
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(autoCapitalization, forKey: .autoCapitalization)
        try c.encode(autoCorrection, forKey: .autoCorrection)
        try c.encode(checkSpelling, forKey: .checkSpelling)
        try c.encode(predictiveTextBar, forKey: .predictiveTextBar)
        try c.encode(enableCapsLock, forKey: .enableCapsLock)
        try c.encode(smartPunctuation, forKey: .smartPunctuation)
        try c.encode(periodShortcut, forKey: .periodShortcut)
        try c.encode(adaptiveHitboxes, forKey: .adaptiveHitboxes)
        try c.encode(useAmbientContextForPredictions, forKey: .useAmbientContextForPredictions)
        try c.encode(suggestsFollowUps, forKey: .suggestsFollowUps)
        try c.encode(keyboardClicks, forKey: .keyboardClicks)
        try c.encode(hapticFeedbackEnabled, forKey: .hapticFeedbackEnabled)
        try c.encode(hapticKeyPress, forKey: .hapticKeyPress)
        try c.encode(hapticModifiers, forKey: .hapticModifiers)
        try c.encode(hapticTrackpad, forKey: .hapticTrackpad)
        try c.encode(keyPressCallouts, forKey: .keyPressCallouts)
        try c.encode(spacebarTrackpad, forKey: .spacebarTrackpad)
        try c.encode(longPressAlternates, forKey: .longPressAlternates)
        try c.encode(slideChords, forKey: .slideChords)
        try c.encode(glideTyping, forKey: .glideTyping)
        try c.encode(gboardGestures, forKey: .gboardGestures)
        try c.encode(backspaceSwipeSensitivity, forKey: .backspaceSwipeSensitivity)
        try c.encode(holdSpaceLens, forKey: .holdSpaceLens)
        try c.encode(dragAnimationStyle?.rawValue ?? Self.themeDragAnimation, forKey: .dragAnimationStyle)
        try c.encode(defaultDeckMode, forKey: .defaultDeckMode)
        try c.encode(autoListenOnKeyboardOpen, forKey: .autoListenOnKeyboardOpen)
        try c.encode(showToolbarExtras, forKey: .showToolbarExtras)
        try c.encode(autoReturnToLetters, forKey: .autoReturnToLetters)
        try c.encode(themeID, forKey: .themeID)
        try c.encode(themeAppearance, forKey: .themeAppearance)
        try c.encode(blendWithBottomDock, forKey: .blendWithBottomDock)
        try c.encode(glideTrailColor, forKey: .glideTrailColor)
        if customization != .default { try c.encode(customization, forKey: .customization) }
        if haptics != .default { try c.encode(haptics, forKey: .haptics) }
        try c.encode(dictionaryResetGeneration, forKey: .dictionaryResetGeneration)
        try c.encodeIfPresent(dictionaryResetAt, forKey: .dictionaryResetAt)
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
        // Added after Build 14: the distance it always was, and Ambient's words where Ambient
        // is used.
        backspaceSwipeSensitivity = YapBackspaceSwipe.clamped(
            (try? c.decodeIfPresent(Double.self, forKey: .backspaceSwipeSensitivity)) ?? d.backspaceSwipeSensitivity
        )
        useAmbientContextForPredictions = flag(.useAmbientContextForPredictions, d.useAmbientContextForPredictions)
        suggestsFollowUps = flag(.suggestsFollowUps, d.suggestsFollowUps)
        // Added after Build 15. A style this build does not know goes by the theme.
        holdSpaceLens = flag(.holdSpaceLens, d.holdSpaceLens)
        dragAnimationStyle = (try? c.decodeIfPresent(String.self, forKey: .dragAnimationStyle))
            .flatMap(YapDragAnimationStyle.init(rawValue:))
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
        // Added after Build 13: the keyboard as it was for everyone who has not customized it.
        customization = (try? c.decodeIfPresent(YapKeyboardCustomization.self, forKey: .customization)) ?? d.customization
        // Added after Build 19: the theme's own feel for everyone who has not set theirs.
        haptics = (try? c.decodeIfPresent(YapKeyboardHapticCustomization.self, forKey: .haptics)) ?? d.haptics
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
