import CoreGraphics
import Foundation

// Turns raw finger events on the key deck into the things the keyboard should do, in the
// order it should do them. No views, no timers, no haptics: the surface feeds in touches and
// clock ticks and carries out the effects it gets back.
//
// The rule that keeps two-thumb typing in order: a key shows it is pressed the moment a
// finger lands, and types when the finger lifts, unless another finger lands first. Then the
// older key types at once, before the new finger is dealt with. An older finger with nothing
// to type at that moment has had its turn: it never types after the newer one.
//
// The arbiter knows gestures, not text. It reports that Shift was held or tapped and leaves
// what that does to the Shift state, to capitals and to the cursor with whoever owns the
// text: it is only told how Shift stands (`shiftMode`) so callouts and alternates show the
// right case.

/// One finger event, as UIKit reports it.
public struct YapTouchEvent: Equatable, Sendable {
    /// Stable for the life of one finger contact.
    public var touchID: UInt64
    /// In the keyboard view's coordinates, the same space as the layout.
    public var point: CGPoint
    /// `UITouch.timestamp`.
    public var timestamp: TimeInterval

    public init(touchID: UInt64, point: CGPoint, timestamp: TimeInterval) {
        self.touchID = touchID
        self.point = point
        self.timestamp = timestamp
    }
}

public enum YapTouchRole: Equatable, Sendable {
    case character
    /// Shift, held or about to be tapped.
    case shiftChord
    /// `123`, `ABC` or `#+=`, held or about to be tapped. `origin` is the layer to go back to.
    case layerChord(origin: YapKeyboardLayer)
    case spacebar(isTrackpad: Bool)
    case backspace
    /// Delete, slid to the left: it takes out text for as far as the finger goes on, by the
    /// character while it is slow and by the word while it is fast.
    case backspaceSweep
    /// A finger sliding from letter to letter to type a whole word.
    case glide
    /// A character key whose row of alternates is open.
    case alternatePicker
    /// Return, Globe or Mic.
    case action(YapKeyID)
}

/// One finger that is down on the deck.
public struct YapActiveTouch: Equatable, Sendable {
    public let id: UInt64
    public let beganAt: TimeInterval
    /// Order of arrival, for fingers that land at the same instant.
    public let sequence: UInt64
    public let beganPoint: CGPoint
    public internal(set) var currentPoint: CGPoint
    public internal(set) var startKey: YapKeyID?
    public internal(set) var role: YapTouchRole
    /// What this finger had to type has been typed.
    public internal(set) var committed = false
    /// This finger will type nothing.
    public internal(set) var cancelled = false
    /// Something was typed while this Shift or layer key was held.
    public internal(set) var modifierConsumed = false
    public internal(set) var alternateOpened = false

    /// The character key this finger would type on lift. The whole key is kept, not its
    /// name, so the finger still types it after the deck has gone to another layer.
    var currentSpec: YapKeySpec?
    /// The key the finger is on and its keycap as it was when the finger took it, for slide
    /// hysteresis.
    var regionID: YapKeyID?
    var regionFrame: CGRect?
    /// The touch area of the Return, Globe or Mic key this finger pressed.
    var targetFrame: CGRect?
    var highlightedKey: YapKeyID?
    var calloutVisible = false
    /// Whether this finger's letter is a capital, settled when it landed.
    var uppercase = false
    /// A finger was holding Shift when this one landed.
    var landedUnderShift = false
    /// That Shift has since been let go: this finger's letter is still its capital.
    var shiftChordLatched = false
    /// A Shift or layer finger that another finger has typed past. It stays a modifier and
    /// no longer picks up a character by sliding.
    var slideExpired = false
    var alternateDeadline: TimeInterval?
    var trackpadDeadline: TimeInterval?
    var longPressDeadline: TimeInterval?
    var ribbon: YapAlternateRibbonGeometry?
    var ribbonSelection: Int?
    var ribbonAnchor: CGPoint = .zero
    var ribbonTracking = false
    var insideTarget = true
    /// The furthest the finger on Return, Globe or Mic has been from where it landed.
    var travel: CGFloat = 0
    var backspaceEnded = false
    var trackpadLastX: CGFloat = 0
    /// The Mic key has been held long enough to start a dictation, and is still down.
    var micHoldActive = false
    /// Space, landed alone: sliding along it moves the cursor at once.
    var slideCandidate = false
    /// Delete, landed alone: sliding left from it sweeps text.
    var sweepCandidate = false
    /// What the finger's travel from Delete comes to.
    var scrub = YapDeleteScrubEngine()
    var scrubLastX: CGFloat = 0
    var scrubLastAt: TimeInterval = 0
    var sweepEnded = false
    /// A letter, landed alone on the letters layer: it may yet turn out to be a glide.
    var glideCandidate = false
    /// Where the finger has been since it landed, while it is a glide or may become one.
    var glidePath: [CGPoint] = []
    var glideLength: CGFloat = 0
    /// Letter keys the finger has been on, its first included.
    var glideKeys = 0

    /// The character key this finger is on.
    public var currentKey: YapKeyID? {
        currentSpec?.id
    }

    var isPendingCharacter: Bool {
        !committed && !cancelled && (role == .character || role == .alternatePicker)
    }

    var isLayerChord: Bool {
        if case .layerChord = role { return true }
        return false
    }
}

/// Which click a key makes. The surface plays one input click and one light tap for any.
public enum YapKeyFeedbackKind: String, Sendable {
    case character
    case space
    case delete
    /// Shift, `123`, Return, Globe, Mic.
    case modifier
}

public enum YapTouchFeedback: Equatable, Sendable {
    /// A key went down: click and light haptic, once.
    case keyDown(YapKeyFeedbackKind)
    /// Space turned into a trackpad: medium haptic, no click.
    case trackpadActivated
    /// A different alternate is selected: selection haptic, no click.
    case alternateSelectionChanged
    /// Space was slid sideways and moves the cursor from here on: light haptic, no click.
    case caretSlideActivated
}

/// Which of the sliding gestures the arbiter looks for. All off unless the surface says
/// otherwise: they are the user's to switch on in Settings, and a field's to forbid.
public struct YapTouchGestureOptions: Equatable, Sendable {
    /// Sliding from letter to letter types a word.
    public var glide: Bool
    /// Sliding along Space moves the cursor at once, without the hold.
    public var spaceSlide: Bool
    /// Sliding left from Delete takes out text, and back right restores it.
    public var backspaceSweep: Bool
    /// How little of that slide each character and word takes: `YapKeyboardPreferences` has the
    /// number the user set, from 0.4 to 2. At 1 the distances are `YapDeleteScrubEngine`'s own.
    public var backspaceSwipeSensitivity: Double = YapBackspaceSwipe.defaultSensitivity {
        didSet { backspaceSwipeSensitivity = YapBackspaceSwipe.clamped(backspaceSwipeSensitivity) }
    }
    /// How long Space is held still before it is a trackpad. The Hold-Space Lens has its own:
    /// `YapHoldSpaceLatch.holdDelay`.
    public var spaceHoldDelay: TimeInterval
    /// Return is only pressed by a finger that stayed on it: one that went further than
    /// `YapGestureResolver.tapSlop` before it lifted sends nothing.
    public var returnNeedsTap: Bool

    public init(
        glide: Bool = false, spaceSlide: Bool = false, backspaceSweep: Bool = false,
        backspaceSwipeSensitivity: Double = YapBackspaceSwipe.defaultSensitivity,
        spaceHoldDelay: TimeInterval = YapTouchArbiter.trackpadDelay,
        returnNeedsTap: Bool = false
    ) {
        self.returnNeedsTap = returnNeedsTap
        self.spaceHoldDelay = spaceHoldDelay
        self.glide = glide
        self.spaceSlide = spaceSlide
        self.backspaceSweep = backspaceSweep
        self.backspaceSwipeSensitivity = YapBackspaceSwipe.clamped(backspaceSwipeSensitivity)
    }

    public static let none = YapTouchGestureOptions()
    public static let all = YapTouchGestureOptions(glide: true, spaceSlide: true, backspaceSweep: true)
}

/// How Shift stands, as far as the keys' labels go. Whoever owns the Shift state sets it on
/// the arbiter after every change.
public enum YapTouchShiftMode: String, Sendable {
    case off
    /// On for the next letter only.
    case once
    /// Caps Lock.
    case locked
}

