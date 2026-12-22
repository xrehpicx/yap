import Foundation

/// Who switched the app's one audio session on last, so that whoever had it before cannot
/// switch it off under them.
///
/// The camera switches the session on for a clip's sound, and off again when it is put away.
/// Off is not waited for: it is queued behind whatever the audio engine is doing. By the time
/// its turn comes the camera can be open again with the next clip under way, and nothing about
/// the engine says so. So each use of the session is a claim, numbered in order, and a release
/// counts only for as long as its claim is the latest.
///
/// The number alone would leave a gap: a release that has just looked, and a clip that switches
/// the session on before the release switches it off. So a clip's switching on and off are both
/// done on the engine's lane, where one is over before the other begins.
///
/// Playing a meeting back switches the session on from the main thread, which does not wait
/// for the lane. It is told instead when it has claimed the session in the middle of a
/// switching off, and switches it on once that is over.
public final class YapAudioSessionClaims: @unchecked Sendable {
    /// One use of the audio session.
    public struct Claim: Equatable, Sendable {
        fileprivate let number: UInt64
    }

    /// Why a clip or Settings preview does not get the session.
    public enum Refusal: Error, Equatable {
        /// The microphone engine is running by now: the session is the recording's.
        case engineIsRunning
        /// Somebody has claimed the session since.
        case superseded
        /// A non-preview owner (such as a camera clip or meeting playback) currently holds the session.
        case ownedByAnother
    }

    /// The app has one audio session, and this goes with it.
    public static let shared = YapAudioSessionClaims()

    private let lock = NSLock()
    private var latest: UInt64 = 0
    /// The latest exclusive (non-preview) claim that has not yet been released or relinquished.
    /// While set, Settings previews must neither supersede it nor reconfigure the audio session.
    private var activeExclusiveClaim: UInt64?
    private var isSwitchingOff = false
    /// Settings preview activations that are queued on or currently running on the lane.
    private var activatingPreviews = 0
    /// Who claimed the session while it was being switched off or a preview activation was in flight.
    private var waiting: [() -> Void] = []

    public init() {}

