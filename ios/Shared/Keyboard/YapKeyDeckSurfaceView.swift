import UIKit
import YapCore

/// The Globe key's own touch target.
///
/// `UIInputViewController.handleInputModeList(from:with:)` is written to be the action of
/// a control for every touch event: given all of them, it switches keyboard on a tap and
/// shows the system's list of keyboards on a long press, tracking the finger over it. So
/// Globe is the one key that is a real control. It sits invisibly over the keycap, the
/// host adds that method as its target, and every touch is passed on to the deck as well,
/// so the key still highlights, clicks and takes its turn in rollover like any other.
@MainActor
public final class YapGlobeKeyControl: UIControl {
    fileprivate weak var deck: YapKeyDeckSurfaceView?

    /// The host has wired the system's input-mode handling to this control.
    public var hasInputModeHandler: Bool {
        !allTargets.isEmpty
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        deck?.fingersBegan(touches)
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        deck?.fingersMoved(touches, with: event)
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        deck?.fingersEnded(touches)
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        deck?.fingersCancelled(touches)
    }
}

/// One key, as VoiceOver sees it. Made only when an assistive technology asks.
private final class YapKeyAccessibilityElement: UIAccessibilityElement {
    var keyID: YapKeyID?
    weak var deck: YapKeyDeckSurfaceView?

    override func accessibilityActivate() -> Bool {
        guard let keyID, let deck else { return false }
        return MainActor.assumeIsolated { deck.activateKey(keyID) }
    }
}

/// The letter, number, symbol and keypad keys: one view, one touch plane.
///
/// There is no view or button per key. Fingers arrive in `touchesBegan` and the rest,
/// go to Track A1's `YapTouchArbiter` for a verdict, and the effects it returns are carried
/// out here in order: a keycap changes fill, a callout appears, a click plays, and text
/// goes to Track A2's coordinator through `YapKeyboardTypingSession`. Nothing about what a
/// key types, when it capitalizes or what it corrects is decided in this file.
///
/// The view covers the whole keyboard, accessory bar included, so its coordinates are the
/// layout engine's. It only claims touches under the bar; the bar's own controls sit in
/// the SwiftUI layer beneath and get theirs.
///
/// One timer serves every deadline: the arbiter's (alternates, trackpad, Globe), Delete's
/// repeat, lingering callouts and the idle look at the host.
@MainActor
public final class YapKeyDeckSurfaceView: UIView {
    public let session: YapKeyboardTypingSession
    /// Where callouts and the row of alternates are drawn. A sibling above this view.
    public weak var overlay: YapCalloutOverlayView? {
        didSet { overlay?.palette = palette }
    }
    /// Over the Globe keycap while the layout has one.
    public let globeControl = YapGlobeKeyControl()
    /// Globe was tapped and the host wired no input-mode handler to `globeControl`.
    public var onGlobeTap: (() -> Void)?
    /// True in the extension, where the keys sit on the system's keyboard material.
    public var isOverSystemBackdrop = true {
        didSet {
            guard isOverSystemBackdrop != oldValue else { return }
            refreshPalette()
        }
    }

    public private(set) var palette: YapKeyboardSurfacePalette
    /// The palette changed: the theme, its appearance, the field's or the system's. The
    /// surface paints the theme's tray behind all three of its layers from this.
    public var onPaletteChange: ((YapKeyboardSurfacePalette) -> Void)?

    private var arbiter: YapTouchArbiter
    private let renderer: YapKeycapRenderer

    /// Arbiter touch IDs for the fingers that are down.
    private var touchIDs: [ObjectIdentifier: UInt64] = [:]
    private var nextTouchID: UInt64 = 0
    /// Fingers that lifted in the event being handled, as opposed to being cancelled.
    private var liftedTouchIDs: Set<UInt64> = []
    private var pressedKeys: [UInt64: YapKeyID] = [:]

    private var timer: Timer?
    private var backspaceDeadline: TimeInterval?
    private var idleDeadline: TimeInterval?
    /// The layer to go back to once no finger is down: the user has switched off the
    /// automatic return to letters.
    private var layerToRestore: YapKeyboardLayer?
    private var shownLayer: YapKeyboardLayer
    private var trackpadIsLive = false
    private var needsRender = false
    /// True when palette, display scale, or purged caches require a full deck render
    /// rather than a targeted Shift / Mic / Return partial update.
    private var needsFullRender = true
    private var lastRenderedSnapshot: YapKeyLayoutSnapshot?
    private var lastRenderedScale: CGFloat = 0
    /// What the keycaps were last drawn for. The arbiter spends a one-letter Shift by
    /// itself the moment a letter is typed, so "did Shift change" cannot be asked of it:
    /// the deck is redrawn whenever what it shows no longer matches this.
    private var drawn: DrawnState?