/// One character to type.
public struct YapCharacterCommit: Equatable, Sendable {
    public var touchID: UInt64
    public var key: YapKeyID
    /// The character in the case the arbiter showed for it: for a host that applies no
    /// Shift of its own.
    public var text: String
    /// The key's character without Shift, or the alternate exactly as it was picked: for a
    /// host whose typing engine applies Shift itself.
    public var base: String
    /// Shift counts for this key whatever Shift is doing by now: the key was reached by
    /// sliding off Shift, or it was pressed under a held Shift that was let go first.
    public var isShiftChord: Bool
    /// Picked from a row of alternates.
    public var isAlternate: Bool

    public init(
        touchID: UInt64, key: YapKeyID, text: String, base: String,
        isShiftChord: Bool = false, isAlternate: Bool = false
    ) {
        self.touchID = touchID
        self.key = key
        self.text = text
        self.base = base
        self.isShiftChord = isShiftChord
        self.isAlternate = isAlternate
    }
}

public enum YapLayerChangeCause: String, Sendable {
    /// A layer key went down.
    case toggle
    /// A held layer key was let go after typing.
    case chordEnded
    /// Space, Return or an apostrophe sent the deck back to letters.
    case autoReturn
    case cancelled
    case external
}

/// One thing for the keyboard surface to do. Effects come back in the order to do them.
public enum YapTouchEffect: Equatable, Sendable {
    case feedback(YapTouchFeedback)
    /// Draw `key` pressed for this finger, or nothing pressed when nil.
    case highlight(touchID: UInt64, key: YapKeyID?)
    case showCallout(touchID: UInt64, geometry: YapCalloutGeometry, label: String)
    /// The finger slid to another key: move its callout. No click.
    case updateCallout(touchID: UInt64, geometry: YapCalloutGeometry, label: String)
    /// Remove this finger's callout after `linger` seconds: 0.065 on an ordinary lift, 0
    /// when another finger took over or the touch was cancelled.
    case dismissCallout(touchID: UInt64, linger: TimeInterval)
    case openAlternates(touchID: UInt64, geometry: YapAlternateRibbonGeometry, selectedIndex: Int)
    /// A different cell is selected. `selectedIndex` is never nil: a finger that leaves the
    /// row gets `.dismissAlternates` instead, and the row does not come back.
    case updateAlternates(touchID: UInt64, selectedIndex: Int?)
    case dismissAlternates(touchID: UInt64)
    case commitCharacter(YapCharacterCommit)
    case commitSpace(touchID: UInt64)
    case commitReturn(touchID: UInt64)
    /// A finger came down on Shift. Letters are capitals while it stays.
    case shiftHoldBegan(touchID: UInt64)
    /// The finger left Shift. With `wasChord` false nothing was typed meanwhile: a tap.
    case shiftHoldEnded(touchID: UInt64, wasChord: Bool)
    /// The Shift touch was cancelled. Not a tap.
    case shiftHoldCancelled(touchID: UInt64)
    /// Show this layer. `YapTouchArbiter.snapshot` already holds its layout.
    case layerChanged(YapKeyboardLayer, cause: YapLayerChangeCause)
    /// Delete once now and start repeating.
    case backspaceDown(touchID: UInt64)
    /// Stop repeating.
    case backspaceUp(touchID: UInt64)
    case trackpadBegan(touchID: UInt64)
    /// Space was slid sideways: it is the trackpad from this moment, with no hold. The
    /// same `trackpadMoved` and `trackpadEnded` follow, and no space is typed.
    case caretSlideBegan(touchID: UInt64)
    /// The finger moved `deltaX` points sideways since the last report.
    case trackpadMoved(touchID: UInt64, deltaX: CGFloat)
    case trackpadEnded(touchID: UInt64)
    /// Fade keycap labels out for the trackpad, or back in.
    case keycapLabelsDimmed(Bool)
    case globeTap(touchID: UInt64)
    /// Show the input-mode list from the Globe key at `keyFrame`.
    case globeLongPress(touchID: UInt64, keyFrame: CGRect)
    case micTap(touchID: UInt64)
    /// Mic has been held for `micHoldDelay`: push-to-talk starts, with the keys still up.
    /// No `micTap` follows from this finger.
    case micHoldBegan(touchID: UInt64)
    /// The finger that was holding Mic lifted: stop listening and insert.
    case micHoldEnded(touchID: UInt64)
    /// The finger that was holding Mic was taken away (the keyboard left, the field or the
    /// layout changed). Nothing is typed by the key; the host decides what becomes of what
    /// was said.
    case micHoldCancelled(touchID: UInt64)
    /// The finger on Delete slid left. Delete has stopped repeating (`backspaceUp` came
    /// first) and takes out as much as the finger says from here.
    case backspaceSweepBegan(touchID: UInt64)
    /// One step further left: take out the character or the word before the cursor. Say so with
    /// `sweepReachedEnd` when there was none.
    case backspaceSweepDelete(touchID: UInt64, unit: YapDeleteScrubEngine.Unit = .word)
    /// One step back to the right: put back that much of what was taken, the last of it first.
    /// Say so with `sweepReachedEnd` when nothing was left.
    case backspaceSweepRestore(touchID: UInt64, unit: YapDeleteScrubEngine.Unit = .word)
    /// The sweeping finger lifted, or was taken away. What it took out stays out.
    case backspaceSweepEnded(touchID: UInt64)
    /// A finger on a letter turned out to be sliding from key to key. `points` is where it
    /// has been since it landed. Its keycap is no longer pressed and its callout is gone.
    case glideBegan(touchID: UInt64, points: [CGPoint])
    case glideMoved(touchID: UInt64, point: CGPoint)
    /// The gliding finger lifted, or another finger landed. `points` is its whole path, to
    /// be read as a word. `fallback` is the key it lifted on, typed instead when the path
    /// reads as no word at all.
    case glideEnded(touchID: UInt64, points: [CGPoint], fallback: YapCharacterCommit?)
    /// The gliding finger left the keyboard or was taken away. Nothing is typed.
    case glideCancelled(touchID: UInt64)
}

public extension Sequence where Element == YapTouchEffect {
    /// The text these effects type, in order: characters, spaces and newlines.
    var committedText: String {
        var text = ""
        for effect in self {
            switch effect {
            case .commitCharacter(let commit): text += commit.text
            case .commitSpace: text += " "
            case .commitReturn: text += "\n"
            default: break
            }
        }
        return text
    }
}

public struct YapTouchArbiter: Sendable {
    // MARK: Constants

    /// Fingers tracked at once. A fifth is ignored.
    public static let maximumTouches = 4
    /// How long a key is held before its alternates open.
    public static let alternateDelay: TimeInterval = 0.375
    /// How long Space is held still before it becomes a trackpad, unless
    /// `YapTouchGestureOptions.spaceHoldDelay` says otherwise.
    public static let trackpadDelay: TimeInterval = 0.380
    /// How far a finger on Space may drift and still count as still.
    public static let trackpadSlop: CGFloat = 12
    /// How long Globe is held before the input-mode list opens. Not in the spec; fixed here.
    public static let globeLongPressDelay: TimeInterval = 0.5
    /// How long Mic is held before push-to-talk starts. The voice-only pad's own threshold,
    /// so a hold feels the same on either keyboard.
    public static let micHoldDelay: TimeInterval = YapBridgeTiming.holdThreshold
    /// How long keycap labels take to fade out when the trackpad starts, and back in after.
    public static let trackpadLabelFadeOut: TimeInterval = 0.150
    public static let trackpadLabelFadeIn: TimeInterval = 0.120
    /// How long a callout stays after an ordinary lift.
    public static let calloutLinger: TimeInterval = 0.065
    /// How far into another key's keycap a sliding finger must go before that key takes it.
    public static let retargetHysteresis: CGFloat = 4
    /// How far a thumb held on a key rolls without meaning to. A finger no further than this from
    /// where it landed keeps the key it landed on, and goes on waiting for that key's alternates.
    public static let restingSlop: CGFloat = 5
    /// A finger this far above the deck has left the keyboard.
    public static let cancelAbove: CGFloat = 28
    /// A finger this far below the deck has left the keyboard.
    public static let cancelBelow: CGFloat = 36
    /// How far along Space a finger slides before it moves the cursor, with no hold.
    public static let spaceSlideThreshold: CGFloat = 10
    /// How far left of where it landed a finger on Delete slides before it sweeps, at a
    /// `backspaceSwipeSensitivity` of 1. `YapDeleteScrubEngine` has the steps from there on.
    public static let sweepThreshold: CGFloat = 14
    /// A finger has to travel further than this, over two letter keys or more, to glide.
    public static let glideMinimumTravel: CGFloat = 28
    /// Path points closer together than this are not kept.
    public static let glideSampleSpacing: CGFloat = 1.5
    /// The most points one glide keeps. A longer path is thinned to half, as often as needed.
    public static let glideMaximumSamples = 384

