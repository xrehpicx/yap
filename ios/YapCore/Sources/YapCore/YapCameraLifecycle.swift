import Foundation

// Two small pieces of Yap's camera that have to be right and can be tested without a camera:
// whether the capture session may still start (`YapCameraLifecycle`), and how a request to
// open the camera reaches the app (`YapCameraLaunchRequests`).

/// Whether Yap's camera should be running, and for which start.
///
/// Starting the camera is not one step. iOS may first ask for permission, and answers
/// whenever the user taps; configuring and starting the session then happen on the session's
/// own queue. The viewfinder can be gone before any of that finishes, and a session started
/// then would keep the camera on with nothing on screen. So every `start()` gets a ticket,
/// `stop()` voids every ticket handed out so far, and each later step asks `isCurrent` first.
///
/// Safe to call from any thread: the permission answer, the session queue and the main
/// thread all read it.
public final class YapCameraLifecycle: @unchecked Sendable {
    /// What to do when iOS has answered the permission prompt.
    public enum PermissionStep: Equatable, Sendable {
        /// Configure the session and start it.
        case run
        /// Say that camera access is off.
        case showDenied
        /// The viewfinder is gone, or was opened again since: do nothing.
        case ignore
    }

    private let lock = NSLock()
    private var generation = 0
    private var wantsCamera = false

    public init() {}

    /// The viewfinder is on screen. Returns the ticket for this start; earlier ones are void.
    public func start() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        wantsCamera = true
        return generation
    }

    /// The viewfinder is gone. Nothing that was started before this may go on.
    public func stop() {
        lock.lock()
        generation += 1
        wantsCamera = false
        lock.unlock()
    }

    /// The viewfinder is on screen, whichever start it is on.
    public var isWanted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wantsCamera
    }

    /// Whether the start `ticket` was handed out for is still the one that counts.
    public func isCurrent(_ ticket: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return wantsCamera && ticket == generation
    }

    /// iOS answered the permission prompt that the start with `ticket` put up.
    public func afterPermission(granted: Bool, ticket: Int) -> PermissionStep {
        guard isCurrent(ticket) else { return .ignore }
        return granted ? .run : .showDenied
    }
}

/// Carries "open the camera" from wherever it was asked for to the app.
///
/// The capture intent is compiled into the app and, with a control for it, into the widget
/// extension, so it cannot name anything that only the app has. It asks here. The app
/// installs `handler` once it has a model; a request made before that (iOS can run an intent
/// in a process it has only just launched) is kept and handed over then.
@MainActor
public final class YapCameraLaunchRequests {
    public static let shared = YapCameraLaunchRequests()

    private var handler: (() -> Void)?
    public private(set) var hasPendingRequest = false
    /// The surface the last request was for.
    public private(set) var requestedSurface: YapCameraSurface = .capture

    public init() {}

    /// Opens the camera now, or as soon as the app is ready to.
    public func open(_ surface: YapCameraSurface = .capture) {
        requestedSurface = surface
        if let handler {
            handler()
        } else {
            hasPendingRequest = true
        }
    }

    /// Called by the app. A request that was waiting is answered at once.
    public func install(_ handler: @escaping () -> Void) {
        self.handler = handler
        if hasPendingRequest {
            hasPendingRequest = false
            handler()
        }
    }
}
