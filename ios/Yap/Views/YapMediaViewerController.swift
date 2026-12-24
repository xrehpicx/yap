import Combine
import SwiftUI
import UIKit
import YapCore

// The viewer: a photo or a clip on the whole screen, out of its thumbnail and back into the one of
// whatever is shown by then.
//
// UIKit has the page, because three things are only to be had there: which part of the picture the
// thumbnail is, which thumbnail to go back into, and whether a drag may begin to close it. What is
// over the picture is SwiftUI, in two views no larger than what they show: between them there is
// nothing in the way of a finger.

// MARK: - Opening

struct YapMediaViewerRequest: Identifiable, Equatable {
    /// The moment it opens on.
    let id: UUID
    var scope: YapMomentScope
    /// The set of thumbnails it grows out of (`yapMediaZoomSource`).
    var sourceGroup: String
}

extension View {
    /// Opens the viewer over everything while there is a request.
    func yapMediaViewer(_ request: Binding<YapMediaViewerRequest?>, model: YapAppModel) -> some View {
        background { YapMediaViewerAnchor(request: request, app: model).frame(width: 0, height: 0).accessibilityHidden(true) }
    }

    /// Marks a thumbnail as the one the viewer grows out of and goes back into. It is out of the way
    /// while its picture is the one on the screen. On the picture inside a button and not on the button,
    /// whose label would be handed down to it: VoiceOver would find it twice.
    func yapMediaZoomSource(_ id: UUID, group: String, cornerRadius: CGFloat = 0) -> some View {
        modifier(YapMediaZoomSourceModifier(id: id, group: group, cornerRadius: cornerRadius))
    }
}

extension Binding where Value == YapVisualMoment? {
    /// For a page that keeps the moment it has open.
    func viewerRequest(_ group: String, scope: @escaping (YapVisualMoment) -> YapMomentScope) -> Binding<YapMediaViewerRequest?> {
        Binding<YapMediaViewerRequest?>(
            get: { wrappedValue.map { YapMediaViewerRequest(id: $0.id, scope: scope($0), sourceGroup: group) } },
            set: { if $0 == nil { wrappedValue = nil } }
        )
    }
}

/// The thumbnails that are on the screen, by the page they are on.
@MainActor
final class YapMediaZoomSources: ObservableObject {
    static let shared = YapMediaZoomSources()

    /// The moment the viewer shows. Its thumbnail is hidden, and is scrolled to by the page it is on.
    @Published var current: UUID?
    private var views: [String: NSHashTable<YapMediaZoomSourceView>] = [:]

    private static func key(_ group: String, _ id: UUID) -> String { "\(group)|\(id)" }

    fileprivate func add(_ view: YapMediaZoomSourceView, group: String, id: UUID) {
        let key = Self.key(group, id)
        let table = views[key] ?? .weakObjects()
        table.add(view)
        views[key] = table
    }

    fileprivate func remove(_ view: YapMediaZoomSourceView, group: String, id: UUID) {
        let key = Self.key(group, id)
        views[key]?.remove(view)
        if views[key]?.allObjects.isEmpty == true { views[key] = nil }
    }

    /// The thumbnail to grow out of, or to go back into, with its picture in it: the one that was
    /// tapped, or another of the same moment that is on the screen.
    func view(group: String, id: UUID) -> UIView? {
        let own = views[Self.key(group, id)]?.allObjects ?? []
        let others = views.filter { $0.key.hasSuffix("|\(id)") }.values.flatMap(\.allObjects)
        let found = own.first(where: \.isOnScreen) ?? others.first(where: \.isOnScreen)
        // The one it grew out of before keeps none.
        letGo(but: found)
        found?.fill()
        return found
    }

