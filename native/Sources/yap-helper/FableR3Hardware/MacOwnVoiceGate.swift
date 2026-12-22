import Foundation

// This Mac's side of `YapOwnVoiceGate.swift` in YapCore, which yap-helper does not link. A change to one
// belongs in the other, and the tests of both packages ask the same of them.

// Yap Knows Its Own Speakers: when Yap itself was making a sound, so that the microphone
// hearing it is not taken for somebody talking.
//
// Whoever plays something says so when it begins and when it ends. Forgetting to say that it
// ended must not leave Yap deaf, so a beginning is only good for a while (`longestLease`) and
// has to be renewed by anything that plays for longer.
//
// It goes by time alone and knows nothing of what was said. Somebody who talks while Yap does
// is not told apart from it.

enum MacOwnSound: String, Equatable, Sendable, CaseIterable {
    /// A brief, or anything else read aloud.
    case speech
    /// A recording being played back.
    case playback
    /// A tick, a chime.
    case effect

    /// How long it is believed to go on when nobody says how long it lasts.
    var standardLease: Double { self == .effect ? 1 : 30 }
}

/// From one time to a later one, in seconds.
struct MacSoundSpan: Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval

    init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }
}

enum MacOwnVoiceVerdict: Equatable, Sendable {
    /// Yap was silent throughout.
    case clear
    /// Yap could be heard for part of it. `clearSpans` has the rest.
    case partlyOwn
    /// All of it is Yap, or as good as all of it. Not to be transcribed, kept or searched for
    /// promises.
    case own
}

struct MacOwnVoiceGate: Equatable, Sendable {
    /// One sound, from `begin`.
    struct Token: Equatable, Hashable, Sendable {
        fileprivate let id: UInt64
    }

    private struct Window: Equatable, Sendable {
        /// `nil` once nobody can end or renew it any more.
        var id: UInt64?
        var start: Double
        /// When it ended, or when it is taken to have ended unless it is renewed.
        var end: Double
        /// When its player last said that it is playing.
        var told: Double
        /// It began at a time long past when we were told: told late, or on a new clock.
        var isLate = false
    }

    /// Times that are long past, one after the other. Either somebody is late, or the clock
    /// started over at `first`.
    private struct Restart: Equatable, Sendable {
        var first: Double
        var last: Double
    }

    /// How long the room and the speaker go on after the sound, in seconds.
    static let tails = 0.0...1.0
    static let standardTail = 0.25
    /// A sound is believed to go on for no longer than this without a word from its player.
    static let longestLease = 120.0
    /// The most sounds that are remembered at once. With more than this playing, those that
    /// end soonest can no longer be ended or renewed.
    static let capacity = 128
    /// How far back. Words from longer ago than this are not checked any more.
    static let memorySeconds = 600.0
    /// Shorter than this between two of Yap's own sounds is not worth transcribing.
    static let shortestClearSpan = 0.15

    /// Out of order by less than this is nothing to wonder about.
    private static let lateSeconds = 0.5
    /// A clock that started over has to run for this long, with nobody on the old one, before
    /// it is believed. Until then what can be heard counts on both.
    private static let restartProofSeconds = 5.0
    private static let latestTime = 1e12

    let tailSeconds: Double
    private var windows: [Window] = []
    private var latest: Double?
    private var restart: Restart?
    private var nextID: UInt64 = 1

    init(tailSeconds: Double = standardTail) {
        self.tailSeconds = tailSeconds.isFinite
            ? min(max(tailSeconds, Self.tails.lowerBound), Self.tails.upperBound)
            : Self.standardTail
    }

    /// How many sounds are remembered now. Never more than `capacity`.
    var windowCount: Int { windows.count }

    // MARK: Playing

    /// Yap starts making a sound.
    ///
    /// - Parameter expectedDuration: how long it lasts, when that is known. A tick then needs
    ///   no `end`. Longer than `longestLease` has to be renewed.
    /// - Returns: `nil` when there is no telling when that is.
    @discardableResult
    mutating func begin(_ sound: MacOwnSound, at now: TimeInterval, expectedDuration: Double? = nil) -> Token? {
        guard let now = usable(now) else { return nil }
        notice(now)
        let id = nextID
        nextID &+= 1
        insert(id: id, at: now, lasting: Self.lease(expectedDuration, or: sound.standardLease))
        return Token(id: id)
    }

