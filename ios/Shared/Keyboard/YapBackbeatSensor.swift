import Foundation
import YapCore

/// Taps on the back of the iPhone, as the keyboard hears of them.
///
/// The accelerometer is Yap's to read. The keyboard carries no motion framework, nor the camera's
/// or the microphone's, so this only takes what Yap says was a tap (`YapBackbeatListener` there).
/// The keyboard is the one that knows when a finger landed on a key, so what that did to the iPhone
/// is told apart here.
@MainActor
final class YapBackbeatSensor {
    var onTap: (() -> Void)?

    private var channel: YapSensorChannel?
    private var veto = YapBackbeatVeto()

    func start() {
        guard channel == nil else { return }
        let channel = YapSensorChannel(.backbeat)
        channel.observe { [weak self] in self?.tapped(at: TimeInterval(bitPattern: $0)) }
        self.channel = channel
    }

    func stop() {
        guard channel != nil else { return }
        channel = nil
        veto.reset()
    }

    /// A finger landed on the keys.
    func touched(at now: TimeInterval) {
        if channel != nil { veto.touched(at: now) }
    }

    private func tapped(at tap: TimeInterval) {
        let now = YapKeyboardTypingSession.now()
        guard channel != nil, let due = veto.tapped(at: tap, now: now) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(due - now, 0) + 0.002) { [weak self] in
            guard let self else { return }
            for _ in 0..<self.veto.due(at: YapKeyboardTypingSession.now()) { self.onTap?() }
        }
    }
}
