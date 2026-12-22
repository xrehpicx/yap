import Foundation

/// Runs work that cannot be interrupted (a Core ML prediction) somewhere else, and stops waiting for
/// it when it takes too long. The caller goes on without an answer.
///
/// Work that was given up on keeps its thread until it returns. While that is so, new work is
/// refused at once, so a model that hangs costs one wait and one thread, not one per call.
final class BoundedWork: @unchecked Sendable {
    /// One run, as the work sees it.
    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var steps = 0
        private var isDone = false
        private var isGivenUp = false

        /// Call after each step. False when nobody is waiting any more.
        func step() -> Bool {
            lock.lock(); defer { lock.unlock() }
            steps += 1
            return !isGivenUp
        }

        fileprivate var stepsDone: Int {
            lock.lock(); defer { lock.unlock() }
            return steps
        }

        /// True when the caller had stopped waiting.
        fileprivate func finish() -> Bool {
            lock.lock(); defer { lock.unlock() }
            isDone = true
            return isGivenUp
        }

        /// False when the work has finished after all.
        fileprivate func giveUp() -> Bool {
            lock.lock(); defer { lock.unlock() }
            isGivenUp = !isDone
            return isGivenUp
        }
    }

    private final class Box<T>: @unchecked Sendable { var value: T? }

    private let lock = NSLock()
    /// Runs given up on that have not returned yet.
    private var abandoned = 0

    private func countAbandoned(_ change: Int) {
        lock.lock(); defer { lock.unlock() }
        abandoned += change
    }

    private var isStuck: Bool {
        lock.lock(); defer { lock.unlock() }
        return abandoned > 0
    }

    /// Nil when the work returned nil, made no step for `stallSeconds`, was not done after
    /// `totalSeconds`, or was refused. Blocks for no longer than that; not for an audio thread.
    func run<T>(stallSeconds: Double, totalSeconds: Double, _ work: @escaping (Run) -> T?) -> T? {
        guard !isStuck else { return nil }
        let run = Run()
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        // The caller's own priority: background work stays background work.
        let qos = DispatchQoS.QoSClass(rawValue: qos_class_self()) ?? .utility
        DispatchQueue.global(qos: qos).async {
            box.value = work(run)
            if run.finish() { self.countAbandoned(-1) }
            done.signal()
        }
        let end = DispatchTime.now() + totalSeconds
        var seen = 0
        while done.wait(timeout: min(end, .now() + stallSeconds)) == .timedOut {
            let steps = run.stepsDone
            if steps > seen, DispatchTime.now() < end {
                seen = steps
            } else if run.giveUp() {
                countAbandoned(1)
                return nil
            } else {
                done.wait()
                break
            }
        }
        return box.value
    }
}
