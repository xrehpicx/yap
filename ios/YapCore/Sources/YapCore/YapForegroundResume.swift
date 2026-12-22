import Foundation

// Coming back to Yap.
//
// When Yap comes forward again it reads what the shared container holds, brings the
// microphone back if iOS took it, and asks the paired Macs what they are doing. All of that
// starts on the main thread, in the same moment the first touch arrives. Anything slow in
// it is a Yap that is on screen and does not answer.
//
// These are the rules that keep that moment short. They are here, away from UIKit and
// AVFoundation, so they can be tested:
//
// - what is stored is only taken over when it is not what Yap already has
//   (`YapStoredValue`), because taking it over rebuilds everything that is made from it;
// - a burst of "the store changed" notices is one reload (`YapBurstCoalescer`);
// - a microphone that was started off the main thread is only called running when nothing
//   stopped it or took it away while it was starting (`YapEngineStartLedger`), and what
//   is asked of it is done in the order it was asked in (`YapEngineLane`);
// - a loop that waits by polling ends when its task is cancelled, instead of spinning
//   (`YapPolling`).

// MARK: - Taking Over What Is Stored

public enum YapStoredValue {
    /// Hands `stored` to `adopt` when it is not what is already held, and only then.
    /// Returns whether it did.
    ///
    /// The app model's turns, dictations and marks are `@Published`, and a published value
    /// announces every assignment, the ones that change nothing included. Each of those
    /// announcements rebuilds Vibes, the Meetings library and the Ambient timeline, on
    /// the main thread, from every turn there is. Yap reads the shared container every
    /// time it comes forward and every time anything is saved, and nearly every time what
    /// it reads is what it has.
    @discardableResult
    public static func adopt<Value: Equatable>(
        _ stored: Value,
        over current: Value,
        _ adopt: (Value) -> Void
    ) -> Bool {
        guard stored != current else { return false }
        adopt(stored)
        return true
    }
}

// MARK: - A Burst Of Notices

/// Turns a burst of notices into one piece of work.
///
/// Every save posts `storeUpdated`, and a Darwin notification is delivered to the process
/// that posted it as well. A sync that merges dictations, turns and vocabulary saves three
/// times in one go; Yap coming forward after Yap Keyboard was used finds several notices
/// waiting. Each used to be a reload of its own, one after another on the main thread.
///
/// `note()` says whether work has to be scheduled for a notice. The scheduled work calls
/// `begin()` as its first step, before it reads anything: a notice that arrives after that
/// may be about something the work has already read past, so it gets work of its own.
/// Nothing is ever left unread, and a burst costs one reload instead of one each.
public final class YapBurstCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var isScheduled = false

    public init() {}

    /// A notice arrived. `true` when the caller has to schedule the work; `false` when
    /// work that is scheduled and has not begun yet covers this notice too.
    public func note() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isScheduled else { return false }
        isScheduled = true
        return true
    }

    /// The scheduled work is starting. Call it before the first read.
    public func begin() {
        lock.lock()
        isScheduled = false
        lock.unlock()
    }
}

// MARK: - A Microphone Started Off The Main Thread

/// Says what a microphone start is worth by the time it reports back.
///
/// Activating the audio session and starting the audio engine block the thread they are
/// called on, sometimes for seconds (a Bluetooth route coming up, another app letting go
/// of the microphone). They are done on a queue of their own, one at a time and in the
/// order they were asked for. The main thread is free meanwhile, which means things can
/// happen there between a start being asked for and its answer:
///
/// - the engine is let go of (the dictation was cancelled, the bridge switched off). The
///   stop is queued behind the start and takes the engine down again, so the start's
///   "running" is already untrue when it arrives;
/// - iOS takes the microphone (a call begins, media services are reset). The start may
///   have gone through a moment before, and the engine is stopped all the same.
///
/// A start takes a ticket when it is asked for and shows it when it comes back.
public struct YapEngineStartLedger: Equatable, Sendable {
    public struct Ticket: Equatable, Sendable {
        fileprivate var stops: UInt64
        fileprivate var losses: UInt64
    }

    public enum Verdict: Equatable, Sendable {
        /// Nothing happened meanwhile: the engine is running.
        case stands
        /// The engine was let go of while it was starting. Nobody is to be told it runs.
        case stopped
        /// iOS took the microphone while it was starting. Whether the engine runs has to
        /// be looked at again before anybody is told so.
        case lost
    }

    private var stops: UInt64 = 0
    private var losses: UInt64 = 0

    public init() {}

