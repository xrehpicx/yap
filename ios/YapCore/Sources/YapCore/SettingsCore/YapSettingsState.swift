import Foundation

// The settings Yap already saves (`YapSettings`, `YapKeyboardPreferences`) and the new ones that
// go with sets and presets, as one value for the registry to read and write.

/// What sets and presets add to the saved settings. Saved on its own, beside them. Its numbers are
/// always finite and in range, however they were set or read.
public struct YapSettingsTuning: Codable, Equatable, Sendable {
    public var overrides: YapSetOverrides
    /// The keyboard's feel, when `overrides.feelOverride` is `.custom`.
    public var customFeel: YapKeyboardFeelTuning?
    /// The preset a custom feel started from: what its fine-tune values are compared with, and go
    /// back to. `nil` is the deck's own.
    public var customFeelBase: YapKeyboardFeelPreset?
    /// The autocorrect preset last chosen. The values may have moved off it since.
    public var autocorrectBase: YapAutocorrectPreset
    public var autocorrectAggressiveness: Double {
        didSet { autocorrectAggressiveness = Self.unitValue(autocorrectAggressiveness) }
    }
    public var glideSensitivity: Double {
        didSet { glideSensitivity = Self.unitValue(glideSensitivity) }
    }
    public var glideTrailWidth: Double {
        didSet { glideTrailWidth = Self.trailWidth(glideTrailWidth) }
    }

    private static func unitValue(_ value: Double) -> Double {
        yapTuningValue(value, in: 0...1, fallback: 0.5)
    }

    private static func trailWidth(_ value: Double) -> Double {
        yapTuningValue(value, in: YapSettingsState.glideTrailWidthRange, fallback: 1)
    }

    public init(
        overrides: YapSetOverrides = .none,
        customFeel: YapKeyboardFeelTuning? = nil,
        customFeelBase: YapKeyboardFeelPreset? = nil,
        autocorrectBase: YapAutocorrectPreset = .standard,
        autocorrectAggressiveness: Double = 0.5,
        glideSensitivity: Double = 0.5,
        glideTrailWidth: Double = 1
    ) {
        self.overrides = overrides
        self.customFeel = customFeel
        self.customFeelBase = customFeelBase
        self.autocorrectBase = autocorrectBase
        self.autocorrectAggressiveness = Self.unitValue(autocorrectAggressiveness)
        self.glideSensitivity = Self.unitValue(glideSensitivity)
        self.glideTrailWidth = Self.trailWidth(glideTrailWidth)
    }

    /// One value that cannot be read is its default, and does not cost the others.
    public init(from decoder: Decoder) throws {
        self.init()
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        overrides = value(.overrides, overrides)
        customFeel = (try? c.decodeIfPresent(YapKeyboardFeelTuning.self, forKey: .customFeel)) ?? nil
        customFeelBase = (try? c.decodeIfPresent(YapKeyboardFeelPreset.self, forKey: .customFeelBase)) ?? nil
        autocorrectBase = value(.autocorrectBase, autocorrectBase)
        autocorrectAggressiveness = Self.unitValue(value(.autocorrectAggressiveness, autocorrectAggressiveness))
        glideSensitivity = Self.unitValue(value(.glideSensitivity, glideSensitivity))
        glideTrailWidth = Self.trailWidth(value(.glideTrailWidth, glideTrailWidth))
    }
}

/// Every setting in one value: load it, change it through its methods or the registry, and save
/// the three parts again.
///
/// The app and the keyboard go on reading `settings.soundPack` and `keyboard.themeID`, which are
/// kept at whatever is in effect. Change the deck, the sound pack, the theme and the presets here
/// and not in the parts, or the pieces that follow the deck will not.
public struct YapSettingsState: Equatable, Sendable {
    public var settings: YapSettings
    public var keyboard: YapKeyboardPreferences
    public private(set) var tuning: YapSettingsTuning

    public static let defaults = YapSettingsState(settings: YapSettings(), keyboard: .default, tuning: nil)

