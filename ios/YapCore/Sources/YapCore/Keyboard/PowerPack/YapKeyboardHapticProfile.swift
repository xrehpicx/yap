import Foundation

/// One of UIKit's feedback generators: `UIImpactFeedbackGenerator.FeedbackStyle` by name,
/// and `UISelectionFeedbackGenerator`, which takes no intensity.
public enum YapKeyboardHapticStyle: String, CaseIterable, Codable, Sendable {
    case selection
    case soft
    case light
    case medium
    case rigid
    case heavy
}

public struct YapKeyboardHaptic: Equatable, Hashable, Sendable {
    public var style: YapKeyboardHapticStyle
    /// Above 0, up to 1.
    public var intensity: Double

    public init(_ style: YapKeyboardHapticStyle, _ intensity: Double) {
        self.style = style
        self.intensity = min(max(intensity.isFinite ? intensity : 0, 0), 1)
    }
}

/// What a finger just did.
public enum YapKeyboardHapticEvent: String, CaseIterable, Codable, Sendable {
    case keyDown
    /// Only felt on `mechanical`: the key coming back up.
    case keyUp
    /// A held Delete took out one more character.
    case repeatTick
    /// A held or swept Delete took out a whole word.
    case wordDelete
    case longPress
    /// Another alternate, of a long press, is under the finger.
    case alternateChanged
    /// A flick down reached the key's second character.
    case flickCommitted
    /// Space became the trackpad, or was slid.
    case trackpadActivated
    /// The cursor passed one character.
    case trackpadCharacter
    /// The cursor passed the end of a word: the notch that is felt among the ticks.
    case trackpadWordBoundary
    /// The cursor is at an end of the text and goes no further.
    case trackpadLimit
    /// A glide became a word.
    case glideCommitted
}

/// How the keyboard feels: the one haptic profile there is, for the feel presets in Settings
/// and for the keys. What is felt for a key and an event is always the same.
///
/// Settings used to have a list of its own, named for UIKit's impact styles: Soft, Light and
/// Rigid. Those are Whisper, Crisp and Mechanical here. The old names still read, in code and
/// in what an earlier build saved.
public enum YapKeyboardHapticProfile: String, CaseIterable, Codable, Identifiable, Sendable {
    case off
    case whisper
    /// What the keyboard has always felt like.
    case crisp
    case mechanical

    public static let defaultProfile: YapKeyboardHapticProfile = .crisp

    public static let soft: YapKeyboardHapticProfile = .whisper
    public static let light: YapKeyboardHapticProfile = .crisp
    public static let rigid: YapKeyboardHapticProfile = .mechanical

