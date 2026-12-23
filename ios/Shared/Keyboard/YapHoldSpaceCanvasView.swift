import UIKit
import YapCore

// Space, held or slid along, as it is on the screen: `YapDragSurface` is between the deck and
// `YapHoldSpaceCanvasEngine`, and `YapHoldSpaceCanvasView` draws the engine's Lens.

// MARK: - Between the finger and the text

/// Drags from Delete and along Space: tells the Lens where the finger is, does to the text what
/// comes back, and has both drawn over the keys.
///
/// The deck still decides what a finger is, and the typing session still makes every change to
/// the text. With the Lens switched off, or nothing to show in it, the cursor is moved by the
/// plain trackpad and this only draws the strip.
@MainActor
final class YapDragSurface {
    private let session: YapKeyboardTypingSession
    /// What it is all drawn on: over the keys, and never touched.
    private let host: () -> UIView?
    private var engine = YapHoldSpaceCanvasEngine()
    private(set) var state = YapDragAnimationState()
    private var touchID: UInt64?
    private var width: CGFloat = 1
    private var lensView: YapHoldSpaceCanvasView?
    private var strip: YapDragAnimationOverlayView?

    init(session: YapKeyboardTypingSession, host: @escaping () -> UIView?) {
        self.session = session
        self.host = host
    }

    /// A finger is dragging.
    var isActive: Bool { touchID != nil }
    /// The Lens moves the cursor, and not the plain trackpad.
    var movesCursor: Bool { engine.isLive && !engine.isTextHidden }
    var lens: YapHoldSpaceLens { engine.lens }
    var nextDeadline: TimeInterval? { engine.nextDeadline }

    /// The style a drag is drawn in here. In a private field it is always the rule, which has no
    /// text on it.
    private func style(on palette: YapKeyboardSurfacePalette) -> YapDragAnimationStyle {
        session.settings.dragAnimationStyle.effectiveStyle(
            isBlankGlass: palette.theme.themeID.isBlankGlass, isSensitiveField: session.hidesFieldText,
            reduceMotion: palette.accessibility.reduceMotion
        )
    }

    // MARK: Space

    /// Space is the trackpad now, and the session has been told so.
    func spaceBegan(
        _ id: UInt64, at point: CGPoint, snapshot: YapKeyLayoutSnapshot, palette: YapKeyboardSurfacePalette, now: TimeInterval
    ) {
        begin(id, .spaceSlide, at: point, snapshot: snapshot, palette: palette)
        let text = session.holdSpaceSnapshot
        state.setNearby(text)
        if session.settings.holdSpaceLens {
            engine.latch(
                at: point, time: now, snapshot: text, bands: YapHoldSpaceBands(snapshot: snapshot),
                faultLines: session.coordinator.faultLines.candidates
            )
        }
        guard let host = host() else { return }
        if engine.isLive {
            let view = lensView ?? YapHoldSpaceCanvasView()
            lensView = view
            if view.superview !== host { host.addSubview(view) }
            view.frame = host.bounds
            view.begin(engine.lens, snapshot: snapshot, palette: palette)
        }
        // Just over Space, and under the Lens.
        let bottom = snapshot.key(.space)?.visualFrame.minY ?? snapshot.deckBottom
        showStrip(on: host, bottom: bottom - 4, snapshot: snapshot, palette: palette)
    }

    /// The finger is here now, whichever way it went.
    func moved(_ id: UInt64, to point: CGPoint, time: TimeInterval) {
        guard id == touchID else { return }
        state.moveThumb(to: point.x / width)
        if movesCursor {
            perform(engine.moved(to: point, time: time), now: time)
        } else {
            show(moved: 0)
        }
    }

