import Foundation

// What a squeeze of an AirPods stem does while Yap records a meeting. Off unless it is switched
// on: Yap then leaves the squeeze to iOS and never touches the app's input mute.

/// What a squeeze does, once it is switched on.
public enum YapAirPodsStemPinchMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// A squeeze mutes Yap's microphone, and the next one unmutes it.
    case privacyMute
    /// A squeeze marks the moment. The recording goes on.
    case markMoment
    /// A squeeze mutes or unmutes, and two in quick succession mark the moment and leave the
    /// microphone as it was before them.
    case privacyMuteAndDoublePinchMark

    public var id: String { rawValue }

    /// A squeeze switches the microphone.
    public var mutes: Bool { self != .markMoment }

    /// Two squeezes in quick succession mark the moment.
    public var marksOnDoublePinch: Bool { self == .privacyMuteAndDoublePinchMark }

    public var title: String {
        switch self {
        case .privacyMute: return "Mute"
        case .markMoment: return "Mark Moment"
        case .privacyMuteAndDoublePinchMark: return "Mute, Twice to Mark"
        }
    }

    public var explanation: String {
        switch self {
        case .privacyMute:
            return "A squeeze mutes Yap, and the next one unmutes it. While it is muted nothing is recorded or transcribed."
        case .markMoment:
            return "A squeeze marks the moment. The recording goes on."
        case .privacyMuteAndDoublePinchMark:
            return "One squeeze mutes or unmutes Yap. Two quick ones mark the moment and leave the microphone as it was. Unmuting takes a moment, in case a second one follows."
        }
    }
}

/// The switch, and what it does when it is on.
public struct YapAirPodsStemPinchConfig: Equatable, Sendable {
    public static let title = "AirPods Stem Pinch"
    public static let explanation =
        "Off by default. When on, squeezing your AirPods stem controls Yap privacy-mute or marks a moment while a meeting is recorded. Ignored while Privacy Lock is on."

    public var isEnabled: Bool
    public var mode: YapAirPodsStemPinchMode

    public init(isEnabled: Bool = false, mode: YapAirPodsStemPinchMode = .privacyMute) {
        self.isEnabled = isEnabled
        self.mode = mode
    }

    /// What a squeeze does now. `nil` while it is off: nothing is listened for, and nothing muted.
    public var activeMode: YapAirPodsStemPinchMode? { isEnabled ? mode : nil }
}
