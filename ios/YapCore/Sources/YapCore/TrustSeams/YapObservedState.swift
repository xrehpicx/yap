import Foundation

// "Say How Old the Truth Is". When a paired device does not answer, Yap knows what it was
// doing a moment ago and not what it is doing now. That is what gets shown: `recording, as of
// 40 s ago`, never a made-up `standby`.

/// What another device was last seen doing, and how long ago.
///
/// Times are seconds on any one clock: always the same one, this device's own, and best one
/// that is never set back, such as `ProcessInfo.systemUptime`. Pass the time something arrived
/// here, read as it arrives and not when it is handed on. Do not pass a time the other device
/// sent.
///
/// Time only moves forward here: an answer older than the last thing taken in, be that an
/// answer or a timeout, came too late and changes nothing. That goes by arrival. If requests
/// can overtake each other, drop the answer to one that was sent before the last one answered.
/// To begin again on another clock, begin with `unobserved`.
public enum YapObservedState<Value: Equatable & Sendable>: Equatable, Sendable {
    /// Nothing has been heard yet.
    case unobserved
    case fresh(Value, observedAt: TimeInterval)
    /// It was so then. Nothing has been heard since.
    case stale(lastObserved: Value, observedAt: TimeInterval, ageSeconds: TimeInterval)

    // MARK: Reading

    /// The value, while it can still be taken for how things are.
    public var currentValue: Value? {
        if case .fresh(let value, _) = self { return value }
        return nil
    }

    /// The last value heard, however old.
    public var lastObservedValue: Value? {
        switch self {
        case .unobserved: return nil
        case .fresh(let value, _): return value
        case .stale(let value, _, _): return value
        }
    }

    public var observedAt: TimeInterval? {
        switch self {
        case .unobserved: return nil
        case .fresh(_, let time): return time
        case .stale(_, let time, _): return time
        }
    }

    // MARK: Hearing from the other device

    /// A poll was answered. Returns false, and changes nothing, for a time that is not one and
    /// for an answer older than the last answer or timeout.
    @discardableResult
    public mutating func adoptPoll(_ value: Value, at now: TimeInterval) -> Bool {
        guard Self.isTime(now), !isOutOfDate(now) else { return false }
        self = .fresh(value, observedAt: now)
        return true
    }

    private func isOutOfDate(_ time: TimeInterval) -> Bool {
        switch self {
        case .unobserved: return false
        case .fresh(_, let last): return time < last
        // The age was worked out at the last timeout, so this is that timeout's time. Compared
        // as a difference, which is how the age was made, so that nothing is lost to rounding.
        case .stale(_, let last, let age): return time < last || time - last < age
        }
    }

    /// The answer to an action ("recording started") says as much as a poll does. Taking it in
    /// the same way means one lost poll right afterwards leaves the session on screen.
    @discardableResult
    public mutating func adoptActionResponse(_ value: Value, at now: TimeInterval) -> Bool {
        adoptPoll(value, at: now)
    }

    // MARK: Not hearing from it

    /// A poll went unanswered. What was last seen is kept, with its age. This never counts as
    /// too late: at worst something is called old that is not.
    public mutating func pollTimedOut(at now: TimeInterval) {
        guard let value = lastObservedValue, let time = observedAt else { return }
        self = .stale(lastObserved: value, observedAt: time, ageSeconds: age(at: now))
    }

    /// Lets a value that is older than `window` go stale, and brings the age of a stale one up
    /// to date. A stale value never turns fresh by itself.
    public mutating func refresh(at now: TimeInterval, freshFor window: TimeInterval) {
        if case .fresh(_, let time) = self, Self.isTime(now), Self.isTime(time), now >= time,
           window.isFinite, now - time <= window {
            return
        }
        pollTimedOut(at: now)
    }

    /// Never negative, and always a number. If the clock was set back there is no telling how
    /// much time went by, so the age stays at what was already known. It never gets smaller: it is
    /// also what tells a late answer from a new one.
    private func age(at now: TimeInterval) -> TimeInterval {
        var known: TimeInterval = 0
        if case .stale(_, _, let age) = self, Self.isTime(age) { known = age }
        guard let time = observedAt, Self.isTime(time), Self.isTime(now), now >= time else { return known }
        return max(known, now - time)
    }

    private static func isTime(_ time: TimeInterval) -> Bool { time.isFinite && time >= 0 }

    // MARK: Saying it

    /// `recording`, or `recording, as of 40 s ago`, or nil when there is nothing to go by.
    public func statusText(_ describe: (Value) -> String) -> String? {
        switch self {
        case .unobserved: return nil
        case .fresh(let value, _): return describe(value)
        case .stale(let value, _, let age): return "\(describe(value)), as of \(YapObservedAge.text(age))"
        }
    }
}

public enum YapObservedAge {
    /// `40 s ago`, `3 min ago`, `2 h ago`, `5 d ago`.
    public static func text(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "some time ago" }
        switch seconds {
        case ..<1: return "a moment ago"
        case ..<60: return "\(Int(seconds)) s ago"
        case ..<3_600: return "\(Int(seconds / 60)) min ago"
        case ..<86_400: return "\(Int(seconds / 3_600)) h ago"
        case ..<(86_400 * 365): return "\(Int(seconds / 86_400)) d ago"
        default: return "over a year ago"
        }
    }
}

/// The value may be a title or a line of transcript, so it is not printed.
extension YapObservedState: YapRedactedDebugOutput {
    public var redactedSummary: String {
        switch self {
        case .unobserved: return "unobserved"
        case .fresh: return "fresh"
        case .stale(_, _, let age): return "stale(\(YapObservedAge.text(age)))"
        }
    }
}
