import Accelerate
import Foundation
import SwiftUI

// MARK: - 1. Headphones-On Room Awareness (Live Alerts & Name-Call Tap)

struct AmbientAlertEvent: Equatable, Sendable {
    enum Kind: String, Sendable {
        case roomSound
        case nameCall
    }

    let kind: Kind
    let symbol: String
    let title: String
    let detail: String
    let at: Date
    /// Classifier confidence (0…1) for room sounds; nil for name calls.
    var confidence: Double? = nil
    /// Sound label (`Door knock`) for room sounds.
    var label: String? = nil
    /// Who called the user's name, for name calls.
    var caller: String? = nil
    /// The clipped turn that called the name (ambient text: hooks see it only when opted in).
    var snippet: String? = nil
    /// The ambient episode it was heard in, when one was open.
    var sessionId: String? = nil
    /// Transcript-clock start time (seconds) inside the session, when known at detection time.
    var timestampSeconds: Double? = nil
    /// Transcript-clock end time (seconds) inside the session, when known at detection time.
    var endSeconds: Double? = nil

    /// The same alert with who spoke and what they said taken out. A room sound has neither.
    var withoutSpeech: AmbientAlertEvent {
        guard kind == .nameCall else { return self }
        return AmbientAlertEvent(
            kind: kind, symbol: symbol, title: "Someone called your name", detail: "", at: at,
            confidence: confidence, sessionId: sessionId, timestampSeconds: timestampSeconds, endSeconds: endSeconds)
    }
}

/// Watches live ambient mic audio for high-signal room alerts (door knocks, phone rings, alarms,
/// doorbells, dog barking, crying) via off-ANE `.cpuOnly` CED-Tiny and inspects finalized ambient
/// slices for name calls while the user is wearing headphones / ANC AirPods.
///
/// Ultra-low-power invariants:
/// - Zero-shift fixed circular ring buffer (eliminates 160 KB `removeFirst` memmoves 4x/sec).
/// - Adaptive transient / energy-jump pre-gate + steady-noise spectral profile suppression
///   (learns steady fan/AC/traffic/hum after 1 CED run and suppresses repeats for 30 min while
///   NEVER suppressing sharp impulses or pulsing rings/alarms).
/// - Strict `.cpuOnly` execution (0% ANE, 0% GPU) + automatic 60 s idle model unload to reclaim RAM.
final class AmbientRoomAwareness: @unchecked Sendable {
    static let actionableSoundLabels: [String: (symbol: String, title: String)] = [
        "Door knock": ("door.left.hand.closed", "Door knock"),
        "Phone ring": ("phone.badge.waveform", "Phone ringing"),
        "Alarm / Siren": ("exclamationmark.triangle.fill", "Alarm or siren"),
        "Notification": ("bell.badge.fill", "Doorbell or chime"),
        "Dog barking": ("pawprint.fill", "Dog barking"),
        "Crying": ("waveform.badge.exclamationmark", "Crying detected"),
    ]

    static let steadyNoiseRawLabels: Set<String> = [
        "Fan", "Air conditioning", "Mechanical fan", "Hum", "Mains hum", "Buzz",
        "Engine", "Idling", "Traffic noise, roadway noise", "Rain", "Rain on surface",
        "White noise", "Pink noise", "Static", "Hiss", "Noise", "Environmental noise",
        "Wind", "Wind noise (microphone)", "Vacuum cleaner", "Hair dryer",
    ]

    private struct LearnedNoiseProfile {
        let bands: [Float] // L2-normalized 16-band energy profile
        let levelDB: Float
        let expiresAt: Date
    }

    private let lock = NSLock()
    private var ringBuffer: [Float]
    private var ringWritePos: Int = 0
    private var ringFilled: Int = 0
    private var samplesSinceLastCheck = 0
    private var lastAlertByKey: [String: Date] = [:]
    /// Turns already looked at for a name call, by episode, oldest episode first.
    private var seenCalloutTurns: [String: Set<String>] = [:]
    private var seenCalloutDocs: [String] = []
    private var lastCallouts: [String: (docId: String, start: Double, at: Date)] = [:]
    private var doubtfulCallouts: [String: (docId: String, start: Double)] = [:]
    private var calloutCounters = AmbientNameCallout.Counters()
    private var cachedTargets: (names: [String], others: Set<String>, targets: [AmbientNameCallout.Target])?

    // Adaptive noise/impulse gating & steady-noise suppression.
    private var adaptiveRMSFloor: Float = 0.004
    private var learnedSteadyProfiles: [LearnedNoiseProfile] = []
    private var tokenBucket: Double = 5.0
    private var lastTokenRefill: Date = Date()
    private var lastCEDInferenceAt: Date?
    private(set) var cedInferenceCount: Int = 0

    private let windowSamples = MeetingSoundEventDetector.windowSamples // 2.55 s @ 16 kHz
    private let checkHopSamples = 20_400 // 1.275 s
    private let soundCooldown: TimeInterval = 60
    private let nameCallCooldown: TimeInterval = 25
    static let modelIdleUnloadSeconds: TimeInterval = 60

    init() {
        self.ringBuffer = [Float](repeating: 0, count: MeetingSoundEventDetector.windowSamples)
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        ringWritePos = 0
        ringFilled = 0
        samplesSinceLastCheck = 0
        seenCalloutTurns.removeAll()
        seenCalloutDocs.removeAll()
        lastCallouts.removeAll()
        doubtfulCallouts.removeAll()
        adaptiveRMSFloor = 0.004
        learnedSteadyProfiles.removeAll()
        tokenBucket = 5.0
        lastCEDInferenceAt = nil
        cedInferenceCount = 0
    }

    /// Unloads the `.cpuOnly` CED-Tiny Core ML model if no alert check ran for >= 60 s.
    func unloadModelIfIdle(now: Date = Date()) {
        lock.lock()
        let shouldUnload: Bool
        if let last = lastCEDInferenceAt, now.timeIntervalSince(last) >= Self.modelIdleUnloadSeconds {
            lastCEDInferenceAt = nil
            shouldUnload = true
        } else {
            shouldUnload = false
        }
        lock.unlock()
        if shouldUnload {
            MeetingSoundEventDetector.cpuOnly.unload()
        }
    }

