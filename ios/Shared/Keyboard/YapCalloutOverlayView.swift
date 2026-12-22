import UIKit
import YapCore

/// A rounded plate with a soft shadow: the body of a callout bubble and of the alternate
/// row. On iOS 26 and later it sits on the system glass material; with Reduce Transparency
/// or Increase Contrast on, on earlier systems, and always inside a keyboard extension, it
/// is a solid fill.
@MainActor
private final class YapOverlayPlateView: UIView {
    /// Whether a plate may be glass at all in this process.
    ///
    /// Not in an app extension. `UIGlassEffect` brings a backdrop capture and its render
    /// server surfaces with it, one per plate, and a keyboard has up to five plates. A
    /// keyboard extension is ended by the system at a few tens of megabytes, and a callout
    /// is not worth that: there it is the keycap's own solid fill, which is also what the
    /// system keyboard's callout looks like at a glance.
    static let allowsGlass = !YapKeyboardHost.isAppExtension

    /// Clipped to the plate's shape. Glyph layers go into `contentLayer`.
    private var backing: UIView
    private var isGlass = false
    private var appliedPalette: YapKeyboardSurfacePalette?
    private var appliedCornerRadius: CGFloat = -1
    private var appliedDisplayScale: CGFloat = -1
    private var shadowBoundsSize: CGSize = .zero
    private var shadowCornerRadius: CGFloat = -1

    /// Where the plate's glyphs are drawn, above the fill.
    private(set) var contentLayer: CALayer

    override init(frame: CGRect) {
        let plain = UIView()
        backing = plain
        contentLayer = plain.layer
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowRadius = 9
        layer.shadowOffset = CGSize(width: 0, height: 4)
        addSubview(backing)
        configureBacking()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureBacking() {
        backing.isUserInteractionEnabled = false
        backing.clipsToBounds = true
        backing.layer.cornerCurve = .continuous
    }

    /// Restyles the plate. Glyph layers survive a change of backing.
    func apply(_ palette: YapKeyboardSurfacePalette, cornerRadius: CGFloat, displayScale: CGFloat) {
        if appliedPalette == palette, appliedCornerRadius == cornerRadius, appliedDisplayScale == displayScale {
            return
        }
        appliedPalette = palette
        appliedCornerRadius = cornerRadius
        appliedDisplayScale = displayScale
        let wantsGlass = palette.usesGlassPlates && Self.allowsGlass
        if wantsGlass != isGlass {
            let glyphs = contentLayer.sublayers ?? []
            backing.removeFromSuperview()
            isGlass = false
            var replacement: UIView = UIView()
            var content = replacement.layer
            if wantsGlass, #available(iOS 26.0, *) {
                let glass = UIVisualEffectView(effect: UIGlassEffect())
                replacement = glass
                content = glass.contentView.layer
                isGlass = true
            }
            backing = replacement
            contentLayer = content
            insertSubview(backing, at: 0)
            configureBacking()
            for glyph in glyphs {
                content.addSublayer(glyph)
            }
        }
        if let glass = backing as? UIVisualEffectView {
            glass.contentView.backgroundColor = palette.plateGlassTint
            backing.backgroundColor = .clear
        } else {
            backing.backgroundColor = palette.plateFill
        }
        backing.layer.cornerRadius = cornerRadius
        backing.layer.borderWidth = 1 / max(displayScale, 1)
        backing.layer.borderColor = palette.plateStroke.cgColor
        layer.shadowOpacity = palette.plateShadowOpacity
        layer.cornerRadius = cornerRadius
    }

    /// Moves the plate. Never animated: a callout that slid into place would trail the finger.
    func place(at frame: CGRect) {
        let sizeChanged = self.bounds.size != frame.size
        if self.frame != frame {
            UIView.performWithoutAnimation {
                self.frame = frame
                if sizeChanged || backing.frame != bounds {
                    backing.frame = bounds
                }
            }
        }
        if layer.shadowOpacity > 0 {
            let radius = layer.cornerRadius
            if shadowBoundsSize != bounds.size || shadowCornerRadius != radius {
                shadowBoundsSize = bounds.size
                shadowCornerRadius = radius
                layer.shadowPath = CGPath(
                    roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil
                )
            }
        } else if layer.shadowPath != nil {
            shadowBoundsSize = .zero
            shadowCornerRadius = -1
            layer.shadowPath = nil
        }
    }
}

