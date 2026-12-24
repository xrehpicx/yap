import Foundation

// Nod to Keep: something to do was said, and a nod with AirPods in marks it.
//
// What a nod is, `YapHeadGestureController` says. This says when Yap may ask, about what, and what
// a yes does. The sensor is the app's (`YapHeadphoneMotionService`), and is on only while a question
// is open.

public enum YapNodToKeep {
    public static let title = "Nod to Keep"
    public static let explanation = "When something to do is said while Yap is listening, it asks whether to keep it. With AirPods in, nod to mark the moment or shake your head to let it go. Head motion is read only while Yap is asking, and never leaves this iPhone. Off while Privacy Lock is on."

    /// How things stand, asked every time and not remembered.
    public struct Circumstances: Equatable, Sendable {
        /// The switch in Settings. Off unless somebody turned it on.
        public var isSwitchedOn: Bool
        public var isPrivacyLocked: Bool
        public var route: YapAudioOutputRoute
        /// A meeting or Ambient Listening is taking in what is said.
        public var isListening: Bool
        /// Yap is the app being used: a question nobody can see is not asked.
        public var isSceneActive: Bool

        public init(
            isSwitchedOn: Bool, isPrivacyLocked: Bool, route: YapAudioOutputRoute, isListening: Bool, isSceneActive: Bool
        ) {
            self.isSwitchedOn = isSwitchedOn
            self.isPrivacyLocked = isPrivacyLocked
            self.route = route
            self.isListening = isListening
            self.isSceneActive = isSceneActive
        }
    }

    /// AirPods the user has renamed read as other Bluetooth headphones, so both count. Which of
    /// them can feel a nod, only the sensor knows.
    public static func isAllowed(_ now: Circumstances) -> Bool {
        now.isSwitchedOn && !now.isPrivacyLocked && now.isListening && now.isSceneActive
            && (now.route == .airPods || now.route == .bluetoothHeadphones)
    }

    /// What Yap asks about.
    public struct Offer: Equatable, Identifiable, Sendable, YapPrivateContent {
        /// The turn's.
        public let id: UUID
        /// "Send Priya the deck by Friday."
        public let line: String
        public let saidAt: Date
        /// The meeting it was said in. `nil` for Ambient Listening.
        public let meetingID: UUID?
    }

    /// Older than this it is no longer what everybody is thinking of.
    static let freshFor: TimeInterval = 20
    /// Yap asks at most this often.
    static let quietBetween: TimeInterval = 45

    /// The newest thing to do that was just said, unless Yap asked about it already or has only just
    /// asked about another.
    public static func offer(
        in turns: [YapTranscriptTurn], meetingID: UUID?, asked: Set<UUID>, lastAskedAt: Date?, now: Date
    ) -> Offer? {
        if let lastAskedAt, now.timeIntervalSince(lastAskedAt) < quietBetween { return nil }
        let turn = turns
            .filter { turn in
                let age = now.timeIntervalSince(turn.timestamp)
                return age >= -1 && age <= freshFor && turn.origin != .mac && turn.sessionId == meetingID
                    && !asked.contains(turn.id) && YapTurnIntentReader.intents(of: turn).contains(.action)
            }
            .max { $0.timestamp < $1.timestamp }
        return turn.map { Offer(id: $0.id, line: YapTurnIntentReader.line($0.text), saidAt: $0.timestamp, meetingID: $0.sessionId) }
    }

    /// The mark a yes leaves: on the words, and not on the nod that came after them.
    ///
    /// - Parameter elapsed: the session's own clock now. It stands still while a meeting is paused.
    public static func bookmark(for offer: Offer, elapsed: TimeInterval?, now: Date) -> YapMomentBookmark {
        YapMomentBookmark(
            timestamp: offer.saidAt,
            source: offer.meetingID == nil ? .ambient : .meeting,
            sessionId: offer.meetingID,
            offsetSeconds: max(0, (elapsed ?? 0) - now.timeIntervalSince(offer.saidAt))
        )
    }
}
