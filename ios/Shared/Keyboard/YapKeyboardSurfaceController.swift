import Combine
import SwiftUI
import UIKit
import YapCore

/// The keyboard's three layers, stacked the same way in the extension and in the sandbox:
///
///     view
///      ├── tray     YapKeyboardTrayView: the theme's tint of the system's glass, if any
///      ├── chrome   SwiftUI: accessory bar, voice-only keyboard, Catch-Up and Snippets
///      ├── deck     YapKeyDeckSurfaceView: the one UIKit touch plane for the keys, and for
///      │            Reed's strip (`YapReedStripView`) when that is up in their place
///      └── overlay  YapCalloutOverlayView: callouts and alternates, never touched
///
/// All of them fill the view. The deck only claims touches under the accessory bar and is
/// hidden on the voice-only keyboard; on Native Keyboard it is up the whole time, while
/// dictating included, but for the time an emoji, kaomoji, clipboard or sticker drawer is
/// open: that is drawn by the chrome, where the keys were. The overlay is on top of both, so a callout over the top row
/// overlaps the bar instead of being clipped by it.
@MainActor
public final class YapKeyboardSurfaceController: UIViewController {
    public let session: YapKeyboardTypingSession
    public let deck: YapKeyDeckSurfaceView
    public let overlay: YapCalloutOverlayView

