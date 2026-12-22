import Foundation

/// Times stretches of typing on the letter keys, for "When Are You Sharpest?". It is told how
/// many characters went in and when, and never which.
///
/// Every time passed in is a reading of one clock that only goes forward, in seconds.
public struct YapTypingCadenceTracker: Sendable {
    /// A pause longer than this ends a stretch: the user was thinking, or reading.
    static let maximumPause: Double = 2.5
    /// A shorter stretch says nothing about a pace.
    static let minimumSeconds: Double = 8
    static let minimumCharacters = 40
    /// A stretch is cut here, so that a long one is not lost if the keyboard goes.
    static let maximumSeconds: Double = 60
    private static let charactersPerWord = 5.0

    private var startedAt: Double?
    private var latestAt = 0.0
    private var characters = 0
    private let wallClock: @Sendable () -> Date

    /// Privacy Lock, or a field that nothing may be recorded about. Turning it on forgets the
    /// stretch being timed.
    public var isBlocked = true {
        didSet { if isBlocked { forget() } }
    }

    public init(wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.wallClock = wallClock
    }

    /// Characters went in: one for a key, a whole word for a swipe. A sample comes back when a
    /// stretch ended before them.
    public mutating func typed(_ count: Int, at time: Double) -> YapCadenceSample? {
        guard !isBlocked, count > 0, time.isFinite else { return nil }
        var ended: YapCadenceSample?
        if let startedAt, time < latestAt || time - latestAt > Self.maximumPause
            || time - startedAt > Self.maximumSeconds {
            ended = finish()
        }
        if startedAt == nil {
            // The first key only starts the clock: the time it took to reach it is not known.
            startedAt = time
        } else {
            characters += count
        }
        latestAt = time
        return ended
    }

    /// Delete took a character out: it was not typed at any pace.
    public mutating func deleted() {
        if characters > 0 { characters -= 1 }
    }

    /// The stretch is over: the keyboard goes away, or the text was sent.
    public mutating func finish() -> YapCadenceSample? {
        defer { forget() }
        guard !isBlocked, let startedAt, characters >= Self.minimumCharacters else { return nil }
        let seconds = latestAt - startedAt
        guard seconds >= Self.minimumSeconds else { return nil }
        return YapCadenceSample(
            timestamp: wallClock(), source: .keyboard, deviceOrigin: .iphone,
            wordsPerMinute: Double(characters) / Self.charactersPerWord / seconds * 60
        )
    }

    private mutating func forget() {
        startedAt = nil
        latestAt = 0
        characters = 0
    }
}

public extension YapCircadianSampleStore {
    /// What the keyboard timed, in a file of its own: Yap only reads it.
    static func keyboard(in store: YapSharedStore) -> YapCircadianSampleStore {
        YapCircadianSampleStore(
            directory: store.containerURL.appendingPathComponent("KeyboardCadence", isDirectory: true),
            fileName: "typing-cadence.json", maxSamples: 2_000
        )
    }

    /// Saves a stretch of typing, only when it is certain that Privacy Lock is off.
    @discardableResult
    static func recordTyping(_ sample: YapCadenceSample, in store: YapSharedStore, now: Date = Date()) -> Bool {
        guard store.isPrivacyLockConfirmedOff() else { return false }
        return keyboard(in: store).append(sample, now: now)
    }
}