    /// The plain trackpad moved the cursor.
    func cursorMoved(by step: YapTrackpadStep, now: TimeInterval) {
        guard step.graphemeSteps != 0 else { return }
        let detent = state.slid(by: step.graphemeSteps)
        state.setNearby(session.holdSpaceSnapshot)
        if step.firesSelectionHaptic || detent > .character {
            session.feedback.dragSlid(detent, style: state.style, now: now)
        }
        show(moved: step.graphemeSteps)
    }

    /// The Lens waits for a finger to rest on a word.
    func tick(now: TimeInterval) {
        guard let deadline = engine.nextDeadline, deadline <= now + 0.001 else { return }
        perform(engine.tick(now: now), now: now)
    }

    /// - Parameter lifted: the finger lifted, and was not taken away.
    func spaceEnded(_ id: UInt64, lifted: Bool, now: TimeInterval) {
        guard id == touchID else { return }
        if lifted, movesCursor {
            let release = engine.ended(at: now)
            perform(release.effects, now: now)
            if let plan = release.plan {
                if session.holdSpaceEdit(plan, now: now).contains(.ignored) {
                    session.feedback.refused()
                } else if plan.kind == .discard {
                    session.feedback.sweepDeleted()
                } else {
                    session.feedback.canvasCaught()
                }
            }
        }
        end()
    }

    private func perform(_ effects: [YapHoldSpaceEffect], now: TimeInterval) {
        let feedback = session.feedback
        var moved = 0
        for effect in effects {
            switch effect {
            case .moveCaret(let count):
                moved = session.holdSpaceMoved(graphemes: count, now: now).trackpadStep?.graphemeSteps ?? 0
                // The text has the last word on where the cursor is.
                if moved != count, engine.isLive { engine.load(session.holdSpaceSnapshot) }
            case .crossed(let gear):
                guard moved != 0 else { break }
                let detent = state.slid(by: moved, crossing: gear)
                state.setNearby(session.holdSpaceSnapshot)
                feedback.dragSlid(detent, style: state.style, now: now)
            case .gearChanged:
                feedback.gearChanged()
            case .needsText:
                let text = session.refreshHoldSpaceSnapshot()
                if !engine.holds(text) { engine.load(text) }
            case .snappedToFault, .gripped, .discardChanged:
                feedback.canvasCaught()
            case .alternateChanged, .slotChanged:
                feedback.selectionChanged(now: now)
            }
        }
        show(moved: moved)
    }

    // MARK: Delete

    func deleteBegan(_ id: UInt64, at point: CGPoint, snapshot: YapKeyLayoutSnapshot, palette: YapKeyboardSurfacePalette) {
        begin(id, .deleteSweep, at: point, snapshot: snapshot, palette: palette)
        guard let host = host() else { return }
        // Over the thumb, which is on Delete's row.
        let row = snapshot.key(.delete)?.visualFrame.minY ?? snapshot.deckBottom
        showStrip(on: host, bottom: row - 6, snapshot: snapshot, palette: palette)
    }

    func textDeleted(by unit: YapDeleteScrubEngine.Unit) {
        // Delete may be swiped where nothing of it is drawn.
        guard state.mode == .deleteSweep else { return session.feedback.sweepDeleted(unit) }
        let detent = state.swept(to: session.coordinator.sweptText, by: unit)
        session.feedback.dragDeleted(detent, style: state.style, restoring: false)
        show(moved: 0)
    }

    func textRestored(by unit: YapDeleteScrubEngine.Unit) {
        guard state.mode == .deleteSweep else { return session.feedback.sweepRestored(unit) }
        let detent = state.swept(to: session.coordinator.sweptText, by: unit)
        session.feedback.dragDeleted(detent, style: state.style, restoring: true)
        show(moved: 0)
    }

    func deleteEnded(_ id: UInt64) {
        if id == touchID { end() }
    }

    // MARK: Showing

    private func begin(
        _ id: UInt64, _ mode: YapDragAnimationState.Mode, at point: CGPoint, snapshot: YapKeyLayoutSnapshot,
        palette: YapKeyboardSurfacePalette
    ) {
        cancel()
        touchID = id
        width = max(snapshot.size.width, 1)
        state.begin(mode, style: style(on: palette), thumb: point.x / width)
    }

