import Foundation

// How the keys and a swipe feel, as plain values: what a key press is, what a finger sliding
// from letter to letter is, and the presets that set both. Nothing here plays anything, and
// nothing here knows what was typed.

// MARK: - Click Typing

/// What pressing a key feels like. Every number is held to its range, wherever it comes from.
public struct ClickHapticSpec: Codable, Equatable, Hashable, Sendable {
    public static let strengthRange = 0.0...1.0
    public static let weightRange = 0.5...1.5

    /// A plain, clear tap.
    public static let `default` = ClickHapticSpec(intensity: 0.65, sharpness: 0.5)

    /// How strong a letter is.
    public var intensity: Double {
        didSet { intensity = Self.strength(intensity, or: Self.default.intensity) }
    }
    /// 0 is a deep, soft thock. 1 is a crisp, glassy click.
    public var sharpness: Double {
        didSet { sharpness = Self.strength(sharpness, or: Self.default.sharpness) }
    }
    /// The key is felt coming back up as well.
    public var keyUpEnabled: Bool
    public var keyUpIntensity: Double {
        didSet { keyUpIntensity = Self.strength(keyUpIntensity, or: Self.default.keyUpIntensity) }
    }
    /// How much stronger Return, Delete, Shift and 123 are than a letter. 1 is the same.
    public var modifierAccent: Double {
        didSet { modifierAccent = Self.weight(modifierAccent) }
    }
    /// How heavy Space is: stronger and deeper over 1, lighter and crisper under it.
    public var spacebarWeight: Double {
        didSet { spacebarWeight = Self.weight(spacebarWeight) }
    }
    /// UIKit's generator for when Core Haptics cannot play: no engine, one that is not up yet, or
    /// Low Power Mode.
    public var fallbackStyle: YapKeyboardHapticStyle

    public init(
        intensity: Double,
        sharpness: Double,
        keyUpEnabled: Bool = false,
        keyUpIntensity: Double = 0.25,
        modifierAccent: Double = 1.1,
        spacebarWeight: Double = 1,
        fallbackStyle: YapKeyboardHapticStyle = .light
    ) {
        self.intensity = Self.strength(intensity, or: 0.65)
        self.sharpness = Self.strength(sharpness, or: 0.5)
        self.keyUpEnabled = keyUpEnabled
        self.keyUpIntensity = Self.strength(keyUpIntensity, or: 0.25)
        self.modifierAccent = Self.weight(modifierAccent)
        self.spacebarWeight = Self.weight(spacebarWeight)
        self.fallbackStyle = fallbackStyle
    }

    private enum CodingKeys: String, CodingKey {
        case intensity, sharpness, keyUpEnabled, keyUpIntensity, modifierAccent, spacebarWeight, fallbackStyle
    }

    /// Tolerant: what is missing, or cannot be read, is its default without costing the others.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.init(
            intensity: c.value(.intensity, or: d.intensity),
            sharpness: c.value(.sharpness, or: d.sharpness),
            keyUpEnabled: c.value(.keyUpEnabled, or: d.keyUpEnabled),
            keyUpIntensity: c.value(.keyUpIntensity, or: d.keyUpIntensity),
            modifierAccent: c.value(.modifierAccent, or: d.modifierAccent),
            spacebarWeight: c.value(.spacebarWeight, or: d.spacebarWeight),
            fallbackStyle: c.value(.fallbackStyle, or: d.fallbackStyle)
        )
    }

    static func strength(_ value: Double, or fallback: Double) -> Double {
        yapTuningValue(value, in: strengthRange, fallback: fallback)
    }

    private static func weight(_ value: Double) -> Double {
        yapTuningValue(value, in: weightRange, fallback: 1)
    }
}

// MARK: - Swipe Typing

