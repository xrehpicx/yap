import Foundation

// Privacy Lock hides what was said: Quick Catch-Up summaries and live transcript lines, in
// Yap, in Yap Keyboard and in Live Activities. What has to happen the moment it changes is
// decided here, so it is the same wherever the switch is flipped and can be unit tested.

/// What turning Privacy Lock on or off has to do, beyond saving the setting.
public struct YapPrivacyLockEffects: Equatable, Sendable {
    /// The setting actually changed.
    public var changed: Bool
    /// A summary being read aloud has to stop: hiding it on screen while the speaker carries
    /// on reading it out would not be a lock.
    public var stopsReadAloud: Bool
    /// A saved meeting being played back has to stop as well: its audio is what was said.
    public var stopsMeetingPlayback: Bool
    /// Summaries still being worked out belong to the old state and must not be shown.
    public var discardsPendingSummaries: Bool
    /// Live Activities carry a line of transcript or Catch-Up bullets: redraw them now.
    public var refreshesLiveActivities: Bool
    /// Widgets show Catch-Up bullets, dictations, photos and computer names: reload every
    /// one of them at once, not after the short wait other changes are gathered up in.
    public var refreshesWidgets: Bool

    public static let none = YapPrivacyLockEffects(
        changed: false,
        stopsReadAloud: false,
        stopsMeetingPlayback: false,
        discardsPendingSummaries: false,
        refreshesLiveActivities: false,
        refreshesWidgets: false
    )
}

public enum YapPrivacyLock {
    /// One line for wherever the switch is explained.
    public static let explanation = "Hides transcripts, summaries, photos, and meeting audio in Yap, Yap Keyboard, and Live Activities."

    /// For wherever Paired Mac Compute is explained: the two are separate. Privacy Lock is
    /// about what shows on screen, not about where audio is processed.
    public static let computeNote = "Privacy Lock hides live transcripts and summaries on screen. It doesn’t change where audio is processed: to keep audio on this iPhone, choose This iPhone Only."

    public static func effects(wasEnabled: Bool, isEnabled: Bool) -> YapPrivacyLockEffects {
        guard wasEnabled != isEnabled else { return .none }
        return YapPrivacyLockEffects(
            changed: true,
            stopsReadAloud: isEnabled,
            stopsMeetingPlayback: isEnabled,
            discardsPendingSummaries: true,
            refreshesLiveActivities: true,
            refreshesWidgets: true
        )
    }

    /// The stored photo or clip a screen may show or open: none while the lock is on.
    public static func storedMedia<Media>(_ media: Media?, isLocked: Bool) -> Media? {
        isLocked ? nil : media
    }

    /// Whether a Live Activity for `mode` shows anything Privacy Lock is there to hide.
    ///
    /// The keyboard voice bridge's activity only says that Yap Keyboard is ready. It never
    /// carries a spoken word, so it looks the same locked or not: no lock text, no lock icon.
    public static func appliesToLiveActivity(_ mode: YapLiveSessionMode) -> Bool {
        mode != .voiceBridge
    }
}

/// Numbers the summaries Yap asks for, so one that comes back late is recognized and dropped.
///
/// A Catch-Up summary can take a moment (the on-device model). If Privacy Lock is switched
/// on, the window is changed or the timeline is cleared in the meantime, the summary that
/// arrives afterwards describes something that should no longer be on screen.
public struct YapSummaryTickets: Equatable, Sendable {
    public private(set) var current = 0

    public init() {}

    /// A ticket for a summary being asked for now. Earlier tickets stop being current.
    public mutating func issue() -> Int {
        current += 1
        return current
    }

    /// Whatever is still on its way is no longer wanted.
    public mutating func invalidate() {
        current += 1
    }

    public func isCurrent(_ ticket: Int) -> Bool {
        ticket == current
    }
}
