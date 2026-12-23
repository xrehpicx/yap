import CoreMedia
import Foundation

/// Every frame of the viewfinder, for one listener besides the page's own (`YapPageWatcher`).
/// Nobody listens yet.
///
/// The frames are the size of the screen and come on the watcher's queue. A listener that holds on
/// to one holds up the camera: it copies what it needs before it returns.
final class YapCameraFrameTap: @unchecked Sendable {
    typealias Listener = @Sendable (CMSampleBuffer) -> Void

    private let lock = NSLock()
    private var listener: Listener?

    /// `nil` stops it.
    func listen(_ listener: Listener?) {
        lock.withLock { self.listener = listener }
    }

    func pass(_ frame: CMSampleBuffer) {
        lock.withLock { listener }?(frame)
    }
}
