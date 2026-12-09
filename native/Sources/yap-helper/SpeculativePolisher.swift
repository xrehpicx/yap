import Foundation

/// Immutable snapshot of dictation settings captured once at `keyDown` so the streaming audio
/// feed loop and decoupled speculative polisher never hop to `MainActor`.
struct TakePolishContext: Sendable {
    let take: Int
    let format: Bool
    let localPolish: Bool
    let enableITN: Bool
    let bundleIdentifier: String?
    let inlineCode: Bool
    let learned: LearnedRules
    let learnedVersion: Int
    let voiceCommands: [VoiceCommandRule]
    let voiceCommandsFingerprint: Int

    init(
        take: Int,
        format: Bool,
        localPolish: Bool,
        enableITN: Bool,
        bundleIdentifier: String?,
        inlineCode: Bool,
        learned: LearnedRules,
        learnedVersion: Int = 0,
        voiceCommands: [VoiceCommandRule]
    ) {
        self.take = take
        self.format = format
        self.localPolish = localPolish
        self.enableITN = enableITN
        self.bundleIdentifier = bundleIdentifier
        self.inlineCode = inlineCode
        self.learned = learned
        self.learnedVersion = learnedVersion
        self.voiceCommands = voiceCommands
        var hasher = Hasher()
        for rule in voiceCommands {
            hasher.combine(rule.phrase)
            hasher.combine(rule.action.rawValue)
            hasher.combine(rule.shortcut)
        }
        self.voiceCommandsFingerprint = hasher.finalize()
    }
}

/// Thread-safe holder for the current take's asynchronously captured `ScreenVocabulary`, tagged
/// with a monotonic version so `PolishRequestKey` invalidates cleanly if screen context arrives mid-take.
final class ScreenVocabularyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var vocab: ScreenVocabulary?
    private var version = 0

    func set(_ value: ScreenVocabulary?) {
        lock.lock()
        vocab = value
        version &+= 1
        lock.unlock()
    }

    func snapshot() -> (vocab: ScreenVocabulary?, version: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (vocab, version)
    }
}

/// Complete cache key for `Dictation.finalizeDetailed`, ensuring speculative and normal paths
/// never disagree on settings, app tone, screen vocabulary, learned rules, or voice commands.
struct PolishRequestKey: Hashable, Sendable {
    let takeID: UInt64
    let raw: String
    let format: Bool
    let localPolish: Bool
    let enableITN: Bool
    let bundleIdentifier: String?
    let inlineCode: Bool
    let screenVersion: Int
    let learnedVersion: Int
    let voiceCommandsFingerprint: Int

    init(takeID: UInt64, raw: String, context: TakePolishContext, screenVersion: Int) {
        self.takeID = takeID
        self.raw = raw
        self.format = context.format
        self.localPolish = context.localPolish
        self.enableITN = context.enableITN
        self.bundleIdentifier = context.bundleIdentifier
        self.inlineCode = context.inlineCode
        self.screenVersion = screenVersion
        self.learnedVersion = context.learnedVersion
        self.voiceCommandsFingerprint = context.voiceCommandsFingerprint
    }
}

/// Lock-backed O(1) read mirror of completed polishes so `finishRecording()` at `fn` key-up can
/// check memoized results synchronously on the main thread with zero actor hop.
final class SyncPolishMemo: @unchecked Sendable {
    struct Entry: Sendable {
        let output: Dictation.Output
        let elapsedMs: Int
    }

    private let lock = NSLock()
    private var entries: [PolishRequestKey: Entry] = [:]
    private var currentTakeID: UInt64 = 0

    func store(_ entry: Entry, for key: PolishRequestKey) {
        lock.lock()
        if key.takeID > currentTakeID {
            entries.removeAll(keepingCapacity: true)
            currentTakeID = key.takeID
        }
        if key.takeID == currentTakeID {
            entries[key] = entry
        }
        lock.unlock()
    }

    func get(_ key: PolishRequestKey) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func reset(takeID: UInt64) {
        lock.lock()
        if takeID > currentTakeID {
            entries.removeAll(keepingCapacity: true)
            currentTakeID = takeID
        }
        lock.unlock()
    }
}

