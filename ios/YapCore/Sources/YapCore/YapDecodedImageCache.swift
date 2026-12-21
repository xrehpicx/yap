import Foundation

/// Decoded pictures, at the sizes they are drawn at.
///
/// A timeline scrolled quickly asks for a great many thumbnails and lets go of most of them
/// before they are ready. So:
///
/// - decoding is done away from the main thread, a few at a time and never more
///   (`Limits.decodes`), so it does not take the processor from the scrolling;
/// - a picture asked for twice while it is being decoded is decoded once;
/// - one whose row has gone again before its turn came is not decoded at all;
/// - what is kept is bounded in number and in bytes, the ones used longest ago going first,
///   and `trim` lets go of more when iOS is short of memory.
///
/// Generic over the picture so that it can be tested without UIKit.
public final class YapDecodedImageCache<Image: AnyObject>: @unchecked Sendable {
    public struct Limits: Equatable, Sendable {
        /// How many pictures are kept.
        public var count: Int
        /// How many bytes they may take, decoded.
        public var cost: Int
        /// How many are decoded at the same time.
        public var decodes: Int

        public init(count: Int, cost: Int, decodes: Int) {
            self.count = max(1, count)
            self.cost = max(1, cost)
            self.decodes = max(1, decodes)
        }
    }

    private struct Key: Hashable {
        var name: String
        var size: Int
    }

    private struct Entry {
        var image: Image
        var cost: Int
        var lastUse: UInt64
    }

    /// A picture that is being decoded, or waits for its turn, and everyone waiting for it.
    private final class Job {
        let key: Key
        let generation: Int
        var waiters: [UInt64: CheckedContinuation<Image?, Never>] = [:]
        var hasStarted = false

        init(key: Key, generation: Int) {
            self.key = key
            self.generation = generation
        }
    }

    public let limits: Limits

    private let lock = NSLock()
    private let queue: OperationQueue
    // All of these under `lock`.
    private var entries: [Key: Entry] = [:]
    private var totalCost = 0
    private var clock: UInt64 = 0
    private var jobs: [Key: Job] = [:]
    /// How often each picture was dropped, so one decoded across a `forget` is not kept.
    private var dropped: [String: Int] = [:]
    private var decodeCount = 0

    public init(limits: Limits) {
        self.limits = limits
        queue = OperationQueue()
        queue.name = "com.yap-dictate.image-decoding"
        queue.maxConcurrentOperationCount = limits.decodes
        queue.qualityOfService = .userInitiated
    }

    // MARK: Reading

    public var count: Int { locked { entries.count } }
    public var cost: Int { locked { totalCost } }
    /// How many pictures were really decoded.
    public var decodes: Int { locked { decodeCount } }

    /// A picture that is already decoded, without waiting.
    public func ready(_ name: String, size: Int) -> Image? {
        locked { use(Key(name: name, size: size)) }
    }

    /// The picture, decoded if it has to be. `nil` when it cannot be, and when the task
    /// asking was cancelled before it was there.
    ///
    /// - Parameter decode: runs away from the main thread. Returns the picture and the
    ///   bytes it takes.
    public func image(
        _ name: String,
        size: Int,
        decode: @escaping @Sendable () -> (image: Image, cost: Int)?
    ) async -> Image? {
        let key = Key(name: name, size: size)
        let ticket: UInt64 = locked {
            clock += 1
            return clock
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                wait(for: key, ticket: ticket, continuation: continuation, decode: decode)
            }
        } onCancel: {
            giveUp(key, ticket: ticket)
        }
    }

    private func wait(
        for key: Key,
        ticket: UInt64,
        continuation: CheckedContinuation<Image?, Never>,
        decode: @escaping @Sendable () -> (image: Image, cost: Int)?
    ) {
        lock.lock()
        if let ready = use(key) {
            lock.unlock()
            continuation.resume(returning: ready)
            return
        }
        // Cancelled before it was in the list: `giveUp` found nobody to let go.
        if Task.isCancelled {
            lock.unlock()
            continuation.resume(returning: nil)
            return
        }
        if let job = jobs[key] {
            job.waiters[ticket] = continuation
            lock.unlock()
            return
        }
        let job = Job(key: key, generation: dropped[key.name] ?? 0)
        job.waiters[ticket] = continuation
        jobs[key] = job
        lock.unlock()
        queue.addOperation { [self] in run(job, decode) }
    }

    private func run(_ job: Job, _ decode: () -> (image: Image, cost: Int)?) {
        lock.lock()
        // Everybody has gone again.
        guard !job.waiters.isEmpty else {
            lock.unlock()
            return
        }
        job.hasStarted = true
        decodeCount += 1
        lock.unlock()

        let decoded = autoreleasepool { decode() }

        lock.lock()
        if jobs[job.key] === job { jobs[job.key] = nil }
        // Dropped while it was being decoded: shown this once, and not kept.
        if let decoded, job.generation == dropped[job.key.name] ?? 0 {
            keep(decoded.image, cost: decoded.cost, for: job.key)
        }
        let waiters = job.waiters.values
        job.waiters = [:]
        lock.unlock()
        for waiter in waiters { waiter.resume(returning: decoded?.image) }
    }

    private func giveUp(_ key: Key, ticket: UInt64) {
        lock.lock()
        guard let job = jobs[key], let waiter = job.waiters.removeValue(forKey: ticket) else {
            lock.unlock()
            return
        }
        // Not begun, and nobody wants it any more: the next one to ask starts afresh. One
        // that has begun is finished and kept, since most of the work is done.
        if job.waiters.isEmpty, !job.hasStarted { jobs[key] = nil }
        lock.unlock()
        waiter.resume(returning: nil)
    }

    // MARK: Letting Go

    /// Drops every size of a picture that was deleted.
    public func forget(_ name: String) {
        locked {
            dropped[name, default: 0] += 1
            for key in entries.keys where key.name == name { remove(key) }
            // Whoever asks from here on is not given what was read before the deletion.
            for key in jobs.keys where key.name == name { jobs[key] = nil }
        }
    }

    /// Lets go of the pictures used longest ago until at most `fraction` of the bytes
    /// allowed are taken. `0` lets go of all of them.
    public func trim(toFraction fraction: Double) {
        locked {
            evict(toCount: limits.count, cost: Int(Double(limits.cost) * min(1, max(0, fraction))))
        }
    }

    // MARK: Under The Lock

    private func locked<Result>(_ work: () -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    private func use(_ key: Key) -> Image? {
        guard var entry = entries[key] else { return nil }
        clock += 1
        entry.lastUse = clock
        entries[key] = entry
        return entry.image
    }

    private func keep(_ image: Image, cost: Int, for key: Key) {
        let cost = max(1, cost)
        remove(key)
        // Larger than everything together may be: shown, and not kept.
        guard cost <= limits.cost else { return }
        evict(toCount: limits.count - 1, cost: limits.cost - cost)
        clock += 1
        entries[key] = Entry(image: image, cost: cost, lastUse: clock)
        totalCost += cost
    }

    private func evict(toCount count: Int, cost: Int) {
        while entries.count > count || totalCost > cost,
              let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            remove(oldest.key)
        }
    }

    private func remove(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        totalCost -= entry.cost
    }
}
