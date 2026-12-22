import Foundation

/// Takes a capture session and its preview layer apart without the main thread ever waiting
/// for the session.
///
/// A preview layer is part of its session. Taking it out, or letting go of the last reference
/// to one that is still in, commits a new configuration, and a session that is starting,
/// running or stopping makes the thread that does so wait. A layer belongs on the main thread
/// all the same. So, one after the other:
///
///   1. on the session's queue, behind everything already asked of it, the session is stopped;
///   2. on the main thread the layer is taken out, which waits for nothing by then;
///   3. on the session's queue again, the session is let go of, which is slow as well.
///
/// For a session nothing else is going to use: whoever owned it is gone.
public final class YapCameraSessionShutdown<Session: AnyObject, Preview: AnyObject>: @unchecked Sendable {
    // Each step has these to itself. Emptied by hand, so that where the last reference goes
    // does not depend on which thread is the last to be done with a closure.
    private var session: Session?
    private var preview: Preview?

    public init(session: Session, preview: Preview) {
        self.session = session
        self.preview = preview
    }

    /// Returns at once. Called on any thread, the session's queue included, and once.
    public func run(
        on queue: DispatchQueue,
        stop: @escaping (Session) -> Void,
        detach: @escaping (Preview) -> Void
    ) {
        queue.async {
            if let session = self.session { stop(session) }
            DispatchQueue.main.async {
                if let preview = self.preview { detach(preview) }
                self.preview = nil
                queue.async {
                    self.session = nil
                }
            }
        }
    }
}
