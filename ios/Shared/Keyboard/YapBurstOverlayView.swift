import UIKit
import YapCore

/// Over the keys while Blind Burst has them: a line round them for as long as it does, a ring where
/// each finger landed, and a short glow as a sentence is put right. It is clear and takes no touch.
///
/// It is for whoever does look, and says nothing the fingertips are not told as well. No word is ever
/// on it.
@MainActor
final class YapBurstOverlayView: UIView {
    /// Rings on their way out at a time: somebody who types fast needs no more to see it is alive.
    private static let maximumRings = 6

    private let border = CAShapeLayer()
    private let feedback = CALayer()
    private weak var deck: YapKeyDeckSurfaceView?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        border.fillColor = nil
        border.lineWidth = 1.5
        layer.addSublayer(border)
        layer.addSublayer(feedback)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: YapBurstOverlayView, _) in view.setNeedsLayout() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Where the keys are, in this view's points: it lies exactly over the deck.
    var deckSnapshot: YapKeyLayoutSnapshot? { deck?.snapshot }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        deck = superview?.subviews.lazy.compactMap { $0 as? YapKeyDeckSurfaceView }.first
        guard let deck else { return }
        deck.session.silent.eyesFree?.overlay = self
        setNeedsLayout()
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.18
        border.add(fade, forKey: "arrive")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        border.frame = bounds
        feedback.frame = bounds
        let keys = keysFrame.insetBy(dx: 1.5, dy: 0)
        border.path = keys.isEmpty ? nil : UIBezierPath(roundedRect: keys, cornerRadius: 12).cgPath
        border.strokeColor = tint.withAlphaComponent(0.45).cgColor
        CATransaction.commit()
    }

    /// Under the bar, which stays what it is.
    private var keysFrame: CGRect {
        guard let deck else { return .zero }
        if deck.session.isReed, let strip = deck.session.reed.layout?.stripFrame { return strip }
        let keys = deck.snapshot.keys.map(\.visualFrame).reduce(CGRect.null) { $0.union($1) }
        return keys.isNull ? .zero : keys.insetBy(dx: -2, dy: -3).intersection(bounds)
    }

    /// The label's color of the look the keys have, which may not be the system's.
    private var tint: UIColor { UIColor(cgColor: UIColor.label.resolvedColor(with: traitCollection).cgColor) }

    // MARK: - What Happened

    func landed(at point: CGPoint) {
        guard !UIAccessibility.isReduceMotionEnabled, bounds.contains(point),
              (feedback.sublayers?.count ?? 0) < Self.maximumRings else { return }
        let ring = CAShapeLayer()
        ring.frame = CGRect(x: point.x - 18, y: point.y - 18, width: 36, height: 36)
        ring.path = UIBezierPath(ovalIn: ring.bounds.insetBy(dx: 1, dy: 1)).cgPath
        ring.fillColor = nil
        ring.strokeColor = tint.withAlphaComponent(0.4).cgColor
        ring.lineWidth = 1.5
        ring.opacity = 0
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.5
        grow.toValue = 1.15
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        play([grow, fade], for: 0.32, on: ring)
    }

    /// The sentence is as it was meant. It glows, and dimly where some of it may be wrong.
    func wrote(doubts: Int) {
        guard let path = border.path else { return }
        let glow = CAShapeLayer()
        glow.frame = bounds
        glow.path = path
        glow.fillColor = tint.withAlphaComponent(doubts == 0 ? 0.10 : 0.05).cgColor
        glow.strokeColor = tint.withAlphaComponent(0.7).cgColor
        glow.lineWidth = 2
        // With doubts the line is a broken one.
        if doubts > 0 { glow.lineDashPattern = [6, 5] }
        glow.opacity = 0
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.15, 0.5, 1]
        play([fade], for: 0.7, on: glow)
    }

    private func play(_ animations: [CAAnimation], for duration: TimeInterval, on layer: CALayer) {
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak layer] in layer?.removeFromSuperlayer() }
        feedback.addSublayer(layer)
        layer.add(group, forKey: "play")
        CATransaction.commit()
    }
}
