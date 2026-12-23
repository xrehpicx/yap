import Foundation

// Silent & Fast Typing: writing without talking, and without looking. What the user chose, and
// what of it may be done in the field in front.

/// One thing the suite does, and one row of its page in Settings.
public enum YapSilentFeature: String, CaseIterable, Sendable {
    case expand
    case stubs
    case telegraph
    case initials
    case safetyChips
    case gist
    case pocket
    case burst
    case burstTicks
    case replyPad
    case replyAmbient
    case murmur
    case murmurInhale
    case lipTaps
    case glance
    case backbeat

    /// The feature this is a finer point of. Off, it takes this with it.
    public var parent: YapSilentFeature? {
        switch self {
        case .stubs, .telegraph, .initials, .safetyChips: return .expand
        case .burstTicks: return .burst
        case .replyAmbient: return .replyPad
        case .murmurInhale: return .murmur
        case .expand, .gist, .pocket, .burst, .replyPad, .murmur, .lipTaps, .glance, .backbeat: return nil
        }
    }

    /// Shows or uses what was said, copied or heard before: not under Privacy Lock.
    public var followsPrivacyLock: Bool {
        switch self {
        case .pocket, .replyPad, .replyAmbient: return true
        default: return false
        }
    }

    /// Reads the clipboard or Yap's own files, which a keyboard may only with Full Access.
    public var needsFullAccess: Bool { followsPrivacyLock }

    /// Goes by a sensor, and is not finished.
    public var isBeta: Bool {
        switch self {
        case .murmur, .murmurInhale, .lipTaps, .glance, .backbeat: return true
        default: return false
        }
    }
}

public extension YapGestureAction {
    /// The feature this action belongs to. `nil` for one that is no part of the suite.
    var silentFeature: YapSilentFeature? {
        switch self {
        case .expand: return .expand
        case .gist: return .gist
        case .burst: return .burst
        case .replyPad: return .replyPad
        case .pocket: return .pocket
        case .undo, .redo, .paste, .cycleCase, .mic, .drawer, .dismiss, .deleteSentence, .restoreSentence,
             .insertNewline, .none:
            return nil
        }
    }
}

/// How long a Pocket draft is kept.
public enum YapPocketKeep: String, CaseIterable, Codable, Identifiable, Sendable {
    case oneDay
    case oneWeek
    case untilUsed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .oneDay: return "1 Day"
        case .oneWeek: return "1 Week"
        case .untilUsed: return "Until Used"
        }
    }

    /// `nil` is for as long as it takes.
    public var lifetime: TimeInterval? {
        switch self {
        case .oneDay: return 86_400
        case .oneWeek: return 7 * 86_400
        case .untilUsed: return nil
        }
    }
}

/// What the user chose of Silent & Fast Typing: `YapKeyboardCustomization.silent`.
///
/// One value of the customization, and not counted among the keyboard's own settings
/// (`YapKeyboardPreferences.userConfigurableCount`). A choice that cannot be read costs only
/// itself.
public struct YapSilentTypingConfig: Codable, Equatable, Sendable {
    public static let `default` = YapSilentTypingConfig()
    public static let sensitivityRange: ClosedRange<Double> = 0...1
    public static let defaultSensitivity = 0.5

    // Shorthand
    public var expand = true
    public var stubs = true
    public var telegraph = true
    public var initials = false
    public var safetyChips = true
    public var gist = false

    // Eyes-Free & One-Handed
    /// On, and does nothing until there is a draft.
    public var pocket = true
    public var pocketKeep = YapPocketKeep.oneDay
    public var burst = false
    public var burstTicks = true
    public var replyPad = false
    public var replyAmbient = false

    // Sensors
    public var murmur = false
    public var murmurInhale = false
    public var lipTaps = false
    public var glance = false
    public var backbeat = false
    /// How light a tap counts, 0 to 1.
    public var backbeatSensitivity = Self.defaultSensitivity {
        didSet { backbeatSensitivity = Self.clamped(backbeatSensitivity) }
    }

    public init() {}

    private static func clamped(_ value: Double) -> Double {
        YapBounds.clamp(value, to: sensitivityRange, or: defaultSensitivity)
    }

    private enum CodingKeys: String, CodingKey {
        case expand, stubs, telegraph, initials, safetyChips, gist
        case pocket, pocketKeep, burst, burstTicks, replyPad, replyAmbient
        case murmur, murmurInhale, lipTaps, glance, backbeat, backbeatSensitivity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        expand = c.value(.expand, or: d.expand)
        stubs = c.value(.stubs, or: d.stubs)
        telegraph = c.value(.telegraph, or: d.telegraph)
        initials = c.value(.initials, or: d.initials)
        safetyChips = c.value(.safetyChips, or: d.safetyChips)
        gist = c.value(.gist, or: d.gist)
        pocket = c.value(.pocket, or: d.pocket)
        pocketKeep = c.value(.pocketKeep, or: d.pocketKeep)
        burst = c.value(.burst, or: d.burst)
        burstTicks = c.value(.burstTicks, or: d.burstTicks)
        replyPad = c.value(.replyPad, or: d.replyPad)
        replyAmbient = c.value(.replyAmbient, or: d.replyAmbient)
        murmur = c.value(.murmur, or: d.murmur)
        murmurInhale = c.value(.murmurInhale, or: d.murmurInhale)
        lipTaps = c.value(.lipTaps, or: d.lipTaps)
        glance = c.value(.glance, or: d.glance)
        backbeat = c.value(.backbeat, or: d.backbeat)
        backbeatSensitivity = c.number(.backbeatSensitivity, in: Self.sensitivityRange, or: d.backbeatSensitivity)
    }