    private struct DrawnState: Equatable {
        var shiftState: YapShiftState
        var isShiftHeld: Bool
        var isUppercase: Bool
        var layer: YapKeyboardLayer
        var returnKey: YapReturnKeyState
        var voicePhase: YapKeyboardVoicePhase
    }
    /// How deep `apply` is nested: a key typed inside it comes back through `absorb`,
    /// which may have effects of its own. The deck is drawn once, when the outermost ends.
    private var applyDepth = 0
    private var accessibilityCache: [YapKeyAccessibilityElement]?

    public init(session: YapKeyboardTypingSession) {
        self.session = session
        let request = YapKeyLayoutRequest(availableWidth: 0, keyboardType: session.field.keyboardType)
        arbiter = YapTouchArbiter(layout: request)
        shownLayer = arbiter.layer
        renderer = YapKeycapRenderer()
        palette = YapKeyboardSurfacePalette.resolve(
            appearance: session.field.appearance,
            fallbackIsDark: false,
            overSystemBackdrop: true,
            accessibility: .current,
            theme: session.settings.themeID,
            themeAppearance: session.settings.themeAppearance,
            blendsWithDock: session.settings.blendWithBottomDock,
            glideTrailColor: session.settings.glideTrailColor
        )
        super.init(frame: .zero)

        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
        isOpaque = false
        layer.addSublayer(renderer.capsContainer)
        layer.addSublayer(renderer.glyphContainer)

        globeControl.deck = self
        globeControl.isHidden = true
        globeControl.isExclusiveTouch = false
        globeControl.isAccessibilityElement = false
        addSubview(globeControl)

        session.onResult = { [weak self] result, now in self?.absorb(result, now: now) }
        session.onFieldChange = { [weak self] documentChanged in self?.fieldDidChange(documentChanged: documentChanged) }
        session.onHitboxContextChange = { [weak self] in self?.syncHitboxContext() }
        // The Mic keycap is drawn for what the voice key is doing: warm, cold or live.
        session.onVoicePhaseChange = { [weak self] in self?.voicePhaseDidChange() }

        registerForTraitChanges(
            [UITraitUserInterfaceStyle.self, UITraitDisplayScale.self, UITraitVerticalSizeClass.self]
        ) { (view: YapKeyDeckSurfaceView, _: UITraitCollection) in
            view.refreshPalette()
            view.setNeedsLayout()
        }
        let center = NotificationCenter.default
        for name in [
            UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            UIAccessibility.darkerSystemColorsStatusDidChangeNotification,
            UIAccessibility.boldTextStatusDidChangeNotification,
            UIAccessibility.reduceMotionStatusDidChangeNotification
        ] {
            center.addObserver(self, selector: #selector(accessibilitySettingsChanged), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        timer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Layout

    /// The layout the deck is drawn and hit-tested with.
    public var snapshot: YapKeyLayoutSnapshot {
        arbiter.snapshot
    }

    private var isCompactLandscape: Bool {
        traitCollection.verticalSizeClass == .compact
    }

    /// Everything comes from this view's own bounds and the field's traits. The host's
    /// side insets count only in compact landscape, where a sensor housing may cover keys.
    private func makeRequest() -> YapKeyLayoutRequest {
        let field = session.field
        let landscape = isCompactLandscape
        return YapKeyLayoutRequest(
            availableWidth: bounds.width,
            availableHeight: bounds.height,
            isCompactLandscape: landscape,
            safeAreaLeft: landscape ? safeAreaInsets.left : 0,
            safeAreaRight: landscape ? safeAreaInsets.right : 0,
            keyboardType: field.keyboardType,
            layer: nil,
            returnKeyType: field.returnKeyType,
            returnKeyEnabled: session.isReturnEnabled,
            showsGlobe: field.showsGlobe,
            showsMic: field.showsMic,
            decimalSeparator: YapKeyLayoutEngine.decimalSeparator(for: .current)
        )
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        syncLayout()
    }

    public override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    /// Hands the arbiter the current bounds and traits. It drops the fingers that are
    /// down only when keys actually move.
    private func syncLayout() {
        let now = YapKeyboardTypingSession.now()
        let effects = arbiter.updateLayout(makeRequest())
        syncGestures()
        syncShiftMode()
        needsRender = true
        apply(effects, now: now, prior: [])
        let snapshot = arbiter.snapshot
        session.surfaceDidLayout(barHeight: snapshot.accessoryBarFrame.height, width: snapshot.size.width)
        session.surfaceInsetsDidChange(left: snapshot.request.safeAreaLeft, right: snapshot.request.safeAreaRight)
    }

    private func renderIfNeeded() {
        let snapshot = arbiter.snapshot
        let scale = max(traitCollection.displayScale, 1)
        let state = DrawnState(
            shiftState: session.shiftState,
            isShiftHeld: arbiter.isShiftHeld,
            isUppercase: arbiter.isUppercase,
            layer: snapshot.layer,
            returnKey: snapshot.returnKey,
            voicePhase: session.voicePhase
        )
        let geometryChanged = lastRenderedSnapshot != snapshot
        let scaleChanged = lastRenderedScale != scale
        guard needsFullRender || geometryChanged || scaleChanged || state != drawn else {
            needsRender = false
            return
        }
        let previousDrawn = drawn
        let previousSnapshot = lastRenderedSnapshot
        let hadFullRender = !needsFullRender && !scaleChanged && previousDrawn != nil && previousSnapshot != nil
        needsRender = false
        needsFullRender = false
        drawn = state
        shownLayer = snapshot.layer
        lastRenderedSnapshot = snapshot
        lastRenderedScale = scale

        let renderState = YapKeycapRenderState(
            palette: palette,
            shiftState: session.shiftState,
            isShiftHeld: arbiter.isShiftHeld,
            isUppercase: arbiter.isUppercase,
            pressed: pressedKeys.isEmpty ? [] : Set(pressedKeys.values),
            displayScale: scale,
            voicePhase: session.voicePhase
        )

        if hadFullRender, let prev = previousDrawn, let prevSnap = previousSnapshot {
            if !geometryChanged {
                let shiftChanged = state.shiftState != prev.shiftState
                    || state.isShiftHeld != prev.isShiftHeld
                    || state.isUppercase != prev.isUppercase
                let voiceChanged = state.voicePhase != prev.voicePhase
                if shiftChanged && !voiceChanged {
                    // Common 120Hz hot path: one-shot Shift arm/release updates ONLY Shift + letter labels.
                    renderer.updateShiftAndCase(snapshot, state: renderState)
                    accessibilityCache = nil
                    return
                }
                if voiceChanged && !shiftChanged {
                    // Voice phase transition updates ONLY the Mic slot.
                    renderer.updateKey(.mic, in: snapshot, state: renderState)
                    accessibilityCache = nil
                    return
                }
            } else if state.layer == prev.layer
                        && state.shiftState == prev.shiftState
                        && state.isShiftHeld == prev.isShiftHeld
                        && state.isUppercase == prev.isUppercase
                        && state.voicePhase == prev.voicePhase
                        && state.returnKey != prev.returnKey
                        && snapshot.size == prevSnap.size
                        && snapshot.keyboardType == prevSnap.keyboardType
                        && snapshot.keys.count == prevSnap.keys.count
                        && snapshot.key(.return)?.visualFrame == prevSnap.key(.return)?.visualFrame {
                // Return enabled/disabled toggle updates ONLY the Return slot.
                renderer.updateKey(.return, in: snapshot, state: renderState)
                accessibilityCache = nil
                return
            }
        }

        renderer.render(snapshot, state: renderState)
        if let globe = snapshot.key(.globe) {
            if globeControl.frame != globe.hitFrame {
                globeControl.frame = globe.hitFrame
            }
            if globeControl.isHidden { globeControl.isHidden = false }
        } else if !globeControl.isHidden {
            globeControl.isHidden = true
        }
        accessibilityCache = nil
    }

    private func refreshPalette() {
        let resolved = YapKeyboardSurfacePalette.resolve(
            appearance: session.field.appearance,
            fallbackIsDark: traitCollection.userInterfaceStyle == .dark,
            overSystemBackdrop: isOverSystemBackdrop,
            accessibility: .current,
            theme: session.settings.themeID,
            themeAppearance: session.settings.themeAppearance,
            blendsWithDock: session.settings.blendWithBottomDock,
            glideTrailColor: session.settings.glideTrailColor
        )
        guard resolved != palette else { return }
        palette = resolved
        overlay?.palette = resolved
        onPaletteChange?(resolved)
        needsRender = true
        needsFullRender = true
        renderIfNeeded()
    }

    @objc private func accessibilitySettingsChanged() {
        refreshPalette()
    }

    // MARK: Hit testing

    /// The bar's strip belongs to the SwiftUI controls underneath, all but its last few
    /// points in portrait: the bar is drawn right down to the keys, and a thumb that lands
    /// just over a key means the key. The arbiter pulls such a touch down onto the top row.
    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let snapshot = arbiter.snapshot
        guard !snapshot.isCollapsed, bounds.contains(point) else { return false }
        return point.y >= snapshot.touchTop
    }

    // MARK: Touches

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingersBegan(touches)
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingersMoved(touches, with: event)
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingersEnded(touches)
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingersCancelled(touches)
    }

    fileprivate func fingersBegan(_ touches: Set<UITouch>) {
        if touches.count == 1, let touch = touches.first {
            nextTouchID &+= 1
            touchIDs[ObjectIdentifier(touch)] = nextTouchID
            let event = YapTouchEvent(
                touchID: nextTouchID, point: touch.location(in: self), timestamp: touch.timestamp
            )
            let prior = arbiter.touches
            apply(arbiter.touchBegan(event), now: touch.timestamp, prior: prior)
            return
        }
        var events: [YapTouchEvent] = []
        events.reserveCapacity(touches.count)
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            nextTouchID &+= 1
            touchIDs[ObjectIdentifier(touch)] = nextTouchID
            events.append(YapTouchEvent(
                touchID: nextTouchID, point: touch.location(in: self), timestamp: touch.timestamp
            ))
        }
        guard let now = events.last?.timestamp else { return }
        let prior = arbiter.touches
        apply(arbiter.touchesBegan(events), now: now, prior: prior)
    }