    private func showStrip(
        on host: UIView, bottom: CGFloat, snapshot: YapKeyLayoutSnapshot, palette: YapKeyboardSurfacePalette
    ) {
        let view = strip ?? YapDragAnimationOverlayView()
        strip = view
        // Over the Lens's shade, whichever of the two was made first.
        if host.subviews.last !== view { host.addSubview(view) }
        let height = YapDragAnimationOverlayView.height
        view.frame = CGRect(x: 0, y: max(bottom - height, 0), width: host.bounds.width, height: height)
        view.begin(state, look: YapDragAnimationOverlayView.Look(
            isDark: palette.isDark, accent: UIColor(palette.theme.accent), reduceMotion: palette.accessibility.reduceMotion,
            isOpaque: palette.accessibility.reduceTransparency
        ), well: snapshot.key(.delete)?.visualFrame.midX ?? host.bounds.width - 28)
    }

    private func show(moved: Int) {
        guard isActive else { return }
        strip?.update(state)
        if engine.isLive { lensView?.show(engine.lens, moved: moved, travel: state.travel) }
    }

    private func end() {
        touchID = nil
        engine.cancel()
        state.end()
        strip?.end(animated: true)
        lensView?.end(animated: true)
    }

    /// Everything goes at once, and nothing is done to the text.
    func cancel() {
        touchID = nil
        engine.cancel()
        state.end()
        strip?.end(animated: false)
        lensView?.end(animated: false)
    }

    /// Memory is short: the views are made again when they are wanted.
    func purge() {
        guard !isActive else { return }
        strip?.removeFromSuperview()
        lensView?.removeFromSuperview()
        strip = nil
        lensView = nil
    }
}

// MARK: - The Lens

/// A pane of dark glass over the keys with the text round the cursor in it, twice the size it
/// is in the field, under a needle that stays where it is.
///
/// It draws a `YapHoldSpaceLens` and decides nothing. A lens with its text hidden is drawn as a
/// trackpad: a ring and ticks. It never takes a touch, and is not read out: the field itself is.
@MainActor
final class YapHoldSpaceCanvasView: UIView {
    private let scrim = YapStaticLayer()
    private let panel = UIView()
    private let line = YapLensLineView()
    private let needle = YapStaticLayer()
    private let gears = YapLensGearView()
    private let fan = YapLensFanView()
    private let tile = YapLensTileView()
    private let rim = UILabel()

    private(set) var lens = YapHoldSpaceLens()
    private var reduceMotion = false
    private static let warm = UIColor(red: 1, green: 0.66, blue: 0.30, alpha: 1)
    private static let danger = UIColor(red: 0.93, green: 0.30, blue: 0.26, alpha: 1)

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        isHidden = true

        layer.addSublayer(scrim)
        panel.clipsToBounds = true
        panel.layer.cornerCurve = .continuous
        panel.layer.cornerRadius = 18
        panel.layer.borderWidth = 0.75
        panel.addSubview(line)
        panel.layer.addSublayer(needle)
        needle.cornerRadius = 1
        rim.text = "Drag up to delete"
        rim.font = .systemFont(ofSize: 11, weight: .semibold)
        rim.textAlignment = .center
        rim.adjustsFontSizeToFitWidth = true
        rim.minimumScaleFactor = 0.7
        panel.addSubview(rim)
        for view in [panel, gears, fan, tile] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Beginning and ending

