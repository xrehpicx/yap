import Foundation

/// The user's keyboard settings, as the keyboard surface reads them while it runs.
///
/// A plain value with Apple's own defaults, so the surface never reaches into a store. The
/// host builds one from what the user chose in Settings → Keyboard and hands it to
/// `YapKeyboardTypingSession.settings`:
///
///     session.settings = YapKeyboardRuntimeSettings(preferences: store.loadKeyboardPreferences())
///
/// Each of the 31 settings in `YapKeyboardPreferences` has a field of its own here, and
/// `init(preferences:)` copies it as it was set: nothing is folded into anything else. What
/// the Customization Studio changes comes along whole, as `customization`, and how the keys feel
/// as `haptics`. It lives in YapCore, next to the preferences, so that mapping is unit tested; the
/// keyboard extension and the in-app sandbox both read it from there.
///
/// The haptic switches are four of them: the master switch and the three kinds it stands over. What
/// is felt is `effectiveKeyPressHaptics`, `effectiveModifierHaptics` and
/// `effectiveTrackpadHaptics`, and those are what the feedback code asks.
///
/// The field's own traits still apply on top: a setting can switch a behavior off, never
/// on where the field forbids it.
public struct YapKeyboardRuntimeSettings: Equatable, Sendable {
    // MARK: Typing

    /// Capitalize the first word of a sentence.
    public var autoCapitalization: Bool
    /// Replace a likely typo when Space or punctuation follows it.
    public var autoCorrection: Bool
    /// Let the spell checker's guesses drive a replacement.
    public var checkSpelling: Bool
    /// Show the three QuickType slots above the keys.
    public var predictiveBar: Bool
    /// A double tap on Shift locks capitals.
    public var enableCapsLock: Bool
    /// Curly quotes for straight ones, and a dash for two hyphens.
    public var smartPunctuation: Bool
    /// A double tap on Space types a period and a space.
    public var doubleSpacePeriod: Bool
    /// Lean the edges between keys toward the letter likely to come next.
    public var adaptiveHitboxes: Bool
    /// Finish sentences with what was heard and dictated lately:
    /// `YapSentencePredictionEngine.useAmbientContextForPredictions`.
    public var useAmbientContextForPredictions: Bool
    /// Offer what to say next right after a message was sent: `YapFollowUpModel`.
    public var suggestsFollowUps: Bool

    // MARK: Touch, sound and feedback

    /// Play the system key click.
    public var keyboardClicks: Bool
    /// The master switch for the three haptics below. Off, none of them is felt, and each
    /// still says what the user chose for it.
    public var hapticFeedbackEnabled: Bool
    /// A light tap for letters and Space, when `hapticFeedbackEnabled` is on.
    public var keyPressHaptics: Bool
    /// A tap for Shift, Delete, 123, Return, Globe and the microphone, when
    /// `hapticFeedbackEnabled` is on.
    public var modifierHaptics: Bool
    /// Taps while the space bar moves the cursor or an alternate is picked, when
    /// `hapticFeedbackEnabled` is on.
    public var trackpadHaptics: Bool
    /// Show the magnified letter above a pressed key.
    public var keyCallouts: Bool
    /// Touch and hold Space to move the cursor.
    public var spacebarTrackpad: Bool
    /// Touch and hold a key for its accents and alternates.
    public var longPressAlternates: Bool
    /// Hold 123 or Shift, slide to a key and let go: one symbol or capital, then back.
    public var slideChords: Bool
    /// Slide from letter to letter to type a whole word.
    public var glideTyping: Bool
    /// Slide along Space to move the cursor at once, and left from Delete to take out
    /// whole words.
    public var gboardGestures: Bool
    /// How little of a slide left from Delete takes out a word, from 0.4 to 2:
    /// `YapTouchGestureOptions` and `YapReedGestureArbiter` have the same number.
    public var backspaceSwipeSensitivity: Double {
        didSet { backspaceSwipeSensitivity = YapBackspaceSwipe.clamped(backspaceSwipeSensitivity) }
    }
    /// Holding Space opens the Lens, `YapHoldSpaceCanvasEngine`, and not the plain trackpad.
    public var holdSpaceLens: Bool
    /// What a drag from Delete or along Space looks like. `nil` goes by the theme. Ask
    /// `effectiveStyle` what to draw: never this alone, which may show text.
    public var dragAnimationStyle: YapDragAnimationStyle?

