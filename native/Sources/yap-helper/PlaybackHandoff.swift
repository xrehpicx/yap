import Foundation
import os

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
    /// A day. No meeting is longer, so nothing further in is a place in one.
    static let maxOffsetSeconds: Double = 86_400

    enum Key {
        static let meetingID = "meetingID"
        static let offsetSeconds = "offsetSeconds"
        static let version = "v"
        static let all: Set<String> = [meetingID, offsetSeconds, version]
    }

    let meetingID: UUID
    /// Seconds into the meeting: from 0 to `maxOffsetSeconds`.
    let offsetSeconds: Double

    /// An offset that is not a place in a meeting becomes the beginning, and one past the longest
    /// there can be is held to it.
    init(meetingID: UUID, offsetSeconds: Double) {
        self.meetingID = meetingID
        self.offsetSeconds = offsetSeconds.isFinite && offsetSeconds > 0
            ? min(offsetSeconds, Self.maxOffsetSeconds) : 0
    }

    /// Reads what another device sent. Anything not exactly as `userInfo` writes it is refused, and
    /// so is anything that comes with it: a payload with one key more is not Yap's.
    init?(activityType: String, userInfo: [AnyHashable: Any]?) {
        guard activityType == Self.activityType, let userInfo,
              userInfo.count == Key.all.count, Set(userInfo.keys) == Set(Key.all.map { AnyHashable($0) }),
              let version = Self.number(userInfo[Key.version]), version == Double(Self.version),
              // 36 characters, all hex digits and hyphens.
              let raw = userInfo[Key.meetingID] as? String,
              let id = PhoneSyncMedia.canonicalID(raw).flatMap(UUID.init(uuidString:)),
              let offset = Self.number(userInfo[Key.offsetSeconds]), offset.isFinite,
              (0...Self.maxOffsetSeconds).contains(offset)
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

    // MARK: What was asked for before it

    private static let handoffs = OSAllocatedUnfairLock(initialState: 0)

    /// Counts the handoffs opened on this Mac. Whatever will play later keeps the count from when
    /// it was asked for, and plays only while that still holds: Touch ID can take a minute.
    static var epoch: Int { handoffs.withLock { $0 } }

    fileprivate static func beginEpoch() { handoffs.withLock { $0 &+= 1 } }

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

extension Notification.Name {
    /// Posted when a meeting is picked up from another device: everything Yap is playing pauses.
    static let yapHandoffWillOpen = Notification.Name("yap.handoffWillOpen")
}

extension AppStore {
    /// Opens what another device left off. The playhead goes there and waits: a Mac that starts
    /// talking on its own is not what picking up a meeting should do. So whatever was playing here
    /// pauses, in every case, and nothing that was still to be played is.
    @MainActor
    func openHandoff(_ destination: PlaybackHandoff.Destination) {
        PlaybackHandoff.beginEpoch()
        pendingMeetingJump = nil
        pendingAmbientJump = nil
        DictationAudioPlayer.shared.stop()
        NotificationCenter.default.post(name: .yapHandoffWillOpen, object: self)
        // At the very start there is no place to go to, and one this Mac is already at is kept.
        switch destination {
        case .meeting(let id, let seconds):
            if seconds > 0 { prepareMeetingJump(id: id, at: seconds, autoplay: false) }
            openMeetingDetail(id: id)
        case .ambient(let id, let seconds):
            openAmbientMoment(id: id, at: seconds > 0 ? seconds : nil, focused: true, autoplay: false)
        case .lockedAmbient, .unavailable:
            break
        }
    }
}