    /// The profile a stored word stands for, from this build or an earlier one.
    public init?(storageValue: String) {
        switch storageValue {
        case "soft": self = .soft
        case "light": self = .light
        case "rigid": self = .rigid
        default: self.init(rawValue: storageValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let profile = Self(storageValue: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a haptic profile")
        }
        self = profile
    }

    public var id: String { rawValue }

    public var displayName: String { title }

    public var title: String {
        switch self {
        case .off: return "Off"
        case .whisper: return "Whisper"
        case .crisp: return "Crisp"
        case .mechanical: return "Mechanical"
        }
    }

    public var summary: String {
        switch self {
        case .off: return "Nothing is felt."
        case .whisper: return "A soft touch for each key."
        case .crisp: return "A light, clear tap for each key."
        case .mechanical: return "A firm press, and the key coming back up."
        }
    }

    /// What is felt. `nil` for nothing: every event with `off`, a blank key, and an event
    /// the key does not have.
    public func haptic(for role: YapKeyRole, event: YapKeyboardHapticEvent) -> YapKeyboardHaptic? {
        guard self != .off, role != .blank, Self.applies(event, to: role) else { return nil }
        switch event {
        case .keyDown: return keyDown(role)
        case .keyUp: return self == .mechanical ? YapKeyboardHaptic(.light, role.isCharacter ? 0.3 : 0.4) : nil
        case .repeatTick: return pick(whisper: nil, crisp: .init(.light, 0.35), mechanical: .init(.rigid, 0.4))
        case .wordDelete: return pick(whisper: .init(.soft, 0.4), crisp: .init(.medium, 0.55), mechanical: .init(.rigid, 0.8))
        case .longPress: return pick(whisper: .init(.soft, 0.45), crisp: .init(.medium, 0.6), mechanical: .init(.heavy, 0.6))
        case .alternateChanged, .trackpadCharacter:
            return pick(whisper: .init(.soft, 0.15), crisp: .init(.selection, 1), mechanical: .init(.light, 0.45))
        case .flickCommitted: return pick(whisper: .init(.soft, 0.4), crisp: .init(.rigid, 0.5), mechanical: .init(.rigid, 0.85))
        case .trackpadActivated: return pick(whisper: .init(.soft, 0.4), crisp: .init(.medium, 0.6), mechanical: .init(.medium, 0.9))
        case .trackpadWordBoundary: return pick(whisper: .init(.soft, 0.35), crisp: .init(.light, 0.6), mechanical: .init(.rigid, 0.7))
        case .trackpadLimit: return pick(whisper: .init(.soft, 0.5), crisp: .init(.rigid, 0.6), mechanical: .init(.heavy, 0.7))
        case .glideCommitted: return pick(whisper: .init(.soft, 0.3), crisp: .init(.light, 0.5), mechanical: .init(.medium, 0.6))
        }
    }

    private func keyDown(_ role: YapKeyRole) -> YapKeyboardHaptic? {
        switch role {
        case .character:
            return pick(whisper: .init(.soft, 0.3), crisp: .init(.light, 0.6), mechanical: .init(.rigid, 0.7))
        case .space:
            return pick(whisper: .init(.soft, 0.35), crisp: .init(.light, 0.7), mechanical: .init(.medium, 0.8))
        case .shift, .delete, .layerToggle, .globe, .mic, .return:
            return pick(whisper: .init(.soft, 0.4), crisp: .init(.light, 0.85), mechanical: .init(.medium, 1))
        case .blank:
            return nil
        }
    }

    private func pick(
        whisper: YapKeyboardHaptic?, crisp: YapKeyboardHaptic?, mechanical: YapKeyboardHaptic?
    ) -> YapKeyboardHaptic? {
        switch self {
        case .off: return nil
        case .whisper: return whisper
        case .crisp: return crisp
        case .mechanical: return mechanical
        }
    }

    private static func applies(_ event: YapKeyboardHapticEvent, to role: YapKeyRole) -> Bool {
        switch event {
        case .keyDown, .keyUp, .longPress: return true
        case .repeatTick, .wordDelete: return role == .delete
        case .alternateChanged, .flickCommitted, .glideCommitted: return role == .character
        case .trackpadActivated, .trackpadCharacter, .trackpadWordBoundary, .trackpadLimit: return role == .space
        }
    }
}

/// What the keys' side called the profile before there was one for both.
public typealias YapPowerPackHapticProfile = YapKeyboardHapticProfile

/// Finds the notches of the space bar's trackpad.
public enum YapTrackpadDetents {
    /// What to play for one movement of the cursor. `nil` when it did not move.
    ///
    /// The end of a word, whichever way the cursor goes, is one notch per word; everything
    /// else is a tick. One event however far the cursor went: a fast finger must not rattle.
    ///
    /// - Parameters:
    ///   - passed: the characters the cursor went over, in the order of the text.
    ///   - beyond: the character it would go over next, going the same way. `nil` at an end
    ///     of the text.
    public static func event(
        passed: some BidirectionalCollection<Character>, beyond: Character?, movesForward: Bool
    ) -> YapKeyboardHapticEvent? {
        guard !passed.isEmpty else { return nil }
        var previous: Character?
        func leavesWord(_ next: Character?) -> Bool {
            defer { previous = next }
            guard let previous, YapTextClass.isWordCharacter(previous) else { return false }
            return next.map { !YapTextClass.isWordCharacter($0) } ?? true
        }
        var crosses = false
        if movesForward {
            for character in passed where leavesWord(character) { crosses = true }
        } else {
            for character in passed.reversed() where leavesWord(character) { crosses = true }
        }
        if leavesWord(beyond) { crosses = true }
        return crosses ? .trackpadWordBoundary : .trackpadCharacter
    }
}
