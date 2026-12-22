import Foundation

// Same Place: a meeting open on the iPhone is picked up here, at the same second, with Apple's
// Handoff. The iPhone's half is `ios/YapCore/Sources/YapCore/YapPlaybackHandoff.swift`. The two are
// separate packages, so the contract is written down twice and held together by a golden payload
// that both test suites read (`PlaybackHandoffTests`, `YapPlaybackHandoffTests`).

/// The place in a meeting that another device hands over: which meeting, and how far in. No title,
/// no speaker and nothing that was said ever comes across.
struct PlaybackHandoff: Equatable, Sendable {
    /// Also in `NSUserActivityTypes` of both apps' Info.plist (`scripts/build-native.mjs` here).
    static let activityType = "com.yap-dictate.activity.meeting-playback"
    static let version = 1

    enum Key {
        static let meetingID = "meetingID"
        static let offsetSeconds = "offsetSeconds"
        static let version = "v"
    }

    let meetingID: UUID
    /// Seconds into the meeting. Always finite, never negative.
    let offsetSeconds: Double

    /// An offset that is not a place in a meeting becomes the beginning.
    init(meetingID: UUID, offsetSeconds: Double) {
        self.meetingID = meetingID
        self.offsetSeconds = offsetSeconds.isFinite && offsetSeconds > 0 ? offsetSeconds : 0
    }

    /// Reads what another device sent. Anything not exactly as `userInfo` writes it is refused.
    init?(activityType: String, userInfo: [AnyHashable: Any]?) {
        guard activityType == Self.activityType, let userInfo,
              let version = Self.number(userInfo[Key.version]), version == Double(Self.version),
              let raw = userInfo[Key.meetingID] as? String,
              let id = PhoneSyncMedia.canonicalID(raw).flatMap(UUID.init(uuidString:)),
              let offset = Self.number(userInfo[Key.offsetSeconds]), offset.isFinite, offset >= 0
        else { return nil }
        self.init(meetingID: id, offsetSeconds: offset)
    }

    /// The whole of what goes across. The id is lowercase, as this Mac names its meetings.
    var userInfo: [String: Any] {
        [
            Key.meetingID: meetingID.uuidString.lowercased(),
            Key.offsetSeconds: offsetSeconds,
            Key.version: Self.version,
        ]
    }

    /// A number, and not a Boolean, which Foundation would pass off as 0 or 1.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    // MARK: Where it leads on this Mac

    /// What opens on this Mac for a place that was handed over.
    enum Destination: Equatable, Sendable {
        case meeting(id: String, seconds: Double)
        case ambient(id: String, seconds: Double)
        /// The Ambient Vault keeps it: the Ambient tab opens, and nothing says which moment it was.
        case lockedAmbient
        /// Not on this Mac: recorded on the iPhone, deleted, or not transcribed yet.
        case unavailable
    }

    /// A saved session as Handoff needs it: nothing that could name it.
    struct Session: Equatable, Sendable {
        var id: String
        var durationSeconds: Double
        var isAmbient: Bool
        var isEncrypted: Bool
    }

    func destination(for session: Session?, ambientVaultLocked: Bool) -> Destination {
        guard let session else { return .unavailable }
        if session.isEncrypted || (session.isAmbient && ambientVaultLocked) { return .lockedAmbient }
        let end = session.durationSeconds.isFinite ? max(0, session.durationSeconds) : 0
        let seconds = min(offsetSeconds, end)
        return session.isAmbient
            ? .ambient(id: session.id, seconds: seconds) : .meeting(id: session.id, seconds: seconds)
    }

    /// Looks the meeting up on disk, so it is found before the library has been read. Blocking.
    func findSession(root: URL = MeetingStore.rootDirectory) -> Session? {
        // The id is a UUID by now, so it can name nothing outside the meetings folder.
        for name in [meetingID.uuidString.lowercased(), meetingID.uuidString] {
            let directory = MeetingStore.sessionDirectory(id: name, root: root)
            // A locked moment is known by its envelope alone, whatever else can be read.
            if AmbientVault.isSessionEncrypted(in: directory) {
                return Session(id: name, durationSeconds: 0, isAmbient: true, isEncrypted: true)
            }
            guard let record = MeetingStore.loadSummary(in: directory)
                ?? MeetingStore.loadTranscript(in: directory).map({
                    MeetingStore.summaryRecord(for: $0, directoryPath: directory.path)
                })
            else { continue }
            return Session(
                id: record.id, durationSeconds: record.durationSeconds,
                isAmbient: record.isAmbient, isEncrypted: record.isEncrypted)
        }
        return nil
    }
}

extension AppStore {
    /// Opens a saved meeting where another device left off. The playhead goes there and waits:
    /// a Mac that starts talking on its own is not what picking up a meeting should do.
    func openHandedOverMeeting(id: String, at seconds: Double) {
        // At the very start there is no place to go to, and one this Mac is already at is kept.
        if seconds > 0 { prepareMeetingJump(id: id, at: seconds, autoplay: false) }
        openMeetingDetail(id: id)
    }
}
