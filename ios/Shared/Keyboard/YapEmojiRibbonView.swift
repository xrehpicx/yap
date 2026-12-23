import QuartzCore
import UIKit
import YapCore

// The user's favourite emoji, rolled out over the bar from under the held emoji key. The finger
// that opened it slides to one and lets go. Staying on one pins it, or takes its pin out.
// `YapEmojiRibbon` knows which is where; this holds the finger and draws it.

// MARK: - The Hold

/// The finger on the emoji key, from the moment it has rested there until it lifts.
@MainActor
final class YapEmojiRibbonHold: NSObject, UIGestureRecognizerDelegate {
    /// How long the key is held before the ribbon rolls out.
    static let holdDelay: TimeInterval = 0.260
    /// Held in one place for this long it is about the field, and not about what to put in it.
    static let fieldDelay: TimeInterval = 0.450

    private let session: YapKeyboardTypingSession
    private weak var surface: UIView?
    private let palette: () -> YapKeyboardSurfacePalette
    private(set) var view: YapEmojiRibbonView?
    private var landedAt: TimeInterval = 0

    /// - Parameters:
    ///   - bar: the view with the emoji key in it: a held finger is taken from its buttons.
    ///   - surface: what the ribbon is laid over. Its points are the keyboard's.
    init(session: YapKeyboardTypingSession, bar: UIView, surface: UIView, palette: @escaping () -> YapKeyboardSurfacePalette) {
        self.session = session
        self.surface = surface
        self.palette = palette
        super.init()
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed))
        press.minimumPressDuration = Self.holdDelay
        press.delegate = self
        bar.addGestureRecognizer(press)
    }

    /// The finger is on the emoji key, and the key is one: with a drawer open it puts the letters
    /// back, and while an emoji is looked for it is not there.
    func takes(_ point: CGPoint) -> Bool {
        let key = session.barEmojiFrame
        return !key.isNull && key.contains(point) && session.field.allowsDrawers && session.drawers.open == nil
            && !session.isSearchingEmoji
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let surface, takes(touch.location(in: surface)) else { return false }
        landed(at: touch.timestamp)
        return true
    }

    /// The key is a button of SwiftUI's, whose own recognizer has the finger from the moment it
    /// lands: without this the hold would never begin. A pull on the bar, and a swipe on the page
    /// the keyboard is on, are still the one or the other.
    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        guard let bar = recognizer.view, let view = other.view, view.isDescendant(of: bar) else { return false }
        return !(other is UIPanGestureRecognizer)
    }

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        guard let surface else { return }
        let point = press.location(in: surface), now = YapKeyboardTypingSession.now()
        switch press.state {
        case .began: began(at: point, time: now)
        case .changed: moved(to: point, time: now)
        case .ended: lifted(time: now)
        default: cancel()
        }
    }

    // MARK: The finger

    /// It is down, and may yet be a tap. What the ribbon will show is read meanwhile.
    func landed(at time: TimeInterval) {
        landedAt = time
        session.drawers.prepareRibbon()
    }

    func began(at point: CGPoint, time: TimeInterval) {
        guard let surface, takes(point) else { return }
        let insets = session.barInsets, key = session.barEmojiFrame
        let row = CGRect(x: insets.left, y: key.minY, width: surface.bounds.width - insets.left - insets.right, height: key.height)
        let ribbon = session.drawers.ribbon(over: row, key: key.midX, openedAt: landedAt)
        session.isEmojiKeyHeld = true
        let made = view ?? YapEmojiRibbonView()
        view = made
        if surface.subviews.last !== made { surface.addSubview(made) }
        made.onPin = { [weak self] emoji, isPinned in self?.pin(emoji, isPinned) }
        made.begin(ribbon, tone: session.drawers.recents.preferredSkinTone, look: YapEmojiRibbonView.Look(palette()), at: time)
        session.feedback.ribbonOpened()
    }

    func moved(to point: CGPoint, time: TimeInterval) {
        guard let view, view.isHeld else { return }
        if view.move(to: point, at: time) { session.feedback.selectionChanged(now: time) }
    }

    func lifted(time: TimeInterval) {
        guard let view, view.isHeld else { return }
        switch view.lift(at: time) {
        case .type(let emoji):
            session.feedback.keyDown(.character)
            session.typeEmoji(emoji)
        case .key(let held):
            if held < Self.fieldDelay || !session.isDeckActive {
                session.feedback.tap()
                session.drawers.show(.emoji)
            } else {
                session.studio.toggle(.fieldProfile)
            }
        case .nothing:
            break
        }
        letGo()
    }

    /// The finger was taken away, or the keyboard is going. Nothing is typed.
    func cancel() {
        guard let view, view.isHeld else { return }
        view.cancel()
        letGo()
    }

    private func letGo() {
        session.drawers.endRibbon()
        // The key itself hears of the same lift, if at all, in this turn of the run loop.
        DispatchQueue.main.async { [session] in session.isEmojiKeyHeld = false }
    }

    private func pin(_ emoji: YapEmoji, _ isPinned: Bool) {
        guard session.drawers.setPinned(isPinned, emoji) else { return cancel() }
        session.feedback.pinChanged(isPinned)
    }
}

