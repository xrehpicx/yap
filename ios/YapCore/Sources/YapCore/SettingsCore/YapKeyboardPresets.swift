import Foundation

// Presets before sliders: one choice that sets several fine-tune values together. Moving any of
// those values off the preset makes the choice read Custom; moving it back makes it the preset again.

/// `value` inside `range` and to three decimals, so a slider that lands on a preset's value has
/// exactly that value.
func yapTuningValue(_ value: Double, in range: ClosedRange<Double>, fallback: Double) -> Double {
    guard value.isFinite else { return fallback }
    return (min(max(value, range.lowerBound), range.upperBound) * 1_000).rounded() / 1_000
}

// MARK: - Feel

/// How hard a key taps back. Named for the UIKit impact styles they stand for.
public enum YapKeyboardHapticProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case soft
    /// What the keyboard has always used.
    case light
    case rigid

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .soft: return "Soft"
        case .light: return "Light"
        case .rigid: return "Rigid"
        }
    }
}

/// The values a feel preset stands for.
public struct YapKeyboardFeelTuning: Codable, Equatable, Sendable {
    public static let soundLevelTrimRange = -12.0...6.0
    public static let keyPopScaleRange = 0.8...1.3

    public static let balanced = YapKeyboardFeelTuning(hapticProfile: .light, soundLevelTrim: 0, keyPopScale: 1)

    public var hapticProfile: YapKeyboardHapticProfile
    /// Decibels on top of a key sound's own level. 0 leaves it alone.
    public var soundLevelTrim: Double {
        didSet { soundLevelTrim = yapTuningValue(soundLevelTrim, in: Self.soundLevelTrimRange, fallback: 0) }
    }
    /// The size of the letter that pops up over a pressed key. 1 is today's size.
    public var keyPopScale: Double {
        didSet { keyPopScale = yapTuningValue(keyPopScale, in: Self.keyPopScaleRange, fallback: 1) }
    }

    public init(hapticProfile: YapKeyboardHapticProfile, soundLevelTrim: Double, keyPopScale: Double) {
        self.hapticProfile = hapticProfile
        self.soundLevelTrim = yapTuningValue(soundLevelTrim, in: Self.soundLevelTrimRange, fallback: 0)
        self.keyPopScale = yapTuningValue(keyPopScale, in: Self.keyPopScaleRange, fallback: 1)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            hapticProfile: try c.decode(YapKeyboardHapticProfile.self, forKey: .hapticProfile),
            soundLevelTrim: try c.decode(Double.self, forKey: .soundLevelTrim),
            keyPopScale: try c.decode(Double.self, forKey: .keyPopScale)
        )
    }
}

public enum YapKeyboardFeelPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case soft
    /// The keyboard as it was before there were presets.
    case balanced
    case crisp
    /// Not a choice of its own: what the values read as when they match no preset.
    case custom

    /// The ones to offer. Custom is only shown when it is the case.
    public static let choices: [YapKeyboardFeelPreset] = [.soft, .balanced, .crisp]

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .soft: return "Soft"
        case .balanced: return "Balanced"
        case .crisp: return "Crisp"
        case .custom: return "Custom"
        }
    }

    /// The values it stands for. `nil` for Custom, which stands for none.
    public var tuning: YapKeyboardFeelTuning? {
        switch self {
        case .soft: return YapKeyboardFeelTuning(hapticProfile: .soft, soundLevelTrim: -4, keyPopScale: 0.9)
        case .balanced: return .balanced
        case .crisp: return YapKeyboardFeelTuning(hapticProfile: .rigid, soundLevelTrim: 2, keyPopScale: 1.1)
        case .custom: return nil
        }
    }

    /// The preset these values are, or `.custom` when any one of them is off it.
    public static func resolvedPreset(from tuning: YapKeyboardFeelTuning) -> YapKeyboardFeelPreset {
        choices.first { $0.tuning == tuning } ?? .custom
    }
}

// MARK: - Autocorrect

/// The values an autocorrect preset stands for.
public struct YapAutocorrectTuning: Codable, Equatable, Sendable {
    public static let standard = YapAutocorrectTuning(
        aggressiveness: 0.5, autoCapitalization: true, doubleSpacePeriod: true, glideSensitivity: 0.5)

    /// 0 hardly ever corrects, 1 corrects on a hunch, 0.5 is what the keyboard does today.
    public var aggressiveness: Double {
        didSet { aggressiveness = yapTuningValue(aggressiveness, in: 0...1, fallback: 0.5) }
    }
    public var autoCapitalization: Bool
    public var doubleSpacePeriod: Bool
    /// How readily a slide is read as a word, 0 to 1. 0.5 is what the keyboard does today.
    public var glideSensitivity: Double {
        didSet { glideSensitivity = yapTuningValue(glideSensitivity, in: 0...1, fallback: 0.5) }
    }

    public init(
        aggressiveness: Double,
        autoCapitalization: Bool,
        doubleSpacePeriod: Bool,
        glideSensitivity: Double
    ) {
        self.aggressiveness = yapTuningValue(aggressiveness, in: 0...1, fallback: 0.5)
        self.autoCapitalization = autoCapitalization
        self.doubleSpacePeriod = doubleSpacePeriod
        self.glideSensitivity = yapTuningValue(glideSensitivity, in: 0...1, fallback: 0.5)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            aggressiveness: try c.decode(Double.self, forKey: .aggressiveness),
            autoCapitalization: try c.decode(Bool.self, forKey: .autoCapitalization),
            doubleSpacePeriod: try c.decode(Bool.self, forKey: .doubleSpacePeriod),
            glideSensitivity: try c.decode(Double.self, forKey: .glideSensitivity)
        )
    }

    /// The score a correction needs before it is applied: `YapKeyboardEditDistance.autoApplyScore`
    /// at 0.5, and `conservativeAutoApplyScore` at 0.25.
    public var autoApplyScore: Double { 1 - 0.2 * aggressiveness }
}

public enum YapAutocorrectPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case gentle
    /// The keyboard as it was before there were presets.
    case standard
    case assertive
    /// Not a choice of its own: what the values read as when they match no preset.
    case custom

    /// The ones to offer. Custom is only shown when it is the case.
    public static let choices: [YapAutocorrectPreset] = [.gentle, .standard, .assertive]

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gentle: return "Gentle"
        case .standard: return "Standard"
        case .assertive: return "Assertive"
        case .custom: return "Custom"
        }
    }

    /// The values it stands for. `nil` for Custom, which stands for none.
    public var tuning: YapAutocorrectTuning? {
        switch self {
        case .gentle:
            return YapAutocorrectTuning(
                aggressiveness: 0.25, autoCapitalization: true, doubleSpacePeriod: false, glideSensitivity: 0.35)
        case .standard:
            return .standard
        case .assertive:
            return YapAutocorrectTuning(
                aggressiveness: 0.75, autoCapitalization: true, doubleSpacePeriod: true, glideSensitivity: 0.65)
        case .custom:
            return nil
        }
    }

    /// The preset these values are, or `.custom` when any one of them is off it.
    public static func resolvedPreset(from tuning: YapAutocorrectTuning) -> YapAutocorrectPreset {
        choices.first { $0.tuning == tuning } ?? .custom
    }
}