    /// The switch of a feature.
    public static func keyPath(of feature: YapSilentFeature) -> WritableKeyPath<YapSilentTypingConfig, Bool> {
        switch feature {
        case .expand: return \.expand
        case .stubs: return \.stubs
        case .telegraph: return \.telegraph
        case .initials: return \.initials
        case .safetyChips: return \.safetyChips
        case .gist: return \.gist
        case .pocket: return \.pocket
        case .burst: return \.burst
        case .burstTicks: return \.burstTicks
        case .replyPad: return \.replyPad
        case .replyAmbient: return \.replyAmbient
        case .murmur: return \.murmur
        case .murmurInhale: return \.murmurInhale
        case .lipTaps: return \.lipTaps
        case .glance: return \.glance
        case .backbeat: return \.backbeat
        }
    }

    /// Switched on, and so is what it is a part of.
    public func isOn(_ feature: YapSilentFeature) -> Bool {
        self[keyPath: Self.keyPath(of: feature)] && (feature.parent.map(isOn) ?? true)
    }

    /// The whole suite on or off, for a Shortcut or a Focus. On, it leaves the sensors, which are
    /// in Beta, and the finer points as the user has them.
    public func switched(on isOn: Bool) -> YapSilentTypingConfig {
        var config = self
        for feature in YapSilentFeature.allCases where feature.parent == nil && (!isOn || !feature.isBeta) {
            config[keyPath: Self.keyPath(of: feature)] = isOn
        }
        return config
    }

    /// What is on, in a few words: "Shorthand · Pocket · 1 in Beta".
    public var summary: String {
        let names: [(YapSilentFeature, String)] = [
            (.expand, "Shorthand"), (.gist, "Gist"), (.pocket, "Pocket"), (.burst, "Blind Burst"), (.replyPad, "Reply Pad")
        ]
        var parts = names.filter { isOn($0.0) }.map(\.1)
        let beta = YapSilentFeature.allCases.filter { $0.isBeta && $0.parent == nil && isOn($0) }.count
        if beta > 0 { parts.append("\(beta) in Beta") }
        return parts.isEmpty ? "Off" : parts.joined(separator: " · ")
    }
}

/// What of the suite may be done here and now. Everything asks this and not the switches: a
/// password, a code or a card has none of it, and what shows something said or copied before
/// goes with Privacy Lock.
public struct YapSilentGate: Equatable, Sendable {
    /// Nothing may.
    public static let closed = YapSilentGate(config: .default, isSensitiveField: true, isPrivacyLocked: true, hasFullAccess: false)

    public var config: YapSilentTypingConfig
    public var isSensitiveField: Bool
    /// On for as long as nobody knows.
    public var isPrivacyLocked: Bool
    public var hasFullAccess: Bool

    public init(config: YapSilentTypingConfig, isSensitiveField: Bool, isPrivacyLocked: Bool, hasFullAccess: Bool) {
        self.config = config
        self.isSensitiveField = isSensitiveField
        self.isPrivacyLocked = isPrivacyLocked
        self.hasFullAccess = hasFullAccess
    }

    /// The gate for the keyboard, which only has Privacy Lock as it last heard of it. Here the
    /// lock is on unless what is saved says that it is off: every copy of the settings, and there
    /// has to be one. It is read each time, and not where the answer changes nothing.
    public init(
        config: YapSilentTypingConfig, isSensitiveField: Bool, isPrivacyLocked: Bool, hasFullAccess: Bool,
        confirmedBy store: YapSharedStore?
    ) {
        self.init(
            config: config, isSensitiveField: isSensitiveField,
            isPrivacyLocked: isPrivacyLocked || isSensitiveField || store?.isPrivacyLockConfirmedOff() != true,
            hasFullAccess: hasFullAccess
        )
    }

    public func allows(_ feature: YapSilentFeature) -> Bool {
        guard !isSensitiveField, config.isOn(feature) else { return false }
        if feature.followsPrivacyLock, isPrivacyLocked { return false }
        return hasFullAccess || !feature.needsFullAccess
    }

    /// `false` for an action that is no part of the suite.
    public func allows(_ action: YapGestureAction) -> Bool {
        action.silentFeature.map(allows) ?? false
    }
}
