import UIKit
import YapCore

/// The strip over the keys while a finger drags left from Delete or slides along Space: a reel
/// of tape, a steel rule, a pane of frosted glass or beads on a rail (`YapDragAnimationStyle`).
///
/// It draws `YapDragAnimationState` and decides nothing. A state for a private field has no text
/// in it, and the rule draws none whatever it is given. One small view, drawn again only while
/// something in it moves: the display link stops as soon as the drawing has caught up with the
/// finger. It never takes a touch.
@MainActor
final class YapDragAnimationOverlayView: UIView {
    /// The strip's colors, from the theme.
    struct Look: Equatable {
        var isDark: Bool
        var accent: UIColor
        var reduceMotion: Bool
        var isOpaque: Bool
    }

    static let height: CGFloat = 34

    private(set) var state = YapDragAnimationState()
    private var look = Look(isDark: true, accent: .orange, reduceMotion: false, isOpaque: false)
    /// Where the words go: Delete's middle, across the strip.
    private var well: CGFloat = 0
    /// What is drawn runs after what is, and these are how far it has come.
    private var shownTravel: CGFloat = 0
    private var shownWords: CGFloat = 0
    private var shownThumb: CGFloat = 0
    private var link: CADisplayLink?

    private static let pitch = YapHoldSpaceGear.character.pointsPerStep
    private static let brass = UIColor(red: 0.86, green: 0.67, blue: 0.33, alpha: 1)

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

    // MARK: What it is told

    /// - Parameter well: where Delete is, across this view.
    func begin(_ state: YapDragAnimationState, look: Look, well: CGFloat) {
        self.state = state
        self.look = look
        self.well = well
        shownTravel = CGFloat(state.travel)
        shownWords = CGFloat(state.deleted.count)
        shownThumb = state.thumb
        layer.removeAllAnimations()
        alpha = 1
        isHidden = false
        setNeedsDisplay()
    }

    func update(_ state: YapDragAnimationState) {
        guard state != self.state else { return }
        self.state = state
        guard !look.reduceMotion else {
            settle()
            return setNeedsDisplay()
        }
        guard link == nil, window != nil else { return setNeedsDisplay() }
        let link = CADisplayLink(target: YapDragLinkTarget(self), selector: #selector(YapDragLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func end(animated: Bool) {
        stopLink()
        // The words are let go of now. What is on the screen is only a picture that fades.
        state.end()
        guard animated, !look.reduceMotion, !isHidden else {
            layer.removeAllAnimations()
            isHidden = true
            layer.contents = nil
            return
        }
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.alpha = 0
        } completion: { finished in
            guard finished, !self.state.isActive else { return }
            self.isHidden = true
            self.layer.contents = nil
        }
    }

