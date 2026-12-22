import CoreGraphics
import Foundation

// MARK: - Send guard

/// Keeps a thumb that was after M or Delete from sending half a message.
public enum YapSendGuard {
    /// How much of the hit frame is given up along the leading edge, next to M and Space.
    static let leadingFraction: CGFloat = 0.16
    static let maximumLeadingInset: CGFloat = 12
    /// How much is given up along the top edge, under Delete.
    static let topFraction: CGFloat = 0.14
    static let maximumTopInset: CGFloat = 7

    /// Where a touch counts as Return.
    ///
    /// Only a Send key, only in the middle of a word. The key is drawn as before, and the strip
    /// it gives up goes to whichever key is nearest.
    ///
    /// - Parameter hitFrame: The key's own hit frame, in a deck that runs from left to right. One
    ///   that is empty, or has a part that is not a finite number, comes back as it is.
    public static func hitFrame(returnKeyType: YapReturnKeyType, isMidWord: Bool, hitFrame: CGRect) -> CGRect {
        guard returnKeyType == .send, isMidWord, isUsable(hitFrame) else { return hitFrame }
        let leading = min(hitFrame.size.width * leadingFraction, maximumLeadingInset)
        let top = min(hitFrame.size.height * topFraction, maximumTopInset)
        return CGRect(
            x: hitFrame.origin.x + leading, y: hitFrame.origin.y + top,
            width: hitFrame.size.width - leading, height: hitFrame.size.height - top
        )
    }

    /// Each part is looked at by itself: `isEmpty` and `isInfinite` let NaN through. They are not
    /// enough the other way round either, as every part of `CGRect.infinite` is finite.
    private static func isUsable(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.size.width > 0 && rect.size.height > 0 && !rect.isInfinite
    }
}

// MARK: - Slip or glide

public enum YapTouchTravelIntent: String, Sendable {
    /// The key the finger came down on, wherever it lifts. No trail is drawn.
    case tap
    case glide
}

/// Tells a finger that slipped from one that glides, and says when a key is final.
public enum YapTouchTravelPolicy {
    /// Less travel than this much of a key's pitch is a slip.
    public static let slipFraction: CGFloat = 0.4

    /// - Parameters:
    ///   - drift: The furthest the finger has been from where it came down. Not where it is now:
    ///     a glide that comes back is still a glide.
    ///   - keyPitch: From the middle of one letter key to the middle of the next.
    public static func intent(drift: CGFloat, keyPitch: CGFloat) -> YapTouchTravelIntent {
        guard drift.isFinite, keyPitch.isFinite, keyPitch > 0 else { return .tap }
        return abs(drift) < slipFraction * keyPitch ? .tap : .glide
    }

    /// The furthest `path` goes from where it starts. Always finite: a point that is not a place
    /// is passed over, and so is a distance too large to be a number.
    public static func drift(of path: [CGPoint]) -> CGFloat {
        var origin: CGPoint?
        var furthest: CGFloat = 0
        for point in path where point.x.isFinite && point.y.isFinite {
            guard let start = origin else {
                origin = point
                continue
            }
            let distance = hypot(point.x - start.x, point.y - start.y)
            if distance.isFinite { furthest = max(furthest, distance) }
        }
        return furthest
    }

    /// A second finger came down. A first finger that is tapping has its key typed at once, so
    /// that fast letters come out in the order they were pressed. A glide is left to finish.
    public static func commitsFirstKeyOnSecondTouch(firstTouch: YapTouchTravelIntent) -> Bool {
        firstTouch == .tap
    }
}

// MARK: - Hesitation ghosts

/// On a theme with no letters: how clearly the letters show through when the user loses their
/// way. Not at all while they type.
///
/// Times are seconds on any clock that only goes forward, the same one for every call. One that is
/// negative or not finite is ignored, and a key behind the last one counts as the same moment.
public struct YapBlankThemeHesitationTracker: Equatable, Sendable {
    public static let maximumOpacity = 0.28
    /// No gap shorter than this is a hesitation, however fast the user types.
    public static let minimumHesitation: TimeInterval = 0.85
    public static let medianMultiple = 3.0
    public static let sampleLimit = 16
    public static let fadeInDuration: TimeInterval = 0.30
    public static let fadeOutDuration: TimeInterval = 0.20
    /// A longer gap is the user reading or gone, and says nothing about how fast they type.
    static let longestSample: TimeInterval = 3.0

