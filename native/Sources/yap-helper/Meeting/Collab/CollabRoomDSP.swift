import Accelerate
import Foundation

// MARK: - Source-Zero Gate (mute + hold-to-talk dictation)

/// Decides, at the moment audio is drained from the capture ring, whether a batch must be replaced
/// by exact zeros **before** it reaches the disk or the network. A short hold after release covers
/// audio captured just before the flag dropped but drained just after it (the drain runs every
/// 40 ms), so the tail of a private dictation never leaks.
final class CollabSourceZeroGate: @unchecked Sendable {
    static let releaseHoldSeconds: TimeInterval = 0.15
    /// Longer after Yap read in the user's own voice: what the room still rings with, and what was
    /// heard before the end but is only taken out of the capture buffer after it.
    static let readBackHoldSeconds: TimeInterval = 1

    private let lock = NSLock()
    private var muted = false
    /// The recording whose AirPods stem may mute. See `claimMute`.
    private var muteOwner = 0
    /// The last mute or unmute of that recording that was made. See `setMuted(_:owner:sequence:)`.
    private var muteSequence: UInt64 = 0
    private var dictating = false
    private var readingBack = false
    private var roomPaused = false
    private var holdUntilUptime: TimeInterval = 0
    private var roomPauseHoldUntilUptime: TimeInterval = 0
    private var muteHoldUntilUptime: TimeInterval = 0
    private var readBackHoldUntilUptime: TimeInterval = 0
    /// Dictation and a room's pause only zero at the source in rooms; solo meetings keep their
    /// existing exclude-at-finalize behavior. Mute, and Yap reading in the user's own voice, zero
    /// the mic in both.
    private var armed = false

    func setArmed(_ on: Bool) {
        lock.lock()
        armed = on
        if !on {
            roomPaused = false
            roomPauseHoldUntilUptime = 0
        }
        lock.unlock()
    }

    func setMuted(_ on: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        changeMuted(on, now: now)
        lock.unlock()
    }

    /// Muted by its user, as it was last left.
    var isMuted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return muted
    }

    /// A recording begins, unmuted. The gate outlives a recording: what the stem of this one says
    /// comes with the owner returned here, and whatever is still on its way from an earlier one
    /// is refused from now on.
    func claimMute(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return changeMuteOwner(now: now)
    }

    /// The recording of `owner` is over, and nothing of it stays muted. Nothing happens when
    /// another has begun since.
    func releaseMute(owner: Int, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        guard owner == muteOwner else { return }
        _ = changeMuteOwner(now: now)
    }

    /// Mutes or unmutes for the recording of `owner`. Whether it is still that recording's gate,
    /// and whether nothing later than `sequence` has been made, is asked under the lock that the
    /// change is made under, so nothing can come in between. Returns false, having changed
    /// nothing, when it is not.
    @discardableResult
    func setMuted(
        _ on: Bool, owner: Int, sequence: UInt64, now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard owner == muteOwner, sequence >= muteSequence else { return false }
        muteSequence = sequence
        changeMuted(on, now: now)
        return true
    }

    /// Whatever the recording of `owner` made before `sequence`, and has not brought here yet, is
    /// refused from now on. The mic stays as it is.
    func refuseMutes(before sequence: UInt64, owner: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard owner == muteOwner else { return }
        muteSequence = max(muteSequence, sequence)
    }

    /// Under the lock.
    private func changeMuteOwner(now: TimeInterval) -> Int {
        changeMuted(false, now: now)
        muteSequence = 0
        muteOwner += 1
        return muteOwner
    }

    /// Under the lock.
    private func changeMuted(_ on: Bool, now: TimeInterval) {
        if muted && !on { muteHoldUntilUptime = max(muteHoldUntilUptime, now + Self.releaseHoldSeconds) }
        muted = on
    }

    func setDictating(_ on: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        if dictating && !on { holdUntilUptime = max(holdUntilUptime, now + Self.releaseHoldSeconds) }
        dictating = on
        lock.unlock()
    }

    func setReadBack(_ on: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        if readingBack && !on { readBackHoldUntilUptime = max(readBackHoldUntilUptime, now + Self.readBackHoldSeconds) }
        readingBack = on
        lock.unlock()
    }

    func setRoomPaused(_ on: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        if roomPaused && !on {
            let until = now + Self.releaseHoldSeconds
            holdUntilUptime = max(holdUntilUptime, until)
            roomPauseHoldUntilUptime = max(roomPauseHoldUntilUptime, until)
        }
        roomPaused = on
        lock.unlock()
    }

    func shouldZero(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return muted || now < muteHoldUntilUptime || readingBack || now < readBackHoldUntilUptime
            || (armed && (dictating || roomPaused || now < holdUntilUptime))
    }

    func shouldZeroForRoomPause(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return armed && (roomPaused || now < roomPauseHoldUntilUptime) || readingBack || now < readBackHoldUntilUptime
    }

    /// Zeroes `samples` in place when the gate is closed. Returns true if it zeroed them.
    @discardableResult
    func apply(_ samples: inout [Float], now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !samples.isEmpty, shouldZero(now: now) else { return false }
        samples.withUnsafeMutableBufferPointer { buf in
            vDSP_vclr(buf.baseAddress!, 1, vDSP_Length(buf.count))
        }
        return true
    }

    /// Zeroes `samples` in place while the whole room is paused (used on system audio so a room
    /// pause silences both mic and call audio without stopping clock sync), or while Yap reads in
    /// the user's own voice, which macOS may play from a process that is not Yap's.
    @discardableResult
    func applyRoomPause(_ samples: inout [Float], now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !samples.isEmpty, shouldZeroForRoomPause(now: now) else { return false }
        samples.withUnsafeMutableBufferPointer { buf in
            vDSP_vclr(buf.baseAddress!, 1, vDSP_Length(buf.count))
        }
        return true
    }
}