    // MARK: Layout

    /// Go back from 123 to the letters after Space, Return or an apostrophe.
    public var autoReturnToLetters: Bool
    /// Open on the letter keys instead of the voice deck.
    public var defaultToABC: Bool

    // MARK: Voice and the bar

    /// Start listening when the keyboard appears and the voice bridge is warm.
    public var autoListenOnOpen: Bool
    /// Show Catch-Up and Snippets on the keyboard's bar.
    public var showToolbarExtras: Bool

    // MARK: Theme

    /// What the letter keys look like.
    public var themeID: YapKeyboardThemeID
    /// Whether the theme follows the field between Light and Dark or is held to one.
    public var themeAppearance: YapKeyboardThemeAppearance
    /// The theme's background fades out above the system's strip under the keyboard.
    public var blendWithBottomDock: Bool
    /// The color of the trail behind a gliding finger.
    public var glideTrailColor: YapGlideTrailColor

    // MARK: Customization Studio

    public var customization: YapKeyboardCustomization

    // MARK: Haptic feel

    /// How the keys and a swipe feel where they are felt at all. Ask
    /// `YapKeyboardTheme.resolvedHaptics(for:settings:profile:conditions:)` what to play.
    public var haptics: YapKeyboardHapticCustomization

    public init(
        autoCapitalization: Bool = true,
        autoCorrection: Bool = true,
        checkSpelling: Bool = true,
        predictiveBar: Bool = true,
        enableCapsLock: Bool = true,
        smartPunctuation: Bool = true,
        doubleSpacePeriod: Bool = true,
        adaptiveHitboxes: Bool = true,
        useAmbientContextForPredictions: Bool = true,
        suggestsFollowUps: Bool = true,
        keyboardClicks: Bool = true,
        hapticFeedbackEnabled: Bool = true,
        keyPressHaptics: Bool = true,
        modifierHaptics: Bool = true,
        trackpadHaptics: Bool = true,
        keyCallouts: Bool = true,
        spacebarTrackpad: Bool = true,
        longPressAlternates: Bool = true,
        slideChords: Bool = true,
        glideTyping: Bool = true,
        gboardGestures: Bool = true,
        backspaceSwipeSensitivity: Double = YapBackspaceSwipe.defaultSensitivity,
        holdSpaceLens: Bool = true,
        dragAnimationStyle: YapDragAnimationStyle? = nil,
        autoReturnToLetters: Bool = true,
        defaultToABC: Bool = true,
        autoListenOnOpen: Bool = true,
        showToolbarExtras: Bool = true,
        themeID: YapKeyboardThemeID = YapKeyboardThemeID.defaultTheme,
        themeAppearance: YapKeyboardThemeAppearance = YapKeyboardThemeAppearance.defaultAppearance,
        blendWithBottomDock: Bool = true,
        glideTrailColor: YapGlideTrailColor = .themeAccent,
        customization: YapKeyboardCustomization = .default,
        haptics: YapKeyboardHapticCustomization = .default
    ) {
        self.autoCapitalization = autoCapitalization
        self.autoCorrection = autoCorrection
        self.checkSpelling = checkSpelling
        self.predictiveBar = predictiveBar
        self.enableCapsLock = enableCapsLock
        self.smartPunctuation = smartPunctuation
        self.doubleSpacePeriod = doubleSpacePeriod
        self.adaptiveHitboxes = adaptiveHitboxes
        self.useAmbientContextForPredictions = useAmbientContextForPredictions
        self.suggestsFollowUps = suggestsFollowUps
        self.keyboardClicks = keyboardClicks
        self.hapticFeedbackEnabled = hapticFeedbackEnabled
        self.keyPressHaptics = keyPressHaptics
        self.modifierHaptics = modifierHaptics
        self.trackpadHaptics = trackpadHaptics
        self.keyCallouts = keyCallouts
        self.spacebarTrackpad = spacebarTrackpad
        self.longPressAlternates = longPressAlternates
        self.slideChords = slideChords
        self.glideTyping = glideTyping
        self.gboardGestures = gboardGestures
        self.backspaceSwipeSensitivity = YapBackspaceSwipe.clamped(backspaceSwipeSensitivity)
        self.holdSpaceLens = holdSpaceLens
        self.dragAnimationStyle = dragAnimationStyle
        self.autoReturnToLetters = autoReturnToLetters
        self.defaultToABC = defaultToABC
        self.autoListenOnOpen = autoListenOnOpen
        self.showToolbarExtras = showToolbarExtras
        self.themeID = themeID
        self.themeAppearance = themeAppearance
        self.blendWithBottomDock = blendWithBottomDock
        self.glideTrailColor = glideTrailColor
        self.customization = customization
        self.haptics = haptics
    }

