import Foundation

/// Where a photo taken now is filed, in a few words: under "Saved" after the shutter, and
/// in the pill at the top of the camera.
///
/// A photo can belong to two recordings at once. A meeting may be recorded on this iPhone
/// while the paired Mac listens in Ambient, or the Mac may be recording the meeting while
/// this iPhone listens. The photo is kept with what this iPhone is recording, and goes to
/// the Mac, which files it with what the Mac is recording.
///
/// The Mac is part of it only when a photo taken now really goes to what the Mac is
/// recording. `effectiveRemoteSession` decides that, once, for everything the camera says
/// and does about the Mac: the pill at the top, the line under "Saved", and whether the
/// camera opens on Whiteboard. Make a destination from a session with
/// `init(localMeetingTitle:isLocalAmbient:remoteSession:)` and the answer cannot differ
/// between them.
public struct YapCaptureDestination: Equatable, Sendable {
    /// The title of the meeting being recorded on this iPhone. `nil` when there is none; an
    /// empty title is a meeting all the same.
    public var localMeetingTitle: String?
    /// Ambient Listening is on, on this iPhone.
    public var isLocalAmbient: Bool
    /// What the paired Mac is recording. `nil` or `.idle`: nothing.
    public var remoteMacMode: YapRemoteMacSessionMode?
    /// The Mac's name, for VoiceOver.
    public var remoteMacTitle: String?

    public init(
        localMeetingTitle: String? = nil,
        isLocalAmbient: Bool = false,
        remoteMacMode: YapRemoteMacSessionMode? = nil,
        remoteMacTitle: String? = nil
    ) {
        self.localMeetingTitle = localMeetingTitle
        self.isLocalAmbient = isLocalAmbient
        self.remoteMacMode = remoteMacMode
        self.remoteMacTitle = remoteMacTitle
    }

    /// What is being recorded here, and on the Mac when `remoteSession` is one that
    /// counts. Pass what `effectiveRemoteSession` returned, never a session as it was
    /// found.
    public init(localMeetingTitle: String?, isLocalAmbient: Bool, remoteSession: YapRemoteMacSession?) {
        self.init(
            localMeetingTitle: localMeetingTitle,
            isLocalAmbient: isLocalAmbient,
            remoteMacMode: remoteSession?.status.mode,
            remoteMacTitle: remoteSession?.macName
        )
    }

    /// The Mac's session, when a photo taken now goes to it, and `nil` otherwise. All of
    /// these must hold:
    ///
    /// - the Mac is recording something (a meeting or Ambient, not idle),
    /// - that is what it said just now: a session remembered from before a poll that
    ///   failed (`isStale`) may be over,
    /// - the Mac is the Primary Sync Mac, the only one photos go to,
    /// - Privacy Lock is off, and
    /// - "Sync Visual Captures to Paired Mac" is on.
    ///
    /// The one place this is decided. The pill at the top of the camera, the line under
    /// "Saved" and the mode the camera opens on all go by it, so the camera never names a
    /// Mac a photo will not reach, and never opens on Whiteboard for a meeting that may
    /// have ended.
    public static func effectiveRemoteSession(
        _ session: YapRemoteMacSession?,
        primaryMacID: UUID?,
        privacyLockEnabled: Bool,
        mediaSyncEnabled: Bool
    ) -> YapRemoteMacSession? {
        guard let session,
              session.status.mode.isActive,
              !session.isStale,
              let primaryMacID, session.macID == primaryMacID,
              !privacyLockEnabled,
              mediaSyncEnabled else { return nil }
        return session
    }

    public var hasLocalMeeting: Bool {
        localMeetingTitle != nil
    }

    /// A meeting is being recorded, here or on the Mac: the camera opens on Whiteboard.
    public var isMeetingUnderWay: Bool {
        hasLocalMeeting || remoteMacMode == .meeting
    }

