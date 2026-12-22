import AVFoundation
import Foundation

/// A squeeze of an AirPods stem mutes the user's own microphone while a meeting is recorded,
/// and squeezing again unmutes it. Call audio is recorded all the while.
///
/// On a Mac the app does the muting itself: macOS says that the input is to be muted and Yap
/// silences the mic track at its source (`CollabSourceZeroGate`). Muting in Yap is passed on to
/// macOS the same way round, so that the next squeeze unmutes.
///
/// `begin`, `setMuted` and `end` are called on the main thread. The calls into macOS are made
/// in that order on a queue of their own: starting a recording does not wait for them.
final class MeetingStemMute: @unchecked Sendable {
    /// What macOS offers for it. A test brings its own.
    struct System {
        /// Sets who is told, on any thread, that the input is to be muted or unmuted.
        var setHandler: ((@Sendable (Bool) -> Bool)?) throws -> Void
        var setMuted: (Bool) throws -> Void

        static let audioApplication = System(
            setHandler: { handler in
                guard #available(macOS 14.0, *) else { return }
                try AVAudioApplication.shared.setInputMuteStateChangeHandler(handler)
            },
            setMuted: { muted in
                guard #available(macOS 14.0, *) else { return }
                try AVAudioApplication.shared.setInputMuted(muted)
            }
        )
    }

    private let system: System
    private let queue = DispatchQueue(label: "yap.meeting.stem-mute", qos: .userInitiated)
    private let lock = NSLock()
    /// Goes up with every recording that begins or ends: what macOS says to an earlier one is
    /// not for this one.
    private var generation = 0
    private var isActive = false
    /// The gate of the recording that is on, and what it knows that recording by.
    private var claim: (gate: CollabSourceZeroGate, owner: Int)?
    private let willSilence: @Sendable (Bool) -> Void

    /// - Parameter willSilence: runs on macOS's thread just before the mic is silenced or heard
    ///   again. A test holds a squeeze up there.
    init(system: System = .audioApplication, willSilence: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.system = system
        self.willSilence = willSilence
    }

    /// A recording has begun, unmuted.
    /// - Parameters:
    ///   - gate: silences the mic, or lets it be heard, at once and on any thread. It is the
    ///     same one for every recording, so a squeeze that was held up may reach it when the next
    ///     recording is on: the gate itself refuses that.
    ///   - onChange: the same news for the UI, on the main thread.
    func begin(gate: CollabSourceZeroGate, onChange: @escaping (Bool) -> Void) {
        let owner = gate.claimMute()
        let current = advance(active: true, claim: (gate, owner))
        queue.async { [self] in
            do {
                try system.setHandler { [weak self] muted in
                    guard let self, self.isCurrent(current) else { return true }
                    self.willSilence(muted)
                    guard gate.setMuted(muted, owner: owner) else { return true }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isCurrent(current) else { return }
                        onChange(muted)
                    }
                    return true
                }
                // A squeeze before the recording is not a mute of it. macOS takes this only
                // once there is a handler.
                try system.setMuted(false)
            } catch {
                Log.info("meeting: AirPods stem mute is unavailable (\((error as NSError).code))")
            }
        }
    }

    /// Muted or unmuted in Yap.
    func setMuted(_ muted: Bool) {
        lock.lock()
        let active = isActive
        lock.unlock()
        guard active else { return }
        queue.async { [self] in try? system.setMuted(muted) }
    }

    /// The recording is over.
    func end() {
        lock.lock()
        let active = isActive
        let claim = claim
        lock.unlock()
        guard active else { return }
        advance(active: false, claim: nil)
        if let claim {
            claim.gate.releaseMute(owner: claim.owner)
        }
        queue.async { [self] in
            try? system.setMuted(false)
            try? system.setHandler(nil)
        }
    }

    /// Waits until macOS has been told everything so far. For tests.
    func waitForSystem() {
        queue.sync {}
    }

    @discardableResult
    private func advance(active: Bool, claim: (gate: CollabSourceZeroGate, owner: Int)?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        isActive = active
        self.claim = claim
        return generation
    }

    private func isCurrent(_ other: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActive && generation == other
    }
}
