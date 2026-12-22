import Foundation

// Second Click: after the click that ends a dictation there is a short moment in which another
// click still belongs to the same take. A quick one writes it and sends it. Holding it carries
// on talking, with nothing lost in between.
//
// The engine owns no timer and no audio. It is told what the key did and when, and answers
// with what to do. Times come from a clock that only runs forward, and `nextWake` says when to
// call `tick` next.

/// How the dictation key works.
public enum YapSecondClickStyle: Equatable, Sendable {
    /// One click starts a take, the next one stops it.
    case toggle
    /// Talking lasts as long as the key is down.
    case hold
}

public struct YapSecondClickTiming: Equatable, Sendable {
    public static let standard = YapSecondClickTiming()

    /// How long after the stop a second click still counts. Every take waits this long before
    /// it is written, so it is kept under 0.6 seconds whatever is asked for.
    public let window: TimeInterval
    /// A press this long is a hold, a shorter one is a click.
    public let holdThreshold: TimeInterval

    public init(window: TimeInterval = 0.45, holdThreshold: TimeInterval = 0.25) {
        self.window = YapFableTime.clamp(window, to: 0.1...0.6, fallback: 0.45)
        self.holdThreshold = YapFableTime.clamp(holdThreshold, to: 0.1...0.6, fallback: 0.25)
    }
}

/// What to do now. Takes are numbered, so an answer that comes back late can be told apart.
public enum YapSecondClickAction: Equatable, Sendable {
    /// Start recording a new take.
    case start(take: Int)
    /// The take ended at `audioEndsAt`, but may not be over. Transcribing can begin at once.
    /// Keep the microphone running and write nothing until `commit`.
    case openWindow(take: Int, audioEndsAt: TimeInterval, closesAt: TimeInterval)
    /// The same take goes on. Everything recorded since `audioFrom` belongs to it.
    case extend(take: Int, audioFrom: TimeInterval)
    /// Stop the microphone and write the take. What was recorded after `audioEndsAt` is not
    /// part of it; `nil` means all of it is. With `send`, press Return afterwards.
    case commit(take: Int, audioEndsAt: TimeInterval?, send: Bool)
    /// Stop the microphone and throw the take away.
    case cancel(take: Int)
}

public struct YapSecondClickEngine: Equatable, Sendable {
    private enum Phase: Equatable, Sendable {
        case idle
        /// `isHeld`: letting go ends it. `isExtension`: it was already stopped once.
        case recording(take: Int, since: TimeInterval, isHeld: Bool, isExtension: Bool)
        case window(take: Int, stoppedAt: TimeInterval)
        /// The second press is down, and may still turn out to be a click or a hold.
        case secondPress(take: Int, stoppedAt: TimeInterval, pressedAt: TimeInterval)
    }

    public let style: YapSecondClickStyle
    public let timing: YapSecondClickTiming
    public private(set) var privacy: YapFablePrivacy

    private var phase = Phase.idle
    private var isDown = false
    private var lastTake = 0
    private var latest: TimeInterval = 0
    /// Until then a click is one too many for the last take, not the start of another.
    private var spentUntil: TimeInterval?

    public init(style: YapSecondClickStyle, privacy: YapFablePrivacy, timing: YapSecondClickTiming = .standard) {
        self.style = style
        self.privacy = privacy
        self.timing = timing
    }

    /// The take being recorded or waiting for a second click.
    public var activeTake: Int? {
        switch phase {
        case .idle: return nil
        case .recording(let take, _, _, _), .window(let take, _), .secondPress(let take, _, _): return take
        }
    }

    /// The microphone has to be running: during a take, and during its window.
    public var needsMicrophone: Bool { activeTake != nil }

    /// When to call `tick`, if nothing else happens first.
    public var nextWake: TimeInterval? {
        switch phase {
        case .idle, .recording: return nil
        case .window(_, let stoppedAt): return stoppedAt + timing.window
        case .secondPress(_, _, let pressedAt): return pressedAt + timing.holdThreshold
        }
    }

    // MARK: - The key

    /// - Parameter isRepeat: the system's own key repeat, which is not a click.
    public mutating func press(at time: TimeInterval, isRepeat: Bool = false) -> [YapSecondClickAction] {
        guard !isRepeat else { return [] }
        // Two presses in a row: the release in between never arrived.
        var actions = isDown ? release(at: time) : []
        isDown = true
        guard YapFableTime.isValid(time) else { return actions + settle() }
        let now = advance(to: time)

        if case .window(let take, let stoppedAt) = phase {
            // An event from before the stop is a leftover, not an answer to it.
            guard time >= stoppedAt else { return actions }
            if now <= stoppedAt + timing.window + YapFableTime.slack {
                phase = .secondPress(take: take, stoppedAt: stoppedAt, pressedAt: now)
                return actions
            }
            // The timer is late. The take was over before this press.
            actions += expire(take: take, stoppedAt: stoppedAt)
        }

        switch phase {
        case .recording(let take, let since, isHeld: false, _):
            return actions + stop(take: take, since: since, isExtension: false, at: now)
        case .idle:
            guard !privacy.silencesMicrophone else { return actions }
            // Compared by when the key went down, not by when the news arrived. While the key
            // is held to talk a new press always is a new take: dropping it would drop speech.
            if style == .toggle, let spentUntil, time <= spentUntil + YapFableTime.slack { return actions }
            lastTake &+= 1
            spentUntil = nil
            phase = .recording(take: lastTake, since: now, isHeld: style == .hold, isExtension: false)
            return actions + [.start(take: lastTake)]
        case .recording, .window, .secondPress:
            return actions
        }
    }