// MARK: - 10 Hz Level Meter

/// Voice-band (300–3400 Hz) RMS per 100 ms block, an adaptive noise floor (10th percentile of the
/// last 10 s of unmuted blocks) and the resulting SNR — the numbers behind telemetry, the active-mic
/// caret and the amber "noisy" badge.
final class CollabLevelMeter {
    struct Reading: Equatable {
        var rmsDB: Float
        var snrDB: Float
        var floorDB: Float
        var isVoiceActive: Bool
        var isNoisy: Bool
    }

    static let blockSamples = 1_600
    static let historyBlocks = 100
    static let voiceSNR: Float = 8
    static let noisyFloorDB: Float = -46

    private let filter = CollabVoiceBand.makeFilter()
    private var pending: [Float] = []
    private var history: [Float] = []
    private(set) var latest = Reading(rmsDB: -100, snrDB: 0, floorDB: -100, isVoiceActive: false, isNoisy: false)

    /// Feeds 16 kHz samples; returns one reading per completed 100 ms block.
    @discardableResult
    func process(_ samples: [Float], muted: Bool) -> [Reading] {
        guard !samples.isEmpty else { return [] }
        let band = filter?.process(samples) ?? samples
        pending.append(contentsOf: band)
        var out: [Reading] = []
        while pending.count >= Self.blockSamples {
            var rms: Float = 0
            pending.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &rms, vDSP_Length(Self.blockSamples)) }
            pending.removeFirst(Self.blockSamples)
            let db = 20 * log10f(max(rms, 1e-5))
            if !muted && rms > 0 {
                history.append(db)
                if history.count > Self.historyBlocks { history.removeFirst(history.count - Self.historyBlocks) }
            }
            let floor = history.count >= 10 ? CollabVoiceBand.percentile(history, 0.1) : (history.min() ?? db)
            let snr = muted ? 0 : max(0, db - floor)
            latest = Reading(
                rmsDB: muted ? -100 : db, snrDB: snr, floorDB: floor,
                isVoiceActive: !muted && snr >= Self.voiceSNR && db > -60,
                isNoisy: history.count >= 10 && floor > Self.noisyFloorDB)
            out.append(latest)
        }
        return out
    }
}

// MARK: - Active Mic Selection (1.5 s hysteresis)

/// Picks the cleanest active mic for live captions. A challenger must stay ahead (by `marginDB`)
/// for `hysteresisNanos` before captions switch, so they never jitter between laptops mid-sentence.
struct CollabActiveMicSelector: Sendable {
    var hysteresisNanos: UInt64 = CollabRoomConstants.activeMicHysteresisNanos
    /// Faster switch when the previously active mic has gone completely quiet.
    var quietSwitchNanos: UInt64 = 400_000_000
    var marginDB: Float = 3
    var staleNanos: UInt64 = 1_000_000_000
    private(set) var current: String?
    private var challenger: String?
    private var challengerSince: UInt64 = 0
    private var challengerLastSeen: UInt64 = 0

    init(hysteresisNanos: UInt64 = CollabRoomConstants.activeMicHysteresisNanos) {
        self.hysteresisNanos = hysteresisNanos
    }

