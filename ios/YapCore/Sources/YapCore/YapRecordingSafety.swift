import Foundation

// The rules that keep a recording honest: what is taken in while it is paused, who has the
// microphone, what a start that was called off may still do, and which meeting the last
// words belong to. Plain logic with no audio in it, so every one of them is unit tested;
// the audio engine, the capture boxes and the app model in the app target are built on them.

// MARK: - Why A Recording Is Paused

/// Why a recording is not taking audio in. Several can hold at once: a meeting that was
/// paused, and then interrupted by a call, stays paused when the call ends.
public enum YapRecordingPauseReason: String, Codable, CaseIterable, Hashable, Sendable {
    /// The Pause button.
    case user
    /// A dictation has the microphone: what is said belongs to the dictation.
    case dictation
    /// iOS took the microphone away (a call, another app recording).
    case interruption
    /// The Mac's lid was closed. Never an iPhone's own reason: only a Mac's timeline has it.
    case lidClosed
}

// MARK: - The Gate

/// Whether a capture takes in the audio the microphone delivers.
///
/// A capture is opened with the pauses that already hold. That matters for a Pause pressed
/// while the microphone was still coming up: opening always "not paused" recorded what was
/// said behind a Live Activity that read "Paused".
public struct YapCaptureGate: Equatable, Sendable {
    /// Between `begin` and `end`.
    public private(set) var isOpen = false
    public private(set) var pauseReasons: Set<YapRecordingPauseReason> = []
    /// Counts captures, so work started for one never touches the next.
    public private(set) var generation = 0

    public init() {}

    /// Audio is kept: the capture is open and nothing has paused it.
    public var admitsAudio: Bool {
        isOpen && pauseReasons.isEmpty
    }

    public var isPaused: Bool {
        !pauseReasons.isEmpty
    }

    /// Opens the capture, already paused for `reasons`. Returns its generation.
    @discardableResult
    public mutating func begin(pausedFor reasons: Set<YapRecordingPauseReason> = []) -> Int {
        isOpen = true
        pauseReasons = reasons
        generation += 1
        return generation
    }

    public mutating func end() {
        isOpen = false
        pauseReasons = []
        generation += 1
    }

    /// Returns whether anything changed. A capture that is not open has nothing to pause:
    /// what it should start as is given to `begin`.
    @discardableResult
    public mutating func setPaused(_ paused: Bool, reason: YapRecordingPauseReason = .user) -> Bool {
        guard isOpen else { return false }
        if paused {
            return pauseReasons.insert(reason).inserted
        }
        return pauseReasons.remove(reason) != nil
    }

    public func isCurrent(_ generation: Int) -> Bool {
        isOpen && self.generation == generation
    }
}

// MARK: - A Dictation's Recording

/// The samples of one dictation, behind its gate. Not thread-safe by itself: the capture
/// box in the app keeps it under its lock.
public struct YapGatedSampleBuffer: Sendable {
    public private(set) var gate = YapCaptureGate()
    public private(set) var samples: [Float] = []
    /// Samples that arrived and were not kept, since `begin`.
    public private(set) var droppedSampleCount = 0

    public init() {}

    public var admitsAudio: Bool {
        gate.admitsAudio
    }

    public var isPaused: Bool {
        gate.isPaused
    }

    public var generation: Int {
        gate.generation
    }

    /// Starts a new recording. `paused` is whether Pause is already on: it is taken over
    /// in the same step that opens the capture, so not one buffer slips in between.
    @discardableResult
    public mutating func begin(paused: Bool) -> Int {
        samples.removeAll(keepingCapacity: true)
        droppedSampleCount = 0
        return gate.begin(pausedFor: paused ? [.user] : [])
    }

    /// Stops adding to the recording, or carries on with it. What is there stays.
    @discardableResult
    public mutating func setPaused(_ paused: Bool) -> Bool {
        gate.setPaused(paused, reason: .user)
    }

