import AVFoundation
import Foundation
import Speech
import YapCore

// The audio-thread half of Ambient Listening and meeting recording on a real microphone.
// Nothing here is tied to the main actor: the microphone calls in on the audio thread, the audio
// is worked on on a queue of its own, and the speech recognizer answers on another.

/// The way from the microphone to whoever keeps the audio.
///
/// `write` is called on the realtime thread of the audio hardware (`AVAudioSinkNode`). It
/// must not wait, allocate, or send an Objective-C message, so it is given plain C pointers,
/// copies the samples into a `YapAudioTapQueue` and is done. It does not even wake anybody:
/// a timer on `queue` comes by for them, ten times a second. There, or on the thread of
/// whoever wants to be up to date (`drain`), they are resampled to 16 kHz and handed over.
///
/// The owner has a lock, and holds it for everything here but `write`.
final class YapMicrophoneFeed: @unchecked Sendable {
    /// 16 kHz mono, whatever the microphone delivers.
    struct Audio {
        /// Only there during the call.
        var samples: UnsafeBufferPointer<Float>
        /// The level of what the microphone delivered.
        var rms: Double
        /// When the first sample was said, by the clock of `ProcessInfo.systemUptime`;
        /// `nil` when the microphone gave no time.
        var startUptime: TimeInterval?
        /// The latest the first sample can have been said: all of it was by the time it
        /// arrived.
        var latestStartUptime: TimeInterval
        /// When the microphone handed it over, by the clock of `YapAudioTapQueue.now()`.
        var arrivedAt: TimeInterval
    }

    static let sampleRate = 16_000.0
    /// How often the queue is looked at.
    private static let pace = 0.1
    /// The same while somebody waits for the last word to be over.
    private static let urgentPace = 0.02
    /// What is waiting is handed over in pieces of this length: long enough to tell a level
    /// from, whatever the hardware delivers at a time.
    private static let joinedDuration = 0.1
    /// Longest stretch handed over in one go.
    private static let stretchDuration = 0.5
    /// The converter is given this much at a time. Given a tenth of a second at once, it
    /// keeps up to 74 ms of it for later, and a dictation that ends there loses the end of
    /// its last word. Of a piece this size it keeps half a millisecond.
    private static let pieceFrames = 1_024

    /// Where the owner is asked to `drain`.
    let queue: DispatchQueue
    private let audio = YapAudioTapQueue()
    private let timer: DispatchSourceTimer
    /// The pace the timer is set to; `nil` while it is off.
    private var timerPace: Double?
    /// Of the clock the hardware stamps its audio with. Read on the audio thread.
    private let secondsPerTick: Double

    private var input: AVAudioPCMBuffer?
    private var output: AVAudioPCMBuffer?
    private var converter: AVAudioConverter?
    /// Where the pieces of a stretch are put back together.
    private let resampled = UnsafeMutableBufferPointer<Float>.allocate(
        capacity: Int(sampleRate * stretchDuration) + 64
    )
    private var inputSampleRate: Double = 48_000
    /// Goes up with every change of microphone. Audio of an earlier one that is late has
    /// another format, and is not taken.
    private var source = 0
    /// How far behind the audio's time stamps the microphone is: a moment, or a tenth of a
    /// second and more over Bluetooth.
    private var inputLatency: TimeInterval = 0
    /// Audio the converter has taken in and not given out yet: a fraction of a millisecond.
    private var withheld: TimeInterval = 0
    /// Audio has been dropped since the converter last ran. What it withholds is old.
    private var converterIsStale = false

    init(label: String) {
        resampled.initialize(repeating: 0)
        queue = DispatchQueue(label: label, qos: .userInteractive)
        timer = DispatchSource.makeTimerSource(queue: queue)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        secondsPerTick = Double(timebase.numer) / Double(max(1, timebase.denom)) / 1_000_000_000
    }

    deinit {
        timer.cancel()
        resampled.deallocate()
    }

