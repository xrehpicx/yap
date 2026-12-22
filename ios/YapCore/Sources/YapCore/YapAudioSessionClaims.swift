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

    /// Why a clip does not get the session.
    public enum Refusal: Error, Equatable {
        /// The microphone engine is running by now: the session is the recording's.
        case engineIsRunning
        /// Somebody has claimed the session since.
        case superseded
    }

    /// The app has one audio session, and this goes with it.
    public static let shared = YapAudioSessionClaims()

    private let lock = NSLock()
    private var latest: UInt64 = 0
    private var isSwitchingOff = false
    /// Who claimed the session while it was being switched off.
    private var waiting: [() -> Void] = []

    public init() {}

    /// Claims the session. Every release of an earlier claim that has not been carried out
    /// yet comes to nothing. Made before the session is switched on. Waits for nothing, so it
    /// can be called on the main thread.
    public func claim() -> Claim {
        lock.lock()
        defer { lock.unlock() }
        latest += 1
        return Claim(number: latest)
    }

    /// The same, for somebody who switches the session on without taking a turn on the lane.
    ///
    /// `mustWait` when the session is being switched off this very moment: switched on now, it
    /// could be off again right after. `whenOff` is then called with the claim once that is
    /// over, on the lane. Otherwise it is never called, and nothing switches the session off
    /// under this claim any more.
    public func claim(
        whenOff: @escaping @Sendable (Claim) -> Void
    ) -> (claim: Claim, mustWait: Bool) {
        lock.lock()
        defer { lock.unlock() }
        latest += 1
        let claim = Claim(number: latest)
        if isSwitchingOff {
            waiting.append { whenOff(claim) }
        }
        return (claim, isSwitchingOff)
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
            guard !isEngineRunning() else { throw Refusal.engineIsRunning }
            try switchOn()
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
        lane.enqueue {
            guard !isEngineRunning(), self.beginSwitchingOff(claim) else { return }
            switchOff()
            self.endSwitchingOff()
        }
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
        let waited = waiting
        waiting = []
        lock.unlock()
        waited.forEach { $0() }
    }
}
