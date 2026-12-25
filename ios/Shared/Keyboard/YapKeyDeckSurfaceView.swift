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

    /// The trail's shape and what the open space shows, as they were chosen in Yap.
    private let look: YapKeyboardLookLoader
    /// Behind the letter keys, while they are blank and there is something to show there.
    private(set) var canvas: YapBlankCanvasOverlayView?

    /// What is drawn over the keys while a finger drags from Delete or along Space, and what the
    /// Lens does with one.
    private lazy var drag = YapDragSurface(session: session) { [weak self] in self?.overlay }

    // What the Customization Studio and Reed add. Made the first time they are needed.
    private lazy var studioGestures = YapDeckGestures(host: self)
    private var craftLayers: YapKeycapCraftLayers?
    private var homing: YapHapticHoming?
    /// Reed's strip, over the keys and in their place.
    private(set) var reedView: YapReedStripView?
    private(set) var isShowingReed = false
    /// The hardware chosen in Appearance, which Reed is a piece of under a theme of Yap's own.
    public var hardwareStyle = YapHardwareDeckStyle.default {
        didSet { reedView?.deckStyle = hardwareStyle }
    }
    /// The Studio changed something: keys are counted, and more than the arbiter is asked.
    private var isStudied = false
    /// Fingers are shown to the gestures first: the Studio's, or those of Silent & Fast Typing.
    private var watchesGestures = false
    /// Where the finger that is being dealt with landed.
    private var landing: (x: Double, radius: CGFloat, isReturn: Bool) = (0, 0, false)
    /// Keys that were pressed while the microphone was live, and may have been held for it.
    private var voiceHolds: [UInt64: (key: YapVoiceModifierKey, at: TimeInterval)] = [:]
    /// The key each finger landed on, for the sound it makes coming up.
    private var landedOn: [UInt64: YapKeySpec] = [:]

    /// Arbiter touch IDs for the fingers that are down.
    private var touchIDs: [ObjectIdentifier: UInt64] = [:]
    private var nextTouchID: UInt64 = 0
    /// Fingers that lifted in the event being handled, as opposed to being cancelled.
    private var liftedTouchIDs: Set<UInt64> = []
    private var pressedKeys: [UInt64: YapKeyID] = [:]

    private var timer: Timer?
    private var scheduledDeadline: TimeInterval?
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
        var isControlOn: Bool
    }
    /// How deep `apply` is nested: a key typed inside it comes back through `absorb`,
    /// which may have effects of its own. The deck is drawn once, when the outermost ends.
    private var applyDepth = 0
    private var accessibilityCache: [YapKeyAccessibilityElement]?

    public convenience init(session: YapKeyboardTypingSession) {
        self.init(session: session, lookStore: YapKeyboardHost.sharedStore)
    }

    /// - Parameter lookStore: where the trail's shape and the open space's are read from.
    init(session: YapKeyboardTypingSession, lookStore: YapSharedStore?) {
        self.session = session
        look = YapKeyboardLookLoader(store: lookStore)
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
            glideTrailColor: session.settings.glideTrailColor,
            craft: session.settings.customization.craft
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
        session.onVoiceLevelChange = { [weak self] in self?.voiceLevelDidChange() }
        session.onReedBarYield = { [weak self] yields in self?.reedView?.yieldsBar = yields }
        session.onGlideRead = { [weak self] anchors in self?.overlay?.bloom(anchors) }
        session.reed.onPostureChange = { [weak self] in self?.syncReed() }
        session.studio.onControlChange = { [weak self] in self?.controlDidChange() }
        session.studio.onWearChange = { [weak self] in self?.redraw() }
        look.onChange = { [weak self] in self?.lookDidChange() }
        look.onLevel = { [weak self] level in self?.canvas?.setLevel(level) }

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
        var request = YapKeyLayoutRequest(
            availableWidth: bounds.width,
            availableHeight: bounds.height,
            isCompactLandscape: landscape,
            safeAreaLeft: landscape ? safeAreaInsets.left : 0,
            safeAreaRight: landscape ? safeAreaInsets.right : 0,
            keyboardType: field.keyboardType,
            layer: nil,
            // Return takes the best of what a search finds, and in a note begins the next line.
            returnKeyType: session.isSearchingEmoji ? .done : session.isJotting ? .next : field.returnKeyType,
            returnKeyEnabled: session.isReturnEnabled,
            showsGlobe: field.showsGlobe,
            showsMic: field.showsMic,
            decimalSeparator: YapKeyLayoutEngine.decimalSeparator(for: .current),
            options: session.studio.layoutOptions
        )
        // Folded, the letters keep the places they have on the whole deck: Reed is read off
        // those, and not off a deck squeezed into its strip.
        if session.reed.isShown { request.availableHeight = nil }
        return request
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        syncLayout()
        if let reedView, reedView.frame != bounds { reedView.frame = bounds }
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
        if snapshot.layer == .letters { session.syncLetterKeys(snapshot) }
        session.reed.deckDidLayOut(snapshot)
        // Whether there are keys that act is only known once there are keys.
        if watchesGestures || isStudied { configureGestures() }
        session.surfaceDidLayout(barHeight: snapshot.accessoryBarFrame.height, width: snapshot.size.width)
        session.surfaceInsetsDidChange(left: snapshot.request.safeAreaLeft, right: snapshot.request.safeAreaRight)
    }

    private func renderIfNeeded() {
        // Reed is up: the keys under it are drawn when they come back.
        guard !isShowingReed else { return }
        let snapshot = arbiter.snapshot
        let state = DrawnState(
            shiftState: session.shiftState,
            isShiftHeld: arbiter.isShiftHeld,
            isUppercase: arbiter.isUppercase,
            layer: snapshot.layer,
            returnKey: snapshot.returnKey,
            voicePhase: session.voicePhase,
            isControlOn: session.studio.control.state != .off
        )
        // Fast path on every keystroke/move: avoid deep-comparing the full 30-key layout
        // snapshot when nothing marked the deck dirty and none of the drawn states changed.
        guard needsRender || needsFullRender || state != drawn else { return }
        let scale = max(traitCollection.displayScale, 1)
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

        var renderState = YapKeycapRenderState(
            palette: palette,
            shiftState: session.shiftState,
            isShiftHeld: arbiter.isShiftHeld,
            isUppercase: arbiter.isUppercase,
            pressed: pressedKeys.isEmpty ? [] : Set(pressedKeys.values),
            displayScale: scale,
            voicePhase: session.voicePhase
        )
        if isStudied {
            renderState.alphaLayout = snapshot.request.options.alphaLayout
            renderState.legendOpacities = session.studio.legendOpacities
            renderState.spaceLegend = palette.craft.spacebar.legend(language: session.language)
            renderState.isControlOn = state.isControlOn
        }

        if hadFullRender, let prev = previousDrawn, let prevSnap = previousSnapshot {
            if !geometryChanged {
                let shiftChanged = state.shiftState != prev.shiftState
                    || state.isShiftHeld != prev.isShiftHeld
                    || state.isUppercase != prev.isUppercase
                let voiceChanged = state.voicePhase != prev.voicePhase
                if state.isControlOn != prev.isControlOn {
                    // Ctrl is on the deck only of someone who put it there: the whole is drawn.
                } else if shiftChanged && !voiceChanged {
                    // Common 120Hz hot path: one-shot Shift arm/release updates ONLY Shift + letter labels.
                    renderer.updateShiftAndCase(snapshot, state: renderState)
                    accessibilityCache = nil
                    return
                }
                else if voiceChanged && !shiftChanged {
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

        syncCanvas()
        renderer.render(snapshot, state: renderState)
        syncCraft(snapshot, scale: scale)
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
        let systemIsDark = traitCollection.userInterfaceStyle == .dark
        if session.systemIsDark != systemIsDark {
            session.systemIsDark = systemIsDark
            // The safelight may be for a dark keyboard only.
            session.resolveFieldProfile()
        }
        let craft = session.settings.customization.craft
        let trail = YapKeyboardTheme.trail(
            chosen: look.choices.trail, followsTheme: look.choices.trailFollowsTheme,
            on: craft.colorway ?? session.settings.themeID, color: session.settings.glideTrailColor
        )
        let resolved = YapKeyboardSurfacePalette.resolve(
            appearance: session.field.appearance,
            fallbackIsDark: traitCollection.userInterfaceStyle == .dark,
            overSystemBackdrop: isOverSystemBackdrop,
            accessibility: .current,
            theme: session.settings.themeID,
            themeAppearance: session.settings.themeAppearance,
            blendsWithDock: session.settings.blendWithBottomDock,
            glideTrailColor: trail.color,
            glideTrailStyle: trail.style,
            craft: craft,
            isSafelit: session.studio.profile?.isSafelit ?? false
        )
        guard resolved != palette else { return }
        palette = resolved
        overlay?.palette = resolved
        reedView?.palette = resolved
        onPaletteChange?(resolved)
        needsRender = true
        needsFullRender = true
        renderIfNeeded()
    }

    @objc private func accessibilitySettingsChanged() {
        refreshPalette()
        syncCanvas()
    }

    // MARK: The open space

    private func lookDidChange() {
        refreshPalette()
        syncCanvas()
    }

    /// Puts what was chosen for the open space behind the letters, or takes it away: it is
    /// only there on the letter layer of a theme that prints none.
    private func syncCanvas() {
        let snapshot = arbiter.snapshot
        let mode = look.choices.canvas
        guard mode != .clean, !isShowingReed, palette.theme.hidesLetterLegends, snapshot.layer == .letters,
              !snapshot.letterKeyIndices.isEmpty else {
            canvas?.removeFromSuperview()
            canvas = nil
            look.followsVoice = false
            renderer.capsContainer.zPosition = 0
            return
        }
        let canvas = self.canvas ?? {
            let canvas = YapBlankCanvasOverlayView()
            insertSubview(canvas, at: 0)
            self.canvas = canvas
            return canvas
        }()
        // Caps that let nothing through go under it, and the marks on F and J stay over it.
        let hidesWhatIsBehind = palette.surfaceStyle.isSculpted || palette.keyFill.cgColor.alpha > 0.99
        renderer.capsContainer.zPosition = hidesWhatIsBehind ? -1 : 0
        let zone = snapshot.letterKeyIndices.reduce(CGRect.null) { $0.union(snapshot.keys[$1].visualFrame) }
        if canvas.frame != zone { canvas.frame = zone }
        let wash = look.choices.wash ?? [palette.theme.accent]
        canvas.show(YapBlankCanvasOverlayView.Look(
            mode: mode, ink: palette.label, wash: wash.map { UIColor($0) },
            reduceMotion: palette.accessibility.reduceMotion
        ))
        syncCanvasVoice()
    }

    private func syncCanvasVoice() {
        guard let canvas else { return }
        let isListening = session.voicePhase.isListening
        canvas.setListening(isListening)
        look.followsVoice = isListening && look.choices.canvas == .voiceWave && !palette.accessibility.reduceMotion
    }

    // MARK: The Studio

    /// Draws every key again with what is known now.
    private func redraw() {
        needsRender = true
        needsFullRender = true
        guard applyDepth == 0 else { return }
        renderIfNeeded()
    }

    private func controlDidChange() {
        needsRender = true
        guard applyDepth == 0 else { return }
        renderIfNeeded()
    }

    /// Puts the Studio's layers over the caps, or takes them away: a keyboard nobody has
    /// changed has none.
    private func syncCraft(_ snapshot: YapKeyLayoutSnapshot, scale: CGFloat) {
        guard YapKeycapCraftLayers.isNeeded(for: palette.craft) else {
            craftLayers?.overCaps.removeFromSuperlayer()
            craftLayers?.underCaps.removeFromSuperlayer()
            craftLayers = nil
            return
        }
        let layers = craftLayers ?? {
            let made = YapKeycapCraftLayers()
            layer.insertSublayer(made.overCaps, above: renderer.capsContainer)
            layer.insertSublayer(made.underCaps, below: renderer.capsContainer)
            craftLayers = made
            return made
        }()
        layers.render(snapshot, palette: palette, scale: scale) { session.studio.shine(for: $0) }
        layers.showVoice(phase: session.voicePhase, level: session.voiceLevel)
    }

    private func voiceLevelDidChange() {
        craftLayers?.showVoice(phase: session.voicePhase, level: session.voiceLevel)
    }

    private func studioDidChange() {
        let customization = session.settings.customization
        isStudied = !customization.isStudioUntouched
        watchesGestures = isStudied || !session.silent.gestureOwners(map: customization.gestures).isEmpty
        homing = customization.craft.hapticHoming ? YapHapticHoming(layout: customization.layout.alphaLayout) : nil
        configureGestures()
        // The slider fades the letters out on their way to the microphone.
        let shows = customization.fusion.blend.map { max(YapVoiceKeyBlend.layout($0).keysOpacity, 0.45) } ?? 1
        if alpha != CGFloat(shows) { alpha = CGFloat(shows) }
        needsFullRender = true
    }

    private func configureGestures() {
        studioGestures.configure(
            session.settings.customization, hasActionKeys: arbiter.snapshot.keys.contains { $0.action != nil }
        )
    }

    /// The key under a finger that is gliding or moving the cursor: a tick on the home keys.
    private func home(at point: CGPoint, now: TimeInterval) {
        guard homing != nil else { return }
        let key = arbiter.snapshot.visualKey(at: point).flatMap { $0.isLetter ? $0.output : nil }
        if homing?.moved(over: key, at: now) == true { session.feedback.homingTick() }
    }

    /// The key of a finger that only pressed it is felt coming up.
    private func release(_ touchID: UInt64, prior: [YapActiveTouch]) {
        guard let touch = prior.first(where: { $0.id == touchID }), !touch.cancelled,
              let kind = touch.role.releaseFeedback else { return }
        session.feedback.keyReleased(kind)
    }

    private func noteKey(_ id: YapKeyID) {
        // Which keys an emoji was looked for with, or a note written, is nobody's to count.
        guard isStudied, !session.isTypingElsewhere, let key = arbiter.snapshot.key(id) else { return }
        session.studio.noteKey(key)
    }

    // MARK: Reed

    /// Reed's strip is up, or the keys are.
    private func syncReed() {
        let shows = session.reed.isShown
        if shows, reedView == nil {
            let made = YapReedStripView(session: session, palette: palette)
            made.deckStyle = hardwareStyle
            made.yieldsBar = session.yieldsReedBar
            made.frame = bounds
            addSubview(made)
            reedView = made
        }
        guard isShowingReed != shows else {
            reedView?.refresh()
            return
        }
        cancelInteraction()
        isShowingReed = shows
        if shows {
            _ = arbiter.setLayer(.letters)
            globeControl.isHidden = true
        }
        reedView?.isHidden = !shows
        for keys in [renderer.capsContainer, renderer.glyphContainer, craftLayers?.overCaps, craftLayers?.underCaps] {
            keys?.isHidden = shows
        }
        accessibilityCache = nil
        lastRenderedSnapshot = nil
        needsFullRender = true
        syncCanvas()
        setNeedsLayout()
        if window != nil { layoutIfNeeded() }
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }

    /// Presses the keys down toward the bottom edge by as much as the bar over them has come
    /// down. 0 lets them up again.
    func fold(by drop: CGFloat) {
        let height = bounds.height, bar = arbiter.snapshot.accessoryBarFrame.height
        guard drop > 0, height - bar > drop else {
            layer.sublayerTransform = CATransform3DIdentity
            return
        }
        // About the bottom edge: a layer's sublayers are transformed about its middle.
        let share = (height - bar - drop) / (height - bar)
        var fold = CATransform3DMakeTranslation(0, height / 2, 0)
        fold = CATransform3DScale(fold, 1, share, 1)
        layer.sublayerTransform = CATransform3DTranslate(fold, 0, -height / 2, 0)
    }

    private func passToReed(_ touches: Set<UITouch>, _ phase: YapReedController.TouchPhase) {
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            let known = ObjectIdentifier(touch)
            if phase == .began {
                nextTouchID &+= 1
                touchIDs[known] = nextTouchID
            }
            guard let id = touchIDs[known] else { continue }
            if phase == .ended || phase == .cancelled { touchIDs.removeValue(forKey: known) }
            let point = touch.location(in: self)
            if session.silent.takes(YapSilentTouch(id: id, phase: Self.phase(phase), point: point, time: touch.timestamp)) { continue }
            session.reed.touch(id, phase, at: point, time: touch.timestamp)
        }
    }

    private static func phase(_ phase: YapReedController.TouchPhase) -> YapSilentTouch.Phase {
        switch phase {
        case .began: return .began
        case .moved: return .moved
        case .ended: return .ended
        case .cancelled: return .cancelled
        }
    }

    // MARK: Hit testing

    /// The bar's strip belongs to the SwiftUI controls underneath, all but its last few
    /// points in portrait: the bar is drawn right down to the keys, and a thumb that lands
    /// just over a key means the key. The arbiter pulls such a touch down onto the top row.
    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if isShowingReed { return reedView?.claims(point) ?? false }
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

    /// Looks at a finger as it lands, before the arbiter does. Returns whether it is one the
    /// Studio's gestures keep.
    private func studioTakes(_ event: YapTouchEvent, radius: CGFloat) -> Bool {
        guard watchesGestures else { return false }
        if isStudied {
            let key = arbiter.snapshot.hitKey(at: event.point)
            let width = max(bounds.width, 1)
            landing = (Double(event.point.x / width) * 2 - 1, radius, key?.role == .return)
            landedOn[event.touchID] = key
            if session.voicePhase.isListening, session.settings.customization.fusion.modifiers.isEnabled,
               let held = key.flatMap(YapDeckGestures.voiceKey(for:)) {
                voiceHolds[event.touchID] = (held, event.timestamp)
            }
        }
        return studioGestures.began(event.touchID, at: event.point, time: event.timestamp) == .taken
    }

    /// The finger lifted: what the Studio makes of that. Returns whether the arbiter is not to
    /// be told, or was told otherwise.
    private func studioFinishes(_ event: YapTouchEvent, prior: [YapActiveTouch]) -> Bool {
        guard watchesGestures else { return false }
        if let key = landedOn.removeValue(forKey: event.touchID) {
            session.feedback.keyUp(key.role, x: YapKeySwitchAudioEngine.panPosition(of: key, in: arbiter.snapshot))
        }
        if let held = voiceHolds.removeValue(forKey: event.touchID),
           event.timestamp - held.at >= YapDeckGestures.voiceKeyHold,
           prior.first(where: { $0.id == event.touchID })?.modifierConsumed == false {
            // It was held for what was being said. Shift is not armed by it, and the letters
            // are back under `123`.
            session.studio.voiceKeyHeld(held.key)
            apply(arbiter.touchCancelled(event), now: event.timestamp, prior: prior)
            return true
        }
        return studioGestures.ended(event.touchID, at: event.point, time: event.timestamp) == .taken
    }

    fileprivate func fingersBegan(_ touches: Set<UITouch>) {
        // A cheek, and no finger. Its touch has no ID, so nothing more is made of it.
        if session.silent.ignoresTouches { return }
        if isShowingReed { return passToReed(touches, .began) }
        if touches.count == 1, let touch = touches.first {
            nextTouchID &+= 1
            touchIDs[ObjectIdentifier(touch)] = nextTouchID
            let event = YapTouchEvent(
                touchID: nextTouchID, point: touch.location(in: self), timestamp: touch.timestamp
            )
            if studioTakes(event, radius: touch.majorRadius) { return reschedule() }
            let prior = arbiter.touches
            apply(arbiter.touchBegan(event), now: touch.timestamp, prior: prior)
            return
        }
        var events: [YapTouchEvent] = []
        events.reserveCapacity(touches.count)
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            nextTouchID &+= 1
            touchIDs[ObjectIdentifier(touch)] = nextTouchID
            let event = YapTouchEvent(
                touchID: nextTouchID, point: touch.location(in: self), timestamp: touch.timestamp
            )
            if !watchesGestures {
                events.append(event)
            } else if !studioTakes(event, radius: touch.majorRadius) {
                // One at a time: the second of two may take the first back.
                let prior = arbiter.touches
                apply(arbiter.touchBegan(event), now: event.timestamp, prior: prior)
            }
        }
        guard let now = events.last?.timestamp else { return reschedule() }
        let prior = arbiter.touches
        apply(arbiter.touchesBegan(events), now: now, prior: prior)
    }

    fileprivate func fingersMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if isShowingReed { return passToReed(touches, .moved) }
        for touch in touches {
            guard let touchID = touchIDs[ObjectIdentifier(touch)] else { continue }
            if watchesGestures, studioGestures.moved(touchID, to: touch.location(in: self), time: touch.timestamp) == .taken {
                continue
            }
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
                let moved = YapTouchEvent(
                    touchID: touchID, point: sample.location(in: self), timestamp: sample.timestamp
                )
                let effects = arbiter.touchMoved(moved)
                if !effects.isEmpty {
                    apply(effects, now: sample.timestamp, prior: [])
                } else {
                    reschedule()
                }
                drag.moved(touchID, to: moved.point, time: moved.timestamp)
            }
        }
        // The trail is redrawn once for the whole event, however many points it brought.
        overlay?.flushTrail()
        // The Lens waits for a finger that rests.
        if drag.isActive { reschedule() }
    }

    fileprivate func fingersEnded(_ touches: Set<UITouch>) {
        if isShowingReed {
            passToReed(touches, .ended)
            session.feedback.prepareSoon()
            return
        }
        if touches.count == 1, let touch = touches.first {
            if let touchID = touchIDs.removeValue(forKey: ObjectIdentifier(touch)) {
                let prior = arbiter.touches
                let event = YapTouchEvent(touchID: touchID, point: touch.location(in: self), timestamp: touch.timestamp)
                drag.moved(touchID, to: event.point, time: event.timestamp)
                release(touchID, prior: prior)
                if !studioFinishes(event, prior: prior) {
                    liftedTouchIDs.insert(touchID)
                    apply(arbiter.touchEnded(event), now: touch.timestamp, prior: prior)
                    liftedTouchIDs.remove(touchID)
                }
                setPressed(nil, for: touchID)
                if watchesGestures { reschedule() }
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
            drag.moved(touchID, to: event.point, time: event.timestamp)
            release(touchID, prior: prior)
            if !studioFinishes(event, prior: prior) {
                liftedTouchIDs.insert(touchID)
                apply(arbiter.touchEnded(event), now: touch.timestamp, prior: prior)
                liftedTouchIDs.remove(touchID)
            }
            setPressed(nil, for: touchID)
        }
        if watchesGestures { reschedule() }
        // After the character and the keycap's release, not before them: warming the
        // haptics is for the next key, and it waits a turn of the run loop.
        session.feedback.prepareSoon()
    }

    fileprivate func fingersCancelled(_ touches: Set<UITouch>) {
        if isShowingReed { return passToReed(touches, .cancelled) }
        for touch in touches {
            guard let touchID = touchIDs.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            landedOn[touchID] = nil
            voiceHolds[touchID] = nil
            if watchesGestures, studioGestures.cancelled(touchID) == .taken { continue }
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
                if isStudied {
                    session.feedback.keyDown(kind, x: landing.x, radius: landing.radius, isReturn: landing.isReturn)
                } else {
                    session.feedback.keyDown(kind)
                }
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
            case .commitSpace(let touchID):
                if session.silent.takes(.space, at: landingPoint(of: touchID, prior), now: now) { break }
                noteKey(.space)
                canvas?.noteKeystroke(at: now)
                session.space(now: now)
            case .commitReturn(let touchID):
                if session.silent.takes(.return, at: landingPoint(of: touchID, prior), now: now) { break }
                noteKey(.return)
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

            case .backspaceDown(let touchID):
                if session.silent.takes(.delete, at: landingPoint(of: touchID, prior), now: now) { break }
                noteKey(.delete)
                let result = session.backspaceDown(now: now)
                backspaceDeadline = result.nextBackspaceDelay.map { now + $0 }
            case .backspaceUp:
                session.backspaceUp(now: now)
                session.feedback.deleteEnded()
                backspaceDeadline = nil

            case .trackpadBegan(let touchID):
                spaceBecameTrackpad(touchID, slides: false, now: now)
            case .caretSlideBegan(let touchID):
                // Only asked for with the trackpad switched on (`syncGestures`).
                spaceBecameTrackpad(touchID, slides: true, now: now)

            case .backspaceSweepBegan(let touchID):
                session.backspaceSweepBegan(now: now, isRelative: true)
                drag.deleteBegan(touchID, at: place(of: touchID), snapshot: arbiter.snapshot, palette: palette)
            case .backspaceSweepDelete(let touchID, let unit):
                if session.backspaceSweepDelete(now: now, unit: unit).events.contains(where: Self.isSweepDelete) {
                    drag.textDeleted(by: unit)
                } else {
                    arbiter.sweepReachedEnd(touchID: touchID)
                }
            case .backspaceSweepRestore(let touchID, let unit):
                if session.backspaceSweepRestore(now: now, unit: unit).events.contains(where: Self.isSweepRestore) {
                    drag.textRestored(by: unit)
                } else {
                    arbiter.sweepReachedEnd(touchID: touchID)
                }
            case .backspaceSweepEnded(let touchID):
                session.backspaceSweepEnded(now: now)
                drag.deleteEnded(touchID)

            case .glideBegan(_, let points):
                overlay?.beginTrail(points: points, reduceMotion: palette.accessibility.reduceMotion, at: now)
                // After short memory let the word list go, it is read again while the
                // finger is still travelling, not when it lifts.
                session.glideBegan()
                if let point = points.last {
                    session.feedback.glideBegan(at: point, over: arbiter.snapshot.hitKey(at: point)?.id, time: now)
                }
            case .glideMoved(_, let point):
                overlay?.extendTrail(to: point, at: now)
                home(at: point, now: now)
                if session.feedback.followsGlide {
                    session.feedback.glideMoved(to: point, over: arbiter.snapshot.hitKey(at: point)?.id, time: now)
                }
            case .glideEnded(_, let points, let fallback):
                overlay?.endTrail()
                // The layout the finger drew on: a glide never changes the layer.
                if session.glide(points: points, snapshot: arbiter.snapshot, now: now) {
                    session.feedback.glideCommitted()
                } else {
                    session.feedback.glideCancelled()
                    // No word runs that way. The key the finger lifted on is typed, as a
                    // finger that slides onto a key and lifts has always typed it.
                    if let fallback { type(fallback, now: now, prior: prior) }
                }
            case .glideCancelled:
                overlay?.endTrail()
                session.feedback.glideCancelled()
            case .trackpadMoved(let touchID, let deltaX):
                // The Lens has the finger itself, up and down as well as sideways.
                guard trackpadIsLive, !drag.movesCursor else { break }
                if homing != nil, let finger = arbiter.touches.first(where: { $0.id == touchID }) {
                    home(at: finger.currentPoint, now: now)
                }
                if let step = session.trackpadMoved(deltaX: deltaX, now: now).trackpadStep {
                    drag.cursorMoved(by: step, now: now)
                }
            case .trackpadEnded(let touchID):
                if trackpadIsLive {
                    trackpadIsLive = false
                    // Before the trackpad is let go of: what the Lens does is done with it.
                    drag.spaceEnded(touchID, lifted: liftedTouchIDs.contains(touchID), now: now)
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

    /// Space moves the cursor from here on, under the Lens where that is switched on.
    private func spaceBecameTrackpad(_ touchID: UInt64, slides: Bool, now: TimeInterval) {
        trackpadIsLive = session.settings.spacebarTrackpad
        guard trackpadIsLive else { return }
        session.trackpadBegan(now: now, slides: slides)
        if session.settings.holdSpaceLens, watchesGestures { studioGestures.canvasLatched(touchID) }
        drag.spaceBegan(touchID, at: place(of: touchID), snapshot: arbiter.snapshot, palette: palette, now: now)
    }

    private func place(of touchID: UInt64) -> CGPoint {
        arbiter.touches.first { $0.id == touchID }?.currentPoint ?? .zero
    }

    /// Where the finger behind a key came down.
    private func landingPoint(of touchID: UInt64, _ prior: [YapActiveTouch]) -> CGPoint {
        (prior.first { $0.id == touchID } ?? arbiter.touches.first { $0.id == touchID })?.beganPoint ?? .zero
    }

    /// Types what a finger committed, minus what the user has switched off.
    private func type(_ commit: YapCharacterCommit, now: TimeInterval, prior: [YapActiveTouch]) {
        let settings = session.settings
        let priorTouch = prior.first(where: { $0.id == commit.touchID })
        let isModifierSlide: Bool
        if let touch = priorTouch {
            switch touch.role {
            case .shiftChord, .layerChord:
                isModifierSlide = true
            default:
                isModifierSlide = false
            }
        } else {
            isModifierSlide = false
        }
        if !settings.slideChords, isModifierSlide {
            // Slid from Shift or `123` onto this key. With slide chords off that types
            // nothing; the modifier itself still does what a tap on it does.
            return
        }
        var text = commit.base
        if commit.isAlternate, !settings.longPressAlternates {
            // No row was shown, so the key types its own character.
            text = arbiter.snapshot.key(commit.key)?.output ?? commit.base
        }
        let landing = landingPoint(of: commit.touchID, prior)
        if session.silent.takes(.text(text), at: landing, now: now) { return }
        canvas?.noteKeystroke(at: now)
        noteKey(commit.key)
        if isStudied, !session.isTypingElsewhere, session.studio.underControl(text) { return }
        var touchDrift: YapThumbDrift?
        if !commit.isAlternate, !isModifierSlide, arbiter.snapshot.layer == .letters,
           priorTouch?.role == .character, priorTouch?.startKey == commit.key,
           let key = arbiter.snapshot.key(commit.key), key.isLetter {
            touchDrift = YapThumbDrift(touch: landing, on: key, in: arbiter.snapshot)
        }
        session.character(text, isShiftChord: commit.isShiftChord, touchDrift: touchDrift, now: now)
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
            backspaceSweep: settings.gboardGestures && policy.allowsShadowBuffer,
            backspaceSwipeSensitivity: settings.backspaceSwipeSensitivity,
            spaceHoldDelay: settings.holdSpaceLens && settings.spacebarTrackpad
                ? YapHoldSpaceLatch.holdDelay : YapTouchArbiter.trackpadDelay,
            returnNeedsTap: YapGestureResolver.guardsReturn(map: settings.customization.gestures, silent: session.silent.keyGate)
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
        guard isStudied else { return }
        craft(previous, key)
    }

    /// The Studio's part of a press: ink that comes up, a key that travels, and the small mark
    /// over a letter that only shows while it is held.
    private func craft(_ released: YapKeyID?, _ pressed: YapKeyID?) {
        if let craftLayers {
            if let pressed {
                craftLayers.pressed(pressed, shine: arbiter.snapshot.key(pressed).map {
                    session.studio.shine(for: YapKeycapCraftLayers.wearName(of: $0))
                } ?? 0)
            }
            if renderer.pressTravel > 0 {
                if let released, !pressedKeys.values.contains(released) { craftLayers.setPressTravel(0, for: released) }
                if let pressed { craftLayers.setPressTravel(renderer.pressTravel, for: pressed) }
            }
        }
        guard palette.craft.subLegends == .onHold, !isShowingReed else { return }
        // The whole deck is drawn from what is remembered of it, so this costs two keys.
        redraw()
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
        session.reed.absorb(result)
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
        syncCanvasVoice()
        craftLayers?.showVoice(phase: session.voicePhase, level: session.voiceLevel)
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
        studioDidChange()
        if documentChanged {
            cancelInteraction()
            // A new field opens on its own first layer.
            _ = arbiter.setLayer(session.field.keyboardType.initialLayer)
        }
        session.reed.fieldDidChange(isNewDocument: documentChanged)
        syncReed()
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
        if watchesGestures, let d = studioGestures.nextDeadline, earliest == nil || d < earliest! { earliest = d }
        if let d = drag.nextDeadline, earliest == nil || d < earliest! { earliest = d }
        if let d = overlay?.nextDeadline, earliest == nil || d < earliest! { earliest = d }
        if earliest == scheduledDeadline, earliest == nil || timer != nil {
            return
        }
        scheduledDeadline = earliest
        guard let earliest else {
            timer?.fireDate = .distantFuture
            return
        }
        let delay = max(0, earliest - YapKeyboardTypingSession.now())
        ensureTimer().fireDate = Date(timeIntervalSinceNow: delay)
    }

    private func timerFired() {
        scheduledDeadline = nil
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
        if watchesGestures { studioGestures.tick(now: now) }
        drag.tick(now: now)
        overlay?.expire(now: now)
        reschedule()
    }

    // MARK: Lifecycle

    /// Drops every finger, callout and repeat, typing nothing. For the keyboard going
    /// away, the field changing and the deck being hidden.
    public func cancelInteraction() {
        let now = YapKeyboardTypingSession.now()
        if watchesGestures { studioGestures.cancelAll() }
        landedOn.removeAll()
        voiceHolds.removeAll()
        homing?.lifted()
        session.feedback.deleteEnded()
        session.feedback.glideCancelled()
        apply(arbiter.cancelAll(), now: now, prior: [])
        drag.cancel()
        // Nobody will hear of them lifting: whoever was shown one lets go of it now.
        if isShowingReed { session.reed.touchesWereDropped(Array(touchIDs.values)) }
        session.silent.touchesWereDropped()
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
        studioDidChange()
        syncReed()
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
        YapArtisanKeycap.purge()
        overlay?.purge()
        drag.purge()
        YapMorphingWordView.purge()
        accessibilityCache = nil
        needsRender = true
        needsFullRender = true
        setNeedsLayout()
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        look.stop()
        cancelInteraction()
        timer?.invalidate()
        timer = nil
        scheduledDeadline = nil
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        look.start()
        refreshPalette()
        syncCanvas()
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
            if isShowingReed { return reedView?.accessibilityElements }
            if let accessibilityCache { return accessibilityCache }
            let elements = arbiter.snapshot.keys.filter(\.isDrawn).map { key -> YapKeyAccessibilityElement in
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
            return key.action.map(accessibilityLabel(for:)) ?? key.label(shifted: uppercase)
        }
    }

    private static func accessibilityLabel(for action: YapKeyAction) -> String {
        switch action {
        case .escape: return "Escape"
        case .tab: return "Tab"
        case .control: return "Control"
        case .arrowLeft: return "Left Arrow"
        case .arrowRight: return "Right Arrow"
        case .arrowUp: return "Up Arrow"
        case .arrowDown: return "Down Arrow"
        case .emoji: return "Emoji"
        case .undo: return "Undo"
        case .snippet: return "Snippets"
        case .radialPunctuation: return "Punctuation"
        case .timestamp: return "Time"
        }
    }

    /// A key activated by VoiceOver or Switch Control: one complete tap at its centre.
    fileprivate func activateKey(_ keyID: YapKeyID) -> Bool {
        guard let key = arbiter.snapshot.key(keyID), key.isEnabled else { return false }
        if let action = key.action {
            // One tap of the radial key is the mark in its middle.
            if action == .radialPunctuation {
                session.character(session.settings.customization.layout.radialKey.center, isShiftChord: false, now: YapKeyboardTypingSession.now())
            } else {
                session.studio.perform(action)
            }
            return true
        }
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

// MARK: - What the Studio's Gestures Ask of the Deck

extension YapKeyDeckSurfaceView: YapDeckGestureHost {
    func withdraw(_ touchID: UInt64, at time: TimeInterval) {
        let prior = arbiter.touches
        apply(arbiter.touchCancelled(YapTouchEvent(touchID: touchID, point: .zero, timestamp: time)), now: time, prior: prior)
        setPressed(nil, for: touchID)
    }

    func replay(_ touchID: UInt64, at point: CGPoint, began: TimeInterval, ended: (point: CGPoint, time: TimeInterval)?) {
        var prior = arbiter.touches
        apply(arbiter.touchBegan(YapTouchEvent(touchID: touchID, point: point, timestamp: began)), now: began, prior: prior)
        guard let ended else { return }
        prior = arbiter.touches
        liftedTouchIDs.insert(touchID)
        apply(
            arbiter.touchEnded(YapTouchEvent(touchID: touchID, point: ended.point, timestamp: ended.time)),
            now: ended.time, prior: prior
        )
        liftedTouchIDs.remove(touchID)
        setPressed(nil, for: touchID)
    }

    func show(_ key: YapKeyID?, pressedBy touchID: UInt64) {
        setPressed(key, for: touchID)
    }

    func show(_ wheel: YapRadialWheel?) {
        overlay?.showWheel(wheel)
    }
}
