import CoreGraphics
import Foundation

/// One thing for the keyboard to do. They come in the order they are to be done in.
public enum YapReedEffect: Equatable, Sendable {
    // The word being typed: `YapReedDecoder`.
    /// `append(_:)`.
    case tap(CGPoint)
    /// `append(YapReedTap(pinned:at:))`.
    case pin(Character, at: CGPoint)
    /// `removeLast()`.
    case removeLastTap
    /// `finalize()`, then `handleReed(candidates:now:)`, then `removeAll()`.
    case commitWord
    /// The same with the word at this place in the bar first.
    case commitCandidate(Int)
    /// `removeAll()`. Keep a copy of the decoder until `sweepEnded`: the finger may slide back.
    case sweepComposition
    /// The copy is the decoder again.
    case restoreComposition
    /// `removeAll()`, and no copy kept.
    case discardComposition

    // The text: `YapTypingSessionCoordinator`.
    /// `handleSpace(now:)`.
    case space
    /// `handleReedPeriod(now:)`.
    case doubleSpacePeriod
    /// `handleCharacter(_:now:)`.
    case insertSymbol(String)
    /// `handleBackspaceDown(now:)` and `handleBackspaceUp(now:)`.
    case deleteBackward
    /// `handleBackspaceSweepBegan(now:)`, and so on.
    case sweepBegan
    case sweepDelete
    case sweepRestore
    case sweepEnded
    /// `handleShiftTap(now:)`. The state is what flicks alone make of it.
    case shift(YapShiftState)
    /// `handleSuggestionTap(slot:now:)`.
    case suggestion(Int)

    // What is on screen.
    case loupeOpened(YapReedLoupe)
    case loupeMoved(YapReedLoupe)
    case loupeClosed
    case stripLayer(YapReedStripLayer)
    case exactLamp(isLit: Bool)
    /// The bar follows the finger. Drawn inside the keyboard as it is: its height stays.
    case posturePreview(YapReedPosture, progress: CGFloat)
    case posturePreviewCancelled
    /// The height changes, once.
    case heightTransition(YapReedHeightTransition)
}

/// Tells taps from flicks, holds and pulls on the Reed keyboard.
///
/// What happens on the strip is about text, and what happens on the bar over it is about the
/// keyboard's own shape. Neither ever does the other's work, so a flick that is a little off is
/// a wrong letter at worst and never a keyboard that is gone.
///
/// A pure state machine: it reads no clock and starts no timer. Every call takes the time, in
/// seconds on any clock that only goes forward, and returns what to do. Ask `holdDeadline` when
/// to call `tick(at:)`.
public struct YapReedGestureArbiter: Sendable {
    /// Held this long in one place, a touch on the strip opens the Loupe.
    public static let holdDuration: TimeInterval = 0.375
    /// How far a finger may roll and still be tapping or holding.
    public static let slop: CGFloat = 10
    /// A flick along the strip, and across it, counts from here. The strip is not tall.
    public static let flickDistance: CGFloat = 24
    public static let verticalFlickDistance: CGFloat = 20
    /// How much further one way than the other a flick has to go.
    static let flickSlope: CGFloat = 1.2
    /// Points of a slide to the left for each word after the first, at a
    /// `backspaceSwipeSensitivity` of 1.
    public static let sweepStep: CGFloat = 40
    static let sweepSlack = 0.3
    /// Points of a slide for each letter of the Loupe.
    public static let loupeStep: CGFloat = 22
    static let loupeSlack = 0.25
    /// In Exact mode a touch is a choice of letter from the start. One gone this soon, and far
    /// enough, was a flick all the same: there is no other Space on Reed.
    static let exactFlickDuration: TimeInterval = 0.2
    /// Two flicks to the right this close are a full stop, as two presses of Space are.
    public static let doubleFlickInterval = YapSmartPunctuationEngine.doubleSpaceInterval
    /// A pull on the bar counts from here.
    public static let expandDistance: CGFloat = 28
    public static let collapseDistance: CGFloat = 36
    /// From the whole deck, a pull this long goes past Reed.
    public static let dismissDistance: CGFloat = 150
    /// With a word under way, a finger just over the strip is still typing.
    static let stripReach: CGFloat = 5

