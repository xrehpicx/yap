import Foundation

// Dual-mic room capture: the Mac on the desk and the iPhone at the far end of the table record
// the same meeting. Two things are decided here: when something the iPhone heard happened by
// the Mac's clock, and which of the two recordings each stretch of speech is transcribed from.
//
// Clocks are in milliseconds and have to be monotonic ones: a clock that is set in the middle
// of a meeting looks like drift.

// MARK: - Session

public struct YapDualMicRoomSession: Codable, Equatable, Sendable {
    public var roomSessionID: String
    public var primaryMacDeviceID: String
    public var farFieldPhoneDeviceID: String
    /// The iPhone's clock minus the Mac's.
    public var clockOffsetMs: Double
    /// Round trip of the exchange the offset comes from. The offset is right to within half.
    public var rttMs: Double
    public var sampleRate: Double

    public init(
        roomSessionID: String,
        primaryMacDeviceID: String,
        farFieldPhoneDeviceID: String,
        clockOffsetMs: Double,
        rttMs: Double,
        sampleRate: Double
    ) {
        self.roomSessionID = roomSessionID
        self.primaryMacDeviceID = primaryMacDeviceID
        self.farFieldPhoneDeviceID = farFieldPhoneDeviceID
        self.clockOffsetMs = clockOffsetMs
        self.rttMs = rttMs
        self.sampleRate = sampleRate
    }

    public var isWellFormed: Bool {
        YapSeamlessWire.isValidIdentifier(roomSessionID)
            && YapSeamlessWire.isValidIdentifier(primaryMacDeviceID)
            && YapSeamlessWire.isValidIdentifier(farFieldPhoneDeviceID)
            && primaryMacDeviceID != farFieldPhoneDeviceID
            && clockOffsetMs.isFinite
            && rttMs.isFinite && rttMs >= 0
            && (8_000...192_000).contains(sampleRate)
    }
}

// MARK: - Clock

/// One exchange of clocks: the Mac asks, the iPhone answers.
public struct YapDualMicClockProbe: Codable, Equatable, Sendable {
    public var macSentMs: Double
    public var phoneReceivedMs: Double
    public var phoneSentMs: Double
    public var macReceivedMs: Double

    public init(macSentMs: Double, phoneReceivedMs: Double, phoneSentMs: Double, macReceivedMs: Double) {
        self.macSentMs = macSentMs
        self.phoneReceivedMs = phoneReceivedMs
        self.phoneSentMs = phoneSentMs
        self.macReceivedMs = macReceivedMs
    }

    public var offsetMs: Double { ((phoneReceivedMs - macSentMs) + (phoneSentMs - macReceivedMs)) / 2 }
    public var rttMs: Double { (macReceivedMs - macSentMs) - (phoneSentMs - phoneReceivedMs) }
    var macMidpointMs: Double { (macSentMs + macReceivedMs) / 2 }
    var isUsable: Bool { offsetMs.isFinite && rttMs.isFinite && rttMs >= 0 && macReceivedMs >= macSentMs }
}

/// How the iPhone's clock runs against the Mac's: how far ahead it is, and how much further
/// ahead it gets.
public struct YapDualMicClock: Equatable, Sendable {
    /// Crystals are off by tens of parts per million. More than this is a measuring error.
    public static let maxDriftPpm = 200.0
    /// Under half a minute, network jitter looks just like drift.
    static let minimumDriftSpanMs = 30_000.0
    /// Only this many probes are looked at, however many come in.
    public static let maxProbes = 128

    /// The Mac time at which the offset is exactly `offsetMs`.
    public let referenceMacMs: Double
    public let offsetMs: Double
    public let driftPpm: Double
    public let rttMs: Double

    /// Nil when a value is not a number, is infinite, or the round trip is negative. Drift that
    /// is only too large is brought down to `maxDriftPpm`.
    public init?(referenceMacMs: Double, offsetMs: Double, driftPpm: Double = 0, rttMs: Double) {
        guard referenceMacMs.isFinite, offsetMs.isFinite, driftPpm.isFinite, rttMs.isFinite, rttMs >= 0 else { return nil }
        self.referenceMacMs = referenceMacMs
        self.offsetMs = offsetMs
        self.driftPpm = min(max(driftPpm, -Self.maxDriftPpm), Self.maxDriftPpm)
        self.rttMs = rttMs
    }

