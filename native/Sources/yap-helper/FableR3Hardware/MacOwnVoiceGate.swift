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

    /// Out of order by less than this is one thread being late. By more, the clock started over.
    private static let clockRestartSeconds = 0.5
    private static let latestTime = 1e12

    let tailSeconds: Double
    private var windows: [Window] = []
    private var latest: Double?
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
        guard let now = observed(now) else { return nil }
        let id = nextID
        nextID &+= 1
        insert(Window(id: id, start: now, end: now + Self.lease(expectedDuration, or: sound.standardLease)))
        return Token(id: id)
    }

    /// It is still playing, and will be for `expectedDuration` from now.
    mutating func renew(_ token: Token, at now: TimeInterval, expectedDuration: Double? = nil) {
        guard let now = observed(now), let index = index(of: token) else { return }
        let end = now + Self.lease(expectedDuration, or: MacOwnSound.speech.standardLease)
        if now <= windows[index].end + tailSeconds {
            windows[index].end = end
        } else {
            // Nobody said a word for longer than it was believed. What was heard in between
            // stays somebody's.
            windows[index].id = nil
            insert(Window(id: token.id, start: now, end: end))
        }
    }

    /// It stopped, or was stopped. Only ever makes it shorter: said long after the fact, this
    /// does not claim what was heard since.
    mutating func end(_ token: Token, at now: TimeInterval) {
        guard let now = observed(now), let index = index(of: token) else { return }
        windows[index].end = min(windows[index].end, max(windows[index].start, now))
        windows[index].id = nil
    }

    /// Tells the time, without anything having begun or ended: forgets what is long past, and
    /// notices a clock that started over.
    mutating func observe(_ now: TimeInterval) {
        _ = observed(now)
    }

    // MARK: Listening

    /// Whether Yap could be heard at `time`.
    func isAudible(at time: TimeInterval) -> Bool {
        windows.contains { time >= $0.start && time <= $0.end + tailSeconds }
    }

    /// Whose sound it was from `start` to `end`. With times that make no sense, what counts is
    /// whether Yap can be heard now.
    func verdict(from start: TimeInterval, to end: TimeInterval) -> MacOwnVoiceVerdict {
        guard start.isFinite, end.isFinite, start <= end else {
            return latest.map(isAudible(at:)) == true ? .own : .clear
        }
        guard windows.contains(where: { $0.start <= end && $0.end + tailSeconds >= start }) else { return .clear }
        return clearSpans(from: start, to: end).isEmpty ? .own : .partlyOwn
    }

    /// The parts from `start` to `end` in which Yap was silent, in order.
    func clearSpans(from start: TimeInterval, to end: TimeInterval) -> [MacSoundSpan] {
        guard start.isFinite, end.isFinite, start < end else { return [] }
        let heard = windows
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
    private mutating func observed(_ now: Double) -> Double? {
        guard now.isFinite, abs(now) <= Self.latestTime else { return latest }
        if let latest, now < latest - Self.clockRestartSeconds {
            // What is over was on the old clock and means nothing on this one. What can still
            // be heard goes on for as long as it had left.
            windows = windows.compactMap { window in
                guard window.end + tailSeconds > latest else { return nil }
                return Window(id: window.id, start: now, end: now + min(window.end - latest, Self.longestLease))
            }
            self.latest = now
            return now
        }
        latest = max(latest ?? now, now)
        windows.removeAll { $0.end + tailSeconds < now - Self.memorySeconds }
        return now
    }

    private mutating func insert(_ window: Window) {
        if windows.count >= Self.capacity { makeRoom() }
        windows.append(window)
    }

    /// Whether it could not be heard any more, last we knew.
    private func isOver(_ window: Window) -> Bool {
        window.end + tailSeconds <= latest ?? -.infinity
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
    /// somebody may have talked in it.
    private mutating func joinSettled() -> Bool {
        var previous: Int?
        var nearest: (Int, Int)?
        var least = Double.infinity
        for index in windows.indices where windows[index].id == nil || isOver(windows[index]) {
            if let previous {
                let silence = windows[index].start - windows[previous].end
                if silence < least {
                    least = silence
                    nearest = (previous, index)
                }
            }
            previous = index
        }
        guard let nearest, least - tailSeconds < Self.shortestClearSpan else { return false }
        join(nearest.0, nearest.1)
        return true
    }

    /// Everything can still be heard, so it all overlaps now. The two that end soonest are
    /// joined. Their players cannot end or renew them any more: they run out by themselves,
    /// no later than the longer of the two would have, and so within `longestLease`.
    private mutating func joinSoonestToEnd() {
        guard let soonest = windows.indices.min(by: { windows[$0].end < windows[$1].end }),
              let next = windows.indices.filter({ $0 != soonest }).min(by: { windows[$0].end < windows[$1].end })
        else { return }
        join(min(soonest, next), max(soonest, next))
    }

    private mutating func join(_ earlier: Int, _ later: Int) {
        let joined = windows.remove(at: later)
        windows[earlier].end = max(windows[earlier].end, joined.end)
        windows[earlier].id = nil
    }
}