    // MARK: State

    /// The deck as last asked for, on the layer it is showing.
    private var displayRequest: YapKeyLayoutRequest
    /// The layout touches are resolved against. Redraw from this after `.layerChanged`.
    public private(set) var snapshot: YapKeyLayoutSnapshot
    /// What the hitbox engine may use. Update the previous character and word state after
    /// every edit; they are read once per touch-down. In between, the arbiter keeps the
    /// previous character up to date with what it types itself, so a finger that lands
    /// while an older one is still down is scored against the letter that one just typed.
    public var hitboxContext: YapAdaptiveHitboxContext
    /// How Shift stands. Set it from the Shift state after every change. Within one event
    /// the arbiter works out for itself that a letter uses up `.once`.
    public var shiftMode: YapTouchShiftMode = .off
    /// The sliding gestures to look for. Read when a finger lands: one that is already
    /// down keeps what it landed with.
    public var gestures = YapTouchGestureOptions.none
    /// A thumb rolls about this far in an ordinary tap. No sensitivity makes that a swipe.
    static let shortestSweepThreshold: CGFloat = 10

    /// `sweepThreshold` as the user has set it.
    public var effectiveSweepThreshold: CGFloat {
        max(YapBackspaceSwipe.scaled(Self.sweepThreshold, by: gestures.backspaceSwipeSensitivity), Self.shortestSweepThreshold)
    }
    /// Fingers that are down, in the order they landed.
    public private(set) var touches: [YapActiveTouch] = []

    private var nextSequence: UInt64 = 0
    /// A layer to show once the keys still held on the current one are let go.
    private var pendingLayer: YapKeyboardLayer?
    private var pendingLayerCause: YapLayerChangeCause = .autoReturn

    public init(layout request: YapKeyLayoutRequest, hitboxContext: YapAdaptiveHitboxContext? = nil) {
        var resolved = request
        resolved.layer = request.keyboardType.resolvedLayer(request.layer)
        self.displayRequest = resolved
        self.snapshot = YapKeyLayoutEngine.layout(resolved)
        self.hitboxContext = hitboxContext ?? YapAdaptiveHitboxContext(keyboardType: request.keyboardType)
    }

    /// The layer on screen.
    public var layer: YapKeyboardLayer {
        snapshot.layer
    }

    /// The layer the deck falls back to if the fingers now down are dropped: the one under
    /// a held `123` or `#+=`, not the one that key is showing.
    public var restingLayer: YapKeyboardLayer {
        for touch in touches where !touch.cancelled {
            if case .layerChord(let origin) = touch.role { return origin }
        }
        return pendingLayer ?? snapshot.layer
    }

    /// Whether `layer` is one the deck is already on or is due back on: the one showing,
    /// or one under a held `123` or `#+=`. Naming such a layer asks for nothing new.
    private func isOwnLayer(_ layer: YapKeyboardLayer) -> Bool {
        if layer == snapshot.layer || layer == pendingLayer { return true }
        return touches.contains { touch in
            if case .layerChord(let origin) = touch.role { return !touch.cancelled && origin == layer }
            return false
        }
    }

    /// The deck as last asked for, on its resting layer. A layer that is only up while
    /// `123` or `#+=` is held is never in here, so a copy of this can be changed and handed
    /// to `updateLayout` at any time without bringing that layer back.
    public var layoutRequest: YapKeyLayoutRequest {
        var request = displayRequest
        request.layer = restingLayer
        return request
    }

    public var isShiftHeld: Bool {
        touches.contains { $0.role == .shiftChord && !$0.cancelled }
    }

    /// Whether letters are capitals right now: Shift is on, or a finger is holding it.
    public var isUppercase: Bool {
        isShiftHeld || shiftMode != .off
    }

    public var isTrackpadActive: Bool {
        touches.contains { $0.role == .spacebar(isTrackpad: true) && !$0.cancelled }
    }

    /// A finger is sliding from letter to letter and has not lifted.
    public var isGlideActive: Bool {
        touches.contains { $0.role == .glide && !$0.cancelled && !$0.committed }
    }

    /// Whether every point of this finger's path matters: it is gliding, or may yet turn
    /// out to be. The surface then feeds in the touches the system coalesced between two
    /// events as well, so a path drawn while the main thread was busy keeps its corners.
    public func tracksPath(of touchID: UInt64) -> Bool {
        guard let touch = touches.first(where: { $0.id == touchID }), !touch.cancelled, !touch.committed
        else { return false }
        return touch.role == .glide || (touch.role == .character && touch.glideCandidate)
    }

    /// A finger is sweeping text left from Delete.
    public var isSweepActive: Bool {
        touches.contains { $0.role == .backspaceSweep && !$0.cancelled && !$0.sweepEnded }
    }

    /// When `tick(now:)` next has something to do. Schedule one timer for this.
    public var nextDeadline: TimeInterval? {
        var earliest: TimeInterval?
        for touch in touches where !touch.cancelled && !touch.committed {
            if let deadline = touch.alternateDeadline, earliest.map({ deadline < $0 }) ?? true {
                earliest = deadline
            }
            if let deadline = touch.trackpadDeadline, earliest.map({ deadline < $0 }) ?? true {
                earliest = deadline
            }
            if let deadline = touch.longPressDeadline, earliest.map({ deadline < $0 }) ?? true {
                earliest = deadline
            }
        }
        return earliest
    }

    // MARK: Events

    /// Fingers that landed in one `touchesBegan`. They are taken oldest first; fingers
    /// with the same timestamp keep the order UIKit delivered them in.
    public mutating func touchesBegan(_ events: [YapTouchEvent]) -> [YapTouchEffect] {
        guard events.count > 1 else {
            return events.first.map { touchBegan($0) } ?? []
        }
        let ordered = events.enumerated().sorted { left, right in
            left.element.timestamp != right.element.timestamp
                ? left.element.timestamp < right.element.timestamp
                : left.offset < right.offset
        }
        var effects: [YapTouchEffect] = []
        for entry in ordered {
            effects += touchBegan(entry.element)
        }
        return effects
    }

    public mutating func touchBegan(_ event: YapTouchEvent) -> [YapTouchEffect] {
        var effects = fireTimers(now: event.timestamp)
        effects += began(event)
        effects += settle()
        return effects
    }

    public mutating func touchMoved(_ event: YapTouchEvent) -> [YapTouchEffect] {
        var effects = fireTimers(now: event.timestamp)
        if let index = index(of: event.touchID) {
            effects += moved(at: index, event: event)
        }
        effects += settle()
        return effects
    }

    public mutating func touchEnded(_ event: YapTouchEvent) -> [YapTouchEffect] {
        var effects = fireTimers(now: event.timestamp)
        if let index = index(of: event.touchID) {
            // Where the finger lifted counts, even if no move reported it, but a fast lift
            // peeling off a key must not start a brand-new drag/glide/sweep gesture or wipe
            // a character key onto an adjacent function key.
            if touches[index].currentPoint != event.point {
                effects += moved(at: index, event: event, isLift: true)
            }
            effects += ended(at: index)
        }
        effects += settle()
        return effects
    }

    /// The system took one finger away. It types nothing.
    public mutating func touchCancelled(_ event: YapTouchEvent) -> [YapTouchEffect] {
        var effects: [YapTouchEffect] = []
        if let index = index(of: event.touchID) {
            effects += cancelTouch(at: index)
            touches.remove(at: index)
        }
        effects += settle()
        return effects
    }

    /// The clock reached `now`: open alternates, start the trackpad, fire a Globe long press
    /// or start push-to-talk on Mic, whichever has come due.
    public mutating func tick(now: TimeInterval) -> [YapTouchEffect] {
        var effects = fireTimers(now: now)
        effects += settle()
        return effects
    }

    /// The keyboard went away, the field changed, or the layout changed: every finger is
    /// dropped and nothing is typed.
    public mutating func cancelAll() -> [YapTouchEffect] {
        var effects = cancelTouches()
        effects += settle()
        return effects
    }

    // MARK: Layout and layer from outside

