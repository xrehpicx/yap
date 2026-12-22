import Accelerate
import Foundation

/// Finds where speech starts, leaning towards "earlier": audio that should have gone costs
/// nothing, and a clipped first word cannot be put back.
///
/// The threshold follows the room and never the loudest word, so a soft opening before a loud
/// sentence is still speech. Nothing here runs on the audio thread.
struct SpeechOnset {
    static let windowSeconds = 0.02
    /// Kept ahead of the first loud window, for the consonant that comes before the vowel.
    static let preRollSeconds = 0.30
    /// How many loud windows in a row are speech and not a click.
    static let windowsNeeded = 2

    static func threshold(noiseFloor: Float) -> Float {
        min(0.012, max(0.0015, (noiseFloor.isFinite ? noiseFloor : 0.0015) * 2.2))
    }

    /// The first sample worth hearing in `samples`, or nil when no speech was found.
    static func start(in samples: UnsafeBufferPointer<Float>, sampleRate: Double) -> Int? {
        let window = Int(sampleRate * windowSeconds)
        guard window > 0, let base = samples.baseAddress, samples.count >= window * windowsNeeded else { return nil }
        var floor = Float.infinity
        var loud = 0
        for index in 0..<(samples.count / window) {
            let level = rms(base + index * window, window)
            // An input that has just opened hands over exact zeros, which say nothing about the room.
            if level > 1e-5 { floor = min(floor, level) }
            loud = level >= threshold(noiseFloor: floor) && floor.isFinite ? loud + 1 : 0
            guard loud >= windowsNeeded else { continue }
            // Someone who spoke at once set the floor themselves. Look again from the beginning
            // now that a quieter moment has shown what the room sounds like.
            let settled = threshold(noiseFloor: floor)
            let first = (0...index).first { rms(base + $0 * window, window) >= settled } ?? index
            return max(0, first * window - Int(sampleRate * preRollSeconds))
        }
        return nil
    }

    static func rms(_ base: UnsafePointer<Float>, _ count: Int) -> Float {
        var value: Float = 0
        vDSP_rmsqv(base, 1, &value, vDSP_Length(count))
        return value
    }

    /// `samples` without the silence before the first word. Unchanged when there is hardly any,
    /// or when no speech was found: then the recognizer decides, not this.
    static func trimmingLead(_ samples: [Float], sampleRate: Double = Recorder.targetSampleRate) -> [Float] {
        let start = samples.withUnsafeBufferPointer { Self.start(in: $0, sampleRate: sampleRate) }
        guard let start, Double(start) >= sampleRate * 0.1 else { return samples }
        return Array(samples[start...])
    }
}

/// Holds the opening of a take back from a streaming recognizer until speech starts, then hands
/// over the pre-roll and everything after it.
///
/// Storage is allocated once and never grows. When it fills without speech being found the gate
/// opens and passes on all of it, so audio is only ever dropped ahead of a found onset.
struct StreamingPreRoll {
    static let capacitySeconds = 1.25

    private var held: [Float] = []
    private var rate: Double = 0
    private var limit = 0
    private(set) var isOpen = false

    var heldCount: Int { held.count }

    /// What to feed the recognizer now, in order.
    mutating func feed(_ mono: [Float], sampleRate: Double) -> [(samples: [Float], sampleRate: Double)] {
        guard !isOpen else { return [(mono, sampleRate)] }
        if rate == 0 {
            rate = sampleRate
            limit = Int(sampleRate * Self.capacitySeconds)
            held.reserveCapacity(limit)
        }
        // A new input device, or a full buffer: stop guessing and let the recognizer hear it all.
        guard sampleRate == rate, held.count + mono.count <= limit else {
            return finish() + [(mono, sampleRate)]
        }
        held.append(contentsOf: mono)
        guard let start = held.withUnsafeBufferPointer({ SpeechOnset.start(in: $0, sampleRate: rate) }) else { return [] }
        let opening = Array(held[start...])
        close()
        return [(opening, rate)]
    }

    /// Whatever is still held, for a take that ended before speech was found.
    mutating func finish() -> [(samples: [Float], sampleRate: Double)] {
        guard !isOpen else { return [] }
        let rest = held
        close()
        return rest.isEmpty ? [] : [(rest, rate)]
    }

    private mutating func close() {
        isOpen = true
        held = []
    }
}
