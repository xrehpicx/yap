import CoreAudio
import Foundation

// MARK: - Live voice level

/// One microphone's room level, voice level and pauses, from raw samples in 20 ms steps. Key clicks
/// count as neither talking nor silence-breaking.
///
/// A plain value of fixed size: `process` never allocates, locks or blocks.
struct VoiceLevelAnalyzer {
    static let frameSeconds = 0.02

    var voice: PersonalVoiceFloorTracker
    private(set) var room = RoomLevelTracker()
    private var clicks = KeystrokeTransientGate()

    private var quietSeconds: Double = 0
    /// How long nobody has been talking, up to now. Zero as soon as something starts that might be
    /// a word.
    var silenceSeconds: Double { clicks.isUndecided ? 0 : quietSeconds }
    private(set) var speechSeconds: Double = 0
    /// Smoothed power of the speech heard on this microphone.
    private(set) var speechPower: Float = 0
    /// Share of recent speech frames with samples at full scale.
    private(set) var clippedShare: Float = 0
    /// High-frequency content of recent speech: difference energy over energy at 16 kHz.
    private(set) var brightness: Float = 0
    /// The newest finished frame.
    private(set) var frameRMS: Float = 0

    private var sum: Float = 0
    private var counted = 0
    private var total = 0
    private var hasSound = false
    private var framePeak: Float = 0
    private var frameDiff: Float = 0
    private var frameEnergy: Float = 0
    private var previous: Float = 0

    init(voice: PersonalVoiceFloorTracker = PersonalVoiceFloorTracker()) {
        self.voice = voice
    }

    /// Forgets the microphone but keeps the person.
    mutating func microphoneChanged() {
        self = VoiceLevelAnalyzer(voice: voice)
    }

    mutating func process(_ samples: UnsafePointer<Float>, count: Int, sampleRate: Double) {
        guard count > 0, SafeSampleIndex.isUsable(sampleRate: sampleRate) else { return }
        let frame = max(1, Int(sampleRate * Self.frameSeconds))
        var offset = 0
        // In steps no longer than a frame, so a large buffer is measured as finely as a small one.
        while offset < count {
            let n = min(frame, count - offset)
            for i in offset..<(offset + n) {
                let x = samples[i].isFinite ? samples[i] : 0
                framePeak = max(framePeak, abs(x))
                frameDiff += (x - previous) * (x - previous)
                frameEnergy += x * x
                previous = x
            }
            var gate = clicks
            var addSum: Float = 0
            var addCounted = 0
            var addTotal = 0
            var sound = false
            gate.push(samples + offset, count: n, sampleRate: sampleRate) { r in
                addTotal += r.count
                if r.kind != .click {
                    addSum += r.sumSquares
                    addCounted += r.count
                }
                if r.kind == .sound { sound = true }
            }
            clicks = gate
            sum += addSum
            counted += addCounted
            total += addTotal
            hasSound = hasSound || sound
            if total >= frame { closeFrame(sampleRate: sampleRate) }
            offset += n
        }
    }

    private mutating func closeFrame(sampleRate: Double) {
        let seconds = Double(total) / sampleRate
        let rms = counted > 0 ? (sum / Float(counted)).squareRoot() : 0
        frameRMS = rms
        let floor = powf(10, (voice.floorDB - 6) / 20)
        let roomRMS = room.rms.isFinite ? room.rms : rms
        // Anything near a voice ends the silence, sure or not; only clear speech is learned from.
        quietSeconds = rms < max(floor, roomRMS * 1.6) ? quietSeconds + seconds : 0
        if hasSound, rms >= max(floor, roomRMS * 3.2) {
            speechSeconds += seconds
            voice.observe(speechRMS: rms, seconds: Float(seconds))
            let a: Float = speechSeconds < 1 ? 0.1 : 0.01
            speechPower += a * (rms * rms - speechPower)
            clippedShare += 0.01 * ((framePeak >= 0.985 ? 1 : 0) - clippedShare)
            if frameEnergy > 0 { brightness += a * (frameDiff / frameEnergy - brightness) }
        }
        room.observe(rms: rms, seconds: Float(seconds))
        sum = 0
        counted = 0
        total = 0
        hasSound = false
        framePeak = 0
        frameDiff = 0
        frameEnergy = 0
    }

    /// `0...1` for a meter, at `rms`.
    func meterLevel(rms: Float) -> Float { voice.meterLevel(rms: rms, noiseRMS: room.rms) }
}

// MARK: - What a microphone is worth

