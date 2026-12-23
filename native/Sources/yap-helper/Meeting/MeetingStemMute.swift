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
/// and squeezing again unmutes it. Call audio is recorded all the while. Or it marks the moment:
/// `setMode` says which.
///
/// It is off until then, and off is the default ("AirPods Stem Pinch" in Settings). While it is,
/// macOS is told nothing and asked nothing: there is no handler, and the app's input mute is not
/// touched. Muting in Yap silences the mic at its source all the same.
///
/// On a Mac the app does the muting itself: macOS says that the input is to be muted and Yap
/// silences the mic track at its source (`CollabSourceZeroGate`). Muting in Yap is passed on to
/// macOS the same way round, so that the next squeeze unmutes.
///
/// `begin`, `setMuted` and `end` are called on the main thread. The calls into macOS are made
/// in that order on a queue of their own: starting a recording does not wait for them.
///
/// Where two quick squeezes mark the moment, a squeeze that mutes does so at once, and the second
/// one unmutes again. One that is to unmute waits until no second one can come, with the mic
/// silenced and macOS told that it still is: nobody is heard for the length of a pair just
/// because they marked something.
///
/// Each mute and unmute gets its number (`MeetingMuteStamp`) as it is made, before anything can
/// hold it up. The gate and `MeetingController` refuse one that comes after a later one. A squeeze
/// that is held up while the setting is switched does nothing any more.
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
    /// The input is muted as far as macOS knows, and because of Yap: it said so, or took the
    /// squeeze that did it for its own. Only such a mute is lifted when this is switched off.
    private var ownsMute = false
    /// What `ownsMute` was last decided by. Something older does not change it.
    private var ownedAt: UInt64 = 0
    private var isActive = false
    /// The gate of the recording that is on, what it knows that recording by, and who is told.
    private struct Claim {
        let gate: CollabSourceZeroGate
        let owner: Int
        let onChange: (Bool, MeetingMuteStamp) -> Void
    }
    private var claim: Claim?
    /// What a squeeze does. `nil`: nothing, and macOS is left alone.
    private var mode: AirPodsStemPinchMode?
    /// Goes up with every change of `mode`: what was squeezed under another is not acted on.
    private var modeChanges = 0
    /// macOS has a handler of Yap's, or is about to be given one.
    private var isListening = false
    private var pinches = StemPinchDetector()
    /// The squeeze that is to unmute, by its number, while it waits for a second one. The gate
    /// stays closed.
    private var heldUnmute: UInt64?
    /// When there last was what may be a squeeze that is to unmute, or a late answer, and macOS has
    /// not been asked which. Another squeeze soon after it is the second one, and does not unmute.
    private var doubtfulUnmute: TimeInterval?
    private let heldUnmuteDelay: TimeInterval
    private let uptime: () -> TimeInterval
    /// The stem was squeezed to mark the moment. On the main thread, and set there before the
    /// first recording.
    var onMark: () -> Void = {}
    private let willSilence: @Sendable (Bool) -> Void
    private let checkDelay: TimeInterval

    /// - Parameters:
    ///   - mode: what a squeeze does, until `setMode` says otherwise. Nothing, unless told.
    ///   - checkDelay: how long after a call that was refused macOS is asked how things are.
    ///   - heldUnmuteDelay: how long a squeeze that is to unmute waits for a second one.
    ///   - willSilence: runs on macOS's thread just before the mic is silenced or heard again. A
    ///     test holds a squeeze up there.
    init(
        system: System = .audioApplication, mode: AirPodsStemPinchMode? = nil, checkDelay: TimeInterval = 0.3,
        heldUnmuteDelay: TimeInterval = StemPinchDetector.doublePinchWindow,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        willSilence: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        self.system = system
        self.mode = mode
        self.checkDelay = checkDelay
        self.heldUnmuteDelay = heldUnmuteDelay
        self.uptime = uptime
        self.willSilence = willSilence
    }

    /// "AirPods Stem Pinch" in Settings: what a squeeze does, or `nil` for nothing at all. On the
    /// main thread, and at once, also while something is being recorded. Switched off, the handler
    /// is taken away, and before that a mute of Yap's own is lifted. One that is not Yap's stays:
    /// macOS is told nothing about it. A mic that is muted in Yap stays muted: switching this off
    /// is not a reason to record somebody. Nor does a squeeze that macOS has told of before this
    /// change the mic after it, however long it was held up.
    func setMode(_ next: AirPodsStemPinchMode?) {
        lock.lock()
        guard mode != next else { return lock.unlock() }
        mode = next
        modeChanges += 1
        endPair()
        guard isActive, let claim else { return lock.unlock() }
        let wasListening = isListening
        isListening = next != nil
        sequence += 1
        lastRequest = sequence
        claim.gate.refuseMutes(before: sequence, owner: claim.owner)
        let request = MeetingMuteStamp(generation: generation, sequence: sequence)
        lock.unlock()
        let muted = next?.mutes == true && claim.gate.isMuted
        if next != nil, !wasListening {
            listen(for: claim, muted: muted, request: request)
        } else if next != nil {
            queue.async { [self] in try? tell(muted, request: request) }
        } else if wasListening {
            stopListening(request: request, liftsOnlyOwnMute: true)
        }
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
        let claim = Claim(gate: gate, owner: gate.claimMute(), onChange: onChange)
        let begun = advance(active: true, claim: claim)
        let listens = lock.withLock {
            isListening = mode != nil
            return isListening
        }
        if listens {
            // A squeeze before the recording is not a mute of it.
            listen(for: claim, muted: false, request: begun)
        }
        return begun
    }

    /// Asks macOS for the squeezes of the recording that `request` is of, and tells it whether
    /// the mic is muted now.
    private func listen(for claim: Claim, muted: Bool, request: MeetingMuteStamp) {
        queue.async { [self] in
            do {
                try system.setHandler { [weak self] muted in
                    self?.answer(muted, in: request.generation, claim: claim)
                    return true
                }
                // macOS takes this only once there is a handler.
                try tell(muted, request: request)
            } catch {
                Log.info("meeting: AirPods stem pinch is unavailable (\((error as NSError).code))")
            }
        }
    }

    /// - Parameter liftsOnlyOwnMute: a mute that is not Yap's stays. It does when this is switched
    ///   off, and not at the end of a recording, which leaves nothing muted.
    private func stopListening(request: MeetingMuteStamp, liftsOnlyOwnMute: Bool = false) {
        queue.async { [self] in
            // Asked here: what was on its way to macOS before this has got there or been dropped.
            if !liftsOnlyOwnMute || lock.withLock({ ownsMute }) {
                // Left to the next recording when that has begun by now: it begins with the same.
                try? tell(false, request: request)
            }
            try? system.setHandler(nil)
        }
    }

    /// macOS has called the handler: for a squeeze, or for what Yap has told it.
    private func answer(_ muted: Bool, in generation: Int, claim: Claim) {
        guard let call = receive(muted, in: generation, claim: claim) else { return }
        switch call.effect {
        case .setsGate:
            willSilence(muted)
            if set(muted, by: call, in: generation, claim: claim) {
                report(muted, at: call.stamp, to: claim.onChange)
            } else {
                check(after: call, claim: claim)
            }
        case .check:
            check(after: call, claim: claim)
        case .leavesGate:
            // The squeeze has switched the mute as far as macOS and the AirPods know, and Yap is
            // as it was.
            tellSystem(call.mode.mutes, as: call)
            if let held = call.held { unmuteLater(held, claim: claim) }
        case .nothing:
            break
        }
        if call.marks { mark(by: call) }
    }

    private func mark(by call: Call) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(call.stamp.generation), self.isCurrent(call) else { return }
            self.onMark()
        }
    }

    /// Whether the squeeze still counts is asked under the lock that `setMode` and `end` take, and
    /// the gate is changed under it too: neither can come in between.
    private func set(_ muted: Bool, by call: Call, in generation: Int, claim: Claim) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard isActive, generation == self.generation, call.stamp.generation == generation,
              call.modeChanges == modeChanges,
              claim.gate.setMuted(muted, owner: claim.owner, sequence: call.stamp.sequence) else { return false }
        noteOwnMuteLocked(muted, at: call.stamp.sequence)
        return true
    }

    /// No second squeeze has come once a pair's time is up: the first one unmutes.
    private func unmuteLater(_ held: UInt64, claim: Claim) {
        queue.asyncAfter(deadline: .now() + heldUnmuteDelay) { [weak self] in
            guard let self, let stamp = self.releaseHeldUnmute(held, claim: claim) else { return }
            self.report(false, at: stamp, to: claim.onChange)
            try? self.tell(false, request: stamp)
        }
    }

    /// `nil` when something has come in between: a second squeeze, the Mute chip, a change of the
    /// setting or the end of the recording.
    private func releaseHeldUnmute(_ held: UInt64, claim: Claim) -> MeetingMuteStamp? {
        lock.lock()
        defer { lock.unlock() }
        guard isActive, heldUnmute == held else { return nil }
        endPair()
        sequence += 1
        guard claim.gate.setMuted(false, owner: claim.owner, sequence: sequence) else { return nil }
        lastRequest = sequence
        return MeetingMuteStamp(generation: generation, sequence: sequence)
    }

    /// Under the lock.
    private func endPair() {
        pinches.reset()
        heldUnmute = nil
        doubtfulUnmute = nil
    }

    private func noteOwnMute(_ muted: Bool, at sequence: UInt64) {
        lock.withLock { noteOwnMuteLocked(muted, at: sequence) }
    }

    private func noteOwnMuteLocked(_ muted: Bool, at sequence: UInt64) {
        guard sequence >= ownedAt else { return }
        ownsMute = muted
        ownedAt = sequence
    }

    /// Puts macOS back after a squeeze that has not changed Yap.
    private func tellSystem(_ muted: Bool, as call: Call) {
        lock.lock()
        // Switched or ended since: `setMode` and `end` see to macOS themselves.
        guard isActive, call.stamp.generation == generation, call.modeChanges == modeChanges else {
            return lock.unlock()
        }
        sequence += 1
        lastRequest = sequence
        let request = MeetingMuteStamp(generation: generation, sequence: sequence)
        lock.unlock()
        queue.async { [self] in try? tell(muted, request: request) }
    }

    /// Muted or unmuted in Yap: silences the mic, or lets it be heard, at once, and tells macOS
    /// if a squeeze is to unmute it again.
    /// Returns `nil`, having changed nothing, when nothing is being recorded or a squeeze has
    /// come in between.
    @discardableResult
    func setMuted(_ muted: Bool) -> MeetingMuteStamp? {
        lock.lock()
        defer { lock.unlock() }
        guard isActive, let claim else { return nil }
        endPair()
        sequence += 1
        let tellsSystem = mode?.mutes == true
        if tellsSystem { lastRequest = sequence }
        let stamp = MeetingMuteStamp(generation: generation, sequence: sequence)
        guard claim.gate.setMuted(muted, owner: claim.owner, sequence: stamp.sequence) else { return nil }
        if tellsSystem {
            queue.async { [self] in try? tell(muted, request: stamp) }
        }
        return stamp
    }

    /// The recording is over.
    func end() {
        lock.lock()
        let active = isActive
        let claim = claim
        let wasListening = isListening
        isListening = false
        lock.unlock()
        guard active else { return }
        let ended = advance(active: false, claim: nil)
        if let claim {
            claim.gate.releaseMute(owner: claim.owner)
        }
        if wasListening {
            stopListening(request: ended)
        }
    }

    /// Waits until macOS has been told everything so far. For tests.
    func waitForSystem() {
        queue.sync {}
    }

    @discardableResult
    private func advance(active: Bool, claim: Claim?) -> MeetingMuteStamp {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        sequence += 1
        lastRequest = sequence
        isActive = active
        self.claim = claim
        endPair()
        // An answer to the recording before may still come. One from further back will not.
        unanswered.removeAll { $0.stamp.generation < generation - 2 }
        return MeetingMuteStamp(generation: generation, sequence: sequence)
    }

    /// One call of the handler.
    private struct Call {
        /// That of the request it answers, of this recording or the one before, and a new one for
        /// a squeeze.
        var stamp: MeetingMuteStamp
        /// The number of the call itself.
        var sequence: UInt64
        var mode: AirPodsStemPinchMode
        var modeChanges: Int
        var effect = Effect.setsGate
        var marks = false
        /// The number of the squeeze, when it is to unmute if no second one comes.
        var held: UInt64?
        /// When it came, if it is to be checked whether it was a squeeze that is to unmute.
        var doubtfulAt: TimeInterval?
        /// If it was one, it was the second of two squeezes while already muted.
        var isSecond = false
        /// If it was one, it is the second squeeze of a pair whose first squeeze muted an open mic:
        /// confirming it unmutes back to open and marks the moment.
        var completesMutePair = false

        enum Effect {
            /// The mic is silenced, or heard again.
            case setsGate
            /// The mic stays as it is, and macOS is put right.
            case leavesGate
            /// Nobody can tell yet whether this was a squeeze: macOS is asked in a moment.
            case check
            case nothing
        }
    }

    /// macOS has called the handler of the recording `other`. `nil` when that one is over, or
    /// when a squeeze does nothing any more.
    private func receive(_ muted: Bool, in other: Int, claim: Claim) -> Call? {
        lock.lock()
        defer { lock.unlock() }
        var answered: MeetingMuteStamp?
        if let index = unanswered.firstIndex(where: { $0.muted == muted }) {
            answered = unanswered.remove(at: index).stamp
        }
        guard isActive, generation == other, let mode else { return nil }
        sequence += 1
        var call = Call(
            stamp: answered ?? MeetingMuteStamp(generation: generation, sequence: sequence),
            sequence: sequence, mode: mode, modeChanges: modeChanges)
        if answered == nil {
            // Yap takes it, and with it the mute. Noted at once, for a switch-off that comes next.
            noteOwnMuteLocked(muted, at: sequence)
            squeeze(muted, gate: claim.gate, call: &call)
        } else if !mode.mutes {
            call.effect = .nothing
        } else if mode.marksOnDoublePinch, !muted, claim.gate.isMuted {
            // Yap asks macOS to unmute only once the gate is open, so this is out of date, or a
            // squeeze that looks like an answer. Neither opens the gate at once.
            doubt(&call)
        } else if mode.marksOnDoublePinch, muted, let heldUnmute, let answered,
                  !([answered] + unanswered.filter(\.muted).map(\.stamp)).contains(where: { $0.sequence > heldUnmute }) {
            // macOS has not been told since the first squeeze that it is still muted, or refused.
            // The second one has muted it, and only looks like the answer to something older.
            squeezeAgain(&call, at: uptime())
        }
        return call
    }

    /// Under the lock, with the mic silenced. macOS says that it has unmuted, and that may be a
    /// late answer. The request it would belong to is not forgotten when the chip mutes again: its
    /// answer would then pass for a squeeze, and unmute.
    private func doubt(_ call: inout Call) {
        let now = uptime()
        // One squeeze is waiting for a second one, and this is taken for it: were it only an
        // answer, there is a mark too many and the mic stays silenced.
        guard heldUnmute == nil else { return squeezeAgain(&call, at: now) }
        call.effect = .check
        call.doubtfulAt = now
        // After a squeeze that muted, the mic was heard before the pair.
        if pinches.awaitsSecond(at: now) {
            call.completesMutePair = true
            return
        }
        call.isSecond = followsDoubtfulUnmute(at: now)
        doubtfulUnmute = now
    }

    /// Under the lock.
    private func followsDoubtfulUnmute(at now: TimeInterval) -> Bool {
        guard let doubtfulUnmute else { return false }
        return now >= doubtfulUnmute && now - doubtfulUnmute <= pinches.window
    }

    /// Under the lock. The second squeeze while the first one is to unmute, whatever it has made
    /// of macOS's mute. Too late for a pair, it was to mute again. The mic stays silenced in both
    /// cases.
    private func squeezeAgain(_ call: inout Call, at now: TimeInterval) {
        call.effect = .leavesGate
        call.marks = heldUnmute == nil || pinches.pinch(at: now)
        endPair()
    }

    /// Under the lock. What a squeeze does that has left macOS's mute at `muted`.
    private func squeeze(_ muted: Bool, gate: CollabSourceZeroGate, call: inout Call) {
        guard call.mode.mutes else {
            call.effect = .leavesGate
            call.marks = true
            return
        }
        guard call.mode.marksOnDoublePinch else { return }
        let now = uptime()
        if heldUnmute != nil || (gate.isMuted && followsDoubtfulUnmute(at: now)) {
            squeezeAgain(&call, at: now)
        } else if muted {
            endPair()
            // Of a pair only when it has silenced somebody who was heard: only then does the
            // second one unmute.
            if !gate.isMuted { _ = pinches.pinch(at: now) }
        } else if pinches.pinch(at: now) {
            call.marks = true
        } else if gate.isMuted {
            hold(&call)
        } else {
            endPair()
        }
    }

    /// Under the lock, and with `pinches` told of the squeeze.
    private func hold(_ call: inout Call) {
        heldUnmute = call.sequence
        call.held = call.sequence
        call.effect = .leavesGate
    }

    /// A call that was refused as an old answer looks the same as a squeeze whose turn it was,
    /// if macOS never gave that answer. Which of the two it was shows a moment later: macOS then
    /// is as Yap has it, or as the squeeze left it. Whatever has been made since `call` settles it
    /// as well, and nothing is asked.
    private func check(after call: Call, claim: Claim) {
        queue.asyncAfter(deadline: .now() + checkDelay) { [weak self] in
            guard let self, var call = self.callForCheck(after: call) else { return }
            let muted = self.system.isMuted()
            if !muted, call.mode.marksOnDoublePinch {
                if call.completesMutePair {
                    guard self.takesForMutePair(&call, claim: claim) else { return }
                    self.report(false, at: call.stamp, to: claim.onChange)
                    self.mark(by: call)
                    return
                }
                // Never unmutes from here, whatever has come in between.
                guard self.takesForUnmute(&call, claim: claim) else { return }
                self.tellSystem(true, as: call)
                if let held = call.held { self.unmuteLater(held, claim: claim) }
                if call.marks { self.mark(by: call) }
            } else if self.set(muted, by: call, in: call.stamp.generation, claim: claim) {
                self.wasOnlyAnAnswer(call)
                self.report(muted, at: call.stamp, to: claim.onChange)
            }
        }
    }

    /// Confirms the second squeeze of a mute-then-unmute double-pinch whose unmute matched an old
    /// unacknowledged `false` request: returns the mic to unmuted and marks the moment.
    private func takesForMutePair(_ call: inout Call, claim: Claim) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard isActive, call.modeChanges == modeChanges, sequence == call.sequence,
              claim.gate.isMuted,
              claim.gate.setMuted(false, owner: claim.owner, sequence: call.stamp.sequence) else { return false }
        noteOwnMuteLocked(false, at: call.stamp.sequence)
        endPair()
        call.marks = true
        return true
    }

    /// It was a squeeze that is to unmute, and it waits for a second one like any other, or it was
    /// the second one itself.
    private func takesForUnmute(_ call: inout Call, claim: Claim) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard isActive, call.modeChanges == modeChanges, sequence == call.sequence,
              claim.gate.isMuted else { return false }
        if call.isSecond {
            squeezeAgain(&call, at: uptime())
        } else {
            endPair()
            _ = pinches.pinch(at: call.doubtfulAt ?? uptime())
            hold(&call)
        }
        return true
    }

    /// macOS is muted as Yap has it, so what `call` checks was no squeeze.
    private func wasOnlyAnAnswer(_ call: Call) {
        lock.withLock {
            if let at = call.doubtfulAt, at == doubtfulUnmute, sequence == call.sequence { doubtfulUnmute = nil }
        }
    }

    /// `nil` when there is nothing to check, or when macOS has not carried out the last request:
    /// what it has then is older than what the user asked for.
    private func callForCheck(after other: Call) -> Call? {
        lock.lock()
        defer { lock.unlock() }
        guard isActive, let mode, mode.mutes, sequence == other.sequence, lastTaken == lastRequest else { return nil }
        sequence += 1
        return Call(
            stamp: MeetingMuteStamp(generation: generation, sequence: sequence),
            sequence: sequence, mode: mode, modeChanges: modeChanges,
            doubtfulAt: other.doubtfulAt, isSecond: other.isSecond,
            completesMutePair: other.completesMutePair)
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
        noteOwnMute(muted, at: stamp.sequence)
        guard system.isMuted() == muted else { return }
        lock.withLock { lastTaken = request.sequence }
    }

    /// Whether the setting is still the one the squeeze was made under.
    private func isCurrent(_ call: Call) -> Bool {
        lock.withLock { call.modeChanges == modeChanges }
    }

    private func isCurrent(_ other: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActive && generation == other
    }
}