    private func settle() {
        shownTravel = CGFloat(state.travel)
        shownWords = CGFloat(state.deleted.count)
        shownThumb = state.thumb
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        // At the end of a sentence it runs on a little slower: the drawing leans on the seam.
        let rate = state.isAtSentenceSeam ? 11.0 : 22.0
        let share = CGFloat(1 - exp(-rate * min(link.targetTimestamp - link.timestamp, 0.05)))
        func approach(_ shown: inout CGFloat, _ target: CGFloat, within slack: CGFloat) -> Bool {
            let gap = target - shown
            guard abs(gap) > slack else {
                shown = target
                return true
            }
            shown += gap * share
            return false
        }
        let isDone = [
            approach(&shownTravel, CGFloat(state.travel), within: 0.02),
            approach(&shownWords, CGFloat(state.deleted.count), within: 0.01),
            approach(&shownThumb, state.thumb, within: 0.0005)
        ].allSatisfy { $0 }
        setNeedsDisplay()
        if isDone || window == nil { stopLink() }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopLink() }
    }

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        guard let mode = state.mode, let context = UIGraphicsGetCurrentContext(), bounds.width > 40 else { return }
        let strip = bounds.insetBy(dx: 6, dy: 2)
        switch (state.style, mode) {
        case (.spool, .deleteSweep): spoolDelete(in: strip, context)
        case (.spool, .spaceSlide): spoolSlide(in: strip, context)
        case (.rule, _): rule(in: strip, context, isDelete: mode == .deleteSweep)
        case (.frost, .deleteSweep): frostDelete(in: strip, context)
        case (.frost, .spaceSlide): frostSlide(in: strip, context)
        case (.beads, .deleteSweep): beadsDelete(in: strip, context)
        case (.beads, .spaceSlide): beadsSlide(in: strip, context)
        }
    }

    private var thumbX: CGFloat { bounds.width * shownThumb }
    /// Where Delete's drag has come to: never right of the well.
    private var frontX: CGFloat { min(thumbX, well - 24) }
    private var ink: UIColor { look.isDark ? .white : .black }
    /// How far the newest word is on its way: 1 when it has arrived.
    private var arrival: CGFloat { min(max(1 - (CGFloat(state.deleted.count) - shownWords), 0), 1) }

    private func fill(_ path: UIBezierPath, _ color: UIColor) {
        color.setFill()
        path.fill()
    }

    private func gradient(_ colors: [UIColor], in rect: CGRect, clippedTo path: UIBezierPath, _ context: CGContext) {
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray, locations: nil
        ) else { return }
        context.saveGState()
        path.addClip()
        context.drawLinearGradient(
            gradient, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY), options: []
        )
        context.restoreGState()
    }

    private static func printed(_ word: String) -> String {
        word.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: Spool

    private var tapeBrown: UIColor { UIColor(red: 0.26, green: 0.19, blue: 0.15, alpha: look.isOpaque ? 1 : 0.95) }

    private func tape(_ rect: CGRect, _ context: CGContext) {
        let ribbon = UIBezierPath(roundedRect: rect, cornerRadius: 2)
        gradient([tapeBrown.withAlphaComponent(0.88), tapeBrown, tapeBrown.withAlphaComponent(0.9)], in: rect, clippedTo: ribbon, context)
        UIColor.white.withAlphaComponent(0.16).setFill()
        UIRectFillUsingBlendMode(CGRect(x: rect.minX, y: rect.minY + 1.5, width: rect.width, height: 0.75), .normal)
    }

    private func spoolDelete(in strip: CGRect, _ context: CGContext) {
        let ribbon = CGRect(x: frontX, y: strip.midY - 10, width: max(well - frontX, 0), height: 20)
        tape(ribbon, context)

        // The newest word is at the thumb, and pushes the others on toward the reel.
        let font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .medium)
        context.saveGState()
        UIBezierPath(rect: ribbon.insetBy(dx: 3, dy: 0)).addClip()
        var x = ribbon.minX + 10
        for (age, word) in state.deleted.reversed().enumerated() {
            guard x < ribbon.maxX, let text = word.text else { break }
            let label = Self.printed(text) as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: UIColor(white: 1, alpha: age == 0 ? 0.35 + 0.6 * arrival : 0.8)
            ]
            let width = label.size(withAttributes: attributes).width
            if age == 0 { x -= (1 - arrival) * (width + 14) }
            label.draw(at: CGPoint(x: x, y: ribbon.midY - font.lineHeight / 2), withAttributes: attributes)
            x += width + 6
            let mark = CGRect(x: x, y: ribbon.minY + 4, width: word.endsSentence ? 2 : 1, height: ribbon.height - 8)
            fill(UIBezierPath(rect: mark), word.endsSentence ? look.accent : UIColor(white: 1, alpha: 0.3))
            x += 8
        }
        context.restoreGState()

        // The reel, fuller with every word.
        let center = CGPoint(x: well, y: strip.midY)
        let wound = 9 + min(sqrt(max(shownWords, 0)) * 2.4, 6)
        fill(UIBezierPath(arcCenter: center, radius: wound, startAngle: 0, endAngle: 2 * .pi, clockwise: true), tapeBrown)
        fill(
            UIBezierPath(arcCenter: center, radius: 6.5, startAngle: 0, endAngle: 2 * .pi, clockwise: true),
            UIColor(white: 0.88, alpha: 1)
        )
        let spokes = UIBezierPath()
        for spoke in 0..<3 {
            let angle = shownTravel * 0.32 + CGFloat(spoke) * 2 * .pi / 3
            spokes.move(to: center)
            spokes.addLine(to: CGPoint(x: center.x + 6 * cos(angle), y: center.y + 6 * sin(angle)))
        }
        spokes.lineWidth = 1.75
        tapeBrown.setStroke()
        spokes.stroke()
        needle(at: frontX, in: strip)
    }

    private func needle(at x: CGFloat, in strip: CGRect) {
        fill(UIBezierPath(roundedRect: CGRect(x: x - 1, y: strip.minY, width: 2, height: strip.height), cornerRadius: 1), look.accent)
        let head = UIBezierPath()
        head.move(to: CGPoint(x: x - 4, y: strip.minY))
        head.addLine(to: CGPoint(x: x + 4, y: strip.minY))
        head.addLine(to: CGPoint(x: x, y: strip.minY + 6))
        head.close()
        fill(head, look.accent)
    }

    /// How far the text still has to run to be where the cursor is.
    private var lag: CGFloat { (CGFloat(state.travel) - shownTravel) * Self.pitch }

    private func spoolSlide(in strip: CGRect, _ context: CGContext) {
        let ribbon = CGRect(x: strip.minX, y: strip.midY - 10, width: strip.width, height: 20)
        tape(ribbon, context)
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: UIColor(white: 1, alpha: 0.82), .kern: Self.pitch - font.pointSize * 0.602
        ]
        context.saveGState()
        UIBezierPath(rect: ribbon).addClip()
        for word in state.nearby {
            let x = strip.midX + CGFloat(word.offset) * Self.pitch + lag
            guard x < ribbon.maxX, x + CGFloat(word.count) * Self.pitch > ribbon.minX else { continue }
            if let text = word.text {
                (text as NSString).draw(at: CGPoint(x: x, y: ribbon.midY - font.lineHeight / 2), withAttributes: attributes)
            }
            guard word.endsSentence else { continue }
            let mark = CGRect(x: x + (CGFloat(word.count) + 0.9) * Self.pitch, y: ribbon.minY + 3, width: 2, height: ribbon.height - 6)
            fill(UIBezierPath(rect: mark), look.accent)
        }
        context.restoreGState()
        needle(at: strip.midX, in: strip)
    }

    // MARK: Rule

    /// Ticks and nothing else. It never looks at a word's text.
    private func rule(in strip: CGRect, _ context: CGContext, isDelete: Bool) {
        let bar = strip.insetBy(dx: 0, dy: 2)
        let steel = UIBezierPath(roundedRect: bar, cornerRadius: 3)
        gradient(
            [UIColor(white: 0.90, alpha: 1), UIColor(white: 0.74, alpha: 1), UIColor(white: 0.82, alpha: 1)],
            in: bar, clippedTo: steel, context
        )
        context.saveGState()
        steel.addClip()
        let engraved = UIColor(white: 0.12, alpha: 1), faint = UIColor(white: 0.12, alpha: 0.34)
        func tick(_ x: CGFloat, _ length: CGFloat, _ color: UIColor, width: CGFloat = 1) {
            fill(UIBezierPath(rect: CGRect(x: x - width / 2, y: bar.minY, width: width, height: length)), color)
        }
        if isDelete {
            let pitch: CGFloat = 5
            let gone = max(shownTravel, 0)
            for index in 0...Int(max(well - bar.minX, 0) / pitch) {
                tick(well - CGFloat(index) * pitch, bar.height * 0.3, CGFloat(index) < gone ? engraved : faint)
            }
            // A long tick where each word that went began.
            var edge = 0
            for word in state.deleted {
                edge += word.count
                guard CGFloat(edge) <= gone + 0.5 else { break }
                tick(well - CGFloat(edge) * pitch, bar.height * (word.endsSentence ? 0.85 : 0.6), engraved, width: word.endsSentence ? 2 : 1.25)
            }
        } else {
            let offset = (-shownTravel * Self.pitch).truncatingRemainder(dividingBy: Self.pitch)
            for index in -Int(bar.width / Self.pitch / 2) - 1...Int(bar.width / Self.pitch / 2) + 1 {
                tick(bar.midX + CGFloat(index) * Self.pitch + offset, bar.height * 0.3, faint.withAlphaComponent(0.6))
            }
            for word in state.nearby {
                let x = bar.midX + CGFloat(word.offset + word.count) * Self.pitch + lag
                guard bar.minX < x, x < bar.maxX else { continue }
                tick(x, bar.height * (word.endsSentence ? 0.85 : 0.6), engraved, width: word.endsSentence ? 2 : 1.25)
            }
            fill(UIBezierPath(rect: CGRect(x: bar.midX - 0.75, y: bar.minY, width: 1.5, height: bar.height)), look.accent)
        }
        // Light raking over the steel, under the thumb.
        if let light = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [UIColor(white: 1, alpha: 0.55).cgColor, UIColor(white: 1, alpha: 0).cgColor] as CFArray, locations: nil
        ) {
            context.drawRadialGradient(
                light, startCenter: CGPoint(x: thumbX, y: bar.midY), startRadius: 0,
                endCenter: CGPoint(x: thumbX, y: bar.midY), endRadius: 46, options: []
            )
        }
        context.restoreGState()
        UIColor(white: 0, alpha: 0.35).setStroke()
        steel.lineWidth = 0.5
        steel.stroke()
    }

    // MARK: Frost

    /// The pane, with what the thumb wiped left clear.
    private func pane(in strip: CGRect, clearing clear: CGRect, _ context: CGContext) {
        context.saveGState()
        let glass = UIBezierPath(roundedRect: strip, cornerRadius: strip.height / 2)
        // Through the clear part one sees into the pane, and not the letters on the keys.
        fill(glass, UIColor(white: look.isDark ? 0.10 : 0.95, alpha: look.isOpaque ? 1 : 0.86))
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        gradient(
            look.isDark
                ? [UIColor(white: 1, alpha: 0.42), UIColor(white: 1, alpha: 0.26)]
                : [UIColor(red: 0.74, green: 0.80, blue: 0.87, alpha: 0.95), UIColor(red: 0.82, green: 0.87, blue: 0.92, alpha: 0.9)],
            in: strip, clippedTo: glass, context
        )
        context.setBlendMode(.destinationOut)
        // The edge of a wipe is soft.
        for (inset, strength) in [(-4, 0.35), (-1, 0.45), (3, 0.75)] as [(CGFloat, CGFloat)] {
            let wiped = clear.insetBy(dx: inset, dy: inset + 2)
            guard wiped.width > 0, wiped.height > 0 else { continue }
            fill(UIBezierPath(roundedRect: wiped, cornerRadius: wiped.height / 2), UIColor(white: 0, alpha: strength))
        }
        context.endTransparencyLayer()
        context.restoreGState()
        UIColor(white: 1, alpha: look.isDark ? 0.35 : 0.8).setStroke()
        glass.lineWidth = 0.5
        glass.stroke()
    }

    private func frostDelete(in strip: CGRect, _ context: CGContext) {
        let clear = CGRect(x: frontX, y: strip.minY, width: max(well + 14 - frontX, 0), height: strip.height)
        pane(in: strip, clearing: clear, context)
        context.saveGState()
        UIBezierPath(rect: clear.insetBy(dx: 4, dy: 0)).addClip()
        let font = UIFont.systemFont(ofSize: 15, weight: .medium)
        var x = clear.minX + 14
        for (place, word) in state.deleted.reversed().enumerated() {
            // Out of focus and down, the longer it has been gone. Sliding back brings it up again.
            let age = CGFloat(place) + arrival
            guard age < 4.5, x < clear.maxX, let text = word.text else { break }
            let label = Self.printed(text) as NSString
            // Only the shadow of the text is on the pane: that is what blurs it.
            let away: CGFloat = 400
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: away), blur: max(age - 0.4, 0) * 2.2,
                color: ink.withAlphaComponent(max(0.95 - age * 0.19, 0.1)).cgColor
            )
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.black]
            label.draw(
                at: CGPoint(x: x, y: clear.midY - font.lineHeight / 2 + age * 1.6 - away), withAttributes: attributes
            )
            context.restoreGState()
            x += label.size(withAttributes: attributes).width + 7
        }
        context.restoreGState()
    }

    private func frostSlide(in strip: CGRect, _ context: CGContext) {
        let radius = strip.height / 2 - 3
        let center = CGPoint(x: min(max(thumbX, strip.minX + radius), strip.maxX - radius), y: strip.midY)
        // The streak behind the bead, from where the cursor's run began.
        let reach = min(abs(shownTravel) * 3, 110) + radius
        let clear = shownTravel >= 0
            ? CGRect(x: center.x - reach, y: strip.minY, width: reach + radius, height: strip.height)
            : CGRect(x: center.x - radius, y: strip.minY, width: reach + radius, height: strip.height)
        pane(in: strip, clearing: clear.intersection(strip), context)

        let bead = UIBezierPath(arcCenter: center, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: true)
        gradient(
            [UIColor(white: 1, alpha: 0.75), look.accent.withAlphaComponent(0.30), UIColor(white: 1, alpha: 0.42)],
            in: bead.bounds, clippedTo: bead, context
        )
        // Rolling: the glint goes round with the cursor.
        let angle = shownTravel * 0.35 - .pi / 3
        let glint = CGPoint(x: center.x + cos(angle) * radius * 0.5, y: center.y + sin(angle) * radius * 0.5)
        fill(UIBezierPath(arcCenter: glint, radius: 2.5, startAngle: 0, endAngle: 2 * .pi, clockwise: true), UIColor(white: 1, alpha: 0.9))
    }

    // MARK: Beads

    private static func beadWidth(_ count: Int) -> CGFloat { min(max(CGFloat(count) * 3 + 6, 10), 36) }

    private func rail(in strip: CGRect) {
        let rod = CGRect(x: strip.minX, y: strip.midY - 1, width: strip.width, height: 2)
        fill(UIBezierPath(roundedRect: rod, cornerRadius: 1), ink.withAlphaComponent(0.38))
    }

    private func bead(_ rect: CGRect, isSeam: Bool, _ context: CGContext) {
        let shape = UIBezierPath(roundedRect: rect, cornerRadius: min(rect.width, rect.height) / 2)
        let metal = isSeam ? look.accent : Self.brass
        fill(shape, metal)
        gradient(
            [UIColor(white: 1, alpha: 0.55), UIColor(white: 1, alpha: 0), UIColor(white: 0, alpha: 0.32)],
            in: rect, clippedTo: shape, context
        )
    }

    private func beadsDelete(in strip: CGRect, _ context: CGContext) {
        rail(in: strip)
        let tray = CGRect(x: max(well - 118, strip.minX), y: strip.minY + 2, width: 118 + 18, height: strip.height - 4)
            .intersection(strip)
        fill(UIBezierPath(roundedRect: tray, cornerRadius: tray.height / 2), UIColor(white: 0, alpha: look.isDark ? 0.45 : 0.22))
        // The oldest is furthest right. When the tray is full they are pushed out of it, under Delete.
        let widths = state.deleted.map { Self.beadWidth($0.count) }
        let total = widths.reduce(0) { $0 + $1 + 3 }
        var x = tray.maxX - 8 + max(total - (tray.width - 16), 0)
        context.saveGState()
        UIBezierPath(rect: CGRect(x: strip.minX, y: strip.minY, width: tray.maxX - strip.minX - 4, height: strip.height)).addClip()
        for (index, word) in state.deleted.enumerated() {
            x -= widths[index]
            let isNewest = index == state.deleted.count - 1
            let from = min(frontX, x)
            let place = isNewest ? from + (x - from) * arrival : x
            bead(CGRect(x: place, y: strip.midY - 8, width: widths[index], height: 16), isSeam: word.endsSentence, context)
            x -= 3
        }
        context.restoreGState()
        cursorBead(at: frontX, in: strip)
    }

    private func cursorBead(at x: CGFloat, in strip: CGRect) {
        let ring = UIBezierPath(arcCenter: CGPoint(x: x, y: strip.midY), radius: 6, startAngle: 0, endAngle: 2 * .pi, clockwise: true)
        fill(ring, look.accent)
        UIColor.white.setStroke()
        ring.lineWidth = 1.5
        ring.stroke()
    }

    private func beadsSlide(in strip: CGRect, _ context: CGContext) {
        rail(in: strip)
        // The cursor's bead goes along the rail as far as there is room, and then the rail goes.
        let room = strip.width / 2 - 40
        let ahead = min(max(shownTravel * Self.pitch, -room), room)
        let cursor = strip.midX + ahead
        context.saveGState()
        UIBezierPath(rect: strip).addClip()
        for word in state.nearby {
            let x = cursor + CGFloat(word.offset) * Self.pitch + lag
            let rect = CGRect(x: x, y: strip.midY - 7, width: max(CGFloat(word.count) * Self.pitch - 2, 7), height: 14)
            guard rect.maxX > strip.minX, rect.minX < strip.maxX else { continue }
            bead(rect, isSeam: word.endsSentence, context)
        }
        context.restoreGState()
        cursorBead(at: cursor, in: strip)
    }
}

/// Holds the view weakly: a display link keeps its target for as long as it runs.
@MainActor
private final class YapDragLinkTarget: NSObject {
    private weak var view: YapDragAnimationOverlayView?

    init(_ view: YapDragAnimationOverlayView) {
        self.view = view
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        view.tick(link)
    }
}
