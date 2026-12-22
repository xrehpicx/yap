import CoreMotion
import Foundation
import YapCore

/// Two taps on the back of the iPhone keep the moment, in the meeting that is being recorded.
/// `YapKnockDetector` says what a knock is. Off until it is switched on in the meeting's menu,
/// and motion is only read while the meeting's page is up and the app is in front.
@MainActor
final class YapKnockToKeep {
    static let settingKey = "yap.knock-to-keep"

    private let motion = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    deinit { motion.stopDeviceMotionUpdates() }

    /// Starts, or stops when `isWanted` is false. `isLocked` is Privacy Lock as it is now: the
    /// detector hears nothing under it.
    func listen(_ isWanted: Bool, isLocked: Bool, onKnock: @escaping @MainActor () -> Void) {
        motion.stopDeviceMotionUpdates()
        guard isWanted, !isLocked, motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.01
        let locks = YapSeamlessPrivacyState(privacyLockEnabled: isLocked, vaultLocked: false)
        var detector = YapKnockDetector(tuning: .deviceTap)
        // The queue takes one sample at a time, so the detector is only ever used by one.
        motion.startDeviceMotionUpdates(to: queue) { sample, _ in
            guard let sample else { return }
            let push = sample.userAcceleration
            let strength = YapKnockDetector.magnitude(x: push.x, y: push.y, z: push.z)
            guard detector.ingest(strength: strength, at: sample.timestamp, locks: locks) != nil else { return }
            Task { @MainActor in onKnock() }
        }
    }
}
