import Foundation

// What Yap's speech models are allowed to cost: how often the live words are decoded, which
// audio is worth a recognizer at all, who goes first when a dictation and a conversation
// both want one, and which models are let go of when. Decisions only. The models themselves
// are in the Yap app; nothing here links Core ML, so the extensions can carry it.

// MARK: - How Hard The iPhone Is Working

/// How much room there is for work that can wait or be done less often.
///
/// The final transcription of a dictation never looks at this: it always runs, whole, at
/// once. What gives way is what is repeated (live words) or extra (sounds in a room).
public enum YapDeviceStrain: Int, Comparable, CaseIterable, Sendable {
    case normal
    /// Low Power Mode is on.
    case lowPower
    /// `ProcessInfo.ThermalState.serious`: iOS is slowing the iPhone down already.
    case hot
    /// `ProcessInfo.ThermalState.critical`.
    case critical

    public init(thermalState: ProcessInfo.ThermalState, lowPowerMode: Bool) {
        switch thermalState {
        case .critical: self = .critical
        case .serious: self = .hot
        case .nominal, .fair: self = lowPowerMode ? .lowPower : .normal
        @unknown default: self = lowPowerMode ? .lowPower : .normal
        }
    }

    public static var current: YapDeviceStrain {
        let process = ProcessInfo.processInfo
        return YapDeviceStrain(thermalState: process.thermalState, lowPowerMode: process.isLowPowerModeEnabled)
    }

    public static func < (a: YapDeviceStrain, b: YapDeviceStrain) -> Bool {
        a.rawValue < b.rawValue
    }
}

// MARK: - The Recognizer's Window

/// Parakeet's encoder always runs over fifteen seconds. Shorter audio is padded to that and
/// costs one run whatever its length; one sample more and it costs two.
public enum YapSpeechWindow {
    public static let seconds: TimeInterval = 15

    /// Whether `audioSeconds` of audio is read in a single run of the encoder.
    public static func isSingleRun(audioSeconds: TimeInterval) -> Bool {
        audioSeconds <= seconds
    }
}

// MARK: - A Recording In Memory

/// The samples of a recording, in blocks of a fixed size.
///
/// They used to be one array, which is copied whole each time it outgrows its storage: on
/// the audio thread, with the lock held, up to twenty megabytes at a time near the end of a
/// long dictation, with both copies in memory. A block that is full is never moved.
public struct YapSampleBlocks: Sendable {
    /// Two seconds at 16 kHz. With an array's 32 bytes of bookkeeping this is 128 KB to the
    /// byte; eight samples more and every block would take up another page.
    public static let blockSize = 32_760

    private var blocks: [[Float]] = []
    public private(set) var count = 0

    public init() {}

    /// Samples there is storage for: never more than one block beyond `count`.
    public var capacity: Int {
        blocks.reduce(0) { $0 + $1.capacity }
    }

    public mutating func append(_ new: UnsafeBufferPointer<Float>) {
        var index = 0
        while index < new.count {
            if blocks.last.map({ $0.count == Self.blockSize }) ?? true {
                var block: [Float] = []
                block.reserveCapacity(Self.blockSize)
                blocks.append(block)
            }
            let last = blocks.count - 1
            let take = min(Self.blockSize - blocks[last].count, new.count - index)
            blocks[last].append(contentsOf: UnsafeBufferPointer(rebasing: new[index..<(index + take)]))
            index += take
        }
        count += new.count
    }

    /// A copy of the samples in `range`, as far as there are any.
    public func copy(_ range: Range<Int>) -> [Float] {
        let range = range.clamped(to: 0..<count)
        guard !range.isEmpty else { return [] }
        var out: [Float] = []
        out.reserveCapacity(range.count)
        var position = range.lowerBound
        while position < range.upperBound {
            let offset = position % Self.blockSize
            let take = min(Self.blockSize - offset, range.upperBound - position)
            out.append(contentsOf: blocks[position / Self.blockSize][offset..<(offset + take)])
            position += take
        }
        return out
    }