/// What is felt under a finger that slides from letter to letter.
public enum YapSwipeHapticStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Nothing at all, not even the word.
    case off
    /// Only where the finger turns, and the word.
    case silky
    /// Fine ticks all along the way.
    case grain
    /// A tick on each key, and a pulse where the finger turns.
    case detent
    /// A silent slide, and the word.
    case commitOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "Off"
        case .silky: return "Silky"
        case .grain: return "Grain"
        case .detent: return "Detent"
        case .commitOnly: return "Commit Only"
        }
    }

    public var summary: String {
        switch self {
        case .off: return "Nothing is felt while you swipe."
        case .silky: return "Smooth, with a touch where your finger turns."
        case .grain: return "Fine ticks all along the swipe."
        case .detent: return "A tick on each key, and a pulse at every turn."
        case .commitOnly: return "Silent until the word goes in."
        }
    }

    /// Something is felt on the way, and not only at the end.
    public var hasTrail: Bool { self == .silky || self == .grain || self == .detent }
}

/// How close together the ticks of a swipe may come.
public enum YapSwipeHapticCadence: String, CaseIterable, Codable, Identifiable, Sendable {
    case sparse
    case balanced
    case dense

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .sparse: return "Sparse"
        case .balanced: return "Balanced"
        case .dense: return "Dense"
        }
    }

    /// Seconds from one tick to the next, at the least. Ticks closer than about 40 ms run
    /// together into a buzz, so no cadence goes there.
    public var minimumInterval: TimeInterval {
        switch self {
        case .sparse: return 0.11
        case .balanced: return 0.07
        case .dense: return 0.045
        }
    }

    /// Points the finger has to have got from the last tick. A letter key is about 33 wide.
    public var minimumTravel: Double {
        switch self {
        case .sparse: return 44
        case .balanced: return 26
        case .dense: return 14
        }
    }
}

/// What swipe typing feels like. Every number is held to its range, wherever it comes from.
public struct SwipeHapticSpec: Codable, Equatable, Hashable, Sendable {
    public static let `default` = SwipeHapticSpec(style: .silky, glideIntensity: 0.3, glideSharpness: 0.5)

    /// Swipe haptics have a switch of their own, apart from those for keys.
    public var enabled: Bool
    public var style: YapSwipeHapticStyle
    /// How strong the ticks on the way are.
    public var glideIntensity: Double {
        didSet { glideIntensity = ClickHapticSpec.strength(glideIntensity, or: Self.default.glideIntensity) }
    }
    /// 0 is velvet, 1 is a crisp mechanical grain.
    public var glideSharpness: Double {
        didSet { glideSharpness = ClickHapticSpec.strength(glideSharpness, or: Self.default.glideSharpness) }
    }
    public var cadence: YapSwipeHapticCadence
    /// The pop as the word goes in.
    public var wordCommitIntensity: Double {
        didSet { wordCommitIntensity = ClickHapticSpec.strength(wordCommitIntensity, or: Self.default.wordCommitIntensity) }
    }

    public init(
        enabled: Bool = true,
        style: YapSwipeHapticStyle,
        glideIntensity: Double,
        glideSharpness: Double,
        cadence: YapSwipeHapticCadence = .balanced,
        wordCommitIntensity: Double = 0.5
    ) {
        self.enabled = enabled
        self.style = style
        self.glideIntensity = ClickHapticSpec.strength(glideIntensity, or: 0.3)
        self.glideSharpness = ClickHapticSpec.strength(glideSharpness, or: 0.5)
        self.cadence = cadence
        self.wordCommitIntensity = ClickHapticSpec.strength(wordCommitIntensity, or: 0.5)
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, style, glideIntensity, glideSharpness, cadence, wordCommitIntensity
    }

    /// Tolerant, as `ClickHapticSpec` is.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.init(
            enabled: c.value(.enabled, or: d.enabled),
            style: c.value(.style, or: d.style),
            glideIntensity: c.value(.glideIntensity, or: d.glideIntensity),
            glideSharpness: c.value(.glideSharpness, or: d.glideSharpness),
            cadence: c.value(.cadence, or: d.cadence),
            wordCommitIntensity: c.value(.wordCommitIntensity, or: d.wordCommitIntensity)
        )
    }

    /// The generator that comes closest, for when Core Haptics cannot play.
    public var fallbackStyle: YapKeyboardHapticStyle {
        switch glideSharpness {
        case ..<0.35: return .soft
        case ..<0.7: return .light
        default: return .rigid
        }
    }

    /// The same feel with the switch as given.
    public func switched(_ isOn: Bool) -> SwipeHapticSpec {
        var spec = self
        spec.enabled = isOn
        return spec
    }
}