    /// New bounds or field traits. Fingers are dropped only when keys actually move: a
    /// change to Return's label or to whether it is enabled leaves them alone.
    ///
    /// The request's `layer` counts only when it asks for something new. Nil, the layer on
    /// screen and any layer under a held `123` or `#+=` all mean "as you were": within one
    /// field the deck keeps its layer, and a new keyboard type opens on its own initial
    /// layer. So a copy of `layoutRequest` or of `snapshot.request`, changed and handed
    /// back, never brings back a layer that was only up while `123` or `#+=` was held: if
    /// this call drops that finger, the deck goes back to its resting layer.
    public mutating func updateLayout(_ request: YapKeyLayoutRequest) -> [YapTouchEffect] {
        var effects: [YapTouchEffect] = []
        let typeChanged = request.keyboardType != displayRequest.keyboardType
        var asked: YapKeyboardLayer?
        if let layer = request.layer.map(request.keyboardType.resolvedLayer), !isOwnLayer(layer) {
            asked = layer
        } else if typeChanged {
            asked = request.keyboardType.initialLayer
        }

        var probe = request
        probe.layer = displayRequest.layer
        var layer = snapshot.layer
        if asked != nil || !probe.hasSameGeometry(as: displayRequest) {
            effects += cancelTouches()
            // A layer key cancelled just now has handed back the layer under it.
            layer = asked ?? pendingLayer ?? snapshot.layer
            pendingLayer = nil
        }

        var resolved = request
        resolved.layer = request.keyboardType.resolvedLayer(layer)
        let previousLayer = snapshot.layer
        hitboxContext.keyboardType = request.keyboardType
        if resolved == displayRequest, previousLayer == resolved.layer {
            return effects
        }
        displayRequest = resolved
        snapshot = YapKeyLayoutEngine.layout(resolved)
        if snapshot.layer != previousLayer {
            effects.append(.layerChanged(snapshot.layer, cause: .external))
        }
        return effects
    }

    /// Shows `layer`, dropping any fingers that are down.
    public mutating func setLayer(_ layer: YapKeyboardLayer) -> [YapTouchEffect] {
        var effects = cancelTouches()
        pendingLayer = nil
        effects += applyLayer(displayRequest.keyboardType.resolvedLayer(layer), cause: .external)
        return effects
    }

    /// Asks for the letters layer the way Space does: now if no key is waiting to type,
    /// otherwise as soon as the keys still held have typed. Under a held `123` or `#+=` the
    /// layer stays until the last of them lifts, and goes to letters then.
    /// Safe to call for a typing engine's own "back to letters" verdict; it never drops a
    /// finger.
    public mutating func requestReturnToLetters() -> [YapTouchEffect] {
        requestLetters()
        return settle()
    }

    // MARK: Down

    private mutating func began(_ event: YapTouchEvent) -> [YapTouchEffect] {
        guard !snapshot.isCollapsed, index(of: event.touchID) == nil else { return [] }
        guard touches.count < Self.maximumTouches else { return [] }
        // While Space is a trackpad the keycaps are blank and nothing else is typed.
        guard !isTrackpadActive else { return [] }

        // The finger aimed at the layout that was on screen. Keep hold of it: what an older
        // finger types below may change the layer.
        let aimed = snapshot
        let point = aimed.clampedToDeck(event.point)
        guard let geometric = aimed.hitKey(at: point) else { return [] }
        // A second finger anywhere on the deck means Space is not being held still, even a
        // finger on a key that does nothing.
        cancelTrackpadCandidacy()
        // A blank cell or a disabled Return is not a key press at all: no click, no haptic,
        // no effect. Language never turns a touch into either or away from either, so plain
        // geometry settles it before anything is typed.
        guard geometric.role != .blank else { return [] }
        if geometric.role == .return, !geometric.isEnabled { return [] }

        var effects = commitPending()
        // Scored only now: the letter before this one is whatever the older fingers have
        // just typed, not what the field held before they landed.
        let resolution = YapAdaptiveHitboxEngine.resolveTouchDown(at: point, in: aimed, context: hitboxContext)
        guard let key = resolution.key else { return effects }
        let isAlone = touches.isEmpty
        let touchID = event.touchID
        for index in touches.indices where !touches[index].cancelled {
            if touches[index].role == .backspace, !touches[index].backspaceEnded {
                touches[index].backspaceEnded = true
                effects.append(.backspaceUp(touchID: touches[index].id))
            }
            // A sweep is over when another key is pressed: what it took stays out.
            if touches[index].role == .backspaceSweep, !touches[index].sweepEnded {
                touches[index].sweepEnded = true
                effects.append(.backspaceSweepEnded(touchID: touches[index].id))
            }
        }

        nextSequence += 1
        var touch = YapActiveTouch(
            id: touchID, beganAt: event.timestamp, sequence: nextSequence,
            beganPoint: event.point, currentPoint: event.point, startKey: key.id, role: .character
        )
        touch.regionID = key.id
        touch.regionFrame = key.visualFrame

        let isModifier = key.role == .shift || key.role.isLayerToggle
        if !isModifier {
            // Anything pressed under a held Shift or layer key makes that hold a chord.
            for index in touches.indices where !touches[index].cancelled {
                if touches[index].role == .shiftChord || touches[index].isLayerChord {
                    touches[index].modifierConsumed = true
                }
            }
        }

        switch key.role {
        case .character:
            touch.role = .character
            touch.currentSpec = key
            touch.uppercase = isUppercase
            touch.landedUnderShift = isShiftHeld
            effects.append(.feedback(.keyDown(.character)))
            effects.append(.highlight(touchID: touchID, key: key.id))
            touch.highlightedKey = key.id
            effects += presentCallout(for: &touch, key: key)
            touch.alternateDeadline = key.hasAlternates ? event.timestamp + Self.alternateDelay : nil
            // One finger, alone, on a letter of the letters layer: it may be a glide. A
            // second finger never makes one: it types the first finger's letter at once.
            if gestures.glide, isAlone, aimed.layer == .letters, key.isLetter {
                touch.glideCandidate = true
                touch.glidePath = [point]
                touch.glideKeys = 1
            }
            insert(touch)

        case .shift:
            touch.role = .shiftChord
            touch.highlightedKey = key.id
            insert(touch)
            effects.append(.feedback(.keyDown(.modifier)))
            effects.append(.highlight(touchID: touchID, key: key.id))
            effects.append(.shiftHoldBegan(touchID: touchID))

        case .layerToggle(let target):
            let origin = pendingLayer ?? snapshot.layer
            pendingLayer = nil
            touch.role = .layerChord(origin: origin)
            effects.append(.feedback(.keyDown(.modifier)))
            effects += applyLayer(target, cause: .toggle)
            // The key under the finger now belongs to the new layer.
            let under = snapshot.hitKey(at: point)
            touch.regionID = under?.id
            touch.regionFrame = under?.visualFrame
            touch.highlightedKey = under?.id
            effects.append(.highlight(touchID: touchID, key: under?.id))
            insert(touch)

        case .space:
            touch.role = .spacebar(isTrackpad: false)
            touch.highlightedKey = key.id
            touch.trackpadDeadline = isAlone ? event.timestamp + gestures.spaceHoldDelay : nil
            touch.slideCandidate = gestures.spaceSlide && isAlone
            effects.append(.feedback(.keyDown(.space)))
            effects.append(.highlight(touchID: touchID, key: key.id))
            insert(touch)

        case .delete:
            touch.role = .backspace
            touch.highlightedKey = key.id
            touch.sweepCandidate = gestures.backspaceSweep && isAlone
            touch.scrub = YapDeleteScrubEngine(sensitivity: gestures.backspaceSwipeSensitivity)
            touch.scrubLastX = event.point.x
            touch.scrubLastAt = event.timestamp
            if hitboxContext.isSecure {
                hitboxContext.previousCharacter = nil
                hitboxContext.wordPrefix = ""
            } else if !hitboxContext.wordPrefix.isEmpty {
                hitboxContext.wordPrefix.removeLast()
                hitboxContext.previousCharacter = hitboxContext.wordPrefix.last
            }
            hitboxContext.nextLetters = nil
            hitboxContext.wordState = .unknown
            effects.append(.feedback(.keyDown(.delete)))
            effects.append(.highlight(touchID: touchID, key: key.id))
            effects.append(.backspaceDown(touchID: touchID))
            insert(touch)

        case .return, .globe, .mic:
            touch.role = .action(key.id)
            touch.targetFrame = key.hitFrame
            touch.highlightedKey = key.id
            if key.role == .globe {
                touch.longPressDeadline = event.timestamp + Self.globeLongPressDelay
            } else if key.role == .mic {
                touch.longPressDeadline = event.timestamp + Self.micHoldDelay
            }
            effects.append(.feedback(.keyDown(.modifier)))
            effects.append(.highlight(touchID: touchID, key: key.id))
            insert(touch)

        case .blank:
            break
        }
        return effects
    }

    /// Keeps `touches` in landing order: by timestamp, then by arrival.
    private mutating func insert(_ touch: YapActiveTouch) {
        let position = touches.firstIndex { $0.beganAt > touch.beganAt } ?? touches.count
        touches.insert(touch, at: position)
    }