    /// Everything, in one piece. Nothing is left here: each block is given back as soon as
    /// it has been copied, so the recording is never in memory twice.
    public mutating func takeAll() -> [Float] {
        var taken: [[Float]] = []
        swap(&taken, &blocks)
        let total = count
        count = 0
        var out: [Float] = []
        out.reserveCapacity(total)
        for index in taken.indices {
            out.append(contentsOf: taken[index])
            taken[index] = []
        }
        return out
    }

    public mutating func removeAll() {
        blocks.removeAll()
        count = 0
    }
}

// MARK: - Live Words

/// When the live words of a dictation are decoded again.
///
/// Each decoding is a whole run of the encoder. It used to be made every 0.9 seconds for
/// as long as the dictation lasted, thinking pauses included, and however hot the iPhone.
/// Now it follows the voice: at the full rate while there is something new to read, and
/// now and then while there is not. It never stops altogether. Words that appear are also
/// how a voice the detector missed is noticed, and that keeps the dictation from being
/// ended as silence (`YapSpeechActivityTracker.notePartialTextGrew`).
public struct YapPartialCadence: Equatable, Sendable {
    /// Between two decodings while someone talks and nothing is holding the iPhone back.
    public static let interval: TimeInterval = 0.9
    /// Between two decodings while nobody does, in seconds of audio.
    public static let quietInterval: TimeInterval = 2.7
    /// A voice heard this shortly before a decoding may not have been in it whole: the
    /// detector works in quarter seconds, and a word takes a moment to be over.
    public static let voiceSlack: TimeInterval = 0.6
    /// Until somebody has spoken, the first stretch of a capture is read at the full rate:
    /// a dictation nobody seems to be talking in is given up on after a few seconds.
    public static let openingStretch: TimeInterval = 10

    public private(set) var lastDecodedAt: TimeInterval?

    public init() {}

    /// How long to wait before looking again.
    public static func interval(for strain: YapDeviceStrain) -> TimeInterval {
        switch strain {
        case .normal: return interval
        case .lowPower: return 1.5
        case .hot: return 2.0
        case .critical: return 4.0
        }
    }

    /// - Parameters:
    ///   - elapsed: seconds of audio captured so far.
    ///   - heardSpeech: somebody has spoken in this capture.
    ///   - silence: seconds of audio since somebody last did.
    public func shouldDecode(elapsed: TimeInterval, heardSpeech: Bool, silence: TimeInterval) -> Bool {
        guard let last = lastDecodedAt else { return true }
        if heardSpeech {
            if elapsed - silence > last - Self.voiceSlack { return true }
        } else if elapsed <= Self.openingStretch {
            return true
        }
        return elapsed - last >= Self.quietInterval
    }

    public mutating func noteDecoded(upTo elapsed: TimeInterval) {
        lastDecodedAt = elapsed
    }
}

/// How long the voice activity loop waits for its next chunk of a capture.
public enum YapChunkWait {
    /// It used to look sixteen times a second for something that is there four times a
    /// second, and just as often for as long as a dictation was paused.
    public static func seconds(missingSamples: Int, sampleRate: Double, isPaused: Bool) -> TimeInterval {
        if isPaused { return 0.25 }
        guard sampleRate > 0 else { return 0.06 }
        return min(0.25, max(0.04, Double(missingSamples) / sampleRate))
    }
}

// MARK: - Is There A Voice In It

/// Whether an utterance cut out of Ambient Listening or a meeting is worth a recognizer.
///
/// Utterances are cut by loudness, so a fan, traffic or a tap running comes through as one,
/// up to eighteen seconds at a time. Each used to go to the recognizer, on this iPhone or a
/// paired Mac, only to come back empty. The voice activity model reads the same audio for a
/// small part of that, and stops at the first sign of a voice.
///
/// It has to be certain. The threshold is far below the one a dictation uses to say someone
/// is speaking: a whisper in a noisy room scores above it, steady noise below.
public enum YapVoiceGate {
    /// Every chunk below this, and there is no voice in the audio.
    public static let threshold: Float = 0.15

