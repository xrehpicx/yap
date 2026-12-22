import Foundation

/// Picks key clicks out of a microphone stream so typing is not mistaken for talking.
///
/// A click jumps out of the background, is broadband and spiky, and is gone within 25 ms. A spoken
/// sound either lasts longer or runs straight into one that does ("t" in "take"), so a jump is held
/// back until it has died away (a click) or outlived one (a sound). That costs at most 35 ms before
/// a real onset is reported, and nothing at all in the middle of speech.
///
/// A plain value with fixed-size state: `push` never allocates, locks or grows with the buffer.
struct KeystrokeTransientGate {
    enum Kind: Equatable, Sendable {
        /// Background, or the tail of something that has ended.
        case quiet
        case click
        /// Anything that lasts: speech, music, a chair.
        case sound
    }

    /// A stretch whose verdict is in. Stretches come out in order and cover every sample once.
    struct Resolved: Equatable, Sendable {
        var kind: Kind
        /// Sample index since the last `reset`.
        var start: Int
        var count: Int
        var sumSquares: Float
    }

    static let blockSeconds = 0.005
    /// 25 ms, plus the block the click may straddle.
    static let maxClickBlocks = 6
    private static let onsetDB: Float = 10
    private static let releaseDB: Float = 6
    private static let decayDB: Float = 14
    /// Peak over RMS of the whole burst.
    private static let minCrestDB: Float = 7
    /// Energy-weighted RMS frequency. Voiced sounds sit well below this.
    private static let minFrequency: Float = 1_200
    private static let maxTailBlocks = 20

    private enum Phase { case quiet, burst, tail, sustained }

    private var phase = Phase.quiet
    private var hasBackground = false
    private var backgroundDB: Float = -60
    private var position = 0

    // Block being filled.
    private var blockSum: Float = 0
    private var blockDiff: Float = 0
    private var blockPeak: Float = 0
    private var blockCount = 0
    private var previous: Float = 0

    // Burst being held back.
    private var heldSum: Float = 0
    private var heldDiff: Float = 0
    private var heldPeak: Float = 0
    private var heldCount = 0
    private var heldBlocks = 0
    private var burstTopDB: Float = -120

    private var tailBlocks = 0
    private var lastDB: Float = -120
    private var releaseBlocks = 0

    /// Something has just started and could still be either a click or a word.
    var isUndecided: Bool { heldCount > 0 }

    /// Energy taken in but not ruled on yet, including the block still being filled.
    var undecidedSumSquares: Float { heldSum + blockSum }

    mutating func reset() { self = KeystrokeTransientGate() }

    mutating func push(
        _ samples: UnsafePointer<Float>, count: Int, sampleRate: Double, emit: (Resolved) -> Void
    ) {
        guard count > 0, SafeSampleIndex.isUsable(sampleRate: sampleRate) else { return }
        let blockSize = max(8, Int(sampleRate * Self.blockSeconds))
        for i in 0..<count {
            let raw = samples[i]
            let x = raw.isFinite ? max(-4, min(4, raw)) : 0
            let d = x - previous
            previous = x
            blockSum += x * x
            blockDiff += d * d
            blockPeak = max(blockPeak, abs(x))
            blockCount += 1
            if blockCount >= blockSize {
                closeBlock(sampleRate: Float(sampleRate), emit: emit)
            }
        }
    }

    private mutating func closeBlock(sampleRate: Float, emit: (Resolved) -> Void) {
        let db = 10 * log10f(max(blockSum / Float(blockCount), 1e-10))
        if !hasBackground {
            hasBackground = true
            backgroundDB = max(-75, db)
        }
        switch phase {
        case .quiet:
            if db >= backgroundDB + Self.onsetDB {
                phase = .burst
                burstTopDB = db
                hold()
            } else {
                followBackground(db)
                release(.quiet, emit)
            }
        case .burst:
            if db <= max(backgroundDB + Self.releaseDB, burstTopDB - Self.decayDB) {
                let click = isClick(sampleRate: sampleRate)
                flushHeld(click ? .click : .sound, emit)
                phase = click ? .tail : .quiet
                tailBlocks = 0
                release(click ? .click : .quiet, emit)
            } else {
                burstTopDB = max(burstTopDB, db)
                hold()
                if heldBlocks > Self.maxClickBlocks {
                    flushHeld(.sound, emit)
                    phase = .sustained
                    releaseBlocks = 0
                }
            }
        case .tail:
            // The room's echo of the click: falling, and soon gone. Anything that rises is new.
            tailBlocks += 1
            if db > lastDB + Self.releaseDB, db >= backgroundDB + Self.onsetDB {
                phase = .burst
                burstTopDB = db
                hold()
            } else if db < backgroundDB + Self.releaseDB {
                phase = .quiet
                release(.quiet, emit)
            } else if tailBlocks > Self.maxTailBlocks {
                phase = .sustained
                releaseBlocks = 0
                release(.sound, emit)
            } else {
                release(.click, emit)
            }
        case .sustained:
            // Rises slowly, so a fan that comes on becomes background within a few seconds.
            backgroundDB = min(db, backgroundDB + 0.015)
            releaseBlocks = db < backgroundDB + Self.releaseDB ? releaseBlocks + 1 : 0
            if releaseBlocks >= 4 { phase = .quiet }
            release(.sound, emit)
        }
        lastDB = db
    }