    /// A second finger has landed: Space is being typed, not held still for the trackpad.
    private mutating func cancelTrackpadCandidacy() {
        for index in touches.indices {
            touches[index].trackpadDeadline = nil
            // Nor is a key pressed beside another one being slid along.
            touches[index].slideCandidate = false
            touches[index].sweepCandidate = false
            touches[index].glideCandidate = false
        }
    }

    /// The rollover rule. Everything older fingers were about to type is typed now, oldest
    /// first, so a new finger can never get ahead of them. An older finger with nothing to
    /// type right now gives up its turn for good: were it to slide onto a character later,
    /// that character would come out after the new finger's.
    private mutating func commitPending() -> [YapTouchEffect] {
        var effects: [YapTouchEffect] = []
        for index in touches.indices where !touches[index].committed && !touches[index].cancelled {
            switch touches[index].role {
            case .character:
                // A character finger resting on a function key is dropped.
                effects += touches[index].currentSpec != nil
                    ? commitCharacter(at: index, linger: 0)
                    : cancelTouch(at: index)
            case .shiftChord, .layerChord:
                if touches[index].currentSpec != nil {
                    effects += commitCharacter(at: index, linger: 0)
                } else {
                    // A held Shift or layer key goes on being held, as a modifier only.
                    touches[index].slideExpired = true
                }
            case .alternatePicker:
                effects += commitAlternate(at: index)
            case .glide:
                // The word is finished where the finger is: it goes in before the new key.
                effects += endGlide(at: index)
            case .spacebar(isTrackpad: false):
                effects += commitSpace(at: index)
            case .action(.return):
                if touches[index].insideTarget {
                    effects += commitReturn(at: index)
                }
            default:
                break
            }
        }
        return effects
    }

    // MARK: Move

    private func hasLeftKeyboard(_ point: CGPoint) -> Bool {
        point.y < snapshot.deckTop - Self.cancelAbove || point.y > snapshot.deckBottom + Self.cancelBelow
    }

    private mutating func moved(at index: Int, event: YapTouchEvent, isLift: Bool = false) -> [YapTouchEffect] {
        touches[index].currentPoint = event.point
        guard !touches[index].cancelled else { return [] }
        switch touches[index].role {
        case .character, .shiftChord, .layerChord:
            guard !touches[index].committed else { return [] }
            if touches[index].slideExpired {
                // Still dropped by leaving the keyboard, like any held key.
                return hasLeftKeyboard(event.point) ? cancelTouch(at: index) : []
            }
            guard !isLift, touches[index].glideCandidate, touches[index].role == .character else {
                return retarget(at: index, event: event, isLift: isLift)
            }
            appendGlidePoint(snapshot.clampedToDeck(event.point), at: index)
            var effects = retarget(at: index, event: event, isLift: false)
            // Still a letter under the finger, on a second key or further, and further
            // along than a tap ever slips: it is a glide from here.
            if !touches[index].cancelled, touches[index].role == .character,
               touches[index].glideKeys >= 2, touches[index].glideLength > Self.glideMinimumTravel {
                effects += beginGlide(at: index)
            }
            return effects

        case .glide:
            guard !touches[index].committed else { return [] }
            if hasLeftKeyboard(event.point) { return cancelTouch(at: index) }
            let point = snapshot.clampedToDeck(event.point)
            guard appendGlidePoint(point, at: index) else { return [] }
            return [.glideMoved(touchID: touches[index].id, point: point)]

        case .alternatePicker:
            guard !touches[index].committed, let ribbon = touches[index].ribbon else { return [] }
            if !touches[index].ribbonTracking {
                // The finger rests on the key, not on the row. Wait for a real slide.
                let anchor = touches[index].ribbonAnchor
                let travel = ((event.point.x - anchor.x) * (event.point.x - anchor.x)
                    + (event.point.y - anchor.y) * (event.point.y - anchor.y)).squareRoot()
                guard travel >= Self.retargetHysteresis else { return [] }
                touches[index].ribbonTracking = true
            }
            guard let selection = ribbon.selectedIndex(at: event.point) else {
                // Out past the margin the row is gone for good. Nothing is typed, and
                // sliding back to where it was brings nothing back.
                return cancelTouch(at: index)
            }
            guard selection != touches[index].ribbonSelection else { return [] }
            touches[index].ribbonSelection = selection
            return [
                .updateAlternates(touchID: touches[index].id, selectedIndex: selection),
                .feedback(.alternateSelectionChanged)
            ]

        case .spacebar(isTrackpad: true):
            let deltaX = event.point.x - touches[index].trackpadLastX
            guard deltaX != 0 else { return [] }
            touches[index].trackpadLastX = event.point.x
            return [.trackpadMoved(touchID: touches[index].id, deltaX: deltaX)]

        case .spacebar(isTrackpad: false):
            guard !touches[index].committed else { return [] }
            if hasLeftKeyboard(event.point) { return cancelTouch(at: index) }
            // Never activate a brand-new caret slide on the lift frame itself: a fast thumb
            // tapping Space while moving toward the next key should type a Space, not flash a
            // zero-duration trackpad and drop it.
            guard !isLift else { return [] }
            let began = touches[index].beganPoint
            let dx = event.point.x - began.x
            let dy = event.point.y - began.y
            // The hold has a deadline of its own.
            switch YapHoldSpaceLatch.outcome(
                dx: dx, dy: dy, heldFor: 0, holdDelay: .infinity, allowsSlide: touches[index].slideCandidate
            ) {
            case .slid:
                // Slid along the key: the cursor moves from here, with no hold to wait out.
                // What the finger travels from this point on is what moves it.
                let touchID = touches[index].id
                touches[index].slideCandidate = false
                touches[index].trackpadDeadline = nil
                touches[index].role = .spacebar(isTrackpad: true)
                touches[index].trackpadLastX = event.point.x
                touches[index].highlightedKey = nil
                return [
                    .feedback(.caretSlideActivated),
                    .highlight(touchID: touchID, key: nil),
                    .keycapLabelsDimmed(true),
                    .caretSlideBegan(touchID: touchID)
                ]
            case .upward, .drifted:
                // Drifted off, up or down: neither held still nor slid along.
                touches[index].trackpadDeadline = nil
                touches[index].slideCandidate = false
                return []
            case .undecided, .held:
                return []
            }

        case .backspace:
            // Do not begin a word-deleting sweep on the lift frame itself.
            guard !isLift, touches[index].sweepCandidate, !touches[index].backspaceEnded else { return [] }
            let began = touches[index].beganPoint
            let left = began.x - event.point.x
            let travel = scrubTravel(at: index, to: event), threshold = effectiveSweepThreshold
            guard left >= threshold, left >= abs(event.point.y - began.y) else {
                touches[index].scrub.approach(deltaX: travel.deltaX, elapsed: travel.elapsed)
                return []
            }
            // Slid left off the key: no more repeating, as much as the finger says from here.
            let touchID = touches[index].id
            touches[index].sweepCandidate = false
            touches[index].backspaceEnded = true
            touches[index].role = .backspaceSweep
            // The key took a character as it went down: that is what the way here comes to.
            let steps = touches[index].scrub.move(
                deltaX: travel.deltaX, elapsed: travel.elapsed, counted: max(travel.deltaX, threshold - left)
            )
            return [.backspaceUp(touchID: touchID), .backspaceSweepBegan(touchID: touchID)] + sweepEffects(steps, touchID)

        case .backspaceSweep:
            guard !touches[index].sweepEnded else { return [] }
            let travel = scrubTravel(at: index, to: event)
            let steps = touches[index].scrub.move(deltaX: travel.deltaX, elapsed: travel.elapsed)
            return sweepEffects(steps, touches[index].id)

        case .action(let keyID):
            guard !touches[index].committed else { return [] }
            let began = touches[index].beganPoint
            touches[index].travel = max(touches[index].travel, hypot(event.point.x - began.x, event.point.y - began.y))
            if hasLeftKeyboard(event.point) { return cancelTouch(at: index) }
            guard let frame = touches[index].targetFrame else { return [] }
            let inside = frame.insetBy(dx: -Self.retargetHysteresis, dy: -Self.retargetHysteresis)
                .contains(snapshot.clampedToDeck(event.point))
            guard inside != touches[index].insideTarget else { return [] }
            touches[index].insideTarget = inside
            touches[index].highlightedKey = inside ? keyID : nil
            if !inside { touches[index].longPressDeadline = nil }
            return [.highlight(touchID: touches[index].id, key: inside ? keyID : nil)]
        }
    }