struct MicDevice: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable { case builtIn, wired, bluetooth, other }

    var id: UInt32
    var label: String
    var kind: Kind
    var sampleRate: Double = 0
    /// Another app is already using it.
    var isInUse = false

    /// Bluetooth headsets drop to a telephone-like band while their microphone is open.
    var isNarrowband: Bool { kind == .bluetooth && sampleRate > 0 && sampleRate <= 24_000 }

    /// A guess before this microphone has been heard. Deliberately modest: a mic that is working
    /// has to be clearly worse than this before Yap moves.
    var expectedScore: Float {
        switch kind {
        case .wired: return 78
        case .builtIn: return 72
        case .bluetooth: return isNarrowband ? 50 : 70
        case .other: return 0
        }
    }
}

/// How well a microphone hears this person, measured from their speech.
struct MicQuality: Equatable, Sendable {
    /// Speech needed before a measurement counts.
    static let minSpeechSeconds = 4.0

    var snrDB: Float
    var clippedShare: Float = 0
    var brightness: Float = 0.2
    var isNarrowband = false

    init(snrDB: Float, clippedShare: Float = 0, brightness: Float = 0.2, isNarrowband: Bool = false) {
        self.snrDB = snrDB
        self.clippedShare = clippedShare
        self.brightness = brightness
        self.isNarrowband = isNarrowband
    }

    init?(_ heard: VoiceLevelAnalyzer, isNarrowband: Bool) {
        guard heard.speechSeconds >= Self.minSpeechSeconds, heard.room.rms.isFinite, heard.speechPower > 0
        else { return nil }
        self.init(
            snrDB: 10 * log10f(heard.speechPower) - 20 * log10f(max(heard.room.rms, 1e-5)),
            clippedShare: heard.clippedShare, brightness: heard.brightness, isNarrowband: isNarrowband)
    }

    /// `0...100`; 60 and up is a microphone worth staying on.
    var score: Float {
        guard snrDB.isFinite, clippedShare.isFinite, brightness.isFinite else { return 0 }
        var s = 30 + 70 * min(1, max(0, (snrDB - 6) / 24))
        s -= 45 * min(1, max(0, clippedShare) / 0.05)
        // Something is over the microphone, or it faces away.
        s -= 30 * min(1, max(0, (0.03 - brightness) / 0.02))
        if isNarrowband { s -= 45 }
        return min(100, max(0, s))
    }
}

/// A quiet mark on the timeline: from here on, this microphone.
struct MicSwitchMark: Codable, Equatable, Identifiable, Sendable {
    var atSessionSeconds: Double
    var microphone: String

    var id: String { "mic-\(SafeSampleIndex.clamp((atSessionSeconds * 1000).rounded(), limit: .max))" }
}

// MARK: - The decision

/// Decides when Yap should listen through a different microphone, and waits for a pause to do it.
///
/// Pure: no audio, no clocks, no hardware. It moves only when the microphone in use is measurably
/// poor, another is clearly better, and that has stayed true for a while. It then waits for nobody
/// to be talking. A microphone the user picked is never overridden.
struct AutoMicSwitchEngine {
    struct Config: Sendable {
        /// A microphone at or above this is left alone, however good the others look.
        var healthyScore: Float = 60
        /// How much better another microphone must be.
        var minAdvantage: Float = 15
        /// How long it must stay that way.
        var sustainSeconds: Double = 8
        /// Shortest stay on a microphone after moving to it.
        var minStaySeconds: Double = 60
        /// Length of the pause a move waits for.
        var silenceGapSeconds: Double = 0.35
        var maxSwitchesPerSession = 4
    }

    let config: Config
    private(set) var devices: [MicDevice] = []
    private(set) var activeID: UInt32?
    /// Waiting for a pause.
    private(set) var pending: MicDevice?
    private(set) var isManuallyChosen = false
    private(set) var switchCount = 0
    private var measured: [UInt32: Float] = [:]
    private var failed: Set<UInt32> = []
    private var better: (id: UInt32, since: Double)?
    private var arrivedAt: Double?

    init(config: Config = Config()) {
        self.config = config
    }

    mutating func updateDevices(_ list: [MicDevice], activeID: UInt32?) {
        devices = list
        if activeID != self.activeID {
            self.activeID = activeID
            better = nil
            pending = nil
        }
        // The chosen microphone was unplugged: the choice went with it.
        if isManuallyChosen, let activeID, !list.contains(where: { $0.id == activeID }) {
            isManuallyChosen = false
        }
        if let p = pending, !list.contains(where: { $0.id == p.id }) { pending = nil }
    }