    /// Feeds a 16 kHz mono mic chunk from Ambient capture. Only invokes `.cpuOnly` CED-Tiny
    /// when a 1.28 s hop has accumulated AND either an impulse/crest jump occurs OR RMS rises
    /// above the adaptive floor AND does not match a learned steady-noise profile (fan/AC/hum).
    func ingestLiveMicChunk(
        _ chunk16k: [Float],
        now: Date = Date()
    ) -> AmbientAlertEvent? {
        let detector = MeetingSoundEventDetector.cpuOnly
        guard !chunk16k.isEmpty, detector.isAvailable else { return nil }

        // Fast zero-copy energy check on the incoming 256 ms chunk so dead-quiet rooms skip ring writes too.
        var chunkRMS: Float = 0
        var chunkPeak: Float = 0
        chunk16k.withUnsafeBufferPointer { buf in
            vDSP_rmsqv(buf.baseAddress!, 1, &chunkRMS, vDSP_Length(chunk16k.count))
            vDSP_maxmgv(buf.baseAddress!, 1, &chunkPeak, vDSP_Length(chunk16k.count))
        }

        let windowToInspect: (samples: [Float], isImpulsive: Bool)? = {
            lock.lock()
            defer { lock.unlock() }

            // Write chunk into zero-shift circular ring buffer.
            let cap = windowSamples
            var srcOff = 0
            while srcOff < chunk16k.count {
                let n = min(chunk16k.count - srcOff, cap - ringWritePos)
                chunk16k.withUnsafeBufferPointer { src in
                    ringBuffer.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress!.advanced(by: ringWritePos).update(from: src.baseAddress!.advanced(by: srcOff), count: n)
                    }
                }
                ringWritePos = (ringWritePos + n) % cap
                srcOff += n
            }
            ringFilled = min(cap, ringFilled + chunk16k.count)
            samplesSinceLastCheck += chunk16k.count

            // Asymmetric adaptive RMS floor update.
            if chunkRMS < adaptiveRMSFloor * 1.4 {
                adaptiveRMSFloor = adaptiveRMSFloor * 0.92 + chunkRMS * 0.08
            } else {
                adaptiveRMSFloor = min(0.08, adaptiveRMSFloor * 1.008)
            }
            adaptiveRMSFloor = max(0.002, adaptiveRMSFloor)

            guard ringFilled >= cap, samplesSinceLastCheck >= checkHopSamples else {
                return nil
            }
            samplesSinceLastCheck = 0

            // Linearize circular ring once every 1.275 s only if energy is non-trivial.
            var ordered = [Float](repeating: 0, count: cap)
            let tail = cap - ringWritePos
            ringBuffer.withUnsafeBufferPointer { src in
                ordered.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: src.baseAddress!.advanced(by: ringWritePos), count: tail)
                    if ringWritePos > 0 {
                        dst.baseAddress!.advanced(by: tail).update(from: src.baseAddress!, count: ringWritePos)
                    }
                }
            }

            var winRMS: Float = 0
            var winPeak: Float = 0
            ordered.withUnsafeBufferPointer { buf in
                vDSP_rmsqv(buf.baseAddress!, 1, &winRMS, vDSP_Length(cap))
                vDSP_maxmgv(buf.baseAddress!, 1, &winPeak, vDSP_Length(cap))
            }
            guard winPeak >= 0.045 else { return nil }

            // Compute subframe modulation & crest factor to distinguish sharp impulses / pulsing
            // alerts from steady fan / AC hum.
            let crest = winPeak / max(winRMS, 1e-5)
            let isImpulsive = (crest >= 6.5 && winPeak >= max(0.06, adaptiveRMSFloor * 3.5))
                || Self.hasEnvelopeModulation(ordered, rmsFloor: adaptiveRMSFloor)

            // Reject steady stationary hum (low crest, low modulation) when RMS isn't spiking.
            if !isImpulsive && winRMS < max(0.015, adaptiveRMSFloor * 1.65) {
                return nil
            }

            // Steady-noise learned-profile suppression (non-impulsive triggers only).
            if !isImpulsive {
                let (bands, levelDB) = Self.coarseSpectralProfile(ordered)
                learnedSteadyProfiles.removeAll { $0.expiresAt <= now }
                for prof in learnedSteadyProfiles {
                    if abs(levelDB - prof.levelDB) <= 3.5 && Self.cosine(bands, prof.bands) >= 0.96 {
                        return nil
                    }
                }
                // Token bucket rate limiter for non-impulsive triggers (burst 5, 1 token / 3 s).
                let elapsed = max(0, now.timeIntervalSince(lastTokenRefill))
                tokenBucket = min(5.0, tokenBucket + elapsed / 3.0)
                lastTokenRefill = now
                guard tokenBucket >= 1.0 else { return nil }
                tokenBucket -= 1.0
            }

            return (ordered, isImpulsive)
        }()

        guard let inspected = windowToInspect else {
            unloadModelIfIdle(now: now)
            return nil
        }

        let (hits, topRaw) = detector.classifySingleWindow(samples16k: inspected.samples, channel: .mic)

        lock.lock()
        lastCEDInferenceAt = now
        cedInferenceCount += 1
        // Learn steady-noise spectral profile when top raw class is fan/AC/hum/traffic AND no alert scored >= 0.05.
        if !inspected.isImpulsive,
           let top = topRaw.first,
           Self.steadyNoiseRawLabels.contains(top.label)
        {
            let maxAlertScore = hits
                .filter { Self.actionableSoundLabels[$0.label] != nil }
                .map(\.confidence)
                .max() ?? 0
            if maxAlertScore < 0.05 {
                let (bands, levelDB) = Self.coarseSpectralProfile(inspected.samples)
                learnedSteadyProfiles.removeAll { $0.expiresAt <= now }
                if learnedSteadyProfiles.count >= 4 { learnedSteadyProfiles.removeFirst() }
                learnedSteadyProfiles.append(LearnedNoiseProfile(
                    bands: bands, levelDB: levelDB, expiresAt: now.addingTimeInterval(30 * 60)))
            }
        }
        lock.unlock()

        guard let best = hits
            .filter({ Self.actionableSoundLabels[$0.label] != nil && $0.confidence >= 0.72 })
            .max(by: { $0.confidence < $1.confidence }),
            let meta = Self.actionableSoundLabels[best.label]
        else { return nil }

        let key = "sound:\(best.label)"
        lock.lock()
        let prev = lastAlertByKey[key]
        if let prev, now.timeIntervalSince(prev) < soundCooldown {
            lock.unlock()
            return nil
        }
        lastAlertByKey[key] = now
        lock.unlock()

        return AmbientAlertEvent(
            kind: .roomSound,
            symbol: meta.symbol,
            title: meta.title,
            detail: "Heard in room · \(Int((best.confidence * 100).rounded()))%",
            at: now,
            confidence: Double(best.confidence),
            label: best.label
        )
    }

    /// True if 40 ms subframe RMS shows pulsing / impulsive modulation (knocks, rings, alarms, barking)
    /// rather than flat stationary fan/AC noise.
    static func hasEnvelopeModulation(_ samples: [Float], rmsFloor: Float) -> Bool {
        let subN = 640 // 40 ms @ 16 kHz
        let nSub = samples.count / subN
        guard nSub >= 8 else { return false }
        var sum: Float = 0
        var sumSq: Float = 0
        var maxRms: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<nSub {
                var r: Float = 0
                vDSP_rmsqv(base.advanced(by: i * subN), 1, &r, vDSP_Length(subN))
                sum += r
                sumSq += r * r
                if r > maxRms { maxRms = r }
            }
        }
        let mean = sum / Float(nSub)
        guard mean > 1e-5 else { return false }
        let variance = max(0, (sumSq / Float(nSub)) - mean * mean)
        let cv = sqrtf(variance) / mean
        return cv >= 0.35 && maxRms >= max(0.025, rmsFloor * 2.2)
    }

    /// Fast 16-band energy profile (normalized) + overall level in dBFS for steady-noise fingerprinting.
    static func coarseSpectralProfile(_ samples: [Float]) -> (bands: [Float], levelDB: Float) {
        let n = 1024
        guard samples.count >= n else { return ([Float](repeating: 0, count: 16), -80) }
        let off = (samples.count - n) / 2
        var rms: Float = 0
        samples.withUnsafeBufferPointer { buf in
            vDSP_rmsqv(buf.baseAddress!.advanced(by: off), 1, &rms, vDSP_Length(n))
        }
        let levelDB = 20.0 * log10f(max(rms, 1e-6))

        guard let setup = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2)) else {
            return ([Float](repeating: 0, count: 16), levelDB)
        }
        defer { vDSP_destroy_fftsetup(setup) }
        var win = [Float](repeating: 0, count: n)
        vDSP_hann_window(&win, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var real = [Float](repeating: 0, count: n / 2)
        var imag = [Float](repeating: 0, count: n / 2)
        var magSq = [Float](repeating: 0, count: n / 2)
        for i in 0..<(n / 2) {
            real[i] = samples[off + 2 * i] * win[2 * i]
            imag[i] = samples[off + 2 * i + 1] * win[2 * i + 1]
        }
        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, 10, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magSq, 1, vDSP_Length(n / 2))
            }
        }
        let edges = [1, 3, 5, 8, 12, 17, 24, 33, 45, 61, 83, 113, 153, 207, 279, 379, 511]
        var bands = [Float](repeating: 0, count: 16)
        var normSq: Float = 0
        for b in 0..<16 {
            var s: Float = 0
            for bin in edges[b]..<edges[b + 1] { s += magSq[bin] }
            let v = log10f(1.0 + s)
            bands[b] = v
            normSq += v * v
        }
        let norm = max(sqrtf(normSq), 1e-6)
        for b in 0..<16 { bands[b] /= norm }
        return (bands, levelDB)
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var dot: Float = 0
        for i in 0..<a.count { dot += a[i] * b[i] }
        return dot
    }

    /// Name-call counts since this Mac started listening.
    var nameCalloutCounters: AmbientNameCallout.Counters {
        lock.lock(); defer { lock.unlock() }
        return calloutCounters
    }

    /// The newest call in `doc`, for a caller that shows one. See `nameCalls`.
    func checkNameCalls(
        in doc: MeetingTranscriptDocument,
        targetNames: [String],
        now: Date = Date()
    ) -> AmbientAlertEvent? {
        nameCalls(in: doc, targetNames: targetNames, now: now).last
    }

    /// Everybody who called the user in turns not looked at before, oldest first.
    ///
    /// Each turn is judged once, however many of them a slice brings. A name called again within
    /// `nameCallCooldown` of the last alert for it is the same call; another of the user's names,
    /// or the same one later in the conversation, is not. The distance is measured on the episode's
    /// own clock, since a slice hands over ten minutes of talk in one moment.
    ///
    /// - Parameter since: turns that ended before this (episode seconds) are old: room alerts were
    ///   only just switched on, and nobody wants to hear about the last hour.
    func nameCalls(
        in doc: MeetingTranscriptDocument,
        targetNames: [String],
        otherNames: Set<String> = [],
        since: Double? = nil,
        now: Date = Date()
    ) -> [AmbientAlertEvent] {
        let names = Self.normalizedAlertNames(targetNames)
        guard !names.isEmpty else { return [] }
        let targets = calloutTargets(names, others: otherNames)
        let youIds = Set(doc.speakers.filter(\.isYou).map(\.id))
        var events: [AmbientAlertEvent] = []

        lock.lock()
        defer { lock.unlock() }
        for seg in doc.segments.sorted(by: { $0.start < $1.start }) where !seg.isProvisional && !seg.isPeerMuted {
            guard rememberCalloutTurnLocked(seg.id, of: doc.id) else { continue }
            if let since, seg.end < since { continue }
            guard seg.speakerId != "YOU", !youIds.contains(seg.speakerId) else { continue }

            var called: [String: AmbientNameCallout.Match] = [:]
            for hit in AmbientNameCallout.hits(in: seg.text, words: seg.words, targets: targets) {
                if hit.address == .mentioned {
                    calloutCounters.rejectedThirdPerson += 1
                } else if AmbientNameCallout.isCall(hit) {
                    if called[hit.name] != .literal { called[hit.name] = hit.match }
                } else if let last = doubtfulCallouts[hit.name], last.docId == doc.id,
                          seg.start > last.start, seg.start - last.start <= AmbientNameCallout.retrySeconds {
                    if called[hit.name] == nil { called[hit.name] = .doubtful }
                } else {
                    calloutCounters.lowConfidenceCandidate += 1
                    doubtfulCallouts[hit.name] = (doc.id, seg.start)
                }
            }
            for name in targets.map(\.name) {
                guard let match = called[name] else { continue }
                doubtfulCallouts[name] = nil
                if let last = lastCallouts[name] {
                    let apart = last.docId == doc.id ? abs(seg.start - last.start) : now.timeIntervalSince(last.at)
                    if apart < nameCallCooldown {
                        calloutCounters.cooldownSuppressed += 1
                        continue
                    }
                }
                lastCallouts[name] = (doc.id, seg.start, now)
                switch match {
                case .literal: calloutCounters.literalHit += 1
                case .phonetic: calloutCounters.phoneticHit += 1
                case .doubtful: calloutCounters.retryConfirmedHit += 1
                }
                // One turn is one alert, whichever of the user's names were in it.
                if events.last?.timestampSeconds != seg.start || events.last?.endSeconds != seg.end {
                    events.append(Self.nameCallEvent(seg, in: doc, at: now))
                }
            }
        }
        return events
    }

    private static func nameCallEvent(
        _ seg: MeetingSegment, in doc: MeetingTranscriptDocument, at now: Date
    ) -> AmbientAlertEvent {
        let resolved = doc.resolvedLabel(for: seg.speakerId).trimmingCharacters(in: .whitespacesAndNewlines)
        let caller = (resolved.isEmpty || VibeAnalytics.isUnlabeledSpeakerName(resolved))
            ? "Someone in the room"
            : resolved
        let snippet = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = snippet.count > 64 ? String(snippet.prefix(64)) + "…" : snippet
        return AmbientAlertEvent(
            kind: .nameCall,
            symbol: "person.wave.2.fill",
            title: "\(caller) called your name",
            detail: "“\(clipped)”",
            at: now,
            caller: caller,
            snippet: clipped,
            timestampSeconds: seg.start,
            endSeconds: seg.end
        )
    }

    /// Aliases take a moment to work out, and the names hardly ever change.
    private func calloutTargets(_ names: [String], others: Set<String>) -> [AmbientNameCallout.Target] {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedTargets, cached.names == names, cached.others == others { return cached.targets }
        let targets = AmbientNameCallout.targets(for: names, others: others)
        cachedTargets = (names, others, targets)
        return targets
    }

    /// True the first time a turn is seen. Remembers the last few episodes, which may still be
    /// finishing beside the open one.
    private func rememberCalloutTurnLocked(_ segmentId: String, of docId: String) -> Bool {
        if seenCalloutTurns[docId] == nil {
            if seenCalloutDocs.count >= 6 { seenCalloutTurns[seenCalloutDocs.removeFirst()] = nil }
            seenCalloutDocs.append(docId)
        }
        return seenCalloutTurns[docId, default: []].insert(segmentId).inserted
    }

    static func normalizedAlertNames(_ raw: [String]) -> [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for item in raw {
            for part in item.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" }) {
                let clean = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard clean.count >= 2, seen.insert(clean).inserted else { continue }
                out.append(clean)
            }
        }
        return out
    }

    /// Words that, right before a name, make it a mention about the person rather than a call to
    /// them (`dating Raj`, `for Raj`, `told Raj`, `Mayank is …` is fine, `this is Raj` is not).
    static let thirdPersonLeadWords: Set<String> = [
        "dating", "dated", "date", "for", "about", "with", "of", "from", "to", "telling", "told", "tell",
        "asked", "asking", "ask", "saw", "seen", "met", "called", "likes", "loves", "hates", "is", "was",
    ]

    /// True when `text` calls one of `names` (vocative: `Hey Raj`, `Raj, can you…`, `…right, Raj?`,
    /// `Raj!`), not just mentions them (`she's dating Raj`, `this is for Raj`).
    static func textCallsName(_ text: String, names: [String]) -> Bool {
        AmbientNameCallout.hits(in: text, targets: AmbientNameCallout.targets(for: names))
            .contains(where: AmbientNameCallout.isCall)
    }
}

// MARK: - 2. Open Loops / Promises Tracker

struct AmbientOpenLoop: Codable, Identifiable, Equatable, Sendable {
    /// One turn of the conversation around a commitment.
    struct ContextLine: Codable, Equatable, Sendable {
        let speaker: String
        let text: String
        /// True for the turn the commitment was spoken in.
        let isMatch: Bool
    }

    /// How a completed loop was marked done. Legacy completed loops saved before this field
    /// existed decode with `nil` and remain hidden from the open-loops strip.
    enum CompletionSource: String, Codable, Equatable, Sendable {
        case manual
        case autoSuggested
    }