    public private(set) var state: YapReedState
    /// Lay it out again when the deck changes.
    public var layout: YapReedLayout
    /// The whole deck's height, and its own bar's.
    public var fullHeight: CGFloat
    public var fullBarHeight: CGFloat
    /// The user's "." shortcut setting. The field's own policy still applies.
    public var periodShortcut: Bool
    /// How little of a slide to the left each word takes: `YapKeyboardPreferences` has the
    /// number the user set, from 0.4 to 2. The flick that takes the first word is as it is:
    /// any shorter and it would be a tap.
    public var backspaceSwipeSensitivity: Double = YapBackspaceSwipe.defaultSensitivity {
        didSet { backspaceSwipeSensitivity = YapBackspaceSwipe.clamped(backspaceSwipeSensitivity) }
    }
    public var effectiveSweepStep: CGFloat {
        YapBackspaceSwipe.scaled(Self.sweepStep, by: backspaceSwipeSensitivity)
    }

    private var allowsPeriod = true
    private var lastSpaceAt: TimeInterval?
    private var touch: Touch?
    /// The coordinator was told of the sweep in hand.
    private var hasBegunSweep = false

    private enum Mode: Equatable, Sendable {
        case strip
        case bar
        case loupe(YapReedLoupe, base: Int)
        /// `steps` words so far. The first may have been the word under way.
        case sweep(steps: Int, tookComposition: Bool)
        case pull
        /// Carried out already. The rest of the touch means nothing.
        case spent
    }

    private struct Touch: Sendable {
        var id: UInt64
        var origin: CGPoint
        var began: TimeInterval
        var furthest: CGFloat = 0
        var mode: Mode
    }

    private enum Flick { case right, left, up, down }

    /// - Parameter snapshot: The full deck, for what goes back up.
    public init(
        layout: YapReedLayout, snapshot: YapKeyLayoutSnapshot, posture: YapReedPosture = .reed, periodShortcut: Bool = true
    ) {
        self.layout = layout
        fullHeight = snapshot.size.height
        fullBarHeight = snapshot.accessoryBarFrame.height
        self.periodShortcut = periodShortcut
        state = YapReedState(posture: posture)
    }

    /// When a touch at rest becomes a hold. `nil` when none can.
    public var holdDeadline: TimeInterval? {
        guard let touch, touch.mode == .strip, state.layer == .letters, touch.furthest <= Self.slop else { return nil }
        return touch.began + Self.holdDuration
    }

    // MARK: Touches

    public mutating func touchBegan(_ id: UInt64, at point: CGPoint, time: TimeInterval) -> [YapReedEffect] {
        guard point.x.isFinite, point.y.isFinite, state.posture != .dismissed else { return [] }
        var effects = tick(at: time)
        if let current = touch {
            switch current.mode {
            case .strip:
                // Two thumbs: the first has not come up yet, and it was a tap.
                effects += tapped(at: current.origin)
            case .spent: break
            // One finger at a time chooses a letter, sweeps or pulls.
            case .bar, .loupe, .sweep, .pull: return effects
            }
        }
        let isOnBar: Bool
        if state.posture == .full {
            // Everything under the bar is the full deck's own.
            guard point.y < fullBarHeight else { touch = nil; return effects }
            isOnBar = true
        } else {
            isOnBar = point.y < layout.barFrame.maxY - (state.isComposing ? Self.stripReach : 0)
        }
        touch = Touch(id: id, origin: point, began: time, mode: isOnBar ? .bar : .strip)
        if !isOnBar, state.isExactMode, state.layer == .letters { effects += openLoupe() }
        return effects
    }

