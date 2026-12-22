import AVFoundation
import Foundation

/// Which recording a mute or unmute belongs to, and its place among all that were made.
struct MeetingMuteStamp: Equatable, Sendable {
    /// Goes up with every recording that begins or ends.
    var generation: Int
    /// Goes up with every squeeze, every press of the Mute chip and every recording. It never
    /// goes back.
    var sequence: UInt64
}

/// Whether the mic is muted as the UI and the room are told. News of it comes in on the main
/// thread, not always in the order in which it was made: what is older than what is known, or of
/// another recording, is refused.
struct MeetingMuteState {
    private(set) var isMuted = false
    /// `nil` when nothing is being recorded.
    private var last: MeetingMuteStamp?

    /// A recording has begun, unmuted.
    mutating func begin(at stamp: MeetingMuteStamp) {
        isMuted = false
        last = stamp
    }

    /// Returns whether anything has changed.
    mutating func apply(_ muted: Bool, at stamp: MeetingMuteStamp) -> Bool {
        guard let last, stamp.generation == last.generation, stamp.sequence >= last.sequence else { return false }
        self.last = stamp
        guard isMuted != muted else { return false }
        isMuted = muted
        return true
    }

    mutating func end() {
        self = MeetingMuteState()
    }
}

/// A squeeze of an AirPods stem mutes the user's own microphone while a meeting is recorded,
/// and squeezing again unmutes it. Call audio is recorded all the while.
///
/// On a Mac the app does the muting itself: macOS says that the input is to be muted and Yap
/// silences the mic track at its source (`CollabSourceZeroGate`). Muting in Yap is passed on to
/// macOS the same way round, so that the next squeeze unmutes.
///
/// `begin`, `setMuted` and `end` are called on the main thread. The calls into macOS are made
/// in that order on a queue of their own: starting a recording does not wait for them.
///
/// Each mute and unmute gets its number (`MeetingMuteStamp`) as it is made, before anything can
/// hold it up. The gate and `MeetingController` refuse one that comes after a later one.
final class MeetingStemMute: @unchecked Sendable {
    /// What macOS offers for it. A test brings its own.
    struct System {
        /// Sets who is told, on any thread, that the input is to be muted or unmuted.
        var setHandler: ((@Sendable (Bool) -> Bool)?) throws -> Void
        var setMuted: (Bool) throws -> Void
        /// Whether the input is muted as far as macOS knows.
        var isMuted: () -> Bool

        static let audioApplication = System(
            setHandler: { handler in
                guard #available(macOS 14.0, *) else { return }
                try AVAudioApplication.shared.setInputMuteStateChangeHandler(handler)
            },
            setMuted: { muted in
                guard #available(macOS 14.0, *) else { return }
                try AVAudioApplication.shared.setInputMuted(muted)
            },
            isMuted: {
                guard #available(macOS 14.0, *) else { return false }
                return AVAudioApplication.shared.isInputMuted
            }
        )
    }

    private let system: System
    private let queue = DispatchQueue(label: "yap.meeting.stem-mute", qos: .userInitiated)
    private let lock = NSLock()
    /// Goes up with every recording that begins or ends: what macOS says to an earlier one is
    /// not for this one.
    private var generation = 0
    /// Goes up with every mute, unmute and recording.
    private var sequence: UInt64 = 0
    /// The last that Yap itself asked of macOS. An earlier one that has not gone out is dropped.
    private var lastRequest: UInt64 = 0
    /// The last request that macOS has carried out: it said so itself once it had been told.
    private var lastTaken: UInt64 = 0
    /// What macOS has been told and has not answered yet, oldest first. It calls the handler for
    /// that as for a squeeze, and nothing says when: while it is being told, or long after. The
    /// answer is not newer than the request it belongs to, and does not undo a later one.
    private var unanswered: [(muted: Bool, stamp: MeetingMuteStamp)] = []
    private var isActive = false
    /// The gate of the recording that is on, and what it knows that recording by.
    private var claim: (gate: CollabSourceZeroGate, owner: Int)?
    private let willSilence: @Sendable (Bool) -> Void
    private let checkDelay: TimeInterval

    /// - Parameters:
    ///   - checkDelay: how long after a call that was refused macOS is asked how things are.
    ///   - willSilence: runs on macOS's thread just before the mic is silenced or heard again. A
    ///     test holds a squeeze up there.
    init(
        system: System = .audioApplication, checkDelay: TimeInterval = 0.3,
        willSilence: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        self.system = system
        self.checkDelay = checkDelay
        self.willSilence = willSilence
    }

    /// A recording has begun, unmuted.
    /// - Parameters:
    ///   - gate: silences the mic, or lets it be heard, at once and on any thread. It is the
    ///     same one for every recording, so a squeeze that was held up may reach it when the next
    ///     recording is on: the gate itself refuses that.
    ///   - onChange: the same news for the UI, on the main thread.
    /// - Returns: the recording's own stamp. Everything made in it comes later.
    @discardableResult
    func begin(
        gate: CollabSourceZeroGate, onChange: @escaping (Bool, MeetingMuteStamp) -> Void
    ) -> MeetingMuteStamp {
        let owner = gate.claimMute()
        let begun = advance(active: true, claim: (gate, owner))
        queue.async { [self] in
            do {
                try system.setHandler { [weak self] muted in
                    guard let self, let call = self.receive(muted, in: begun.generation) else { return true }
                    self.willSilence(muted)
                    if call.stamp.generation == begun.generation,
                       gate.setMuted(muted, owner: owner, sequence: call.stamp.sequence) {
                        self.report(muted, at: call.stamp, to: onChange)
                    } else {
                        self.check(after: call.sequence, gate: gate, owner: owner, onChange: onChange)
                    }
                    return true
                }
                // A squeeze before the recording is not a mute of it. macOS takes this only
                // once there is a handler.
                try tell(false, request: begun)
            } catch {
                Log.info("meeting: AirPods stem mute is unavailable (\((error as NSError).code))")
            }
        }
        return begun
    }