    /// Whether a non-preview owner (such as camera clip capture or meeting playback) currently
    /// holds an unreleased claim on the audio session.
    public var hasActiveExclusiveOwner: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeExclusiveClaim != nil
    }

    /// Claims the session. Every release of an earlier claim that has not been carried out
    /// yet comes to nothing. Made before the session is switched on. Waits for nothing, so it
    /// can be called on the main thread.
    public func claim() -> Claim {
        lock.lock()
        defer { lock.unlock() }
        latest += 1
        activeExclusiveClaim = latest
        return Claim(number: latest)
    }

    /// The same, for somebody who switches the session on without taking a turn on the lane.
    ///
    /// `mustWait` when the session is being switched off or a Settings preview activation is
    /// in flight on the lane: switched on now, that in-flight lane work could overwrite or
    /// turn the session off right after. `whenOff` is then called with the claim once that
    /// lane work is over, on the lane. Otherwise it is never called, and nothing switches the
    /// session off or reconfigures it under this claim any more.
    public func claim(
        whenOff: @escaping @Sendable (Claim) -> Void
    ) -> (claim: Claim, mustWait: Bool) {
        lock.lock()
        defer { lock.unlock() }
        latest += 1
        activeExclusiveClaim = latest
        let claim = Claim(number: latest)
        let mustWait = isSwitchingOff || activatingPreviews > 0
        if mustWait {
            waiting.append { whenOff(claim) }
        }
        return (claim, mustWait)
    }

    /// Claims the session for an explicit Settings sound preview only when no non-preview owner
    /// currently holds it. Returns `nil` without superseding the active owner when the session
    /// is already owned by a camera clip or meeting playback.
    public func claimPreview() -> Claim? {
        lock.lock()
        defer { lock.unlock() }
        guard activeExclusiveClaim == nil else { return nil }
        latest += 1
        return Claim(number: latest)
    }

    /// Marks `claim` as no longer holding the session without switching the session off (for
    /// example, when a camera clip or meeting player hands the session over to a running
    /// microphone recording).
    public func relinquish(_ claim: Claim) {
        lock.lock()
        if activeExclusiveClaim == claim.number {
            activeExclusiveClaim = nil
        }
        lock.unlock()
    }

    public func isCurrent(_ claim: Claim) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return claim.number == latest
    }

    /// Switches the session on for `claim`, in turn on `lane`, and waits for it. Never called
    /// on the main thread. Throws a `Refusal`, or what `switchOn` throws.
    public func activate(
        _ claim: Claim,
        on lane: YapEngineLane,
        isEngineRunning: () -> Bool,
        switchOn: () throws -> Void
    ) throws {
        try lane.wait {
            guard isCurrent(claim) else { throw Refusal.superseded }
            guard !isEngineRunning() else {
                relinquish(claim)
                throw Refusal.engineIsRunning
            }
            try switchOn()
        }
    }

    /// Switches the session on for a Settings preview `claim`, serialized on `lane` behind any
    /// engine, camera clip, or release work. Atomically refuses without calling `switchOn` if an
    /// exclusive owner holds the session, if `claim` has been superseded, or if the microphone
    /// engine is running. Does not block the caller; `completion` runs on `lane`.
    public func activatePreview(
        _ claim: Claim,
        on lane: YapEngineLane,
        isEngineRunning: @escaping @Sendable () -> Bool,
        switchOn: @escaping @Sendable () throws -> Void,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        lock.lock()
        if let immediateRefusal = previewOwnershipRefusalLocked(for: claim) {
            lock.unlock()
            lane.enqueue {
                completion(.failure(immediateRefusal))
            }
            return
        }
        activatingPreviews += 1
        lock.unlock()

        lane.enqueue {
            let result: Result<Void, Error>
            if let refusal = self.previewRefusal(for: claim, isEngineRunning: isEngineRunning()) {
                result = .failure(refusal)
            } else {
                do {
                    try switchOn()
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
            }
            self.endActivatingPreview()
            completion(result)
        }
    }

    /// Switches the session off for `claim`, in turn on `lane`, unless somebody has claimed it
    /// since or the engine is running by then. Not waited for.
    public func release(
        _ claim: Claim,
        on lane: YapEngineLane,
        isEngineRunning: @escaping () -> Bool,
        switchOff: @escaping () -> Void
    ) {
        relinquish(claim)
        lane.enqueue {
            guard !isEngineRunning(), self.beginSwitchingOff(claim) else { return }
            switchOff()
            self.endSwitchingOff()
        }
    }

    private func previewOwnershipRefusalLocked(for claim: Claim) -> Refusal? {
        if activeExclusiveClaim != nil { return .ownedByAnother }
        if claim.number != latest { return .superseded }
        return nil
    }

    private func previewRefusal(for claim: Claim, isEngineRunning: Bool) -> Refusal? {
        lock.lock()
        defer { lock.unlock() }
        if let refusal = previewOwnershipRefusalLocked(for: claim) { return refusal }
        if isEngineRunning { return .engineIsRunning }
        return nil
    }

    /// In one go: whoever claims the session next either comes before this, and it is not
    /// switched off, or finds that it is being switched off.
    private func beginSwitchingOff(_ claim: Claim) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard claim.number == latest else { return false }
        isSwitchingOff = true
        return true
    }

    private func endSwitchingOff() {
        lock.lock()
        isSwitchingOff = false
        let waited = drainWaitingIfIdleLocked()
        lock.unlock()
        waited.forEach { $0() }
    }

    private func endActivatingPreview() {
        lock.lock()
        activatingPreviews -= 1
        let waited = drainWaitingIfIdleLocked()
        lock.unlock()
        waited.forEach { $0() }
    }

    private func drainWaitingIfIdleLocked() -> [() -> Void] {
        guard !isSwitchingOff, activatingPreviews == 0 else { return [] }
        let waited = waiting
        waiting = []
        return waited
    }
}