    /// Scrolls the page under the viewer until the thumbnail of `id` can be seen, up or down only.
    /// Returns whether there is a thumbnail to go by: one far off the screen has not been made.
    func reveal(_ id: UUID) -> Bool {
        let found = views.filter { $0.key.hasSuffix("|\(id)") && !$0.key.hasPrefix("deck|") }.values.flatMap(\.allObjects)
        guard !found.isEmpty else { return false }
        for view in found {
            var above = view.superview
            while let next = above {
                if let scroll = next as? UIScrollView { scroll.yapReveal(view) }
                above = next.superview
            }
        }
        return true
    }

    /// No picture stays in any of them.
    func letGo(but kept: UIView? = nil) {
        for view in views.values.flatMap(\.allObjects) where view !== kept && view.image != nil { view.image = nil }
    }

    func clear() {
        current = nil
        letGo()
    }
}

private extension UIScrollView {
    /// By no more than it takes, along the way it scrolls, and clear of the bars over it.
    func yapReveal(_ view: UIView) {
        layoutIfNeeded()
        let frame = convert(view.bounds, from: view), room = bounds.inset(by: adjustedContentInset)
        var offset = contentOffset
        if contentSize.width > bounds.width + 1 {
            if frame.minX < room.minX { offset.x -= room.minX - frame.minX + 8 }
            if frame.maxX > room.maxX { offset.x += frame.maxX - room.maxX + 8 }
            offset.x = min(max(offset.x, -adjustedContentInset.left), contentSize.width + adjustedContentInset.right - bounds.width)
        }
        if contentSize.height + adjustedContentInset.top + adjustedContentInset.bottom > bounds.height + 1 {
            if frame.minY < room.minY { offset.y -= room.minY - frame.minY + 8 }
            if frame.maxY > room.maxY { offset.y += frame.maxY - room.maxY + 8 }
            offset.y = min(max(offset.y, -adjustedContentInset.top), contentSize.height + adjustedContentInset.bottom - bounds.height)
        }
        if offset != contentOffset { contentOffset = offset }
    }
}

private struct YapMediaZoomSourceModifier: ViewModifier {
    let id: UUID
    let group: String
    let cornerRadius: CGFloat
    @ObservedObject private var sources = YapMediaZoomSources.shared

    func body(content: Content) -> some View {
        content
            .opacity(sources.current == id ? 0 : 1)
            .background {
                YapMediaZoomSourceAnchor(id: id, group: group, cornerRadius: cornerRadius)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct YapMediaZoomSourceAnchor: UIViewRepresentable {
    let id: UUID
    let group: String
    let cornerRadius: CGFloat

    func makeUIView(context: Context) -> YapMediaZoomSourceView { YapMediaZoomSourceView(frame: .zero) }

    func updateUIView(_ view: YapMediaZoomSourceView, context: Context) {
        view.stand(for: id, group: group, cornerRadius: cornerRadius)
    }

    /// As large as the thumbnail it is behind, whatever picture it has.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: YapMediaZoomSourceView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    static func dismantleUIView(_ view: YapMediaZoomSourceView, coordinator: ()) { view.leave() }
}

/// Behind a thumbnail, as large, and with the same picture for as long as the viewer grows out of it.
/// Empty otherwise.
final class YapMediaZoomSourceView: UIImageView {
    private var id: UUID?
    private var group = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        layer.cornerCurve = .continuous
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    fileprivate func stand(for id: UUID, group: String, cornerRadius: CGFloat) {
        layer.cornerRadius = cornerRadius
        guard self.id != id || self.group != group else { return }
        leave()
        self.id = id
        self.group = group
        YapMediaZoomSources.shared.add(self, group: group, id: id)
    }

    fileprivate func leave() {
        image = nil
        guard let id else { return }
        YapMediaZoomSources.shared.remove(self, group: group, id: id)
        self.id = nil
    }

    /// None of its own: a picture's would make it larger than its thumbnail.
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric) }

    /// In a window, and at least partly inside it.
    fileprivate var isOnScreen: Bool {
        guard let window, bounds.width > 1, bounds.height > 1 else { return false }
        return convert(bounds, to: window).intersects(window.bounds)
    }

    /// Nothing of a moment behind a lock, nor under Privacy Lock as it is saved now.
    fileprivate func fill() {
        let visual = YapVisualCaptureService.shared
        guard !visual.isPrivacyLocked, !visual.isLockedNow(), let moment = visual.moment(id), !moment.isLocked else {
            image = nil
            return
        }
        image = YapVisualImageLoader.shared.anyMemoryImage(
            filename: moment.imageFilename, look: moment.drawnLook(YapLookSwitches.shared.rules)
        )
    }
}

/// Presents the viewer from wherever it is put, a sheet or the camera included.
struct YapMediaViewerAnchor: UIViewControllerRepresentable {
    @Binding var request: YapMediaViewerRequest?
    let app: YapAppModel