    /// Adds `new` if the capture `generation` belongs to is still open and not paused.
    /// Returns whether it was kept.
    @discardableResult
    public mutating func append(_ new: [Float], generation: Int) -> Bool {
        guard gate.isCurrent(generation), gate.admitsAudio else {
            droppedSampleCount += new.count
            return false
        }
        samples.append(contentsOf: new)
        return true
    }

    /// Stops collecting and returns everything that was recorded.
    @discardableResult
    public mutating func end() -> [Float] {
        gate.end()
        let captured = samples
        samples.removeAll()
        return captured
    }
}

// MARK: - Ambient & Meeting Capture

/// The microphone side of Ambient Listening and a meeting recording: the gate, the
/// segmenter that cuts the stream into utterances, the level for the waveform, and the
/// meeting each utterance is for.
///
/// An utterance is stamped with its meeting as it is cut from the audio. Looking the
/// meeting up later, when the words have been transcribed, gave the last sentence of one
/// meeting to the next one, or to none.
public struct YapAmbientCaptureCore: Sendable {
    public struct Captured: Equatable, Sendable {
        public var utterance: YapUtterance
        /// The meeting being recorded when this was said; `nil` for Ambient Listening.
        public var meetingId: UUID?

        public init(utterance: YapUtterance, meetingId: UUID?) {
            self.utterance = utterance
            self.meetingId = meetingId
        }
    }

    private var segmenter: YapUtteranceSegmenter
    public private(set) var gate = YapCaptureGate()
    public private(set) var meetingId: UUID?
    private var peakLevel: Double = 0
    /// Samples handed to the segmenter since `begin`.
    public private(set) var ingestedSampleCount = 0

    public init(config: YapUtteranceSegmenterConfig = YapUtteranceSegmenterConfig()) {
        segmenter = YapUtteranceSegmenter(config: config)
    }

    public var config: YapUtteranceSegmenterConfig {
        segmenter.config
    }

    public var admitsAudio: Bool {
        gate.admitsAudio
    }

    /// Seconds of audio taken in since `begin`.
    public var streamTime: TimeInterval {
        segmenter.streamTime
    }

    /// Where in that audio the next sample goes.
    public var nextSampleTime: TimeInterval {
        segmenter.nextSampleTime
    }

    /// Where in that audio the utterance being said right now began; `nil` in a silence.
    public var currentUtteranceStart: TimeInterval? {
        gate.isOpen ? segmenter.currentUtteranceStart : nil
    }

    /// Starts segmenting, already paused for `reasons`: a meeting paused before the
    /// microphone was up, or a dictation that has it right now.
    @discardableResult
    public mutating func begin(pausedFor reasons: Set<YapRecordingPauseReason> = []) -> Int {
        segmenter.reset()
        peakLevel = 0
        ingestedSampleCount = 0
        return gate.begin(pausedFor: reasons)
    }

    /// Stops segmenting. Returns whatever was being said.
    public mutating func end() -> Captured? {
        let last = gate.isOpen ? finishCurrent() : nil
        gate.end()
        peakLevel = 0
        return last
    }

    /// The microphone went away: hands over what was being said and starts clean.
    public mutating func flush() -> Captured? {
        gate.isOpen ? finishCurrent() : nil
    }

    /// Pauses for `reason`, or lifts that pause. Returns what was being said when the
    /// capture stopped taking audio in.
    ///
    /// - Parameter discarding: what was being said is not to be kept, and is not returned.
    public mutating func setPaused(
        _ paused: Bool, reason: YapRecordingPauseReason, discarding: Bool = false
    ) -> Captured? {
        let wasAdmitting = gate.admitsAudio
        guard gate.setPaused(paused, reason: reason) else { return nil }
        guard wasAdmitting, !gate.admitsAudio else { return nil }
        peakLevel = 0
        let last = finishCurrent()
        return discarding ? nil : last
    }