    /// It is still playing, and will be for `expectedDuration` from now. Told late, this changes
    /// no other sound, and nothing its player has said since.
    mutating func renew(_ token: Token, at now: TimeInterval, expectedDuration: Double? = nil) {
        guard let now = usable(now) else { return }
        if !isLate(now) { notice(now) }
        guard let index = index(of: token) else { return }
        let lease = Self.lease(expectedDuration, or: MacOwnSound.speech.standardLease)
        if now < windows[index].start - Self.lateSeconds {
            // Before it began: its player is on a new clock, and goes on there.
            windows[index].end = min(windows[index].end, max(windows[index].start, latest ?? now))
            windows[index].id = nil
            insert(id: token.id, at: now, lasting: lease)
        } else if now > windows[index].end + tailSeconds {
            // Nobody said a word for longer than it was believed. What was heard in between
            // stays somebody's.
            windows[index].id = nil
            insert(id: token.id, at: now, lasting: lease)
        } else if now >= windows[index].told {
            windows[index].end = max(windows[index].start, now + lease)
            windows[index].told = now
        }
    }

    /// It stopped, or was stopped. Only ever makes it shorter: said long after the fact, this
    /// does not claim what was heard since. Changes no other sound, however late it is told.
    mutating func end(_ token: Token, at now: TimeInterval) {
        guard let now = usable(now) else { return }
        if !isLate(now) { notice(now) }
        guard let index = index(of: token) else { return }
        windows[index].end = min(windows[index].end, max(windows[index].start, now))
        windows[index].id = nil
    }

    /// Tells the time, without anything having begun or ended: forgets what is long past, and
    /// notices a clock that started over. One time that comes late changes nothing.
    mutating func observe(_ now: TimeInterval) {
        if let now = usable(now) { notice(now) }
    }

    // MARK: Listening

    /// Whether Yap could be heard at `time`.
    func isAudible(at time: TimeInterval) -> Bool {
        heard.contains { time >= $0.start && time <= $0.end + tailSeconds }
    }

    /// Whose sound it was from `start` to `end`. With times that make no sense, what counts is
    /// whether Yap can be heard now.
    func verdict(from start: TimeInterval, to end: TimeInterval) -> MacOwnVoiceVerdict {
        guard start.isFinite, end.isFinite, start <= end else {
            return [latest, restart?.last].contains { $0.map(isAudible(at:)) == true } ? .own : .clear
        }
        guard heard.contains(where: { $0.start <= end && $0.end + tailSeconds >= start }) else { return .clear }
        return clearSpans(from: start, to: end).isEmpty ? .own : .partlyOwn
    }

    /// The parts from `start` to `end` in which Yap was silent, in order.
    func clearSpans(from start: TimeInterval, to end: TimeInterval) -> [MacSoundSpan] {
        guard start.isFinite, end.isFinite, start < end else { return [] }
        let heard = heard
            .filter { $0.start <= end && $0.end + tailSeconds >= start }
            .sorted { $0.start < $1.start }
        guard !heard.isEmpty else { return [MacSoundSpan(start: start, end: end)] }
        var spans: [MacSoundSpan] = []
        var from = start
        for window in heard {
            if window.start - from >= Self.shortestClearSpan {
                spans.append(MacSoundSpan(start: from, end: window.start))
            }
            from = max(from, window.end + tailSeconds)
        }
        if end - from >= Self.shortestClearSpan { spans.append(MacSoundSpan(start: from, end: end)) }
        return spans
    }

    // MARK: Keeping Track

    private static func lease(_ expected: Double?, or standard: Double) -> Double {
        guard let expected, expected.isFinite, expected >= 0 else { return standard }
        return min(expected, longestLease)
    }

    private func index(of token: Token) -> Int? {
        windows.firstIndex { $0.id == token.id }
    }

    /// The time to go by. A `now` that is no time is the latest that was one.
    private func usable(_ now: Double) -> Double? {
        now.isFinite && abs(now) <= Self.latestTime ? now : latest
    }

    private func isLate(_ now: Double) -> Bool {
        latest.map { now < $0 - Self.lateSeconds } ?? false
    }

