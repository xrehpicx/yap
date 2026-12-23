import UIKit

/// A view whose swipes are its own. A pan of what it stands in, the navigation controller's way
/// back among them, waits for the finger here to lift, and so never takes a swipe that began in
/// this view. One that begins anywhere else is none of this view's business.
///
/// The view goes on getting its touches as any view does: `touchesBegan` and the rest.
@MainActor
class YapSwipeKeepingView: UIView, UIGestureRecognizerDelegate {
    /// Has every touch in the view from the moment it lands.
    let keeper = YapTouchKeeper()

    override init(frame: CGRect) {
        super.init(frame: frame)
        keeper.delegate = self
        addGestureRecognizer(keeper)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Whether `recognizer` would move what this view stands in: go back a page, scroll it, or
    /// pull it down.
    func isPanAround(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let view = recognizer.view, view !== self, isDescendant(of: view) else { return false }
        return recognizer is UIPanGestureRecognizer || waysBack.contains { $0 === recognizer }
    }

    /// What goes back a page, for each navigation controller around the view. Asked for by name:
    /// that they are pans is not promised anywhere.
    private var waysBack: [UIGestureRecognizer] {
        var found: [UIGestureRecognizer] = []
        var responder: UIResponder? = self
        while let current = responder {
            if let navigation = current as? UINavigationController {
                if let edge = navigation.interactivePopGestureRecognizer { found.append(edge) }
                if #available(iOS 26.0, *), let content = navigation.interactiveContentPopGestureRecognizer {
                    found.append(content)
                }
            }
            responder = current.next
        }
        return found
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        recognizer === keeper && isPanAround(other)
    }

    /// Also asked about the recognizers around the view, for a touch that landed in it.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        recognizer.view === self
    }
}

/// Recognizes a finger as it lands and until it lifts. It does nothing with it, and keeps nothing
/// from the view: it is there for others to wait for.
@MainActor
final class YapTouchKeeper: UIGestureRecognizer {
    private(set) var finger: UITouch?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            guard finger == nil else {
                ignore(touch, for: event)
                continue
            }
            finger = touch
            state = .began
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if let finger, touches.contains(finger) { state = .changed }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let finger, touches.contains(finger) { state = .ended }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        if let finger, touches.contains(finger) { state = .cancelled }
    }

    override func reset() {
        super.reset()
        finger = nil
    }

    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}