    private enum Ghosts: Equatable, Sendable {
        case fadingOut(from: Double, since: TimeInterval)
        case fadingIn(from: Double, since: TimeInterval)
    }

    /// Oldest first.
    private var gaps: [TimeInterval] = []
    private var lastTapAt: TimeInterval?
    private var lastWasBackspace = false
    private var ghosts: Ghosts = .fadingOut(from: 0, since: 0)

    public init() {}

    public var medianGap: TimeInterval? {
        guard !gaps.isEmpty else { return nil }
        let sorted = gaps.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    /// How long a gap must be to count as a hesitation, at the pace of the last few keys.
    public var hesitationThreshold: TimeInterval {
        max(Self.minimumHesitation, Self.medianMultiple * (medianGap ?? 0))
    }

    /// A key that types something went down.
    public mutating func keyTapped(at time: TimeInterval) {
        guard YapPolishClock.isValid(time) else { return }
        let now = max(time, lastTapAt ?? time)
        let current = opacity(at: now)
        // The key typed in place of a deleted one is where help is wanted. Any other key means
        // the user has found their way.
        ghosts = lastWasBackspace ? .fadingIn(from: current, since: now) : .fadingOut(from: current, since: now)
        if let lastTapAt, !lastWasBackspace {
            let gap = now - lastTapAt
            if gap > 0, gap <= Self.longestSample {
                gaps.append(gap)
                if gaps.count > Self.sampleLimit { gaps.removeFirst() }
            }
        }
        lastTapAt = now
        lastWasBackspace = false
    }

    /// Delete went down. It shows nothing by itself, and hides nothing that is showing.
    public mutating func backspaceTapped(at time: TimeInterval) {
        guard YapPolishClock.isValid(time) else { return }
        let now = max(time, lastTapAt ?? time)
        if let revealAt, now > revealAt {
            ghosts = .fadingIn(from: opacity(at: now), since: now)
        }
        lastTapAt = now
        lastWasBackspace = true
    }

    /// The keyboard went away, or another field came up. The user's pace is kept.
    public mutating func pause() {
        lastTapAt = nil
        lastWasBackspace = false
        ghosts = .fadingOut(from: 0, since: 0)
    }

    /// How clearly the letters show, from 0 to `maximumOpacity`. 0 at a time that cannot be.
    public func opacity(at now: TimeInterval) -> Double {
        guard YapPolishClock.isValid(now) else { return 0 }
        switch ghosts {
        case let .fadingIn(from, since):
            return from + (Self.maximumOpacity - from) * Self.eased(now - since, over: Self.fadeInDuration)
        case let .fadingOut(from, since):
            let leaving = from * (1 - Self.eased(now - since, over: Self.fadeOutDuration))
            guard let revealAt else { return leaving }
            return max(leaving, Self.maximumOpacity * Self.eased(now - revealAt, over: Self.fadeInDuration))
        }
    }

    /// When to ask for `opacity` again: `now` in the middle of a fade, later when the next
    /// hesitation would begin, `nil` when nothing changes until a key goes down. One timer is
    /// enough, and none runs while the keyboard is idle.
    public func nextUpdate(after now: TimeInterval) -> TimeInterval? {
        guard YapPolishClock.isValid(now) else { return nil }
        switch ghosts {
        case let .fadingIn(_, since):
            return now < since + Self.fadeInDuration ? now : nil
        case let .fadingOut(from, since):
            if from > 0, now < since + Self.fadeOutDuration { return now }
            guard let revealAt else { return nil }
            if now < revealAt { return revealAt }
            return now < revealAt + Self.fadeInDuration ? now : nil
        }
    }

    /// When the gap since the last key becomes a hesitation.
    private var revealAt: TimeInterval? {
        lastTapAt.map { $0 + hesitationThreshold }
    }

    /// 0 to 1, slow at both ends.
    private static func eased(_ elapsed: TimeInterval, over duration: TimeInterval) -> Double {
        let progress = min(max(elapsed / duration, 0), 1)
        return progress * progress * (3 - 2 * progress)
    }
}