    fileprivate func fingersMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let touchID = touchIDs[ObjectIdentifier(touch)] else { continue }
            // A finger that is gliding, or may be, is followed point by point: the system
            // folds the touches it could not deliver in time into the next event, and a
            // path read from the events alone would have its corners cut off whenever the
            // app in front, or this keyboard, was busy for a frame. Any other finger only
            // needs to know where it is now.
            var samples = [touch]
            if arbiter.tracksPath(of: touchID), let coalesced = event?.coalescedTouches(for: touch), !coalesced.isEmpty {
                samples = coalesced
            }
            for sample in samples {
                let prior = arbiter.touches
                let moved = YapTouchEvent(
                    touchID: touchID, point: sample.location(in: self), timestamp: sample.timestamp
                )
                apply(arbiter.touchMoved(moved), now: sample.timestamp, prior: prior)
            }
        }
        // The trail is redrawn once for the whole event, however many points it brought.
        overlay?.flushTrail()
    }

    fileprivate func fingersEnded(_ touches: Set<UITouch>) {
        if touches.count == 1, let touch = touches.first {
            if let touchID = touchIDs.removeValue(forKey: ObjectIdentifier(touch)) {
                let prior = arbiter.touches
                let event = YapTouchEvent(touchID: touchID, point: touch.location(in: self), timestamp: touch.timestamp)
                liftedTouchIDs.insert(touchID)
                apply(arbiter.touchEnded(event), now: touch.timestamp, prior: prior)
                liftedTouchIDs.remove(touchID)
                setPressed(nil, for: touchID)
            }
            // After the character and the keycap's release, not before them: warming the
            // haptics is for the next key, and it waits a turn of the run loop.
            session.feedback.prepareSoon()
            return
        }
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            guard let touchID = touchIDs.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            let prior = arbiter.touches
            let event = YapTouchEvent(touchID: touchID, point: touch.location(in: self), timestamp: touch.timestamp)
            liftedTouchIDs.insert(touchID)
            apply(arbiter.touchEnded(event), now: touch.timestamp, prior: prior)
            liftedTouchIDs.remove(touchID)
            setPressed(nil, for: touchID)
        }
        // After the character and the keycap's release, not before them: warming the
        // haptics is for the next key, and it waits a turn of the run loop.
        session.feedback.prepareSoon()
    }

    fileprivate func fingersCancelled(_ touches: Set<UITouch>) {
        for touch in touches {
            guard let touchID = touchIDs.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            let prior = arbiter.touches
            let event = YapTouchEvent(touchID: touchID, point: touch.location(in: self), timestamp: touch.timestamp)
            apply(arbiter.touchCancelled(event), now: touch.timestamp, prior: prior)
            setPressed(nil, for: touchID)
        }
        session.feedback.prepareSoon()
    }

    // MARK: Effects

    /// Carries out what the arbiter decided, in the order it decided it.
    ///
    /// - Parameter prior: the fingers that were down before the event, for telling a
    ///   character slid to from Shift or `123` apart from one that was pressed.
    private func apply(_ effects: [YapTouchEffect], now: TimeInterval, prior: [YapActiveTouch]) {
        let settings = session.settings
        applyDepth += 1
        for effect in effects {
            switch effect {
            case .feedback(.keyDown(let kind)):
                session.feedback.keyDown(kind)
            case .feedback(.trackpadActivated):
                if settings.spacebarTrackpad { session.feedback.trackpadActivated() }
            case .feedback(.alternateSelectionChanged):
                if settings.longPressAlternates { session.feedback.selectionChanged(now: now) }
            case .feedback(.caretSlideActivated):
                if settings.spacebarTrackpad { session.feedback.caretSlideActivated() }

            case .highlight(let touchID, let key):
                setPressed(key, for: touchID)

            case .showCallout(let touchID, let geometry, let label),
                 .updateCallout(let touchID, let geometry, let label):
                if settings.keyCallouts, palette.theme.showsCallout(forLabel: label) {
                    overlay?.showCallout(touchID: touchID, geometry: geometry, label: label)
                }
            case .dismissCallout(let touchID, let linger):
                overlay?.dismissCallout(touchID: touchID, at: linger > 0 ? now + linger : nil)

            case .openAlternates(let touchID, let geometry, let selectedIndex):
                if settings.longPressAlternates {
                    overlay?.showRibbon(touchID: touchID, geometry: geometry, selectedIndex: selectedIndex)
                }
            case .updateAlternates(let touchID, let selectedIndex):
                overlay?.selectRibbon(touchID: touchID, index: selectedIndex)
            case .dismissAlternates(let touchID):
                overlay?.dismissRibbon(touchID: touchID)

            case .commitCharacter(let commit):
                type(commit, now: now, prior: prior)
            case .commitSpace:
                session.space(now: now)
            case .commitReturn:
                session.returnKey(now: now)

            case .shiftHoldBegan:
                session.shiftHoldBegan(now: now)
            case .shiftHoldEnded:
                session.shiftHoldEnded(now: now)
            case .shiftHoldCancelled:
                session.shiftHoldCancelled(now: now)

            case .layerChanged(let layer, let cause):
                if cause == .autoReturn, !settings.autoReturnToLetters, layer == .letters, shownLayer != .letters {
                    layerToRestore = shownLayer
                }
                needsRender = true

            case .backspaceDown:
                let result = session.backspaceDown(now: now)
                backspaceDeadline = result.nextBackspaceDelay.map { now + $0 }
            case .backspaceUp:
                session.backspaceUp(now: now)
                backspaceDeadline = nil

            case .trackpadBegan:
                trackpadIsLive = settings.spacebarTrackpad
                if trackpadIsLive { session.trackpadBegan(now: now) }
            case .caretSlideBegan:
                // Only asked for with the trackpad switched on (`syncGestures`).
                trackpadIsLive = settings.spacebarTrackpad
                if trackpadIsLive { session.trackpadBegan(now: now, slides: true) }

            case .backspaceSweepBegan:
                session.backspaceSweepBegan(now: now)
            case .backspaceSweepDelete:
                if session.backspaceSweepDelete(now: now).events.contains(where: Self.isSweepDelete) {
                    session.feedback.sweepDeleted()
                }
            case .backspaceSweepRestore:
                if session.backspaceSweepRestore(now: now).events.contains(where: Self.isSweepRestore) {
                    session.feedback.sweepRestored()
                }
            case .backspaceSweepEnded:
                session.backspaceSweepEnded(now: now)

            case .glideBegan(_, let points):
                overlay?.beginTrail(points: points, reduceMotion: palette.accessibility.reduceMotion, at: now)
                // After short memory let the word list go, it is read again while the
                // finger is still travelling, not when it lifts.
                session.glideBegan()
            case .glideMoved(_, let point):
                overlay?.extendTrail(to: point, at: now)
            case .glideEnded(_, let points, let fallback):
                overlay?.endTrail()
                // The layout the finger drew on: a glide never changes the layer.
                if !session.glide(points: points, snapshot: arbiter.snapshot, now: now), let fallback {
                    // No word runs that way. The key the finger lifted on is typed, as a
                    // finger that slides onto a key and lifts has always typed it.
                    type(fallback, now: now, prior: prior)
                }
            case .glideCancelled:
                overlay?.endTrail()
            case .trackpadMoved(_, let deltaX):
                guard trackpadIsLive else { break }
                let result = session.trackpadMoved(deltaX: deltaX, now: now)
                if result.trackpadStep?.firesSelectionHaptic == true {
                    session.feedback.selectionChanged(now: now)
                }
            case .trackpadEnded(let touchID):
                if trackpadIsLive {
                    trackpadIsLive = false
                    session.trackpadEnded(now: now)
                } else if liftedTouchIDs.contains(touchID) {
                    // The trackpad is switched off, so a long press on Space is a Space.
                    session.space(now: now)
                }
            case .keycapLabelsDimmed(let dimmed):
                guard settings.spacebarTrackpad else { break }
                let duration = dimmed ? YapTouchArbiter.trackpadLabelFadeOut : YapTouchArbiter.trackpadLabelFadeIn
                renderer.setLabelsDimmed(dimmed, duration: palette.accessibility.reduceMotion ? 0 : duration)

            case .globeTap:
                // With the system's handler wired to the control, it has already switched.
                if !globeControl.hasInputModeHandler { onGlobeTap?() }
            case .globeLongPress:
                // The list of keyboards is the system's, opened from the control's own events.
                break
            case .micTap:
                session.micTapped()
            case .micHoldBegan:
                // Push-to-talk on the letter deck: the keys stay where they are.
                session.micHoldBegan()
            case .micHoldEnded:
                session.micHoldEnded()
            case .micHoldCancelled:
                session.micHoldCancelled()
            }
        }
        applyDepth -= 1
        guard applyDepth == 0 else { return }
        restoreLayerIfDue()
        renderIfNeeded()
        reschedule()
    }

    /// Types what a finger committed, minus what the user has switched off.
    private func type(_ commit: YapCharacterCommit, now: TimeInterval, prior: [YapActiveTouch]) {
        let settings = session.settings
        if !settings.slideChords, let touch = prior.first(where: { $0.id == commit.touchID }) {
            switch touch.role {
            case .shiftChord, .layerChord:
                // Slid from Shift or `123` onto this key. With slide chords off that types
                // nothing; the modifier itself still does what a tap on it does.
                return
            default:
                break
            }
        }
        var text = commit.base
        if commit.isAlternate, !settings.longPressAlternates {
            // No row was shown, so the key types its own character.
            text = arbiter.snapshot.key(commit.key)?.output ?? commit.base
        }
        session.character(text, isShiftChord: commit.isShiftChord, now: now)
    }

    private static func isSweepDelete(_ event: YapTypingResult.Event) -> Bool {
        if case .sweepDeleted = event { return true }
        return false
    }

    private static func isSweepRestore(_ event: YapTypingResult.Event) -> Bool {
        if case .sweepRestored = event { return true }
        return false
    }

    /// Tells the arbiter which sliding gestures to look for: what the user has switched
    /// on, where the field allows it. A finger already down keeps what it landed with.
    ///
    /// - A glide types a word, so only where words are predicted at all.
    /// - Sliding along Space is the trackpad without the hold, so only with the trackpad on.
    /// - A Delete swipe has to remember what it took to give it back, so never in a
    ///   secure or restricted field, where nothing typed is remembered.
    private func syncGestures() {
        let settings = session.settings
        let policy = session.coordinator.policy
        let gestures = YapTouchGestureOptions(
            glide: session.allowsGlide,
            spaceSlide: settings.gboardGestures && settings.spacebarTrackpad,
            backspaceSweep: settings.gboardGestures && policy.allowsShadowBuffer
        )
        if arbiter.gestures != gestures {
            arbiter.gestures = gestures
        }
    }

    private func setPressed(_ key: YapKeyID?, for touchID: UInt64) {
        let previous = pressedKeys[touchID]
        guard previous != key else { return }
        pressedKeys[touchID] = key
        if let previous, !pressedKeys.values.contains(previous) {
            renderer.setPressed(false, keyID: previous)
        }
        if let key {
            renderer.setPressed(true, keyID: key)
        }
    }

    /// With the automatic return to letters switched off, puts back the layer Space,
    /// Return or an apostrophe took away, once no finger is left to be dropped by it.
    private func restoreLayerIfDue() {
        guard let layer = layerToRestore, arbiter.touches.isEmpty else { return }
        layerToRestore = nil
        guard arbiter.layer != layer else { return }
        _ = arbiter.setLayer(layer)
        needsRender = true
    }

    // MARK: Results from the typing engine

    /// Mirrors what the coordinator now says: Shift, Return, the layer, the hitbox model.
    private func absorb(_ result: YapTypingResult, now: TimeInterval) {
        syncShiftMode()
        if result.contains(.wiped) { syncGestures() }
        if result.contains(.shiftChanged) || result.contains(.wiped) {
            needsRender = true
        }
        if result.isReturnEnabled != arbiter.snapshot.returnKey.isEnabled {
            // Only Return's look changes: no finger is dropped for it.
            needsRender = true
            apply(arbiter.updateLayout(makeRequest()), now: now, prior: [])
        }
        if result.returnsToLettersLayer, session.settings.autoReturnToLetters {
            for effect in arbiter.requestReturnToLetters() {
                if case .layerChanged = effect { needsRender = true }
            }
        }
        syncHitboxContext()
        if !result.events.isEmpty, !result.contains(.ignored) {
            idleDeadline = now + YapTextShadowEngine.idleReconcileInterval
        }
        // A result that came from the bar or the host, not from a touch, still has to
        // reach the screen.
        guard applyDepth == 0 else { return }
        renderIfNeeded()
        reschedule()
    }

    private func syncHitboxContext() {
        arbiter.hitboxContext = session.hitboxContext
    }

    /// The voice key went from warm to cold, started listening or finished: the Mic keycap
    /// is redrawn. Nothing moves, so no finger is dropped.
    private func voicePhaseDidChange() {
        guard !isHidden, window != nil else {
            needsRender = true
            return
        }
        guard applyDepth == 0 else { return }
        renderIfNeeded()
    }

    /// Tells the arbiter how Shift stands, so letters, callouts and alternates show the
    /// case the next key will type. Read from the typing engine itself, not from a result:
    /// the deck may be shown long after the last one, with Shift armed at a sentence start.
    private func syncShiftMode() {
        let mode: YapTouchShiftMode
        switch session.shiftState {
        case .off, .manualSuppressed: mode = .off
        case .autoOnce, .manualOnce: mode = .once
        case .capsLock: mode = .locked
        }
        guard arbiter.shiftMode != mode else { return }
        arbiter.shiftMode = mode
        needsRender = true
    }

    private func fieldDidChange(documentChanged: Bool) {
        refreshPalette()
        syncGestures()
        if documentChanged {
            cancelInteraction()
            // A new field opens on its own first layer.
            _ = arbiter.setLayer(session.field.keyboardType.initialLayer)
        }
        needsRender = true
        setNeedsLayout()
        if window != nil { layoutIfNeeded() }
    }

    // MARK: Timer

    private func ensureTimer() -> Timer {
        if let timer { return timer }
        // One timer for the keyboard's whole life. It repeats so it stays valid, and is
        // only ever moved, never rebuilt.
        let timer = Timer(fire: .distantFuture, interval: 86_400, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.timerFired()
            }
        }
        timer.tolerance = 0
        // Common modes: a finger held down keeps the run loop in tracking.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        return timer
    }

    private func reschedule() {
        var earliest = arbiter.nextDeadline
        if let d = backspaceDeadline, earliest == nil || d < earliest! { earliest = d }
        if let d = idleDeadline, earliest == nil || d < earliest! { earliest = d }
        if let d = overlay?.nextDeadline, earliest == nil || d < earliest! { earliest = d }
        guard let earliest else {
            timer?.fireDate = .distantFuture
            return
        }
        let delay = max(0, earliest - YapKeyboardTypingSession.now())
        ensureTimer().fireDate = Date(timeIntervalSinceNow: delay)
    }

    private func timerFired() {
        let now = YapKeyboardTypingSession.now()
        if let deadline = arbiter.nextDeadline, deadline <= now {
            let prior = arbiter.touches
            apply(arbiter.tick(now: now), now: now, prior: prior)
        }
        if let deadline = backspaceDeadline, deadline <= now {
            let result = session.backspaceRepeat(now: now)
            if let delay = result.nextBackspaceDelay {
                backspaceDeadline = now + delay
                session.feedback.deleteRepeated(
                    now: now, isWordTransition: result.backspaceStep?.isWordTransition ?? false
                )
            } else {
                backspaceDeadline = nil
            }
        }
        if let deadline = idleDeadline, deadline <= now {
            idleDeadline = nil
            session.idle(now: now)
        }
        overlay?.expire(now: now)
        reschedule()
    }

    // MARK: Lifecycle

    /// Drops every finger, callout and repeat, typing nothing. For the keyboard going
    /// away, the field changing and the deck being hidden.
    public func cancelInteraction() {
        let now = YapKeyboardTypingSession.now()
        apply(arbiter.cancelAll(), now: now, prior: [])
        touchIDs.removeAll()
        liftedTouchIDs.removeAll()
        for key in Set(pressedKeys.values) {
            renderer.setPressed(false, keyID: key)
        }
        pressedKeys.removeAll()
        backspaceDeadline = nil
        idleDeadline = nil
        layerToRestore = nil
        trackpadIsLive = false
        overlay?.dismissAll()
        overlay?.cancelTrail()
        renderer.setLabelsDimmed(false, duration: 0)
        reschedule()
    }

    /// The deck has just been shown: start on the field's first layer, with warm haptics.
    public func activate() {
        cancelInteraction()
        _ = arbiter.setLayer(session.field.keyboardType.initialLayer)
        syncGestures()
        syncShiftMode()
        syncHitboxContext()
        needsRender = true
        setNeedsLayout()
        session.feedback.prepare()
        // The word list is read ahead of the first glide, off the main thread.
        session.warmGlide()
    }

    /// Memory is short: drop what can be drawn again.
    public func purgeCaches() {
        YapKeyLayoutEngine.purgeLayoutCache()
        renderer.purge()
        overlay?.purge()
        accessibilityCache = nil
        needsRender = true
        needsFullRender = true
        setNeedsLayout()
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        cancelInteraction()
        timer?.invalidate()
        timer = nil
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        refreshPalette()
        setNeedsLayout()
        if !isHidden { session.warmGlide() }
    }

    // MARK: Accessibility

    public override var isAccessibilityElement: Bool {
        get { false }
        set {}
    }

    public override var accessibilityElements: [Any]? {
        get {
            if let accessibilityCache { return accessibilityCache }
            let elements = arbiter.snapshot.keys.filter { $0.role != .blank }.map { key -> YapKeyAccessibilityElement in
                let element = YapKeyAccessibilityElement(accessibilityContainer: self)
                element.keyID = key.id
                element.deck = self
                element.accessibilityFrameInContainerSpace = key.visualFrame
                // The Mic key says what a press does right now: dictate here, or open Yap.
                element.accessibilityLabel = key.role == .mic
                    ? session.voicePhase.micKey.accessibilityLabel
                    : Self.accessibilityLabel(for: key, uppercase: arbiter.isUppercase)
                element.accessibilityIdentifier = "yap_key_\(key.id.rawValue)"
                element.accessibilityTraits = key.isEnabled ? .keyboardKey : [.keyboardKey, .notEnabled]
                return element
            }
            accessibilityCache = elements
            return elements
        }
        set {}
    }

    private static func accessibilityLabel(for key: YapKeySpec, uppercase: Bool) -> String {
        switch key.role {
        case .shift: return "Shift"
        case .delete: return "Delete"
        case .globe: return "Next Keyboard"
        case .mic: return "Dictate"
        case .space: return "Space"
        case .return: return key.label.capitalized
        case .layerToggle(let target):
            switch target {
            case .letters: return "Letters"
            case .numbers: return "Numbers"
            case .symbols: return "Symbols"
            case .numberPad: return "Numbers"
            }
        case .character, .blank:
            return key.label(shifted: uppercase)
        }
    }

    /// A key activated by VoiceOver or Switch Control: one complete tap at its centre.
    fileprivate func activateKey(_ keyID: YapKeyID) -> Bool {
        guard let key = arbiter.snapshot.key(keyID), key.isEnabled else { return false }
        nextTouchID &+= 1
        let touchID = nextTouchID
        let point = CGPoint(x: key.visualFrame.midX, y: key.visualFrame.midY)
        let now = YapKeyboardTypingSession.now()
        var prior = arbiter.touches
        apply(
            arbiter.touchBegan(YapTouchEvent(touchID: touchID, point: point, timestamp: now)),
            now: now, prior: prior
        )
        prior = arbiter.touches
        liftedTouchIDs.insert(touchID)
        apply(
            arbiter.touchEnded(YapTouchEvent(touchID: touchID, point: point, timestamp: now + 0.02)),
            now: now + 0.02, prior: prior
        )
        liftedTouchIDs.remove(touchID)
        setPressed(nil, for: touchID)
        return true
    }
}
