import Foundation

// "The Shutter". Privacy Lock can come on at any moment: while a summary is being worked out,
// or halfway through a word. What was asked for before that must not show up after it.

// MARK: - Request epochs

/// What a request was allowed to see when it began. Only a shutter can make one.
public struct YapShutterTicket: Equatable, Sendable {
    public let wasLocked: Bool
    public let epoch: UUID

    init(wasLocked: Bool, epoch: UUID) {
        self.wasLocked = wasLocked
        self.epoch = epoch
    }
}

/// Holds whether Privacy Lock is on, and an epoch that is replaced each time it comes on.
///
/// A response is let through only if the lock was off when it was asked for, is off now, and
/// did not come on in between, even if it has gone off again. Safe to use from any thread.
public final class YapPrivacyShutter: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var locked: Bool
    private var epoch = UUID()

    /// Starts closed unless told otherwise: a setting that has not been read yet is no reason
    /// to show anything.
    public init(isPrivacyLocked: Bool = true) {
        locked = isPrivacyLocked
    }

    public var isPrivacyLocked: Bool { lock.withLock { locked } }
    public var shutterEpoch: UUID { lock.withLock { epoch } }

    /// While the lock is on, the keys carry no letters and show no taps (`Glass Blank`).
    public var shouldBlankKeyboardKeys: Bool { isPrivacyLocked }

    public func setPrivacyLocked(_ isLocked: Bool) {
        lock.withLock {
            if isLocked { epoch = UUID() }
            locked = isLocked
        }
    }

    /// Everything on its way is no longer wanted. The lock stays as it is.
    public func reset() {
        lock.withLock { epoch = UUID() }
    }

    public func beginRequest() -> YapShutterTicket {
        lock.withLock { YapShutterTicket(wasLocked: locked, epoch: epoch) }
    }

    public func isOpen(for ticket: YapShutterTicket) -> Bool {
        lock.withLock { !ticket.wasLocked && !locked && ticket.epoch == epoch }
    }

    /// The value, if it may still be seen. Otherwise what `redact` makes of it, which is
    /// nothing at all unless the caller says how to redact it.
    public func acceptResponse<Value>(
        ticket: YapShutterTicket, value: Value, redact: (Value) -> Value? = { _ in nil }
    ) -> Value? {
        isOpen(for: ticket) ? value : redact(value)
    }

    /// Runs `show` only if the value may still be seen, and keeps the lock from coming on
    /// between the check and the showing. `show` must be short and must not wait for another
    /// thread. Returns whether it ran.
    @discardableResult
    public func showResponse<Value>(ticket: YapShutterTicket, value: Value, show: (Value) -> Void) -> Bool {
        lock.withLock {
            guard isOpen(for: ticket) else { return false }
            show(value)
            return true
        }
    }

    public func audioRouteDecision(
        route: YapPrivateAudioRoute, isHandoff: Bool, allowCarSpeaker: Bool
    ) -> YapPrivateAudioDecision {
        YapBoundaryShutter.audioRouteDecision(
            route: route, isPrivacyLocked: isPrivacyLocked, isHandoff: isHandoff, allowCarSpeaker: allowCarSpeaker
        )
    }
}

// MARK: - The word being typed

/// Whether the word being typed may be learned.
///
/// If the lock is on at any point while a word is typed, the whole word is private, including
/// the letters typed before it came on, and it stays so if the lock goes off again before the
/// space. Only `finishWord` clears that.
public struct YapPrivateWordGuard: Equatable, Sendable {
    public private(set) var isCurrentWordPrivate = false

    public init() {}

    /// Call after every key and whenever Privacy Lock changes.
    public mutating func note(textBeforeCursor: String, isPrivacyLocked: Bool) {
        if isPrivacyLocked, YapBoundaryShutter.retroactivePrivateWordRange(in: textBeforeCursor) != nil {
            isCurrentWordPrivate = true
        }
    }

    /// Call when a space, a return or a correction ends the word. Returns whether the word may
    /// be learned.
    public mutating func finishWord(isPrivacyLocked: Bool) -> Bool {
        defer { isCurrentWordPrivate = false }
        return !isPrivacyLocked && !isCurrentWordPrivate
    }
}

// MARK: - Sound

/// Where sound would come out.
public enum YapPrivateAudioRoute: String, CaseIterable, Sendable {
    case earpiece
    case airPods
    /// Wired headphones, or any other pair only the wearer hears.
    case headphones
    case openSpeaker
    case carPlaySpeaker
    /// A route Yap does not recognize. Treated as a room full of people.
    case unknown

    var isHeardByOnePerson: Bool {
        switch self {
        case .earpiece, .airPods, .headphones: return true
        case .openSpeaker, .carPlaySpeaker, .unknown: return false
        }
    }
}

public enum YapPrivateAudioDecision: String, Equatable, Sendable {
    /// Only the person holding the phone hears it.
    case allowPrivatePlayback
    /// Through the car, because they asked for that.
    case allowCarSpeakerPlayback
    /// Wait until the phone is at an ear, or somebody holds the button.
    case pausedAtEarOrHold
    /// Ready, and silent until somebody presses play.
    case paused

    public var playsNow: Bool { self == .allowPrivatePlayback || self == .allowCarSpeakerPlayback }
}

public enum YapBoundaryShutter {
    /// Whether private audio may start by itself. Handed over from another device it never
    /// does, whatever the route.
    public static func audioRouteDecision(
        route: YapPrivateAudioRoute, isPrivacyLocked: Bool, isHandoff: Bool, allowCarSpeaker: Bool
    ) -> YapPrivateAudioDecision {
        if isHandoff { return .paused }
        if route.isHeardByOnePerson { return isPrivacyLocked ? .paused : .allowPrivatePlayback }
        if route == .carPlaySpeaker, allowCarSpeaker, !isPrivacyLocked { return .allowCarSpeakerPlayback }
        return .pausedAtEarOrHold
    }

    /// The word being typed, back to the last space or line break; nil right after one.
    ///
    /// Punctuation does not end it: in `maya@example.com` or `12-34` the first half is as
    /// private as the second.
    public static func retroactivePrivateWordRange(in textBeforeCursor: String) -> Range<String.Index>? {
        let start = textBeforeCursor.lastIndex(where: \.isWhitespace).map { textBeforeCursor.index(after: $0) }
            ?? textBeforeCursor.startIndex
        return start < textBeforeCursor.endIndex ? start..<textBeforeCursor.endIndex : nil
    }
}