    /// How far the finger on Delete has come since it was last heard of, and in what time.
    private mutating func scrubTravel(at index: Int, to event: YapTouchEvent) -> (deltaX: CGFloat, elapsed: TimeInterval) {
        defer {
            touches[index].scrubLastX = event.point.x
            touches[index].scrubLastAt = event.timestamp
        }
        return (event.point.x - touches[index].scrubLastX, event.timestamp - touches[index].scrubLastAt)
    }

    private func sweepEffects(_ steps: [YapDeleteScrubEngine.Step], _ touchID: UInt64) -> [YapTouchEffect] {
        steps.map {
            $0.restores
                ? .backspaceSweepRestore(touchID: touchID, unit: $0.unit) : .backspaceSweepDelete(touchID: touchID, unit: $0.unit)
        }
    }

    /// The last step of a sweep found nothing to take, or nothing to give back: only whoever has
    /// the text can tell.
    public mutating func sweepReachedEnd(touchID: UInt64) {
        if let index = index(of: touchID) { touches[index].scrub.reachedEnd() }
    }

    /// Adds a point to a finger's path. Returns whether it was far enough from the last
    /// one to keep.
    @discardableResult
    private mutating func appendGlidePoint(_ point: CGPoint, at index: Int) -> Bool {
        guard let last = touches[index].glidePath.last else {
            touches[index].glidePath = [point]
            return true
        }
        let step = ((point.x - last.x) * (point.x - last.x) + (point.y - last.y) * (point.y - last.y)).squareRoot()
        guard step >= Self.glideSampleSpacing else { return false }
        touches[index].glidePath.append(point)
        touches[index].glideLength += step
        if touches[index].glidePath.count > Self.glideMaximumSamples {
            // A very long scribble: every other point goes, the two ends stay.
            let path = touches[index].glidePath
            var thinned: [CGPoint] = []
            thinned.reserveCapacity(path.count / 2 + 2)
            for offset in stride(from: 0, to: path.count, by: 2) {
                thinned.append(path[offset])
            }
            if path.count % 2 == 0, let end = path.last { thinned.append(end) }
            touches[index].glidePath = thinned
        }
        return true
    }

    /// A letter finger has turned out to be a glide: its keycap is let go, its callout and
    /// its wait for alternates are dropped, and the path so far is handed over.
    private mutating func beginGlide(at index: Int) -> [YapTouchEffect] {
        let touchID = touches[index].id
        var effects = clearPresentation(at: index, linger: 0)
        touches[index].role = .glide
        touches[index].glideCandidate = false
        touches[index].alternateDeadline = nil
        touches[index].currentSpec = nil
        effects.append(.glideBegan(touchID: touchID, points: touches[index].glidePath))
        return effects
    }

    /// The glide is over and its path is to be read as a word.
    private mutating func endGlide(at index: Int) -> [YapTouchEffect] {
        let touch = touches[index]
        touches[index].committed = true
        var fallback: YapCharacterCommit?
        if let end = touch.glidePath.last, let key = snapshot.hitKey(at: end),
           key.role == .character, let base = key.output {
            fallback = YapCharacterCommit(
                touchID: touch.id, key: key.id, text: key.output(shifted: touch.uppercase) ?? base, base: base
            )
        }
        // A word uses up a one-letter Shift, as a letter does.
        if shiftMode == .once, !isShiftHeld {
            shiftMode = .off
        }
        hitboxContext.previousCharacter = nil
        hitboxContext.wordPrefix = ""
        hitboxContext.nextLetters = nil
        hitboxContext.wordState = .unknown
        return [.glideEnded(touchID: touch.id, points: touch.glidePath, fallback: fallback)]
    }