    /// A meeting recording started (`id`) or stopped (`nil`). What was being said is cut
    /// here and handed over under the meeting it was said in, so no utterance ever spans
    /// two of them. Works before `begin` too: the next capture starts with this meeting.
    public mutating func setMeeting(_ id: UUID?) -> Captured? {
        guard id != meetingId else { return nil }
        let last = gate.isOpen ? finishCurrent() : nil
        meetingId = id
        return last
    }

    /// One buffer of 16 kHz audio. Returns the utterances it finished; nothing, and
    /// nothing kept, while the capture is closed or paused.
    public mutating func append(_ samples: UnsafeBufferPointer<Float>, level: Double = 0) -> [Captured] {
        guard gate.admitsAudio else { return [] }
        ingestedSampleCount += samples.count
        peakLevel = max(peakLevel, level)
        let id = meetingId
        return segmenter.append(samples).map { Captured(utterance: $0, meetingId: id) }
    }

    public mutating func append(_ samples: [Float], level: Double = 0) -> [Captured] {
        samples.withUnsafeBufferPointer { append($0, level: level) }
    }

    /// The loudest buffer since this was last asked. Zero while nothing is taken in.
    public mutating func takeLevel() -> Double {
        let level = peakLevel
        peakLevel = 0
        return level
    }

    private mutating func finishCurrent() -> Captured? {
        segmenter.finish().map { Captured(utterance: $0, meetingId: meetingId) }
    }
}

// MARK: - Waiting For The Last Words

/// Counts work that has been handed over and not finished yet, per key, and lets someone
/// wait for a key to run dry.
///
/// A meeting that is stopped still has its last sentence on the way: cut from the
/// microphone, waiting to be transcribed. Yap counts each utterance in as it is cut and
/// out once its turn has been recorded, and waits here, for a few seconds at most, before
/// it counts the meeting's turns and says "Meeting Saved".
public final class YapDrainTracker<Key: Hashable & Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Key: Int] = [:]
    private var waiters: [Key: [YapOneAnswer<Bool>]] = [:]

    public init() {}

    /// One more piece of work for `key`.
    public func begin(_ key: Key) {
        lock.lock()
        pending[key, default: 0] += 1
        lock.unlock()
    }

    /// One piece of work for `key` is done, or was dropped.
    public func end(_ key: Key) {
        lock.lock()
        let left = max(0, (pending[key] ?? 0) - 1)
        var finished: [YapOneAnswer<Bool>] = []
        if left == 0 {
            pending[key] = nil
            finished = waiters.removeValue(forKey: key) ?? []
        } else {
            pending[key] = left
        }
        lock.unlock()
        for waiter in finished {
            waiter.give(true)
        }
    }

    public func pendingCount(_ key: Key) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pending[key] ?? 0
    }

    /// Returns `true` once nothing is pending for `key`, or `false` if that has not
    /// happened after `timeout` seconds. Work that finishes later is still counted out.
    public func waitUntilDrained(_ key: Key, timeout: TimeInterval) async -> Bool {
        guard let answer = waiter(for: key) else { return true }
        let timer = Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            answer.give(false)
        }
        let drained = await answer.wait()
        timer.cancel()
        if !drained {
            forget(answer, for: key)
        }
        return drained
    }

    /// `nil` when there is nothing to wait for.
    private func waiter(for key: Key) -> YapOneAnswer<Bool>? {
        lock.lock()
        defer { lock.unlock() }
        guard (pending[key] ?? 0) > 0 else { return nil }
        let answer = YapOneAnswer<Bool>()
        waiters[key, default: []].append(answer)
        return answer
    }

    private func forget(_ answer: YapOneAnswer<Bool>, for key: Key) {
        lock.lock()
        waiters[key]?.removeAll { $0 === answer }
        if waiters[key]?.isEmpty == true {
            waiters[key] = nil
        }
        lock.unlock()
    }
}

/// How long Yap waits for a stopped meeting's last words.
public enum YapMeetingTiming {
    /// The longest the save waits for the last utterance to be transcribed. Kept inside
    /// the background time iOS gives an app that asks for it.
    public static let drainTimeout: TimeInterval = 4.5
}

// MARK: - A Start That Can Be Called Off