    /// `drain` is called on `queue` for as long as audio is taken in. Once, before anything
    /// else.
    func start(_ drain: @escaping @Sendable () -> Void) {
        timer.setEventHandler(handler: drain)
        timer.schedule(deadline: .distantFuture)
        timer.activate()
    }

    /// Runs on the audio thread. Never waits, never allocates, and sends no Objective-C
    /// message.
    func write(
        _ data: UnsafePointer<AudioBufferList>,
        frameCount: AVAudioFrameCount,
        at time: UnsafePointer<AudioTimeStamp>,
        source: Int
    ) {
        // The first channel, whether each has a buffer of its own or they share one.
        let buffer = data.pointee.mBuffers
        let stride = Int(buffer.mNumberChannels)
        guard data.pointee.mNumberBuffers > 0, stride > 0, let memory = buffer.mData else { return }
        let available = Int(buffer.mDataByteSize) / (stride * MemoryLayout<Float>.stride)
        let isTimed = time.pointee.mFlags.rawValue & AudioTimeStampFlags.hostTimeValid.rawValue != 0
        audio.write(
            UnsafePointer(memory.assumingMemoryBound(to: Float.self)),
            count: min(Int(frameCount), available),
            stride: stride,
            uptime: isTimed ? Double(time.pointee.mHostTime) * secondsPerTick : nil,
            source: source
        )
    }

    // MARK: Under The Owner's Lock

