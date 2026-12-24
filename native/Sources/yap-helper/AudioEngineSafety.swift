import AVFoundation
import Foundation
import YapObjCBridge

// AVFAudio answers a format the hardware has just left, or a tap that is already there, with an
// Objective-C exception. Swift cannot catch one, so AirPods switching between A2DP and HFP at the
// wrong moment ended Yap. Everything that installs a tap or starts an engine that listens goes
// through here, where that is an error like any other.

enum AudioTapError: LocalizedError, Equatable {
    /// The device is gone, or has not settled on a format yet.
    case invalidFormat(sampleRate: Double, channels: UInt32)
    /// AVFAudio raised an exception. What it said.
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .invalidFormat(let sampleRate, let channels):
            return "The audio device has no usable format (\(AudioNumber.hertz(sampleRate)) Hz, \(channels) channels)."
        case .refused(let reason):
            return "macOS refused the audio setup: \(reason)"
        }
    }
}

/// Runs one call into AVFAudio, with an exception it raises thrown as `AudioTapError.refused`.
func catchingAudioException(_ body: () -> Void) throws {
    var error: NSError?
    guard !YapTryObjC(body, &error) else { return }
    throw AudioTapError.refused(error?.localizedDescription ?? "unknown exception")
}

private func isUsable(_ format: AVAudioFormat) -> Bool {
    AudioNumber.sampleRate(format.sampleRate) != nil && format.channelCount > 0
}

/// The format to ask a tap for. Nil is the node's own.
///
/// An input node has two: the hardware's, and the one it hands on. While a route changes the second
/// can still be the old one, and a tap in anything but the hardware's is what raises.
func tapFormat(requested: AVAudioFormat?, hardware: AVAudioFormat?) throws -> AVAudioFormat? {
    for format in [requested, hardware] {
        if let format, !isUsable(format) {
            throw AudioTapError.invalidFormat(sampleRate: format.sampleRate, channels: format.channelCount)
        }
    }
    guard let requested, let hardware else { return requested }
    let matches = requested.sampleRate == hardware.sampleRate && requested.channelCount == hardware.channelCount
    return matches ? requested : hardware
}

/// Installs a tap in place of any that is there. Throws, with no tap left behind, when the format is
/// not one or AVFAudio will not have it.
///
/// The buffers may come in another format than `format`: read `buffer.format`.
func safeInstallTap(
    on node: AVAudioNode, bus: AVAudioNodeBus = 0, bufferSize: AVAudioFrameCount, format: AVAudioFormat?,
    block: @escaping AVAudioNodeTapBlock
) throws {
    safeRemoveTap(on: node, bus: bus)
    var hardware: AVAudioFormat?
    if node is AVAudioInputNode {
        try catchingAudioException { hardware = node.inputFormat(forBus: bus) }
    }
    let usable = try tapFormat(requested: format, hardware: hardware)
    do {
        try catchingAudioException {
            node.installTap(onBus: bus, bufferSize: bufferSize, format: usable, block: block)
        }
    } catch {
        safeRemoveTap(on: node, bus: bus)
        throw error
    }
}

/// Removes a tap, if there is one.
func safeRemoveTap(on node: AVAudioNode, bus: AVAudioNodeBus = 0) {
    do {
        try catchingAudioException { node.removeTap(onBus: bus) }
    } catch {
        Log.info("audio: could not remove a tap (\(error.localizedDescription))")
    }
}

/// Prepares and starts an engine. The route can change between the tap going in and this, and AVFAudio
/// may raise here too.
func safeStart(_ engine: AVAudioEngine) throws {
    var failure: Error?
    try catchingAudioException {
        engine.prepare()
        do { try engine.start() } catch { failure = error }
    }
    if let failure { throw failure }
}

/// Serializes off-main `AVAudioEngine` stop and deallocation and provides a zero-overhead barrier
/// before creating the next capture graph. `-[AVAudioEngine dealloc]` can wait on AVAudioIOUnit's
/// internal queue (5–25 ms), so retiring off the main thread keeps paste/UI snappy and lets
/// Bluetooth headsets return to stereo A2DP promptly.
///
/// A stopped engine is kept for `grace` before it is let go of. AVFAudio hears about route changes on
/// a queue of its own (`AVAudioIOUnit::IOUnitPropertyListener`), and stopping is itself what makes a
/// headset change route: one of those calls still on its way must find the engine there.
///
/// At most `maxRetained` are kept for that: a route that changes over and over must not pile them up.
/// One more than that lets go of the oldest, which has had the longest of its grace. One the queue has
/// not got to is still stopped there, in its turn, so that no barrier passes an engine that runs.
///
/// Before retiring one, stop observing it, then remove its tap, and keep no reference to it.
///
/// Adapted from FluidVoice (https://github.com/altic-dev/FluidVoice,
/// `Sources/Fluid/Services/AudioEngineRetirementDrain.swift`, MIT).
final class AudioEngineRetirementDrain: @unchecked Sendable {
    /// For engines that share no barrier with dictation, which has a drain of its own.
    static let shared = AudioEngineRetirementDrain(label: "com.yap-dictate.audio-engine-retirement.shared")
    /// A headset takes a second or two to change between HFP and A2DP.
    static let defaultGrace: TimeInterval = 2
    static let defaultMaxRetained = 16