// MARK: - The Strip

/// The ribbon itself: one view the size of the bar, drawn again only while something in it moves.
@MainActor
final class YapEmojiRibbonView: UIView {
    struct Look: Equatable {
        var strip: UIColor
        var symbol: UIColor
        var accent: UIColor
        var reduceMotion: Bool

        init(_ palette: YapKeyboardSurfacePalette) {
            strip = palette.plateFill
            symbol = palette.label
            accent = UIColor(palette.theme.accent)
            reduceMotion = palette.accessibility.reduceMotion
        }
    }

    /// An emoji was pinned, or its pin came out.
    var onPin: ((YapEmoji, Bool) -> Void)?

    /// `nil` once the finger has lifted and all of it is gone again.
    private(set) var ribbon: YapEmojiRibbon?
    private(set) var isHeld = false
    private var tone = YapEmojiSkinTone.standard
    private var look: Look?
    private var beganAt: TimeInterval = 0
    /// When it was let go of, and the one that is on its way into the text.
    private var leftAt: TimeInterval?
    private var picked: Int?
    private var link: CADisplayLink?

    /// Under the bar, for the big one.
    private static let overhang: CGFloat = 26
    /// How big the one under the finger gets.
    private static let risen: CGFloat = 1.75
    private static let chip: CGFloat = 18
    private static let rollOut: TimeInterval = 0.5
    private static let font = UIFont.systemFont(ofSize: 27)

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit { link?.invalidate() }

    // MARK: What it is told

    func begin(_ ribbon: YapEmojiRibbon, tone: YapEmojiSkinTone, look: Look, at time: TimeInterval) {
        self.ribbon = ribbon
        self.tone = tone
        self.look = look
        isHeld = true
        beganAt = time
        leftAt = nil
        picked = nil
        frame = CGRect(
            x: ribbon.row.minX, y: ribbon.row.minY, width: ribbon.row.width, height: ribbon.row.height + Self.overhang
        )
        isHidden = false
        start()
        setNeedsDisplay()
    }

    /// Whether the finger is on another one now.
    func move(to point: CGPoint, at time: TimeInterval) -> Bool {
        let changed = ribbon?.move(to: point, at: time) ?? false
        // It may be on one for long enough to pin it.
        if changed { start() }
        setNeedsDisplay()
        return changed
    }

    func lift(at time: TimeInterval) -> YapEmojiRibbon.Outcome {
        let outcome = ribbon?.lifted(at: time) ?? .nothing
        if case .type = outcome { picked = ribbon?.slot }
        leave(at: time)
        return outcome
    }

    func cancel() { leave(at: CACurrentMediaTime()) }

    private func leave(at time: TimeInterval) {
        guard isHeld else { return }
        isHeld = false
        leftAt = time
        guard look?.reduceMotion != true, window != nil else { return end() }
        start()
    }

    private func end() {
        link?.invalidate()
        link = nil
        ribbon = nil
        isHidden = true
    }

    // MARK: Moving

    private final class Ticker: NSObject {
        weak var view: YapEmojiRibbonView?
        @MainActor @objc func tick() { view?.tick(at: CACurrentMediaTime()) }
    }