    /// Gets ready for a microphone. Returns its number, which `write` is given with its
    /// audio, or `nil` when its format is not one to work with. What came in from the
    /// microphone before has to be drained first.
    ///
    /// - Parameter latency: `inputLatency` of the audio session. Asked for before the lock
    ///   is taken: the session may take its time to answer.
    func configure(inputFormat: AVAudioFormat, latency: TimeInterval) -> Int? {
        // The first channel is the one that is used: all there is on an iPhone's
        // microphone, and what `AVAudioConverter` picks out of two.
        guard inputFormat.commonFormat == .pcmFormatFloat32, inputFormat.sampleRate > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1),
              let converter = AVAudioConverter(from: mono, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(Self.pieceFrames)),
              let output = AVAudioPCMBuffer(
                  pcmFormat: target,
                  frameCapacity: AVAudioFrameCount(Double(Self.pieceFrames) * Self.sampleRate / mono.sampleRate) + 64
              ) else { return nil }
        self.converter = converter
        self.input = input
        self.output = output
        inputSampleRate = mono.sampleRate
        inputLatency = latency.isFinite ? max(0, latency) : 0
        withheld = 0
        converterIsStale = false
        source += 1
        return source
    }

    /// Takes audio in.
    ///
    /// - Parameters:
    ///   - duration: how much may be waiting at once; `nil` for as much as fits.
    ///   - closesAt: nothing that arrives at this time or later is taken in.
    ///   - isUrgent: somebody is waiting for what comes in.
    func open(
        waitingAtMost duration: TimeInterval? = nil,
        closesAt: TimeInterval = .infinity,
        isUrgent: Bool = false
    ) {
        audio.open(
            limit: duration.map { Int($0 * inputSampleRate) } ?? YapAudioTapQueue.maximumSampleCount,
            closesAt: closesAt
        )
        setPace(isUrgent ? Self.urgentPace : Self.pace)
    }

    private func setPace(_ pace: Double?) {
        guard pace != timerPace else { return }
        timerPace = pace
        if let pace {
            timer.schedule(deadline: .now() + pace, repeating: pace, leeway: .milliseconds(Int(pace * 100)))
        } else {
            timer.schedule(deadline: .distantFuture)
        }
    }

    /// Takes nothing in from here on: it is then not even copied. What was waiting is
    /// overwritten with zeros before this returns.
    func closeAndDiscard() {
        setPace(nil)
        audio.closeAndDiscard()
        converterIsStale = true
    }

    /// Hands over everything that has come in, in order.
    ///
    /// - Parameter divides: whether two buffers that arrived at these times have to be kept
    ///   apart. Asked after they were taken out of the queue.
    func drain(
        dividing divides: (TimeInterval, TimeInterval) -> Bool = { _, _ in false },
        _ body: (Audio) -> Void
    ) {
        let rate = inputSampleRate
        audio.take(joiningUpTo: Int(rate * Self.joinedDuration), where: { earlier, later in
            guard earlier.source == later.source, !divides(earlier.arrivedAt, later.arrivedAt) else { return false }
            switch (earlier.uptime, later.uptime) {
            case (nil, nil): return true
            // Nothing is missing in between, and every sample keeps its own time.
            case let (from?, to?): return abs(to - from - Double(earlier.count) / rate) < 0.001
            default: return false
            }
        }) { samples, packet in
            guard packet.source == source else { return }
            // Whatever the hardware means by its time stamp, a buffer cannot have been said
            // later than it takes to say it before it arrived. Read any later, what came
            // before a touch would pass for what came after it.
            let startUptime = packet.uptime.map { min($0, packet.arrivedAt - Double(packet.count) / rate) }
            let latestStartUptime = packet.arrivedAt - Double(packet.count) / rate
            let longest = max(1, Int(inputSampleRate * Self.stretchDuration))
            var offset = 0
            while offset < samples.count {
                let count = min(samples.count - offset, longest)
                let stretch = UnsafeBufferPointer(rebasing: samples[offset..<(offset + count)])
                let uptime = startUptime.map { $0 + Double(offset) / inputSampleRate }
                let latest = latestStartUptime + Double(offset) / inputSampleRate
                resample(stretch, uptime: uptime, latestStartUptime: latest, arrivedAt: packet.arrivedAt, body)
                offset += count
            }
        }
        if audio.refusedPacketCount > 0 {
            yapLog(.audio, "tap.overflow", ["buffers": audio.refusedPacketCount])
            audio.resetRefusedPacketCount()
        }
    }

    private func resample(
        _ samples: UnsafeBufferPointer<Float>,
        uptime: TimeInterval?,
        latestStartUptime: TimeInterval,
        arrivedAt: TimeInterval,
        _ body: (Audio) -> Void
    ) {
        guard let converter, let input, let output, let base = samples.baseAddress,
              let taken = input.floatChannelData?[0], let given = output.floatChannelData?[0] else { return }
        if converterIsStale {
            converter.reset()
            withheld = 0
            converterIsStale = false
        }
        var sum: Double = 0
        for value in samples {
            sum += Double(value) * Double(value)
        }
        let startUptime = uptime.map { $0 - inputLatency - withheld }

        var offset = 0
        var count = 0
        while offset < samples.count {
            let frames = min(samples.count - offset, Self.pieceFrames)
            taken.update(from: base + offset, count: frames)
            input.frameLength = AVAudioFrameCount(frames)
            var error: NSError?
            var consumed = false
            converter.convert(to: output, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return input
            }
            let converted = min(Int(output.frameLength), resampled.count - count)
            if converted > 0, let target = resampled.baseAddress {
                (target + count).update(from: given, count: converted)
                count += converted
            }
            offset += frames
        }
        withheld = max(0, withheld + Double(samples.count) / inputSampleRate - Double(count) / Self.sampleRate)
        body(Audio(
            samples: UnsafeBufferPointer(rebasing: resampled[0..<count]),
            rms: (sum / Double(samples.count)).squareRoot(),
            startUptime: startUptime,
            latestStartUptime: latestStartUptime,
            arrivedAt: arrivedAt
        ))
        // Nothing of it stays behind here either.
        Self.wipe(taken, Int(input.frameCapacity))
        Self.wipe(given, Int(output.frameCapacity))
        if let target = resampled.baseAddress {
            Self.wipe(target, count)
        }
    }

    private static func wipe(_ samples: UnsafeMutablePointer<Float>, _ count: Int) {
        let bytes = count * MemoryLayout<Float>.stride
        memset_s(samples, bytes, 0, bytes)
    }
}