    /// - Parameter score: the model's probability for the samples in the range, or `nil`
    ///   when it has no answer. Then nothing is known, and the audio is read as before.
    public static func mayHoldVoice(
        sampleCount: Int,
        chunkSize: Int,
        score: (Range<Int>) async -> Float?
    ) async -> Bool {
        guard sampleCount > 0, chunkSize > 0 else { return true }
        var start = 0
        while start < sampleCount {
            let end = min(sampleCount, start + chunkSize)
            guard let probability = await score(start..<end), probability < threshold else { return true }
            start = end
        }
        return false
    }
}

// MARK: - A Dictation Goes First

/// Holds the recognizing of a conversation back while a dictation is running.
///
/// A dictation started during Ambient Listening or a meeting pauses that capture, but what
/// had been cut before it was still being recognized: up to six utterances, on the Neural
/// Engine, in the very seconds the dictation wants it for its own words. They wait here
/// now. Nothing is dropped, and nothing waits when something else is waiting for it: the
/// last words of a meeting being saved, or a capture that was switched off.
public final class YapConversationDecodeGate: @unchecked Sendable {
    /// The longest one utterance is held. A dictation can run for ten minutes; what was
    /// said before it is not kept in memory, and off the timeline, for all of that.
    public static let holdLimit: TimeInterval = 30

    private let lock = NSLock()
    private var isDictating = false
    private var isCapturing = false
    private var urgent = 0
    private var waiters: [ObjectIdentifier: YapOneAnswer<Bool>] = [:]

    public init() {}

    public var isHolding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return holds
    }

    private var holds: Bool {
        isDictating && isCapturing && urgent == 0
    }

    public func setDictating(_ dictating: Bool) {
        change { isDictating = dictating }
    }

    /// The capture the utterances come from is running. Once it is not, what is left of it
    /// is read straight away: iOS may suspend Yap soon after.
    public func setCapturing(_ capturing: Bool) {
        change { isCapturing = capturing }
    }

    /// Somebody is waiting for what is held, until the matching `endUrgent()`.
    public func beginUrgent() {
        change { urgent += 1 }
    }

    public func endUrgent() {
        change { urgent = max(0, urgent - 1) }
    }

    /// Returns when the next utterance may be recognized: at once, unless a dictation is
    /// running. Returns whether it had to wait.
    @discardableResult
    public func waitForTurn(limit: TimeInterval = YapConversationDecodeGate.holdLimit) async -> Bool {
        guard let answer = waiter() else { return false }
        let timer = Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            answer.give(true)
        }
        _ = await answer.wait()
        timer.cancel()
        forget(answer)
        return true
    }

    private func waiter() -> YapOneAnswer<Bool>? {
        lock.lock()
        defer { lock.unlock() }
        guard holds else { return nil }
        let answer = YapOneAnswer<Bool>()
        waiters[ObjectIdentifier(answer)] = answer
        return answer
    }

    private func forget(_ answer: YapOneAnswer<Bool>) {
        lock.lock()
        waiters[ObjectIdentifier(answer)] = nil
        lock.unlock()
    }

    private func change(_ update: () -> Void) {
        lock.lock()
        update()
        let released = holds ? [] : Array(waiters.values)
        if !holds {
            waiters.removeAll()
        }
        lock.unlock()
        for waiter in released {
            waiter.give(true)
        }
    }
}

// MARK: - Letting Go Of Models

/// The models Yap keeps loaded between uses.
public enum YapHeldModel: String, CaseIterable, Sendable {
    /// Parakeet for the Neural Engine.
    case recognizer
    /// The second copy of Parakeet, for the CPU.
    case recognizerCPU
    /// The two models that clean a dictation up.
    case formatters
    /// The language model session warmed up for the next dictation.
    case polishSession
}

/// What Yap is doing, as far as it matters to which models it needs.
public struct YapModelDemand: Equatable, Sendable {
    /// From the first word to the last of the transcription.
    public var isDictating: Bool
    /// Ambient Listening or a meeting is taking in the microphone.
    public var isCapturing: Bool
    /// Yap is in the background on an iPhone whose Neural Engine does not answer there.
    public var recognizesOnCPU: Bool

