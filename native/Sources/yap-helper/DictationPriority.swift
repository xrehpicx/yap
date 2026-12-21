import Darwin
import Foundation

/// The one place that knows whether a hold-to-talk take is in flight, so everything that can wait
/// does: background LLM requests, mood and Voice ID tagging, and finalize child processes.
///
/// `setActive` runs on the hotkey path. It takes one short lock, sends signals, and resumes
/// waiters; it never waits for the work it pauses.
final class DictationPriority: @unchecked Sendable {
    static let shared = DictationPriority()

    /// Quiet time after a take before deferred work starts, so back-to-back takes never meet it.
    static let defaultSettleSeconds: TimeInterval = 1.5
    /// Longest one take may hold a child process stopped (the same bound as the Ambient worker).
    static let processHoldLimitSeconds: TimeInterval = 90

    private let holdLimitSeconds: TimeInterval
    private let lock = NSLock()
    private var active = false
    private var idleSince: TimeInterval = -.greatestFiniteMagnitude
    /// Bumped on every transition so a stale watchdog can tell its take has ended.
    private var epoch: UInt64 = 0
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var preemptions: [UUID: @Sendable () -> Void] = [:]
    private var children: [UUID: Process] = [:]
    private var stopped: Set<UUID> = []

    init(holdLimitSeconds: TimeInterval = DictationPriority.processHoldLimitSeconds) {
        self.holdLimitSeconds = holdLimitSeconds
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    /// Called when a take starts and when it has been delivered or cancelled.
    func setActive(_ nowActive: Bool) {
        lock.lock()
        guard active != nowActive else {
            lock.unlock()
            return
        }
        active = nowActive
        epoch &+= 1
        let current = epoch
        var preempt: [@Sendable () -> Void] = []
        var resume: [CheckedContinuation<Void, Never>] = []
        if nowActive {
            preempt = Array(preemptions.values)
            preemptions.removeAll()
            for (id, process) in children { stopLocked(id, process) }
        } else {
            idleSince = ProcessInfo.processInfo.systemUptime
            resume = Array(waiters.values)
            waiters.removeAll()
            continueAllLocked()
        }
        let armWatchdog = nowActive && !stopped.isEmpty
        lock.unlock()
        preempt.forEach { $0() }
        resume.forEach { $0.resume() }
        if armWatchdog { scheduleWatchdog(epoch: current) }
    }

    // MARK: - Waiting

    /// Returns once no take is in flight and `settle` seconds have passed since the last one.
    /// False when `maxWait` ran out or the caller was cancelled first.
    @discardableResult
    func waitUntilIdle(
        settle: TimeInterval = DictationPriority.defaultSettleSeconds, maxWait: TimeInterval? = nil
    ) async -> Bool {
        let deadline = maxWait.map { ProcessInfo.processInfo.systemUptime + $0 }
        while !Task.isCancelled {
            let (busy, quietFor) = idleState()
            let remaining = deadline.map { $0 - ProcessInfo.processInfo.systemUptime }
            if !busy, quietFor >= settle { return true }
            if let remaining, remaining <= 0 { return false }
            if busy {
                await waitForTransition(timeout: remaining)
            } else {
                let pause = min(settle - quietFor, remaining ?? .greatestFiniteMagnitude)
                try? await Task.sleep(nanoseconds: UInt64(max(0.001, pause) * 1_000_000_000))
            }
        }
        return false
    }

    private func idleState() -> (busy: Bool, quietFor: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        return (active, ProcessInfo.processInfo.systemUptime - idleSince)
    }

    private func waitForTransition(timeout: TimeInterval?) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard park(continuation, id: id) else {
                    continuation.resume()
                    return
                }
                // Cancellation that landed before the waiter was parked found nothing to wake.
                if Task.isCancelled { wake(id) }
                if let timeout {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.wake(id)
                    }
                }
            }
        } onCancel: {
            wake(id)
        }
    }

    private func park(_ continuation: CheckedContinuation<Void, Never>, id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return false }
        waiters[id] = continuation
        return true
    }

    private func wake(_ id: UUID) {
        lock.lock()
        let waiter = waiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume()
    }

    // MARK: - Preemptible work

    /// Runs `operation` while no take is in flight. A take that starts midway cancels it, and it
    /// runs again from the start once the Mac is quiet. Nil when the operation returned nil on its
    /// own, `maxWait` ran out before it could start, the caller was cancelled, or takes interrupted
    /// it `maxAttempts` times.
    func runWhenIdle<T: Sendable>(
        settle: TimeInterval = DictationPriority.defaultSettleSeconds, maxWait: TimeInterval? = nil,
        maxAttempts: Int = 8, operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        let deadline = maxWait.map { ProcessInfo.processInfo.systemUptime + $0 }
        for _ in 0..<max(1, maxAttempts) {
            let remaining = deadline.map { max(0, $0 - ProcessInfo.processInfo.systemUptime) }
            guard await waitUntilIdle(settle: settle, maxWait: remaining) else { return nil }
            let task = Task { await operation() }
            // Nil when a take began since the wait returned: give way before doing any work.
            let token = onNextTake { task.cancel() }
            if token == nil { task.cancel() }
            let value = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            let interrupted = token.map { !removePreemption($0) } ?? true
            if value != nil || !interrupted || Task.isCancelled { return value }
        }
        return nil
    }

    private func onNextTake(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard !active else { return nil }
        let id = UUID()
        preemptions[id] = handler
        return id
    }

    /// False when a take has already fired and removed it.
    private func removePreemption(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return preemptions.removeValue(forKey: id) != nil
    }

    // MARK: - Child processes

    /// Stops (`SIGSTOP`) a running child for the length of every take, for at most
    /// `holdLimitSeconds` each. Balance with `release`, before or after the child exits.
    func hold(_ process: Process) -> UUID {
        let id = UUID()
        lock.lock()
        children[id] = process
        let current = epoch
        if active { stopLocked(id, process) }
        let armWatchdog = stopped.contains(id)
        lock.unlock()
        if armWatchdog { scheduleWatchdog(epoch: current) }
        return id
    }

    func release(_ id: UUID) {
        lock.lock()
        continueLocked(id)
        children.removeValue(forKey: id)
        lock.unlock()
    }

    /// Lets every held child run again. Call before terminating one: a stopped process does not
    /// act on `SIGTERM` until it is continued.
    func continueHeldProcesses() {
        lock.lock()
        continueAllLocked()
        lock.unlock()
    }

    private func stopLocked(_ id: UUID, _ process: Process) {
        guard process.isRunning, !stopped.contains(id), kill(process.processIdentifier, SIGSTOP) == 0 else { return }
        stopped.insert(id)
    }

    private func continueLocked(_ id: UUID) {
        guard stopped.remove(id) != nil, let process = children[id], process.isRunning else { return }
        kill(process.processIdentifier, SIGCONT)
    }

    private func continueAllLocked() {
        for id in stopped { continueLocked(id) }
    }

    private func scheduleWatchdog(epoch armed: UInt64) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + holdLimitSeconds) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.epoch == armed { self.continueAllLocked() }
            self.lock.unlock()
        }
    }
}
