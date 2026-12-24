import Foundation

/// Runs jobs one after another, off the calling thread, each inside an activity that iOS lets finish
/// before it suspends the process: it ends one that it suspends while that holds a lock in the App
/// Group.
///
/// The activity is asked for before `run` returns. A keyboard that goes away has only until then: by
/// the time a queue has got round to asking, it may be suspended already.
public final class YapExpiringWork: Sendable {
    /// `ProcessInfo.performExpiringActivity`. Calls its block with `false` once there is time, for as
    /// long as the block takes, and with `true` when there is none, or no more.
    public typealias Activity = @Sendable (@escaping @Sendable (_ isExpired: Bool) -> Void) -> Void

    private let queue: DispatchQueue
    private let activity: Activity

    public init(label: String, activity: @escaping Activity) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.activity = activity
    }

    /// `job` is left out where iOS gives no time for it, or takes it back before its turn has come.
    public func run(_ job: @escaping @Sendable () -> Void) {
        let turn = Turn()
        // In line first: activities may start in any order.
        queue.async {
            if turn.mayStart() { job() }
            turn.finished.signal()
        }
        activity { isExpired in
            turn.answer(isGranted: !isExpired)
            if !isExpired { turn.finished.wait() }
        }
    }

    private final class Turn: @unchecked Sendable {
        let finished = DispatchSemaphore(value: 0)
        private let answered = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        /// `nil` until iOS has said. Guarded by `lock`.
        private var isGranted: Bool?

        func answer(isGranted: Bool) {
            let isFirst = lock.withLock {
                // Time that was taken back does not come again.
                defer { self.isGranted = isGranted && self.isGranted != false }
                return self.isGranted == nil
            }
            if isFirst { answered.signal() }
        }

        /// Waits for the answer.
        func mayStart() -> Bool {
            answered.wait()
            return lock.withLock { isGranted == true }
        }
    }
}