    let id: String
    /// The commitment as a crisp imperative (`Send this to my manager`).
    var text: String
    var withSpeaker: String?
    let sessionId: String
    var sessionTitle: String
    let timestampSeconds: Double
    let createdAt: String
    var completed: Bool
    /// Optional short topic for this loop (filled by a later pass; nil today).
    var contextSummary: String? = nil
    /// The turns around the commitment: up to two before, the commitment itself, one after.
    var contextLines: [ContextLine]? = nil
    /// The extractor's wording, kept when the on-device model rewrote `text` into a
    /// self-contained action, so re-extraction still recognises (and dismissals still cover) it.
    var originalText: String? = nil
    /// `.manual` when ticked off by the user, `.autoSuggested` when detected from a later transcript.
    var completionSource: CompletionSource? = nil
    /// ISO-8601 timestamp when a later conversation resolved this loop.
    var suggestedDoneAt: String? = nil
    /// Session ID of the conversation/meeting that resolved this loop.
    var suggestedDoneSessionId: String? = nil
    /// Offset in seconds inside `suggestedDoneSessionId` where it was resolved.
    var suggestedDoneTimestampSeconds: Double? = nil
    /// Short excerpt of the turn that resolved this loop.
    var suggestedDoneQuote: String? = nil
    /// Sessions where the user reopened a false-positive auto-done suggestion so future slice
    /// commits of those sessions never re-suggest it.
    var rejectedDoneSessionIds: [String]? = nil

    /// True when this loop was auto-suggested done from a later conversation.
    var isAutoSuggestedDone: Bool { completed && completionSource == .autoSuggested }

    /// Visible on the Home open-loops strip: all open loops plus any loop marked done in this
    /// model (`.manual` or `.autoSuggested`) until the user explicitly dismisses it.
    /// Legacy `completed == true && completionSource == nil` history stays hidden.
    var isVisibleOnStrip: Bool { !completed || completionSource != nil }

    var suggestedDoneDate: Date? {
        suggestedDoneAt.flatMap { PageLoading.parseISO8601Date($0) }
    }

    /// `11:24a`: compact wall-clock time of the resolving moment.
    var suggestedDoneCompactTimeLabel: String? {
        suggestedDoneDate.map { Self.compactTime($0) }
    }

    /// `11:24 AM`: full wall-clock time of the resolving moment, for the popover.
    var suggestedDoneTimeLabel: String? {
        suggestedDoneDate.map { Self.dateTimeLabel($0) }
    }

    /// The wording re-extraction produces for this loop.
    var extractedText: String { originalText ?? text }

    var createdDate: Date? {
        PageLoading.parseISO8601Date(createdAt)
    }

    /// When it was said on the wall clock: the session start plus the offset into it.
    var spokenAt: Date? {
        createdDate.map { $0.addingTimeInterval(max(0, timestampSeconds)) }
    }

    /// `11:42a`: the wall-clock time it was said (the raw offset only when the date is unknown).
    var wallClockLabel: String {
        spokenAt.map { Self.compactTime($0) } ?? MeetingFormatting.clock(timestampSeconds)
    }

    /// `11:42 AM`, for the context popover.
    var spokenTimeLabel: String {
        spokenAt.map { Self.dateTimeLabel($0) } ?? MeetingFormatting.clock(timestampSeconds)
    }

    static func dateTimeLabel(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let clock = AmbientFormat.time.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return clock }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday, \(clock)" }
        let day = calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? AmbientFormat.monthDay.string(from: date)
            : date.formatted(date: .abbreviated, time: .omitted)
        return "\(day), \(clock)"
    }

    /// `11:42a` / `3:05p`.
    static func compactTime(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let hour = parts.hour ?? 0
        let display = hour % 12 == 0 ? 12 : hour % 12
        return String(format: "%d:%02d%@", display, parts.minute ?? 0, hour < 12 ? "a" : "p")
    }

    /// The session's title when it says something (`Sync with Bishal`), not an auto title
    /// like `Ambient — Dec 9, 9:46 AM`.
    var meaningfulSessionTitle: String? {
        let title = sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.isGenericTitle(title) ? nil : title
    }

    /// The topic to show next to the action: the summary, else a title that says something.
    var topicLabel: String? {
        if let summary = contextSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            return summary
        }
        return meaningfulSessionTitle
    }

    /// True when the action leans on something said earlier (`this`, `that`, `it`, `link`, `them`).
    var hasDanglingReference: Bool {
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        return !words.isDisjoint(with: Self.danglingWords)
    }

    /// A short cue for what a dangling `this` / `it` / `link` refers to: the summary, then a
    /// title that says something, then the gist of the turn right before the commitment.
    /// nil when the action already stands on its own.
    var displayContextHint: String? {
        guard hasDanglingReference else { return nil }
        if let topic = topicLabel { return topic }
        guard let lines = contextLines, let matchIndex = lines.firstIndex(where: \.isMatch), matchIndex > 0 else {
            return nil
        }
        return Self.gist(of: lines[matchIndex - 1].text)
    }

    static func isGenericTitle(_ raw: String) -> Bool {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if title.count < 2 { return true }
        if ["conversation", "untitled", "untitled meeting", "ambient", "meeting", "new meeting"].contains(title) {
            return true
        }
        return title.range(of: #"^(ambient|meeting|conversation)\s*[—–-]"#, options: .regularExpression) != nil
    }

    /// The first few words of a turn, enough to recognise what was being talked about.
    static func gist(of text: String, maxWords: Int = 9, maxLength: Int = 44) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        var out = words.prefix(maxWords).joined(separator: " ")
        var clipped = words.count > maxWords
        if out.count > maxLength {
            out = String(out.prefix(maxLength)).trimmingCharacters(in: .whitespaces)
            clipped = true
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?"))
        return out.isEmpty ? nil : (clipped ? out + "…" : out)
    }

    private static let danglingWords: Set<String> = ["this", "that", "it", "link", "them", "these", "those"]
}

enum AmbientOpenLoopStore {
    static var defaultURL: URL {
        Paths.support
            .appendingPathComponent("ambient", isDirectory: true)
            .appendingPathComponent("open-loops.json")
    }

    /// High-precision local commitment extractor: pulls the user's own promises ("I'll send the
    /// DMG to Mayank…", "Let me check the logs after lunch…"), phrased as crisp imperatives,
    /// each with the turns around it for context. `YapPromiseFilter` decides what is a promise:
    /// one without a person, a date or a concrete deliverable is left out, and so is one said
    /// while somebody else was talking. Loops that are already saved are not judged again.
    static func extract(
        from doc: MeetingTranscriptDocument,
        youAliases: Set<String> = [],
        now: Date = Date()
    ) -> [AmbientOpenLoop] {
        let normalizedAliases = Set(youAliases.map { $0.lowercased() })
        let youIds = Set(doc.speakers.filter(\.isYou).map(\.id))
        let namedOthers: [String] = doc.speakers
            .filter { !$0.isYou && $0.id != "YOU" && doc.speakerMatchDecisions?[$0.id] == nil &&
                doc.speakerSuggestions?[$0.id] == nil }
            .map { doc.resolvedLabel(for: $0.id).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !VibeAnalytics.isUnlabeledSpeakerName($0) && !normalizedAliases.contains($0.lowercased()) }
        let others = Set(namedOthers)
        // Only a dedicated local channel can identify its speaker by channel alone.
        let localMic = doc.captureMode == .dualChannel && doc.collab == nil && !doc.isAmbient
        let singleMicID = localMic && Set(doc.segments.lazy.filter {
            $0.channel == .mic && !$0.isPeerMuted
        }.map(\.speakerId)).count == 1

        let isoNow = ISO8601DateFormatter().string(from: now)
        var out: [AmbientOpenLoop] = []
        var seenKeys: Set<String> = []
        let turns = contextTurns(in: doc)

        for seg in doc.segments where !seg.isProvisional && !seg.isPeerMuted {
            let rawName = doc.resolvedLabel(for: seg.speakerId).trimmingCharacters(in: .whitespacesAndNewlines)
            guard doc.speakerMatchDecisions?[seg.speakerId] != .unknown,
                  doc.speakerSuggestions?[seg.speakerId] == nil else { continue }
            let isYou = seg.speakerId == "YOU"
                || (singleMicID && seg.channel == .mic && youIds.isEmpty
                    && VibeAnalytics.isUnlabeledSpeakerName(rawName))
                || youIds.contains(seg.speakerId)
                || normalizedAliases.contains(rawName.lowercased())
            guard isYou else { continue }

            for promise in YapPromiseFilter.promises(in: seg.text, knownNames: namedOthers) {
                guard let cleaned = extractCommitmentClause(promise.text),
                      !isCrossTalk(promise, in: seg, of: doc) else { continue }
                let key = dedupeKey(sessionId: doc.id, text: cleaned)
                guard seenKeys.insert(key).inserted else { continue }
                let lines = contextLines(aroundTurnWithId: seg.id, focus: promise.text, in: turns)
                let nearby = others.intersection(lines.filter { !$0.isMatch }.map(\.speaker))
                let primaryOther = others.count == 1 ? others.first : (nearby.count == 1 ? nearby.first : nil)
                out.append(AmbientOpenLoop(
                    id: "\(doc.id)-\(Int(seg.start.rounded()))-\(stableHash(cleaned.lowercased()) % 100_000)",
                    text: cleaned,
                    withSpeaker: primaryOther,
                    sessionId: doc.id,
                    sessionTitle: doc.title,
                    timestampSeconds: seg.start,
                    createdAt: doc.createdAt.isEmpty ? isoNow : doc.createdAt,
                    completed: false,
                    contextLines: lines.isEmpty ? nil : lines
                ))
            }
        }
        return out
    }

    /// True when somebody else was talking over the promise itself, so whose words these are is
    /// a guess. A turn that only overlaps elsewhere (an "mhm", a quick reply) still counts.
    static func isCrossTalk(
        _ promise: YapPromiseFilter.Match, in seg: MeetingSegment, of doc: MeetingTranscriptDocument
    ) -> Bool {
        let before = (seg.text as NSString).substring(to: promise.utf16Offset).split(whereSeparator: \.isWhitespace).count
        let count = promise.text.split(whereSeparator: \.isWhitespace).count
        // Without a time for every word there is only the flag on the whole turn.
        guard count > 0, seg.words.count == seg.text.split(whereSeparator: \.isWhitespace).count,
              before + count <= seg.words.count else { return seg.isOverlap }
        let words = seg.words[before..<(before + count)]
        if Double(words.filter(\.isOverlap).count) >= Double(count) * 0.25 { return true }
        let start = words.map(\.start).min() ?? seg.start, end = words.map(\.end).max() ?? seg.end
        let limit = min(0.5, (end - start) * 0.25)
        return doc.segments.contains {
            $0.speakerId != seg.speakerId && !$0.isProvisional && min($0.end, end) - max($0.start, start) > limit
        }
    }

    /// A hash that is the same in every launch (`String.hashValue` is not).
    static func stableHash(_ text: String) -> Int {
        var hash: UInt64 = 5381
        for byte in text.utf8 { hash = (hash &* 33) &+ UInt64(byte) }
        return Int(hash % UInt64(Int32.max))
    }

    // MARK: Commitment phrasing

