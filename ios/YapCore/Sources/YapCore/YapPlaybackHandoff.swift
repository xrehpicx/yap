import Combine
import Foundation

// Same Place: a meeting open on this iPhone can be picked up on the Mac, at the same second,
// with Apple's Handoff. This is what goes across, and the object that offers it.
//
// The Mac's half is `native/Sources/yap-helper/PlaybackHandoff.swift`. The two are separate
// packages, so the contract is written down twice and held together by a golden payload that
// both test suites read (`YapPlaybackHandoffTests`, `PlaybackHandoffTests`).

// MARK: - Contract

/// The place in a meeting that is handed to another device: which meeting, and how far in.
///
/// Nothing else ever goes across. Handoff is announced to the user's other devices while the
/// page is merely open, before anyone has asked for it, so there is no title, no speaker and
/// nothing that was said in it.
public struct YapPlaybackHandoff: Equatable, Sendable {
    /// Also in `NSUserActivityTypes` of both apps' Info.plist.
    public static let activityType = "com.yap-dictate.activity.meeting-playback"
    public static let version = 1
    /// The same for every meeting.
    public static let neutralTitle = "Yap Meeting"
    /// A day. No meeting is longer, so nothing further in is a place in one.
    public static let maxOffsetSeconds: Double = 86_400

    public enum Key {
        public static let meetingID = "meetingID"
        public static let offsetSeconds = "offsetSeconds"
        public static let version = "v"
        public static let all: Set<String> = [meetingID, offsetSeconds, version]
    }

    public let meetingID: UUID
    /// Seconds into the meeting: from 0 to `maxOffsetSeconds`.
    public let offsetSeconds: Double

    /// An offset that is not a place in a meeting becomes the beginning, and one past the
    /// longest there can be is held to it.
    public init(meetingID: UUID, offsetSeconds: Double) {
        self.meetingID = meetingID
        self.offsetSeconds = offsetSeconds.isFinite && offsetSeconds > 0
            ? min(offsetSeconds, Self.maxOffsetSeconds) : 0
    }

    /// What may be handed over for a meeting of the library, or `nil` for nothing at all:
    /// Privacy Lock is on, or the meeting's id is not one another device could know it by.
    ///
    /// - Parameter entryID: `YapMeetingLibraryEntry.id`: `iphone-<uuid>` for a meeting
    ///   recorded here, the Mac's own UUID for one from the Mac.
    public init?(entryID: String, offsetSeconds: Double, isPrivacyLocked: Bool) {
        let raw = entryID.hasPrefix(YapMeetingLibrary.localPrefix)
            ? String(entryID.dropFirst(YapMeetingLibrary.localPrefix.count))
            : entryID
        guard !isPrivacyLocked, let id = Self.uuid(raw) else { return nil }
        self.init(meetingID: id, offsetSeconds: offsetSeconds)
    }

    /// Reads what another device sent. Anything not exactly as `userInfo` writes it is refused,
    /// and so is anything that comes with it: a payload with one key more is not Yap's.
    public init?(activityType: String, userInfo: [AnyHashable: Any]?) {
        guard activityType == Self.activityType, let userInfo,
              userInfo.count == Key.all.count, Set(userInfo.keys) == Set(Key.all.map { AnyHashable($0) }),
              let version = Self.number(userInfo[Key.version]), version == Double(Self.version),
              let id = (userInfo[Key.meetingID] as? String).flatMap(Self.uuid),
              let offset = Self.number(userInfo[Key.offsetSeconds]), offset.isFinite,
              (0...Self.maxOffsetSeconds).contains(offset)
        else { return nil }
        self.init(meetingID: id, offsetSeconds: offset)
    }

    /// The whole of what goes across. The id is lowercase, as the Mac names its meetings.
    public var userInfo: [String: Any] {
        [
            Key.meetingID: meetingID.uuidString.lowercased(),
            Key.offsetSeconds: offsetSeconds,
            Key.version: Self.version
        ]
    }

    /// Exactly a UUID, or nothing.
    private static func uuid(_ raw: String) -> UUID? {
        guard raw.utf8.count == 36, let id = UUID(uuidString: raw),
              id.uuidString.caseInsensitiveCompare(raw) == .orderedSame else { return nil }
        return id
    }

    /// A number, and not a Boolean, which Foundation would pass off as 0 or 1.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}

// MARK: - Publisher

/// Offers the meeting on screen to the user's other devices, and takes the offer back.
///
/// The offer stands while the meeting's page is open, playing or paused, and follows the
/// playhead. It is withdrawn when the page closes, and by `YapMeetingPlaybackGate` the moment
/// Privacy Lock comes on: in the same call that stops the audio, without waiting for a view
/// to be redrawn.
@MainActor
public final class YapPlaybackHandoffPublisher: NSObject, NSUserActivityDelegate {
    /// How often the place is refreshed while a meeting plays.
    public static let playingInterval: TimeInterval = 5
    /// A step longer than this many seconds is a seek, and is offered at once.
    public static let seekStep: Double = 1
    /// How long the playhead has to rest, after a smaller move, for its place to be offered.
    public static let settleInterval: TimeInterval = 0.4

