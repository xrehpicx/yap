import Foundation

/// An answer that is given once: whoever comes second is not heard.
final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Value??
    private var waiting: CheckedContinuation<Value?, Never>?

    func give(_ value: Value?) {
        lock.lock()
        guard answer == nil else { return lock.unlock() }
        answer = .some(value)
        let waiting = waiting
        self.waiting = nil
        lock.unlock()
        waiting?.resume(returning: value)
    }

    /// What was given so far; nil while nothing was.
    var given: Value?? { lock.withLock { answer } }

    /// Asked by one caller only.
    var value: Value? {
        get async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let answer {
                    lock.unlock()
                    return continuation.resume(returning: answer)
                }
                waiting = continuation
                lock.unlock()
            }
        }
    }

    /// `work`, or nil once `seconds` are over or the caller is cancelled. It returns then, also when
    /// `work` does not heed its cancellation.
    static func within(_ seconds: Double, _ work: @escaping @Sendable () async -> Value?) async -> Value? {
        await FirstAnswer().within(seconds, work)
    }

    /// The same, for one that somebody else may answer first.
    func within(_ seconds: Double, _ work: @escaping @Sendable () async -> Value?) async -> Value? {
        let first = self
        let working = Task.detached(priority: .userInitiated) { first.give(await work()) }
        let clock = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            first.give(nil)
        }
        defer {
            working.cancel()
            clock.cancel()
        }
        return await withTaskCancellationHandler { await first.value } onCancel: { first.give(nil) }
    }
}
