import Foundation

// What a Focus changes in Yap while it is on. A Focus never writes to Settings: it is a
// layer over them. Yap keeps the user's preferences and the Focus's profile apart and asks
// here for the two together, so when the Focus ends there is nothing to put back, and a
// setting changed in the meantime is still changed.

public struct YapFocusFilterProfile: Codable, Equatable, Hashable, Sendable {
    public enum AmbientPolicy: String, Codable, CaseIterable, Sendable {
        case unchanged
        /// Ambient Listening waits until the Focus is over.
        case snooze
        /// Ambient Listening goes on, and what it hears stays on this device.
        case localOnly
    }

    public enum ComputeOffload: String, Codable, CaseIterable, Sendable {
        case unchanged
        /// Take the Mac first where Settings let work go to one. It allows nothing that
        /// Settings do not.
        case preferMac
        case onDeviceOnly
    }

    public var ambientPolicy: AmbientPolicy
    public var computeOffload: ComputeOffload
    /// Turn the keyboard's glow down. `false` leaves it as the user has it.
    public var keyboardDimGlow: Bool
    /// Titles from the calendar are wanted in this Focus. It cannot switch them on: with the
    /// setting off they stay off, and `false` leaves the setting as the user has it.
    public var autoTitleFromCalendar: Bool

    public init(
        ambientPolicy: AmbientPolicy = .unchanged,
        computeOffload: ComputeOffload = .unchanged,
        keyboardDimGlow: Bool = false,
        autoTitleFromCalendar: Bool = false
    ) {
        self.ambientPolicy = ambientPolicy
        self.computeOffload = computeOffload
        self.keyboardDimGlow = keyboardDimGlow
        self.autoTitleFromCalendar = autoTitleFromCalendar
    }

    private enum CodingKeys: String, CodingKey {
        case ambientPolicy, computeOffload, keyboardDimGlow, autoTitleFromCalendar
    }

    /// iOS keeps a filter's profile for as long as the Focus exists, so an older or newer
    /// build may have written it. What is missing changes nothing. A choice this build does
    /// not know becomes the careful one: it was made to restrict something.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ambientPolicy = try c.decodeIfPresent(String.self, forKey: .ambientPolicy)
            .map { AmbientPolicy(rawValue: $0) ?? .localOnly } ?? .unchanged
        computeOffload = try c.decodeIfPresent(String.self, forKey: .computeOffload)
            .map { ComputeOffload(rawValue: $0) ?? .onDeviceOnly } ?? .unchanged
        keyboardDimGlow = try c.decodeIfPresent(Bool.self, forKey: .keyboardDimGlow) ?? false
        autoTitleFromCalendar = try c.decodeIfPresent(Bool.self, forKey: .autoTitleFromCalendar) ?? false
    }

    /// Changes nothing.
    public static let unchanged = YapFocusFilterProfile()

    /// Two Focus filters at once, the way iOS hands them over when both are set: the more
    /// careful choice of each. The order they come in makes no difference.
    public func combined(with other: YapFocusFilterProfile) -> YapFocusFilterProfile {
        func strictest<Choice: Equatable>(_ a: Choice, _ b: Choice, from strictestFirst: [Choice]) -> Choice {
            strictestFirst.first { $0 == a || $0 == b } ?? a
        }
        return YapFocusFilterProfile(
            ambientPolicy: strictest(ambientPolicy, other.ambientPolicy, from: [.snooze, .localOnly, .unchanged]),
            computeOffload: strictest(computeOffload, other.computeOffload, from: [.onDeviceOnly, .preferMac, .unchanged]),
            keyboardDimGlow: keyboardDimGlow || other.keyboardDimGlow,
            autoTitleFromCalendar: autoTitleFromCalendar || other.autoTitleFromCalendar
        )
    }
}

/// The profiles a Focus filter is offered with.
public enum YapFocusFilterPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case sleep
    case work
    case personal
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .sleep: return "Sleep"
        case .work: return "Work"
        case .personal: return "Personal"
        case .custom: return "Custom"
        }
    }

    /// Where a preset starts from. Custom starts from no change at all.
    public var profile: YapFocusFilterProfile {
        switch self {
        case .sleep:
            return YapFocusFilterProfile(ambientPolicy: .snooze, computeOffload: .onDeviceOnly, keyboardDimGlow: true)
        case .work:
            return YapFocusFilterProfile(computeOffload: .preferMac, autoTitleFromCalendar: true)
        case .personal:
            return YapFocusFilterProfile(ambientPolicy: .localOnly, computeOffload: .onDeviceOnly)
        case .custom:
            return .unchanged
        }
    }

    /// The preset a profile is, or Custom for one that was put together by hand.
    public init(matching profile: YapFocusFilterProfile) {
        self = [.sleep, .work, .personal].first { $0.profile == profile } ?? .custom
    }
}

