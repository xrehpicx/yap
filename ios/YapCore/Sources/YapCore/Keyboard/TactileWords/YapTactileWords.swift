import Foundation

// Three things the keyboard says through the fingertip that no key says: the words went in, the
// words were thrown away, and this came from a picture. Each has a shape of its own, so that it
// is told apart without looking.
//
// What a word feels like and who plays it are decided here. The extension has the haptic
// engine and UIKit's generators.

public enum YapTactileWord: String, CaseIterable, Sendable {
    /// Soft, then firm: it is in.
    case committed
    /// Two that fall away: it is gone.
    case discarded
    /// One round, dull thud, unlike the tap of a key.
    case fromPicture
}

// MARK: - The ladder

/// Who plays something. Each one is there for when the one after it is not.
public enum YapTactileRung: Int, Comparable, Sendable {
    /// `UIDevice.playInputClick()`: ordinary keys, and never anything more.
    case inputClick
    /// UIKit's feedback generators.
    case feedbackGenerator
    /// Core Haptics, where the iPhone can and its engine started.
    case coreHaptics

    public static func < (first: YapTactileRung, second: YapTactileRung) -> Bool { first.rawValue < second.rawValue }
}

/// Which rung something is on.
public struct YapTactileLadder: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        case key
        case word(YapTactileWord)
    }

    /// An engine that did not start this often in a row is not asked again while the keyboard
    /// is up.
    public static let maximumFailures = 2

    public var supportsHaptics: Bool
    public private(set) var failures = 0

    public init(supportsHaptics: Bool) {
        self.supportsHaptics = supportsHaptics
    }

    public func rung(for event: Event) -> YapTactileRung {
        switch event {
        case .key: return .inputClick
        case .word: return supportsHaptics && failures < Self.maximumFailures ? .coreHaptics : .feedbackGenerator
        }
    }

    public mutating func engineFailed() { failures += 1 }
    public mutating func enginePlayed() { failures = 0 }
}

// MARK: - What a word feels like

/// One moment of a word, for Core Haptics.
public struct YapTactileNote: Equatable, Sendable {
    /// Seconds after the word began.
    public var time: TimeInterval
    /// Nothing for a tap.
    public var duration: TimeInterval
    public var intensity: Double
    /// 0 is round and dull, 1 is crisp.
    public var sharpness: Double

    public init(time: TimeInterval, duration: TimeInterval = 0, intensity: Double, sharpness: Double) {
        self.time = time
        self.duration = duration
        self.intensity = intensity
        self.sharpness = sharpness
    }
}

/// The same moment for one of UIKit's generators.
public struct YapTactileTap: Equatable, Sendable {
    public var time: TimeInterval
    public var generator: YapHapticGeneratorKind
    public var intensity: Double

    public init(time: TimeInterval, generator: YapHapticGeneratorKind, intensity: Double) {
        self.time = time
        self.generator = generator
        self.intensity = intensity
    }
}

public extension YapTactileWord {
    var notes: [YapTactileNote] {
        switch self {
        case .committed:
            return [
                YapTactileNote(time: 0, intensity: 0.45, sharpness: 0.25),
                YapTactileNote(time: 0.09, intensity: 0.9, sharpness: 0.6)
            ]
        case .discarded:
            return [
                YapTactileNote(time: 0, intensity: 0.7, sharpness: 0.55),
                YapTactileNote(time: 0.11, intensity: 0.3, sharpness: 0.15)
            ]
        case .fromPicture:
            // A tap with a short body under it: round where a key is a click.
            return [
                YapTactileNote(time: 0, intensity: 0.75, sharpness: 0.05),
                YapTactileNote(time: 0, duration: 0.07, intensity: 0.5, sharpness: 0.05)
            ]
        }
    }

    var taps: [YapTactileTap] {
        switch self {
        case .committed:
            return [
                YapTactileTap(time: 0, generator: .soft, intensity: 0.6),
                YapTactileTap(time: 0.09, generator: .medium, intensity: 0.9)
            ]
        case .discarded:
            return [
                YapTactileTap(time: 0, generator: .light, intensity: 0.8),
                YapTactileTap(time: 0.11, generator: .soft, intensity: 0.35)
            ]
        case .fromPicture:
            return [YapTactileTap(time: 0, generator: .soft, intensity: 1)]
        }
    }

