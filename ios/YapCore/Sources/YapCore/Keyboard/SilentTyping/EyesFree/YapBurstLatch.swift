import CoreGraphics
import Foundation

// Blind Burst: two fingers held on the letters, a sentence typed without looking, and what was
// meant put in at once.

/// Whether Burst has the keys, and until when. It reads no clock.
public struct YapBurstLatch: Equatable, Sendable {
    /// Left alone this long, it gives the keys back.
    public static let idleLimit: TimeInterval = 10

    private var lastActivity: TimeInterval?

    public init() {}

    public var isOn: Bool { lastActivity != nil }

    /// When to look at `isIdle(at:)`. `nil` while it is off.
    public var deadline: TimeInterval? { lastActivity.map { $0 + Self.idleLimit } }

    /// The gesture: on, or off again. Returns whether it is on now.
    public mutating func toggle(at time: TimeInterval) -> Bool {
        lastActivity = isOn ? nil : time
        return isOn
    }

    public mutating func keyTyped(at time: TimeInterval) {
        if let lastActivity { self.lastActivity = max(lastActivity, time) }
    }

    public func isIdle(at time: TimeInterval) -> Bool { deadline.map { time >= $0 } ?? false }

    public mutating func end() { lastActivity = nil }
}

/// Finds Burst's own touches on Reed, whose row is one strip and has no keys: two fingers held, and
/// while Burst is on taps, a flick to the right for Space and one to the left for Delete.
///
/// Reed is shown the first finger as it lands, for that may be a tap of its own. Only once a second
/// lands with it is the first taken away, and if they are not held after all Reed is shown both
/// again as they were, late but in order.
public struct YapBurstStripRecognizer: Equatable, Sendable {
    public enum Effect: Equatable, Sendable {
        /// Reed is to forget this finger, which it was shown.
        case withdraw(YapSilentTouch)
        /// These are Reed's after all.
        case replay([YapSilentTouch])
        case held
        case tap(CGPoint, at: TimeInterval)
        case space(at: TimeInterval)
        case delete(at: TimeInterval)
    }

    private struct Finger: Equatable, Sendable {
        var id: UInt64
        var origin: CGPoint
        var began: TimeInterval
        var last: CGPoint
        /// Its tap is out, or it was half of a hold: the rest of it means nothing.
        var isSpent = false
    }

    private var fingers: [Finger] = []
    private var pair: [YapSilentTouch]?
    private var kept: Set<UInt64> = []

    public init() {}

    /// When `tick(at:)` finds the two have been held.
    public var holdDeadline: TimeInterval? {
        guard pair != nil, let first = fingers.map(\.began).min() else { return nil }
        return first + YapGestureResolver.holdDuration
    }

    /// - Parameters:
    ///   - isLatched: Burst is on, and the strip is its own.
    ///   - mayHold: asked when a second finger lands with the first: whether a hold is for Burst here.
    /// - Returns: whether the finger is Burst's, and what to do.
    public mutating func touched(
        _ touch: YapSilentTouch, isLatched: Bool, mayHold: () -> Bool
    ) -> (keeps: Bool, effects: [Effect]) {
        switch touch.phase {
        case .began: return began(touch, isLatched: isLatched, mayHold: mayHold)
        case .moved: return moved(touch, isLatched: isLatched)
        case .ended, .cancelled: return lifted(touch, isLatched: isLatched)
        }
    }

    private mutating func began(
        _ touch: YapSilentTouch, isLatched: Bool, mayHold: () -> Bool
    ) -> (keeps: Bool, effects: [Effect]) {
        var effects: [Effect] = []
        // A third finger: the two were no hold.
        if pair != nil { effects += breakPair(isLatched: isLatched) }
        let isSecond = fingers.count == 1 && !fingers[0].isSpent
            && touch.time - fingers[0].began <= YapGestureResolver.twoFingerWindow
            && Self.distance(fingers[0].origin, fingers[0].last) <= YapGestureResolver.tapSlop
        if isSecond, mayHold() {
            let first = fingers[0]
            pair = [YapSilentTouch(id: first.id, phase: .began, point: first.origin, time: first.began), touch]
            if !isLatched {
                effects.append(.withdraw(YapSilentTouch(id: first.id, phase: .cancelled, point: first.last, time: touch.time)))
            }
            kept.insert(first.id)
            kept.insert(touch.id)
        } else if isLatched {
            // Two thumbs: the first has not come up yet, and it was a tap.
            for place in fingers.indices { effects += tap(place) }
            kept.insert(touch.id)
        }
        fingers.append(Finger(id: touch.id, origin: touch.point, began: touch.time, last: touch.point))
        return (kept.contains(touch.id), effects)
    }