/// One utterance cut out of the microphone stream.
struct YapCapturedUtterance: Sendable {
    var utterance: YapUtterance
    /// When it began being said.
    var startedAt: Date
    /// The meeting that was being recorded when it was said; `nil` for Ambient Listening.
    /// Stamped here, as the audio comes in, and never looked up afterwards.
    var meetingId: UUID?
}

/// Receives every microphone buffer while Ambient Listening or a meeting recording is on,
/// resamples it to 16 kHz and runs it through `YapAmbientCaptureCore`: the gate that says
/// whether audio is taken in, the segmenter, and the meeting each utterance is for. Only
/// speech is kept, and only until it has been handed over, so memory stays flat for hours.
final class YapAmbientCaptureBox: @unchecked Sendable {
    /// Utterances waiting to be transcribed. If recognition ever falls this far behind,
    /// the oldest is dropped instead of letting audio pile up.
    private static let pendingLimit = 6

    /// Utterances cut and not yet turned into a turn, per meeting. Whoever saves a
    /// meeting waits here for its last words.
    let drains = YapDrainTracker<UUID?>()

    /// Never taken on the audio thread, which only ever writes to `feed`.
    private let lock = NSLock()
    private let feed = YapMicrophoneFeed(label: "com.yap-dictate.ios.ambient-feed")
    private var core: YapAmbientCaptureCore
    private var continuation: AsyncStream<YapCapturedUtterance>.Continuation?
    /// When the last few utterances were said. Under `lock`, like the core.
    private var trail = YapUtteranceTrail()
    /// When the audio in the core was said. Under `lock` as well.
    private var timeline = YapCaptureTimeline()
    /// Whether the Pause button, Flip to Pause or somebody's Ghost Mode holds the capture. Under
    /// `lock` too.
    private var holds = YapAmbientHolds()
    /// What was heard and is not to be kept because of the last. Under `lock` as well.
    private var quarantine = YapGhostQuarantine()

    /// The box that is capturing. Mark asks it what was just being said.
    private final class Live: @unchecked Sendable {
        private let lock = NSLock()
        private weak var stored: YapAmbientCaptureBox?