    public mutating func touchMoved(_ id: UInt64, to point: CGPoint, time: TimeInterval) -> [YapReedEffect] {
        guard touch?.id == id, point.x.isFinite, point.y.isFinite else { return [] }
        // Whatever the finger does now, it was at rest until now.
        var effects = tick(at: time)
        guard var current = touch else { return effects }
        let dx = point.x - current.origin.x, dy = point.y - current.origin.y
        current.furthest = max(current.furthest, (dx * dx + dy * dy).squareRoot())
        touch = current

        switch current.mode {
        case .strip:
            guard let flick = Self.flick(dx: dx, dy: dy) else { return effects }
            effects += flicked(flick, time: time)
            if flick == .left { effects += swept(to: dx) }
        case .loupe(let loupe, let base):
            let moved = YapDragDetents.detent(
                translation: Double(dx), step: Double(Self.loupeStep), slack: Self.loupeSlack, current: loupe.selectedIndex - base
            )
            let index = min(max(base + moved, 0), loupe.letters.count - 1)
            guard index != loupe.selectedIndex else { return effects }
            var next = loupe
            next.selectedIndex = index
            touch?.mode = .loupe(next, base: base)
            effects.append(.loupeMoved(next))
        case .sweep:
            effects += swept(to: dx)
        case .bar:
            guard abs(dy) > Self.slop, abs(dy) > abs(dx) else { return effects }
            touch?.mode = .pull
            effects.append(preview(dy))
        case .pull:
            effects.append(preview(dy))
        case .spent:
            break
        }
        return effects
    }

    public mutating func touchEnded(_ id: UInt64, at point: CGPoint, time: TimeInterval) -> [YapReedEffect] {
        var effects = touchMoved(id, to: point, time: time)
        guard let current = touch, current.id == id else { return effects }
        touch = nil
        switch current.mode {
        case .strip:
            effects += tapped(at: current.origin)
        case .loupe(let loupe, _):
            effects.append(.loupeClosed)
            if state.isExactMode, time - current.began <= Self.exactFlickDuration,
               let flick = Self.flick(dx: point.x - current.origin.x, dy: point.y - current.origin.y) {
                touch = current
                effects += flicked(flick, time: time)
                effects += endSweep()
                touch = nil
            } else if state.tapCount < YapReedDecoder.maximumTaps {
                state.tapCount += 1
                lastSpaceAt = nil
                effects.append(.pin(loupe.selected, at: loupe.origin))
            }
        case .sweep:
            touch = current
            effects += endSweep()
            touch = nil
        case .bar:
            effects += pressed(at: current.origin)
        case .pull:
            guard let target = target(for: point.y - current.origin.y) else {
                effects.append(.posturePreviewCancelled)
                return effects
            }
            effects += move(to: target.posture)
        case .spent:
            break
        }
        return effects
    }

    /// The system took the touch. What it had not done yet is not done.
    public mutating func touchCancelled(_ id: UInt64) -> [YapReedEffect] {
        guard let current = touch, current.id == id else { return [] }
        defer { touch = nil }
        switch current.mode {
        case .strip, .bar, .spent: return []
        case .loupe: return [.loupeClosed]
        case .sweep: return endSweep()
        case .pull: return [.posturePreviewCancelled]
        }
    }

    /// Time has gone by. Call it at `holdDeadline`; at any other time it does nothing.
    public mutating func tick(at time: TimeInterval) -> [YapReedEffect] {
        guard let holdDeadline, time >= holdDeadline else { return [] }
        return openLoupe()
    }

    // MARK: The strip

    private static func flick(dx: CGFloat, dy: CGFloat) -> Flick? {
        if abs(dx) >= flickDistance, abs(dx) > flickSlope * abs(dy) { return dx > 0 ? .right : .left }
        if abs(dy) >= verticalFlickDistance, abs(dy) > flickSlope * abs(dx) { return dy > 0 ? .down : .up }
        return nil
    }

    private mutating func tapped(at point: CGPoint) -> [YapReedEffect] {
        lastSpaceAt = nil
        guard state.layer == .letters else {
            guard let symbol = layout.symbol(at: point) else { return [] }
            state.layer = .letters
            return commit() + [.insertSymbol(symbol.output), .stripLayer(.letters)]
        }
        guard state.tapCount < YapReedDecoder.maximumTaps else { return [] }
        state.tapCount += 1
        return [.tap(point)]
    }

    private mutating func openLoupe() -> [YapReedEffect] {
        guard let origin = touch?.origin, let loupe = YapReedLoupe(at: origin, in: layout.geometry) else { return [] }
        touch?.mode = .loupe(loupe, base: loupe.selectedIndex)
        return [.loupeOpened(loupe)]
    }