    /// `Mac Meeting` or `Mac Ambient`. `nil` when the Mac is recording nothing.
    private var macPart: String? {
        switch remoteMacMode {
        case .meeting: return "Mac Meeting"
        case .ambient: return "Mac Ambient"
        case .idle, nil: return nil
        }
    }

    /// Where the photo goes, at most two places: `Meeting & Mac Ambient`, `Meeting &
    /// Ambient`, `Ambient & Mac Meeting`, `Mac Meeting`, `Meeting`, `Ambient`. `nil` when
    /// nothing is being recorded anywhere.
    ///
    /// This iPhone's own recording comes first. With a meeting here and something on the
    /// Mac, the Mac is the second place named: a meeting recorded here is heard by Ambient
    /// here anyway, and that the photo also lands on the Mac is the news.
    ///
    /// - Parameter kind: a photo taken as the day's cover is a picture for Vibes, on this
    ///   iPhone and on the Mac, and that is what it says whatever is being recorded.
    public func label(for kind: YapVisualMomentKind? = nil) -> String? {
        if kind == .dayCover {
            return "Vibes Cover"
        }
        var parts: [String] = []
        if hasLocalMeeting {
            parts.append("Meeting")
        }
        if isLocalAmbient, !(hasLocalMeeting && macPart != nil) {
            parts.append("Ambient")
        }
        if let macPart {
            parts.append(macPart)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " & ")
    }

    /// The pill at the top of the camera: the meeting's own title, and what the Mac is
    /// recording. `nil` when neither a meeting here nor anything on the Mac is running;
    /// Ambient on this iPhone alone gets no pill, as before.
    public var statusTitle: String? {
        var parts: [String] = []
        if let localMeetingTitle {
            let title = localMeetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(title.isEmpty ? "Meeting" : title)
        }
        if let macPart {
            parts.append(macPart)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The same, said in full.
    public var statusAccessibilityLabel: String? {
        var parts: [String] = []
        if let localMeetingTitle {
            let title = localMeetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append("Recording \(title.isEmpty ? "meeting" : title)")
        }
        let mac = remoteMacTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let macName = mac.isEmpty ? "your Mac" : mac
        switch remoteMacMode {
        case .meeting: parts.append("Meeting on \(macName)")
        case .ambient: parts.append("Ambient on \(macName)")
        case .idle, nil: break
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// `label(for:)` without making a value first.
    public static func label(
        for kind: YapVisualMomentKind? = nil,
        localMeetingTitle: String?,
        isLocalAmbient: Bool,
        remoteMacMode: YapRemoteMacSessionMode?,
        remoteMacTitle: String? = nil
    ) -> String? {
        YapCaptureDestination(
            localMeetingTitle: localMeetingTitle,
            isLocalAmbient: isLocalAmbient,
            remoteMacMode: remoteMacMode,
            remoteMacTitle: remoteMacTitle
        ).label(for: kind)
    }
}

/// Undo after the shutter: how long each thing lasts.
///
/// A photo is saved the moment it is taken, and for a few seconds a small pill offers to
/// take it back or to lock it. Until the pill is gone the photo goes nowhere, neither to the
/// Mac nor to Photos (`YapCaptureHold`), so neither has anything to take back.
public enum YapCaptureUndo {
    /// How long "Saved to Ambient · Undo · Lock" stays up.
    public static let savedDuration: TimeInterval = 4
    /// The same with VoiceOver on, where finding the button takes longer.
    public static let savedDurationWithVoiceOver: TimeInterval = 15
    /// How long "Undone" stays up.
    public static let undoneDuration: TimeInterval = 1.8
    /// How long a new photo waits before it is sent to the Mac, when no pill is up for it.
    /// With one it waits for the pill as well.
    public static let uploadDelay: TimeInterval = 4

    public static func savedDuration(voiceOverRunning: Bool) -> TimeInterval {
        voiceOverRunning ? savedDurationWithVoiceOver : savedDuration
    }
}