/// Brings something up in steps that each wait on the system (a permission prompt, the
/// speech recognizer, the audio engine), and guarantees that a start which was stopped in
/// the meantime never goes on to open the microphone.
///
/// Every start has a generation. It is looked at again after each step, and passed into
/// the step for the waits inside it; `commit` only runs for the generation that is still
/// wanted. A start that finds itself called off undoes what it did (`rollback`) and
/// reports `.cancelled`, which is not a failure: nobody is told the microphone is broken.
///
/// A second request made while a start is under way joins it and gets its outcome.
@MainActor
public final class YapStartCoordinator<Failure: Sendable> {
    public enum Outcome: Sendable {
        case started
        /// Stopped while it was coming up.
        case cancelled
        case failed(Failure)
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case starting
        case running
    }

    /// One step. It is given a way to ask whether the start is still wanted, for the
    /// waits it does itself; whatever it returns, the coordinator asks again afterwards.
    public typealias Step = @MainActor (_ isWanted: @escaping @MainActor () -> Bool) async -> Failure?

    public private(set) var phase: Phase = .idle
    /// Goes up with every start and every stop, never down.
    public private(set) var generation: UInt64 = 0
    private var joined: [YapOneAnswer<Outcome>] = []

    public init() {}

    public var isStarting: Bool {
        phase == .starting
    }

    public var isRunning: Bool {
        phase == .running
    }

    /// - Parameters:
    ///   - steps: run in order; the first to return a failure ends the start.
    ///   - rollback: undoes what the steps did. Called when the start failed or was
    ///     stopped, unless a newer start has taken over and now owns what they set up.
    ///   - commit: the point of no return, run in the same turn as the last check.
    public func start(
        steps: [Step],
        rollback: @MainActor () -> Void,
        commit: @MainActor () -> Void
    ) async -> Outcome {
        switch phase {
        case .running:
            return .started
        case .starting:
            let answer = YapOneAnswer<Outcome>()
            joined.append(answer)
            return await answer.wait()
        case .idle:
            break
        }

        generation &+= 1
        let mine = generation
        phase = .starting
        let isWanted: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.phase == .starting && self.generation == mine
        }

        var failure: Failure?
        var wasCalledOff = false
        for step in steps {
            let result = await step(isWanted)
            guard isWanted() else {
                wasCalledOff = true
                break
            }
            if let result {
                failure = result
                break
            }
        }

        if wasCalledOff {
            // `stop()` has answered whoever joined. A newer start, if there is one,
            // owns the engine now and is not to have it taken from under it.
            if phase == .idle {
                rollback()
            }
            return .cancelled
        }

        let outcome: Outcome
        if let failure {
            phase = .idle
            rollback()
            outcome = .failed(failure)
        } else {
            phase = .running
            commit()
            outcome = .started
        }
        let waiting = joined
        joined = []
        for answer in waiting {
            answer.give(outcome)
        }
        return outcome
    }

    /// Stops what is running and calls off a start that is under way. Returns whether
    /// something was running.
    @discardableResult
    public func stop() -> Bool {
        let wasRunning = phase == .running
        generation &+= 1
        phase = .idle
        let waiting = joined
        joined = []
        for answer in waiting {
            answer.give(.cancelled)
        }
        return wasRunning
    }
}

extension YapStartCoordinator.Outcome: Equatable where Failure: Equatable {}

// MARK: - Loading A Model Once