/// The trail a gliding finger leaves: by default a tapered ribbon, widest under the finger
/// and thinning to nothing along the last sixth of a second of its path. Yap's orange on
/// System Glass, the theme's own accent on a theme, or the color picked in Settings
/// (`glideTrailFill`).
///
/// Its outline is `YapGlideTrailGeometry`'s: a curve through every point the touch screen
/// saw, those between two frames included, worked out in storage that is made once. This
/// layer fills it. One `CAShapeLayer`, given a new path as the finger moves and on every
/// frame while it rests, so the tail keeps shortening: no bitmap, no blur, nothing a keyboard
/// extension's memory would notice. A trail of several colors is the same ribbon cut across
/// into a few pieces, one shape layer each, made the first time such a trail is drawn.
///
/// The display link only runs while a finger is gliding, at up to 120 frames a second.
@MainActor
final class YapGlideTrailLayer: CAShapeLayer {
    /// How long a point stays part of the trail.
    static let lifetime: CFTimeInterval = YapGlideTrailGeometry.defaultLifetime
    /// How long the trail takes to fade once the finger lifts.
    static let fadeOut: CFTimeInterval = 0.180
    /// The most pieces a trail of several colors is cut into.
    static let maximumBands = 40
    /// A screen that can draws every 120th of a second. Not less than 80 while a finger moves.
    static let frameRate = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    /// The shape and the width of the trail. Its color is `tint` or `gradient`, which are
    /// worked out from the same style for the keys it is drawn over.
    var trailStyle = YapGlideTrailStyle.default {
        didSet {
            guard trailStyle != oldValue, isLive else { return }
            rebuild(now: CACurrentMediaTime())
        }
    }
    /// What the ribbon is filled with: the palette's trail color. A change is not
    /// animated, and the color a trail began with is not changed under the finger by
    /// anything but a change of theme or appearance.
    var tint: UIColor = YapKeyboardSurfacePalette.systemGlideTrail {
        didSet {
            guard tint != oldValue else { return }
            fillColor = gradient == nil ? tint.cgColor : nil
            shadowColor = tint.cgColor
        }
    }
    /// The colors of a trail that has more than one. `nil` fills all of it with `tint`.
    var gradient: YapKeyboardSurfacePalette.GlideTrailGradient? {
        didSet {
            guard gradient != oldValue else { return }
            fillColor = gradient == nil ? tint.cgColor : nil
            if gradient == nil {
                bands.forEach { $0.removeFromSuperlayer() }
                bands.removeAll()
            } else if isLive {
                rebuild(now: CACurrentMediaTime())
            }
        }
    }
    /// The pieces of a trail of several colors, tail to finger.
    private(set) var bands: [CAShapeLayer] = []
    /// A little light round the ribbon, where there are no keys for it to stand out from.
    /// It is cast from the ribbon's own outline (`shadowPath`), so nothing is drawn
    /// offscreen to find its shape.
    var glows = false {
        didSet {
            guard glows != oldValue else { return }
            shadowOpacity = glows ? 0.6 : 0
            shadowPath = glows ? path : nil
        }
    }
    /// Reduce Motion: the trail still follows the finger, and nothing in it moves by itself.
    var reducesMotion: Bool {
        get { geometry.reducesMotion }
        set { geometry.reducesMotion = newValue }
    }

    let geometry = YapGlideTrailGeometry()
    private var link: CADisplayLink?
    private var isLive = false
    private var isDirty = false
    private var builtAt: CFTimeInterval = 0

    override init() {
        super.init()
        configure()
    }

