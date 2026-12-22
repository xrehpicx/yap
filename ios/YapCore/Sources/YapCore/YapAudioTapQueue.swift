import Foundation

/// Takes audio off the thread it is delivered on. That thread must never wait for another
/// one and never allocate, so all it does is copy what it was given into memory that is
/// there already (`write`). Everything else happens on the reading side.
///
/// There are two lanes, each with a lock that is only ever *tried* by the writer. The
/// reading side holds one lane at a time, and only to swap a pointer or set a number, so
/// the other one is free. The writer tries them in turn, a few times at most: the reader
/// may just be moving from one to the other.
///
/// One writer, and one reader at a time: `take`, `open`, `closeAndDiscard` and the rest are
/// called under a lock of the reader's own.
public final class YapAudioTapQueue: @unchecked Sendable {
    /// Samples a lane has room for: four seconds at 48 kHz. The reader comes by every few
    /// hundredths of a second. Memory that was never needed is never touched.
    public static let maximumSampleCount = 192_000
    static let maximumPacketCount = 512
    /// How often the writer tries for a lane before it lets a buffer go.
    static let maximumAttempts = 16

    /// One buffer as the microphone delivered it.
    public struct Packet: Equatable, Sendable {
        /// When its first sample was taken, by the clock of `now`; `nil` if it did not say.
        public var uptime: TimeInterval?
        /// Which microphone set-up it came from: the writer's own number.
        public var source: Int
        var offset: Int
        public var count: Int
        /// When it was handed over, by the clock of `now`.
        public var arrivedAt: TimeInterval
    }

    private final class Block {
        let samples: UnsafeMutablePointer<Float>
        let packets: UnsafeMutablePointer<Packet>
        let capacity: Int
        var used = 0
        var packetCount = 0
        var refused = 0

        init(capacity: Int) {
            self.capacity = capacity
            // `calloc`: the pages are zero, and not there until they are written to.
            guard let memory = calloc(capacity, MemoryLayout<Float>.stride) else {
                fatalError("no memory for audio")
            }
            samples = memory.bindMemory(to: Float.self, capacity: capacity)
            // The half second that is used in practice is there from the start.
            samples.initialize(repeating: 0, count: min(capacity, 24_000))
            packets = .allocate(capacity: YapAudioTapQueue.maximumPacketCount)
        }

        deinit {
            wipe()
            free(samples)
            packets.deallocate()
        }

        func wipe() {
            // Not a plain store, which may be optimized away ahead of `free`.
            let bytes = used * MemoryLayout<Float>.stride
            memset_s(samples, bytes, 0, bytes)
            used = 0
            packetCount = 0
            refused = 0
        }
    }

    private final class Lane {
        let lock: UnsafeMutablePointer<os_unfair_lock>
        // All of it under `lock`.
        var block: Block
        /// How full it may get. Zero is closed.
        var limit = 0
        /// Nothing that arrives at this time or later is taken in.
        var closesAt = TimeInterval.infinity

        init(capacity: Int) {
            lock = .allocate(capacity: 1)
            lock.initialize(to: os_unfair_lock())
            block = Block(capacity: capacity)
        }

        deinit {
            lock.deinitialize(count: 1)
            lock.deallocate()
        }
    }

    public let capacity: Int
    private let first: Lane
    private let second: Lane
    // The reader's: the blocks that are not in a lane.
    private var firstSpare: Block
    private var secondSpare: Block
    /// Buffers there was no room for: the reader has not come by for seconds.
    public private(set) var refusedPacketCount = 0

    public init(capacity: Int = YapAudioTapQueue.maximumSampleCount) {
        self.capacity = max(1, capacity)
        first = Lane(capacity: self.capacity)
        second = Lane(capacity: self.capacity)
        firstSpare = Block(capacity: self.capacity)
        secondSpare = Block(capacity: self.capacity)
    }

    /// `ProcessInfo.systemUptime`, read without a call into Objective-C.
    public static func now() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    // MARK: The Audio Thread

    /// Copies one buffer in. Never waits and never allocates. Returns whether it was taken.
    ///
    /// - Parameters:
    ///   - stride: from one sample of the channel to the next.
    ///   - arrivedAt: `nil` is now. Not a default of `now()`: that is a static method, and
    ///     calling it from another module looks the class up first.
    @discardableResult
    public func write(
        _ samples: UnsafePointer<Float>,
        count: Int,
        stride: Int = 1,
        uptime: TimeInterval?,
        source: Int = 0,
        arrivedAt: TimeInterval? = nil
    ) -> Bool {
        guard count > 0, stride > 0 else { return false }
        let packet = Packet(
            uptime: uptime, source: source, offset: 0, count: count, arrivedAt: arrivedAt ?? Self.now()
        )
        var attempt = 0
        while attempt < Self.maximumAttempts {
            let lane = attempt % 2 == 0 ? first : second
            if os_unfair_lock_trylock(lane.lock) {
                defer { os_unfair_lock_unlock(lane.lock) }
                return Self.add(samples, stride: stride, packet: packet, to: lane)
            }
            attempt += 1
        }
        return false
    }