/// Loads a value once per key, however many callers ask for it at the same time, and
/// hands every one of them the loaded value itself.
///
/// The Parakeet model used to be loaded by one task and published by another: a caller
/// that had waited for the load could be resumed before the model was stored, find
/// nothing there, and take that for silence. A dictation stopped while the model was
/// still loading lost everything that was said. Here the value comes back from the wait.
public actor YapSharedLoader<Key: Hashable & Sendable, Value: Sendable> {
    private var loaded: [Key: Value] = [:]
    private var loading: [Key: (epoch: Int, task: Task<Value, Error>)] = [:]
    /// Goes up when a key is unloaded: a load that was under way then is not kept.
    private var epochs: [Key: Int] = [:]

    public init() {}

    public func isLoaded(_ key: Key) -> Bool {
        loaded[key] != nil
    }

    public func isLoading(_ key: Key) -> Bool {
        loading[key] != nil
    }

    public func loadedValue(_ key: Key) -> Value? {
        loaded[key]
    }

    /// The value for `key`, loaded with `load` unless it is loaded or loading already.
    public func value(
        for key: Key,
        load: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if let value = loaded[key] {
            return value
        }
        let epoch = epochs[key, default: 0]
        let task: Task<Value, Error>
        if let underway = loading[key], underway.epoch == epoch {
            task = underway.task
        } else {
            task = Task { try await load() }
            loading[key] = (epoch, task)
        }
        do {
            let value = try await task.value
            if loading[key]?.task == task {
                loading[key] = nil
            }
            // Unloaded while it was loading: this caller still gets what it waited for,
            // but it is not kept.
            if epochs[key, default: 0] == epoch, loaded[key] == nil {
                loaded[key] = value
            }
            return loaded[key] ?? value
        } catch {
            if loading[key]?.task == task {
                loading[key] = nil
            }
            throw error
        }
    }

    /// Replaces what is loaded for `key`. Does nothing if nothing is.
    public func replace(_ key: Key, with value: Value) {
        guard loaded[key] != nil else { return }
        loaded[key] = value
    }

    /// Lets go of `key`, or of everything.
    public func unload(_ key: Key? = nil) {
        if let key {
            loaded[key] = nil
            epochs[key, default: 0] += 1
        } else {
            for key in Set(loaded.keys).union(loading.keys) {
                epochs[key, default: 0] += 1
            }
            loaded.removeAll()
        }
    }
}

// MARK: - The Final Transcription, Step By Step

/// What one recognizer made of the audio.
public enum YapTranscriptionAttempt: Equatable, Sendable {
    /// It answered. Even an answer with nothing in it settles the matter.
    case answered(String)
    /// It could not run: the model is not there, or it threw.
    case failed
    case timedOut
    /// Not to be used this time.
    case skipped

    public var answer: String? {
        if case .answered(let text) = self { return text }
        return nil
    }
}

public enum YapTranscriptionChain {
    /// Tries `paths` in order until one answers. A recognizer that fails or runs out of
    /// time hands on to the next, so a model that is missing can never end a dictation
    /// as "nothing heard". The live transcript is the last resort and needs no attempt.
    @MainActor
    public static func run(
        paths: [YapTranscriptionPath],
        liveTranscript: String,
        attempt: @MainActor (YapTranscriptionPath) async -> YapTranscriptionAttempt
    ) async -> (text: String, path: YapTranscriptionPath) {
        for path in paths {
            if path == .liveTranscript {
                break
            }
            if case .answered(let text) = await attempt(path) {
                return (text, path)
            }
        }
        return (liveTranscript, .liveTranscript)
    }
}

extension YapTranscriptionPlan {
    /// How long a dictation that has been stopped waits for Parakeet to finish loading.
    /// Loading is not transcribing: it does not count against the recognizer's deadline,
    /// and a load that takes too long is not a Neural Engine that has stalled.
    public static func modelLoadDeadline(inBackground: Bool) -> TimeInterval {
        inBackground ? 6.0 : 12.0
    }

    /// The most Apple's recognizer gets for a whole recording while Yap is not on screen.
    ///
    /// A dictation in the Dynamic Island is finished inside an App Intent, and iOS only
    /// keeps Yap awake until that intent returns: `YapIslandDictationTiming.finishSafetyCap`
    /// seconds at most. The reading, the clean-up and the result in the Live Activity all
    /// have to fit in there. A reading that was allowed 45 seconds could still be going
    /// when Yap was suspended, and the activity then stayed on "Transcribing…".
    public static let backgroundBufferedSystemDeadline: TimeInterval = 8.0