/// The user's own settings, as far as a Focus has a say in them.
public struct YapFocusBasePreferences: Equatable, Sendable {
    public var ambientListeningEnabled: Bool
    public var compute: YapComputePreference
    public var keyboardGlowEnabled: Bool
    public var autoTitleFromCalendar: Bool

    public init(
        ambientListeningEnabled: Bool,
        compute: YapComputePreference,
        keyboardGlowEnabled: Bool,
        autoTitleFromCalendar: Bool
    ) {
        self.ambientListeningEnabled = ambientListeningEnabled
        self.compute = compute
        self.keyboardGlowEnabled = keyboardGlowEnabled
        self.autoTitleFromCalendar = autoTitleFromCalendar
    }
}

/// What Yap goes by right now: the user's settings with the Focus laid over them. It is
/// never saved.
public struct YapFocusEffectivePreferences: Equatable, Sendable {
    /// Ambient Listening may run now.
    public var ambientListeningEnabled: Bool
    /// It is on in Settings, and the Focus is what keeps it from running.
    public var isAmbientSnoozedByFocus: Bool
    /// What Ambient Listening hears may go to a paired Mac. Never while a Focus snoozes it:
    /// a snooze may stand for one Focus's snooze and another's "this device only".
    public var ambientMayLeaveDevice: Bool
    public var compute: YapComputePreference
    /// The Focus asks for the Mac first, and Settings let audio be streamed to one. Only a
    /// preference between routes that `compute` already allows.
    public var prefersMac: Bool
    public var keyboardGlowEnabled: Bool
    public var isKeyboardGlowDimmed: Bool
    public var autoTitleFromCalendar: Bool
}

public enum YapFocusFilterPolicy {
    /// `base` with `profile` laid over it. `nil` is no Focus: the user's settings as they are.
    ///
    /// A Focus narrows what the user allowed and never widens it: it does not switch Ambient
    /// Listening, streaming to a Mac or calendar titles on, and it does not send audio to a
    /// Mac when Settings say this device only.
    public static func effective(
        base: YapFocusBasePreferences, profile: YapFocusFilterProfile?
    ) -> YapFocusEffectivePreferences {
        let profile = profile ?? .unchanged
        var compute = base.compute
        if profile.computeOffload == .onDeviceOnly { compute.mode = .thisDeviceOnly }
        let isSnoozed = base.ambientListeningEnabled && profile.ambientPolicy == .snooze
        return YapFocusEffectivePreferences(
            ambientListeningEnabled: base.ambientListeningEnabled && !isSnoozed,
            isAmbientSnoozedByFocus: isSnoozed,
            ambientMayLeaveDevice: compute.mode != .thisDeviceOnly && profile.ambientPolicy == .unchanged,
            compute: compute,
            prefersMac: profile.computeOffload == .preferMac && compute.allowsThinClientStreaming,
            keyboardGlowEnabled: base.keyboardGlowEnabled,
            isKeyboardGlowDimmed: base.keyboardGlowEnabled && profile.keyboardDimGlow,
            autoTitleFromCalendar: base.autoTitleFromCalendar
        )
    }
}

/// The Focus that is on, if any. This is all there is to save: the user's settings are
/// passed in each time and are not in here.
public struct YapFocusFilterState: Codable, Equatable, Sendable {
    public private(set) var activeProfile: YapFocusFilterProfile?

    public init(activeProfile: YapFocusFilterProfile? = nil) {
        self.activeProfile = activeProfile
    }

    /// A Focus came on, or the one that is on was changed for another.
    public mutating func enter(_ profile: YapFocusFilterProfile) {
        activeProfile = profile
    }

    public mutating func exit() {
        activeProfile = nil
    }

    public func effective(base: YapFocusBasePreferences) -> YapFocusEffectivePreferences {
        YapFocusFilterPolicy.effective(base: base, profile: activeProfile)
    }
}
