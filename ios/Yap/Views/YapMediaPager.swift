import Combine
import SwiftUI
import UIKit
import YapCore

/// The pages of the viewer, with black between them. The one that is shown and the one on either side
/// are there, each with its picture; nobody else's is.
@MainActor
final class YapMediaPager: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private let model: YapMediaViewerModel
    /// The pager rests on another page.
    var onTurned: (UUID) -> Void = { _ in }
    private var isTurning = false
    /// Asked for while a page was being turned, and shown once that is over.
    private var waiting: (id: UUID, isFading: Bool)?
    private var insets: UIEdgeInsets = .zero
    /// The pages UIKit has at the moment, or had until just now.
    private let alive = NSHashTable<YapMediaPageController>.weakObjects()

    init(model: YapMediaViewerModel) {
        self.model = model
        super.init(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 20])
        dataSource = self
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    var current: YapMediaPageController? { viewControllers?.first as? YapMediaPageController }

    private func page(_ id: UUID?) -> YapMediaPageController? {
        guard let id, model.moment(id) != nil else { return nil }
        if let page = alive.allObjects.first(where: { $0.id == id }) { return page }
        let page = YapMediaPageController(id: id, model: model)
        page.setFitInsets(insets)
        alive.add(page)
        return page
    }

    func pageViewController(_ pager: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? {
        (controller as? YapMediaPageController).flatMap { page(model.neighbour(of: $0.id, by: -1)) }
    }

    func pageViewController(_ pager: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? {
        (controller as? YapMediaPageController).flatMap { page(model.neighbour(of: $0.id, by: 1)) }
    }

    func pageViewController(_ pager: UIPageViewController, willTransitionTo pending: [UIViewController]) {
        isTurning = true
    }

    func pageViewController(
        _ pager: UIPageViewController, didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController], transitionCompleted completed: Bool
    ) {
        isTurning = false
        if completed, let current { onTurned(current.id) }
        if let waiting {
            self.waiting = nil
            show(waiting.id, isFading: waiting.isFading)
        }
    }

    /// Goes to a page without turning to it. Never while one is being turned: UIKit does not take that.
    func show(_ id: UUID, isFading: Bool = false) {
        guard !isTurning else {
            waiting = (id, isFading)
            return
        }
        guard current?.id != id || !isPlaced else { return }
        // A new one: UIKit may still have the old one where it was in the order.
        guard let page = page(id) else { return }
        isPlaced = true
        if isFading, view.window != nil {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.25
            view.layer.add(fade, forKey: "fade")
        }
        setViewControllers([page], direction: .forward, animated: false)
        onTurned(id)
    }

    private var isPlaced = false

    /// Records, locks or looks changed. The neighbours may be other ones too.
    func refresh() {
        alive.allObjects.forEach { $0.refresh() }
        guard !isTurning, let current, model.moment(current.id) != nil else { return }
        let around = [model.neighbour(of: current.id, by: -1), model.neighbour(of: current.id, by: 1)]
        guard around != askedAround else { return }
        askedAround = around
        // UIKit keeps the pages it asked for: told to ask again by being given the same one.
        setViewControllers([current], direction: .forward, animated: false)
    }

    private var askedAround: [UUID?] = []

    func setFitInsets(_ insets: UIEdgeInsets) {
        self.insets = insets
        alive.allObjects.forEach { $0.setFitInsets(insets) }
    }

    /// Every page lets go of what it has.
    func letGo() {
        alive.allObjects.forEach { $0.letGo() }
    }

    /// Where the current page's picture is, in `view`.
    func pictureFrame(in target: UIView) -> CGRect? {
        guard let current, current.canvas.hasPicture else { return nil }
        return current.view.convert(current.canvas.pictureFrame, to: target)
    }
}

/// One moment: its photo, or its clip over the clip's first frame, or its colours and a lock.
///
/// It has its thumbnail from the start and its picture as soon as that is read, in the same view: it
/// can be zoomed all along. Words, Live Text and the clip are the current page's alone.
@MainActor
final class YapMediaPageController: UIViewController {
    let id: UUID
    let canvas = YapMomentCanvasView()
    private let model: YapMediaViewerModel
    private var lock: UIHostingController<YapLockedMomentView>?
    private let badge: UIHostingController<YapLookPeekBadge>
    private var loading: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()
    /// What its picture was read for. Another one of any of these is another picture.
    private var shown: Shown?
    private var original: UIImage?
    private var isReadFor: UIImage?

    private struct Shown: Equatable {
        var filename: String
        var look: String?
    }

    init(id: UUID, model: YapMediaViewerModel) {
        self.id = id
        self.model = model
        badge = UIHostingController(rootView: YapLookPeekBadge())
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.clipsToBounds = false
        canvas.frame = view.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(canvas)
        canvas.onTap = { [model] in model.tapped() }
        canvas.onSelection = { [weak self] text in
            guard let self, self.isCurrent else { return }
            self.model.selection = text
        }
        canvas.onPeek = { [weak self] isHeld in self?.peek(isHeld) }
        canvas.onZoom = { [weak self] isIn in
            guard let self, self.isCurrent, !UIAccessibility.isVoiceOverRunning else { return }
            self.model.isChromeVisible = !isIn
        }

        badge.view.backgroundColor = .clear
        badge.view.isUserInteractionEnabled = false
        badge.view.isHidden = true
        badge.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(badge.view)
        NSLayoutConstraint.activate([
            badge.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            badge.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 72)
        ])