    private let tray = YapKeyboardTrayView()
    private let hosting: UIHostingController<AnyView>
    private var deckActivity: AnyCancellable?
    private var burstActivity: AnyCancellable?
    private var burst: YapBurstOverlayView?
    /// A finger held on the bar's emoji key: the favourites roll out over the bar.
    private(set) var ribbon: YapEmojiRibbonHold?
    private var ribbonLock: AnyCancellable?
    /// A pull on the bar: down to Reed or away, and back up.
    private lazy var pull = UIPanGestureRecognizer(target: self, action: #selector(barPulled))
    private var pullOrigin = CGPoint.zero
    private var pullID: UInt64 = 1 << 62

    /// - Parameters:
    ///   - chrome: the SwiftUI part of the keyboard, normally a `YapKeyboardView`.
    ///   - isOverSystemBackdrop: the keys sit on the system's keyboard glass, or on its
    ///     color. False gives solid keys, for a screen with neither behind them.
    public init(session: YapKeyboardTypingSession, chrome: AnyView, isOverSystemBackdrop: Bool) {
        self.session = session
        deck = YapKeyDeckSurfaceView(session: session)
        overlay = YapCalloutOverlayView(palette: deck.palette)
        hosting = UIHostingController(rootView: chrome)
        super.init(nibName: nil, bundle: nil)
        deck.isOverSystemBackdrop = isOverSystemBackdrop
        deck.overlay = overlay
        deck.onPaletteChange = { [weak self] palette in self?.paintTray(palette) }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Replaces the SwiftUI part. Its state carries over as long as it is the same view.
    public func setChrome(_ chrome: AnyView) {
        hosting.rootView = chrome
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        paintTray(deck.palette)
        view.clipsToBounds = false

        hosting.view.backgroundColor = .clear
        hosting.view.clipsToBounds = false
        // The chrome is laid out for exactly the height the keyboard asks for, so it must
        // not also be inset by safe areas or pushed about by keyboard avoidance.
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        addChild(hosting)
        view.addSubview(tray)
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)

        view.addSubview(deck)
        view.addSubview(overlay)
        for layer in layers {
            fit(layer, to: view.bounds)
            layer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }

        deck.isHidden = !session.isDeckActive || session.drawers.open != nil || session.silent.panel != nil
        // On the bar's own layer, under the keys: a pull is a finger the bar's buttons let go of.
        pull.delegate = self
        pull.maximumNumberOfTouches = 1
        hosting.view.addGestureRecognizer(pull)
        ribbon = YapEmojiRibbonHold(session: session, bar: hosting.view, surface: view) { [deck] in deck.palette }
        // What is on it may be the user's own: it goes with Privacy Lock.
        ribbonLock = session.drawers.$isPrivacyLocked.filter { $0 }.sink { [weak self] _ in self?.ribbon?.cancel() }
        session.reed.onPreview = { [weak self] target, progress, from in self?.preview(target, progress, from: from) }
        session.reed.onPreviewEnded = { [weak self] in self?.endPreview() }
        burstActivity = session.silent.$mode.map { $0 == .burst }.removeDuplicates().dropFirst()
            .sink { [weak self] isBursting in self?.setBursting(isBursting) }
        deckActivity = session.$isDeckActive
            .combineLatest(session.drawers.$open, session.silent.$panel)
            .map { isActive, drawer, panel in isActive && drawer == nil && panel == nil }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] isActive in
                self?.setDeckActive(isActive)
            }
    }

    /// Blind Burst has the keys, or gives them back.
    private func setBursting(_ isBursting: Bool) {
        burst?.removeFromSuperview()
        burst = nil
        guard isBursting else { return }
        let made = YapBurstOverlayView()
        fit(made, to: view.bounds)
        made.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(made)
        burst = made
    }

    /// The layers, bottom to top.
    private var layers: [UIView] {
        [tray, hosting.view, deck, overlay]
    }

    /// Every layer is exactly this view's bounds after every layout pass.
    ///
    /// The autoresizing masks already keep them there while the view is resized. This
    /// does not rely on that: a keyboard is laid out more than once before its host has
    /// given it its width, and a layer left at a stale size shows as a keyboard with no
    /// keys. Sizes and centers, not constraints: nothing here can then be at odds with the
    /// height the keyboard asks its host for.
    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        for layer in layers {
            fit(layer, to: bounds)
        }
    }

    /// Gives `layer` the size of `bounds` and puts it in the middle of them.
    ///
    /// Through its own `bounds` and `center`, never its `frame`. A frame is the box around
    /// a view after its transform, and UIKit leaves it undefined under any transform but
    /// the identity: setting one on a layer that is scaled gives the layer a size that is
    /// not the one asked for, and the keys are then laid out for a width the keyboard
    /// does not have. The size and the center mean the same under every transform.
    private func fit(_ layer: UIView, to bounds: CGRect) {
        if layer.bounds.size != bounds.size {
            layer.bounds.size = bounds.size
        }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        if layer.center != center {
            layer.center = center
        }
    }

    /// The theme's tray, behind the bar, the voice keyboard and the keys alike, in the
    /// extension and in the sandbox. The glass themes have none, and the system's own
    /// keyboard material shows through untouched.
    private func paintTray(_ palette: YapKeyboardSurfacePalette) {
        tray.treatment = palette.tray
    }

    // MARK: Pulling the bar

    @objc private func barPulled(_ pull: UIPanGestureRecognizer) {
        let point = pull.location(in: view), moved = pull.translation(in: view)
        let now = YapKeyboardTypingSession.now()
        let reed = session.reed
        switch pull.state {
        case .began:
            pullID += 1
            pullOrigin = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
            deck.cancelInteraction()
            reed.touch(pullID, .began, at: pullOrigin, time: now)
            reed.touch(pullID, .moved, at: point, time: now)
        case .changed:
            reed.touch(pullID, .moved, at: point, time: now)
        case .ended:
            // One that came back to where it began asked for nothing, and is no tap either.
            let isPull = abs(point.y - pullOrigin.y) > YapReedGestureArbiter.slop
            reed.touch(pullID, isPull ? .ended : .cancelled, at: point, time: now)
        default:
            reed.touch(pullID, .cancelled, at: point, time: now)
        }
    }

    /// The keyboard follows the finger inside the height it has. That changes once, when the
    /// finger lifts: a host asked for a new height on every frame would lay itself out as often.
    private func preview(_ target: YapReedPosture, _ progress: CGFloat, from: YapReedPosture) {
        let height = view.bounds.height
        let sink: CGFloat
        switch (from, target) {
        case (.full, .reed):
            let strip = YapReedLayoutEngine.preferredHeight(isLandscape: traitCollection.verticalSizeClass == .compact)
            sink = max(height - strip, 0) * 0.5 * progress
            deck.fold(by: sink)
            view.alpha = 1
        case (_, .dismissed):
            sink = height * 0.22 * progress
            deck.fold(by: from == .full ? sink : 0)
            if from != .full { deck.transform = CGAffineTransform(translationX: 0, y: sink) }
            view.alpha = 1 - 0.35 * progress
        case (.reed, .full):
            sink = -8 * progress
            deck.transform = CGAffineTransform(translationX: 0, y: sink)
        default:
            sink = 0
        }
        hosting.view.transform = CGAffineTransform(translationX: 0, y: sink)
    }

    private func endPreview() {
        let settle = { [self] in
            hosting.view.transform = .identity
            deck.transform = .identity
            deck.fold(by: 0)
            view.alpha = 1
        }
        guard !UIAccessibility.isReduceMotionEnabled, view.window != nil else { return settle() }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction], animations: settle)
    }

    private func setDeckActive(_ isActive: Bool) {
        if isActive {
            deck.isHidden = false
            deck.activate()
        } else {
            deck.cancelInteraction()
            deck.isHidden = true
        }
    }

    /// The keyboard is leaving, or the host is about to change its size: no finger, callout
    /// or repeat survives it.
    public func cancelInteraction() {
        ribbon?.cancel()
        deck.cancelInteraction()
    }

    public override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        deck.purgeCaches()
        // With its pictures gone an open drawer would show empty places.
        session.drawers.releaseMemory()
        session.stickerThumbnails.purge()
    }
}