// MARK: - What the User Chose

/// How Yap Keyboard feels, as the user has it: with the theme, which is how it comes, or their
/// own way. Kept in `YapKeyboardPreferences`, and written there only once it was changed.
public struct YapKeyboardHapticCustomization: Codable, Equatable, Sendable {
    public static let `default` = YapKeyboardHapticCustomization()

    /// The theme decides: picking another changes how the keys feel. `click` and `swipe` wait
    /// meanwhile, all but the swipe's switch, which counts either way.
    public var followTheme: Bool
    public var click: ClickHapticSpec
    public var swipe: SwipeHapticSpec

    public init(followTheme: Bool = true, click: ClickHapticSpec = .default, swipe: SwipeHapticSpec = .default) {
        self.followTheme = followTheme
        self.click = click
        self.swipe = swipe
    }

    private enum CodingKeys: String, CodingKey {
        case followTheme, click, swipe
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.init(
            followTheme: c.value(.followTheme, or: d.followTheme),
            click: c.value(.click, or: d.click),
            swipe: c.value(.swipe, or: d.swipe)
        )
    }

    // MARK: In effect

    /// What a key press is on `themeID`, before any switch or Low Power Mode is counted.
    public func click(on themeID: YapKeyboardThemeID) -> ClickHapticSpec {
        followTheme ? YapKeyboardTheme.haptics(for: themeID).click : click
    }

    /// What a swipe is on `themeID`. Its switch is the user's, also with the theme.
    public func swipe(on themeID: YapKeyboardThemeID) -> SwipeHapticSpec {
        followTheme ? YapKeyboardTheme.haptics(for: themeID).swipe.switched(swipe.enabled) : swipe
    }

    // MARK: Changing it

    /// A change by hand. The first one starts from what the theme feels like, so that moving one
    /// slider moves nothing else.
    public mutating func customize(from themeID: YapKeyboardThemeID, _ change: (inout YapKeyboardHapticCustomization) -> Void) {
        if followTheme { adoptTheme(themeID) }
        change(&self)
    }

    private mutating func adoptTheme(_ themeID: YapKeyboardThemeID) {
        followTheme = true
        (click, swipe) = (click(on: themeID), swipe(on: themeID))
        followTheme = false
    }

    /// The preset these values are. `.custom` when they are none.
    public var preset: YapKeyboardHapticPreset {
        followTheme ? .matchTheme : namedPreset ?? .custom
    }

    private var namedPreset: YapKeyboardHapticPreset? {
        YapKeyboardHapticPreset.allCases.first { preset in
            preset.click == click && preset.swipe == swipe.switched(true)
        }
    }

    /// Chooses a preset. The switch for swipes stays as it is.
    ///
    /// Custom brings back what was last set by hand, or starts from the theme where nothing was.
    public mutating func select(_ preset: YapKeyboardHapticPreset, on themeID: YapKeyboardThemeID) {
        switch preset {
        case .matchTheme:
            followTheme = true
        case .custom:
            let isUntouched = click == .default && swipe.switched(true) == .default
            if isUntouched || namedPreset != nil { adoptTheme(themeID) } else { followTheme = false }
        default:
            guard let click = preset.click, let swipe = preset.swipe else { return }
            followTheme = false
            self.click = click
            self.swipe = swipe.switched(self.swipe.enabled)
        }
    }
}

// MARK: - Presets