        var box: YapAmbientCaptureBox? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return stored
            }
            set {
                lock.lock()
                stored = newValue
                lock.unlock()
            }
        }
    }

    private static let live = Live()

    /// When the last few utterances of the running capture were said, the one being said
    /// right now included. Times only; empty while nothing is captured.
    static func recentUtterances(at now: Date) -> [YapRecentUtterance] {
        live.box?.recentUtterances(at: now) ?? []
    }

    private func recentUtterances(at now: Date) -> [YapRecentUtterance] {
        lock.lock()
        defer { lock.unlock() }
        // What was said up to the press may still be waiting in the feed.
        drain()
        guard core.gate.isOpen else { return [] }
        return trail.recent(at: now, in: core, currentStartedAt: core.currentUtteranceStart.flatMap(date(at:)))
    }

    init(config: YapUtteranceSegmenterConfig = YapUtteranceSegmenterConfig()) {
        self.core = YapAmbientCaptureCore(config: config)
        feed.start { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.drain()
        }
    }

    /// Called before the microphone is connected, so the converter matches the hardware
    /// format. Returns the number its audio is handed in with.
    func configure(inputFormat: AVAudioFormat) -> Int? {
        let latency = AVAudioSession.sharedInstance().inputLatency
        lock.lock()
        defer { lock.unlock() }
        drain()
        return feed.configure(inputFormat: inputFormat, latency: latency)
    }

    /// Starts segmenting. The stream ends when `end()` is called.
    ///
    /// - Parameter reasons: the pauses that already hold: a meeting that was paused
    ///   before the microphone was up, a dictation that has the microphone right now.
    ///   They take effect in the same step that turns the capture on, so not one buffer is
    ///   taken in between the two.
    func begin(pausedFor reasons: Set<YapRecordingPauseReason>) -> AsyncStream<YapCapturedUtterance> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: YapCapturedUtterance.self,
            bufferingPolicy: .bufferingNewest(Self.pendingLimit)
        )
        lock.lock()
        let previous = self.continuation
        self.continuation = continuation
        core.begin(pausedFor: holds.begin(pausedFor: reasons))
        trail.reset()
        timeline.reset()
        updateFeed()
        lock.unlock()
        Self.live.box = self
        previous?.finish()
        return stream
    }

    /// Stops segmenting and hands over whatever was being said.
    func end() {
        lock.lock()
        drain()
        let last = core.end()
        updateFeed()
        let continuation = self.continuation
        self.continuation = nil
        deliver(last, to: continuation)
        lock.unlock()
        continuation?.finish()
    }

    /// The microphone went away (a call, a route change): hand over what was being said
    /// and start clean when audio comes back.
    func flush() {
        lock.lock()
        drain()
        let last = core.flush()
        deliver(last, to: continuation)
        lock.unlock()
    }

    /// Pauses the capture for `reason`, or lifts that pause: the Pause button of a
    /// meeting (`.user`), or a dictation taking the microphone (`.dictation`), whose words
    /// belong to the dictation and not to the conversation. What was being said when the
    /// capture stopped taking audio in is handed over first.
    ///
    /// Does nothing before `begin`: what the capture starts as is given to `begin`.
    func setPaused(_ paused: Bool, reason: YapRecordingPauseReason) {
        setPaused(paused, reason: reason, byFlip: false)
    }

    /// Flip to Pause: the iPhone was turned face down with Ambient Listening on, or back over.
    /// Lifts its own pause and no other: the Pause button's, a dictation's and a call's hold on.
    /// Before `begin` it is remembered, and the capture begins paused.
    func setFlipPaused(_ paused: Bool) {
        setPaused(paused, reason: .user, byFlip: true)
    }

    private func setPaused(_ paused: Bool, reason: YapRecordingPauseReason, byFlip: Bool) {
        lock.lock()
        drain()
        // The core holds the capture for as long as any reason is left, and lifts only the one
        // it is told. Button and flip share `.user`, so that one is lifted when neither holds: a
        // dictation or a call that is over never lifts it.
        let isPaused = reason == .user ? holds.set(paused, byFlip: byFlip) : paused
        let last = core.setPaused(isPaused, reason: reason)
        updateFeed()
        deliver(last, to: continuation)
        lock.unlock()
    }

    /// Somebody nearby is in Ghost Mode: nothing more is taken in, what is being said right now is
    /// thrown away and not handed over, and what was said since `cutoff` is not to be used by
    /// anybody who has it already (`isQuarantined`).
    func dropWindow(from cutoff: Date) {
        lock.lock()
        quarantine.open(from: cutoff, at: Date())
        // What came in up to now goes the way of the rest: to whoever drops it.
        drain()
        _ = core.setPaused(holds.setGhost(true), reason: .user, discarding: true)
        trail.reset()
        updateFeed()
        lock.unlock()
    }

    /// Nobody near is in it any more. The Pause button, a flip, a dictation and a call hold on.
    func endWindow() {
        lock.lock()
        _ = core.setPaused(holds.setGhost(false), reason: .user)
        updateFeed()
        lock.unlock()
    }

    /// Whether what began being said at `date` is not to be kept.
    func isQuarantined(_ date: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return quarantine.contains(date)
    }

    /// `captured` without what is not to be kept, or nil when that is all of it.
    func kept(of captured: YapCapturedUtterance) -> YapCapturedUtterance? {
        lock.lock()
        defer { lock.unlock() }
        guard let utterance = quarantine.kept(of: captured.utterance, startedAt: captured.startedAt) else { return nil }
        var kept = captured
        kept.utterance = utterance
        return kept
    }

    /// Hands `captured` over once more, behind whatever is waiting: what may be kept of it is less now.
    func readAgain(_ captured: YapCapturedUtterance) {
        lock.lock()
        defer { lock.unlock() }
        if let continuation { handOver(captured, to: continuation) }
    }

    /// A meeting recording started (`id`) or stopped (`nil`). What was being said is cut
    /// here and handed over under the meeting it was said in.
    func setMeeting(_ id: UUID?) {
        lock.lock()
        // What came in before this is still the conversation it was said in.
        drain()
        let last = core.setMeeting(id)
        // A meeting is recorded face down too, from its first word. When it ends with the iPhone
        // lying there still, Ambient Listening comes back paused, and hears nothing in between.
        // What was being said has just been cut, so there is nothing more to hand over.
        _ = core.setPaused(holds.setMeeting(isActive: id != nil), reason: .user)
        updateFeed()
        deliver(last, to: continuation)
        lock.unlock()
    }

    /// The loudest the microphone has been since this was last asked, on the same 0...1
    /// scale as a dictation's level. Zero while nothing is being taken in.
    func takeLevel() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return core.takeLevel()
    }

    /// Runs on the audio thread: see `YapMicrophoneFeed.write`.
    func write(
        _ data: UnsafePointer<AudioBufferList>,
        frameCount: AVAudioFrameCount,
        at time: UnsafePointer<AudioTimeStamp>,
        source: Int
    ) {
        feed.write(data, frameCount: frameCount, at: time, source: source)
    }

    /// Whether anything is copied at all. Under the lock.
    private func updateFeed() {
        if core.admitsAudio {
            feed.open()
        } else {
            feed.closeAndDiscard()
        }
    }

    /// Takes in what the microphone has delivered. Under the lock.
    private func drain() {
        // Handed over once everything is in: what comes after an utterance can tell more
        // about when it was said.
        var finished: [YapAmbientCaptureCore.Captured] = []
        feed.drain { audio in
            guard core.admitsAudio, !audio.samples.isEmpty else { return }
            var sum: Double = 0
            for value in audio.samples {
                sum += Double(value) * Double(value)
            }
            let level = min(1.0, max(0.05, (sum / Double(audio.samples.count)).squareRoot() * 6.0))
            timeline.note(
                at: core.nextSampleTime, saidAt: audio.startUptime, noLaterThan: audio.latestStartUptime
            )
            finished += core.append(audio.samples, level: level)
            // What the capture took in for a meeting is that meeting's audio, when its audio
            // is being kept (`YapMeetingAudioRecorder`). Only copied here, never written.
            if let meeting = core.meetingId {
                YapMeetingAudioRecorder.shared.append(audio.samples, meeting: meeting)
            }
        }
        for captured in finished {
            deliver(captured, to: continuation)
        }
    }

    /// Hands one utterance to whoever transcribes them, and counts it as on its way. Under the
    /// lock, which it must not take itself: `drain` already has it.
    private func deliver(
        _ captured: YapAmbientCaptureCore.Captured?,
        to continuation: AsyncStream<YapCapturedUtterance>.Continuation?
    ) {
        guard let captured, let continuation else { return }
        let stamped = stamp(captured)
        trail.note(stamped.utterance, meetingId: stamped.meetingId, startedAt: stamped.startedAt)
        handOver(stamped, to: continuation)
    }

    private func handOver(_ captured: YapCapturedUtterance, to continuation: AsyncStream<YapCapturedUtterance>.Continuation) {
        drains.begin(captured.meetingId)
        switch continuation.yield(captured) {
        case .enqueued:
            break
        case .dropped(let lost):
            // Recognition fell behind and this one fell off the end of the queue.
            drains.end(lost.meetingId)
        case .terminated:
            drains.end(captured.meetingId)
        @unknown default:
            drains.end(captured.meetingId)
        }
    }

    /// Works out when the utterance began from where it lies in the audio. Not from the
    /// moment it is handed over: its audio may have waited, and the quiet after it as well.
    private func stamp(_ captured: YapAmbientCaptureCore.Captured) -> YapCapturedUtterance {
        YapCapturedUtterance(
            utterance: captured.utterance,
            startedAt: date(at: captured.utterance.startOffset)
                ?? Date().addingTimeInterval(-captured.utterance.duration),
            meetingId: captured.meetingId
        )
    }

    /// When this place in the capture's audio was said, on the wall. Under the lock.
    private func date(at position: TimeInterval) -> Date? {
        timeline.uptime(at: position).map { Date().addingTimeInterval($0 - YapAudioTapQueue.now()) }
    }
}