    public init(
        isDictating: Bool = false,
        isCapturing: Bool = false,
        recognizesOnCPU: Bool = false
    ) {
        self.isDictating = isDictating
        self.isCapturing = isCapturing
        self.recognizesOnCPU = recognizesOnCPU
    }
}

public enum YapModelRelease {
    /// The formatting models are let go of this long after the last dictation used them.
    /// Loading them again takes less time than saying a sentence, and that is when it is
    /// done: while the user talks.
    public static let formatterIdleTime: TimeInterval = 5 * 60
    /// The same, counted from the start of a dictation: it may run for ten minutes before
    /// it needs them.
    public static let formatterPrewarmTime: TimeInterval = 15 * 60

    /// What goes when iOS warns that memory is short: everything nothing is using.
    ///
    /// Yap used to give up the CPU copy of Parakeet alone, and only between dictations. An
    /// app that keeps the rest is the one iOS ends next, and with it go Ambient Listening
    /// and the keyboard's microphone.
    public static func underMemoryPressure(_ demand: YapModelDemand) -> Set<YapHeldModel> {
        var released = Set(YapHeldModel.allCases)
        if demand.isDictating || demand.isCapturing {
            released.remove(demand.recognizesOnCPU ? .recognizerCPU : .recognizer)
        }
        if demand.isDictating {
            // Either copy may still be asked for the final words (`YapTranscriptionPlan`),
            // and the clean-up comes right after them.
            released.subtract([.recognizer, .recognizerCPU, .formatters, .polishSession])
        }
        return released
    }

    /// Whether the CPU copy of Parakeet goes now that nothing has used it for a while.
    /// If not, it is looked at again after as long.
    ///
    /// It stays for a dictation under way, and for a conversation that can only be read by
    /// it. It used to stay for any conversation, and was then never looked at again: once
    /// needed during Ambient Listening, both copies stayed until Yap was ended.
    public static func releasesIdleCPUCopy(_ demand: YapModelDemand) -> Bool {
        if demand.isDictating { return false }
        return !(demand.isCapturing && demand.recognizesOnCPU)
    }
}

/// Keeps a model from being let go of while somebody is using it.
public final class YapModelLease: @unchecked Sendable {
    private let lock = NSLock()
    private var users = 0

    public init() {}

    /// Runs `body` with the model kept. Can be used from several threads, and nested.
    public func use<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock.lock()
        users += 1
        lock.unlock()
        defer {
            lock.lock()
            users -= 1
            lock.unlock()
        }
        return try body()
    }

    /// Runs `release` if nobody is using the model. Whoever asks for it meanwhile waits
    /// until that is done, and loads it again. Returns whether it ran.
    @discardableResult
    public func releaseIfIdle(_ release: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard users == 0 else { return false }
        release()
        return true
    }
}

// MARK: - Sending A Conversation To The Mac

/// How often the turns of a conversation are synced while it goes on.
///
/// Every turn used to ask for a sync six seconds later, so a conversation with pauses in it
/// kept the radio up for as long as it lasted, with the iPhone in a pocket and nobody
/// looking at either screen. In the background, or when the iPhone is hot, turns now go
/// together, once a minute. They are on disk the moment they are said, and the end of the
/// session is synced as it always was.
public enum YapConversationSync {
    public static let settle: TimeInterval = 6
    public static let backgroundSpacing: TimeInterval = 60

    /// How long from now the next sync is due.
    ///
    /// - Parameter sinceLastSync: seconds since the last one; `nil` when there was none.
    public static func delay(
        inBackground: Bool,
        strain: YapDeviceStrain,
        sinceLastSync: TimeInterval?
    ) -> TimeInterval {
        guard inBackground || strain >= .hot, let sinceLastSync, sinceLastSync >= 0 else { return settle }
        return max(settle, backgroundSpacing - sinceLastSync)
    }
}
