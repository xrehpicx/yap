import AppKit
import SwiftUI
import VisionKit

// MARK: - The picture: zoom, Live Text on its pixels, and rectangles drawn over it

/// Live Text for the viewer, with one analyzer for all of it.
enum MediaLiveText {
    private static let analyzer = ImageAnalyzer()
    static var isSupported: Bool { ImageAnalyzer.isSupported }

    /// Text, links, phone numbers and codes in `image`. Nil when Live Text is not available here
    /// or finds nothing it can read.
    static func analyze(_ image: CGImage) async -> ImageAnalysis? {
        guard isSupported else { return nil }
        let configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
        return try? await analyzer.analyze(image, orientation: .up, configuration: configuration)
    }
}

/// What the canvas tells the viewer.
@MainActor
protocol MediaCanvasDelegate: AnyObject {
    /// The picture was zoomed to `zoom`, where 1 fits the window.
    func canvas(didZoomTo zoom: CGFloat)
    func canvas(didSelectText text: String)
    /// A click on nothing in particular.
    func canvasWasTapped()
    /// The picture is being pressed and held, away from its words, or no longer is.
    func canvas(isHeld: Bool)
    func canvas(didDraw rect: CGRect)
    func canvas(didPressAt point: CGPoint)
}

struct MediaImageCanvas: NSViewRepresentable {
    let image: NSImage
    let analysis: ImageAnalysis?
    /// The lines of text in the picture, for a double click.
    let textRegions: [CGRect]
    let draft: MediaRedactionDraft?
    let mosaic: CGImage?
    weak var delegate: MediaCanvasDelegate?
    let onMake: (MediaCanvasView) -> Void

    func makeNSView(context: Context) -> MediaCanvasView {
        let view = MediaCanvasView()
        onMake(view)
        return view
    }

    func updateNSView(_ view: MediaCanvasView, context: Context) {
        view.delegate = delegate
        view.textRegions = textRegions
        view.show(image)
        view.show(analysis, redacting: draft != nil)
        view.show(draft, mosaic: mosaic)
    }

    static func dismantleNSView(_ view: MediaCanvasView, coordinator: ()) { view.tearDown() }
}

/// A clip view that keeps a picture smaller than it in the middle.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let document = documentView?.frame else { return rect }
        if rect.width > document.width { rect.origin.x = document.midX - rect.width / 2 }
        if rect.height > document.height { rect.origin.y = document.midY - rect.height / 2 }
        return rect
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The picture in a scroll view that magnifies. At 1 the picture fits the window; the scroll
/// view's document is always exactly the fitted picture, so a point in it is a point of the
/// picture at any size and any zoom.
final class MediaCanvasView: NSView, ImageAnalysisOverlayViewDelegate {
    weak var delegate: MediaCanvasDelegate?
    var textRegions: [CGRect] = []