/// Decoupled single-flight dictation polisher shared between pre-key-up speculation and the
/// post-key-up normal path.
///
/// - Never blocks the streaming ASR audio feed loop.
/// - Deduplicates identical `(takeID, raw, context)` requests so `normalPath` reuses any already
///   completed or in-flight speculative LLM rewrite in 0 ms instead of re-running it.
/// - Assigns monotonic `requestSeq` per take so `yap-mlx`'s `GPUScheduler` preempts stale
///   speculative work immediately when speech resumes or key-up arrives with `.final` priority.
/// - Feeds each take's latest polished output back as `draftHint` for prompt-lookup speculation.
actor SpeculativePolisher {
    private let syncMemo = SyncPolishMemo()
    private var activeTakeID: UInt64 = 0
    private var seqByTake: [UInt64: Int] = [:]
    private var inFlight: [PolishRequestKey: Task<SyncPolishMemo.Entry, Never>] = [:]
    private var latestSpeculativeKey: PolishRequestKey?
    private var lastDraftByTake: [UInt64: String] = [:]
    private var lastWarmAt: TimeInterval = 0
    private var lastWarmWords: Int = 0

    /// Synchronous, lock-only memo lookup for the 0 ms key-up critical path.
    nonisolated func cachedResult(for key: PolishRequestKey) -> SyncPolishMemo.Entry? {
        syncMemo.get(key)
    }

    /// Resets per-take state when a new take begins.
    func beginTake(_ takeID: UInt64) {
        for task in inFlight.values { task.cancel() }
        activeTakeID = takeID
        syncMemo.reset(takeID: takeID)
        inFlight.removeAll(keepingCapacity: true)
        latestSpeculativeKey = nil
        seqByTake.removeAll(keepingCapacity: true)
        lastDraftByTake.removeAll(keepingCapacity: true)
        lastWarmAt = 0
        lastWarmWords = 0
    }

    /// Fires a non-blocking speculative polish for `key`. If already memoized or in-flight,
    /// attaches to the existing work without launching a duplicate LLM call. Any older in-flight
    /// speculative task for a different `raw` is cancelled immediately (latest-wins).
    func submitSpeculative(
        key: PolishRequestKey,
        acoustic: [String: Float] = [:],
        context: TakePolishContext,
        screen: ScreenVocabulary?,
        onComplete: @escaping @Sendable (PolishRequestKey, SyncPolishMemo.Entry) -> Void
    ) {
        guard key.takeID == activeTakeID else { return }
        latestSpeculativeKey = key
        if let cached = syncMemo.get(key) {
            onComplete(key, cached)
            return
        }
        cancelOtherSpeculativeTasks(keeping: key)
        let task = ensureTask(
            key: key, acoustic: acoustic, context: context, screen: screen, priority: "speculative")
        Task.detached(priority: .userInitiated) {
            let entry = await task.value
            guard !Task.isCancelled else { return }
            onComplete(key, entry)
        }
    }

    /// Cancels any in-flight speculative polish when the user resumes speaking, freeing the GPU
    /// immediately so a stale mid-word fragment never collides with the true end-of-utterance call.
    func cancelInFlightSpeculative() {
        guard !inFlight.isEmpty else { return }
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll(keepingCapacity: true)
    }

    /// Mid-speech GPU & draft-hint warmer: while the user is actively speaking a longer utterance,
    /// periodically runs a low-priority speculative polish on committed text (at most once per 1.5 s,
    /// only when >= 6 new words arrived and no other polish is already in flight).
    func warmMidSpeech(
        takeID: UInt64,
        committedText: String,
        context: TakePolishContext,
        screen: ScreenVocabulary?,
        screenVersion: Int
    ) {
        guard takeID == activeTakeID, context.localPolish, inFlight.isEmpty else { return }
        let words = committedText.split(whereSeparator: \.isWhitespace).count
        guard words >= DictationRewriter.minimumPolishWords, words >= lastWarmWords + 6 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastWarmAt >= 1.5 else { return }
        lastWarmAt = now
        lastWarmWords = words

        let key = PolishRequestKey(takeID: takeID, raw: committedText, context: context, screenVersion: screenVersion)
        if syncMemo.get(key) != nil || inFlight[key] != nil { return }
        _ = ensureTask(key: key, acoustic: [:], context: context, screen: screen, priority: "speculative")
    }

    /// Resolves the final key-up output for `key`:
    /// - Returns in 0 ms if speculation already computed `key`.
    /// - Joins the in-flight task if speculation is currently computing `key`.
    /// - Otherwise cancels any stale speculative tasks, runs immediately with `priority: "final"`
    ///   (preempting stale work in `yap-mlx`), and passes `lastDraftByTake[takeID]` as `draftHint`.
    func resolveFinal(
        key: PolishRequestKey,
        acoustic: [String: Float] = [:],
        context: TakePolishContext,
        screen: ScreenVocabulary?
    ) async -> SyncPolishMemo.Entry {
        if let cached = syncMemo.get(key) {
            return cached
        }
        if let existing = inFlight[key] {
            return await existing.value
        }
        cancelOtherSpeculativeTasks(keeping: key)
        let task = ensureTask(key: key, acoustic: acoustic, context: context, screen: screen, priority: "final")
        return await task.value
    }

    private func cancelOtherSpeculativeTasks(keeping key: PolishRequestKey) {
        for (otherKey, task) in inFlight where otherKey != key {
            task.cancel()
            inFlight.removeValue(forKey: otherKey)
        }
    }

    private func ensureTask(
        key: PolishRequestKey,
        acoustic: [String: Float],
        context: TakePolishContext,
        screen: ScreenVocabulary?,
        priority: String
    ) -> Task<SyncPolishMemo.Entry, Never> {
        if let existing = inFlight[key] {
            return existing
        }
        let nextSeq = (seqByTake[key.takeID] ?? 0) + 1
        seqByTake[key.takeID] = nextSeq
        let group = "take-\(key.takeID)"
        let draftHint = lastDraftByTake[key.takeID]
        let memo = syncMemo

        let task = Task<SyncPolishMemo.Entry, Never>(priority: .userInitiated) {
            let t0 = CFAbsoluteTimeGetCurrent()
            let output = await Dictation.finalizeDetailed(
                from: key.raw,
                format: context.format,
                localPolish: context.localPolish,
                screen: screen,
                bundleIdentifier: context.bundleIdentifier,
                inlineCode: context.inlineCode,
                learned: context.learned,
                acoustic: acoustic,
                itn: context.enableITN,
                voiceCommands: context.voiceCommands,
                llmPriority: priority,
                llmGroup: group,
                llmSeq: nextSeq,
                llmDraftHint: draftHint)
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
            let entry = SyncPolishMemo.Entry(output: output, elapsedMs: elapsedMs)
            if !Task.isCancelled {
                memo.store(entry, for: key)
            }
            self.recordCompletion(key: key, output: output, cancelled: Task.isCancelled)
            return entry
        }
        inFlight[key] = task
        return task
    }

    private func recordCompletion(key: PolishRequestKey, output: Dictation.Output, cancelled: Bool) {
        inFlight.removeValue(forKey: key)
        if !cancelled, key.takeID == activeTakeID, !output.text.isEmpty {
            lastDraftByTake[key.takeID] = output.text
        }
    }
}