    /// From probes taken over the course of the meeting. A slow exchange says little, so only
    /// those close to the quickest one count. Nil without a usable probe.
    ///
    /// - Parameter probes: oldest first. Only the last `maxProbes` are used.
    public init?(probes: [YapDualMicClockProbe]) {
        let usable = probes.suffix(Self.maxProbes).filter(\.isUsable)
        guard let best = usable.min(by: { $0.rttMs < $1.rttMs }) else { return nil }
        let good = usable.filter { $0.rttMs <= max(best.rttMs * 2, best.rttMs + 2) }
        let times = good.map(\.macMidpointMs)
        guard good.count >= 3, times.max()! - times.min()! >= Self.minimumDriftSpanMs else {
            self.init(referenceMacMs: best.macMidpointMs, offsetMs: best.offsetMs, rttMs: best.rttMs)
            return
        }
        let meanTime = times.reduce(0, +) / Double(good.count)
        let meanOffset = good.map(\.offsetMs).reduce(0, +) / Double(good.count)
        var covariance = 0.0, variance = 0.0
        for probe in good {
            let distance = probe.macMidpointMs - meanTime
            covariance += distance * (probe.offsetMs - meanOffset)
            variance += distance * distance
        }
        self.init(
            referenceMacMs: meanTime, offsetMs: meanOffset,
            driftPpm: covariance / variance * 1_000_000, rttMs: best.rttMs
        )
    }

    private var rate: Double { driftPpm / 1_000_000 }

    public func phoneMs(forMacMs mac: Double) -> Double {
        mac + offsetMs + (mac - referenceMacMs) * rate
    }

    public func macMs(forPhoneMs phone: Double) -> Double {
        referenceMacMs + (phone - offsetMs - referenceMacMs) / (1 + rate)
    }
}

// MARK: - Speech

/// A stretch of speech one device found in its own recording, by its own clock.
public struct YapDualMicUtterance: Codable, Equatable, Sendable {
    public var startMs: Double
    public var endMs: Double
    /// Loudness of the speech, 0...1.
    public var rms: Double
    /// Loudness of the room between utterances. The two microphones are not equally
    /// sensitive, so speech is judged by how far it stands out from this.
    public var noiseFloor: Double
    /// Share of samples at full scale, 0...1.
    public var clippedFraction: Double

    public init(startMs: Double, endMs: Double, rms: Double, noiseFloor: Double, clippedFraction: Double = 0) {
        self.startMs = startMs
        self.endMs = endMs
        self.rms = rms
        self.noiseFloor = noiseFloor
        // A value that is no number stays one, and `isUsable` turns the utterance down.
        self.clippedFraction = clippedFraction.isFinite ? min(max(clippedFraction, 0), 1) : clippedFraction
    }

    var isUsable: Bool {
        startMs.isFinite && endMs.isFinite && endMs > startMs && rms.isFinite && rms >= 0 && noiseFloor.isFinite
            && (0...1).contains(clippedFraction)
    }

    /// How far the speech stands out from the room, in decibels. Distorted speech counts less.
    var clarityDb: Double {
        let floor = max(noiseFloor, 1e-5)
        let decibels = 20 * log10(max(rms, 1e-6) / floor)
        return clippedFraction > 0.01 ? decibels - 6 : decibels
    }

    public static func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot()
    }
}

public enum YapDualMicChannel: String, Codable, CaseIterable, Sendable {
    case primaryNear
    case farFieldPhone
    /// Both are as good: mix them, then transcribe the mix.
    case blended
}

/// One stretch of the meeting and the one source it is transcribed from, by the Mac's clock.
public struct YapDualMicAssignment: Equatable, Sendable {
    public var startMs: Double
    public var endMs: Double
    public var channel: YapDualMicChannel
    /// How much clearer the iPhone heard it, in decibels. Nil when only one device did.
    public var phoneAdvantageDb: Double?
}

/// Lines the iPhone's recording up with the Mac's and picks a source for every utterance.
public struct YapDualMicCaptureCoordinator: Equatable, Sendable {
    /// How much clearer one side has to be before the other is left out.
    public static let dominanceThresholdDb = 3.0
    /// The side in use is kept until the other is ahead by this much more.
    public static let hysteresisDb = 1.5
    /// Above this round trip the two cannot be lined up well enough to mix.
    public static let maxBlendRttMs = 40.0
    /// Two utterances are one when they share this much of the shorter.
    static let sameSpeechShare = 0.5

    public private(set) var session: YapDualMicRoomSession
    public private(set) var clock: YapDualMicClock

    /// Nil when the session makes no sense. Until there are probes, the offset in the session
    /// is taken to hold at `referenceMacMs`, without drift.
    public init?(session: YapDualMicRoomSession, referenceMacMs: Double = 0) {
        guard session.isWellFormed, let clock = YapDualMicClock(
            referenceMacMs: referenceMacMs, offsetMs: session.clockOffsetMs, rttMs: session.rttMs
        ) else { return nil }
        self.session = session
        self.clock = clock
    }

    /// Returns false and changes nothing when no probe is usable. The probes themselves are not
    /// kept: pass the recent ones each time, oldest first, up to `YapDualMicClock.maxProbes`.
    @discardableResult
    public mutating func updateClock(probes: [YapDualMicClockProbe]) -> Bool {
        guard let measured = YapDualMicClock(probes: probes) else { return false }
        clock = measured
        session.clockOffsetMs = measured.offsetMs
        session.rttMs = measured.rttMs
        return true
    }