    func makeUIViewController(context: Context) -> YapMediaViewerPresenter { YapMediaViewerPresenter() }

    func updateUIViewController(_ controller: YapMediaViewerPresenter, context: Context) {
        controller.app = app
        controller.onClosed = { if request != nil { request = nil } }
        controller.want(request)
    }

    static func dismantleUIViewController(_ controller: YapMediaViewerPresenter, coordinator: ()) {
        controller.want(nil)
    }
}

final class YapMediaViewerPresenter: UIViewController {
    var app: YapAppModel?
    var onClosed: () -> Void = {}
    private var wanted: YapMediaViewerRequest?
    private weak var viewer: YapMediaViewerController?

    override func loadView() {
        view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentWanted()
    }

    func want(_ request: YapMediaViewerRequest?) {
        guard wanted != request else { return }
        wanted = request
        guard let viewer, !viewer.isBeingDismissed else {
            // Not in the middle of the update that asked for it.
            DispatchQueue.main.async { [weak self] in self?.presentWanted() }
            return
        }
        guard let request else {
            viewer.close()
            return
        }
        // Another one, while one is up: a link, most likely.
        guard request != viewer.request else { return }
        viewer.presentingViewController?.dismiss(animated: false) { [weak self] in self?.presentWanted() }
    }

    private func presentWanted() {
        guard let wanted, viewer == nil, let app, viewIfLoaded?.window != nil else { return }
        // Another sheet is up, or on its way out: UIKit would present nothing, and say so to nobody.
        guard !isCovered else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                if self?.wanted == wanted { self?.presentWanted() }
            }
            return
        }
        let viewer = YapMediaViewerController(request: wanted, app: app)
        guard viewer.model.isPrivacyLocked || viewer.model.moment != nil else {
            // Deleted since.
            viewer.model.closed()
            self.wanted = nil
            onClosed()
            return
        }
        viewer.onClosed = { [weak self, id = wanted] in
            guard let self, self.wanted == id else { return }
            self.wanted = nil
            self.onClosed()
        }
        self.viewer = viewer
        present(viewer, animated: true)
    }

    /// Something is presented over the page this is on.
    private var isCovered: Bool {
        var page: UIViewController = self
        while let parent = page.parent { page = parent }
        return page.presentedViewController != nil
    }
}

// MARK: - Viewer