    /// The most it gets with Yap on screen, where nothing is waiting on an intent.
    public static let foregroundBufferedSystemDeadline: TimeInterval = 45.0

    /// How long Apple's recognizer gets when it is the one reading a whole recording,
    /// as it is for a dictation that only records on an iPhone without Parakeet.
    ///
    /// - Parameter inBackground: the dictation is running in the Dynamic Island, or Yap
    ///   is not on screen. Only a dictation in Yap itself, in the foreground, gets the
    ///   longer limit.
    public static func bufferedSystemDeadline(audioSeconds: TimeInterval, inBackground: Bool) -> TimeInterval {
        let limit = inBackground ? backgroundBufferedSystemDeadline : foregroundBufferedSystemDeadline
        return min(limit, max(6.0, 4.0 + max(0, audioSeconds) * 0.5))
    }
}

// MARK: - How A Dictation Is Captured

/// What happens to the microphone's audio while a dictation is being spoken.
public enum YapDictationCaptureMode: Equatable, Sendable {
    /// Recorded and nothing else. Parakeet reads the whole recording once it is stopped.
    case bufferedParakeet
    /// Recorded and nothing else. Apple's recognizer reads the recording once it is stopped.
    case bufferedSystem
    /// Recorded, and transcribed again and again by Parakeet for the live words.
    case liveParakeet
    /// Recorded, and streamed to Apple's recognizer for the live words.
    case liveSystem

    /// - Parameters:
    ///   - livePartials: somebody is watching the words appear (Yap's Dictate tab, Yap
    ///     Keyboard). `false` is record first: a dictation in the Dynamic Island.
    ///   - usesParakeet: Parakeet is chosen and on this iPhone.
    public static func resolve(livePartials: Bool, usesParakeet: Bool) -> YapDictationCaptureMode {
        switch (livePartials, usesParakeet) {
        case (false, true): return .bufferedParakeet
        case (false, false): return .bufferedSystem
        case (true, true): return .liveParakeet
        case (true, false): return .liveSystem
        }
    }

    /// Nothing is recognized until the dictation is stopped, whichever engine reads it.
    public var isBufferOnly: Bool {
        self == .bufferedParakeet || self == .bufferedSystem
    }

    /// Audio is sent to a recognizer while the user is still talking.
    public var streamsLiveRecognition: Bool {
        self == .liveSystem
    }

    public var usesParakeet: Bool {
        self == .bufferedParakeet || self == .liveParakeet
    }
}

// MARK: - How Long A Dictation Was

public enum YapDictationDuration {
    /// The least a saved dictation is said to have lasted: words per second are worked
    /// out from it.
    public static let minimum: TimeInterval = 0.4

    /// The audio that was recorded. Paused time is not in it (nothing is recorded then),
    /// and neither is the time it took to transcribe.
    public static func recorded(capturedSamples: Int, sampleRate: Double = 16_000) -> TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(max(0, capturedSamples)) / sampleRate
    }

    /// The same where there are no samples to count (the Simulator): from the start to
    /// the moment it was stopped, without the pauses.
    ///
    /// - Parameter pausedAt: when the pause it was stopped in began, if it was paused.
    public static func recorded(
        startedAt: Date,
        stoppedAt: Date,
        pausedTotal: TimeInterval,
        pausedAt: Date?
    ) -> TimeInterval {
        let end = pausedAt.map { min($0, stoppedAt) } ?? stoppedAt
        return max(0, end.timeIntervalSince(startedAt) - max(0, pausedTotal))
    }

    /// What goes into history.
    public static func saved(_ recorded: TimeInterval) -> TimeInterval {
        max(minimum, recorded.isFinite ? recorded : 0)
    }
}

// MARK: - The Simulator's Quiet