    /// The user picked a microphone themselves. Yap stays on it for the rest of the session.
    mutating func noteManualSelection(_ id: UInt32) {
        activeID = id
        isManuallyChosen = true
        pending = nil
        better = nil
    }

    /// The user gave the choice back.
    mutating func forgetManualSelection() {
        isManuallyChosen = false
    }

    /// Takes in how the current microphone sounds. Nil until enough speech has been heard on it.
    mutating func evaluate(quality: MicQuality?, now: Double) {
        guard let activeID else { return }
        if let quality { measured[activeID] = quality.score }
        guard !isManuallyChosen, switchCount < config.maxSwitchesPerSession,
              arrivedAt.map({ now - $0 >= config.minStaySeconds }) ?? true,
              quality != nil, let current = measured[activeID], current < config.healthyScore,
              let best = bestAlternative(), score(best) >= current + config.minAdvantage
        else {
            better = nil
            pending = nil
            return
        }
        if let b = better, b.id == best.id {
            if now - b.since >= config.sustainSeconds { pending = best }
        } else {
            better = (best.id, now)
            pending = nil
        }
    }

    /// The microphone to move to right now, or nil. Only ever answers during a pause.
    mutating func takeSwitch(silenceSeconds: Double) -> MicDevice? {
        guard let target = pending, silenceSeconds >= config.silenceGapSeconds else { return nil }
        pending = nil
        better = nil
        return target
    }

    mutating func noteSwitched(to id: UInt32, now: Double) {
        activeID = id
        arrivedAt = now
        switchCount += 1
        pending = nil
        better = nil
    }

    /// The microphone would not open. It is not tried again this session.
    mutating func noteSwitchFailed(_ id: UInt32) {
        failed.insert(id)
        pending = nil
        better = nil
    }

    private func score(_ device: MicDevice) -> Float { measured[device.id] ?? device.expectedScore }

    private func bestAlternative() -> MicDevice? {
        devices.filter { d in
            guard d.id != activeID, !failed.contains(d.id) else { return false }
            switch d.kind {
            case .builtIn, .wired: return true
            // Opening a headset's microphone turns what the user is listening to into a phone call,
            // so only one that is already open, or that Yap was on before, is considered.
            case .bluetooth: return d.isInUse || measured[d.id] != nil
            // Loopback drivers, meeting apps' virtual mics, a nearby iPhone.
            case .other: return false
            }
        }.max { score($0) < score($1) }
    }
}

// MARK: - Hooked up to a recording

/// Runs the engine for one meeting recording. Audio arrives from the recorder's writer queue, never
/// from an audio callback; everything here happens on its own queue.
///
/// How well a microphone hears is measured in audio. Whether one is working at all is measured by
/// the clock on the wall, from a timer: a microphone that delivers nothing brings no audio to
/// count, and it is exactly the one that has to be given up.
final class MeetingAutoMic: @unchecked Sendable {
    private let queue = DispatchQueue(label: "yap.meeting.auto-mic", qos: .utility)
    private var engine = AutoMicSwitchEngine()
    private var heard = VoiceLevelAnalyzer()
    private let readDevices: () -> (devices: [MicDevice], defaultID: UInt32?)
    /// Points the recording at a microphone; nil follows the Mac's input setting.
    private let selectMic: (UInt32?) -> Void
    private let onSwitched: (MicDevice) -> Void
    private let uptime: () -> TimeInterval
    private var timer: DispatchSourceTimer?

    /// Seconds of audio heard. Stands still while the meeting is paused.
    private var clock: Double = 0
    private var nextEvaluation: Double = 0
    /// `uptime` from here on.
    private var nextDeviceCheck: TimeInterval = 0
    private var lastAudioAt: TimeInterval
    private var pausedAt: TimeInterval?

    private struct Request {
        var device: MicDevice
        /// Yap's own choice before this one, nil when it followed the Mac's.
        var previous: MicDevice?
        var at: TimeInterval
        /// The recording says it is open. It has moved only once sound has come from it.
        var isOpen = false
        var heardSamples = 0
    }

    private var knownIDs: Set<UInt32> = []
    private var defaultID: UInt32?
    private var pinned: MicDevice?
    private var requested: Request?
    /// A move failed: go back to the microphone before it at the next pause, not in the middle of a
    /// word.
    private var releaseInPause = false

