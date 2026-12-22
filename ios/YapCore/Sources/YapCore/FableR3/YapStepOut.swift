import Foundation

// Step Out: the user leaves a meeting, or the room Ambient is listening to, for a call or a
// coffee. Recording goes on for the others. Until they are back nothing that is heard is
// taken for theirs: not their voice, and not a promise they made.
//
// All times are seconds into the session.

public enum YapStepOutReason: String, CaseIterable, Equatable, Sendable {
    case phoneCall
    case breakTime
    case other
}

public struct YapStepOutMarker: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case steppedOut
        /// Back after `awayFor` seconds.
        case returned(awayFor: TimeInterval)
        /// The session ended first.
        case endedWhileOut(awayFor: TimeInterval)
    }

    public let kind: Kind
    public let at: TimeInterval
    /// `nil` when it was not given, or when a lock was on.
    public let reason: YapStepOutReason?
}

public struct YapStepOut: Equatable, Sendable {
    public enum Presence: Equatable, Sendable {
        case noSession
        case present
        case out(since: TimeInterval)
    }

    /// Stretches of a session in order, none overlapping. The last one may still be going on.
    private struct Stretches: Equatable, Sendable {
        private(set) var closed: [ClosedRange<TimeInterval>] = []
        private(set) var openSince: TimeInterval?

        mutating func open(at time: TimeInterval) {
            if openSince == nil { openSince = time }
        }

        mutating func close(at time: TimeInterval) -> ClosedRange<TimeInterval>? {
            guard let start = openSince else { return nil }
            let stretch = start...max(start, time)
            openSince = nil
            closed.append(stretch)
            return stretch
        }

        /// Whether any of `start...end` is in one. Touching the edge of one is not.
        func overlap(_ start: TimeInterval, _ end: TimeInterval) -> Bool {
            if let openSince, end > openSince || start >= openSince { return true }
            // The first stretch that ends after `start`. In order, so halving finds it.
            var low = 0, high = closed.count
            while low < high {
                let middle = low + (high - low) / 2
                if closed[middle].upperBound > start { high = middle } else { low = middle + 1 }
            }
            guard low < closed.count else { return false }
            return closed[low].lowerBound < end || closed[low].lowerBound <= start
        }
    }

    private enum Session: Equatable, Sendable {
        case none
        case running
        case ended(at: TimeInterval)
    }

    private var session = Session.none
    private var privacy: YapFablePrivacy
    private var latest: TimeInterval = 0
    private var out = Stretches()
    /// While a lock or the mute was on. Those stay without attribution after it is lifted.
    private var withheld = Stretches()
    private var reason: YapStepOutReason?
    private var markers: [YapStepOutMarker] = []

    public init(privacy: YapFablePrivacy) {
        self.privacy = privacy
    }

    public var presence: Presence {
        guard session == .running else { return .noSession }
        return out.openSince.map(Presence.out(since:)) ?? .present
    }

    /// The markers for the timeline, oldest first. None while the timeline is locked.
    public var timeline: [YapStepOutMarker] {
        privacy.hidesContent ? [] : markers
    }

    // MARK: - The session

    /// Forgets the last session.
    public mutating func beginSession() {
        self = YapStepOut(privacy: privacy)
        session = .running
        if !privacy.isOpen { withheld.open(at: 0) }
    }

    /// Attribution can still be asked about afterwards: speakers are often told apart only
    /// once a meeting is over.
    public mutating func endSession(at time: TimeInterval) {
        guard session == .running else { return }
        let now = advance(to: time)
        if let stretch = out.close(at: now) {
            markers.append(YapStepOutMarker(
                kind: .endedWhileOut(awayFor: stretch.upperBound - stretch.lowerBound), at: now,
                reason: privacy.hidesContent ? nil : reason))
        }
        _ = withheld.close(at: now)
        reason = nil
        session = .ended(at: now)
    }

    /// Going on is up to the caller to say again: a lock that lifts does not bring the user
    /// back, and a user who comes back does not lift a lock.
    public mutating func setPrivacy(_ new: YapFablePrivacy, at time: TimeInterval) {
        privacy = new
        guard session == .running else { return }
        let now = advance(to: time)
        if !new.isOpen {
            withheld.open(at: now)
        } else if YapFableTime.isValid(time) {
            _ = withheld.close(at: now)
        }
        // Lifted at a moment nobody knows: attribution stays off until it is said again.
    }

    // MARK: - Out and back

    /// Returns the new marker, or `nil` when there is no session or the user is out already.
    /// Works under a lock, since it only ever withholds more, but then keeps no reason.
    @discardableResult
    public mutating func stepOut(_ why: YapStepOutReason? = nil, at time: TimeInterval) -> YapStepOutMarker? {
        guard session == .running, out.openSince == nil else { return nil }
        let now = advance(to: time)
        out.open(at: now)
        reason = privacy.hidesContent ? nil : why
        let marker = YapStepOutMarker(kind: .steppedOut, at: now, reason: reason)
        markers.append(marker)
        return marker
    }

    /// Returns the new marker, or `nil` when the user was not out, or the time makes no sense:
    /// then they stay out, rather than being put back at a moment nobody knows.
    @discardableResult
    public mutating func stepBack(at time: TimeInterval) -> YapStepOutMarker? {
        guard session == .running, YapFableTime.isValid(time) else { return nil }
        let now = advance(to: time)
        guard let stretch = out.close(at: now) else { return nil }
        let marker = YapStepOutMarker(
            kind: .returned(awayFor: stretch.upperBound - stretch.lowerBound), at: now,
            reason: privacy.hidesContent ? nil : reason)
        reason = nil
        markers.append(marker)
        return marker
    }

    // MARK: - Attribution

    /// Whether something said from `start` to `end` may be taken for the user's: their voice,
    /// and open loops in their name. Any part of it while they were out, or while a lock or the
    /// mute was on, is enough for no. So is a lock that is on now, or a time that makes no sense.
    public func mayAttributeToUser(from start: TimeInterval, to end: TimeInterval) -> Bool {
        guard privacy.isOpen, YapFableTime.isValid(start), YapFableTime.isValid(end), start <= end else { return false }
        switch session {
        case .none: return false
        case .running: break
        case .ended(let sessionEnd): guard end <= sessionEnd + YapFableTime.slack else { return false }
        }
        return !out.overlap(start, end) && !withheld.overlap(start, end)
    }

    /// Never back. A time that is not one counts as the last one known: withholding a little
    /// too early is the safe mistake.
    private mutating func advance(to time: TimeInterval) -> TimeInterval {
        if YapFableTime.isValid(time) { latest = max(latest, time) }
        return latest
    }
}
