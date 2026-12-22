import Foundation

// One Light On: whatever is recording, on this device or on a paired Mac, there is one light,
// and every place that shows one asks here. Privacy comes first, always.

/// What can record.
public enum YapLightSource: Int, CaseIterable, Equatable, Sendable {
    // In the order they win: what the user is doing right now, before what runs along with it.
    case dictation
    case meeting
    case ambient
    case pairedMac
}

public enum YapLightActivity: Equatable, Sendable {
    case off
    case paused
    case recording
}

public struct YapOneLight: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case off
        case privacyMuted
        /// Privacy Lock or the vault. Also when it is not known how they stand.
        case privacyLocked
        case recording(YapLightSource)
        case paused(YapLightSource)
    }

    public let state: State
    /// This device's microphone is in use, whatever the light shows. A lock hides what is
    /// recorded, not that something is.
    public let isMicrophoneInUse: Bool
    /// Still recording on this device although the microphone is muted. Stop these: until then
    /// the light says more than is true. Empty unless the microphone is muted, or may be.
    public let mustStop: [YapLightSource]
    /// Privacy Lock or the vault is on, or may be. Kept beside `state` because a mute wins there.
    private let isLocked: Bool

    /// The one place that decides.
    public static func decide(
        privacy: YapFablePrivacy, activity: (YapLightSource) -> YapLightActivity
    ) -> YapOneLight {
        let states = YapLightSource.allCases.map { ($0, activity($0)) }
        let recording = states.filter { $0.1 == .recording }.map(\.0)
        let here = recording.filter { $0 != .pairedMac }

        let state: State
        if privacy.privacyMuted == true {
            state = .privacyMuted
        } else if !privacy.isOpen {
            state = .privacyLocked
        } else if let source = recording.first {
            state = .recording(source)
        } else if let source = states.first(where: { $0.1 == .paused })?.0 {
            state = .paused(source)
        } else {
            state = .off
        }
        return YapOneLight(
            state: state,
            isMicrophoneInUse: !here.isEmpty,
            mustStop: privacy.silencesMicrophone ? here : [],
            isLocked: privacy.hidesContent
        )
    }

    /// What VoiceOver says, and the tooltip. Never what was said, or by whom. Under a lock it
    /// does not even say whether anything records: `isMicrophoneInUse` does.
    public var label: String {
        guard !isLocked else { return "Private" }
        switch state {
        case .off: return "Not recording"
        case .privacyMuted: return isMicrophoneInUse ? "Muted, stopping the microphone" : "Microphone muted"
        case .privacyLocked: return "Private"
        case .recording(.dictation): return "Dictating"
        case .recording(.meeting): return "Recording a meeting"
        case .recording(.ambient): return "Ambient is listening"
        case .recording(.pairedMac): return "Your Mac is recording"
        case .paused(.dictation): return "Dictation paused"
        case .paused(.meeting): return "Meeting paused"
        case .paused(.ambient): return "Ambient paused"
        case .paused(.pairedMac): return "Recording paused on your Mac"
        }
    }
}

/// Keeps the light while its sources report one by one. Until privacy is known it is locked.
public struct YapOneLightArbiter: Equatable, Sendable {
    public private(set) var light: YapOneLight
    private var privacy: YapFablePrivacy
    private var activities: [YapLightSource: YapLightActivity] = [:]

    public init(privacy: YapFablePrivacy = .unknown) {
        self.privacy = privacy
        light = .decide(privacy: privacy) { _ in .off }
    }

    /// Returns the light when it changed, and `nil` when there is nothing to redraw.
    public mutating func report(_ activity: YapLightActivity, from source: YapLightSource) -> YapOneLight? {
        activities[source] = activity
        return refresh()
    }

    public mutating func setPrivacy(_ new: YapFablePrivacy) -> YapOneLight? {
        privacy = new
        return refresh()
    }

    private mutating func refresh() -> YapOneLight? {
        let new = YapOneLight.decide(privacy: privacy) { activities[$0] ?? .off }
        guard new != light else { return nil }
        light = new
        return new
    }
}
