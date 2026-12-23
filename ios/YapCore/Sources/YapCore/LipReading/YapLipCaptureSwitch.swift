import Foundation

/// Turns a camera on and off, for whoever has to be sure that off is off.
///
/// Starting and stopping a camera takes a moment, so both are done on a queue, one after the other.
/// That it is off is known before `stop` returns, though: a start that is still waiting in the queue
/// then never happens, and a picture that is on its way is turned away.
public final class YapLipCaptureSwitch: @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    /// Goes up with every start and stop: a start that waited goes by the one it was given.
    private var generation = 0
    private var isOn = false

    /// - Parameter queue: a serial one.
    public init(queue: DispatchQueue) { self.queue = queue }

    /// Pictures may be taken in. Asked for each one, and again for what was made of it.
    public var isLive: Bool { lock.withLock { isOn } }

    /// For a picture that takes a moment to go through: asked for as it comes in, and handed to
    /// `isLive(_:)` before anything that was made of it goes out. `nil` when it is to be turned away.
    public var token: Int? { lock.withLock { isOn ? generation : nil } }

    /// It has not been stopped since `token` was given, not even to be started again.
    public func isLive(_ token: Int) -> Bool { lock.withLock { isOn && generation == token } }

    /// For a camera that needs no queue to start on. Whoever calls this starts it right after.
    public func startAtOnce() {
        lock.withLock {
            generation += 1
            isOn = true
        }
    }

    /// - Parameters:
    ///   - prepare: makes the camera ready, on the queue. `false` when it can't be.
    ///   - run: starts it, on the queue. Neither is called once `stop` was.
    public func start(prepare: @escaping @Sendable () -> Bool = { true }, run: @escaping @Sendable () -> Void) {
        let mine = lock.withLock {
            generation += 1
            isOn = false
            return generation
        }
        queue.async { [self] in
            guard lock.withLock({ generation == mine }), prepare() else { return }
            // Making it ready takes a moment too, and it may have been stopped in that one.
            let isWanted = lock.withLock {
                isOn = generation == mine
                return isOn
            }
            if isWanted { run() }
        }
    }

    /// - Parameter halt: stops the camera, on the queue, when all that was asked for before is done.
    public func stop(_ halt: @escaping @Sendable () -> Void) {
        lock.withLock {
            generation += 1
            isOn = false
        }
        queue.async(execute: halt)
    }
}