    private static func add(
        _ samples: UnsafePointer<Float>,
        stride: Int,
        packet: Packet,
        to lane: Lane
    ) -> Bool {
        guard lane.limit > 0, packet.arrivedAt < lane.closesAt else { return false }
        let block = lane.block
        let end = block.used + packet.count
        // One buffer always fits an empty lane, however low the limit is.
        guard end <= block.capacity, end <= lane.limit || block.used == 0,
              block.packetCount < maximumPacketCount else {
            block.refused += 1
            return false
        }
        let target = block.samples + block.used
        if stride == 1 {
            target.update(from: samples, count: packet.count)
        } else {
            var index = 0
            while index < packet.count {
                target[index] = samples[index * stride]
                index += 1
            }
        }
        var placed = packet
        placed.offset = block.used
        (block.packets + block.packetCount).initialize(to: placed)
        block.packetCount += 1
        block.used = end
        return true
    }

    // MARK: The Reading Side

    /// Lets audio in from here on. What is waiting stays.
    ///
    /// - Parameters:
    ///   - limit: how many samples may be waiting at once.
    ///   - closesAt: nothing that arrives at this time or later is let in, whether or not
    ///     the reader gets to run by then.
    public func open(
        limit: Int = YapAudioTapQueue.maximumSampleCount,
        closesAt: TimeInterval = .infinity
    ) {
        for lane in [first, second] {
            os_unfair_lock_lock(lane.lock)
            lane.limit = max(1, limit)
            lane.closesAt = closesAt
            os_unfair_lock_unlock(lane.lock)
        }
    }

    /// Lets nothing in from here on, and overwrites what is waiting with zeros, before it
    /// returns.
    public func closeAndDiscard() {
        swapOut(closing: true)
        firstSpare.wipe()
        secondSpare.wipe()
    }

    /// Hands over everything that is waiting, in the order it arrived, and overwrites it
    /// with zeros afterwards. The samples are only there during the call.
    ///
    /// The microphone may deliver a hundredth of a second at a time. Buffers that lie next
    /// to each other can be handed over as one, with the first one's packet.
    ///
    /// - Parameters:
    ///   - limit: the most samples to put together.
    ///   - joins: whether the second of two buffers in a row may be added to the first.
    public func take(
        joiningUpTo limit: Int = 0,
        where joins: (Packet, Packet) -> Bool = { _, _ in true },
        _ body: (UnsafeBufferPointer<Float>, Packet) -> Void
    ) {
        swapOut(closing: false)
        refusedPacketCount += firstSpare.refused + secondSpare.refused
        var a = 0
        var b = 0
        while a < firstSpare.packetCount || b < secondSpare.packetCount {
            let takesFirst = b == secondSpare.packetCount || (a < firstSpare.packetCount
                && firstSpare.packets[a].arrivedAt <= secondSpare.packets[b].arrivedAt)
            let block = takesFirst ? firstSpare : secondSpare
            let other = takesFirst ? secondSpare : firstSpare
            let otherIndex = takesFirst ? b : a
            let nextOther = otherIndex < other.packetCount ? other.packets[otherIndex].arrivedAt : .infinity
            var index = takesFirst ? a : b
            let packet = block.packets[index]
            var last = packet
            var count = packet.count
            index += 1
            while index < block.packetCount {
                let next = block.packets[index]
                guard count + next.count <= limit, next.arrivedAt < nextOther, joins(last, next) else { break }
                count += next.count
                last = next
                index += 1
            }
            if takesFirst { a = index } else { b = index }
            body(UnsafeBufferPointer(start: block.samples + packet.offset, count: count), packet)
        }
        firstSpare.wipe()
        secondSpare.wipe()
    }

    /// Starts counting again.
    public func resetRefusedPacketCount() {
        refusedPacketCount = 0
    }

    private func swapOut(closing: Bool) {
        os_unfair_lock_lock(first.lock)
        swap(&first.block, &firstSpare)
        if closing { first.limit = 0 }
        os_unfair_lock_unlock(first.lock)
        os_unfair_lock_lock(second.lock)
        swap(&second.block, &secondSpare)
        if closing { second.limit = 0 }
        os_unfair_lock_unlock(second.lock)
    }

    // MARK: For The Tests

    /// Runs `body` while the reader holds the first lane.
    func whileHoldingFirstLane(_ body: () -> Void) {
        os_unfair_lock_lock(first.lock)
        body()
        os_unfair_lock_unlock(first.lock)
    }

    /// Whether every sample of every block is zero, in use or not. Nobody may be writing.
    var isStorageZeroed: Bool {
        [first.block, second.block, firstSpare, secondSpare].allSatisfy { block in
            (0..<block.capacity).allSatisfy { block.samples[$0] == 0 }
        }
    }
}