    private static let leadPattern =
        #"(?:i['’]ll|i\s+will|i['’]m\s+(?:going\s+to|gonna)|i\s+am\s+(?:going\s+to|gonna)|i\s+can(?=\s+(?:"#
            + YapPromiseFilter.pattern(for: YapPromiseFilter.sendingVerbs) + #")\b)|let\s+me|remind\s+me\s+to|i\s+need\s+to|i\s+have\s+to|i\s+should|i\s+promised\s+to|don['’]t\s+forget\s+to|we\s+need\s+to)"#
    private static let softenerPattern = #"(?:(?:just|quickly|also|probably|definitely|actually|really|maybe|then|personally|go\s+ahead\s+and|make\s+sure\s+to)\s+)*"#
    /// The filter's own verbs. With a list of its own here, a promise the filter kept
    /// ("I'll forward the invoice to Alex") could be lost again on its way to a task.
    private static let verbPattern = "(?:" + YapPromiseFilter.pattern(for: YapPromiseFilter.verbs) + ")"

    private static let commitmentRegex = try? NSRegularExpression(
        pattern: #"\b"# + leadPattern + #"\s+"# + softenerPattern + "(" + verbPattern + #")\b"#,
        options: [.caseInsensitive])
    private static let legacyLeadRegex = try? NSRegularExpression(
        pattern: "^" + leadPattern + #"\b"#, options: [.caseInsensitive])
    private static let imperativeRegex = try? NSRegularExpression(
        pattern: "^(" + verbPattern + #")\b"#, options: [.caseInsensitive])
    /// Where a commitment stops and the reasoning or small talk after it starts.
    private static let tailRegex = try? NSRegularExpression(
        pattern: #"(?:\s*,\s*|\s+)(?:because|but|although|though|so\s+(?:that|i|you|we|they|he|she|it)|and\s+(?:i|we|they|he|she|you)|i\s+(?:think|guess|mean|was)|i[’\x27]ll)\b.*$|\s*,\s*(?:so|and\s+then|then|okay|ok|right|yeah|you\s+know|i\s+mean|i\s+think|i\s+guess)\b.*$"#,
        options: [.caseInsensitive])

    /// Words that add nothing to a task.
    static let fillerWords: Set<String> = [
        "um", "uh", "er", "hmm", "like", "just", "actually", "basically", "literally", "okay", "ok", "please",
        "yeah", "yep", "well", "really", "maybe", "probably", "kinda", "sorta", "anyway", "anyways",
    ]
    /// Words that point at something without naming it: pronouns, glue words, and vague time.
    static let vagueWords: Set<String> = [
        "it", "that", "this", "these", "those", "them", "they", "he", "she", "him", "her", "you", "me", "us", "we",
        "i", "my", "your", "our", "their", "his", "its", "one", "ones", "something", "anything", "everything",
        "yours", "ours", "theirs", "hers", "myself", "someone", "whatever", "somewhere", "else",
        "how", "what", "why", "where", "which", "who", "whether", "seems", "looks", "actual", "after", "before",
        "stuff", "thing", "things", "some", "any", "all", "more", "bit", "lot",
        "a", "an", "the", "to", "for", "on", "in", "at", "of", "with", "by", "from", "up", "out", "off", "over",
        "into", "about", "back", "and", "or", "but", "if", "when", "then", "as", "so", "than", "around", "through",
        "now", "later", "soon", "today", "again", "too", "also", "first", "once", "there", "here", "sometime",
        "eventually", "quick", "quickly", "real", "right", "away", "asap", "minute", "second", "sec", "moment", "time",
        "is", "are", "was", "be", "been", "am", "do", "did", "done", "does", "can", "will", "would", "should",
        "could", "get", "got", "see", "know", "think", "guess", "mean", "need", "have", "has", "had", "let", "go",
    ]
    /// Words a task should never end on (`Send link after or something` → `Send link`).
    private static let danglingTailWords: Set<String> = [
        "after", "before", "to", "for", "with", "on", "at", "by", "in", "of", "and", "or", "the", "a", "an",
        "something", "so", "then", "too", "also", "i", "guess", "think", "you", "know", "whatever",
    ]

    static func words(in text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'’")) }
            .filter { !$0.isEmpty }
    }

    /// True when `text` is a legacy loop that still opens with its "I'll …" lead-in.
    static func hasCommitmentLead(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return legacyLeadRegex?.firstMatch(in: text, range: range) != nil
    }

    /// Turns one spoken clause into a task, or nil when it is not a concrete commitment.
    /// `I have to send this to my manager` → `Send this to my manager`; `I will add it` → nil.
    static func extractCommitmentClause(_ raw: String) -> String? {
        let clean = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count <= 220, !clean.hasSuffix("?"),
              let match = commitmentRegex?.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
              let verb = Range(match.range(at: 1), in: clean),
              let lead = Range(match.range, in: clean) else { return nil }
        let prefix = String(clean[..<lead.lowerBound])
        guard !isReportedSpeech(before: prefix),
              prefix.range(of: #"(?i)\b(?:if|unless|imagine|suppose|whether)\b|\b(?:maybe|perhaps|said|says|asked|quoted|told|thought|used\s+to|was\s+thinking)\b[^,;]*$|["“]\s*$"#, options: .regularExpression) == nil,
              clean[lead].range(of: #"(?i)\b(?:maybe|probably)\b"#, options: .regularExpression) == nil
        else { return nil }
        return cleanedAction(String(clean[verb.lowerBound...]))
    }

    /// Apply the same object and sentence checks to incoming and already saved suggestions.
    static func cleanedAction(_ raw: String) -> String? {
        var task = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.hasSuffix("?"), !task.hasSuffix("…"), !task.hasSuffix("..."),
              let action = imperativeRegex?.firstMatch(in: task, range: NSRange(task.startIndex..., in: task)),
              let verb = Range(action.range, in: task) else { return nil }
        let verbCount = words(in: String(task[verb])).count
        let lower = task.lowercased()
        guard lower.range(of: #"\b(?:unless|instead|never\s+mind|forget\s+it|actually\s+no|maybe\s+not|won['’]t)\b"#,
                          options: .regularExpression) == nil else { return nil }
        if let tailRegex {
            task = tailRegex.stringByReplacingMatches(
                in: task, range: NSRange(task.startIndex..., in: task), withTemplate: "")
        }
        task = trimDanglingTail(task.trimmingCharacters(in: CharacterSet(charactersIn: ".! ")))
        let body = words(in: task).dropFirst(verbCount).filter { !fillerWords.contains($0) }
        let inquiry = ["check ", "confirm ", "ask ", "look into ", "test "].contains(where: lower.hasPrefix)
        guard let last = body.last, body.count <= 16, task.count <= 120,
              !["as", "because", "how", "where", "when", "which", "what", "until", "from", "about"].contains(last),
              !last.hasSuffix("’s"), !last.hasSuffix("'s"),
              !body.contains("something"), !body.contains("whatever"),
              inquiry || Set(body).isDisjoint(with: ["how", "whether", "if"]),
              !body.contains("don't"), !body.contains("don’t"),
              !body.contains(where: { ["he's", "it's", "she's", "i'm", "they're", "we're", "you're"].contains($0.replacingOccurrences(of: "’", with: "'")) })
        else { return nil }
        // Validate the object before a conjunction. A second verb or an aside
        // cannot turn a vague first clause into a task.
        let object = body.prefix { !["and", "or", "so"].contains($0) }
        guard object.contains(where: {
            !vagueWords.contains($0) && $0 != "link" && ($0.count >= 2 || $0.contains(where: \.isNumber))
        })
        else { return nil }
        return task.prefix(1).uppercased() + task.dropFirst()
    }

    /// `she's like`, `he was just like`, `they said`, `some guy told me` … right before a commitment.
    private static let reportedSpeechRegex = try? NSRegularExpression(
        pattern: #"\b(?:he|she|they|someone|guy|girl)(?:['’](?:s|re))?(?:\s+(?:was|is|were|just|literally))*\s+(?:like|said|says|told\s+\w+)\s*[:,"“]?\s*(?:\S+\s+){0,3}$"#,
        options: [.caseInsensitive])

    /// True when the text right before a commitment introduces someone else's words (with no
    /// clause break such as a comma or `but` in between).
    static func isReportedSpeech(before prefix: String) -> Bool {
        guard let reportedSpeechRegex, !prefix.isEmpty else { return false }
        let range = NSRange(prefix.startIndex..., in: prefix)
        guard let m = reportedSpeechRegex.firstMatch(in: prefix, range: range),
              let r = Range(m.range, in: prefix)
        else { return false }
        // A clause break after the quote marker means the commitment is the speaker's own.
        let tail = prefix[r].lowercased()
        let markerEnd = tail.range(of: #"(?:like|said|says|told\s+\w+)"#, options: .regularExpression)?.upperBound
        let afterMarker = markerEnd.map { String(tail[$0...]) } ?? ""
        if afterMarker.range(of: #"[,;]\s*\S|\b(?:but|and|so)\b"#, options: .regularExpression) != nil { return false }
        return true
    }

    /// Drops trailing punctuation, filler and words a task cannot end on.
    private static func trimDanglingTail(_ text: String) -> String {
        var parts = text.split(separator: " ").map(String.init)
        while let last = parts.last {
            let bare = last.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if bare.isEmpty || fillerWords.contains(bare) || danglingTailWords.contains(bare) {
                parts.removeLast()
            } else {
                break
            }
        }
        return parts.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,;:—–-"))
    }

    // MARK: Conversation context

    /// One spoken turn, flattened for context lookups.
    struct ContextTurn: Equatable, Sendable {
        let id: String
        let speaker: String
        let text: String
        let start: Double
    }

    static let contextLineLimit = 140

    /// Every finished, non-empty turn of `doc`, in order, with resolved speaker names.
    static func contextTurns(in doc: MeetingTranscriptDocument) -> [ContextTurn] {
        let youIds = Set(doc.speakers.filter(\.isYou).map(\.id))
        return doc.segments.compactMap { seg in
            guard !seg.isProvisional, !seg.isPeerMuted else { return nil }
            let text = seg.text
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let label = doc.resolvedLabel(for: seg.speakerId).trimmingCharacters(in: .whitespacesAndNewlines)
            let speaker = seg.speakerId == "YOU" || youIds.contains(seg.speakerId) ? "You" : (label.isEmpty ? "Speaker" : label)
            return ContextTurn(id: seg.id, speaker: speaker, text: text, start: seg.start)
        }
    }

    /// Up to two turns before, the matching turn, and one after. A neighbour that only repeats
    /// what the same speaker says in the turn next to it (a slice-boundary echo) is skipped.
    static func contextLines(
        aroundTurnWithId id: String, focus: String, in turns: [ContextTurn]
    ) -> [AmbientOpenLoop.ContextLine] {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return [] }
        return contextLines(aroundIndex: index, focus: focus, in: turns)
    }

    /// Context for a loop that was saved without any: the turn closest to its timestamp
    /// (preferring one that contains the commitment) and its neighbours.
    static func contextLines(for loop: AmbientOpenLoop, in doc: MeetingTranscriptDocument) -> [AmbientOpenLoop.ContextLine] {
        let turns = contextTurns(in: doc)
        guard !turns.isEmpty else { return [] }
        let needle = loop.text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        let nearby = turns.indices.filter { abs(turns[$0].start - loop.timestampSeconds) <= 20 }
        let index = nearby.first(where: { turns[$0].text.lowercased().contains(needle) })
            ?? nearby.min(by: { abs(turns[$0].start - loop.timestampSeconds) < abs(turns[$1].start - loop.timestampSeconds) })
            ?? turns.indices.min(by: { abs(turns[$0].start - loop.timestampSeconds) < abs(turns[$1].start - loop.timestampSeconds) })
        guard let index else { return [] }
        return contextLines(aroundIndex: index, focus: loop.text, in: turns)
    }

    private static func contextLines(
        aroundIndex index: Int, focus: String, in turns: [ContextTurn]
    ) -> [AmbientOpenLoop.ContextLine] {
        func echoes(_ a: ContextTurn, _ b: ContextTurn) -> Bool {
            guard a.speaker == b.speaker else { return false }
            let x = a.text.lowercased(), y = b.text.lowercased()
            return x == y || y.contains(x)
        }
        let match = turns[index]
        var before: [ContextTurn] = []
        var cursor = index - 1
        var nextKept = match
        while cursor >= 0, before.count < 2 {
            let turn = turns[cursor]
            if !echoes(turn, nextKept) {
                before.insert(turn, at: 0)
                nextKept = turn
            }
            cursor -= 1
        }
        var after: ContextTurn? = nil
        cursor = index + 1
        while cursor < turns.count, after == nil {
            if !echoes(turns[cursor], match) { after = turns[cursor] }
            cursor += 1
        }
        var lines = before.map {
            AmbientOpenLoop.ContextLine(speaker: $0.speaker, text: excerpt($0.text), isMatch: false)
        }
        lines.append(AmbientOpenLoop.ContextLine(
            speaker: match.speaker, text: excerpt(match.text, around: focus), isMatch: true))
        if let after {
            lines.append(AmbientOpenLoop.ContextLine(speaker: after.speaker, text: excerpt(after.text), isMatch: false))
        }
        return lines
    }

    /// `text` cut to about `contextLineLimit` characters, keeping `focus` in view when given.
    static func excerpt(_ text: String, around focus: String? = nil, limit: Int = contextLineLimit) -> String {
        guard text.count > limit else { return text }
        var start = text.startIndex
        if let focus, !focus.isEmpty,
           let range = text.range(of: focus, options: [.caseInsensitive, .diacriticInsensitive])
        {
            let lead = text.distance(from: text.startIndex, to: range.lowerBound)
            if lead + min(focus.count, limit) > limit {
                start = text.index(range.lowerBound, offsetBy: -min(lead, 24))
                // Never start in the middle of a word.
                if start > text.startIndex, let space = text[start...].firstIndex(of: " "), space < range.lowerBound {
                    start = text.index(after: space)
                }
            }
        }
        let available = text[start...]
        var body = String(available.prefix(limit))
        let clippedEnd = available.count > limit
        if clippedEnd, let space = body.lastIndex(of: " "), body.distance(from: body.startIndex, to: space) > limit / 2 {
            body = String(body[..<space])
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return (start > text.startIndex ? "…" : "") + body + (clippedEnd ? "…" : "")
    }

    // MARK: Storage

    /// Serializes every read-modify-write of `open-loops.json` + its dismissed-keys sidecar
    /// (slice commits on the audio I/O queue race UI completes / dismisses on main). Held no
    /// longer than one wait for the file lock and what is done under it.
    private static let lock = NSLock()
    /// How long to wait for another process, such as `yap loops`, to finish its change.
    static var lockTimeout = YapNoFollowFolder.lockTimeout

    /// One lock for the loops and their dismissed keys: they change together.
    static func lockURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(lockName(for: url.lastPathComponent))
    }

    private static func lockName(for name: String) -> String { ".\(name).lock" }

    /// Runs `body`, everything from reading the store to writing it back, while no other thread
    /// or process changes it. When the lock cannot be had `body` does not run, nothing is
    /// written, and the result is `fallback`. Not to be used inside another.
    ///
    /// Reading alone takes no lock: each file is replaced whole, so there is always a whole one.
    private static func changing<T>(
        _ url: URL, creating: Bool = false, otherwise fallback: @autoclosure () -> T, _ body: (LockedFiles) -> T
    ) -> T {
        lock.lock(); defer { lock.unlock() }
        do {
            let (folder, name) = try YapNoFollowFolder.containing(url, creating: creating)
            return try folder.holdingLock(lockName(for: name), timeout: lockTimeout) {
                body(LockedFiles(folder: folder, name: name))
            }
        } catch {
            // Without a folder there are no loops to change.
            if error as? YapNoFollowFolder.Failure != .missing { Log.info("open loops were not changed: \(error)") }
            return fallback()
        }
    }

    /// The store while its lock is held, in the very folder the lock is in. A change goes through
    /// this and never by way of the URL: that can lead to another folder by now, whose lock
    /// somebody else holds.
    private struct LockedFiles {
        let folder: YapNoFollowFolder
        let name: String
        private var dismissedName: String { AmbientOpenLoopStore.dismissedName(for: name) }

        func load() -> [AmbientOpenLoop] {
            AmbientOpenLoopStore.loops(in: try? folder.contents(of: name, maxBytes: maxFileBytes))
        }

        func save(_ items: [AmbientOpenLoop]) {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? enc.encode(items) else { return }
            replace(name, with: data)
        }

        func loadDismissedKeys() -> Set<String> {
            AmbientOpenLoopStore.keys(in: try? folder.contents(of: dismissedName, maxBytes: maxFileBytes))
        }

        func saveDismissedKeys(_ keys: Set<String>) {
            if keys.isEmpty {
                try? folder.remove(dismissedName)
                return
            }
            // Bounded: keep the newest-sorted 500 keys (dismissals are rare).
            let bounded = Array(keys.sorted().suffix(500))
            guard let data = try? JSONEncoder().encode(bounded) else { return }
            replace(dismissedName, with: data)
        }

        /// `false` when one of the two files is there, or a link is, and it will not be read.
        var areMissingOrReadable: Bool {
            do {
                for name in [name, dismissedName] { _ = try folder.contents(of: name, maxBytes: maxFileBytes) }
                return true
            } catch {
                return false
            }
        }

        /// Whole or not at all. Leaves alone what would not be read.
        private func replace(_ name: String, with data: Data) {
            do {
                try folder.replace(name, with: data, maxBytes: maxFileBytes, temporaryName: ".\(name).\(UUID().uuidString)")
            } catch {
                Log.info("open loops were not saved: \(error)")
            }
        }
    }

    static func dedupeKey(sessionId: String, text: String) -> String {
        "\(sessionId)::\(text.lowercased())"
    }

    /// The task behind a loop's text, lowercased: a legacy `I'll send the link` and today's
    /// `Send the link` are the same loop.
    static func canonicalText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasCommitmentLead(trimmed), let task = extractCommitmentClause(trimmed) { return task.lowercased() }
        return (cleanedAction(trimmed) ?? trimmed).lowercased()
    }

    /// `dedupeKey` over the canonical task, so loops saved before the phrasing changed still
    /// match (and stay dismissed).
    static func canonicalKey(sessionId: String, text: String) -> String {
        "\(sessionId)::\(canonicalText(text))"
    }

    private static func canonicalKey(fromStoredKey key: String) -> String {
        guard let split = key.range(of: "::") else { return key }
        return canonicalKey(sessionId: String(key[..<split.lowerBound]), text: String(key[split.upperBound...]))
    }

    /// Brings loops saved by an older extractor up to date: `I'll …` lead-ins become crisp
    /// tasks, fragments with nothing to act on are dropped, and the duplicates that leaves
    /// behind collapse into the first one.
    static func sanitized(_ items: [AmbientOpenLoop]) -> [AmbientOpenLoop] {
        var seen: Set<String> = []
        var out: [AmbientOpenLoop] = []
        out.reserveCapacity(items.count)
        for var item in items {
            if item.completed || item.completionSource != nil || item.rejectedDoneSessionIds != nil ||
                item.originalText != nil || item.contextSummary != nil {
                out.append(item)
                continue
            }
            if hasCommitmentLead(item.text) {
                guard let task = extractCommitmentClause(item.text) else { continue }
                item.text = task
            } else if item.contextLines?.contains(where: \.isMatch) == true,
                      imperativeRegex?.firstMatch(in: item.text, range: NSRange(item.text.startIndex..., in: item.text)) != nil {
                guard let task = cleanedAction(item.text) else { continue }
                item.text = task
            }
            guard seen.insert(canonicalKey(sessionId: item.sessionId, text: item.text)).inserted else { continue }
            out.append(item)
        }
        return out
    }

    /// Sidecar holding keys the user dismissed so later slice commits never re-add them.
    static func dismissedURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("dismissed.json")
    }

    /// The name `dismissedURL` ends in.
    private static func dismissedName(for name: String) -> String {
        (name as NSString).deletingPathExtension + ".dismissed.json"
    }

    static func loadDismissedKeys(for url: URL = defaultURL) -> Set<String> {
        keys(in: contents(of: dismissedURL(for: url)))
    }

    static func load(from url: URL = defaultURL) -> [AmbientOpenLoop] {
        loops(in: contents(of: url))
    }

    static func save(_ items: [AmbientOpenLoop], to url: URL = defaultURL) {
        changing(url, creating: true, otherwise: ()) { $0.save(items) }
    }

    private static func keys(in data: Data?) -> Set<String> {
        guard let data, let keys = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(keys)
    }

    private static func loops(in data: Data?) -> [AmbientOpenLoop] {
        guard let data, let decoded = try? JSONDecoder().decode([AmbientOpenLoop].self, from: data) else { return [] }
        return sanitized(decoded)
    }

    /// Far more than 120 loops with their context, or 500 keys, take. A larger file is not one
    /// of ours: it is not read, and not written over.
    static let maxFileBytes = 4 * 1024 * 1024

    /// For reading alone. `nil` when there is no file, and when it is not one to trust: behind a
    /// symbolic link (its own, or that of any folder above it), not a plain file, or too large.
    private static func contents(of url: URL) -> Data? {
        guard let (folder, name) = try? YapNoFollowFolder.containing(url, creating: false) else { return nil }
        return try? folder.contents(of: name, maxBytes: maxFileBytes)
    }

    /// Adds the commitments found in `document`. A loop already stored keeps its state and
    /// id but picks up the session's current title and the fullest context seen so far (the
    /// turn after a commitment often lands in a later slice).
    @discardableResult
    static func ingest(
        document: MeetingTranscriptDocument,
        youAliases: Set<String> = [],
        in url: URL = defaultURL
    ) -> [AmbientOpenLoop] {
        let extracted = extract(from: document, youAliases: youAliases)
        guard !extracted.isEmpty else { return load(from: url) }
        return changing(url, creating: true, otherwise: load(from: url)) { files in
            // Without knowing what was dismissed, adding a loop could bring one of those back.
            guard files.areMissingOrReadable else { return files.load() }
            var existing = files.load()
            let dismissed = Set(files.loadDismissedKeys().map(canonicalKey(fromStoredKey:)))
            var seen = Set(existing.map { canonicalKey(sessionId: $0.sessionId, text: $0.text) })
            seen.formUnion(existing.compactMap { loop in
                loop.originalText.map { canonicalKey(sessionId: loop.sessionId, text: $0) }
            })
            var changed = false
            for item in extracted {
                let key = canonicalKey(sessionId: item.sessionId, text: item.text)
                guard !dismissed.contains(key) else { continue }
                if seen.insert(key).inserted {
                    existing.insert(item, at: 0)
                    changed = true
                } else if let idx = existing.firstIndex(where: {
                    canonicalKey(sessionId: $0.sessionId, text: $0.text) == key
                        || canonicalKey(sessionId: $0.sessionId, text: $0.extractedText) == key
                }) {
                    var updated = existing[idx]
                    updated.sessionTitle = item.sessionTitle
                    if let lines = item.contextLines, lines.count >= (updated.contextLines?.count ?? 0) {
                        updated.contextLines = lines
                    }
                    updated.withSpeaker = item.withSpeaker
                    if updated != existing[idx] {
                        existing[idx] = updated
                        changed = true
                    }
                }
            }
            if existing.count > 120 {
                existing = Array(existing.prefix(120))
                changed = true
            }
            if changed { files.save(existing) }
            return existing
        }
    }

    @discardableResult
    static func setCompleted(
        id: String,
        completed: Bool,
        source: AmbientOpenLoop.CompletionSource = .manual,
        in url: URL = defaultURL
    ) -> [AmbientOpenLoop] {
        return changing(url, otherwise: load(from: url)) { files in
            var existing = files.load()
            if let idx = existing.firstIndex(where: { $0.id == id }) {
                if completed {
                    existing[idx].completed = true
                    existing[idx].completionSource = source
                    if source == .manual {
                        existing[idx].suggestedDoneAt = nil
                        existing[idx].suggestedDoneSessionId = nil
                        existing[idx].suggestedDoneTimestampSeconds = nil
                        existing[idx].suggestedDoneQuote = nil
                    }
                } else {
                    if let rejectedSession = existing[idx].suggestedDoneSessionId, !rejectedSession.isEmpty {
                        var rejected = existing[idx].rejectedDoneSessionIds ?? []
                        if !rejected.contains(rejectedSession) {
                            rejected.append(rejectedSession)
                        }
                        existing[idx].rejectedDoneSessionIds = rejected
                    }
                    // Preserve an explicit reopen even for a manually completed suggestion.
                    if existing[idx].rejectedDoneSessionIds == nil { existing[idx].rejectedDoneSessionIds = [] }
                    existing[idx].completed = false
                    existing[idx].completionSource = nil
                    existing[idx].suggestedDoneAt = nil
                    existing[idx].suggestedDoneSessionId = nil
                    existing[idx].suggestedDoneTimestampSeconds = nil
                    existing[idx].suggestedDoneQuote = nil
                }
                files.save(existing)
            }
            return existing
        }
    }

    /// Marks an open loop as auto-suggested done from a later transcript. Returns the updated
    /// list on change, or nil when the loop is missing, already completed, or the user reopened
    /// a prior suggestion from `sessionId`.
    @discardableResult
    static func markSuggestedDone(
        id: String,
        sessionId: String,
        timestampSeconds: Double,
        quote: String?,
        at date: Date = Date(),
        in url: URL = defaultURL
    ) -> [AmbientOpenLoop]? {
        return changing(url, otherwise: nil) { files in
            var existing = files.load()
            guard let idx = existing.firstIndex(where: { $0.id == id }) else { return nil }
            guard !existing[idx].completed else { return nil }
            if (existing[idx].rejectedDoneSessionIds ?? []).contains(sessionId) { return nil }

            let cleanQuote: String? = quote.flatMap { raw in
                let trimmed = raw
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”"))
                guard !trimmed.isEmpty else { return nil }
                return trimmed.count > 120
                    ? String(trimmed.prefix(119)).trimmingCharacters(in: .whitespaces) + "…"
                    : trimmed
            }

            existing[idx].completed = true
            existing[idx].completionSource = .autoSuggested
            existing[idx].suggestedDoneAt = ISO8601DateFormatter().string(from: date)
            existing[idx].suggestedDoneSessionId = sessionId
            existing[idx].suggestedDoneTimestampSeconds = max(0, timestampSeconds)
            existing[idx].suggestedDoneQuote = cleanQuote
            files.save(existing)
            return existing
        }
    }

    /// Removes every completed loop from the store and records their canonical keys in
    /// `open-loops.dismissed.json` so re-ingesting earlier sessions never resurrects them.
    @discardableResult
    static func dismissAllCompleted(in url: URL = defaultURL) -> [AmbientOpenLoop] {
        return changing(url, otherwise: load(from: url)) { files in
            var existing = files.load()
            let removed = existing.filter(\.completed)
            guard !removed.isEmpty else { return existing }
            existing.removeAll(where: \.completed)
            files.save(existing)
            var dismissed = files.loadDismissedKeys()
            for item in removed {
                dismissed.insert(canonicalKey(sessionId: item.sessionId, text: item.text))
                if let original = item.originalText {
                    dismissed.insert(canonicalKey(sessionId: item.sessionId, text: original))
                }
            }
            files.saveDismissedKeys(dismissed)
            return existing
        }
    }

    /// Dismisses an open loop: removed now and remembered so re-extraction never brings it back.
    @discardableResult
    static func delete(id: String, in url: URL = defaultURL) -> [AmbientOpenLoop] {
        return changing(url, otherwise: load(from: url)) { files in
            var existing = files.load()
            let removed = existing.filter { $0.id == id }
            existing.removeAll { $0.id == id }
            files.save(existing)
            if !removed.isEmpty {
                var dismissed = files.loadDismissedKeys()
                for item in removed {
                    dismissed.insert(dedupeKey(sessionId: item.sessionId, text: item.text))
                    if let original = item.originalText {
                        dismissed.insert(dedupeKey(sessionId: item.sessionId, text: original))
                    }
                }
                files.saveDismissedKeys(dismissed)
            }
            return existing
        }
    }

    /// Replaces a vague loop's text with the on-device model's self-contained rewrite. A no-op when
    /// the loop is gone or its text changed since `expectedText` was read.
    @discardableResult
    static func applyResolvedText(
        id: String, expectedText: String, resolved: String, in url: URL = defaultURL
    ) -> [AmbientOpenLoop]? {
        return changing(url, otherwise: nil) { files in
            var existing = files.load()
            guard let idx = existing.firstIndex(where: { $0.id == id }), existing[idx].text == expectedText else {
                return nil
            }
            let clean = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.caseInsensitiveCompare(expectedText) != .orderedSame else { return nil }
            if existing[idx].originalText == nil { existing[idx].originalText = expectedText }
            existing[idx].text = clean
            files.save(existing)
            return existing
        }
    }

    /// Sets a loop's `contextSummary` (an approved hook's `annotate` response).
    @discardableResult
    static func setContextSummary(id: String, summary: String, in url: URL = defaultURL) -> [AmbientOpenLoop]? {
        return changing(url, otherwise: nil) { files in
            var existing = files.load()
            guard let idx = existing.firstIndex(where: { $0.id == id }) else { return nil }
            let clean = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard existing[idx].contextSummary != clean else { return existing }
            existing[idx].contextSummary = clean.isEmpty ? nil : clean
            files.save(existing)
            return existing
        }
    }

    @discardableResult
    static func prune(sessionIds: Set<String> = [], since cutoff: Date? = nil, in url: URL = defaultURL) -> [AmbientOpenLoop] {
        return changing(url, otherwise: load(from: url)) { files in
            var existing = files.load()
            let before = existing.count
            existing.removeAll { item in
                if sessionIds.contains(item.sessionId) { return true }
                if let cutoff, let dt = item.createdDate, dt >= cutoff { return true }
                return false
            }
            if existing.count != before {
                files.save(existing)
            }
            // Forgotten sessions leave nothing behind, not even their dismissed-keys entries.
            if !sessionIds.isEmpty {
                let dismissed = files.loadDismissedKeys()
                let kept = dismissed.filter { key in
                    !sessionIds.contains(where: { key.hasPrefix("\($0)::") })
                }
                if kept.count != dismissed.count { files.saveDismissedKeys(kept) }
            }
            return existing
        }
    }
}

// MARK: - 3. Opt-In Ambient Context Bridge for Coding Agents (~/.yap/ambient/recent.md)

enum AmbientAgentContextBridge {
    /// `recent.md` is removed once the room has been quiet this long.
    static let quietExpirySeconds: TimeInterval = 15 * 60

    // Privacy mute and config changes clear the default file even on a hardware-free
    // controller. Never let a fixture touch the user's live context.
    private static let testContext = FileManager.default.temporaryDirectory
        .appendingPathComponent("yap-test-context-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("recent.md")

    static var recentMarkdownURL: URL {
        if TestDataGuard.isRunningUnderXCTest { return testContext }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".yap", isDirectory: true)
            .appendingPathComponent("ambient", isDirectory: true)
            .appendingPathComponent("recent.md")
    }

    /// Serializes writes against `clear()` so a Forget can never be undone by a late write.
    private static let lock = NSLock()

    /// The Ambient Vault is on, as the app itself has it (its switch, on a Mac that can seal).
    /// Asked under `lock` by every write. Whoever writes has a copy of the settings of its own
    /// that can be behind; what an agent may read does not wait for it to catch up.
    private static let ambientVaultOn = PhoneSyncLiveFlag(false)

    /// The app read its Ambient Vault switch, or it changed. While the vault is on nothing is
    /// written, and what was written before it was switched on (turns, and photos' captions and
    /// text) is removed now, not when it expires.
    static func setAmbientVaultOn(_ on: Bool, at url: URL = recentMarkdownURL) {
        lock.lock()
        defer { lock.unlock() }
        ambientVaultOn.set(on)
        if on { try? FileManager.default.removeItem(at: url) }
    }

    /// How much of what was read in one photo `recent.md` is given.
    static let photoTextLimit = 400
    /// How many photos one `recent.md` holds: the newest ones.
    static let photoLimit = 12

    /// Writes a clean, bounded Markdown rolling transcript of the last `windowMinutes` (default 15m)
    /// of ambient speech when the user has explicitly opted into Agent Context.
    /// `shouldWrite` is re-checked under the lock right before writing (e.g. "not forgotten").
    ///
    /// The file is this session as it is now, never less: when no turn and no photo of it is
    /// left to tell (the only photo was taken back, the words have left the window), the file is
    /// removed under the same lock. So it is while the app says the Ambient Vault is on.
    ///
    /// `photos` are the photos a paired iPhone sent for this same session. Those taken in the
    /// window are set among the turns in the order things happened, each on one line: its
    /// caption, then what the iPhone read in it, cleaned and cut short. Whatever was written on
    /// a whiteboard is somebody else's words; it is never more than one bounded line here.
    static func updateRecentContext(
        from doc: MeetingTranscriptDocument,
        photos: [AmbientSyncedPhoto] = [],
        windowMinutes: Double = 15,
        now: Date = Date(),
        to url: URL = recentMarkdownURL,
        shouldWrite: () -> Bool = { true }
    ) {
        let iso = ISO8601DateFormatter()
        let baseDate = iso.date(from: doc.createdAt) ?? now
        let cutoff = now.addingTimeInterval(-windowMinutes * 60)

        let recentSegments = doc.segments.filter { seg in
            guard !seg.isProvisional, !seg.isPeerMuted, !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            let segDate = baseDate.addingTimeInterval(seg.end)
            return segDate >= cutoff
        }
        // Only this session's photos, and only those taken in the window.
        let recentPhotos = photos
            .filter { $0.sessionId == doc.id && $0.capturedAt >= cutoff && $0.capturedAt <= now.addingTimeInterval(30) }
            .sorted { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id }
            .suffix(photoLimit)
        guard !recentSegments.isEmpty || !recentPhotos.isEmpty else {
            // Nothing of this session may be told any more: the last photo was taken back, or
            // what was said has left the window. What was written before does not stay behind
            // to be read until it expires.
            lock.lock()
            defer { lock.unlock() }
            try? FileManager.default.removeItem(at: url)
            return
        }

        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "h:mm a"

        // Turns first at equal times, in the order they were given.
        var entries: [(at: Date, order: Int, line: String)] = []
        for seg in recentSegments.suffix(60) {
            let speaker = doc.resolvedLabel(for: seg.speakerId)
            let at = baseDate.addingTimeInterval(seg.start)
            entries.append((
                at, entries.count,
                "- **\(speaker)** (\(timeFmt.string(from: at))): \(seg.text.trimmingCharacters(in: .whitespacesAndNewlines))"))
        }
        for photo in recentPhotos {
            entries.append((photo.capturedAt, entries.count, photoLine(photo, timeFormatter: timeFmt)))
        }
        entries.sort { $0.at != $1.at ? $0.at < $1.at : $0.order < $1.order }

        var lines: [String] = []
        lines.append("# Recent Ambient Context (Last \(Int(windowMinutes)) min · Local Only)")
        lines.append("")
        lines.append("_Updated \(timeFmt.string(from: now)) · Session: \(doc.title) (`\(doc.id)`)_")
        lines.append("")
        lines.append(contentsOf: entries.map(\.line))
        lines.append("")

        lock.lock()
        defer { lock.unlock() }
        guard !ambientVaultOn.isOn else {
            // Sealed moments are told to nobody, and nothing told before the seal is left.
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard shouldWrite() else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// `- **[Photo]** (2:00 PM): caption — what was read`, on one line and bounded.
    static func photoLine(_ photo: AmbientSyncedPhoto, timeFormatter: DateFormatter) -> String {
        let caption = QuickRecapSummarizer.untrustedText(photo.caption ?? "", maxChars: photoTextLimit)
        let read = QuickRecapSummarizer.untrustedText(photo.ocrText ?? "", maxChars: photoTextLimit)
        let said = [caption, read].filter { !$0.isEmpty }.joined(separator: " — ")
        let head = "- **[\(photo.kindLabel)]** (\(timeFormatter.string(from: photo.capturedAt)))"
        return said.isEmpty ? head : "\(head): \(said)"
    }

    /// Immediately scrubs `~/.yap/ambient/recent.md` whenever Privacy Mute, Forget, or opt-out is triggered.
    static func clear(at url: URL = recentMarkdownURL) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }

    /// A photo of `sessionId` was taken back, forgotten or replaced, and that session is not one
    /// `recent.md` can be written from again (it is closed, muted, sealed or standing aside).
    /// When the file was written for that session and tells of a photo, it is removed: nothing
    /// in it says which photo a line is, so what it says of the one that is gone cannot stay.
    /// A file with no photo in it, or one written for another session, is left alone.
    /// Returns true when the file was removed.
    @discardableResult
    static func clear(ifTellingOfPhotosOf sessionId: String, at url: URL = recentMarkdownURL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let data = FileManager.default.contents(atPath: url.path) else { return false }
        if let text = String(data: data, encoding: .utf8) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            // The header ends with the session it was written for; a photo's line begins with its kind.
            guard lines.contains(where: { $0.hasSuffix("(`\(sessionId)`)_") }),
                  lines.contains(where: { $0.hasPrefix("- **[") })
            else { return false }
        }
        // Written for that session with a photo in it, or not readable at all.
        try? FileManager.default.removeItem(at: url)
        return true
    }

    /// Removes `recent.md` when it hasn't been refreshed for `quietExpirySeconds`.
    /// Returns true when the file was expired.
    @discardableResult
    static func expireIfStale(now: Date = Date(), at url: URL = recentMarkdownURL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date,
              now.timeIntervalSince(modified) >= quietExpirySeconds
        else { return false }
        try? FileManager.default.removeItem(at: url)
        return true
    }
}

// MARK: - 4. Open Loops Pills (Home)

/// Open loops grouped by the conversation or meeting they were extracted from.
struct AmbientOpenLoopGroup: Identifiable, Equatable, Sendable {
    var id: String { sessionId }
    let sessionId: String
    let title: String
    let isAmbient: Bool
    let timeLabel: String
    let latestDate: Date
    let loops: [AmbientOpenLoop]
}

extension AmbientOpenLoopStore {
    /// Groups open loops by their source conversation/meeting (`sessionId`), ordering groups
    /// newest-first by latest spoken timestamp and items within each group chronologically.
    /// Resolves live titles from `sessions` when available so later AI titles or user renames
    /// appear automatically.
    static func grouped(
        loops: [AmbientOpenLoop],
        sessions: [MeetingSessionRecord] = []
    ) -> [AmbientOpenLoopGroup] {
        guard !loops.isEmpty else { return [] }
        let sessionById = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var buckets: [String: [AmbientOpenLoop]] = [:]
        var order: [String] = []
        for loop in loops {
            if buckets[loop.sessionId] == nil { order.append(loop.sessionId) }
            buckets[loop.sessionId, default: []].append(loop)
        }

        var groups: [AmbientOpenLoopGroup] = []
        groups.reserveCapacity(order.count)
        for sid in order {
            let items = (buckets[sid] ?? []).sorted { a, b in
                if a.completed != b.completed {
                    return !a.completed
                }
                if a.timestampSeconds != b.timestampSeconds {
                    return a.timestampSeconds < b.timestampSeconds
                }
                return a.id < b.id
            }
            guard let first = items.first else { continue }
            let rec = sessionById[sid]
            let isAmbient: Bool
            if let rec {
                isAmbient = rec.isAmbient
            } else {
                isAmbient = first.sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased().hasPrefix("ambient")
            }

            let liveTitle = rec?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle: String
            if let liveTitle, !liveTitle.isEmpty, !AmbientOpenLoop.isGenericTitle(liveTitle) {
                resolvedTitle = liveTitle
            } else if let meaningful = items.compactMap(\.meaningfulSessionTitle).first {
                resolvedTitle = meaningful
            } else {
                resolvedTitle = isAmbient ? "Ambient conversation" : "Meeting"
            }

            let latestDate = items.compactMap { $0.spokenAt ?? $0.createdDate }.max() ?? .distantPast
            let timeLabel = first.spokenTimeLabel
            groups.append(AmbientOpenLoopGroup(
                sessionId: sid,
                title: resolvedTitle,
                isAmbient: isAmbient,
                timeLabel: timeLabel,
                latestDate: latestDate,
                loops: items
            ))
        }

        return groups.sorted { a, b in
            if a.latestDate != b.latestDate { return a.latestDate > b.latestDate }
            return a.sessionId < b.sessionId
        }
    }
}

/// Open loops grouped by the conversation or meeting they came from: each group shows a quiet,
/// clickable source header above its compact capsule pills. Clicking a pill opens the conversation
/// context popover; clicking the group header jumps straight to that conversation or meeting.
/// Done items (manual or auto-suggested) stay visible as Done until the user explicitly clicks
/// `Dismiss all done` or dismisses an individual pill.
struct HomeOpenLoopsStrip: View {
    @ObservedObject var store: AppStore
    /// Opens a session at a specific moment (either the commitment or its resolving moment).
    let onOpenSession: (_ sessionId: String, _ timestampSeconds: Double) -> Void

    /// Pills shown across groups before the rest fold into `+N more`.
    static let collapsedLimit = 6

    @State private var expanded = false

    init(
        store: AppStore,
        expanded: Bool = false,
        onOpenSession: @escaping (_ sessionId: String, _ timestampSeconds: Double) -> Void
    ) {
        _store = ObservedObject(wrappedValue: store)
        _expanded = State(initialValue: expanded)
        self.onOpenSession = onOpenSession
    }

    private var stripItems: [AmbientOpenLoop] {
        store.openLoops.filter(\.isVisibleOnStrip)
    }

    private var groups: [AmbientOpenLoopGroup] {
        store.homeOpenLoopGroups
    }

    /// Slices grouped loops to `collapsedLimit` total pills when collapsed, keeping group headers intact.
    private func visibleGroups(from allGroups: [AmbientOpenLoopGroup]) -> (groups: [AmbientOpenLoopGroup], hiddenCount: Int) {
        guard !expanded else { return (allGroups, 0) }
        var remaining = Self.collapsedLimit
        var out: [AmbientOpenLoopGroup] = []
        var total = 0
        var shown = 0
        for group in allGroups {
            total += group.loops.count
            guard remaining > 0 else { continue }
            let slice = Array(group.loops.prefix(remaining))
            if !slice.isEmpty {
                out.append(AmbientOpenLoopGroup(
                    sessionId: group.sessionId,
                    title: group.title,
                    isAmbient: group.isAmbient,
                    timeLabel: group.timeLabel,
                    latestDate: group.latestDate,
                    loops: slice
                ))
                shown += slice.count
                remaining -= slice.count
            }
        }
        return (out, max(0, total - shown))
    }

    var body: some View {
        let items = stripItems
        if !items.isEmpty {
            let doneCount = items.filter(\.completed).count
            let openCount = items.count - doneCount
            let allGroups = groups
            let sliced = visibleGroups(from: allGroups)
            let hidden = sliced.hiddenCount
            let hasOverflowControl = hidden > 0 || (expanded && items.count > Self.collapsedLimit)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(sliced.groups) { group in
                    VStack(alignment: .leading, spacing: 5) {
                        OpenLoopGroupHeader(group: group) {
                            if let first = group.loops.first {
                                jump(to: first)
                            }
                        }
                        FlowLayout(spacing: 6) {
                            ForEach(group.loops) { loop in
                                OpenLoopPill(
                                    loop: loop,
                                    includeSessionTitle: false,
                                    onToggleComplete: { toggleComplete(loop) },
                                    onDismiss: { dismiss(loop) },
                                    onJump: { jump(to: loop) },
                                    onJumpToResolution: { sid, ts in onOpenSession(sid, ts) }
                                )
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if hasOverflowControl || doneCount > 0 {
                    HStack(spacing: 6) {
                        if hasOverflowControl {
                            OpenLoopOverflowPill(label: hidden > 0 ? "+\(hidden) more" : "Show less") {
                                withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
                            }
                        }
                        if doneCount > 0 {
                            OpenLoopDismissDonePill(label: OpenLoopPillText.dismissAllDoneLabel(count: doneCount)) {
                                dismissAllDone()
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(
                doneCount > 0
                    ? "Open loops, \(openCount) open, \(doneCount) done across \(allGroups.count) conversations"
                    : "Open loops, \(openCount) pending across \(allGroups.count) conversations"
            )
        }
    }

    private func toggleComplete(_ loop: AmbientOpenLoop) {
        withAnimation(.easeOut(duration: 0.16)) { store.toggleOpenLoop(id: loop.id) }
    }

    private func dismiss(_ loop: AmbientOpenLoop) {
        withAnimation(.easeOut(duration: 0.18)) { store.deleteOpenLoop(id: loop.id) }
    }

    private func dismissAllDone() {
        withAnimation(.easeOut(duration: 0.2)) { store.dismissAllDoneOpenLoops() }
    }

    private func jump(to loop: AmbientOpenLoop) {
        onOpenSession(loop.sessionId, loop.timestampSeconds)
    }
}

private struct OpenLoopGroupHeader: View {
    let group: AmbientOpenLoopGroup
    let onOpen: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 5) {
                Image(systemName: group.isAmbient ? "waveform" : "person.2")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(hovering ? Palette.accent : .secondary)
                Text(group.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hovering ? Color.primary : Color.secondary)
                    .lineLimit(1)
                Text("· \(group.timeLabel)")
                    .layoutPriority(1)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if group.loops.count > 1 {
                    Text("(\(group.loops.count))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Open \(group.isAmbient ? "conversation" : "meeting"): \(group.title)")
    }
}

/// How one loop reads inside its pill.
enum OpenLoopPillText {
    static let actionLimit = 44
    static let topicLimit = 22

    static func clipped(_ text: String, to limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let prefix = trimmed.prefix(max(0, limit - 1))
        if trimmed.dropFirst(prefix.count).first?.isWhitespace == true { return String(prefix) + "…" }
        if let boundary = prefix.lastIndex(where: \.isWhitespace) {
            return String(prefix[..<boundary]) + "…"
        }
        return String(prefix) + "…"
    }

    /// `with Bishal · Q3 deck`: who it was with, then the topic when shown standalone.
    /// Pass `includeSessionTitle: false` when pills are already grouped under their conversation header.
    static func contextTag(for loop: AmbientOpenLoop, includeSessionTitle: Bool = true) -> String? {
        var parts: [String] = []
        if let speaker = loop.withSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
            parts.append("with \(speaker)")
        }
        if includeSessionTitle {
            if let topic = loop.topicLabel {
                parts.append(clipped(topic, to: topicLimit))
            }
        } else if let summary = loop.contextSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            parts.append(clipped(summary, to: topicLimit))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Compact suffix tag shown on completed pills (`Auto-done · 11:24a` or `Done`).
    static func doneTag(for loop: AmbientOpenLoop) -> String? {
        guard loop.completed else { return nil }
        if loop.isAutoSuggestedDone {
            if let time = loop.suggestedDoneCompactTimeLabel {
                return "Auto-done · \(time)"
            }
            return "Auto-done"
        }
        return "Done"
    }

    static func dismissAllDoneLabel(count: Int) -> String {
        count > 1 ? "Dismiss done (\(count))" : "Dismiss all done"
    }

    static func tooltip(for loop: AmbientOpenLoop) -> String {
        if loop.isAutoSuggestedDone {
            var line = "Auto-suggested done"
            if let time = loop.suggestedDoneCompactTimeLabel { line += " · \(time)" }
            return line + " — click to review or keep open"
        }
        if loop.completed {
            return "Marked done — click for the conversation or tap check to reopen"
        }
        var line = "Said at \(loop.wallClockLabel)"
        if let hint = loop.displayContextHint { line += " · \(hint)" }
        return line + " — click for the conversation"
    }
}

private struct OpenLoopPill: View {
    let loop: AmbientOpenLoop
    var includeSessionTitle: Bool = true
    let onToggleComplete: () -> Void
    let onDismiss: () -> Void
    let onJump: () -> Void
    let onJumpToResolution: (_ sessionId: String, _ timestampSeconds: Double) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    @State private var showingContext = false

    private var isDone: Bool { loop.completed }

    private var doneGreen: Color {
        Color.green.opacity(scheme == .dark ? 0.78 : 0.72)
    }

    /// An opaque fill, so the hover `×` can fade the tag out underneath it.
    private var fill: Color {
        if isDone {
            return scheme == .dark
                ? Color(white: hovering ? 0.195 : 0.165)
                : Color(white: hovering ? 0.975 : 0.955)
        }
        return scheme == .dark
            ? Color(white: hovering ? 0.215 : 0.185)
            : Color(white: hovering ? 1.0 : 0.985)
    }

    /// The pill's 1 pt edge, as an opaque tone of the paper it sits on.
    private var border: Color {
        if isDone {
            return scheme == .dark ? Color(white: 0.245) : Color(white: 0.87)
        }
        return scheme == .dark ? Color(white: 0.275) : Color(white: 0.885)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onToggleComplete) {
                Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(isDone ? doneGreen : Color.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isDone ? "Reopen loop" : "Mark done")
            .accessibilityLabel(isDone ? "Reopen: \(loop.text)" : "Mark done: \(loop.text)")

            Button { showingContext = true } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(OpenLoopPillText.clipped(loop.text, to: OpenLoopPillText.actionLimit))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.88))
                        .strikethrough(isDone, color: .secondary)
                    if let doneTag = OpenLoopPillText.doneTag(for: loop) {
                        Text(doneTag)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(loop.isAutoSuggestedDone ? doneGreen : Color.secondary.opacity(0.85))
                    } else if let tag = OpenLoopPillText.contextTag(for: loop, includeSessionTitle: includeSessionTitle) {
                        Text(tag)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary.opacity(0.85))
                    }
                }
                .opacity(isDone ? 0.62 : 1)
                .lineLimit(1)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.trailing, 11)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(OpenLoopPillText.tooltip(for: loop))
            .accessibilityLabel(isDone ? "\(loop.text), done" : loop.text)
            .accessibilityHint("Shows the conversation around this")
        }
        .background(Capsule().inset(by: 1).fill(fill))
        .overlay(alignment: .trailing) {
            if hovering {
                HStack(spacing: 0) {
                    LinearGradient(colors: [fill.opacity(0), fill], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 16)
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(fill)
                    .help("Dismiss · said at \(loop.wallClockLabel)")
                    .accessibilityLabel("Dismiss: \(loop.text)")
                }
                .transition(.opacity)
            }
        }
        .clipShape(Capsule().inset(by: 1))
        // The edge is a filled ring behind the pill, not a stroke: a stroked capsule this round
        // renders unevenly (crisp where it runs straight, faint on the caps).
        .background(Capsule().fill(border))
        .onHover { over in
            withAnimation(.easeOut(duration: 0.12)) { hovering = over }
        }
        .popover(isPresented: $showingContext, arrowEdge: .bottom) {
            OpenLoopContextPopover(
                loop: loop,
                onJump: {
                    showingContext = false
                    onJump()
                },
                onDone: {
                    showingContext = false
                    onToggleComplete()
                },
                onDismiss: {
                    showingContext = false
                    onDismiss()
                },
                onJumpToResolution: { sid, ts in
                    showingContext = false
                    onJumpToResolution(sid, ts)
                }
            )
        }
    }
}

private struct OpenLoopOverflowPill: View {
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(hovering ? Palette.accent : Color.secondary)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct OpenLoopDismissDonePill: View {
    let label: String
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 8.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 10.5, design: .monospaced))
            }
            .foregroundStyle(hovering ? Color.primary : Color.secondary)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
                Capsule()
                    .fill(
                        hovering
                            ? (scheme == .dark ? Color(white: 0.22) : Color(white: 0.92))
                            : (scheme == .dark ? Color(white: 0.175) : Color(white: 0.955))
                    )
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        scheme == .dark ? Color(white: 0.27) : Color(white: 0.87),
                        lineWidth: 0.75
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Clear all completed loops from the strip")
        .accessibilityLabel(label)
    }
}

/// The conversation around one open loop: where and when it was said, the turns before and
/// after with the commitment itself marked, any auto-detected resolution, and what to do about it.
struct OpenLoopContextPopover: View {
    let loop: AmbientOpenLoop
    /// Preview/test override: skips the lazy transcript read for loops saved without context.
    var linesOverride: [AmbientOpenLoop.ContextLine]? = nil
    let onJump: () -> Void
    let onDone: () -> Void
    let onDismiss: () -> Void
    var onJumpToResolution: ((_ sessionId: String, _ timestampSeconds: Double) -> Void)? = nil

    @Environment(\.colorScheme) private var scheme
    /// Context read from the transcript for a loop that was saved without any.
    @State private var loadedLines: [AmbientOpenLoop.ContextLine]? = nil
    @State private var loadFinished = false

    private var lines: [AmbientOpenLoop.ContextLine]? {
        if let stored = linesOverride ?? loop.contextLines, !stored.isEmpty { return stored }
        return loadedLines
    }

    private var doneGreen: Color {
        Color.green.opacity(scheme == .dark ? 0.82 : 0.74)
    }

    /// `Sync with Bishal · 11:42 AM · with Bishal`
    private var headline: String {
        var parts = [loop.meaningfulSessionTitle ?? "Ambient moment", loop.spokenTimeLabel]
        if let speaker = loop.withSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty,
           loop.meaningfulSessionTitle?.localizedCaseInsensitiveContains(speaker) != true
        {
            parts.append("with \(speaker)")
        }
        return parts.joined(separator: " · ")
    }

    private var resolutionHeadline: String {
        if let time = loop.suggestedDoneTimeLabel {
            return "Looks done · \(time)"
        }
        return "Looks done"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(headline)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(loop.text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            if let lines, !lines.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        contextRow(line)
                    }
                }
            } else {
                Text(loadFinished
                    ? "This moment’s transcript isn’t on this Mac any more."
                    : "Finding the conversation…")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            if loop.isAutoSuggestedDone {
                Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(doneGreen)
                        Text(resolutionHeadline)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let resSessionId = loop.suggestedDoneSessionId,
                           let onJumpToResolution
                        {
                            Button {
                                onJumpToResolution(resSessionId, loop.suggestedDoneTimestampSeconds ?? 0)
                            } label: {
                                Label("Jump", systemImage: "play.fill")
                            }
                            .buttonStyle(TimelineActionStyle(emphasized: true))
                            .help("Jump to the conversation that resolved this loop")
                        }
                    }

                    if let quote = loop.suggestedDoneQuote, !quote.isEmpty {
                        Text("“\(quote)”")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.primary.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                            .padding(.leading, 8)
                            .padding(.trailing, 6)
                            .background(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.green.opacity(scheme == .dark ? 0.13 : 0.09))
                                    .overlay(alignment: .leading) {
                                        Rectangle().fill(doneGreen).frame(width: 2)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                    }
                }
            }

            Rectangle().fill(Surface.faintHairline(scheme)).frame(height: 0.5)

            HStack(spacing: 14) {
                Button(action: onJump) {
                    Label("Jump to moment", systemImage: "play.fill")
                }
                .buttonStyle(TimelineActionStyle(emphasized: !loop.isAutoSuggestedDone))
                .help("Open this conversation and play from \(loop.spokenTimeLabel)")
                Spacer(minLength: 4)
                if loop.isAutoSuggestedDone {
                    Button("Keep open", action: onDone)
                        .buttonStyle(TimelineActionStyle())
                        .help("Reopen this loop and ignore future suggestions from that conversation")
                } else if loop.completed {
                    Button("Reopen", action: onDone)
                        .buttonStyle(TimelineActionStyle())
                } else {
                    Button("Done", action: onDone)
                        .buttonStyle(TimelineActionStyle())
                }
                Button("Dismiss", action: onDismiss)
                    .buttonStyle(TimelineActionStyle(destructive: true))
                    .help("Remove this loop. It won’t come back.")
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        .background(VibePalette.popoverSurface(scheme))
        .task {
            guard (linesOverride ?? loop.contextLines ?? []).isEmpty else { return }
            let snapshot = loop
            loadedLines = await Task.detached(priority: .userInitiated) {
                let dir = MeetingStore.sessionDirectory(id: snapshot.sessionId)
                guard let doc = MeetingStore.loadTranscript(in: dir) else { return nil }
                let found = AmbientOpenLoopStore.contextLines(for: snapshot, in: doc)
                return found.isEmpty ? nil : found
            }.value
            loadFinished = true
        }
    }

    /// One turn: the speaker in a fixed column, the words beside it. The commitment's own turn
    /// carries a caret-orange rule and full-strength ink.
    private func contextRow(_ line: AmbientOpenLoop.ContextLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(line.speaker)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(line.isMatch ? Color.primary.opacity(0.85) : Color.secondary)
                .lineLimit(1)
                .frame(width: 58, alignment: .leading)
            Text(line.text)
                .font(.system(size: 11.5))
                .foregroundStyle(line.isMatch ? Color.primary : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, line.isMatch ? 4 : 0)
        .padding(.leading, 8)
        .padding(.trailing, line.isMatch ? 6 : 0)
        .background(alignment: .leading) {
            if line.isMatch {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Palette.accent.opacity(scheme == .dark ? 0.13 : 0.09))
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Palette.accent.opacity(0.85)).frame(width: 2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(line.speaker): \(line.text)\(line.isMatch ? ", the commitment" : "")")
    }
}
