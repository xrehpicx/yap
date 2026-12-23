import Foundation

/// Plays the taps of typing on a haptic engine while there is one, and on UIKit's generators until
/// then.
///
/// A key never waits for an engine. One is asked for as the keyboard appears, or with the first
/// tap; what is pressed before it answers is played on the generators. It is let go of when nobody
/// has typed for a while and when the keyboard goes, so that none is held in an app that is only
/// being read.
@MainActor
public final class YapTypingHapticPlayer {
    /// How long an engine stays after the last tap: longer than a pause for thought.
    public static let linger: TimeInterval = 10
    /// An engine that failed this often in a row is not asked for again while the keyboard is up.
    public static let maximumFailures = 2

    private let makeEngine: () -> any YapTactileEngine
    private let fallback: (YapHapticTap) -> Void
    private let now: () -> TimeInterval
    private let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void

    /// Taken to be so until an engine says otherwise.
    public private(set) var supportsHaptics = true
    private var failures = 0
    private var engine: (any YapTactileEngine)?
    private var isRunning = false
    private var lastUse: TimeInterval = 0

    /// - Parameters:
    ///   - fallback: plays a tap on UIKit's generators, at once.
    ///   - now: a clock that only goes forward.
    ///   - after: runs something on the main thread, this much later.
    public init(
        makeEngine: @escaping () -> any YapTactileEngine,
        fallback: @escaping (YapHapticTap) -> Void,
        now: @escaping () -> TimeInterval,
        after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void
    ) {
        self.makeEngine = makeEngine
        self.fallback = fallback
        self.now = now
        self.after = after
    }

    /// Whether an engine is held.
    public var holdsEngine: Bool { engine != nil }

    /// Asks for an engine, if there is none and one can be had. Answers at once.
    public func wake() {
        guard engine == nil, supportsHaptics, failures < Self.maximumFailures else { return }
        let engine = makeEngine()
        self.engine = engine
        lastUse = now()
        engine.onStop = { [weak self, weak engine] in
            guard let self, let engine, self.engine === engine else { return }
            self.letGo()
        }
        engine.start { [weak self] answer in
            guard let self, self.engine === engine else { return engine.stop() }
            switch answer {
            case .started:
                self.isRunning = true
            case .unsupported:
                self.supportsHaptics = false
                self.letGo()
            case .failed:
                self.failures += 1
                self.letGo()
            }
        }
        letGoLater(engine, in: Self.linger)
    }

    public func play(_ tap: YapHapticTap) {
        guard let engine, isRunning else {
            wake()
            return fallback(tap)
        }
        lastUse = now()
        engine.play([tap.note]) { [weak self, weak engine] in
            guard let self, let engine, self.engine === engine else { return }
            self.failures += 1
            self.letGo()
            self.fallback(tap)
        }
    }

    /// The keyboard goes away, or haptics were turned off.
    public func rest() {
        failures = 0
        letGo()
    }

    /// One look at a time, however many taps there are in between.
    private func letGoLater(_ engine: any YapTactileEngine, in delay: TimeInterval) {
        after(delay) { [weak self, weak engine] in
            guard let self, let engine, self.engine === engine else { return }
            let left = self.lastUse + Self.linger - self.now()
            guard left <= 0 else { return self.letGoLater(engine, in: left) }
            // It did what it was there for.
            if self.isRunning { self.failures = 0 }
            self.letGo()
        }
    }

    private func letGo() {
        engine?.onStop = nil
        engine?.stop()
        engine = nil
        isRunning = false
    }
}