    public mutating func release(at time: TimeInterval) -> [YapSecondClickAction] {
        guard isDown else { return [] }
        isDown = false
        guard YapFableTime.isValid(time) else {
            if case .recording(_, _, isHeld: false, _) = phase { return [] }
            return settle()
        }
        let now = advance(to: time)
        switch phase {
        case .recording(let take, let since, isHeld: true, let isExtension):
            return stop(take: take, since: since, isExtension: isExtension, at: now)
        case .secondPress(let take, let stoppedAt, let pressedAt):
            guard now + YapFableTime.slack >= pressedAt + timing.holdThreshold else {
                return commit(take: take, stoppedAt: stoppedAt, send: true)
            }
            // A hold whose timer never fired. It went on until now.
            return [.extend(take: take, audioFrom: stoppedAt)]
                + stop(take: take, since: pressedAt, isExtension: true, at: now)
        case .idle, .window, .recording:
            return []
        }
    }

    /// Call at `nextWake`. Calling it early, late or twice does no harm.
    public mutating func tick(at time: TimeInterval) -> [YapSecondClickAction] {
        guard YapFableTime.isValid(time) else { return [] }
        let now = advance(to: time)
        guard let wake = nextWake, now + YapFableTime.slack >= wake else { return [] }
        switch phase {
        case .window(let take, let stoppedAt):
            return expire(take: take, stoppedAt: stoppedAt)
        case .secondPress(let take, let stoppedAt, let pressedAt):
            phase = .recording(take: take, since: pressedAt, isHeld: true, isExtension: true)
            return [.extend(take: take, audioFrom: stoppedAt)]
        case .idle, .recording:
            return []
        }
    }

    // MARK: - Everything else

    /// Escape, a microphone that failed, or anything else that ends the take without text.
    public mutating func cancel() -> [YapSecondClickAction] {
        guard let take = activeTake else { return [] }
        phase = .idle
        return [.cancel(take: take)]
    }

    /// Privacy Mute (or not knowing) ends a take there and then, and none starts.
    ///
    /// Under a lock dictation still works, as it does everywhere in Yap, but without the
    /// second click: no audio is kept past the stop and nothing is sent.
    public mutating func setPrivacy(_ new: YapFablePrivacy) -> [YapSecondClickAction] {
        privacy = new
        if new.silencesMicrophone { return cancel() }
        guard new.hidesContent else { return [] }
        switch phase {
        case .window(let take, let stoppedAt), .secondPress(let take, let stoppedAt, _):
            return expire(take: take, stoppedAt: stoppedAt)
        case .idle, .recording:
            return []
        }
    }

    /// Never back: an event that arrives out of order counts as happening now.
    private mutating func advance(to time: TimeInterval) -> TimeInterval {
        latest = max(latest, time)
        return latest
    }

    private mutating func stop(
        take: Int, since: TimeInterval, isExtension: Bool, at now: TimeInterval
    ) -> [YapSecondClickAction] {
        // Where the key is held to talk, a quick tap is not a take that was finished. Yap uses
        // it for hands-free dictation, so the next press must stay a press of its own.
        let isQuickTap = style == .hold && !isExtension && now + YapFableTime.slack < since + timing.holdThreshold
        guard !privacy.hidesContent, !isQuickTap else { return expire(take: take, stoppedAt: now) }
        phase = .window(take: take, stoppedAt: now)
        return [.openWindow(take: take, audioEndsAt: now, closesAt: now + timing.window)]
    }

    private mutating func expire(take: Int, stoppedAt: TimeInterval) -> [YapSecondClickAction] {
        commit(take: take, stoppedAt: stoppedAt, send: false)
    }

    private mutating func commit(take: Int, stoppedAt: TimeInterval, send: Bool) -> [YapSecondClickAction] {
        phase = .idle
        spentUntil = stoppedAt + timing.window
        return [.commit(take: take, audioEndsAt: stoppedAt, send: send)]
    }

    /// An event without a usable time. The microphone must not stay on because of it, and
    /// nothing is sent on a guess: what there is gets written, plainly.
    private mutating func settle() -> [YapSecondClickAction] {
        defer { phase = .idle }
        switch phase {
        case .idle: return []
        case .recording(let take, _, _, _): return [.commit(take: take, audioEndsAt: nil, send: false)]
        case .window(let take, let stoppedAt), .secondPress(let take, let stoppedAt, _):
            return expire(take: take, stoppedAt: stoppedAt)
        }
    }
}