    /// How long it takes to say.
    var length: TimeInterval { notes.map { $0.time + $0.duration }.max() ?? 0 }
}

// MARK: - Saying one

/// A haptic engine, as far as this goes. The keyboard's is `CHHapticEngine`.
///
/// `start` answers once, on the main thread. `onStop` is called there when the system took the
/// engine away or reset it.
@MainActor
public protocol YapTactileEngine: AnyObject {
    var onStop: (() -> Void)? { get set }
    func start(_ completion: @escaping @MainActor (Bool) -> Void)
    func play(_ notes: [YapTactileNote]) throws
    func stop()
}

/// Says a word on the highest rung that works.
///
/// The engine is made for a word and let go of right after it. A keyboard that kept one would
/// hold an audio resource in every app the user types in.
@MainActor
public final class YapTactileSpeaker {
    /// A word that has not begun by now is late: it is said with the generators instead.
    public static let startDeadline: TimeInterval = 0.12
    /// How long an engine stays after its last word, for one that follows at once.
    public static let linger: TimeInterval = 0.4

    private let makeEngine: () -> (any YapTactileEngine)?
    private let tap: (YapTactileTap) -> Void
    private let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    public private(set) var ladder: YapTactileLadder
    private var engine: (any YapTactileEngine)?
    private var isRunning = false
    /// Goes up with every word, and when an engine is let go of.
    private var turn = 0

    /// - Parameters:
    ///   - makeEngine: `nil` when there is none to be had.
    ///   - tap: plays one tap on a generator, at once.
    ///   - after: runs something on the main thread, this much later.
    public init(
        supportsHaptics: Bool,
        makeEngine: @escaping () -> (any YapTactileEngine)?,
        tap: @escaping (YapTactileTap) -> Void,
        after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void
    ) {
        ladder = YapTactileLadder(supportsHaptics: supportsHaptics)
        self.makeEngine = makeEngine
        self.tap = tap
        self.after = after
    }

    /// Whether an engine is held. Never for long.
    public var holdsEngine: Bool { engine != nil }

    public func say(_ word: YapTactileWord) {
        turn += 1
        guard ladder.rung(for: .word(word)) == .coreHaptics else { return sayWithTaps(word) }
        if let engine, isRunning { return play(word, on: engine) }
        letGo()
        guard let engine = makeEngine() else {
            ladder.engineFailed()
            return sayWithTaps(word)
        }
        self.engine = engine
        turn += 1
        let asked = turn
        engine.onStop = { [weak self, weak engine] in
            guard let self, let engine, self.engine === engine else { return }
            self.engine = nil
            self.isRunning = false
        }
        engine.start { [weak self] hasStarted in
            guard let self else { return }
            // Said with the generators by now, or the keyboard is gone.
            guard self.turn == asked, self.engine === engine else { return engine.stop() }
            guard hasStarted else { return self.fail(word) }
            self.isRunning = true
            self.play(word, on: engine)
        }
        after(Self.startDeadline) { [weak self] in
            guard let self, self.turn == asked, !self.isRunning else { return }
            self.fail(word)
        }
    }

    /// The keyboard goes away, or memory is short.
    public func rest() {
        turn += 1
        letGo()
    }

    private func play(_ word: YapTactileWord, on engine: any YapTactileEngine) {
        do {
            try engine.play(word.notes)
            ladder.enginePlayed()
        } catch {
            return fail(word)
        }
        let said = turn
        after(word.length + Self.linger) { [weak self] in
            guard let self, self.turn == said else { return }
            self.letGo()
        }
    }

    private func fail(_ word: YapTactileWord) {
        ladder.engineFailed()
        turn += 1
        letGo()
        sayWithTaps(word)
    }

    private func letGo() {
        engine?.onStop = nil
        engine?.stop()
        engine = nil
        isRunning = false
    }

    private func sayWithTaps(_ word: YapTactileWord) {
        let said = turn
        for beat in word.taps {
            guard beat.time > 0 else {
                tap(beat)
                continue
            }
            after(beat.time) { [weak self] in
                // Another word began, or the keyboard is gone.
                guard let self, self.turn == said else { return }
                self.tap(beat)
            }
        }
    }
}