/// The quiet after the Simulator's scripted phrase, counted the way a real capture counts
/// it: not while the dictation is paused, and from the beginning again when it carries on.
public struct YapSimulatedSilence: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// Still listening; `countdown` is what "Finishing in 3…" says, if anything.
        case waiting(countdown: Int?)
        /// Quiet for long enough: the dictation finishes by itself.
        case finished
    }

    /// The quiet that ends the dictation.
    public let limit: TimeInterval
    public private(set) var quietFor: TimeInterval = 0

    public init(limit: TimeInterval) {
        self.limit = max(0, limit)
    }

    /// `seconds` have passed. `isPaused` is what the dictation is doing now, looked at
    /// after the wait: a pause that began during it stops the count.
    public mutating func advance(by seconds: TimeInterval, isPaused: Bool) -> Step {
        guard !isPaused else {
            quietFor = 0
            return .waiting(countdown: nil)
        }
        quietFor += max(0, seconds)
        // A hair of slack, as for the waveform: ticks of 0.2 s have to add up to the limit.
        guard quietFor < limit - 0.001 else { return .finished }
        return .waiting(countdown: YapIslandDictationTiming.countdown(
            heardSpeech: true,
            silence: quietFor,
            autoStopAfterSilence: limit
        ))
    }
}

// MARK: - Who Has The Microphone

/// A dictation and a meeting cannot both take in the same words. The rule is the same
/// wherever a meeting is started from:
///
/// - A dictation started during a meeting takes the microphone. The meeting is paused
///   for `.dictation` until it is over: its clock stands still and nothing said to the
///   dictation ends up in the meeting.
/// - A meeting is not started while a dictation is running. It would begin with no
///   microphone and a clock counting time in which nothing is recorded. The request is
///   turned down, and whoever asked is told to finish the dictation first.
public enum YapMicrophoneOwnership {
    public enum MeetingStart: Equatable, Sendable {
        case start
        case rejectedWhileDictating
        /// The meeting before this one has been stopped and is still being saved.
        case rejectedWhileSaving
    }

    public static let dictatingMessage = "Finish your dictation before recording a meeting."
    public static let savingMessage = "Your last meeting is still being saved. Try again in a moment."

    /// - Parameters:
    ///   - isDictating: a dictation is recording, or one is being started.
    ///   - isSavingMeeting: a meeting has been stopped and its last words are still on
    ///     their way. That takes `YapMeetingTiming.drainTimeout` seconds at most, and
    ///     a new meeting is turned down until it is over: see `YapMeetingSave`.
    public static func meetingStart(isDictating: Bool, isSavingMeeting: Bool = false) -> MeetingStart {
        if isDictating { return .rejectedWhileDictating }
        return isSavingMeeting ? .rejectedWhileSaving : .start
    }
}

// MARK: - One Meeting Saved At A Time

/// A stopped meeting is saved a moment after it ends, once its last words are in. For
/// that moment Yap is neither recording it nor done with it, and a second meeting started
/// in it used to collide with the first:
///
/// - the first one's save came back and put "Meeting Saved" over the second meeting's
///   Live Activity, taking away its Pause and Stop buttons while it went on recording;
/// - stopping the second replaced the record of the first being saved, so the first
///   one's save no longer knew the activity was showing somebody else's meeting.
///
/// So no meeting is started while one is being saved, and a save only speaks for the
/// activity when it is still the one being saved and nothing newer is recording. The
/// meeting itself is kept either way: this decides what the activity shows, never
/// whether a meeting reaches history.
public enum YapMeetingSave {
    /// Whether the save of `saved` that has just finished may show its result in the
    /// Live Activity.
    ///
    /// - Parameters:
    ///   - saved: the meeting whose save has finished.
    ///   - saving: the meeting on record as being saved; `nil` when none is.
    ///   - recording: the meeting being recorded now; `nil` when none is.
    public static func presentsResult(saved: UUID, saving: UUID?, recording: UUID?) -> Bool {
        saving == saved && recording == nil
    }

    /// The meeting on record as being saved once the save of `saved` has finished: only
    /// its own record is cleared, never a later meeting's.
    public static func savingAfter(saved: UUID, saving: UUID?) -> UUID? {
        saving == saved ? nil : saving
    }
}
