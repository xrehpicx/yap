import UIKit
import YapCore

/// Over the keys while Blind Burst has them. Lane B draws on it. It is clear and takes no touch.
@MainActor
final class YapBurstOverlayView: UIView {
    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