        refresh()
        // Only what a page draws or allows by itself. Its picture is `refresh`'s.
        model.$lines.combineLatest(model.$currentID)
            .sink { [weak self] lines, current in
                guard let self else { return }
                self.canvas.lines = current == self.id ? lines : []
            }
            .store(in: &subscriptions)
        model.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settleCurrent() }
            .store(in: &subscriptions)
        settleCurrent()
    }

    private var isCurrent: Bool { model.currentID == id }

    /// Its picture is read again when it is another one now, and is gone at once when it may no longer
    /// be shown.
    func refresh() {
        guard isViewLoaded, let moment = model.moment(id) else { return }
        guard model.isOpen(id) else {
            letGo()
            showLock(moment)
            return
        }
        hideLock()
        let look = model.drawnLook(moment)
        let next = Shown(filename: moment.imageFilename, look: look?.drawingKey)
        guard next != shown else { return }
        let isAnother = shown?.filename != next.filename
        if isAnother, shown != nil { letGo() }
        shown = next
        if moment.isVideo, let video = moment.video {
            canvas.setClipSize(CGSize(width: video.pixelWidth, height: video.pixelHeight))
        }
        // By the settings as they are saved now: the model may not have heard of the lock yet.
        if isAnother, !moment.isLocked, !model.visual.isLockedNow() {
            canvas.showPlaceholder(YapVisualImageLoader.shared.anyMemoryImage(filename: moment.imageFilename, look: look))
        }
        describe(moment)
        loading?.cancel()
        loading = Task { [weak self] in
            guard let model = self?.model else { return }
            let loaded = await model.picture(of: moment)
            // Asked again: a lock may have come on, or the page gone, while it was being read. One the
            // viewer has not heard of takes its pages down here.
            guard !model.visual.isLockedNow() else { return model.visual.refreshPrivacyLock() }
            guard let loaded, !Task.isCancelled, let self, self.shown == next, model.isOpen(self.id) else { return }
            self.original = loaded.original
            self.canvas.show(loaded.original, graded: loaded.graded)
            self.settleCurrent()
        }
    }

    /// Neither picture, words nor clip stay here.
    func letGo() {
        loading?.cancel()
        reading?.cancel()
        shown = nil
        original = nil
        isReadFor = nil
        canvas.letGo()
        badge.view.isHidden = true
    }

    /// What the current page has over the others: Live Text, the lines a double tap goes by, and the
    /// clip.
    private func settleCurrent() {
        guard isViewLoaded else { return }
        let moment = model.moment(id)
        let isVideo = moment?.isVideo == true
        let isOpenHere = isCurrent && model.isOpen(id)
        // Settled: its words have been read.
        let reads = isOpenHere && !isVideo && original != nil && model.redacting == nil
        canvas.setLiveText(enabled: reads, isChromeVisible: model.isChromeVisible, bottomInset: 0)
        if isOpenHere, isVideo, model.clip.momentID == id, let video = moment?.video {
            canvas.showClip(model.clip.surface, size: CGSize(width: video.pixelWidth, height: video.pixelHeight))
        } else {
            canvas.removeClip()
        }
        canvas.clipHasLook = isVideo && isOpenHere && moment.flatMap(model.drawnLook) != nil
        if !isCurrent {
            reading?.cancel()
            isReadFor = nil
        } else if reads, isReadFor !== original {
            isReadFor = original
            reading?.cancel()
            reading = Task { [weak self] in
                // Not of a page that is only being flicked past.
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                await self.model.readLines(of: self.original, id: self.id)
            }
        }
        if !isCurrent, canvas.isZoomed { canvas.setZoomScale(1, animated: false) }
    }

    private func peek(_ isHeld: Bool) {
        badge.view.isHidden = !isHeld
        model.isPeeking = isHeld
        if model.clip.momentID == id { model.clip.peek(isHeld) }
    }

    func setFitInsets(_ insets: UIEdgeInsets) {
        guard canvas.fitInsets != insets else { return }
        canvas.setFitInsets(insets)
        canvas.layoutIfNeeded()
    }

    // MARK: Lock

    private func showLock(_ moment: YapVisualMoment) {
        guard !model.isPrivacyLocked, lock == nil else { return }
        let lock = UIHostingController(rootView: YapLockedMomentView(moment: moment) { [weak self] in
            guard let self, self.isCurrent else { return }
            self.model.unlock()
        })
        lock.view.backgroundColor = .black
        lock.view.frame = view.bounds
        lock.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(lock)
        view.addSubview(lock.view)
        lock.didMove(toParent: self)
        let tap = UITapGestureRecognizer(target: self, action: #selector(lockTapped))
        tap.cancelsTouchesInView = false
        lock.view.addGestureRecognizer(tap)
        self.lock = lock
        canvas.isAccessibilityElement = false
    }

    @objc private func lockTapped() { model.tapped() }

    private func hideLock() {
        guard let lock else { return }
        lock.willMove(toParent: nil)
        lock.view.removeFromSuperview()
        lock.removeFromParent()
        self.lock = nil
    }

    // MARK: Accessibility

    private func describe(_ moment: YapVisualMoment) {
        canvas.isAccessibilityElement = true
        canvas.accessibilityTraits = .image
        let time = moment.capturedAt.formatted(date: .omitted, time: .shortened)
        canvas.accessibilityLabel = moment.isVideo
            ? "\(moment.displayLabel), \(moment.video?.durationLabel ?? ""), \(time)"
            : "\(moment.kind.displayLabel) photo, \(time)"
        canvas.accessibilityIdentifier = moment.isVideo ? "visual_detail_video" : "visual_detail_photo"
        canvas.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Zoom In") { [weak self] _ in
                self?.canvas.zoomIn()
                return true
            },
            UIAccessibilityCustomAction(name: "Zoom Out") { [weak self] _ in
                self?.canvas.zoomOut()
                return true
            },
            UIAccessibilityCustomAction(name: "Show Details") { [weak self] _ in
                self?.model.openInspector()
                return true
            }
        ]
    }
}