    private mutating func followBackground(_ db: Float) {
        let rate: Float = db < backgroundDB ? 0.2 : 0.05
        backgroundDB = max(-75, backgroundDB + rate * (db - backgroundDB))
    }

    private func isClick(sampleRate: Float) -> Bool {
        guard heldBlocks <= Self.maxClickBlocks, heldCount > 0, heldSum > 0 else { return false }
        let crest = 20 * log10f(max(heldPeak, 1e-6)) - 10 * log10f(max(heldSum / Float(heldCount), 1e-12))
        let frequency = sampleRate / (2 * .pi) * (heldDiff / heldSum).squareRoot()
        return crest >= Self.minCrestDB && frequency >= Self.minFrequency
    }

    private mutating func hold() {
        heldSum += blockSum
        heldDiff += blockDiff
        heldPeak = max(heldPeak, blockPeak)
        heldCount += blockCount
        heldBlocks += 1
        clearBlock()
    }

    private mutating func flushHeld(_ kind: Kind, _ emit: (Resolved) -> Void) {
        emit(Resolved(kind: kind, start: position, count: heldCount, sumSquares: heldSum))
        position += heldCount
        heldSum = 0
        heldDiff = 0
        heldPeak = 0
        heldCount = 0
        heldBlocks = 0
    }

    private mutating func release(_ kind: Kind, _ emit: (Resolved) -> Void) {
        emit(Resolved(kind: kind, start: position, count: blockCount, sumSquares: blockSum))
        position += blockCount
        clearBlock()
    }

    private mutating func clearBlock() {
        blockSum = 0
        blockDiff = 0
        blockPeak = 0
        blockCount = 0
    }

    // MARK: Offline

    /// Turns down clicks that nobody is talking near, so typing does not become a speaker. A click
    /// within `guardSeconds` of any longer sound is left alone: the last "t" of a word looks just
    /// like one. Same length as the input. Allocates; not for an audio thread.
    static func quietingIsolatedClicks(
        in samples: [Float], sampleRate: Double = 16_000, guardSeconds: Double = 0.25
    ) -> [Float] {
        var gate = KeystrokeTransientGate()
        var clicks: [Range<Int>] = []
        var sounds: [Range<Int>] = []
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            gate.push(base, count: buf.count, sampleRate: sampleRate) { r in
                func add(_ list: inout [Range<Int>]) {
                    if let last = list.last, last.upperBound == r.start {
                        list[list.count - 1] = last.lowerBound..<(r.start + r.count)
                    } else {
                        list.append(r.start..<(r.start + r.count))
                    }
                }
                switch r.kind {
                case .click: add(&clicks)
                case .sound: add(&sounds)
                case .quiet: break
                }
            }
        }
        // Still undecided at the end: treat as a sound.
        if gate.position < samples.count { sounds.append(gate.position..<samples.count) }
        guard !clicks.isEmpty, guardSeconds.isFinite else { return samples }
        var out = samples
        let reach = SafeSampleIndex.at(guardSeconds, sampleRate: sampleRate, limit: samples.count)
        let ramp = max(1, Int(sampleRate * 0.001))
        var next = 0
        for c in clicks {
            while next < sounds.count, sounds[next].upperBound + reach <= c.lowerBound { next += 1 }
            if next < sounds.count, sounds[next].lowerBound < c.upperBound + reach { continue }
            // The ramps sit outside the click: its first instant is its loudest.
            for i in max(0, c.lowerBound - ramp)..<min(out.count, c.upperBound + ramp) {
                let outside = max(0, max(c.lowerBound - i, i - c.upperBound + 1))
                out[i] *= 0.03 + 0.97 * Float(outside) / Float(ramp + 1)
            }
        }
        return out
    }
}