    /// This and `evicted` are all that holds a retired engine. What is scheduled for later knows its `id`.
    private struct Retired {
        enum Phase { case waiting, stopping, stopped }
        let id: UInt64
        let engine: AVAudioEngine
        var phase = Phase.waiting
    }

    private let queue: DispatchQueue
    private let grace: TimeInterval
    private let maxRetained: Int
    private let stateLock = NSLock()
    private var scheduledReleaseCount = 0
    /// Oldest first.
    private var retired: [Retired] = []
    /// Out of their grace before they were stopped. Each goes once its turn on the queue has done that.
    private var evicted: [UInt64: AVAudioEngine] = [:]
    private var nextID: UInt64 = 0

    init(
        label: String = "com.yap-dictate.audio-engine-retirement",
        grace: TimeInterval = AudioEngineRetirementDrain.defaultGrace,
        maxRetained: Int = AudioEngineRetirementDrain.defaultMaxRetained
    ) {
        self.queue = DispatchQueue(label: label, qos: .utility, autoreleaseFrequency: .workItem)
        self.grace = grace
        self.maxRetained = max(1, maxRetained)
    }

    /// How many engines are being kept for their grace.
    var retainedCount: Int { stateLock.withLock { retired.count } }

    func schedule(_ engine: AVAudioEngine) {
        // Handed out of the lock before it goes, as in `release`.
        let last = stateLock.withLock { () -> Retired? in
            var oldest = retired.count >= maxRetained ? retired.removeFirst() : nil
            if let waiting = oldest, waiting.phase == .waiting {
                evicted[waiting.id] = waiting.engine
                oldest = nil
            }
            nextID += 1
            let id = nextID
            retired.append(Retired(id: id, engine: engine))
            // In the same turn, so that whoever finds it here can count on its being stopped.
            enqueueLocked { [self] in
                stopRetired(id)
                queue.asyncAfter(deadline: .now() + grace) { [self] in release(id) }
            }
            return oldest
        }
        withExtendedLifetime(last) {}
    }

    private func stopRetired(_ id: UInt64) {
        let engine = stateLock.withLock { () -> AVAudioEngine? in
            guard let index = retired.firstIndex(where: { $0.id == id }) else {
                return evicted.removeValue(forKey: id)
            }
            retired[index].phase = .stopping
            return retired[index].engine
        }
        guard let engine else { return }
        Self.stop(engine)
        stateLock.withLock {
            if let index = retired.firstIndex(where: { $0.id == id }) { retired[index].phase = .stopped }
        }
    }

    private func release(_ id: UInt64) {
        // Handed out of the lock before it goes: an engine can take a while to.
        let last = stateLock.withLock { () -> Retired? in
            retired.firstIndex { $0.id == id }.map { retired.remove(at: $0) }
        }
        withExtendedLifetime(last) {}
    }

    private static func stop(_ engine: AVAudioEngine) {
        do {
            try catchingAudioException {
                engine.stop()
                engine.reset()
            }
        } catch {
            Log.info("audio: could not stop an engine (\(error.localizedDescription))")
        }
    }

    /// Schedules an arbitrary teardown closure on the serial retirement queue (also used by tests).
    func scheduleCleanup(_ work: @escaping () -> Void) {
        stateLock.withLock { enqueueLocked(work) }
    }

    /// With `stateLock` held. `work` runs without it.
    private func enqueueLocked(_ work: @escaping () -> Void) {
        scheduledReleaseCount += 1
        queue.async { [self] in
            work()
            self.completeScheduledRelease()
        }
    }

    /// Blocks only while an engine is still being stopped, preserving barrier ordering with zero queue
    /// hop when idle. Not for the grace: a stopped engine is in nobody's way.
    func waitForScheduledReleasesSync() {
        stateLock.lock()
        guard scheduledReleaseCount > 0 else {
            stateLock.unlock()
            return
        }
        let semaphore = DispatchSemaphore(value: 0)
        queue.async {
            semaphore.signal()
        }
        stateLock.unlock()
        semaphore.wait()
    }

    private func completeScheduledRelease() {
        stateLock.lock()
        scheduledReleaseCount -= 1
        stateLock.unlock()
    }
}