    let scroll = NSScrollView()
    let imageView = NSImageView()
    let overlay = ImageAnalysisOverlayView()
    private let document = FlippedView()
    private let redaction = MediaRedactionOverlay()
    private var monitor: Any?
    private var pressed: NSPoint?
    /// Runs while the button is down, until it has been down for long enough to be a hold.
    private var holdTimer: Timer?
    private var isHeld = false
    private var pictureSize = CGSize.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        let clip = CenteringClipView()
        clip.drawsBackground = false
        scroll.contentView = clip
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.maxMagnification = MediaCanvasGeometry.maxZoom
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)

        imageView.imageScaling = .scaleAxesIndependently
        imageView.imageAlignment = .alignCenter
        imageView.animates = false
        imageView.autoresizingMask = [.width, .height]
        document.addSubview(imageView)

        overlay.delegate = self
        overlay.trackingImageView = imageView
        overlay.preferredInteractionTypes = []
        overlay.isSupplementaryInterfaceHidden = true
        overlay.autoresizingMask = [.width, .height]
        document.addSubview(overlay)

        redaction.autoresizingMask = [.width, .height]
        redaction.isHidden = true
        redaction.onDraw = { [weak self] in self?.delegate?.canvas(didDraw: $0) }
        redaction.onPress = { [weak self] in self?.delegate?.canvas(didPressAt: $0) }
        document.addSubview(redaction)
        scroll.documentView = document

        NotificationCenter.default.addObserver(
            self, selector: #selector(zoomEnded), name: NSScrollView.didEndLiveMagnifyNotification, object: scroll)
    }

    required init?(coder: NSCoder) { nil }

    var zoom: CGFloat { scroll.magnification }

    // MARK: Showing

    /// Puts `image` up. A sharper copy of the same picture takes its place without moving it.
    func show(_ image: NSImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        let old = pictureSize
        pictureSize = image.size
        // The full size has the same shape as the 1,600 px one, give or take a pixel of rounding.
        let sameShape = old.height > 0 && image.size.height > 0
            && abs(old.width / old.height - image.size.width / image.size.height) < 0.01
        if !sameShape { scroll.magnification = 1 }
        fit()
    }

    func show(_ analysis: ImageAnalysis?, redacting: Bool) {
        // While redacting a drag draws a rectangle; it never selects the words under it.
        let types: ImageAnalysisOverlayView.InteractionTypes = redacting || analysis == nil ? [] : [.automaticTextOnly]
        if redacting, overlay.hasActiveTextSelection { overlay.resetSelection() }
        if overlay.analysis !== analysis {
            overlay.analysis = analysis
            overlay.setContentsRectNeedsUpdate()
        }
        if overlay.preferredInteractionTypes != types { overlay.preferredInteractionTypes = types }
        overlay.isHidden = redacting
    }

    func show(_ draft: MediaRedactionDraft?, mosaic: CGImage?) {
        redaction.isHidden = draft == nil
        redaction.update(rects: draft?.rects ?? [], selected: draft?.selected, mosaic: mosaic)
    }

    var selectedText: String { overlay.hasActiveTextSelection ? overlay.selectedText : "" }

    // MARK: Size

    override func layout() {
        super.layout()
        scroll.frame = bounds
        fit()
    }

    /// Makes the document the picture as large as it fits, and tells Live Text where it is now.
    private func fit() {
        guard bounds.width > 0, bounds.height > 0, pictureSize.width > 0 else { return }
        let size = MediaCanvasGeometry.fitted(pictureSize, in: bounds).size
        if abs(document.frame.width - size.width) > 0.01 || abs(document.frame.height - size.height) > 0.01 {
            let middle = visibleCenter
            document.setFrameSize(size)
            for view in [imageView, overlay, redaction] { view.frame = document.bounds }
            center(on: middle)
        }
        overlay.setContentsRectNeedsUpdate()
    }

    /// What of the picture is in the middle of the window, `0...1`.
    private var visibleCenter: CGPoint {
        let size = document.frame.size
        guard size.width > 0, size.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let visible = scroll.contentView.bounds
        return CGPoint(x: visible.midX / size.width, y: visible.midY / size.height)
    }

    private func center(on point: CGPoint) {
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin = CGPoint(
            x: point.x * document.frame.width - bounds.width / 2, y: point.y * document.frame.height - bounds.height / 2)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        MediaCanvasGeometry.contentsRect(pictureSize, in: overlayView.bounds)
    }

    // MARK: Zoom

    func setZoom(_ zoom: CGFloat, center point: CGPoint? = nil) {
        let target = min(max(zoom, 1), MediaCanvasGeometry.maxZoom)
        let middle = point ?? visibleCenter
        scroll.setMagnification(
            target, centeredAt: CGPoint(x: middle.x * document.frame.width, y: middle.y * document.frame.height))
        center(on: middle)
        zoomEnded()
    }

    @objc private func zoomEnded() {
        overlay.setContentsRectNeedsUpdate()
        delegate?.canvas(didZoomTo: scroll.magnification)
    }

    /// Two fingers tapped twice on a trackpad.
    override func smartMagnify(with event: NSEvent) { smartZoom(at: event.locationInWindow) }

    private func smartZoom(at location: NSPoint) {
        let size = document.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let point = document.convert(location, from: nil)
        let target = MediaCanvasGeometry.smartZoom(
            at: CGPoint(x: point.x / size.width, y: point.y / size.height), zoom: zoom, text: textRegions)
        setZoom(target.zoom, center: target.center)
    }

    // MARK: Clicks

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { removeMonitor() } else if monitor == nil {
            // Live Text takes the clicks on the picture for itself, so they are looked at before
            // it has them. Only clicks that land in this view, and not on a control over it.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
                [weak self] event in
                let handled = MainActor.assumeIsolated { self?.handle(event) == true }
                return handled ? nil : event
            }
        }
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        endHold()
    }

    /// True when there was a hold to end.
    @discardableResult
    private func endHold() -> Bool {
        holdTimer?.invalidate()
        holdTimer = nil
        guard isHeld else { return false }
        isHeld = false
        delegate?.canvas(isHeld: false)
        return true
    }

    private func beginHold() {
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: YapLookPeek.holdSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pressed != nil else { return }
                self.isHeld = true
                self.delegate?.canvas(isHeld: true)
            }
        }
    }

    /// True when the click was the canvas's own and goes no further.
    private func handle(_ event: NSEvent) -> Bool {
        if event.type == .leftMouseDragged {
            // It is moving the picture or selecting words, unless the picture is held already.
            if !isHeld, let start = pressed, Self.distance(start, event.locationInWindow) > YapLookPeek.slop { endHold() }
            return false
        }
        // Let go of wherever the pointer is by now, and not a click on top of it.
        if event.type == .leftMouseUp, endHold() {
            pressed = nil
            return false
        }
        guard event.window === window, redaction.isHidden, let content = window?.contentView,
              let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow),
              hit === self || hit.isDescendant(of: self)
        else {
            pressed = nil
            return false
        }
        let onText = overlay.hasInteractiveItem(at: overlay.convert(event.locationInWindow, from: nil))
        switch event.type {
        case .leftMouseDown where event.clickCount == 2:
            pressed = nil
            // Zoomed in, a double click on a word selects it, as it does everywhere.
            if onText, zoom > 1.05 { return false }
            smartZoom(at: event.locationInWindow)
            return true
        case .leftMouseDown:
            pressed = event.locationInWindow
            if !onText { beginHold() }
        case .leftMouseUp:
            if let start = pressed, !onText, event.clickCount == 1, selectedText.isEmpty,
               Self.distance(start, event.locationInWindow) < 4
            {
                delegate?.canvasWasTapped()
            }
            pressed = nil
        default: break
        }
        return false
    }

    private static func distance(_ a: NSPoint, _ b: NSPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    // MARK: Live Text

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        delegate?.canvas(didSelectText: selectedText)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        // The viewer has looked at every key already.
        event.modifierFlags.contains(.command)
    }

    /// Lets go of the picture, its text and the event monitor.
    func tearDown() {
        removeMonitor()
        NotificationCenter.default.removeObserver(self)
        overlay.analysis = nil
        overlay.trackingImageView = nil
        imageView.image = nil
        redaction.update(rects: [], selected: nil, mosaic: nil)
    }
}