    /// - Parameter tuning: what was saved, or `nil` the first time, when it is worked out from the
    ///   other two so that nothing the user sees, hears or feels changes.
    public init(settings: YapSettings, keyboard: YapKeyboardPreferences, tuning saved: YapSettingsTuning?) {
        self.settings = settings
        self.keyboard = keyboard
        var tuning = saved ?? YapSettingsTuning()
        tuning.overrides = YapSetOverrides.migrating(
            saved: saved?.overrides, settings: settings, keyboard: keyboard)

        // A pack or theme chosen where sets are not known about, such as an older build, is a
        // choice like any other. An override this build cannot read is left for one that can.
        let effective = tuning.overrides.resolved(for: settings.hardwareDeckStyle)
        if settings.soundPack != effective.soundPack,
           tuning.overrides.soundPackOverride.map({ YapSoundPack(rawValue: $0) != nil }) ?? true {
            tuning.overrides.soundPackOverride = settings.soundPack.rawValue
        }
        if keyboard.themeID != effective.keyboardTheme,
           tuning.overrides.keyboardThemeOverride.map({ YapKeyboardThemeID(rawValue: $0) != nil }) ?? true {
            tuning.overrides.keyboardThemeOverride = keyboard.themeID.rawValue
        }

        // Custom with no values to go with it, or based on itself, means nothing.
        if tuning.customFeelBase == .custom { tuning.customFeelBase = nil }
        if tuning.overrides.feelOverride == .custom, tuning.customFeel == nil {
            tuning.overrides.feelOverride = tuning.customFeelBase
        }
        if tuning.autocorrectBase == .custom { tuning.autocorrectBase = .standard }
        self.tuning = tuning
        applySet()
    }

    // MARK: - Sets

    public var overrides: YapSetOverrides { tuning.overrides }

    /// The deck and its pieces as they are in effect.
    public var hardwareSet: YapHardwareSet { tuning.overrides.resolved(for: settings.hardwareDeckStyle) }

    /// Changes the deck, and with it the pieces that follow it.
    public mutating func selectDeck(_ deck: YapHardwareDeckStyle) {
        settings.hardwareDeckStyle = deck
        applySet()
    }

    /// `nil` matches the deck.
    public mutating func selectSoundPack(_ pack: YapSoundPack?) {
        selectSoundPackID(pack?.rawValue)
    }

    /// `nil` matches the deck.
    public mutating func selectKeyboardTheme(_ theme: YapKeyboardThemeID?) {
        selectKeyboardThemeID(theme?.rawValue)
    }

    /// The same by ID, for the registry: one this build cannot read is put back as it was saved.
    mutating func selectSoundPackID(_ id: String?) {
        tuning.overrides.soundPackOverride = id
        applySet()
    }

    mutating func selectKeyboardThemeID(_ id: String?) {
        tuning.overrides.keyboardThemeOverride = id
        applySet()
    }

    /// `nil` matches the deck. `.custom` is not a choice, and changes nothing.
    public mutating func selectFeel(_ preset: YapKeyboardFeelPreset?) {
        guard preset != .custom else { return }
        tuning.overrides.feelOverride = preset
        applySet()
    }

    /// Every piece follows the deck again.
    public mutating func matchDeck() {
        tuning.overrides.matchDeck()
        applySet()
    }

    /// Brings what the app and the keyboard read into line with the set.
    private mutating func applySet() {
        if tuning.overrides.feelOverride == .custom {
            settleFeel()
        } else {
            tuning.customFeel = nil
            tuning.customFeelBase = nil
        }
        let effective = hardwareSet
        settings.soundPack = effective.soundPack
        keyboard.themeID = effective.keyboardTheme
    }

    // MARK: - Feel

    /// The preset last chosen, whatever has been fine-tuned since. `nil` is the deck's.
    public var chosenFeel: YapKeyboardFeelPreset? {
        tuning.overrides.feelOverride == .custom ? tuning.customFeelBase : tuning.overrides.feelOverride
    }