    /// The sample of the Mac's recording that was taken when sample `phoneIndex` of the
    /// iPhone's was. Negative for sound from before the Mac started.
    public func macSampleIndex(
        forPhoneSample phoneIndex: Int, phoneStartMs: Double, macStartMs: Double
    ) -> Double {
        let phoneTime = phoneStartMs + Double(phoneIndex) / session.sampleRate * 1000
        return (clock.macMs(forPhoneMs: phoneTime) - macStartMs) * session.sampleRate / 1000
    }

    /// Which source to use for one utterance. `mac` and `phone` are what each device heard of
    /// it, nil for a device that heard nothing; nil comes back when neither did.
    public func dominantChannel(
        mac: YapDualMicUtterance?, phone: YapDualMicUtterance?, previous: YapDualMicChannel? = nil
    ) -> YapDualMicChannel? {
        let mac = mac.flatMap { $0.isUsable ? $0 : nil }
        let phone = phone.flatMap { $0.isUsable ? $0 : nil }
        guard let mac else { return phone == nil ? nil : .farFieldPhone }
        guard let phone else { return .primaryNear }

        let advantage = phone.clarityDb - mac.clarityDb
        // Leaving the side in use takes more than staying on it.
        let phoneThreshold = Self.dominanceThresholdDb + hysteresis(previous, holding: .farFieldPhone)
        let macThreshold = Self.dominanceThresholdDb + hysteresis(previous, holding: .primaryNear)
        if advantage >= phoneThreshold { return .farFieldPhone }
        if advantage <= -macThreshold { return .primaryNear }
        if session.rttMs <= Self.maxBlendRttMs { return .blended }
        return advantage > 0 ? .farFieldPhone : .primaryNear
    }

    private func hysteresis(_ previous: YapDualMicChannel?, holding side: YapDualMicChannel) -> Double {
        guard let previous else { return 0 }
        return previous == side ? -Self.hysteresisDb : Self.hysteresisDb
    }

    /// What to transcribe, and from which recording. The stretches never overlap, so nothing
    /// is transcribed twice, and together they cover everything either device heard.
    public func assignments(
        mac: [YapDualMicUtterance], phone: [YapDualMicUtterance], previous: YapDualMicChannel? = nil
    ) -> [YapDualMicAssignment] {
        struct Group {
            var start: Double
            var end: Double
            var mac: [YapDualMicUtterance] = []
            var phone: [YapDualMicUtterance] = []
        }
        let aligned = phone.filter(\.isUsable).map { utterance -> YapDualMicUtterance in
            var copy = utterance
            copy.startMs = clock.macMs(forPhoneMs: utterance.startMs)
            copy.endMs = clock.macMs(forPhoneMs: utterance.endMs)
            return copy
        }
        let heard = (mac.filter(\.isUsable).map { ($0, false) } + aligned.map { ($0, true) })
            .sorted { ($0.0.startMs, $0.0.endMs) < ($1.0.startMs, $1.0.endMs) }

        var groups: [Group] = []
        for (utterance, isPhone) in heard {
            var group = Group(start: utterance.startMs, end: utterance.endMs)
            if let last = groups.last {
                let shared = min(last.end, utterance.endMs) - utterance.startMs
                let shorter = min(last.end - last.start, utterance.endMs - utterance.startMs)
                if shared >= shorter * Self.sameSpeechShare {
                    group = groups.removeLast()
                    group.end = max(group.end, utterance.endMs)
                } else if shared > 0 {
                    // Different speech that touches: the later one starts where the earlier ends.
                    group.start = last.end
                }
            }
            if isPhone { group.phone.append(utterance) } else { group.mac.append(utterance) }
            groups.append(group)
        }

        var channel = previous
        return groups.compactMap { group in
            let macHeard = Self.combined(group.mac), phoneHeard = Self.combined(group.phone)
            guard let chosen = dominantChannel(mac: macHeard, phone: phoneHeard, previous: channel) else { return nil }
            channel = chosen
            var advantage: Double?
            if let macHeard, let phoneHeard { advantage = phoneHeard.clarityDb - macHeard.clarityDb }
            return YapDualMicAssignment(
                startMs: group.start, endMs: group.end, channel: chosen, phoneAdvantageDb: advantage
            )
        }
    }

    /// Several utterances of one device as one, each counting for as long as it lasted.
    private static func combined(_ utterances: [YapDualMicUtterance]) -> YapDualMicUtterance? {
        guard let first = utterances.first else { return nil }
        guard utterances.count > 1 else { return first }
        let total = utterances.reduce(0) { $0 + $1.endMs - $1.startMs }
        func average(_ value: (YapDualMicUtterance) -> Double) -> Double {
            utterances.reduce(0) { $0 + value($1) * ($1.endMs - $1.startMs) } / total
        }
        return YapDualMicUtterance(
            startMs: first.startMs,
            endMs: utterances.map(\.endMs).max() ?? first.endMs,
            rms: average { $0.rms * $0.rms }.squareRoot(),
            noiseFloor: average(\.noiseFloor),
            clippedFraction: average(\.clippedFraction)
        )
    }
}
