import Foundation

/// A second look at a short, noisy take. Keep every sample, including pre-roll,
/// pauses and the end. Never extract a command from a longer recognized sentence.
enum MakimaForeground {
    /// Only after an exact, speaker-bound app name matched the *whole* take.
    /// Find a single dominant burst for a second Voice ID check on the word.
    /// Never pick the best of multiple speaker scores or search for a keyword.
    static func dominantWord(_ pcm: [Float], speech: Range<Int>, onset: TimeInterval?) -> Range<Int>? {
        guard let onset, onset.isFinite, onset >= 0, onset < Double(pcm.count) / 16000,
              pcm.count > 6 * TwoStageSpeechGate.chunkSamples, pcm.count <= 64_000,
              speech.lowerBound >= 0, speech.upperBound <= pcm.count else { return nil }
        let frame = 320
        let levels: [Float] = stride(from: 0, through: pcm.count - frame, by: frame).map { start in
            sqrt(pcm[start..<(start + frame)].reduce(Float(0)) { $0 + $1 * $1 } / Float(frame))
        }
        guard levels.allSatisfy(\.isFinite) else { return nil }
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 3]
        let peak = sorted[sorted.count * 95 / 100]
        guard peak >= max(0.015, 4 * floor) else { return nil }
        let threshold = max(0.012, 2.5 * floor, peak * 0.45)
        // Bridge gaps under 120 ms within a syllable. Count only loud frames.
        var bursts: [(first: Int, last: Int, count: Int, energy: Float)] = []
        for i in levels.indices where levels[i] >= threshold {
            if let last = bursts.last, i - last.last <= 6 {
                let j = bursts.count - 1
                bursts[j].last = i
                bursts[j].count += 1
                bursts[j].energy += levels[i] * levels[i]
            } else {
                bursts.append((i, i, 1, levels[i] * levels[i]))
            }
        }
        bursts.sort { $0.energy > $1.energy }
        guard let best = bursts.first, best.count >= 10, best.last - best.first < 35,
              best.energy > 1.5 * bursts.dropFirst().reduce(Float(0), { $0 + $1.energy }) else { return nil }
        let core = (best.first * frame)..<((best.last + 1) * frame)
        // TDT emits at 80 ms intervals. Require the recognized onset to be
        // close to this burst, never an unrelated loud sound elsewhere.
        guard core.clamped(to: speech).count >= 1600,
              abs(Int(onset * 16000) - core.lowerBound) <= 4800 else { return nil }
        return max(0, core.lowerBound - 3200)..<min(pcm.count, core.upperBound + 3200)
    }

    /// These isolated decodes may be Helium. Never execute an alias. Retry
    /// once with 40 ms of leading silence and require the exact approved name.
    static func heliumCandidate(_ first: String, commands: [EventHook]) -> String? {
        guard let word = MakimaMatcher.normalizedPhrase(first),
              ["илим", "илем", "ilium", "iliam", "hilium", "hillium"].contains(word) else { return nil }
        return commands.first {
            guard let t = $0.makima, t.isSingleWordLauncher, t.speaker != nil else { return false }
            return t.phrase.lowercased() == "helium" && t.value.lowercased() == "helium"
        }?.id
    }

    static func canRetry(_ first: String) -> Bool {
        let word = first.trimmingCharacters(in: .whitespacesAndNewlines)
        if word.isEmpty { return true }
        guard let normalized = MakimaMatcher.normalizedPhrase(word) else { return false }
        return !normalized.contains(" ") && !["nope", "negative", "cancel", "halt", "abort"].contains(normalized)
    }

    static func accepts(_ trigger: MakimaTrigger, transcript: String) -> Bool {
        guard trigger.mode == .exact, !trigger.requiresWake,
              let phrase = MakimaMatcher.normalizedPhrase(trigger.phrase),
              phrase == MakimaMatcher.normalizedPhrase(transcript) else { return false }
        return trigger.isSingleWordLauncher ||
            (trigger.action == .narrateScreen && phrase.split(separator: " ").count == 2)
    }

    /// Downward expansion, only with sustained background AND a distinct foreground.
    /// Use the adjacent frames to preserve weak consonants and ramp gain over 20 ms.
    static func enhance(_ samples: [Float]) -> [Float]? {
        guard (8_000...64_000).contains(samples.count) else { return nil }
        let frame = 320
        let levels: [Float] = stride(from: 0, to: samples.count, by: frame).map { start in
            let part = samples[start..<min(start + frame, samples.count)]
            return sqrt(part.reduce(Float(0)) { $0 + $1 * $1 } / Float(part.count))
        }
        guard levels.allSatisfy(\.isFinite) else { return nil }
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 3]
        let peak = sorted[sorted.count * 95 / 100]
        guard floor > 0.002, peak >= max(floor * 2.8, 0.015) else { return nil }
        let threshold = max(floor * 2.2, peak * 0.55)
        var output = samples
        var last: Float = 0.1
        for i in levels.indices {
            let loudest = levels[max(i - 1, 0)...min(i + 1, levels.count - 1)].max() ?? 0
            let ratio = loudest / threshold
            let gain = max(0.1, min(1, ratio * ratio * ratio))
            for j in i * frame..<min((i + 1) * frame, samples.count) {
                output[j] *= last + (gain - last) * Float(j % frame) / Float(frame)
            }
            last = gain
        }
        return output
    }
}
