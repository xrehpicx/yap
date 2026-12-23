import Foundation

/// What the meeting recorder is doing, as it happens: for what may only run beside a recording.
/// Any thread.
final class MeetingCaptureSignal: @unchecked Sendable {
    static let shared = MeetingCaptureSignal()

    struct Live: Equatable, Sendable {
        var id: String
        var directory: URL
        var isPaused = false
    }

    private let lock = NSLock()
    private var current: Live?
    private var clock: (@Sendable () -> Double)?
    private var listener: (@Sendable () -> Void)?

    /// The meeting being recorded, paused or not.
    var live: Live? { lock.withLock { current } }

    /// Seconds on that meeting's clock, or nil when there is none.
    var seconds: Double? {
        // Asked outside the lock: the recorder has one of its own.
        lock.withLock { current == nil ? nil : clock }?()
    }

    /// Told after every change, on the thread that made it.
    func listen(_ listener: (@Sendable () -> Void)?) { lock.withLock { self.listener = listener } }

    func began(id: String, directory: URL, clock: @escaping @Sendable () -> Double) {
        change {
            current = Live(id: id, directory: directory)
            self.clock = clock
        }
    }

    func setPaused(_ paused: Bool) { change { current?.isPaused = paused } }

    func ended() {
        change {
            current = nil
            clock = nil
        }
    }

    private func change(_ body: () -> Void) {
        let listener = lock.withLock {
            body()
            return self.listener
        }
        listener?()
    }
}