    /// What the fine-tune values are compared with, and go back to.
    var chosenFeelTuning: YapKeyboardFeelTuning {
        let preset = chosenFeel ?? YapHardwareSet.companion(for: settings.hardwareDeckStyle).feelPreset
        return preset.tuning ?? .balanced
    }

    /// What the keyboard feels like. Moving a value off the chosen preset detaches the feel from
    /// the deck; moving it back undoes that.
    public var feelTuning: YapKeyboardFeelTuning {
        get {
            tuning.overrides.feelOverride == .custom ? tuning.customFeel ?? chosenFeelTuning : chosenFeelTuning
        }
        set {
            tuning.customFeelBase = chosenFeel
            tuning.customFeel = newValue
            tuning.overrides.feelOverride = .custom
            settleFeel()
        }
    }

    /// Haptic Strength, which is a part of the feel. The keyboard reads the same value with
    /// `YapSharedStore.loadHapticStrength`; it is saved nowhere else.
    public var hapticStrength: YapKeyboardHapticProfile {
        get { feelTuning.hapticProfile }
        set { feelTuning.hapticProfile = newValue }
    }

    /// Whether it was moved off what the chosen feel, or the deck's, brings along.
    public var isHapticStrengthChanged: Bool { hapticStrength != chosenFeelTuning.hapticProfile }

    public mutating func resetHapticStrength() { hapticStrength = chosenFeelTuning.hapticProfile }

    /// Custom values that are a preset's are that preset, and not custom. The one they started
    /// from comes first: moving a value back leaves the feel following the deck if it was.
    private mutating func settleFeel() {
        guard let custom = tuning.customFeel else { return }
        if custom == chosenFeelTuning {
            tuning.overrides.feelOverride = tuning.customFeelBase
        } else {
            let preset = YapKeyboardFeelPreset.resolvedPreset(from: custom)
            guard preset != .custom else { return }
            tuning.overrides.feelOverride = preset
        }
        tuning.customFeel = nil
        tuning.customFeelBase = nil
    }

    /// What to show: `.custom` as soon as a value is off every preset.
    public var feelPreset: YapKeyboardFeelPreset { .resolvedPreset(from: feelTuning) }

    // MARK: - Autocorrect

    /// Auto-capitalization and the double-space period are the keyboard's own settings; the other
    /// two are new.
    public var autocorrectTuning: YapAutocorrectTuning {
        get {
            YapAutocorrectTuning(
                aggressiveness: tuning.autocorrectAggressiveness,
                autoCapitalization: keyboard.autoCapitalization,
                doubleSpacePeriod: keyboard.periodShortcut,
                glideSensitivity: tuning.glideSensitivity)
        }
        set {
            tuning.autocorrectAggressiveness = newValue.aggressiveness
            keyboard.autoCapitalization = newValue.autoCapitalization
            keyboard.periodShortcut = newValue.doubleSpacePeriod
            tuning.glideSensitivity = newValue.glideSensitivity
        }
    }

    /// The preset the values are, or the one last chosen when they are off every preset.
    public var chosenAutocorrect: YapAutocorrectPreset {
        autocorrectPreset == .custom ? tuning.autocorrectBase : autocorrectPreset
    }

    /// What the fine-tune values are compared with, and go back to.
    var chosenAutocorrectTuning: YapAutocorrectTuning { chosenAutocorrect.tuning ?? .standard }

    /// `.custom` is not a choice, and changes nothing.
    public mutating func selectAutocorrect(_ preset: YapAutocorrectPreset) {
        guard let values = preset.tuning else { return }
        tuning.autocorrectBase = preset
        autocorrectTuning = values
    }

    /// What to show: `.custom` as soon as a value is off every preset.
    public var autocorrectPreset: YapAutocorrectPreset { .resolvedPreset(from: autocorrectTuning) }

    // MARK: - Glide Trail

    public static let glideTrailWidthRange = 0.5...2.0

    /// The width of the trail a slide leaves. 1 is today's.
    public var glideTrailWidth: Double {
        get { tuning.glideTrailWidth }
        set { tuning.glideTrailWidth = newValue }
    }
}
