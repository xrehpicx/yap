import Foundation

// What a squeeze of an AirPods stem does while a meeting is recorded on this Mac. The iPhone has
// the same in `YapAirPodsStemPinchConfig` and `YapStemPinchDetector`.

/// What a squeeze does, once "AirPods Stem Pinch" is switched on.
enum AirPodsStemPinchMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// A squeeze mutes the user's own microphone, and the next one unmutes it.
    case privacyMute
    /// A squeeze marks the moment. The recording goes on.
    case markMoment
    /// A squeeze mutes or unmutes, and two in quick succession mark the moment and leave the
    /// microphone as it was before them.
    case privacyMuteAndDoublePinchMark

    var id: String { rawValue }

    var mutes: Bool { self != .markMoment }
    var marksOnDoublePinch: Bool { self == .privacyMuteAndDoublePinchMark }

    var title: String {
        switch self {
        case .privacyMute: return "Mute"
        case .markMoment: return "Mark Moment"
        case .privacyMuteAndDoublePinchMark: return "Mute, Twice to Mark"
        }
    }

    var explanation: String {
        switch self {
        case .privacyMute:
            return "A squeeze mutes your microphone, and the next one unmutes it. Call audio is still recorded."
        case .markMoment:
            return "A squeeze marks the moment. The recording goes on."
        case .privacyMuteAndDoublePinchMark:
            return "One squeeze mutes or unmutes your microphone. Two quick ones mark the moment and leave it as it was. Unmuting takes a moment, in case a second one follows."
        }
    }

    static let settingTitle = "AirPods Stem Pinch"
    static let settingExplanation =
        "Off by default. When on, squeezing your AirPods stem controls Yap privacy-mute or marks a moment while a meeting is recorded."
}

extension Config {
    /// What a squeeze does now. `nil` while it is off: Yap then does not ask macOS for it.
    var activeStemPinchMode: AirPodsStemPinchMode? { airPodsStemPinchEnabled ? airPodsStemPinchMode : nil }
}

/// Tells two squeezes in quick succession from two that have nothing to do with each other.
/// It only tells. What waits for a second squeeze, and what does not, is `MeetingStemMute`'s to say.
struct StemPinchDetector: Equatable, Sendable {
    /// The longest time between the two squeezes of a pair.
    static let doublePinchWindow: TimeInterval = 0.6

    var window = doublePinchWindow
    private var first: TimeInterval?

    init(window: TimeInterval = doublePinchWindow) {
        self.window = window
    }

    /// Returns whether this squeeze is the second of a pair. A third begins the next pair.
    mutating func pinch(at time: TimeInterval) -> Bool {
        if awaitsSecond(at: time) {
            first = nil
            return true
        }
        first = time
        return false
    }

    /// Whether a squeeze now would be the second of a pair.
    func awaitsSecond(at time: TimeInterval) -> Bool {
        guard let first else { return false }
        return time >= first && time - first <= window
    }

    mutating func reset() {
        first = nil
    }
}