@MainActor
final class YapMediaViewerController: UIViewController, YapMediaViewerHost, UIGestureRecognizerDelegate,
    UISheetPresentationControllerDelegate {
    let request: YapMediaViewerRequest
    let model: YapMediaViewerModel
    var onClosed: () -> Void = {}

    private let app: YapAppModel
    private let sharer = YapMomentSharer()
    private let backdrop = UIView()
    private var pager: YapMediaPager?
    private var top: UIHostingController<AnyView>?
    private var bottom: UIHostingController<AnyView>?
    private var center: UIHostingController<AnyView>?
    private var lockView: UIHostingController<YapViewerLockView>?
    private var editor: UIViewController?
    private var inspector: UIViewController?
    private var switcherCover: UIView?
    private let bubble = YapScrubBubble()
    private let inspectorPan = UIPanGestureRecognizer()
    private let dismissPan = UIPanGestureRecognizer()
    private var subscriptions = Set<AnyCancellable>()

    init(request: YapMediaViewerRequest, app: YapAppModel) {
        self.request = request
        self.app = app
        model = YapMediaViewerModel(app: app, id: request.id, scope: request.scope)
        super.init(nibName: nil, bundle: nil)
        model.host = self
        overrideUserInterfaceStyle = .dark
        modalPresentationCapturesStatusBarAppearance = true
        if #available(iOS 18.0, *) {
            modalPresentationStyle = .fullScreen
            preferredTransition = zoomTransition()
        } else {
            modalPresentationStyle = .overFullScreen
            modalTransitionStyle = .crossDissolve
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    @available(iOS 18.0, *)
    private func zoomTransition() -> UIViewController.Transition {
        let options = UIViewController.Transition.ZoomOptions()
        options.dimmingColor = .black
        // The picture grows out of its own crop, and not the black page out of it.
        options.alignmentRectProvider = { context in
            (context.zoomedViewController as? YapMediaViewerController)?.alignmentRect(for: context.sourceView)
        }
        options.interactiveDismissShouldBegin = { [weak self] context in
            guard let self else { return context.willBegin }
            return context.willBegin && self.gestures.dismissMayBegin(dx: context.velocity.dx, dy: context.velocity.dy)
        }
        // Asked whenever it is needed: the thumbnail of what is shown by then.
        return .zoom(options: options) { context in
            guard let viewer = context.zoomedViewController as? YapMediaViewerController else { return nil }
            return YapMediaZoomSources.shared.view(group: viewer.request.sourceGroup, id: viewer.model.currentID)
        }
    }

    private func alignmentRect(for source: UIView) -> CGRect? {
        view.layoutIfNeeded()
        guard source.bounds.height > 0, let frame = pager?.pictureFrame(in: view) else { return nil }
        let rect = YapMediaFit.alignmentRect(imageFrame: frame, sourceAspect: source.bounds.width / source.bounds.height)
        return rect.isEmpty ? nil : rect
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "visual_detail_view"
        view.backgroundColor = .clear
        backdrop.backgroundColor = .black
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdrop)
        inspectorPan.addTarget(self, action: #selector(inspectorPanned(_:)))
        inspectorPan.delegate = self
        view.addGestureRecognizer(inspectorPan)
        if #unavailable(iOS 18.0) {
            dismissPan.addTarget(self, action: #selector(dismissPanned(_:)))
            dismissPan.delegate = self
            view.addGestureRecognizer(dismissPan)
        }
        if model.isPrivacyLocked { showLock() } else { build() }

        model.$isChromeVisible.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settleChrome(animated: true) }
            .store(in: &subscriptions)
        // The app switcher keeps a picture of the screen. Not of what a lock is on.
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in self?.coverForSwitcher() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.switcherCover?.removeFromSuperview()
                self?.switcherCover = nil
            }
            .store(in: &subscriptions)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.visual.refreshPrivacyLock()
        if #available(iOS 18.0, *), isBeingPresented { YapMediaZoomSources.shared.current = model.currentID }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isBeingPresented { model.begin() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        subscriptions.removeAll()
        sharer.dismiss()
        model.closed()
        pager?.letGo()
        YapMediaZoomSources.shared.clear()
        onClosed()
    }

    override var prefersStatusBarHidden: Bool { !model.isChromeVisible }
    override var prefersHomeIndicatorAutoHidden: Bool { !model.isChromeVisible }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    // MARK: Building

    private func build() {
        let pager = YapMediaPager(model: model)
        self.pager = pager
        addChild(pager)
        pager.view.frame = view.bounds
        pager.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(pager.view, aboveSubview: backdrop)
        pager.didMove(toParent: self)
        pager.onTurned = { [weak self] in self?.model.turned(to: $0) }
        pager.show(model.currentID)

        let top = chrome(YapViewerTopBar(model: model, onClose: { [weak self] in self?.close() }))
        let bottom = chrome(YapViewerBottomBar(model: model, clip: model.clip) { [weak self] in self?.showBubble($0) })
        let center = chrome(YapViewerCenterButton(model: model, clip: model.clip))
        self.top = top
        self.bottom = bottom
        self.center = center
        NSLayoutConstraint.activate([
            top.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            top.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            top.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            bottom.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            bottom.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            bottom.view.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
            center.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            center.view.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        bubble.isHidden = true
        view.addSubview(bubble)
        settleChrome(animated: false)
    }

    /// No larger than what it shows, so that everything beside it is the picture's.
    private func chrome<Content: View>(_ content: Content) -> UIHostingController<AnyView> {
        let host = UIHostingController(rootView: AnyView(
            content.environmentObject(app).environment(\.colorScheme, .dark).tint(.white)
        ))
        host.sizingOptions = [.intrinsicContentSize]
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)
        return host
    }

    private func remove(_ child: UIViewController?) {
        child?.willMove(toParent: nil)
        child?.view.removeFromSuperview()
        child?.removeFromParent()
    }

    private func settleChrome(animated: Bool) {
        let isShown = model.isChromeVisible
        let hasEditor = editor != nil
        let isUnderSheet = inspector != nil
        let change = {
            self.set(self.top, isShown: isShown && !hasEditor, away: -8)
            // The sheet has the foot of the page.
            self.set(self.bottom, isShown: isShown && !hasEditor && !isUnderSheet, away: 8)
            self.set(self.center, isShown: !hasEditor && !isUnderSheet, away: 0)
            self.setNeedsStatusBarAppearanceUpdate()
            self.setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        guard animated else { return change() }
        UIView.animate(springDuration: 0.3, bounce: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { change() }
    }

    private func set(_ host: UIViewController?, isShown: Bool, away: CGFloat) {
        host?.view.alpha = isShown ? 1 : 0
        host?.view.transform = isShown ? .identity : CGAffineTransform(translationX: 0, y: away)
        host?.view.isUserInteractionEnabled = isShown
        host?.view.accessibilityElementsHidden = !isShown
    }

    /// The phrase under the finger, over it.
    private func showBubble(_ scrub: YapClipScrub?) {
        guard let scrub, let text = model.phrase(at: scrub.seconds) else {
            bubble.isHidden = true
            return
        }
        bubble.isHidden = false
        bubble.show(text, over: scrub.point, in: view)
    }

    // MARK: Host

    func show(page id: UUID, isFading: Bool) { pager?.show(id, isFading: isFading) }

    func pagesChanged() { pager?.refresh() }

    func close() {
        guard !isBeingDismissed else { return }
        // Whatever is over it goes with it.
        presentingViewController?.dismiss(animated: true)
    }

    func share(_ moments: [YapVisualMoment], original: Bool) {
        sharer.share(moments, original: original) { [weak self] in self?.inspector ?? self }
    }

    func showCard(of moment: YapVisualMoment, as kind: YapPhotoCardKind) {
        guard !model.isPrivacyLocked, !model.visual.isLockedNow() else { return }
        let sheet = UIHostingController(rootView: YapPostcardComposer(moment: moment, kind: kind).environmentObject(model.app))
        (inspector ?? self).present(sheet, animated: true)
    }

    func showLiftedStickers(_ lifted: YapLiftedSticker) {
        guard !model.isPrivacyLocked, !model.visual.isLockedNow() else { return }
        let sheet = UIHostingController(rootView: YapLiftedStickerSheet(lifted: lifted).environmentObject(model.app))
        (inspector ?? self).present(sheet, animated: true)
    }

    /// The lock is on, or off again while the viewer is still up. In this order, and all of it now:
    /// what is over the page, what is being played, the pages and their pictures, and only then
    /// anything new.
    func privacyLockChanged(isLocked: Bool) {
        guard isViewLoaded else { return }
        guard isLocked else {
            hideLock()
            if pager == nil { build() }
            return
        }
        sharer.dismiss()
        // One that is on its way already must not take the viewer with it.
        if let over = presentedViewController, !over.isBeingDismissed { dismiss(animated: false) }
        inspector = nil
        model.letGoForPrivacyLock()
        pager?.letGo()
        YapMediaZoomSources.shared.letGo()
        for child in [pager, top, bottom, center, editor] { remove(child) }
        pager = nil
        top = nil
        bottom = nil
        center = nil
        editor = nil
        bubble.isHidden = true
        bubble.show("", over: .zero, in: view)
        showLock()
        setNeedsStatusBarAppearanceUpdate()
    }

    private func showLock() {
        guard lockView == nil else { return }
        let lock = UIHostingController(rootView: YapViewerLockView { [weak self] in self?.close() })
        lock.view.backgroundColor = .black
        lock.view.frame = view.bounds
        lock.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(lock)
        view.addSubview(lock.view)
        lock.didMove(toParent: self)
        lockView = lock
    }

    private func hideLock() {
        remove(lockView)
        lockView = nil
    }

    func redactingChanged() {
        guard let picture = model.redacting, let moment = model.moment, !model.isPrivacyLocked else {
            remove(editor)
            editor = nil
            settleChrome(animated: true)
            return
        }
        guard editor == nil else { return }
        let view = YapRedactionEditor(image: picture, recipe: moment.redaction, onCancel: { [model] in model.endRedacting() }) { [model] recipe in
            await model.saveBlocks(recipe)
        }
        let host = UIHostingController(rootView: view.environment(\.colorScheme, .dark).tint(.white))
        host.view.backgroundColor = .black
        host.view.frame = self.view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(host)
        self.view.addSubview(host.view)
        host.didMove(toParent: self)
        editor = host
        settleChrome(animated: true)
    }

    private func coverForSwitcher() {
        guard switcherCover == nil, !model.isPrivacyLocked, let moment = model.moment,
              moment.isLocked || (model.redacting != nil && moment.isRedacted) else { return }
        let cover = UIHostingController(rootView: VibePaletteGradient(palette: moment.displayPalette).ignoresSafeArea())
        // Over the sheet as well.
        guard let space = view.window else { return }
        cover.view.frame = space.bounds
        space.addSubview(cover.view)
        switcherCover = cover.view
    }

    // MARK: What Is Known About It

    func setInspector(open: Bool, isAtWords: Bool) {
        guard open else {
            guard let inspector else { return }
            inspector.presentingViewController?.dismiss(animated: true)
            inspectorGone(alongside: inspector.transitionCoordinator)
            return
        }
        guard inspector == nil, presentedViewController == nil, !model.isPrivacyLocked, editor == nil else { return }
        let content = YapMomentInspector(model: model, clip: model.clip, isAtWords: isAtWords)
            .environmentObject(app).environment(\.colorScheme, .dark).tint(.white).toggleStyle(YapSwitchStyle())
        let sheet = UIHostingController(rootView: content)
        sheet.overrideUserInterfaceStyle = .dark
        sheet.modalPresentationStyle = .pageSheet
        // iOS 26 draws the sheet of glass by itself.
        if #available(iOS 26.0, *) { sheet.view.backgroundColor = .clear }
        let half = UISheetPresentationController.Detent.Identifier("half")
        if let controller = sheet.sheetPresentationController {
            controller.detents = traitCollection.verticalSizeClass == .compact ? [.large()] : [
                .custom(identifier: half) { $0.maximumDetentValue * 0.5 }, .large()
            ]
            // The glass of the sheet is the sheet's own, and goes by this and not by what is on it.
            controller.traitOverrides.userInterfaceStyle = .dark
            controller.prefersGrabberVisible = true
            controller.largestUndimmedDetentIdentifier = half
            controller.prefersScrollingExpandsWhenScrolledToEdge = true
            controller.delegate = self
        }
        inspector = sheet
        model.isInspectorOpen = true
        if !model.isChromeVisible { model.isChromeVisible = true }
        present(sheet, animated: true)
        move(with: sheet.transitionCoordinator)
    }

    /// The picture moves into what the sheet leaves of the page, and back. It is never under it at half.
    private func move(with coordinator: UIViewControllerTransitionCoordinator?) {
        let insets: UIEdgeInsets
        if inspector != nil, traitCollection.verticalSizeClass != .compact {
            insets = UIEdgeInsets(top: view.safeAreaInsets.top + 56, left: 0, bottom: view.bounds.height * 0.5 + 12, right: 0)
        } else {
            insets = .zero
        }
        let change = {
            self.pager?.setFitInsets(insets)
            self.settleChrome(animated: false)
        }
        guard let coordinator, coordinator.animate(alongsideTransition: { _ in change() }) else {
            UIView.animate(springDuration: 0.4, bounce: 0) { change() }
            return
        }
    }

    private func inspectorGone(alongside coordinator: UIViewControllerTransitionCoordinator?) {
        guard inspector != nil else { return }
        inspector = nil
        model.isInspectorOpen = false
        move(with: coordinator)
    }

    func presentationControllerDidDismiss(_ controller: UIPresentationController) {
        inspectorGone(alongside: nil)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard inspector != nil else { return }
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.move(with: nil) }
    }

    // MARK: Fingers

    private var gestures: YapViewerGestures {
        var gestures = YapViewerGestures()
        gestures.isZoomed = pager?.current?.canvas.isZoomed == true
        gestures.isZooming = pager?.current?.canvas.isZooming == true
        gestures.isScrubbing = model.clip.isScrubbing
        gestures.hasSelection = !model.selection.isEmpty
        gestures.isRedacting = model.redacting != nil
        gestures.isInspectorOpen = inspector != nil
        return gestures
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer, !model.isPrivacyLocked else { return recognizer !== inspectorPan }
        let velocity = pan.velocity(in: view)
        if pan === inspectorPan {
            return gestures.inspectorMayOpen(dx: velocity.x, dy: velocity.y)
                || gestures.inspectorMayClose(dx: velocity.x, dy: velocity.y)
        }
        return gestures.dismissMayBegin(dx: velocity.x, dy: velocity.y) && velocity.y > 0
    }

    /// Not a finger on the buttons.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let touched = touch.view else { return true }
        return ![top, bottom].contains { $0.map { touched.isDescendant(of: $0.view) } ?? false }
    }

    @objc private func inspectorPanned(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .began else { return }
        if inspector == nil {
            model.openInspector(atWords: model.transcript != nil)
        } else {
            setInspector(open: false, isAtWords: false)
        }
    }

    /// Before iOS 18, which has this itself: the page follows the finger, a little smaller, and the
    /// page under it comes through.
    @objc private func dismissPanned(_ pan: UIPanGestureRecognizer) {
        guard let page = pager?.view else { return }
        let moved = pan.translation(in: view), speed = pan.velocity(in: view).y
        switch pan.state {
        case .began, .changed:
            let part = min(1, max(0, moved.y / 400))
            page.transform = CGAffineTransform(translationX: moved.x, y: moved.y).scaledBy(x: 1 - part * 0.15, y: 1 - part * 0.15)
            backdrop.alpha = 1 - part
            for host in [top, bottom, center] { host?.view.alpha = 0 }
        default:
            if pan.state == .ended, moved.y > 120 || speed > 800 { return close() }
            UIView.animate(springDuration: 0.3, bounce: 0) {
                page.transform = .identity
                self.backdrop.alpha = 1
                self.settleChrome(animated: false)
            }
        }
    }
}
