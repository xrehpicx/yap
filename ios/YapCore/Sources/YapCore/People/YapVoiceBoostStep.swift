/// Where ten seconds of the user's own voice have got to, and what ends them early. Yap may record in
/// the background, for a meeting. This recording may not: it is of a voice, to be kept.
public enum YapVoiceBoostStep: Equatable, Sendable, CaseIterable {
    /// iOS is asking whether Yap may use the microphone. That alone makes Yap inactive.
    case asking
    case recording
    /// The recording is being made into a voiceprint.
    case learning

    public enum Scene: Equatable, Sendable, CaseIterable { case active, inactive, background }

    /// Whether what was recorded so far is thrown away, at once.
    public func mustStop(scene: Scene, isPrivacyLocked: Bool) -> Bool {
        if isPrivacyLocked { return true }
        switch scene {
        case .active: return false
        case .inactive: return self != .asking
        case .background: return true
        }
    }

    /// Whether the microphone may be opened, once iOS has its answer.
    public static func mayRecord(scene: Scene, isPrivacyLocked: Bool) -> Bool { scene == .active && !isPrivacyLocked }
}
