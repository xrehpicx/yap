import Foundation

/// Taps on the back of the iPhone, as the keyboard hears of them.
///
/// The accelerometer is Yap's to read. The keyboard carries no motion framework, nor the camera's
/// or the microphone's, so this only takes what Yap says was a tap. Nobody says so yet.
@MainActor
final class YapBackbeatSensor {
    var onTap: (() -> Void)?

    func stop() {}
}