    /// `levels` keyed by device id, each with the local receive time (ns) of the reading.
    mutating func update(_ levels: [String: (AudioLevelTelemetry, UInt64)], now: UInt64) -> String? {
        func eligible(_ id: String) -> AudioLevelTelemetry? {
            guard let (t, at) = levels[id], now &- at <= staleNanos, !t.isMuted, t.isVoiceActive else { return nil }
            return t
        }
        let best = levels.keys.compactMap { id in eligible(id).map { (id, $0.snrDB) } }
            .max { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 > $1.0 }
        guard let best else {
            // Brief inter-word breaths (< 500 ms) shouldn't wipe a challenger's hysteresis progress.
            if challenger != nil, now &- challengerLastSeen > 500_000_000 { challenger = nil }
            // A muted (or vanished) current mic loses the caption at once.
            if let c = current, let (t, at) = levels[c], t.isMuted || now &- at > staleNanos { current = nil }
            if let c = current, levels[c] == nil { current = nil }
            return current
        }
        guard let cur = current else {
            current = best.0
            challenger = nil
            return current
        }
        if best.0 == cur {
            challenger = nil
            return current
        }
        if let curLevel = levels[cur], curLevel.0.isMuted || now &- curLevel.1 > staleNanos {
            current = best.0
            challenger = nil
            return current
        }
        let curEligible = eligible(cur)
        if let curT = curEligible, best.1 < curT.snrDB + marginDB {
            challenger = nil
            return current
        }
        let required = curEligible == nil ? min(hysteresisNanos, quietSwitchNanos) : hysteresisNanos
        if challenger != best.0 {
            challenger = best.0
            challengerSince = now
            challengerLastSeen = now
        } else {
            challengerLastSeen = now
            if now &- challengerSince >= required {
                current = best.0
                challenger = nil
            }
        }
        return current
    }
}

// MARK: - Simultaneous-Start Room Probe

/// The passive "same room?" check for Smart Merge. Only 20 ms voice-band log-energy envelopes are
/// exchanged (never audio), and they are compared with Phase 2's mean-removed (Pearson)
/// envelope correlation over 8 s windows, the same criteria as `CollabAcousticRoomCheck`.
enum CollabRoomProbe {
    static let hopSeconds = 0.02

    struct Result: Equatable, Sendable {
        var isSameRoom: Bool
        var lagSeconds: Double?
        var speechWindows: Int
        var confidentWindows: Int
    }

    static func envelope(_ samples: [Float], sampleRate: Int = 16_000) -> [Float] {
        CollabVoiceBand.logEnergyEnvelope(samples, sampleRate: sampleRate, hopSeconds: hopSeconds, windowSeconds: 0.02)
    }

    /// `otherStartOffsetSeconds`: where `other[0]` sits relative to `reference[0]` (from clock sync).
    static func compare(
        reference: [Float], other: [Float], otherStartOffsetSeconds: Double,
        windowSeconds: Double = 8, maxLagSeconds: Double = 0.3
    ) -> Result {
        let shift = Int((otherStartOffsetSeconds / hopSeconds).rounded())
        // Align: refIndex = otherIndex + shift.
        let refStart = max(0, shift)
        let otherStart = max(0, -shift)
        let n = min(reference.count - refStart, other.count - otherStart)
        let win = Int(windowSeconds / hopSeconds)
        guard n >= win / 2 else { return Result(isSameRoom: false, lagSeconds: nil, speechWindows: 0, confidentWindows: 0) }
        let a = Array(reference[refStart..<(refStart + n)])
        let b = Array(other[otherStart..<(otherStart + n)])
        let maxLag = Int((maxLagSeconds / hopSeconds).rounded(.up))
        var speech = 0
        var lags: [Double] = []
        var s = 0
        let step = max(1, win / 2)
        repeat {
            let e = min(n, s + win)
            let wa = Array(a[s..<e])
            let wb = Array(b[s..<e])
            if CollabAcousticLag.hasSpeechDynamics(wa, minRangeDB: 8), CollabAcousticLag.hasSpeechDynamics(wb, minRangeDB: 8) {
                speech += 1
                let corr = CollabAcousticLag.correlate(wa, wb, maxLag: maxLag, minOverlap: (e - s) / 2)
                if let peakIdx = corr.indices.max(by: { corr[$0] < corr[$1] }) {
                    let peak = corr[peakIdx]
                    let second = max(0.05, corr.indices.filter { abs($0 - peakIdx) > 3 }.map { corr[$0] }.max() ?? 0)
                    if peak >= 0.5 && peak / second >= 1.2 {
                        lags.append(Double(peakIdx - maxLag) * hopSeconds)
                    }
                }
            }
            s += step
        } while s + win <= n
        guard speech > 0, !lags.isEmpty else {
            return Result(isSameRoom: false, lagSeconds: nil, speechWindows: speech, confidentWindows: lags.count)
        }
        let sorted = lags.sorted()
        let median = sorted[sorted.count / 2]
        let consistent = lags.filter { abs($0 - median) <= 0.03 }.count
        let same = Double(lags.count) / Double(speech) >= 0.6 && Double(consistent) / Double(lags.count) >= 0.6
        return Result(isSameRoom: same, lagSeconds: same ? median : nil, speechWindows: speech, confidentWindows: lags.count)
    }
}