    /// The place to hand over, and the one activity it may be written into. The system asks
    /// for it on a thread of its own choosing, and can still ask on behalf of an activity that
    /// was taken back: that one is emptied, whatever is on offer by then.
    private final class Offer: @unchecked Sendable {
        private let lock = NSLock()
        private var activity: NSUserActivity?
        private var place: YapPlaybackHandoff?

        func begin(_ activity: NSUserActivity, at place: YapPlaybackHandoff) {
            lock.withLock {
                self.activity = activity
                self.place = place
            }
        }

        func move(to seconds: Double) {
            lock.withLock {
                place = place.map { YapPlaybackHandoff(meetingID: $0.meetingID, offsetSeconds: seconds) }
            }
        }

        func end() {
            lock.withLock {
                activity = nil
                place = nil
            }
        }

        /// Checked and written in one step, so an offer cannot be taken back in between.
        func fill(_ asked: NSUserActivity) {
            lock.withLock {
                asked.title = YapPlaybackHandoff.neutralTitle
                asked.userInfo = asked === activity ? place?.userInfo : nil
            }
        }
    }

    /// The offer that stands, if one does.
    public private(set) var activity: NSUserActivity?

    private let gate: YapMeetingPlaybackGate
    private let standing = Offer()
    private var observations = Set<AnyCancellable>()

    /// - Parameter gate: the app's own, unless a test brings one.
    public init(gate: YapMeetingPlaybackGate? = nil) {
        let gate = gate ?? .shared
        self.gate = gate
        super.init()
        gate.register(self) { [weak self] in
            self?.withdraw()
        }
    }

    /// Offers a meeting, in place of whatever was offered before.
    ///
    /// - Parameters:
    ///   - entryID: the meeting's id in the library, or `nil` when it must not be offered.
    ///   - positions: the playhead, in seconds into the meeting, starting with where it is.
    ///   - playing: whether it is moving by itself.
    public func offer<Positions: Publisher, Playing: Publisher>(
        entryID: String?, positions: Positions, playing: Playing
    ) where Positions.Output == Double, Positions.Failure == Never, Playing.Output == Bool, Playing.Failure == Never {
        withdraw()
        guard let entryID,
              let start = YapPlaybackHandoff(entryID: entryID, offsetSeconds: 0, isPrivacyLocked: gate.isLocked)
        else { return }
        let activity = NSUserActivity(activityType: YapPlaybackHandoff.activityType)
        standing.begin(activity, at: start)

        // Every step is noted, so whenever the system asks it gets the place as it is then.
        positions
            .sink { [weak self] position in
                self?.standing.move(to: position)
            }
            .store(in: &observations)
        // The system is only told there is something new now and then: every few seconds
        // while it plays, on a seek or a pause, and once when the playhead comes to rest.
        let moved = positions.removeDuplicates().dropFirst()
        moved
            .throttle(for: .seconds(Self.playingInterval), scheduler: DispatchQueue.main, latest: true)
            .merge(with: moved.debounce(for: .seconds(Self.settleInterval), scheduler: DispatchQueue.main))
            .sink { [weak self] _ in
                self?.activity?.needsSave = true
            }
            .store(in: &observations)
        positions
            .scan((from: 0.0, to: 0.0)) { (from: $0.to, to: $1) }
            .filter { abs($0.to - $0.from) > Self.seekStep }
            .sink { [weak self] _ in
                self?.activity?.needsSave = true
            }
            .store(in: &observations)
        playing
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                self?.activity?.needsSave = true
            }
            .store(in: &observations)

        activity.isEligibleForHandoff = true
        // Never in Spotlight, never suggested by Siri: for the user's own devices, now.
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false
        #if os(iOS)
        activity.isEligibleForPrediction = false
        #endif
        activity.requiredUserInfoKeys = YapPlaybackHandoff.Key.all
        standing.fill(activity)
        activity.delegate = self
        activity.needsSave = true
        self.activity = activity
        activity.becomeCurrent()
    }

    /// Takes the offer back. Nothing of it is left for another device to pick up, and a save
    /// the system had already asked for finds nothing to write.
    public func withdraw() {
        standing.end()
        observations.removeAll()
        activity?.userInfo = nil
        activity?.invalidate()
        activity = nil
    }

    public nonisolated func userActivityWillSave(_ userActivity: NSUserActivity) {
        standing.fill(userActivity)
    }
}
