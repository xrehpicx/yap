import Foundation

// Which photo of a day is worth its cover, and when to say that the lens is dirty.
//
// Vision looks at the pictures, in the app (`YapPhotoKeeperService`). What its numbers mean is
// decided here. A cover is only ever suggested: choosing one is the user's, as it always was.

// MARK: - The Best Photo of a Day

/// What Vision makes of one photo.
public struct YapKeeperScore: Equatable, Sendable {
    /// Apple's `overallScore`, -1 to 1.
    public var aesthetics: Double
    /// A receipt, a screenshot, a whiteboard: kept for what it says, not for how it looks.
    public var isUtility: Bool
    /// How well each face came out, 0 to 1. Empty with nobody in it.
    public var faceQualities: [Double]

    public init(aesthetics: Double, isUtility: Bool, faceQualities: [Double] = []) {
        self.aesthetics = aesthetics
        self.isUtility = isUtility
        self.faceQualities = faceQualities
    }

    /// What photos are compared by. A face that came out well lifts a photo, and one caught in the
    /// middle of a blink holds it back. Neither outweighs the picture itself.
    public var rank: Double {
        let faces = faceQualities.filter(\.isFinite).map { min(1, max(0, $0)) }
        guard aesthetics.isFinite else { return -.infinity }
        guard !faces.isEmpty else { return aesthetics }
        return aesthetics + (faces.reduce(0, +) / Double(faces.count) - 0.4) * 0.5
    }
}

public enum YapKeeper {
    /// Whether a moment can be a cover at all: a photo, and not one behind a lock.
    public static func isEligible(_ moment: YapVisualMoment) -> Bool {
        !moment.isVideo && !moment.isLocked
    }

    /// The photo to suggest as the cover of the day `moments` are from.
    ///
    /// None under Privacy Lock, none once the user has chosen one, and none when every photo is a
    /// utility picture or could not be looked at.
    ///
    /// - Parameter scores: by `imageFilename`, which changes whenever the picture does.
    public static func coverCandidate(
        among moments: [YapVisualMoment], scores: [String: YapKeeperScore], isPrivacyLocked: Bool
    ) -> YapVisualMoment? {
        guard !isPrivacyLocked, !moments.contains(where: \.useAsDayCover) else { return nil }
        return moments.filter(isEligible)
            .compactMap { moment -> (moment: YapVisualMoment, rank: Double)? in
                guard let score = scores[moment.imageFilename], !score.isUtility, score.rank.isFinite else { return nil }
                return (moment, score.rank)
            }
            // The newer one of two that are as good, whatever order they came in.
            .max { ($0.rank, $0.moment.capturedAt, $0.moment.id.uuidString) < ($1.rank, $1.moment.capturedAt, $1.moment.id.uuidString) }?
            .moment
    }
}

// MARK: - A Smudge on the Lens

/// When to say "Wipe your lens". Once for a dirty lens, for a few seconds, and never because of a
/// single frame: a lamp looks like a smudge for a moment, and so does a flower with everything behind
/// it out of focus (0.98 sure of one, of a sharp photo).
public struct YapLensSmudgePolicy: Equatable, Sendable {
    public static let hint = "Wipe your lens"
    /// How often a frame is looked at.
    public static let interval: TimeInterval = 1.5
    /// How sure Vision has to be, how sure it no longer is once the lens is clean, how many frames
    /// in a row it takes, and how long it is said for.
    static let smudged = 0.9
    static let clean = 0.5
    static let framesInARow = 4
    public static let shownFor: TimeInterval = 6

    public private(set) var isShowing = false
    private var streak = 0
    private var shownSince: TimeInterval?
    /// It has been said for this smudge. Said again only after the lens was clean in between.
    private var wasSaid = false

    public init() {}

    /// A frame was looked at. `now` is in seconds on any clock that only goes forward.
    public mutating func see(confidence: Double, at now: TimeInterval) {
        guard confidence.isFinite else { return }
        if confidence >= Self.smudged {
            streak += 1
        } else {
            streak = 0
            if confidence < Self.clean {
                isShowing = false
                wasSaid = false
            }
        }
        if streak >= Self.framesInARow { say(at: now) }
        tick(at: now)
    }

    /// A photo that Scan kept was looked at. It is a page, flat and in focus, so once is enough.
    public mutating func seePhoto(confidence: Double, at now: TimeInterval) {
        guard confidence.isFinite, confidence >= Self.smudged else { return }
        wasSaid = false
        say(at: now)
    }

    /// When it stops being said, on the same clock. Later once another photo came out smudged.
    public var hidesAt: TimeInterval? { isShowing ? shownSince.map { $0 + Self.shownFor } : nil }

    /// Time went by.
    public mutating func tick(at now: TimeInterval) {
        if let shownSince, now - shownSince >= Self.shownFor { isShowing = false }
    }

    private mutating func say(at now: TimeInterval) {
        guard !wasSaid else { return }
        wasSaid = true
        isShowing = true
        shownSince = now
    }
}