/// One choice for the whole feel, before any slider.
public enum YapKeyboardHapticPreset: String, CaseIterable, Identifiable, Sendable {
    case matchTheme
    case whisperSoft
    case crispGlass
    case mechanicalTactile
    case typewriterSnap
    case velvetThock
    case stealthMinimal
    /// What values that are no preset read as.
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .matchTheme: return "Match Theme"
        case .whisperSoft: return "Whisper Soft"
        case .crispGlass: return "Crisp Glass"
        case .mechanicalTactile: return "Mechanical Tactile"
        case .typewriterSnap: return "Typewriter Snap"
        case .velvetThock: return "Velvet Thock"
        case .stealthMinimal: return "Stealth Minimal"
        case .custom: return "Custom"
        }
    }

    /// The name under a tile.
    public var shortTitle: String {
        switch self {
        case .matchTheme: return "Match Theme"
        case .whisperSoft: return "Whisper"
        case .crispGlass: return "Glass"
        case .mechanicalTactile: return "Mechanical"
        case .typewriterSnap: return "Typewriter"
        case .velvetThock: return "Thock"
        case .stealthMinimal: return "Stealth"
        case .custom: return "Custom"
        }
    }

    public var summary: String {
        switch self {
        case .matchTheme: return "Every theme brings a feel of its own."
        case .whisperSoft: return "A soft touch for each key, and a smooth swipe."
        case .crispGlass: return "A clean, glassy click, and a silky swipe."
        case .mechanicalTactile: return "A firm press with its release, and a tick on every key you cross."
        case .typewriterSnap: return "A hard, sharp strike, and a word that lands."
        case .velvetThock: return "Deep and rounded, with a velvet grain."
        case .stealthMinimal: return "Hardly there, and silent while you swipe."
        case .custom: return "Your own mix."
        }
    }

    /// `nil` for Match Theme and Custom, which stand for no values of their own.
    public var click: ClickHapticSpec? {
        switch self {
        case .matchTheme, .custom:
            return nil
        case .whisperSoft:
            return ClickHapticSpec(
                intensity: 0.32, sharpness: 0.2, modifierAccent: 1.1, spacebarWeight: 1.05, fallbackStyle: .soft)
        case .crispGlass:
            return ClickHapticSpec(
                intensity: 0.62, sharpness: 0.86, modifierAccent: 1.1, spacebarWeight: 0.95, fallbackStyle: .light)
        case .mechanicalTactile:
            return ClickHapticSpec(
                intensity: 0.84, sharpness: 0.66, keyUpEnabled: true, keyUpIntensity: 0.38, modifierAccent: 1.15,
                spacebarWeight: 1.2, fallbackStyle: .rigid)
        case .typewriterSnap:
            return ClickHapticSpec(
                intensity: 1, sharpness: 0.95, keyUpEnabled: true, keyUpIntensity: 0.3, modifierAccent: 1.3,
                spacebarWeight: 0.85, fallbackStyle: .rigid)
        case .velvetThock:
            return ClickHapticSpec(
                intensity: 0.8, sharpness: 0.12, keyUpEnabled: true, keyUpIntensity: 0.2, modifierAccent: 1.05,
                spacebarWeight: 1.3, fallbackStyle: .soft)
        case .stealthMinimal:
            return ClickHapticSpec(
                intensity: 0.2, sharpness: 0.4, modifierAccent: 1, spacebarWeight: 1, fallbackStyle: .soft)
        }
    }

    public var swipe: SwipeHapticSpec? {
        switch self {
        case .matchTheme, .custom:
            return nil
        case .whisperSoft:
            return SwipeHapticSpec(style: .silky, glideIntensity: 0.18, glideSharpness: 0.2, cadence: .sparse, wordCommitIntensity: 0.32)
        case .crispGlass:
            return SwipeHapticSpec(style: .silky, glideIntensity: 0.32, glideSharpness: 0.8, cadence: .balanced, wordCommitIntensity: 0.55)
        case .mechanicalTactile:
            return SwipeHapticSpec(style: .detent, glideIntensity: 0.48, glideSharpness: 0.65, cadence: .balanced, wordCommitIntensity: 0.75)
        case .typewriterSnap:
            return SwipeHapticSpec(style: .detent, glideIntensity: 0.4, glideSharpness: 0.95, cadence: .sparse, wordCommitIntensity: 0.95)
        case .velvetThock:
            return SwipeHapticSpec(style: .grain, glideIntensity: 0.3, glideSharpness: 0.1, cadence: .balanced, wordCommitIntensity: 0.65)
        case .stealthMinimal:
            return SwipeHapticSpec(style: .commitOnly, glideIntensity: 0.1, glideSharpness: 0.3, cadence: .sparse, wordCommitIntensity: 0.25)
        }
    }
}