/// Apple's speech recognizer for one finished utterance, strictly on-device. Used when
/// Parakeet is not on this iPhone, or fails.
enum YapUtteranceRecognizer {
    /// Resumes a continuation once, whichever of the recognizer and the timeout gets there first.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String?, Never>?
        private var task: SFSpeechRecognitionTask?

        init(_ continuation: CheckedContinuation<String?, Never>) {
            self.continuation = continuation
        }

        func track(_ task: SFSpeechRecognitionTask) {
            lock.lock()
            self.task = task
            lock.unlock()
        }

        func give(_ text: String?) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            task = nil
            lock.unlock()
            continuation?.resume(returning: text)
        }

        /// The recognizer took too long: stop it and answer with nothing.
        func giveUp() {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
            give(nil)
        }
    }

    /// Whether utterances can be recognized without anything leaving the iPhone.
    static var isAvailable: Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return false }
        guard let recognizer = makeRecognizer() else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    /// Whether a dictation that was only recorded can be read once it is stopped: Apple's
    /// recognizer is allowed and there, on this iPhone or not.
    static var canReadDictation: Bool {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return false }
        return makeRecognizer()?.isAvailable == true
    }

    private static func makeRecognizer() -> SFSpeechRecognizer? {
        SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    }

    /// The newer on-device dictation model (iOS 26 and later), seeded with the user's
    /// vocabulary. `nil` on an older iOS, when its assets are not on this iPhone, or when
    /// it recognized nothing.
    static func transcribeModern(_ utterance: YapUtterance) async -> String? {
        guard !utterance.samples.isEmpty else { return nil }
        if #available(iOS 26.0, *) {
            return await YapModernDictationRecognizer.transcribe(
                samples: utterance.samples,
                sampleRate: utterance.sampleRate,
                contextualStrings: YapSpeechVocabulary.shared.strings
            )
        }
        return nil
    }

    /// Which of two readings of the same audio to use. The newer model's is preferred,
    /// unless it is much shorter than what the classic recognizer heard: then it missed
    /// part of the audio, and the longer one is the safer answer. `nil` when both are empty.
    static func preferred(modern: String?, classic: String) -> (text: String, isModern: Bool)? {
        let modernText = modern?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let classicText = classic.trimmingCharacters(in: .whitespacesAndNewlines)
        if modernText.isEmpty {
            return classicText.isEmpty ? nil : (classicText, false)
        }
        let modernWords = YapLiveActivityFormat.wordCount(modernText)
        let classicWords = YapLiveActivityFormat.wordCount(classicText)
        if Double(modernWords) < Double(classicWords) * 0.6 {
            return (classicText, false)
        }
        return (modernText, true)
    }

    /// Returns `nil` when on-device recognition is not available or nothing was recognized.
    ///
    /// - Parameters:
    ///   - prefersModern: try the newer dictation model first. Dictations do; Ambient
    ///     and meeting turns stay with the recognizer they have always used.
    ///   - requiresOnDevice: skip the audio if this iPhone cannot recognize it itself.
    ///     Always so for Ambient and meetings. A dictation that only records passes
    ///     `false`: it is read here once it is stopped, by the recognizer a live
    ///     dictation would have streamed to, which is on-device wherever iOS has it.
    static func transcribe(
        _ utterance: YapUtterance,
        timeout: TimeInterval = 20,
        prefersModern: Bool = false,
        requiresOnDevice: Bool = true
    ) async -> String? {
        if prefersModern, let text = await transcribeModern(utterance) {
            return text
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer = makeRecognizer(),
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition || !requiresOnDevice,
              !utterance.samples.isEmpty,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: utterance.sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(utterance.samples.count)
              ),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        utterance.samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: source.count)
            }
        }
        buffer.frameLength = AVAudioFrameCount(utterance.samples.count)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        // Recognized on this iPhone wherever it can be. Ambient and meeting audio is
        // skipped where it cannot (`requiresOnDevice`), and never leaves the iPhone.
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.contextualStrings = YapSpeechVocabulary.shared.strings
        request.append(buffer)
        request.endAudio()

        let text = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let answer = Answer(continuation)
            answer.track(recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    answer.give(result.bestTranscription.formattedString)
                } else if error != nil {
                    // "No speech detected" lands here too.
                    answer.give(nil)
                }
            })
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                answer.giveUp()
            }
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The words the user taught Yap (vocabulary and learned corrections), handed to Apple's
/// recognizers as hints. Set by the app model whenever they change; read from wherever a
/// recognizer is started.
final class YapSpeechVocabulary: @unchecked Sendable {
    static let shared = YapSpeechVocabulary()
    /// Apple's recognizers take a modest list; the most recently added come first.
    static let limit = 100