    private func start() {
        guard link == nil, window != nil else { return }
        let ticker = Ticker()
        ticker.view = self
        let link = CADisplayLink(target: ticker, selector: #selector(Ticker.tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private var leaveTime: TimeInterval { picked == nil ? 0.150 : 0.240 }

    func tick(at time: TimeInterval) {
        setNeedsDisplay()
        if let leftAt {
            if time - leftAt >= leaveTime { end() }
            return
        }
        if let change = ribbon?.pin(at: time) { onPin?(change.emoji, change.isPinned) }
        guard isHeld, time - beganAt >= Self.rollOut, ribbon?.pinsAt == nil else { return }
        link?.invalidate()
        link = nil
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        isHeld = false
        end()
    }

    // MARK: Drawing

    /// A spring let go of at 0, on its way to 1.
    private static func spring(_ time: TimeInterval, damping: Double, stiffness: Double) -> CGFloat {
        guard time > 0 else { return 0 }
        let omega = stiffness.squareRoot(), swing = omega * (1 - damping * damping).squareRoot()
        return CGFloat(1 - exp(-damping * omega * time) * (cos(swing * time) + damping * omega / swing * sin(swing * time)))
    }

    override func draw(_ rect: CGRect) {
        guard let ribbon, let look, let context = UIGraphicsGetCurrentContext() else { return }
        let now = CACurrentMediaTime(), age = look.reduceMotion ? 1 : now - beganAt
        let leave = CGFloat(leftAt.map { min(max((now - $0) / leaveTime, 0), 1) } ?? 0)
        let count = ribbon.emoji.count, width = bounds.width, slot = width / CGFloat(count)
        let height = ribbon.row.height, middle = height / 2, home = slot * (CGFloat(ribbon.anchor) + 0.5)
        func between(_ a: CGFloat, _ b: CGFloat, _ share: CGFloat) -> CGFloat { a + (b - a) * share }

        // The strip, out from under the key and back into it.
        let reach = Self.spring(age, damping: 0.72, stiffness: 520) * (1 - leave)
        let from = max(between(home - slot / 2, 0, reach), 0), to = min(between(home + slot / 2, width, reach), width)
        let tall = min(height, 48)
        context.setAlpha(1 - leave * leave)
        look.strip.setFill()
        UIBezierPath(roundedRect: CGRect(x: from, y: middle - tall / 2, width: to - from, height: tall), cornerRadius: tall / 2).fill()

        let land = CGFloat(min(age / 0.360, 1))
        let wave = ribbon.slot == nil ? 0 : Self.spring(age, damping: 0.6, stiffness: 700) * (1 - leave)
        let finger = ribbon.finger - ribbon.row.minX
        // As high as there is room for: on a bar at the top of the screen, that is a little down.
        let lift = min(46, middle - Self.chip * Self.risen - 1)

        func draw(_ place: Int) {
            let rest = slot * (CGFloat(place) + 0.5), isKey = place == ribbon.anchor
            // One after another, each a touch too big at first.
            let p = look.reduceMotion ? 1 : min(max((land - CGFloat(abs(place - ribbon.anchor)) * 0.055) / 0.5, 0), 1)
            let grown = 1 + 2.4 * pow(p - 1, 3) + 1.4 * pow(p - 1, 2)
            let away = (rest - finger) / slot
            // The key stays where it is. Only emoji rise.
            let near = isKey ? 0 : wave * exp(-away * away * 0.95)
            let isFlying = place == picked
            let push = isKey || look.reduceMotion ? 0 : wave * slot * 0.42 * away * exp(-away * away * 0.5)
            let side = Self.chip * (0.6 + (Self.risen - 0.6) * near)
            let x = min(max(between(home, rest, grown) + push + (isFlying ? 0 : (home - rest) * leave * 0.6), side), width - side)
            let y = middle - lift * near - (isFlying ? 26 * leave : 0)
            let size = (0.3 + 0.7 * grown) * (1 + (Self.risen - 1) * near) * (isFlying ? 1 : 1 - 0.7 * leave)
            let alpha = (isFlying ? 1 - pow(leave, 3) : 1 - leave) * min(p * 3, 1)
            guard alpha > 0, size > 0 else { return }

            context.saveGState()
            context.translateBy(x: x, y: y)
            context.scaleBy(x: size, y: size)
            context.setAlpha(alpha)
            if let emoji = ribbon.emoji[place] {
                if near > 0.3 { context.setShadow(offset: CGSize(width: 0, height: 3), blur: 8, color: UIColor.black.withAlphaComponent(0.34 * near).cgColor) }
                let text = emoji.applying(tone) as NSString, look = [NSAttributedString.Key.font: Self.font]
                let box = text.size(withAttributes: look)
                text.draw(at: CGPoint(x: -box.width / 2, y: -box.height / 2), withAttributes: look)
                context.setShadow(offset: .zero, blur: 0, color: nil)
                drawPin(on: emoji, isUnderFinger: place == ribbon.slot && !isFlying, top: -y / size, alpha: alpha, at: now, in: context)
            } else if isKey {
                drawSymbol("face.smiling", side: 22, color: place == ribbon.slot ? look.accent : look.symbol, center: .zero)
            }
            context.restoreGState()
        }

        /// Stay on one and a pin comes down onto it, or lifts off. Never from over `top`, where
        /// the keyboard ends.
        func drawPin(on emoji: YapEmoji, isUnderFinger: Bool, top: CGFloat, alpha: CGFloat, at time: TimeInterval, in context: CGContext) {
            let fall = isUnderFinger ? CGFloat(ribbon.pinning(at: time)) : 0
            let down = ribbon.pinned.contains(emoji.character) ? 1 - fall : fall
            guard down > 0 else { return }
            let badge = CGRect(x: 6, y: max(-18 - pow(1 - down, 2) * 15, top + 1), width: 13, height: 13)
            context.setAlpha(alpha * min(down * 1.6, 1))
            look.accent.setFill()
            context.fillEllipse(in: badge)
            drawSymbol("pin.fill", side: 9, color: .white, center: CGPoint(x: badge.midX, y: badge.midY))
        }

        // The one the finger is on goes over its neighbours.
        let top = ribbon.slot ?? picked
        for place in 0..<count where place != top { draw(place) }
        if let top { draw(top) }
    }

    private func drawSymbol(_ name: String, side: CGFloat, color: UIColor, center: CGPoint) {
        guard let image = UIImage(systemName: name)?.withTintColor(color, renderingMode: .alwaysOriginal) else { return }
        let scale = side / max(image.size.width, image.size.height, 1)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height))
    }
}