    /// A start is being asked for.
    public func begin() -> Ticket {
        Ticket(stops: stops, losses: losses)
    }

    /// The engine was let go of: its stop has been queued.
    public mutating func engineStopped() {
        stops &+= 1
    }

    /// iOS took the microphone away: taking down what is left of the engine has been
    /// queued, behind every start asked for before now.
    public mutating func engineLost() {
        losses &+= 1
    }

    /// What the start that took `ticket` is worth now. Being let go of counts before
    /// being taken away: an engine nobody wants is not looked at again.
    public func verdict(for ticket: Ticket) -> Verdict {
        if ticket.stops != stops { return .stopped }
        if ticket.losses != losses { return .lost }
        return .stands
    }
}

// MARK: - The Order Things Are Asked Of The Engine In

/// One serial queue for the audio engine, where everything is done in the order it was
/// asked for.
///
/// `YapEngineStartLedger` says a start is worth nothing when the engine was let go of or
/// taken away while it was starting. That is only true to the engine when the teardown
/// really is behind the start on the queue. So `start` and `enqueue` put their work on the
/// queue before they return, in the caller's own turn: a start asked for on the main
/// actor, and a teardown asked for there a moment later, run in that order, whether the
/// start has begun by then or is still waiting for the queue. (An `async` method would
/// first leave the caller's actor, and could reach the queue after the teardown: the
/// engine would then come up behind it and stay up, with nobody knowing.)
///
/// The starts are numbered in the order they were made. `enqueue(unlessStartedAfter:)`
/// is for cleaning up after one of them: it does nothing when a later start has been made
/// by the time its turn comes, so it never takes down an engine somebody else brought up.
public final class YapEngineLane: @unchecked Sendable {
    /// How a start ended, and which one it was on the queue.
    public struct Start<Outcome> {
        public let order: UInt64
        public let outcome: Outcome
    }

    private let queue: DispatchQueue
    // Only ever touched on `queue`.
    private var startsMade: UInt64 = 0

    public init(label: String, qos: DispatchQoS = .userInitiated) {
        queue = DispatchQueue(label: label, qos: qos)
    }

    /// Queues a start. It is on the queue when this returns; `answer` is called there
    /// once the start has been made.
    public func start<Outcome>(
        _ work: @escaping () -> Outcome,
        answer: @escaping (Start<Outcome>) -> Void
    ) {
        queue.async {
            let outcome = work()
            self.startsMade += 1
            answer(Start(order: self.startsMade, outcome: outcome))
        }
    }

    /// Queues anything else: a teardown, a note about the engine. On the queue when this
    /// returns.
    public func enqueue(_ work: @escaping () -> Void) {
        queue.async(execute: work)
    }

    /// Queues `work` for the start numbered `order`. Skipped when a later start has been
    /// made by the time its turn comes.
    public func enqueue(unlessStartedAfter order: UInt64, _ work: @escaping () -> Void) {
        queue.async {
            guard self.startsMade == order else { return }
            work()
        }
    }

    /// Does `work` on the queue, behind everything that is on it by then, and waits for it.
    /// That can take seconds: never called on the main thread, nor on the queue itself.
    public func wait<Value>(_ work: () throws -> Value) rethrows -> Value {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return try queue.sync(execute: work)
    }

    /// Asks the queue something, behind everything that is on it by then.
    public func value<Value>(_ work: @escaping () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }
}

// MARK: - Waiting By Polling

public enum YapPolling {
    /// Waits `seconds`. `true` when they have passed; `false`, at once, when the task that
    /// is waiting has been cancelled, before the wait or during it.
    ///
    /// `try? await Task.sleep(…)` returns at once in a task that has been cancelled, and
    /// says nothing about it. A loop that polls with it
    /// (`while !done, now < deadline { try? await Task.sleep(…) }`) then stops waiting and
    /// starts spinning: tens of thousands of turns a second, on the main actor when that
    /// is where the loop is, until its deadline, or for ever when it has none. Everything
    /// else that wants the main actor in that time has to get in between two turns of it.
    /// iOS can cancel an App Intent's task while the intent is still running.
    ///
    /// The answer is not to be dropped: a loop that polls with this ends when it is
    /// `false`. Nobody is waiting for a cancelled task's answer any more.
    ///
    ///     while !done, Date() < deadline {
    ///         guard await YapPolling.pause(0.05) else { break }
    ///     }
    public static func pause(_ seconds: TimeInterval) async -> Bool {
        guard !Task.isCancelled else { return false }
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            return true
        } catch {
            return false
        }
    }
}