    private mutating func moved(_ touch: YapSilentTouch, isLatched: Bool) -> (keeps: Bool, effects: [Effect]) {
        guard let place = fingers.firstIndex(where: { $0.id == touch.id }) else { return (kept.contains(touch.id), []) }
        fingers[place].last = touch.point
        guard pair != nil else { return (kept.contains(touch.id), []) }
        pair?.append(touch)
        guard Self.distance(fingers[place].origin, touch.point) > YapGestureResolver.tapSlop else { return (true, []) }
        // Said once more by the replay, so it is not for Reed to hear of again now.
        return (true, breakPair(isLatched: isLatched))
    }

    private mutating func lifted(_ touch: YapSilentTouch, isLatched: Bool) -> (keeps: Bool, effects: [Effect]) {
        let isKept = kept.contains(touch.id)
        guard let place = fingers.firstIndex(where: { $0.id == touch.id }) else {
            kept.remove(touch.id)
            return (isKept, [])
        }
        fingers[place].last = touch.point
        var effects: [Effect] = []
        if pair != nil {
            pair?.append(touch)
            effects = breakPair(isLatched: isLatched)
        }
        let finger = fingers[place]
        if isLatched, isKept, !finger.isSpent, touch.phase == .ended {
            // One that landed before it and is still down was typed before it.
            for earlier in 0..<place { effects += tap(earlier) }
            effects += flick(finger, at: touch.time) ?? tap(place)
        }
        fingers.remove(at: place)
        kept.remove(touch.id)
        return (isKept, effects)
    }

    /// Time has gone by. Both are still down where they landed.
    public mutating func tick(at time: TimeInterval) -> [Effect] {
        guard let holdDeadline, time >= holdDeadline else { return [] }
        pair = nil
        for place in fingers.indices { fingers[place].isSpent = true }
        return [.held]
    }

    /// Burst has nothing to do for the hold that was just found: they are Reed's.
    public mutating func forget() {
        // A finger that is down stays with whoever has it until it lifts.
        pair = nil
        for place in fingers.indices { fingers[place].isSpent = true }
    }

    /// Nothing more will be heard of the fingers that are down, not even that they lift. Any that was
    /// kept here would be in the way of the next two for good.
    public mutating func reset() { self = Self() }

    /// Not a hold. While Burst is on they are two taps, and otherwise Reed's.
    private mutating func breakPair(isLatched: Bool) -> [Effect] {
        guard let touches = pair else { return [] }
        pair = nil
        guard !isLatched else { return [] }
        for place in fingers.indices where kept.contains(fingers[place].id) {
            kept.remove(fingers[place].id)
            fingers[place].isSpent = true
        }
        return [.replay(touches)]
    }

    private mutating func tap(_ place: Int) -> [Effect] {
        guard !fingers[place].isSpent else { return [] }
        fingers[place].isSpent = true
        return [.tap(fingers[place].origin, at: fingers[place].began)]
    }

    private func flick(_ finger: Finger, at time: TimeInterval) -> [Effect]? {
        let dx = finger.last.x - finger.origin.x, dy = finger.last.y - finger.origin.y
        guard Self.distance(finger.origin, finger.last) >= YapReedGestureArbiter.flickDistance else { return nil }
        // Up and down are Shift and the numbers on Reed, and nothing here.
        guard abs(dx) > abs(dy) else { return [] }
        return [dx > 0 ? .space(at: time) : .delete(at: time)]
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}