    private mutating func flicked(_ flick: Flick, time: TimeInterval) -> [YapReedEffect] {
        touch?.mode = .spent
        switch flick {
        case .right:
            if state.isComposing {
                // No space goes in yet. The next word brings its own, as a swiped one does, and
                // a comma needs none taken away.
                lastSpaceAt = time
                return commit()
            }
            if periodShortcut, allowsPeriod, let last = lastSpaceAt, time >= last, time - last <= Self.doubleFlickInterval {
                lastSpaceAt = nil
                return [.doubleSpacePeriod]
            }
            lastSpaceAt = time
            return [.space]
        case .left:
            lastSpaceAt = nil
            touch?.mode = .sweep(steps: 0, tookComposition: false)
            return swept(to: -Self.flickDistance)
        case .up:
            state.shift.handleShiftTap(now: time)
            return [.shift(state.shift.state)]
        case .down:
            state.layer = state.layer == .letters ? .numbers : .letters
            return [.stripLayer(state.layer)]
        }
    }

    private mutating func commit() -> [YapReedEffect] {
        guard state.isComposing else { return [] }
        state.tapCount = 0
        state.shift.consumeForInsertedCharacter()
        return [.commitWord]
    }

    /// The finger is `dx` from where it came down: as many words go or come back as it takes.
    private mutating func swept(to dx: CGFloat) -> [YapReedEffect] {
        guard case .sweep(var steps, var tookComposition)? = touch?.mode else { return [] }
        // The first word goes with the flick, and each one after it a step later.
        let step = effectiveSweepStep
        let wanted = max(0, YapDragDetents.detent(
            translation: Double(step - Self.flickDistance - dx), step: Double(step),
            slack: Self.sweepSlack, current: steps
        ))
        var effects: [YapReedEffect] = []
        while steps < wanted {
            if steps == 0, state.isComposing {
                state.sweptTapCount = state.tapCount
                state.tapCount = 0
                tookComposition = true
                effects.append(.sweepComposition)
            } else {
                if !hasBegunSweep {
                    hasBegunSweep = true
                    effects.append(.sweepBegan)
                }
                effects.append(.sweepDelete)
            }
            steps += 1
        }
        while steps > wanted {
            steps -= 1
            if steps == 0, tookComposition {
                state.tapCount = state.sweptTapCount
                state.sweptTapCount = 0
                tookComposition = false
                effects.append(.restoreComposition)
            } else {
                effects.append(.sweepRestore)
            }
        }
        touch?.mode = .sweep(steps: steps, tookComposition: tookComposition)
        return effects
    }

    private mutating func endSweep() -> [YapReedEffect] {
        guard case .sweep? = touch?.mode else { return [] }
        state.sweptTapCount = 0
        hasBegunSweep = false
        return [.sweepEnded]
    }

    // MARK: The bar

    private mutating func pressed(at point: CGPoint) -> [YapReedEffect] {
        // On the full deck the bar's buttons are its own.
        guard state.posture == .reed else { return [] }
        if layout.lampFrame.contains(point) {
            state.isExactMode.toggle()
            return [.exactLamp(isLit: state.isExactLampLit)]
        }
        if layout.deleteFrame.contains(point) {
            lastSpaceAt = nil
            guard state.isComposing else { return [.deleteBackward] }
            state.tapCount -= 1
            return [.removeLastTap]
        }
        guard let slot = layout.candidateFrames.firstIndex(where: { $0.contains(point) }) else { return [] }
        lastSpaceAt = nil
        guard state.isComposing else { return [.suggestion(slot)] }
        _ = commit()
        return [.commitCandidate(slot)]
    }

    /// Where a pull this long leads, and how far it is on the way there.
    private func destination(for dy: CGFloat) -> (posture: YapReedPosture, distance: CGFloat)? {
        switch state.posture {
        case .reed:
            return dy < 0 ? (.full, Self.expandDistance) : (.dismissed, Self.collapseDistance)
        case .full:
            guard dy > 0 else { return nil }
            // Where Reed may not be, there is one step down and not two.
            if !state.isReedAllowed { return (.dismissed, Self.collapseDistance) }
            return dy < Self.dismissDistance ? (.reed, Self.collapseDistance) : (.dismissed, Self.dismissDistance)
        case .dismissed:
            return nil
        }
    }

    private func target(for dy: CGFloat) -> (posture: YapReedPosture, distance: CGFloat)? {
        guard let destination = destination(for: dy), abs(dy) >= destination.distance else { return nil }
        return destination
    }

