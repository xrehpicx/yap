import CoreGraphics
import Foundation

// When something is felt under a moving finger, and when it is better left out. Which key a
// finger is on is kept only to tell it from the next one, and is forgotten as the finger lifts.

// MARK: - A Swipe

/// Turns the path of one swipe into ticks.
///
/// A fast finger crosses a dozen keys in a third of a second. Played one for one that is a buzz,
/// so a tick needs both time and distance from the last, more time the faster the finger goes, and
/// what comes too soon is dropped, never saved up.
public struct YapSwipeHapticTicker: Sendable {
    /// The finger turned if it goes on at more than this from where it was heading, in radians.
    static let cornerAngle = 55 * Double.pi / 180
    /// How far it goes before its heading is looked at again. Less, and a trembling finger turns.
    static let headingStep = 12.0
    /// Points a second. Up to the first a swipe is at its fullest, from the second at its thinnest.
    static let speedRange = 700.0...2_200.0
    /// What is left of a tick's strength, and how many times as long it takes to the next, at the
    /// far end of `speedRange`.
    static let fastestStrength = 0.65
    static let fastestInterval = 1.8

    public var spec: SwipeHapticSpec
    /// A finger is on its way.
    public private(set) var isActive = false

    private var key: YapKeyID?
    private var sample: (point: CGPoint, time: TimeInterval) = (.zero, 0)
    private var speed = 0.0
    private var tick: (point: CGPoint, time: TimeInterval) = (.zero, 0)
    private var turnPoint = CGPoint.zero
    private var heading: Double?

    public init(spec: SwipeHapticSpec) {
        self.spec = spec
    }

    /// A finger turned out to be swiping.
    ///
    /// - Parameters:
    ///   - time: when the finger was there, as its touch says.
    ///   - now: when this is dealt with. After a busy moment several points come at once, with
    ///     times of their own: what is played is held apart by this clock.
    public mutating func began(at point: CGPoint, key: YapKeyID?, time: TimeInterval, now: TimeInterval) {
        cancelled()
        guard spec.enabled, spec.style != .off, Self.isReal(point, time, now) else { return }
        isActive = true
        self.key = key
        sample = (point, time)
        // The key it landed on was felt already.
        tick = (point, now)
        turnPoint = point
    }

    /// The finger went on. What to play, if anything.
    public mutating func moved(to point: CGPoint, key: YapKeyID?, time: TimeInterval, now: TimeInterval) -> YapHapticTap? {
        guard isActive, Self.isReal(point, time, now) else { return nil }
        measure(point, at: time)
        let turned = turns(at: point)
        let crossed = key != nil && key != self.key
        if crossed { self.key = key }

        let share: Double
        switch spec.style {
        case .off, .commitOnly:
            return nil
        case .silky:
            guard turned else { return nil }
            share = 1
        case .grain:
            share = 0.8
        case .detent:
            guard turned || crossed else { return nil }
            share = turned ? 1.3 : 1
        }
        let haste = YapBounds.smoothstep(speed, from: Self.speedRange.lowerBound, to: Self.speedRange.upperBound)
        guard now - tick.time >= spec.cadence.minimumInterval * (1 + (Self.fastestInterval - 1) * haste),
              turned || Self.distance(tick.point, point) >= spec.cadence.minimumTravel else { return nil }
        tick = (point, now)
        return tap(spec.glideIntensity * share * (1 - (1 - Self.fastestStrength) * haste))
    }

    /// Something else was just felt under the same finger, such as a home key: the next tick
    /// keeps its distance from that too.
    public mutating func gaveWay(at now: TimeInterval) {
        if isActive, now.isFinite { tick.time = max(tick.time, now) }
    }

    /// The finger lifted and a word went in. Once for each swipe.
    public mutating func committed() -> YapHapticTap? {
        guard isActive else { return nil }
        cancelled()
        return tap(spec.wordCommitIntensity)
    }

    /// The swipe came to nothing, or is over: nothing more is felt of it.
    public mutating func cancelled() {
        self = YapSwipeHapticTicker(spec: spec)
    }

    // MARK: The path

    private mutating func measure(_ point: CGPoint, at time: TimeInterval) {
        let elapsed = time - sample.time
        guard elapsed > 0 else { return }
        // Half of what it was: one sample is a jumpy thing to go by.
        speed = (speed + Self.distance(sample.point, point) / elapsed) / 2
        sample = (point, time)
    }

    private mutating func turns(at point: CGPoint) -> Bool {
        guard Self.distance(turnPoint, point) >= Self.headingStep else { return false }
        let next = atan2(Double(point.y - turnPoint.y), Double(point.x - turnPoint.x))
        turnPoint = point
        guard let heading else {
            heading = next
            return false
        }
        let bend = (next - heading).remainder(dividingBy: 2 * .pi)
        guard abs(bend) <= Self.cornerAngle else {
            self.heading = next
            return true
        }
        // The heading trails behind the finger: a corner taken round adds up to a turn, and a
        // long, gentle bow does not.
        self.heading = heading + bend / 2
        return false
    }

    private func tap(_ intensity: Double) -> YapHapticTap? {
        YapHapticTap(intensity: intensity, sharpness: spec.glideSharpness, fallbackStyle: spec.fallbackStyle)
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        hypot(Double(b.x - a.x), Double(b.y - a.y))
    }

    private static func isReal(_ point: CGPoint, _ time: TimeInterval, _ now: TimeInterval) -> Bool {
        point.x.isFinite && point.y.isFinite && time.isFinite && now.isFinite
    }
}

// MARK: - A Key Coming Up

/// Leaves out a key's release where it would run into the press beside it.
public struct YapKeyUpHapticGate: Sendable {
    /// Two thumbs overlap: one key comes up just as the next goes down.
    public static let minimumInterval: TimeInterval = 0.045

    private var lastDown = -TimeInterval.infinity

    public init() {}

    public mutating func keyWentDown(at time: TimeInterval) { lastDown = time }

    public func allowsKeyUp(at time: TimeInterval) -> Bool { time - lastDown >= Self.minimumInterval }
}

public extension YapTouchRole {
    /// What kind of key is felt coming up under a finger that did this. `nil` for a finger that
    /// went on to do something else than press a key, and for the microphone, which would hear it.
    var releaseFeedback: YapKeyFeedbackKind? {
        switch self {
        case .character: return .character
        case .spacebar(isTrackpad: false): return .space
        case .backspace: return .delete
        case .shiftChord, .layerChord: return .modifier
        case .action(let key): return key == .mic ? nil : .modifier
        case .spacebar(isTrackpad: true), .backspaceSweep, .glide, .alternatePicker: return nil
        }
    }
}