    private mutating func notice(_ now: Double) {
        if isLate(now) {
            suspectRestart(at: now)
            return
        }
        // The clock we know still runs, so whatever came late was only late.
        restart = nil
        for index in windows.indices { windows[index].isLate = false }
        latest = max(latest ?? now, now)
        windows.removeAll { $0.end + tailSeconds < now - Self.memorySeconds }
    }

    private mutating func suspectRestart(at now: Double) {
        var suspected = restart ?? Restart(first: now, last: now)
        if now < suspected.last - Self.lateSeconds { suspected = Restart(first: now, last: now) }
        suspected.last = max(suspected.last, now)
        guard suspected.last - suspected.first >= Self.restartProofSeconds else {
            restart = suspected
            return
        }
        // What is over was on the old clock and means nothing on this one.
        windows = windows.filter(\.isLate) + movedOver(to: suspected.first)
        for index in windows.indices { windows[index].isLate = false }
        latest = suspected.last
        restart = nil
    }

    /// What could still be heard on the old clock, on one that started over at `first`. It goes
    /// on for as long as it had left.
    private func movedOver(to first: Double) -> [Window] {
        guard let latest else { return [] }
        return windows.compactMap { window in
            guard !window.isLate, window.end + tailSeconds > latest else { return nil }
            let left = min(window.end - latest, Self.longestLease)
            return Window(id: window.id, start: first, end: first + left, told: first)
        }
    }

    /// Everything that counts as Yap. On both clocks, while it is open which one is right.
    private var heard: [Window] {
        guard let restart else { return windows }
        return windows + movedOver(to: restart.first)
    }

    private mutating func insert(id: UInt64, at now: Double, lasting lease: Double) {
        if windows.count >= Self.capacity { makeRoom() }
        windows.append(Window(id: id, start: now, end: now + lease, told: now, isLate: isLate(now)))
    }

    /// Whether it could not be heard any more, last we knew.
    private func isOver(_ window: Window) -> Bool {
        let now = window.isLate ? restart?.last ?? window.told : latest ?? -.infinity
        return window.end + tailSeconds <= now
    }

    /// What is over makes room first, and only then what can still be heard.
    ///
    /// Whatever is joined belongs to nobody from then on. Were it still one player's, that
    /// player stopping would cut the other one short.
    private mutating func makeRoom() {
        windows.sort { $0.start < $1.start }
        if joinSettled() { return }
        if let oldest = windows.firstIndex(where: isOver) {
            windows.remove(at: oldest)
            return
        }
        joinSoonestToEnd()
    }

    /// Joins two sounds that are over, or that nobody can end any more, if there is nothing
    /// worth transcribing between them. Two with a silence between them are never joined:
    /// somebody may have talked in it. Nor are two that may be on different clocks.
    private mutating func joinSettled() -> Bool {
        var nearest: (Int, Int)?
        var least = Double.infinity
        for isLate in [false, true] {
            var previous: Int?
            for index in windows.indices where windows[index].isLate == isLate {
                guard windows[index].id == nil || isOver(windows[index]) else { continue }
                if let previous {
                    let silence = windows[index].start - windows[previous].end
                    if silence < least {
                        least = silence
                        nearest = (previous, index)
                    }
                }
                previous = index
            }
        }
        guard let nearest, least - tailSeconds < Self.shortestClearSpan else { return false }
        join(nearest.0, nearest.1)
        return true
    }

    /// Everything can still be heard, so what is on one clock overlaps now. The two that end
    /// soonest are joined. Their players cannot end or renew them any more: they run out by
    /// themselves, no later than the longer of the two would have, and so within `longestLease`.
    private mutating func joinSoonestToEnd() {
        for isLate in [false, true] {
            let ending = windows.indices
                .filter { windows[$0].isLate == isLate }
                .sorted { windows[$0].end < windows[$1].end }
            for (sooner, later) in zip(ending, ending.dropFirst())
            where windows[later].start <= windows[sooner].end + tailSeconds {
                join(min(sooner, later), max(sooner, later))
                return
            }
        }
        // Only with times all over the place.
        windows.removeFirst()
    }

    private mutating func join(_ earlier: Int, _ later: Int) {
        let joined = windows.remove(at: later)
        windows[earlier].end = max(windows[earlier].end, joined.end)
        windows[earlier].id = nil
    }
}