    func begin(_ lens: YapHoldSpaceLens, snapshot: YapKeyLayoutSnapshot, palette: YapKeyboardSurfacePalette) {
        reduceMotion = palette.accessibility.reduceMotion
        paint(palette)
        place(on: snapshot)
        self.lens = YapHoldSpaceLens()
        fan.isHidden = true
        tile.isHidden = true
        rim.isHidden = true
        show(lens, moved: 0, travel: 0)

        layer.removeAllAnimations()
        isHidden = false
        guard !reduceMotion else {
            alpha = 1
            return
        }
        alpha = 0
        panel.transform = CGAffineTransform(scaleX: 0.97, y: 0.94)
        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.alpha = 1
            self.panel.transform = .identity
        }
    }

    func end(animated: Bool) {
        // The text is let go of as the finger lifts: what fades is a picture.
        lens = YapHoldSpaceLens()
        guard animated, !reduceMotion, !isHidden else {
            layer.removeAllAnimations()
            return clear()
        }
        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
            self.alpha = 0
        } completion: { finished in
            if finished { self.clear() }
        }
    }

    private func clear() {
        isHidden = true
        line.clear()
        fan.clear()
        tile.show(nil)
    }

    private func paint(_ palette: YapKeyboardSurfacePalette) {
        let isBlank = palette.theme.themeID.isBlankGlass
        let isSolid = palette.accessibility.reduceTransparency || palette.accessibility.increaseContrast
        let accent = UIColor(palette.theme.accent)
        scrim.backgroundColor = UIColor(white: 0, alpha: isBlank ? 0.30 : 0.46).cgColor
        let glass = isBlank ? UIColor(white: 0.03, alpha: 0.70) : UIColor(red: 0.07, green: 0.075, blue: 0.085, alpha: 0.94)
        panel.backgroundColor = isSolid ? glass.withAlphaComponent(1) : glass
        panel.layer.borderColor = UIColor(white: 1, alpha: isSolid ? 0.5 : isBlank ? 0.30 : 0.16).cgColor
        needle.backgroundColor = accent.cgColor
        line.look = YapLensLineView.Look(accent: accent, warm: Self.warm, glass: glass)
        gears.accent = accent
        fan.accent = accent
        tile.accent = accent
        rim.textColor = UIColor(white: 1, alpha: 0.7)
    }

    /// The Lens takes the rows over Space, less a strip for the drag's own picture and one for
    /// the gears.
    private func place(on snapshot: YapKeyLayoutSnapshot) {
        let deck = snapshot.deckFrame
        let floor = (snapshot.key(.space)?.visualFrame.minY ?? deck.maxY) - 4 - YapDragAnimationOverlayView.height
        let gearHeight: CGFloat = 22
        let left = max(snapshot.request.safeAreaLeft, 0) + 6, right = max(snapshot.request.safeAreaRight, 0) + 6
        let frame = CGRect(
            x: left, y: deck.minY + 4, width: max(deck.width - left - right, 80),
            height: min(max(floor - gearHeight - 8 - deck.minY - 4, 44), 118)
        )
        UIView.performWithoutAnimation {
            scrim.frame = deck
            panel.transform = .identity
            panel.frame = frame
            line.place(in: panel.bounds)
            needle.frame = CGRect(x: frame.width / 2 - 1, y: frame.height * 0.16, width: 2, height: frame.height * 0.68)
            rim.frame = CGRect(x: 0, y: 0, width: frame.width, height: 18)
            gears.frame = CGRect(x: frame.minX, y: frame.maxY + 4, width: frame.width, height: gearHeight)
            // Over the needle, on the bar above the keys.
            fan.frame = CGRect(x: frame.minX, y: frame.minY - 40, width: frame.width, height: 36)
        }
    }

    // MARK: Showing

    /// - Parameters:
    ///   - moved: how far the cursor went since the last one, in grapheme clusters.
    ///   - travel: how far it has gone in all, for the ticks of a lens with no text.
    func show(_ lens: YapHoldSpaceLens, moved: Int, travel: Int) {
        let before = self.lens
        self.lens = lens
        let tileWidth = lens.tile.map { tile.width(for: $0.text, in: line.pointSize, limit: panel.bounds.width * 0.5) }
        line.show(lens, gap: tileWidth, moved: moved, travel: travel, animated: !reduceMotion)
        needle.isHidden = lens.tile != nil || lens.isTextHidden
        gears.show(lens.isTextHidden ? nil : lens.gear)
        fan.show(lens.alternates, selection: lens.selectedAlternate)

        guard lens.tile != before.tile else { return }
        rim.isHidden = lens.tile == nil
        rim.backgroundColor = lens.tile?.isDiscarding == true ? Self.danger : Self.danger.withAlphaComponent(0.22)
        rim.text = lens.tile?.isDiscarding == true ? "Let go to delete" : "Drag up to delete"
        rim.textColor = UIColor(white: 1, alpha: lens.tile?.isDiscarding == true ? 1 : 0.7)
        guard let lifted = lens.tile, let tileWidth else { return tile.show(nil) }
        let isNew = before.tile == nil
        tile.show(lifted.text, pointSize: line.pointSize, danger: lifted.isDiscarding ? Self.danger : nil)
        tile.bounds = CGRect(x: 0, y: 0, width: tileWidth, height: line.pointSize * 1.5)
        let rest = CGPoint(x: panel.frame.midX, y: panel.frame.minY + line.textMiddle - 5)
        let place = lifted.isDiscarding ? CGPoint(x: rest.x, y: panel.frame.minY - 24) : rest
        guard !reduceMotion else {
            tile.center = place
            return
        }
        if isNew {
            tile.center = CGPoint(x: rest.x, y: rest.y + 5)
            tile.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        }
        UIView.animate(
            withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.72, initialSpringVelocity: 0,
            options: [.beginFromCurrentState]
        ) {
            self.tile.center = place
            self.tile.transform = lifted.isDiscarding ? CGAffineTransform(scaleX: 0.78, y: 0.78).rotated(by: -0.04) : .identity
        }
    }
}