    /// Muted or unmuted in Yap: silences the mic, or lets it be heard, at once, and tells macOS.
    /// Returns `nil`, having changed nothing, when nothing is being recorded or a squeeze has
    /// come in between.
    @discardableResult
    func setMuted(_ muted: Bool) -> MeetingMuteStamp? {
        lock.lock()
        let claim = isActive ? claim : nil
        sequence += 1
        if claim != nil { lastRequest = sequence }
        let stamp = MeetingMuteStamp(generation: generation, sequence: sequence)
        lock.unlock()
        guard let claim, claim.gate.setMuted(muted, owner: claim.owner, sequence: stamp.sequence) else { return nil }
        queue.async { [self] in try? tell(muted, request: stamp) }
        return stamp
    }

    /// The recording is over.
    func end() {
        lock.lock()
        let active = isActive
        let claim = claim
        lock.unlock()
        guard active else { return }
        let ended = advance(active: false, claim: nil)
        if let claim {
            claim.gate.releaseMute(owner: claim.owner)
        }
        queue.async { [self] in
            // Left to the next recording when that has begun by now: it begins with the same.
            try? tell(false, request: ended)
            try? system.setHandler(nil)
        }
    }

    /// Waits until macOS has been told everything so far. For tests.
    func waitForSystem() {
        queue.sync {}
    }

    @discardableResult
    private func advance(active: Bool, claim: (gate: CollabSourceZeroGate, owner: Int)?) -> MeetingMuteStamp {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        sequence += 1
        lastRequest = sequence
        isActive = active
        self.claim = claim
        // An answer to the recording before may still come. One from further back will not.
        unanswered.removeAll { $0.stamp.generation < generation - 2 }
        return MeetingMuteStamp(generation: generation, sequence: sequence)
    }

    /// macOS has called the handler of the recording `other`. `nil` when that one is over.
    ///
    /// `stamp` is that of the request it answers, of this recording or the one before, and a new
    /// one for a squeeze. `sequence` is the number of the call itself.
    private func receive(_ muted: Bool, in other: Int) -> (stamp: MeetingMuteStamp, sequence: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        var answered: MeetingMuteStamp?
        if let index = unanswered.firstIndex(where: { $0.muted == muted }) {
            answered = unanswered.remove(at: index).stamp
        }
        guard isActive, generation == other else { return nil }
        sequence += 1
        return (answered ?? MeetingMuteStamp(generation: generation, sequence: sequence), sequence)
    }

    /// A call that was refused as an old answer looks the same as a squeeze whose turn it was,
    /// if macOS never gave that answer. Which of the two it was shows a moment later: macOS then
    /// is as Yap has it, or as the squeeze left it. Whatever has been made since `sequence`
    /// settles it as well, and nothing is asked.
    private func check(
        after sequence: UInt64, gate: CollabSourceZeroGate, owner: Int,
        onChange: @escaping (Bool, MeetingMuteStamp) -> Void
    ) {
        queue.asyncAfter(deadline: .now() + checkDelay) { [weak self] in
            guard let self, let stamp = self.stampForCheck(after: sequence) else { return }
            let muted = self.system.isMuted()
            guard gate.setMuted(muted, owner: owner, sequence: stamp.sequence) else { return }
            self.report(muted, at: stamp, to: onChange)
        }
    }

    /// `nil` when there is nothing to check, or when macOS has not carried out the last request:
    /// what it has then is older than what the user asked for.
    private func stampForCheck(after other: UInt64) -> MeetingMuteStamp? {
        lock.lock()
        defer { lock.unlock() }
        guard isActive, sequence == other, lastTaken == lastRequest else { return nil }
        sequence += 1
        return MeetingMuteStamp(generation: generation, sequence: sequence)
    }

    private func report(
        _ muted: Bool, at stamp: MeetingMuteStamp, to onChange: @escaping (Bool, MeetingMuteStamp) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(stamp.generation) else { return }
            onChange(muted, stamp)
        }
    }

    /// On the queue. Tells macOS what `request` asked for, unless there is a later request. It
    /// counts as made now: a squeeze since the request was before it, for macOS as well.
    private func tell(_ muted: Bool, request: MeetingMuteStamp) throws {
        lock.lock()
        guard request.sequence == lastRequest else {
            lock.unlock()
            return
        }
        sequence += 1
        let stamp = MeetingMuteStamp(generation: request.generation, sequence: sequence)
        unanswered.append((muted, stamp))
        lock.unlock()
        do {
            try system.setMuted(muted)
        } catch {
            // Not done, so there is no answer to come.
            lock.withLock { unanswered.removeAll { $0.stamp == stamp } }
            throw error
        }
        guard system.isMuted() == muted else { return }
        lock.withLock { lastTaken = request.sequence }
    }

    private func isCurrent(_ other: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActive && generation == other
    }
}