    private let lock = NSLock()
    private var stored: [String] = []

    private init() {}

    var strings: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ strings: [String]) {
        var seen = Set<String>()
        let unique = strings
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        lock.lock()
        stored = Array(unique.prefix(Self.limit))
        lock.unlock()
    }
}

/// `SpeechAnalyzer` with `DictationTranscriber`: the on-device dictation model iOS 26
/// introduced, reading a finished recording in one go.
///
/// Used for the final reading of a Core-tier dictation and as the fallback when Parakeet
/// cannot answer. Live words while the user talks still come from `SFSpeechRecognizer`,
/// which is also what is used on an older iOS or when this model's assets are not installed.
@available(iOS 26.0, *)
enum YapModernDictationRecognizer {
    /// What stands in the way of using it, for the diagnostic log. `nil` when nothing does.
    static func unavailableReason() async -> String? {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            return "locale"
        }
        let transcriber = DictationTranscriber(locale: locale, preset: .longDictation)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return nil
        case .supported: return "assets_not_installed"
        case .downloading: return "assets_downloading"
        case .unsupported: return "unsupported"
        @unknown default: return "unknown"
        }
    }

    static func transcribe(samples: [Float], sampleRate: Double, contextualStrings: [String]) async -> String? {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            return nil
        }
        let transcriber = DictationTranscriber(locale: locale, preset: .longDictation)
        // Nothing is downloaded on the way to an answer: without the assets, the classic
        // recognizer takes it.
        guard await AssetInventory.status(forModules: [transcriber]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let buffer = makeBuffer(samples: samples, sampleRate: sampleRate, format: format) else {
            return nil
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(context)
        }

        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
        feed.yield(AnalyzerInput(buffer: buffer))
        feed.finish()

        async let heard = collect(transcriber)
        do {
            if let end = try await analyzer.analyzeSequence(input) {
                try await analyzer.finalizeAndFinish(through: end)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            _ = await heard
            return nil
        }
        let text = await heard.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Every finalized piece of the transcript, in order.
    private static func collect(_ transcriber: DictationTranscriber) async -> String {
        var text = ""
        do {
            for try await result in transcriber.results where result.isFinal {
                text += String(result.text.characters)
            }
        } catch {
            // What was finalized before the failure still counts.
        }
        return text
    }

    /// The samples in the format the analyzer asked for.
    private static func makeBuffer(samples: [Float], sampleRate: Double, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let sourceFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = source.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { pointer in
            if let base = pointer.baseAddress {
                channel.update(from: base, count: pointer.count)
            }
        }
        source.frameLength = AVAudioFrameCount(samples.count)
        if format == sourceFormat {
            return source
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: format) else { return nil }
        let ratio = format.sampleRate / sampleRate
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return source
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return output
    }
}
