import Combine
import SwiftUI
import UIKit
import YapCore

/// The keyboard's three layers, stacked the same way in the extension and in the sandbox:
///
///     view
///      ├── tray     YapKeyboardTrayView: the theme's tint of the system's glass, if any
///      ├── chrome   SwiftUI: accessory bar, voice-only keyboard, Catch-Up and Snippets
///      ├── deck     YapKeyDeckSurfaceView: the one UIKit touch plane for the keys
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

        deck.isHidden = !session.isDeckActive || session.drawers.open != nil
        deckActivity = session.$isDeckActive
            .combineLatest(session.drawers.$open)
            .map { isActive, drawer in isActive && drawer == nil }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] isActive in
                self?.setDeckActive(isActive)
            }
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