    static let deviceCheckSeconds = 3.0
    /// A microphone that has worked gets longer: the recording first tries to reopen it itself.
    private static let stallSeconds = 8.0
    /// Sound from a new microphone before it counts as working. The first few batches after it opens
    /// can still be what was left over from the old one.
    private static let confirmSamples = 3_200

    private let bindTimeoutSeconds: Double

    /// `pollSeconds: nil` leaves the clock to the caller (`poll`).
    init(
        readDevices: @escaping () -> (devices: [MicDevice], defaultID: UInt32?) = MeetingAutoMic.systemDevices,
        pollSeconds: Double? = 1,
        bindTimeoutSeconds: Double = 5,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        selectMic: @escaping (UInt32?) -> Void,
        onSwitched: @escaping (MicDevice) -> Void
    ) {
        self.readDevices = readDevices
        self.uptime = uptime
        self.bindTimeoutSeconds = bindTimeoutSeconds
        self.selectMic = selectMic
        self.onSwitched = onSwitched
        lastAudioAt = uptime()
        if let pollSeconds {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + pollSeconds, repeating: pollSeconds,
                leeway: .milliseconds(Int(min(250, pollSeconds * 250))))
            timer.setEventHandler { [weak self] in self?.checkTime() }
            self.timer = timer
            timer.resume()
        }
    }

    deinit { timer?.cancel() }

    /// Microphone audio, 16 kHz mono, in order. With `mayMove` off nothing new is decided, but the
    /// microphone in use is still known to be alive.
    func ingest(_ samples16k: [Float], mayMove: Bool = true) {
        guard !samples16k.isEmpty else { return }
        queue.async { [self] in
            lastAudioAt = uptime()
            confirmMove(with: samples16k)
            samples16k.withUnsafeBufferPointer {
                heard.process($0.baseAddress!, count: $0.count, sampleRate: 16_000)
            }
            clock += Double(samples16k.count) / 16_000
            checkTime()
            if requested == nil, releaseInPause, heard.silenceSeconds >= engine.config.silenceGapSeconds { release() }
            if mayMove { step() }
        }
    }

    /// Takes `capture`'s reports of what it could and could not open.
    func follow(_ capture: MeetingMicCapture) {
        capture.onDeviceOpened = { [weak self] id in self?.microphoneOpened(id) }
        // Already logged. The capture's own watchdog keeps trying; this makes sure it is not for
        // ever the microphone that does not work.
        capture.onRecoveryFailed = { [weak self] _ in self?.captureFailed() }
    }

    /// The user picked a microphone on the deck, and it stays for this recording; or, with nil,
    /// gave the choice back. In the middle of a word if need be: somebody asked for it.
    func userPicked(_ id: UInt32?) {
        queue.async { [self] in
            let now = readDevices()
            defaultID = now.defaultID
            knownIDs = Set(now.devices.map(\.id))
            pinned = id.flatMap { id in now.devices.first { $0.id == id } }
            requested = nil
            releaseInPause = false
            engine.updateDevices(now.devices, activeID: pinned?.id ?? now.defaultID)
            if let pinned {
                engine.noteManualSelection(pinned.id)
            } else {
                engine.forgetManualSelection()
            }
            lastAudioAt = uptime()
            selectMic(pinned?.id)
        }
    }

    /// The recording has opened a microphone, whoever asked for it.
    func microphoneOpened(_ id: UInt32) {
        queue.async { [self] in
            heard.microphoneChanged()
            guard let request = requested else { return }
            if request.device.id == id {
                requested?.isOpen = true
                requested?.heardSamples = 0
            } else {
                giveUp(on: request.device)
            }
        }
    }

    /// The recording tried and tried and could not open a microphone. Yap's own choice is dropped,
    /// so that the next try is for the Mac's.
    func captureFailed() {
        queue.async { [self] in
            guard let device = requested?.device ?? pinned else { return }
            abandon(device)
        }
    }

    /// No audio arrives while the meeting is paused, and that says nothing about the microphone.
    func setPaused(_ paused: Bool) {
        queue.async { [self] in
            let now = uptime()
            if paused {
                pausedAt = pausedAt ?? now
            } else if let since = pausedAt {
                pausedAt = nil
                lastAudioAt = now
                requested?.at += max(0, now - since)
            }
        }
    }

    /// What the timer does, for callers that keep their own time.
    func poll() { queue.async { [self] in checkTime() } }

    func waitUntilIdleForTesting() { queue.sync {} }

    /// Everything that must happen whether or not any audio arrives.
    private func checkTime() {
        let now = uptime()
        guard pausedAt == nil else { return }
        if now >= nextDeviceCheck {
            nextDeviceCheck = now + Self.deviceCheckSeconds
            checkDevices()
        }
        let silentFor = now - lastAudioAt
        if let request = requested {
            guard now - request.at >= bindTimeoutSeconds else { return }
            if silentFor >= 1 {
                abandon(request.device)
            } else {
                // Still hearing something, so somebody may be in the middle of a word.
                giveUp(on: request.device)
            }
        } else if let pinned, silentFor >= Self.stallSeconds {
            abandon(pinned)
        } else if releaseInPause, silentFor >= 1 {
            release()
        }
    }

    /// Decides from what has been heard.
    private func step() {
        guard requested == nil else { return }
        if clock >= nextEvaluation {
            nextEvaluation = clock + 0.5
            let active = engine.devices.first { $0.id == engine.activeID }
            engine.evaluate(quality: MicQuality(heard, isNarrowband: active?.isNarrowband ?? false), now: clock)
        }
        if !releaseInPause, let target = engine.takeSwitch(silenceSeconds: heard.silenceSeconds) {
            requested = Request(device: target, previous: pinned, at: uptime())
            pinned = target
            selectMic(target.id)
        }
    }

    private func confirmMove(with samples: [Float]) {
        guard var request = requested, request.isOpen else { return }
        // Exact zeros are what a dead or muted input delivers. A live one always has some noise.
        request.heardSamples += samples.reduce(0) { $1 != 0 && $1.isFinite ? $0 + 1 : $0 }
        requested = request
        guard request.heardSamples >= Self.confirmSamples else { return }
        requested = nil
        engine.noteSwitched(to: request.device.id, now: clock)
        Log.info("meeting: moved to a better microphone (\(request.device.kind.rawValue))")
        onSwitched(request.device)
    }

    private func giveUp(on device: MicDevice) {
        engine.noteSwitchFailed(device.id)
        pinned = requested?.previous
        requested = nil
        releaseInPause = true
        nextDeviceCheck = 0
    }

    /// Gives a microphone up that is delivering nothing: there is no word to cut off, so at once.
    private func abandon(_ device: MicDevice) {
        giveUp(on: device)
        Log.info("meeting: a microphone delivered no sound (\(device.kind.rawValue)); going back")
        release()
    }

    private func release() {
        releaseInPause = false
        lastAudioAt = uptime()
        selectMic(pinned?.id)
    }

    private func checkDevices() {
        let now = readDevices()
        let ids = Set(now.devices.map(\.id))
        let previous = defaultID
        defaultID = now.defaultID
        if let pin = pinned, !ids.contains(pin.id) {
            pinned = requested?.previous.flatMap { ids.contains($0.id) ? $0 : nil }
            requested = nil
            release()
        }
        // The Mac's input changed between two microphones that were both already there: a person did
        // that. A change to one that has just been plugged in, or away from one that has gone, is
        // macOS's own doing.
        if let previous, let current = now.defaultID, previous != current,
           knownIDs.contains(current), ids.contains(previous)
        {
            pinned = nil
            requested = nil
            release()
            engine.updateDevices(now.devices, activeID: current)
            engine.noteManualSelection(current)
        } else {
            engine.updateDevices(now.devices, activeID: pinned?.id ?? now.defaultID)
        }
        knownIDs = ids
    }

    static func systemDevices() -> (devices: [MicDevice], defaultID: UInt32?) {
        let snapshot = AmbientAudioRouter.readHardwareSnapshot()
        let devices = snapshot.allInputs.compactMap { d -> MicDevice? in
            let kind: MicDevice.Kind
            if d.isBluetooth {
                kind = .bluetooth
            } else if d.isBuiltIn {
                // Under a closed lid it hears the desk.
                if snapshot.isClamshellClosed { return nil }
                kind = .builtIn
            } else if d.transportType == kAudioDeviceTransportTypeUSB
                || d.transportType == kAudioDeviceTransportTypeThunderbolt
                || d.transportType == kAudioDeviceTransportTypePCI
                || d.transportType == kAudioDeviceTransportTypeFireWire
            {
                kind = .wired
            } else {
                kind = .other
            }
            return MicDevice(
                id: d.deviceID, label: d.name, kind: kind,
                sampleRate: d.nominalSampleRate, isInUse: d.isRunningSomewhere)
        }
        return (devices, snapshot.defaultInput?.deviceID)
    }
}