    public static let `default` = YapKeyboardRuntimeSettings()

    // MARK: What is felt

    /// Letters and Space are felt: the master switch and their own are both on.
    public var effectiveKeyPressHaptics: Bool { hapticFeedbackEnabled && keyPressHaptics }
    /// Shift, Delete, 123, Return, Globe and the microphone are felt.
    public var effectiveModifierHaptics: Bool { hapticFeedbackEnabled && modifierHaptics }
    /// The trackpad and the alternates are felt.
    public var effectiveTrackpadHaptics: Bool { hapticFeedbackEnabled && trackpadHaptics }

    // MARK: What is drawn

    /// The theme as it is drawn for a field, in its Light or its Dark.
    ///
    /// - Parameters:
    ///   - field: the field's `keyboardAppearance`.
    ///   - fallbackIsDark: the system's scheme, for a field that says nothing.
    public func themeVariant(field: YapKeyboardAppearanceMode, fallbackIsDark: Bool) -> YapKeyboardThemeVariant {
        YapKeyboardTheme.variant(themeID, appearance: themeAppearance, field: field, fallbackIsDark: fallbackIsDark)
    }
}

// MARK: - From the User's Preferences

public extension YapKeyboardRuntimeSettings {
    /// What the keyboard does for these preferences: every setting on Settings → Keyboard,
    /// one for one, 32 settings into 32 fields.
    ///
    ///   Typing & Autocorrect      autoCapitalization, autoCorrection, checkSpelling,
    ///                             predictiveTextBar, enableCapsLock, smartPunctuation,
    ///                             periodShortcut, adaptiveHitboxes,
    ///                             useAmbientContextForPredictions, suggestsFollowUps
    ///   Touch, Sound & Feedback   keyboardClicks, hapticFeedbackEnabled, hapticKeyPress,
    ///                             hapticModifiers, hapticTrackpad, keyPressCallouts,
    ///                             spacebarTrackpad, longPressAlternates, slideChords,
    ///                             glideTyping, gboardGestures, backspaceSwipeSensitivity,
    ///                             holdSpaceLens, dragAnimationStyle
    ///   Voice & Layout            defaultDeckMode, autoListenOnKeyboardOpen,
    ///                             showToolbarExtras, autoReturnToLetters
    ///   Theme                     themeID, themeAppearance, blendWithBottomDock,
    ///                             glideTrailColor
    ///
    /// Each haptic is copied as its own switch stands, whatever the master switch says, so
    /// turning the master switch back on brings back exactly what was chosen. What is felt
    /// meanwhile is `effectiveKeyPressHaptics` and its two neighbors.
    init(preferences: YapKeyboardPreferences) {
        self.init(
            autoCapitalization: preferences.autoCapitalization,
            autoCorrection: preferences.autoCorrection,
            checkSpelling: preferences.checkSpelling,
            predictiveBar: preferences.predictiveTextBar,
            enableCapsLock: preferences.enableCapsLock,
            smartPunctuation: preferences.smartPunctuation,
            doubleSpacePeriod: preferences.periodShortcut,
            adaptiveHitboxes: preferences.adaptiveHitboxes,
            useAmbientContextForPredictions: preferences.useAmbientContextForPredictions,
            suggestsFollowUps: preferences.suggestsFollowUps,
            keyboardClicks: preferences.keyboardClicks,
            hapticFeedbackEnabled: preferences.hapticFeedbackEnabled,
            keyPressHaptics: preferences.hapticKeyPress,
            modifierHaptics: preferences.hapticModifiers,
            trackpadHaptics: preferences.hapticTrackpad,
            keyCallouts: preferences.keyPressCallouts,
            spacebarTrackpad: preferences.spacebarTrackpad,
            longPressAlternates: preferences.longPressAlternates,
            slideChords: preferences.slideChords,
            glideTyping: preferences.glideTyping,
            gboardGestures: preferences.gboardGestures,
            backspaceSwipeSensitivity: preferences.backspaceSwipeSensitivity,
            holdSpaceLens: preferences.holdSpaceLens,
            dragAnimationStyle: preferences.dragAnimationStyle,
            autoReturnToLetters: preferences.autoReturnToLetters,
            defaultToABC: preferences.defaultDeckMode == .abc,
            autoListenOnOpen: preferences.autoListenOnKeyboardOpen,
            showToolbarExtras: preferences.showToolbarExtras,
            themeID: preferences.themeID,
            themeAppearance: preferences.themeAppearance,
            blendWithBottomDock: preferences.blendWithBottomDock,
            glideTrailColor: preferences.glideTrailColor,
            customization: preferences.customization,
            haptics: preferences.haptics
        )
    }
}

