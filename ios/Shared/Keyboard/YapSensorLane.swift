import UIKit
import YapCore

/// Lane C, Sensors: Murmur and Backbeat, as far as the keyboard goes. It listens for nothing yet.
@MainActor
final class YapSensorLane: YapSilentLane {
    private unowned let host: YapSilentTypingCoordinator
    private let backbeat = YapBackbeatSensor()

    let actions: Set<YapGestureAction> = []

    init(host: YapSilentTypingCoordinator) {
        self.host = host
        backbeat.onTap = { [weak host] in host?.typeSpace() }
    }

    func forget() { backbeat.stop() }
}
