import CoreMedia
import Foundation

/// Every frame of the viewfinder, for whoever wants them besides the page's own (`YapPageWatcher`),
/// each by a name of its own. With nobody listening it costs nothing.
///
/// The frames are the size of the screen and come on the watcher's queue. A listener that holds on
/// to more than one holds up the camera: it lets go of a frame before it takes the next.
final class YapCameraFrameTap: @unchecked Sendable {
    typealias Listener = @Sendable (CMSampleBuffer) -> Void

    private let lock = NSLock()
    private var listeners: [String: Listener] = [:]

    /// One listener to a key: another takes its place, and `nil` stops it.
    func listen(_ key: String, _ listener: Listener?) {
        lock.withLock { listeners[key] = listener }
    }

    /// The camera is closed.
    func removeAll() {
        lock.withLock { listeners.removeAll() }
    }

    func pass(_ frame: CMSampleBuffer) {
        for listener in lock.withLock({ listeners }).values { listener(frame) }
    }
}