/// The line of text itself. Wider than the pane, so that it can run under the needle without
/// showing an end that has not been drawn.
@MainActor
private final class YapLensLineView: UIView {
    struct Look: Equatable {
        var accent: UIColor
        var warm: UIColor
        var glass: UIColor
    }

    var look = Look(accent: .orange, warm: .orange, glass: .black) { didSet { if look != oldValue { setNeedsDisplay() } } }
    private(set) var pointSize: CGFloat = 34
    private(set) var textMiddle: CGFloat = 0
    private var lens = YapHoldSpaceLens()
    private var gap: CGFloat?
    private var travel = 0
    private static let overhang: CGFloat = 140

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func place(in pane: CGRect) {
        layer.removeAllAnimations()
        transform = .identity
        frame = pane.insetBy(dx: -Self.overhang, dy: 0)
        pointSize = min(max(pane.height * 0.36, 20), 34)
        textMiddle = pane.height * 0.52
        setNeedsDisplay()
    }

    func clear() {
        lens = YapHoldSpaceLens()
        gap = nil
        layer.contents = nil
    }

    func show(_ lens: YapHoldSpaceLens, gap: CGFloat?, moved: Int, travel: Int, animated: Bool) {
        guard lens != self.lens || travel != self.travel || gap != self.gap else { return }
        let old = self.lens
        self.lens = lens
        self.gap = gap
        self.travel = travel
        setNeedsDisplay()
        guard animated, !old.isTextHidden, !lens.isTextHidden else { return }
        if lens.tile != nil {
            guard old.tile != nil, old.caretOffset != lens.caretOffset || old.text != lens.text else { return }
            // The words part and close round the tile.
            UIView.transition(with: self, duration: 0.14, options: [.transitionCrossDissolve, .beginFromCurrentState]) {
                self.layer.displayIfNeeded()
            }
            return
        }
        let previous = lens.caretOffset - moved
        guard moved != 0, previous >= 0, previous <= lens.text.count else { return }
        let whole = typeset(lens.text)
        // It starts from where it is on the screen, and runs to where it belongs.
        let running = layer.presentation()?.transform.m41 ?? 0
        let shift = offset(of: lens.caretOffset, in: whole) - offset(of: previous, in: whole) + running
        transform = CGAffineTransform(translationX: min(max(shift, -Self.overhang), Self.overhang), y: 0)
        UIView.animate(withDuration: 0.13, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.transform = .identity
        }
    }