/// What a keyboard that is already on screen does with preferences that just arrived.
///
/// The settings always follow. Two things are done once, when they change, and not every
/// time the same preferences are read again: the deck the keyboard opens on, and
/// forgetting what it has learned.
public struct YapKeyboardPreferenceUpdate: Equatable, Sendable {
    public var settings: YapKeyboardRuntimeSettings
    /// "Default Deck" was changed: show that deck now. `nil` leaves the keyboard on the
    /// deck the user is on.
    public var switchesToABC: Bool?
    /// "Reset Keyboard Dictionary" was used since the keyboard last looked.
    public var forgetsLearning: Bool

    public init(settings: YapKeyboardRuntimeSettings, switchesToABC: Bool? = nil, forgetsLearning: Bool = false) {
        self.settings = settings
        self.switchesToABC = switchesToABC
        self.forgetsLearning = forgetsLearning
    }

    /// - Parameters:
    ///   - previous: the preferences the keyboard last acted on; `nil` the first time, when
    ///     the session was just built from `current` and there is nothing to change.
    public static func resolve(
        from previous: YapKeyboardPreferences?,
        to current: YapKeyboardPreferences
    ) -> YapKeyboardPreferenceUpdate {
        let settings = YapKeyboardRuntimeSettings(preferences: current)
        guard let previous else { return YapKeyboardPreferenceUpdate(settings: settings) }
        return YapKeyboardPreferenceUpdate(
            settings: settings,
            switchesToABC: previous.defaultDeckMode != current.defaultDeckMode
                ? current.defaultDeckMode == .abc
                : nil,
            forgetsLearning: current.dictionaryResetGeneration > previous.dictionaryResetGeneration
        )
    }
}