    /// The part of a keycap a sliding finger must reach before the key takes it: the drawn
    /// keycap, less `retargetHysteresis` on every side that faces another key. A side on
    /// the deck's edge runs out to the edge instead, bezel and all.
    static func slideCaptureFrame(of key: YapKeySpec) -> CGRect {
        let cap = key.visualFrame
        // A keycap squeezed very small still keeps half of itself.
        let dx = min(retargetHysteresis, cap.width / 4)
        let dy = min(retargetHysteresis, cap.height / 4)
        let minX = key.edgeFlags.contains(.left) ? key.hitFrame.minX : cap.minX + dx
        let maxX = key.edgeFlags.contains(.right) ? key.hitFrame.maxX : cap.maxX - dx
        let minY = key.edgeFlags.contains(.top) ? key.hitFrame.minY : cap.minY + dy
        let maxY = key.edgeFlags.contains(.bottom) ? key.hitFrame.maxY : cap.maxY - dy
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The key a sliding finger has moved onto, or nil while it keeps the one it has.
    ///
    /// Keycaps decide, not touch areas. The finger keeps its key across the gap to the next
    /// one and until it is `retargetHysteresis` inside that keycap, and the same coming
    /// back. Only a finger that turns up between keycaps well away from its own, having
    /// skipped whatever lay between, is placed by touch area.
    private func slideTarget(at point: CGPoint, for touch: YapActiveTouch) -> YapKeySpec? {
        // Still on the keycap it took, wherever that is now: the deck may have gone back to
        // letters under a finger that is still holding a number.
        if let own = touch.regionFrame, own.contains(point) { return nil }
        if let entered = snapshot.keys.first(where: { Self.slideCaptureFrame(of: $0).contains(point) }) {
            return entered.id == touch.regionID ? nil : entered
        }
        // Between keycaps. No gap on the deck is wider than this.
        let metrics = snapshot.metrics
        let reach = max(metrics.keyGap, metrics.rowGap, metrics.widenedGutter) + Self.retargetHysteresis
        if let own = touch.regionFrame, own.insetBy(dx: -reach, dy: -reach).contains(point) { return nil }
        guard let nearest = snapshot.hitKey(at: point), nearest.id != touch.regionID else { return nil }
        return nearest
    }

    /// The finger is on the character it landed on and has only rolled about there. At the edge
    /// of a key that can take it well onto the next one, and is no slide all the same.
    private func isResting(_ touch: YapActiveTouch) -> Bool {
        guard touch.role == .character, touch.regionID == touch.startKey else { return false }
        let dx = touch.currentPoint.x - touch.beganPoint.x
        let dy = touch.currentPoint.y - touch.beganPoint.y
        return (dx * dx + dy * dy).squareRoot() <= Self.restingSlop
    }

    /// Follows a sliding finger from key to key. A character finger picks up whatever
    /// character it slides onto; a Shift or layer finger does the same and types it on lift.
    private mutating func retarget(at index: Int, event: YapTouchEvent, isLift: Bool = false) -> [YapTouchEffect] {
        // Far above or below the deck the finger has left. Past the sides it has only
        // reached the bezel, and still counts as on the edge key.
        if hasLeftKeyboard(event.point) { return cancelTouch(at: index) }
        let point = snapshot.clampedToDeck(event.point)
        guard !isResting(touches[index]), let target = slideTarget(at: point, for: touches[index]) else { return [] }
        // A fast-lifting thumb peeling off a bottom-row letter onto Space, Shift, or Delete
        // on the lift frame alone should keep the character it tapped instead of dropping it.
        if isLift, touches[index].role == .character, touches[index].currentSpec != nil, target.role != .character {
            return []
        }
        touches[index].regionID = target.id
        touches[index].regionFrame = target.visualFrame

        let touchID = touches[index].id
        var effects: [YapTouchEffect] = []
        if target.role == .character {
            if target.isLetter { touches[index].glideKeys += 1 }
            touches[index].currentSpec = target
            touches[index].highlightedKey = target.id
            effects.append(.highlight(touchID: touchID, key: target.id))
            var touch = touches[index]
            effects += presentCallout(for: &touch, key: target)
            touches[index] = touch
            // A new key starts its own wait for alternates. Chords never open them.
            touches[index].alternateDeadline = touches[index].role == .character && target.hasAlternates
                ? event.timestamp + Self.alternateDelay
                : nil
        } else {
            // On a function key there is nothing to type, until the finger slides back.
            touches[index].currentSpec = nil
            touches[index].alternateDeadline = nil
            let ownKey: Bool
            switch touches[index].role {
            case .shiftChord: ownKey = target.role == .shift
            case .layerChord: ownKey = target.role.isLayerToggle
            default: ownKey = false
            }
            touches[index].highlightedKey = ownKey ? target.id : nil
            effects.append(.highlight(touchID: touchID, key: ownKey ? target.id : nil))
            if touches[index].calloutVisible {
                touches[index].calloutVisible = false
                effects.append(.dismissCallout(touchID: touchID, linger: 0))
            }
        }
        return effects
    }

    // MARK: Up

    private mutating func ended(at index: Int) -> [YapTouchEffect] {
        let touch = touches[index]
        var effects: [YapTouchEffect] = []
        guard !touch.cancelled else {
            touches.remove(at: index)
            return effects
        }

        switch touch.role {
        case .character:
            if !touch.committed {
                effects += touch.currentSpec != nil
                    ? commitCharacter(at: index, linger: Self.calloutLinger)
                    : clearPresentation(at: index, linger: 0)
            }
            touches.remove(at: index)

        case .alternatePicker:
            if !touch.committed {
                effects += commitAlternate(at: index)
            }
            touches.remove(at: index)

        case .shiftChord:
            if !touch.committed, touch.currentSpec != nil {
                effects += commitCharacter(at: index, linger: Self.calloutLinger)
            }
            effects += clearPresentation(at: index, linger: 0)
            let wasChord = touches[index].modifierConsumed
            touches.remove(at: index)
            // A letter pressed under Shift and still down is not hurried: it goes on
            // sliding, opening alternates or being dragged off, and types its capital
            // whenever it does type.
            latchShiftChord()
            if wasChord, shiftMode == .once {
                // Typing under a held Shift uses up a one-letter Shift as well.
                shiftMode = .off
            }
            effects.append(.shiftHoldEnded(touchID: touch.id, wasChord: wasChord))

        case .layerChord:
            if !touch.committed, touch.currentSpec != nil {
                effects += commitCharacter(at: index, linger: Self.calloutLinger)
            }
            effects += clearPresentation(at: index, linger: 0)
            let wasChord = touches[index].modifierConsumed
            // Read the origin now: an apostrophe typed under the hold may have changed it.
            var origin = snapshot.layer
            if case .layerChord(let stored) = touches[index].role { origin = stored }
            touches.remove(at: index)
            if wasChord {
                // Whatever came after this finger in `touches` now starts at `index`.
                handBackLayer(origin, youngerFrom: index, cause: .chordEnded)
            }

        case .glide:
            if !touch.committed {
                effects += endGlide(at: index)
            }
            touches.remove(at: index)

        case .backspaceSweep:
            effects += clearPresentation(at: index, linger: 0)
            if !touch.sweepEnded {
                effects.append(.backspaceSweepEnded(touchID: touch.id))
            }
            touches.remove(at: index)

        case .spacebar(isTrackpad: true):
            touches.remove(at: index)
            effects.append(.trackpadEnded(touchID: touch.id))
            effects.append(.keycapLabelsDimmed(false))

        case .spacebar(isTrackpad: false):
            if !touch.committed {
                effects += commitSpace(at: index)
            }
            touches.remove(at: index)

        case .backspace:
            effects += clearPresentation(at: index, linger: 0)
            if !touch.backspaceEnded {
                effects.append(.backspaceUp(touchID: touch.id))
            }
            touches.remove(at: index)

        case .action(let keyID):
            if touch.micHoldActive {
                // Push-to-talk: letting go is what finishes it, wherever the finger is.
                effects.append(.micHoldEnded(touchID: touch.id))
            }
            if !touch.committed, touch.insideTarget {
                switch keyID {
                case .return:
                    effects += commitReturn(at: index)
                case .globe:
                    effects.append(.globeTap(touchID: touch.id))
                case .mic:
                    effects.append(.micTap(touchID: touch.id))
                default:
                    break
                }
            }
            effects += clearPresentation(at: index, linger: 0)
            touches.remove(at: index)
        }
        return effects
    }

    // MARK: Commit

    private mutating func commitCharacter(at index: Int, linger: TimeInterval) -> [YapTouchEffect] {
        guard let key = touches[index].currentSpec, let base = key.output else { return [] }
        let touch = touches[index]
        let isModifierSlide = touch.role == .shiftChord || touch.isLayerChord
        let isShiftChord = touch.role == .shiftChord || touch.shiftChordLatched
        // A finger sliding off Shift types a capital. Any other finger types what it
        // showed when it landed.
        let shifted: Bool
        switch touch.role {
        case .shiftChord: shifted = true
        case .layerChord: shifted = isUppercase
        default: shifted = touch.uppercase
        }
        let text = key.output(shifted: shifted) ?? base

        var effects: [YapTouchEffect] = [.commitCharacter(YapCharacterCommit(
            touchID: touch.id, key: key.id, text: text, base: base, isShiftChord: isShiftChord
        ))]
        effects += clearPresentation(at: index, linger: linger)
        touches[index].committed = true
        touches[index].alternateDeadline = nil
        if isModifierSlide {
            touches[index].modifierConsumed = true
            touches[index].currentSpec = nil
        }
        afterTyping(text)
        return effects
    }

    private mutating func commitAlternate(at index: Int) -> [YapTouchEffect] {
        let touch = touches[index]
        var effects: [YapTouchEffect] = []
        var typed: String?
        if let ribbon = touch.ribbon, let selection = touch.ribbonSelection, ribbon.items.indices.contains(selection) {
            let item = ribbon.items[selection]
            typed = item
            effects.append(.commitCharacter(YapCharacterCommit(
                touchID: touch.id, key: ribbon.keyID, text: item, base: item, isAlternate: true
            )))
        }
        effects += clearPresentation(at: index, linger: 0)
        touches[index].committed = true
        if let typed {
            afterTyping(typed)
        }
        return effects
    }

    private mutating func commitSpace(at index: Int) -> [YapTouchEffect] {
        var effects: [YapTouchEffect] = [.commitSpace(touchID: touches[index].id)]
        effects += clearPresentation(at: index, linger: 0)
        touches[index].committed = true
        touches[index].trackpadDeadline = nil
        noteTyped(" ")
        requestLetters()
        return effects
    }

    private mutating func commitReturn(at index: Int) -> [YapTouchEffect] {
        // Return may have been disabled since the finger landed. And a finger that slid was after
        // something else: what is in the field is not sent for it.
        let slid = gestures.returnNeedsTap && touches[index].travel > YapGestureResolver.tapSlop
        guard snapshot.returnKey.isEnabled, !slid else {
            touches[index].committed = true
            return clearPresentation(at: index, linger: 0)
        }
        var effects: [YapTouchEffect] = [.commitReturn(touchID: touches[index].id)]
        effects += clearPresentation(at: index, linger: 0)
        touches[index].committed = true
        noteTyped("\n")
        requestLetters()
        return effects
    }

    /// Keeps the hitbox engine's idea of the text before the cursor in step with what has
    /// just been typed, until the host says how the field really stands. Updating
    /// `wordPrefix` lets the next rolled-over finger use prefix prediction immediately, while
    /// clearing stale `nextLetters` and `wordState` computed for the prior cursor state.
    private mutating func noteTyped(_ text: String) {
        if hitboxContext.isSecure {
            hitboxContext.previousCharacter = nil
            hitboxContext.wordPrefix = ""
            hitboxContext.nextLetters = nil
            hitboxContext.wordState = .unknown
            return
        }
        guard let last = text.last else { return }
        hitboxContext.previousCharacter = last
        hitboxContext.nextLetters = nil
        hitboxContext.wordState = .unknown
        if text.allSatisfy({ $0.isLetter || YapTextClass.isApostrophe($0) }) {
            let updated = hitboxContext.wordPrefix + text
            hitboxContext.wordPrefix = updated.count <= YapReedLexiconIndex.maximumKeys ? updated : ""
        } else {
            hitboxContext.wordPrefix = ""
        }
    }

    private mutating func afterTyping(_ text: String) {
        noteTyped(text)
        // A letter uses up a one-letter Shift, unless a finger is holding Shift down.
        if shiftMode == .once, !isShiftHeld, text.count == 1, text.first?.isLetter == true {
            shiftMode = .off
        }
        if text == "'" || text == "’" || text == "‘" {
            requestLetters()
        }
    }

    /// Space, Return and an apostrophe send the numbers and symbols layers back to letters.
    /// Under held layer keys the oldest of them is told instead: every one of them then
    /// gives its layer up when it lifts, and the deck is on letters once the last has.
    private mutating func requestLetters() {
        guard displayRequest.keyboardType.returnsToLettersAutomatically else { return }
        let held = touches.indices.filter { touches[$0].isLayerChord && !touches[$0].cancelled }
        if let oldest = held.first {
            touches[oldest].role = .layerChord(origin: .letters)
            for index in held {
                touches[index].modifierConsumed = true
            }
        } else if snapshot.layer != .letters {
            pendingLayer = .letters
            pendingLayerCause = .autoReturn
        }
    }

    // MARK: Timers

    private mutating func fireTimers(now: TimeInterval) -> [YapTouchEffect] {
        var effects: [YapTouchEffect] = []
        for index in touches.indices where !touches[index].cancelled && !touches[index].committed {
            let touchID = touches[index].id
            if let deadline = touches[index].alternateDeadline, deadline <= now {
                touches[index].alternateDeadline = nil
                if touches[index].role == .character, let key = touches[index].currentSpec,
                   let ribbon = YapKeyLayoutEngine.alternateRibbonGeometry(
                       for: key, in: snapshot, shifted: touches[index].uppercase
                   ) {
                    if touches[index].calloutVisible {
                        touches[index].calloutVisible = false
                        effects.append(.dismissCallout(touchID: touchID, linger: 0))
                    }
                    touches[index].role = .alternatePicker
                    touches[index].glideCandidate = false
                    touches[index].glidePath = []
                    touches[index].alternateOpened = true
                    touches[index].ribbon = ribbon
                    touches[index].ribbonSelection = ribbon.defaultIndex
                    touches[index].ribbonAnchor = touches[index].currentPoint
                    touches[index].ribbonTracking = false
                    effects.append(.openAlternates(touchID: touchID, geometry: ribbon, selectedIndex: ribbon.defaultIndex))
                }
            }
            if let deadline = touches[index].trackpadDeadline, deadline <= now {
                touches[index].trackpadDeadline = nil
                if touches[index].role == .spacebar(isTrackpad: false) {
                    touches[index].role = .spacebar(isTrackpad: true)
                    touches[index].trackpadLastX = touches[index].currentPoint.x
                    touches[index].highlightedKey = nil
                    effects.append(.feedback(.trackpadActivated))
                    effects.append(.highlight(touchID: touchID, key: nil))
                    effects.append(.keycapLabelsDimmed(true))
                    effects.append(.trackpadBegan(touchID: touchID))
                }
            }
            if let deadline = touches[index].longPressDeadline, deadline <= now {
                touches[index].longPressDeadline = nil
                if touches[index].role == .action(.globe), touches[index].insideTarget {
                    touches[index].committed = true
                    touches[index].highlightedKey = nil
                    effects.append(.globeLongPress(touchID: touchID, keyFrame: snapshot.key(.globe)?.visualFrame ?? .zero))
                    effects.append(.highlight(touchID: touchID, key: nil))
                } else if touches[index].role == .action(.mic), touches[index].insideTarget {
                    // The key stays drawn pressed for as long as it is held: it is what
                    // the finger is holding down to talk.
                    touches[index].committed = true
                    touches[index].micHoldActive = true
                    effects.append(.micHoldBegan(touchID: touchID))
                }
            }
        }
        return effects
    }

    // MARK: Cancel

    /// Drops one finger: whatever it was showing goes away at once and it types nothing.
    /// The record stays until the finger lifts.
    private mutating func cancelTouch(at index: Int) -> [YapTouchEffect] {
        guard !touches[index].cancelled else { return [] }
        let touch = touches[index]
        var effects = clearPresentation(at: index, linger: 0)
        touches[index].cancelled = true
        touches[index].currentSpec = nil
        touches[index].glideCandidate = false
        touches[index].glidePath = []
        touches[index].alternateDeadline = nil
        touches[index].trackpadDeadline = nil
        touches[index].longPressDeadline = nil

        switch touch.role {
        case .backspace:
            if !touch.backspaceEnded {
                touches[index].backspaceEnded = true
                effects.append(.backspaceUp(touchID: touch.id))
            }
        case .spacebar(isTrackpad: true):
            effects.append(.trackpadEnded(touchID: touch.id))
            effects.append(.keycapLabelsDimmed(false))
        case .backspaceSweep:
            // The words it took are already out: the sweep ends as if the finger lifted.
            if !touch.sweepEnded {
                touches[index].sweepEnded = true
                effects.append(.backspaceSweepEnded(touchID: touch.id))
            }
        case .glide:
            if !touch.committed {
                effects.append(.glideCancelled(touchID: touch.id))
            }
        case .layerChord(let origin):
            // The layer changed when the key went down. Cancelling takes that back.
            handBackLayer(origin, youngerFrom: index + 1, cause: .cancelled)
        case .shiftChord:
            latchShiftChord()
            effects.append(.shiftHoldCancelled(touchID: touch.id))
        case .action(.mic) where touch.micHoldActive:
            touches[index].micHoldActive = false
            effects.append(.micHoldCancelled(touchID: touch.id))
        default:
            break
        }
        return effects
    }

    /// A layer key that lifted after typing, or was cancelled, gives up its layer for the
    /// one it came from. While a layer key pressed after it is still held, that key's layer
    /// stays up and it inherits where to go back to, so two nested holds end on the layer
    /// the first one started from. Otherwise the deck goes back now.
    private mutating func handBackLayer(_ origin: YapKeyboardLayer, youngerFrom start: Int, cause: YapLayerChangeCause) {
        if let heir = touches.indices.first(where: { $0 >= start && touches[$0].isLayerChord && !touches[$0].cancelled }) {
            touches[heir].role = .layerChord(origin: origin)
        } else {
            pendingLayer = origin
            pendingLayerCause = cause
        }
    }

    /// Shift has gone. Letters that landed under it and are still down keep their capital,
    /// and say so when they type.
    private mutating func latchShiftChord() {
        for index in touches.indices where touches[index].isPendingCharacter && touches[index].landedUnderShift {
            touches[index].shiftChordLatched = true
        }
    }

    private mutating func cancelTouches() -> [YapTouchEffect] {
        var effects: [YapTouchEffect] = []
        for index in touches.indices {
            effects += cancelTouch(at: index)
        }
        touches.removeAll()
        return effects
    }

    // MARK: Helpers

    private func index(of touchID: UInt64) -> Int? {
        touches.firstIndex { $0.id == touchID }
    }

    /// Shows or moves a finger's callout. Keys with no callout (landscape, `.com`) hide it.
    private func presentCallout(for touch: inout YapActiveTouch, key: YapKeySpec) -> [YapTouchEffect] {
        guard let geometry = YapKeyLayoutEngine.calloutGeometry(for: key, in: snapshot) else {
            guard touch.calloutVisible else { return [] }
            touch.calloutVisible = false
            return [.dismissCallout(touchID: touch.id, linger: 0)]
        }
        let shifted = touch.role == .shiftChord ? true : (touch.role == .character ? touch.uppercase : isUppercase)
        let label = key.label(shifted: shifted)
        defer { touch.calloutVisible = true }
        return touch.calloutVisible
            ? [.updateCallout(touchID: touch.id, geometry: geometry, label: label)]
            : [.showCallout(touchID: touch.id, geometry: geometry, label: label)]
    }

    /// Takes down a finger's highlight, callout and alternates.
    private mutating func clearPresentation(at index: Int, linger: TimeInterval) -> [YapTouchEffect] {
        let touchID = touches[index].id
        var effects: [YapTouchEffect] = []
        if touches[index].highlightedKey != nil {
            touches[index].highlightedKey = nil
            effects.append(.highlight(touchID: touchID, key: nil))
        }
        if touches[index].calloutVisible {
            touches[index].calloutVisible = false
            effects.append(.dismissCallout(touchID: touchID, linger: linger))
        }
        if touches[index].ribbon != nil {
            touches[index].ribbon = nil
            touches[index].ribbonSelection = nil
            effects.append(.dismissAlternates(touchID: touchID))
        }
        return effects
    }

    private mutating func applyLayer(_ layer: YapKeyboardLayer, cause: YapLayerChangeCause) -> [YapTouchEffect] {
        guard layer != snapshot.layer else { return [] }
        displayRequest.layer = layer
        snapshot = YapKeyLayoutEngine.layout(displayRequest)
        // A finger still down keeps the key it has, and that key's old keycap as its
        // place: it types what it pressed, and finds a new key only by sliding off.
        return [.layerChanged(layer, cause: cause)]
    }

    /// Shows the layer the deck is due to go back to.
    ///
    /// A layer key that has lifted or been cancelled takes its layer with it at once: a key
    /// still held from that layer types what it pressed, and the next finger lands on the
    /// layer the user now sees. Only Space's own "back to letters" waits for the keys
    /// pressed alongside it, so a number rolled straight after Space is still on the
    /// numbers it was aimed at.
    private mutating func settle() -> [YapTouchEffect] {
        guard let layer = pendingLayer else { return [] }
        if pendingLayerCause == .autoReturn, touches.contains(where: { $0.isPendingCharacter }) { return [] }
        pendingLayer = nil
        return applyLayer(layer, cause: pendingLayerCause)
    }
}