    // MARK: Drawing

    private struct Typeset {
        var text: String
        var line: CTLine
        var width: CGFloat
    }

    private func typeset(_ text: String, color: (Range<Int>) -> UIColor = { _ in .white }) -> Typeset {
        let string = NSMutableAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: pointSize, weight: .medium), .foregroundColor: color(0..<text.count)
        ])
        return typeset(string, text)
    }

    private func typeset(_ string: NSAttributedString, _ text: String) -> Typeset {
        let line = CTLineCreateWithAttributedString(string)
        return Typeset(text: text, line: line, width: CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    private func utf16(_ offset: Int, in text: String) -> Int {
        text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex)?.utf16Offset(in: text) ?? text.utf16.count
    }

    private func offset(of place: Int, in set: Typeset) -> CGFloat {
        CTLineGetOffsetForStringIndex(set.line, utf16(place, in: set.text), nil)
    }

    private func draw(_ set: Typeset, at x: CGFloat, _ context: CGContext) {
        let font = UIFont.systemFont(ofSize: pointSize, weight: .medium)
        context.saveGState()
        context.textMatrix = .identity
        context.translateBy(x: x, y: textMiddle + font.capHeight / 2)
        context.scaleBy(x: 1, y: -1)
        context.textPosition = .zero
        CTLineDraw(set.line, context)
        context.restoreGState()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        if lens.isTextHidden {
            trackpad(context)
        } else if let gap {
            parted(by: gap, context)
        } else {
            sentence(context)
        }
        fadeEnds(context)
    }

    private func sentence(_ context: CGContext) {
        let text = lens.text
        let string = NSMutableAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: pointSize, weight: .medium), .foregroundColor: UIColor(white: 1, alpha: 0.62)
        ])
        func range(_ graphemes: Range<Int>) -> NSRange {
            let low = utf16(graphemes.lowerBound, in: text), high = utf16(graphemes.upperBound, in: text)
            return NSRange(location: low, length: high - low)
        }
        if let unit = lens.unit { string.addAttribute(.foregroundColor, value: UIColor.white, range: range(unit)) }
        for mark in lens.marks {
            string.addAttribute(.foregroundColor, value: look.warm.withAlphaComponent(mark.isSnapped ? 1 : 0.92), range: range(mark.range))
        }
        let set = typeset(string, text)
        let start = bounds.midX - offset(of: lens.caretOffset, in: set)
        let font = UIFont.systemFont(ofSize: pointSize, weight: .medium)
        let foot = textMiddle + font.capHeight / 2 + 6

        for mark in lens.marks {
            let low = start + offset(of: mark.range.lowerBound, in: set), high = start + offset(of: mark.range.upperBound, in: set)
            // A warmth under the word, stronger for one with something to put in its place.
            let glow = CGRect(x: low - 5, y: foot - 5, width: high - low + 10, height: 7)
            let strength: CGFloat = mark.isSnapped ? 0.75 : mark.reason == .offRhythm ? 0.22 : 0.42
            context.saveGState()
            context.setShadow(offset: .zero, blur: 14, color: look.warm.withAlphaComponent(strength).cgColor)
            look.warm.withAlphaComponent(strength * 0.7).setFill()
            UIBezierPath(roundedRect: glow, cornerRadius: 3.5).fill()
            context.restoreGState()
        }
        draw(set, at: start, context)
        if let unit = lens.unit {
            let low = start + offset(of: unit.lowerBound, in: set), high = start + offset(of: unit.upperBound, in: set)
            look.accent.setFill()
            UIBezierPath(roundedRect: CGRect(x: low, y: foot, width: max(high - low, 4), height: 2.5), cornerRadius: 1.25).fill()
        }
    }

    /// The text without the tile, open where the tile would go in.
    private func parted(by gap: CGFloat, _ context: CGContext) {
        let color = UIColor(white: 1, alpha: 0.62)
        let before = typeset(String(lens.text.prefix(lens.caretOffset))) { _ in color }
        let after = typeset(String(lens.text.dropFirst(lens.caretOffset))) { _ in color }
        let half = gap / 2 + 9
        draw(before, at: bounds.midX - half - before.width, context)
        draw(after, at: bounds.midX + half, context)
    }

    /// A private field, or one that says nothing: where the finger has gone, and no more.
    private func trackpad(_ context: CGContext) {
        let middle = CGPoint(x: bounds.midX, y: bounds.midY)
        let pitch: CGFloat = 14
        let run = (CGFloat(-travel) * 6).truncatingRemainder(dividingBy: pitch)
        for index in -16...16 where abs(index) > 1 {
            let x = middle.x + CGFloat(index) * pitch + run
            let fade = 1 - min(abs(x - middle.x) / (17 * pitch), 1)
            UIColor(white: 1, alpha: 0.42 * fade).setFill()
            UIBezierPath(roundedRect: CGRect(x: x - 0.75, y: middle.y - 6, width: 1.5, height: 12), cornerRadius: 0.75).fill()
        }
        look.accent.setStroke()
        let ring = UIBezierPath(arcCenter: middle, radius: 12, startAngle: 0, endAngle: 2 * .pi, clockwise: true)
        ring.lineWidth = 2
        ring.stroke()
        look.accent.setFill()
        UIBezierPath(arcCenter: middle, radius: 3, startAngle: 0, endAngle: 2 * .pi, clockwise: true).fill()
    }

    /// The line runs out softly at both sides of the pane.
    private func fadeEnds(_ context: CGContext) {
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [UIColor.black.cgColor, UIColor.black.withAlphaComponent(0).cgColor] as CFArray, locations: nil
        ) else { return }
        let left = Self.overhang, right = bounds.width - Self.overhang
        context.saveGState()
        context.setBlendMode(.destinationOut)
        for (from, to) in [(left, left + 34), (right, right - 34)] {
            let part = CGRect(x: min(from, to), y: 0, width: 34, height: bounds.height)
            context.saveGState()
            context.clip(to: part)
            context.drawLinearGradient(gradient, start: CGPoint(x: from, y: 0), end: CGPoint(x: to, y: 0), options: [])
            context.restoreGState()
        }
        context.restoreGState()
    }
}