/// Draws the rectangles of a redaction, and lets new ones be dragged out. It lies exactly over
/// the picture, so zooming moves the two together.
final class MediaRedactionOverlay: NSView {
    var onDraw: ((CGRect) -> Void)?
    var onPress: ((CGPoint) -> Void)?
    private var rects: [CGRect] = []
    private var selected: Int?
    private var mosaic: CGImage?
    private var start: CGPoint?
    private var drawing: CGRect?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(rects: [CGRect], selected: Int?, mosaic: CGImage?) {
        guard rects != self.rects || selected != self.selected || mosaic !== self.mosaic else { return }
        self.rects = rects
        self.selected = selected
        self.mosaic = mosaic
        needsDisplay = true
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private func scaled(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX * bounds.width, y: rect.minY * bounds.height, width: rect.width * bounds.width,
            height: rect.height * bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for (index, rect) in rects.enumerated() { cover(scaled(rect), selected: index == selected, in: context) }
        if let drawing { cover(scaled(drawing), selected: true, in: context) }
    }

    /// A mosaic, darkened, so what is being covered can still be placed. Only while redacting.
    private func cover(_ rect: CGRect, selected: Bool, in context: CGContext) {
        context.saveGState()
        context.clip(to: rect)
        if let mosaic {
            context.interpolationQuality = .none
            // A flipped view draws an image upside down unless it is turned back.
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(mosaic, in: bounds)
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: 0, y: -bounds.height)
        }
        context.setFillColor(CGColor(gray: 0, alpha: mosaic == nil ? 1 : 0.55))
        context.fill(rect)
        context.restoreGState()
        // One and a half points on screen at any zoom.
        let line = 1.5 / max(1, enclosingScrollView?.magnification ?? 1)
        context.setStrokeColor(selected ? NSColor(Palette.accent).cgColor : CGColor(gray: 1, alpha: 0.7))
        context.stroke(rect.insetBy(dx: line / 2, dy: line / 2), width: line)
    }

    private func unit(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x / max(1, bounds.width), y: point.y / max(1, bounds.height))
    }

    override func mouseDown(with event: NSEvent) {
        start = unit(event)
        drawing = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let end = unit(event)
        drawing = MediaRedactionGeometry.clamped(
            CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            start = nil
            drawing = nil
            needsDisplay = true
        }
        if let drawing, MediaRedactionGeometry.isDrawable(drawing) { onDraw?(drawing) } else if let start { onPress?(start) }
    }
}