    override init(layer: Any) {
        super.init(layer: layer)
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configure() {
        fillColor = tint.cgColor
        strokeColor = nil
        lineJoin = .round
        // Its own changes are never animated: the path follows the finger frame by frame.
        actions = [
            "path": NSNull(), "opacity": NSNull(), "hidden": NSNull(), "fillColor": NSNull(),
            "shadowPath": NSNull(), "shadowOpacity": NSNull(), "shadowColor": NSNull()
        ]
        shadowColor = tint.cgColor
        shadowOffset = .zero
        shadowRadius = 7
        shadowOpacity = 0
        isHidden = true
    }

    /// Starts a trail from the path the finger has already drawn.
    ///
    /// - Parameter time: when the finger was at the last of `start`, on the clock of
    ///   `UITouch.timestamp`.
    func begin(points start: [CGPoint], at time: CFTimeInterval) {
        removeAnimation(forKey: "yap.trail.fade")
        opacity = 1
        isHidden = false
        isLive = true
        geometry.reset()
        // Only its last stretch: the rest would be gone by now had it been drawn live.
        let recent = start.suffix(12)
        for (offset, point) in recent.enumerated() {
            let age = Self.lifetime * Double(recent.count - 1 - offset) / Double(max(recent.count, 1))
            geometry.append(point, at: time - age)
        }
        rebuild(now: max(time, CACurrentMediaTime()))
        if link == nil {
            let link = CADisplayLink(target: YapTrailLinkTarget(self), selector: #selector(YapTrailLinkTarget.tick(_:)))
            link.preferredFrameRateRange = Self.frameRate
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    /// Adds a point. The ribbon is redrawn by `flush()`, once for however many points one
    /// touch event brought, or by the next frame, whichever comes first.
    func extend(to point: CGPoint, at time: CFTimeInterval) {
        guard isLive else { return }
        geometry.append(point, at: time)
        isDirty = true
    }

    func flush() {
        guard isLive, isDirty else { return }
        rebuild(now: CACurrentMediaTime())
    }

    /// The finger lifted: the trail fades where it is and is gone.
    func end(animated: Bool) {
        guard isLive else { return }
        isLive = false
        stopLink()
        geometry.reset()
        guard animated, path != nil else {
            clear()
            return
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = presentation()?.opacity ?? opacity
        fade.toValue = 0
        fade.duration = Self.fadeOut
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        opacity = 0
        add(fade, forKey: "yap.trail.fade")
    }

    /// Gone at once, with nothing left behind: the keyboard is leaving.
    func clear() {
        isLive = false
        stopLink()
        geometry.reset()
        removeAnimation(forKey: "yap.trail.fade")
        path = nil
        shadowPath = nil
        bands.forEach { $0.path = nil }
        isHidden = true
    }

    fileprivate func tick(_ link: CADisplayLink) {
        guard isLive else {
            stopLink()
            return
        }
        // A touch that came in for this very frame has drawn it already.
        guard isDirty || link.timestamp - builtAt > link.duration * 0.5 else { return }
        rebuild(now: max(link.targetTimestamp, CACurrentMediaTime()))
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    private func rebuild(now: CFTimeInterval) {
        isDirty = false
        builtAt = CACurrentMediaTime()
        geometry.update(style: trailStyle, now: now)
        path = Self.path(of: geometry)
        shadowOpacity = glows || trailStyle.shape == .laser ? 0.6 : 0
        shadowPath = shadowOpacity > 0 ? path : nil
        if let gradient { paint(gradient) }
    }

    /// All of what `geometry` last worked out, as one path to be filled by the nonzero rule.
    static func path(of geometry: YapGlideTrailGeometry) -> CGPath? {
        guard !geometry.nodes.isEmpty else { return nil }
        let path = CGMutablePath()
        // A laser is its crisp line, and the layer's shadow is the glow around it.
        YapGlideTrailGeometry.add(geometry.core.isEmpty ? geometry.outline : geometry.core, to: path)
        for mark in geometry.marks { path.addPath(Self.path(of: mark)) }
        return path
    }

    /// A dot, or a dash with round ends.
    private static func path(of mark: YapGlideTrailMark) -> CGPath {
        let half = mark.halfWidth
        guard mark.start != mark.end else {
            return CGPath(ellipseIn: CGRect(
                x: mark.start.x - half, y: mark.start.y - half, width: 2 * half, height: 2 * half
            ), transform: nil)
        }
        let line = CGMutablePath()
        line.move(to: mark.start)
        line.addLine(to: mark.end)
        return line.copy(strokingWithWidth: 2 * half, lineCap: .round, lineJoin: .round, miterLimit: 1)
    }

    /// Fills the trail in the gradient's colors: neighbors of one color as one piece.
    private func paint(_ gradient: YapKeyboardSurfacePalette.GlideTrailGradient) {
        var used = 0
        func fill(_ path: CGPath?, _ color: Int) {
            guard let path, gradient.fills.indices.contains(color) else { return }
            if used == bands.count {
                let band = CAShapeLayer()
                band.actions = ["path": NSNull(), "fillColor": NSNull(), "hidden": NSNull()]
                addSublayer(band)
                bands.append(band)
            }
            bands[used].path = path
            bands[used].fillColor = gradient.fills[color].cgColor
            used += 1
        }
        let nodes = geometry.nodes
        if !geometry.marks.isEmpty {
            for mark in geometry.marks { fill(Self.path(of: mark), gradient.palette.index(for: mark.node)) }
        } else if nodes.count == 1 {
            fill(path, gradient.palette.index(for: nodes[0]))
        } else if nodes.count > 1 {
            // A color that changes with every node would be a layer for every node: a piece
            // is at least this long.
            let shortest = max(1, Int((Double(nodes.count) / Double(Self.maximumBands)).rounded(.up)))
            var start = 0
            while start < nodes.count - 1 {
                var end = min(start + shortest, nodes.count - 1)
                let shade = gradient.palette.index(for: nodes[end])
                while end < nodes.count - 1, gradient.palette.index(for: nodes[end + 1]) == shade { end += 1 }
                let piece = CGMutablePath()
                piece.move(to: Self.side(nodes[start], 1))
                for index in (start + 1)...end { piece.addLine(to: Self.side(nodes[index], 1)) }
                for index in (start...end).reversed() { piece.addLine(to: Self.side(nodes[index], -1)) }
                piece.closeSubpath()
                fill(piece, shade)
                // Round where it meets the next piece, so a turn leaves no notch, and under
                // the finger. A piece of its own: it may wind the other way.
                let (center, half) = (nodes[end].center, nodes[end].halfWidth)
                fill(CGPath(ellipseIn: CGRect(
                    x: center.x - half, y: center.y - half, width: 2 * half, height: 2 * half
                ), transform: nil), shade)
                start = end
            }
        }
        for band in bands.dropFirst(used) { band.path = nil }
    }

    /// A point on the trail's edge beside `node`: 1 for its left, -1 for its right.
    private static func side(_ node: YapGlideTrailNode, _ side: CGFloat) -> CGPoint {
        CGPoint(
            x: node.center.x - node.direction.dy * node.halfWidth * side,
            y: node.center.y + node.direction.dx * node.halfWidth * side
        )
    }
}

/// What the trail's display link calls. The link keeps its target alive, so the target
/// holds the layer weakly and the layer is free to go.
@MainActor
private final class YapTrailLinkTarget: NSObject {
    private weak var layer: YapGlideTrailLayer?

    init(_ layer: YapGlideTrailLayer) {
        self.layer = layer
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let layer else {
            // Gone without having been cleared: nothing else would ever stop the link.
            link.invalidate()
            return
        }
        layer.tick(link)
    }
}

/// The key-press callouts, the long-press row of alternates, and a gliding finger's trail.
///
/// A sibling above both the accessory bar and the key deck, so a callout over the top row
/// overlaps the bar instead of being cut off by it. It never takes a touch: the finger that
/// opened a row of alternates is still tracked by the deck underneath. Geometry comes
/// ready-made from `YapKeyLayoutEngine`, already clamped inside the keyboard.
///
/// Plates are pooled, at most one per finger plus one row, and made on first use: a
/// keyboard that is only ever dictated into never builds them.
@MainActor
public final class YapCalloutOverlayView: UIView {
    public var palette: YapKeyboardSurfacePalette {
        didSet {
            guard palette != oldValue else { return }
            restyle()
        }
    }

    private struct GlyphCache: Equatable {
        var string: String = ""
        var pointSize: CGFloat = -1
        var weight: UIFont.Weight = .regular
        /// The theme's face: the system's, or its monospaced one on Blueprint.
        var design: YapKeycapLegendDesign = .system
        var color: UIColor = .clear
        var scale: CGFloat = -1
        var frame: CGRect = .null
    }

    private struct FontKey: Hashable {
        var pointSize: CGFloat
        var weight: UIFont.Weight
        var design: YapKeycapLegendDesign
    }

    private struct CachedFont {
        let ctFont: CTFont
        /// The size the face is really set at: a monospaced legend is a little smaller.
        let pointSize: CGFloat
        let lineHeight: CGFloat
    }

    @MainActor
    private final class Callout {
        let plate = YapOverlayPlateView()
        let glyph = YapStaticTextLayer()
        var glyphCache = GlyphCache()
        var touchID: UInt64?
        /// When a lingering callout goes away, on the uptime clock.
        var dismissAt: TimeInterval?
        var cornerRadius: CGFloat = YapKeyLayoutEngine.calloutCornerRadius
    }

    @MainActor
    private final class Ribbon {
        let plate = YapOverlayPlateView()
        let selection = YapStaticLayer()
        var cells: [YapStaticTextLayer] = []
        var cellCaches: [GlyphCache] = []
        var touchID: UInt64?
        var geometry: YapAlternateRibbonGeometry?
        var selectedIndex: Int?
    }

    private var callouts: [Callout] = []
    private var ribbon: Ribbon?
    private var fontCache: [FontKey: CachedFont] = [:]
    /// Made the first time a finger glides.
    private var trail: YapGlideTrailLayer?

    public init(palette: YapKeyboardSurfacePalette) {
        self.palette = palette
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        clipsToBounds = false
        backgroundColor = .clear
        isOpaque = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var displayScale: CGFloat {
        max(traitCollection.displayScale, 1)
    }

    // MARK: Callouts

    /// Shows the bubble for a finger, or moves the one it already has.
    public func showCallout(touchID: UInt64, geometry: YapCalloutGeometry, label: String) {
        let callout = callouts.first { $0.touchID == touchID }
            ?? callouts.first { $0.touchID == nil }
            ?? makeCallout()
        callout.touchID = touchID
        callout.dismissAt = nil
        callout.cornerRadius = geometry.cornerRadius
        callout.plate.apply(palette, cornerRadius: geometry.cornerRadius, displayScale: displayScale)
        callout.plate.place(at: geometry.bubbleFrame)
        setGlyph(
            callout.glyph, cache: &callout.glyphCache, label,
            style: YapKeycapTypography.plateStyle(for: label, pointSize: geometry.glyphPointSize),
            in: CGRect(origin: .zero, size: geometry.bubbleFrame.size),
            color: palette.label
        )
        if callout.plate.isHidden { callout.plate.isHidden = false }
    }

    /// Takes a finger's bubble away now, or at `deadline` on the uptime clock.
    public func dismissCallout(touchID: UInt64, at deadline: TimeInterval?) {
        guard let callout = callouts.first(where: { $0.touchID == touchID }) else { return }
        if let deadline {
            callout.dismissAt = deadline
        } else {
            hide(callout)
        }
    }

    /// The earliest moment a lingering bubble is due to go.
    public var nextDeadline: TimeInterval? {
        var earliest: TimeInterval?
        for callout in callouts {
            if let deadline = callout.dismissAt, earliest == nil || deadline < earliest! {
                earliest = deadline
            }
        }
        return earliest
    }

    /// Hides every bubble whose time is up.
    public func expire(now: TimeInterval) {
        for callout in callouts {
            if let deadline = callout.dismissAt, deadline <= now {
                hide(callout)
            }
        }
    }

    private func makeCallout() -> Callout {
        let callout = Callout()
        callout.plate.isHidden = true
        callout.plate.contentLayer.addSublayer(callout.glyph)
        configure(callout.glyph)
        addSubview(callout.plate)
        callouts.append(callout)
        return callout
    }

    private func hide(_ callout: Callout) {
        callout.touchID = nil
        callout.dismissAt = nil
        callout.plate.isHidden = true
    }

    // MARK: Glide trail

    /// A finger has turned out to be gliding: its trail starts from the path so far.
    ///
    /// - Parameter reduceMotion: with Reduce Motion on the trail is still drawn, since it
    ///   only follows the finger, and goes at once on lift instead of fading.
    /// - Parameter time: when the finger was at the last point, as its touch says.
    public func beginTrail(
        points: [CGPoint], reduceMotion: Bool, at time: TimeInterval = CACurrentMediaTime()
    ) {
        let trail = self.trail ?? makeTrail()
        trailFades = !reduceMotion
        trail.frame = bounds
        trail.reducesMotion = reduceMotion
        dress(trail)
        trail.begin(points: points, at: time)
    }

    /// Gives the trail the look the palette has for it now.
    private func dress(_ trail: YapGlideTrailLayer) {
        trail.trailStyle = palette.glideTrailStyle
        trail.tint = palette.glideTrailFill
        trail.gradient = palette.glideTrailGradient
        trail.glows = palette.glideTrailGlows
    }

    public func extendTrail(to point: CGPoint, at time: TimeInterval = CACurrentMediaTime()) {
        trail?.extend(to: point, at: time)
    }

    /// Redraws the trail for the points added since it was last drawn.
    public func flushTrail() {
        trail?.flush()
    }

    /// The gliding finger lifted.
    public func endTrail() {
        trail?.end(animated: trailFades)
    }

    /// No trail outlives the keyboard, the field or the layout it was drawn on.
    public func cancelTrail() {
        trail?.clear()
    }

    private var trailFades = true

    private func makeTrail() -> YapGlideTrailLayer {
        let trail = YapGlideTrailLayer()
        trail.tint = palette.glideTrailFill
        trail.contentsScale = displayScale
        // Under the callouts and the alternates, over the keys.
        layer.insertSublayer(trail, at: 0)
        self.trail = trail
        return trail
    }

    // MARK: Alternates

    /// Opens the row of alternates for a finger.
    public func showRibbon(touchID: UInt64, geometry: YapAlternateRibbonGeometry, selectedIndex: Int) {
        let ribbon = self.ribbon ?? makeRibbon()
        ribbon.touchID = touchID
        ribbon.geometry = geometry
        ribbon.plate.apply(palette, cornerRadius: geometry.cornerRadius, displayScale: displayScale)
        ribbon.plate.place(at: geometry.frame)

        while ribbon.cells.count < geometry.items.count {
            let cell = YapStaticTextLayer()
            configure(cell)
            ribbon.plate.contentLayer.addSublayer(cell)
            ribbon.cells.append(cell)
            ribbon.cellCaches.append(GlyphCache())
        }
        for cell in ribbon.cells[geometry.items.count...] {
            cell.isHidden = true
        }
        ribbon.selectedIndex = nil
        select(selectedIndex, in: ribbon)
        ribbon.plate.isHidden = false
    }

    /// Moves the selection. `nil` leaves it where it is: a finger that leaves the row
    /// dismisses it instead.
    public func selectRibbon(touchID: UInt64, index: Int?) {
        guard let ribbon, ribbon.touchID == touchID, let index else { return }
        select(index, in: ribbon)
    }

    public func dismissRibbon(touchID: UInt64) {
        guard let ribbon, ribbon.touchID == touchID else { return }
        ribbon.touchID = nil
        ribbon.geometry = nil
        ribbon.selectedIndex = nil
        ribbon.plate.isHidden = true
    }

    private func makeRibbon() -> Ribbon {
        let ribbon = Ribbon()
        ribbon.plate.isHidden = true
        ribbon.selection.cornerCurve = .continuous
        ribbon.plate.contentLayer.addSublayer(ribbon.selection)
        addSubview(ribbon.plate)
        self.ribbon = ribbon
        return ribbon
    }

    private func select(_ index: Int, in ribbon: Ribbon) {
        guard let geometry = ribbon.geometry, geometry.cellFrames.indices.contains(index) else { return }
        ribbon.selectedIndex = index
        let origin = geometry.frame.origin
        for (position, item) in geometry.items.enumerated() {
            let cell = geometry.cellFrames[position].offsetBy(dx: -origin.x, dy: -origin.y)
            let isSelected = position == index
            setGlyph(
                ribbon.cells[position], cache: &ribbon.cellCaches[position], item,
                style: YapKeycapTypography.plateStyle(for: item, pointSize: 24),
                in: cell,
                color: isSelected ? palette.selectionLabel : palette.label
            )
            if isSelected {
                let pill = cell.insetBy(dx: 3, dy: 4)
                ribbon.selection.frame = pill
                ribbon.selection.cornerRadius = min(max(geometry.cornerRadius - 4, 6), pill.height / 2)
                ribbon.selection.backgroundColor = palette.selectionFill.cgColor
            }
        }
    }

    // MARK: Lifecycle

    /// Every bubble and the row go away at once: the keyboard is leaving, the field
    /// changed, or the layout jumped under the fingers.
    public func dismissAll() {
        for callout in callouts {
            hide(callout)
        }
        if let ribbon, let touchID = ribbon.touchID {
            dismissRibbon(touchID: touchID)
        }
    }

    /// Drops the pooled plates. They are rebuilt on the next key press.
    public func purge() {
        dismissAll()
        trail?.clear()
        trail?.removeFromSuperlayer()
        trail = nil
        for callout in callouts {
            callout.plate.removeFromSuperview()
        }
        callouts.removeAll()
        ribbon?.plate.removeFromSuperview()
        ribbon = nil
        fontCache.removeAll()
    }

    private func restyle() {
        // The theme or its appearance changed: a trail under a finger changes with it.
        if let trail { dress(trail) }
        for callout in callouts where callout.touchID != nil {
            callout.plate.apply(palette, cornerRadius: callout.cornerRadius, displayScale: displayScale)
            callout.glyph.foregroundColor = palette.label.cgColor
            callout.glyphCache.color = palette.label
        }
        if let ribbon, let geometry = ribbon.geometry, let index = ribbon.selectedIndex {
            ribbon.plate.apply(palette, cornerRadius: geometry.cornerRadius, displayScale: displayScale)
            select(index, in: ribbon)
        }
    }

    // MARK: Glyphs

    private func configure(_ glyph: YapStaticTextLayer) {
        glyph.alignmentMode = .center
        glyph.truncationMode = .none
        glyph.isWrapped = false
    }

    /// The theme's legend font at this size, made once and kept.
    private func cachedFont(pointSize: CGFloat, weight: UIFont.Weight) -> CachedFont {
        let key = FontKey(pointSize: pointSize, weight: weight, design: palette.theme.legendDesign)
        if let existing = fontCache[key] { return existing }
        let font = palette.legendFont(ofSize: pointSize, weight: weight)
        let entry = CachedFont(ctFont: font as CTFont, pointSize: font.pointSize, lineHeight: ceil(font.lineHeight))
        fontCache[key] = entry
        return entry
    }

    private func setGlyph(
        _ layer: YapStaticTextLayer,
        cache: inout GlyphCache,
        _ string: String,
        style: YapKeycapLabelStyle,
        in frame: CGRect,
        color: UIColor
    ) {
        let weight = palette.fontWeight
        let design = palette.theme.legendDesign
        let scale = displayScale
        let font = cachedFont(pointSize: style.pointSize, weight: weight)
        let targetFrame = CGRect(
            x: frame.minX,
            y: (frame.midY - font.lineHeight / 2 + style.baselineOffset).rounded(toScale: scale),
            width: frame.width,
            height: font.lineHeight
        )
        let next = GlyphCache(
            string: string,
            pointSize: style.pointSize,
            weight: weight,
            design: design,
            color: color,
            scale: scale,
            frame: targetFrame
        )
        if layer.isHidden { layer.isHidden = false }
        if cache == next { return }
        if cache.scale != scale { layer.contentsScale = scale }
        if cache.pointSize != style.pointSize || cache.weight != weight || cache.design != design {
            layer.font = font.ctFont
            layer.fontSize = font.pointSize
        }
        if cache.color != color { layer.foregroundColor = color.cgColor }
        if cache.string != string { layer.string = string }
        if cache.frame != targetFrame { layer.frame = targetFrame }
        cache = next
    }
}