/// Which gear the finger is in: how high over Space it is.
@MainActor
private final class YapLensGearView: UIView {
    var accent = UIColor.orange
    private let lamp = YapStaticLayer()
    private var labels: [UILabel] = []
    private var gear: YapHoldSpaceGear?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        lamp.cornerCurve = .continuous
        layer.addSublayer(lamp)
        labels = YapHoldSpaceGear.allCases.map { gear in
            let label = UILabel()
            label.text = gear.title
            label.textAlignment = .center
            label.font = .systemFont(ofSize: 11.5, weight: .semibold)
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.7
            addSubview(label)
            return label
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(_ gear: YapHoldSpaceGear?) {
        guard gear != self.gear || lamp.backgroundColor != accent.withAlphaComponent(0.9).cgColor else { return }
        self.gear = gear
        isHidden = gear == nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let cell = min(bounds.width / CGFloat(max(labels.count, 1)), 72)
        let start = bounds.midX - cell * CGFloat(labels.count) / 2
        lamp.backgroundColor = accent.withAlphaComponent(0.9).cgColor
        // The accent may be a pale one.
        var white: CGFloat = 0
        accent.getWhite(&white, alpha: nil)
        for (index, label) in labels.enumerated() {
            label.frame = CGRect(x: start + cell * CGFloat(index), y: 0, width: cell, height: bounds.height).insetBy(dx: 3, dy: 1)
            let isLit = index == gear?.rawValue
            label.textColor = isLit ? (white > 0.62 ? .black : .white) : UIColor(white: 1, alpha: 0.62)
            if isLit {
                lamp.frame = label.frame
                lamp.cornerRadius = label.frame.height / 2
            }
        }
    }
}

/// What a doubtful word could have been, over the needle.
@MainActor
private final class YapLensFanView: UIView {
    var accent = UIColor.orange
    private var chips: [UILabel] = []
    private var words: [String] = []

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clear() {
        words = []
        chips.forEach { $0.text = nil }
        isHidden = true
    }