    private func preview(_ dy: CGFloat) -> YapReedEffect {
        guard let destination = destination(for: dy) else { return .posturePreview(state.posture, progress: 0) }
        return .posturePreview(destination.posture, progress: min(abs(dy) / destination.distance, 1))
    }

    private mutating func move(to posture: YapReedPosture) -> [YapReedEffect] {
        // The word under way was meant.
        let effects = commit()
        if posture != .dismissed { state.prefersReed = posture == .reed }
        return effects + show(posture)
    }

    private mutating func show(_ posture: YapReedPosture) -> [YapReedEffect] {
        guard posture != state.posture else { return [] }
        let from = state.posture
        state.posture = posture
        state.layer = .letters
        let height: CGFloat
        switch posture {
        case .full: height = fullHeight
        case .reed: height = layout.size.height
        case .dismissed: height = 0
        }
        return [.heightTransition(YapReedHeightTransition(from: from, to: posture, height: height))]
    }

    // MARK: The field

    /// The keyboard is in a field with these traits. Call it for every field, and whenever the
    /// traits change; told the same twice, it does nothing the second time.
    ///
    /// Where nothing may be guessed the whole deck comes up, with the Exact lamp lit, and Reed
    /// cannot be pulled back down. The next field that allows it has Reed again, if that is
    /// what the user had.
    ///
    /// - Parameter isNewDocument: The text is another one, so a word under way belongs nowhere.
    public mutating func fieldDidChange(_ traits: YapTextFieldTraits, isNewDocument: Bool = true) -> [YapReedEffect] {
        let wasLit = state.isExactLampLit
        state.field = YapReedFieldVerdict(traits: traits)
        allowsPeriod = traits.policy.allowsDoubleSpacePeriod
        var effects: [YapReedEffect] = []
        if isNewDocument || !state.isReedAllowed {
            if let id = touch?.id { effects += touchCancelled(id) }
            if state.isComposing || state.sweptTapCount > 0 { effects.append(.discardComposition) }
            state.tapCount = 0
            state.sweptTapCount = 0
            lastSpaceAt = nil
            if isNewDocument { state.shift.handleFieldChange() }
        }
        if state.posture == .reed, !state.isReedAllowed {
            effects += show(.full)
        } else if state.posture == .full, state.isReedAllowed, state.prefersReed {
            effects += show(.reed)
        }
        if state.isExactLampLit != wasLit { effects.append(.exactLamp(isLit: state.isExactLampLit)) }
        return effects
    }

    /// The keyboard is back after it was dismissed.
    public mutating func keyboardDidAppear() -> [YapReedEffect] {
        guard state.posture == .dismissed else { return [] }
        return show(state.prefersReed && state.isReedAllowed ? .reed : .full)
    }

    /// A word went in, or the text was changed, by something other than a gesture here: the
    /// decoder is empty.
    public mutating func compositionWasCleared() {
        state.tapCount = 0
        state.sweptTapCount = 0
    }
}

// MARK: - Into the text

extension YapTypingSessionCoordinator {
    /// A word was tapped out on Reed. It goes in as a swiped one does: after a space where one
    /// belongs, in the case Shift asks for, with the others offered in its place and Backspace
    /// taking it out whole.
    ///
    /// Reed tells it nothing of where the taps landed, so none of them count toward the full
    /// deck's drift (`noteTouch`).
    ///
    /// - Parameter candidates: `YapReedDecode.reedCommitCandidates`.
    @discardableResult
    public func handleReed(candidates: [String], now: TimeInterval) -> YapTypingResult {
        // Without predictions there is no Reed, and a guess is the last thing to put in.
        handleGlide(candidates: policy.allowsPredictions ? candidates : [], now: now)
    }

    /// Two flicks to the right. What two presses of Space do: a full stop and a space after a
    /// word, wherever the "." shortcut applies.
    @discardableResult
    public func handleReedPeriod(now: TimeInterval) -> YapTypingResult {
        let first = handleSpace(now: now)
        // The first flick may have been a space already. Then this was the second of the two.
        guard !first.contains(.doubleSpacePeriod) else { return first }
        return handleSpace(now: now)
    }
}
