import CoreHaptics
import os
import YapCore

/// Core Haptics for one word (`YapTactileSpeaker`) or a spell of typing
/// (`YapTypingHapticPlayer`), which make one and let go of it.
///
/// Making a `CHHapticEngine`, asking whether there can be one and starting it all wait for
/// another process. All of it is played from under a finger, so none of that is done on the main
/// thread: every call into Core Haptics is made on this engine's own queue, one after another.
///
/// Haptics alone: it takes no part in what is heard, and asks for no audio session of the
/// keyboard's. When the system stops or resets it, it is not started again but let go of, and
/// the next word, or the next key, gets a new one.
@MainActor
final class YapCoreHapticsEngine: YapTactileEngine {
    var onStop: (() -> Void)?
    private let work = Work()

    func start(_ completion: @escaping @MainActor (YapTactileStart) -> Void) {
        work.start(
            onStop: { [weak self] in self?.onStop?() },
            completion: completion
        )
    }

    func play(_ notes: [YapTactileNote], onFailure: @escaping @MainActor () -> Void) {
        work.play(notes, onFailure: onFailure)
    }

    func stop() {
        work.stop()
    }

    /// The engine, on its queue. It is let go of there too: the queue's last job holds this.
    private final class Work: @unchecked Sendable {
        private let queue = DispatchQueue(label: "app.yap.keyboard.haptics", qos: .userInteractive)
        /// It was let go of, or was never waited for. Set at once, from any thread, so that an
        /// engine that was not made yet never is.
        private let isOver = OSAllocatedUnfairLock(initialState: false)
        /// Only on `queue`.
        private var engine: CHHapticEngine?

        func start(
            onStop: @escaping @MainActor () -> Void, completion: @escaping @MainActor (YapTactileStart) -> Void
        ) {
            queue.async { [self] in
                guard !isOver.withLock({ $0 }) else { return }
                guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else {
                    return Self.onMain { completion(.unsupported) }
                }
                guard let engine = try? CHHapticEngine() else { return Self.onMain { completion(.failed) } }
                self.engine = engine
                engine.playsHapticsOnly = true
                engine.isAutoShutdownEnabled = true
                // Both are called on a queue of the engine's own.
                engine.stoppedHandler = { _ in Self.onMain(onStop) }
                engine.resetHandler = { Self.onMain(onStop) }
                engine.start { error in
                    let answer: YapTactileStart = error == nil ? .started : .failed
                    Self.onMain { completion(answer) }
                }
            }
        }

        func play(_ notes: [YapTactileNote], onFailure: @escaping @MainActor () -> Void) {
            queue.async { [self] in
                guard !isOver.withLock({ $0 }) else { return }
                do {
                    guard let engine else { throw CHHapticError(.engineNotRunning) }
                    let pattern = try CHHapticPattern(events: notes.map(Self.event), parameters: [])
                    try engine.makePlayer(with: pattern).start(atTime: CHHapticTimeImmediate)
                } catch {
                    Self.onMain(onFailure)
                }
            }
        }

        func stop() {
            isOver.withLock { $0 = true }
            queue.async { [self] in
                engine?.stoppedHandler = { _ in }
                engine?.resetHandler = {}
                engine?.stop(completionHandler: nil)
                engine = nil
            }
        }

        private static func event(_ note: YapTactileNote) -> CHHapticEvent {
            CHHapticEvent(
                eventType: note.duration > 0 ? .hapticContinuous : .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: Float(note.intensity)),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: Float(note.sharpness))
                ],
                relativeTime: note.time, duration: note.duration
            )
        }

        private static func onMain(_ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.async { MainActor.assumeIsolated(run) }
        }
    }
}