    func show(_ words: [String], selection: Int?) {
        isHidden = words.isEmpty
        guard !words.isEmpty else {
            if !self.words.isEmpty { clear() }
            return
        }
        while chips.count < words.count {
            let chip = UILabel()
            chip.textAlignment = .center
            chip.font = .systemFont(ofSize: 16, weight: .semibold)
            chip.adjustsFontSizeToFitWidth = true
            chip.minimumScaleFactor = 0.6
            chip.layer.cornerCurve = .continuous
            chip.layer.cornerRadius = 12
            chip.layer.masksToBounds = true
            chip.layer.borderWidth = 0.75
            addSubview(chip)
            chips.append(chip)
        }
        let limit = (bounds.width - 12) / CGFloat(words.count) - 6
        var widths: [CGFloat] = []
        for (index, chip) in chips.enumerated() {
            chip.isHidden = index >= words.count
            guard index < words.count else { continue }
            chip.text = words[index]
            widths.append(min(max(chip.intrinsicContentSize.width + 24, 58), limit))
            let isPicked = index == selection
            chip.backgroundColor = isPicked ? accent : UIColor(red: 0.12, green: 0.125, blue: 0.14, alpha: 1)
            chip.layer.borderColor = UIColor(white: 1, alpha: isPicked ? 0.6 : 0.2).cgColor
            var white: CGFloat = 0
            accent.getWhite(&white, alpha: nil)
            chip.textColor = isPicked && white > 0.62 ? .black : .white
        }
        var x = bounds.midX - (widths.reduce(0, +) + CGFloat(words.count - 1) * 6) / 2
        for (index, width) in widths.enumerated() {
            // The outer two hang a little lower, as a fan's do.
            let drop: CGFloat = words.count == 3 && index != 1 ? 3 : 0
            chips[index].frame = CGRect(x: x, y: drop, width: width, height: 32)
            x += width + 6
        }
        self.words = words
    }
}

/// A word, clause or sentence that has been lifted out of the text.
@MainActor
private final class YapLensTileView: UIView {
    var accent = UIColor.orange
    private let label = UILabel()

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isHidden = true
        layer.cornerCurve = .continuous
        layer.cornerRadius = 11
        layer.borderWidth = 1.25
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.55
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 6)
        label.textAlignment = .center
        label.textColor = .white
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func width(for text: String, in pointSize: CGFloat, limit: CGFloat) -> CGFloat {
        let font = UIFont.systemFont(ofSize: pointSize, weight: .semibold)
        return min((text as NSString).size(withAttributes: [.font: font]).width + 22, limit)
    }

    func show(_ text: String?, pointSize: CGFloat = 30, danger: UIColor? = nil) {
        isHidden = text == nil
        label.text = text
        guard text != nil else {
            layer.removeAllAnimations()
            transform = .identity
            return
        }
        label.font = .systemFont(ofSize: pointSize, weight: .semibold)
        backgroundColor = danger ?? UIColor(red: 0.20, green: 0.21, blue: 0.235, alpha: 1)
        layer.borderColor = (danger == nil ? accent : UIColor.white).withAlphaComponent(0.8).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: 9, dy: 0)
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 11).cgPath
    }
}