extension YapKeyboardSurfaceController: UIGestureRecognizerDelegate {
    /// Only up and down, from the bar over the letters, and never from the microphone: a finger
    /// that holds that to talk may wander.
    public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === pull else { return true }
        let reed = session.reed
        guard reed.onTransition != nil, session.isDeckActive, session.drawers.open == nil, session.silent.panel == nil,
              !session.isJotting, !session.voicePhase.isCapturing
        else { return false }
        let point = pull.location(in: view), moved = pull.translation(in: view), speed = pull.velocity(in: view)
        let start = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
        let bar = reed.isShown ? reed.barHeight : deck.snapshot.accessoryBarFrame.height
        guard start.y < bar, !session.barMicFrame.contains(start) else { return false }
        return Self.isPull(moved: moved, speed: speed)
    }

    /// Whether a finger on the bar pulls it up or down. One that goes along the bar is not this
    /// recognizer's: it goes from words to sentences, or scrolls what is there.
    static func isPull(moved: CGPoint, speed: CGPoint) -> Bool {
        guard abs(moved.x) <= 1.2 * abs(moved.y) else { return false }
        return abs(speed.y) > 1.2 * abs(speed.x)
    }
}

/// What a theme lays between the system's keyboard glass and the keys.
///
/// One gradient layer, whose stops are worked out when the keyboard changes size or theme
/// and never while typing. Its own alpha is the fade: no mask, so nothing is drawn
/// offscreen, and nothing of it is left at the bottom edge for the system's strip with
/// Globe and the microphone to end against, unless "Blend with Bottom Dock" is off.
@MainActor
public final class YapKeyboardTrayView: UIView {
    public override class var layerClass: AnyClass { CAGradientLayer.self }

    public var treatment = YapKeyboardTrayTreatment.none {
        didSet {
            guard treatment != oldValue else { return }
            paint()
        }
    }

    private var paintedHeight: CGFloat = 0

    public init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isOpaque = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.height != paintedHeight else { return }
        paint()
    }

    private func paint() {
        guard let gradient = layer as? CAGradientLayer else { return }
        paintedHeight = bounds.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let color = treatment.color else {
            gradient.colors = nil
            return
        }
        let stops = treatment.stops(height: Double(bounds.height))
        gradient.locations = stops.map { NSNumber(value: $0.location) }
        gradient.colors = stops.map { UIColor(color.opacity(color.alpha * $0.strength)).cgColor }
    }
}

/// Puts the whole keyboard into a SwiftUI screen, for the in-app sandbox. It is drawn as it
/// is in the extension, over the system's glass: the screen paints that glass's color
/// (`YapKeyboardThemeVariant.systemBackdrop`) behind it and on down to the bottom edge.
public struct YapKeyboardSurfaceRepresentable<Chrome: View>: UIViewControllerRepresentable {
    private let session: YapKeyboardTypingSession
    private let chrome: Chrome

    public init(session: YapKeyboardTypingSession, @ViewBuilder chrome: () -> Chrome) {
        self.session = session
        self.chrome = chrome()
    }

    public func makeUIViewController(context: Context) -> YapKeyboardSurfaceController {
        YapKeyboardSurfaceController(session: session, chrome: AnyView(chrome), isOverSystemBackdrop: true)
    }

    public func updateUIViewController(_ controller: YapKeyboardSurfaceController, context: Context) {
        controller.setChrome(AnyView(chrome))
    }
}
