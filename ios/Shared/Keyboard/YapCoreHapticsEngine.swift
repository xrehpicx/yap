import CoreHaptics
import UIKit
import YapCore

/// Core Haptics for one word (`YapTactileSpeaker`), which makes it and lets go of it.
///
/// Haptics alone: it takes no part in what is heard, and asks for no audio session of the
/// keyboard's. When the system stops or resets it, it is not started again but let go of, and
/// the next word gets a new one.
@MainActor
final class YapCoreHapticsEngine: YapTactileEngine {
    static var isSupported: Bool { CHHapticEngine.capabilitiesForHardware().supportsHaptics }

    var onStop: (() -> Void)?
    private let engine: CHHapticEngine

    init?() {
        guard let engine = try? CHHapticEngine() else { return nil }
        self.engine = engine
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = true
        // Both are called on a queue of the engine's own.
        engine.stoppedHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.onStop?() }
        }
        engine.resetHandler = { [weak self] in
            DispatchQueue.main.async { self?.onStop?() }
        }
    }

    func start(_ completion: @escaping @MainActor (Bool) -> Void) {
        engine.start { error in
            let hasStarted = error == nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(hasStarted) }
            }
        }
    }

    func play(_ notes: [YapTactileNote]) throws {
        let events = notes.map { note in
            CHHapticEvent(
                eventType: note.duration > 0 ? .hapticContinuous : .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: Float(note.intensity)),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: Float(note.sharpness))
                ],
                relativeTime: note.time, duration: note.duration
            )
        }
        let player = try engine.makePlayer(with: CHHapticPattern(events: events, parameters: []))
        try player.start(atTime: CHHapticTimeImmediate)
    }

    func stop() {
        engine.stop(completionHandler: nil)
    }
}
