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
/// One unit of `Dictation.finalizeDetailed` work, so tests can inject a slow/fast finalizer.
struct PolishWork: Sendable {
    let raw: String
    let context: TakePolishContext
    let screen: ScreenVocabulary?
    let acoustic: [String: Float]
    /// `false` = deterministic formatting only (the key-up fallback).
    let localPolish: Bool
    let priority: String?
    let group: String?
    let seq: Int?
    let draftHint: String?
}

/// Outcome of a deadline-bounded key-up resolve.
enum KeyUpPolishResolution: Sendable {
    /// Polish (or deterministic formatting when polish is off) was ready within the deadline.
    case ready(SyncPolishMemo.Entry)
    /// Polish missed the deadline: deliver the deterministic `fallback` now; `late` completes with
    /// the polished output so the caller may patch it in if the field is provably untouched.
    case deadlineFallback(fallback: SyncPolishMemo.Entry, late: Task<SyncPolishMemo.Entry, Never>)

    var deliveredEntry: SyncPolishMemo.Entry {
        switch self {
        case .ready(let entry): return entry
        case .deadlineFallback(let fallback, _): return fallback
        }
    }
}

/// Resumes a continuation exactly once from whichever racer finishes first.
private final class FirstResumeBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}

actor SpeculativePolisher {
    typealias Finalizer = @Sendable (PolishWork) async -> Dictation.Output

    /// Key-up budget for a polish that is not already memoized. Past this, deterministic
    /// formatting ships immediately (~0 ms extra) instead of blocking paste for 260–500 ms.
    static let keyUpPolishDeadlineMs = 30

    /// Extended key-up budget when the take will immediately send/submit (e.g. trailing
    /// `"send message"` voice command or auto-send app): once Return fires, a late-polish
    /// patch can never fix the already-sent message, so wait briefly for in-flight polish first.
    static let sendKeyUpPolishDeadlineMs = 300

    /// Returns the key-up polish wait budget in milliseconds (`300` ms when Return/send will
    /// fire immediately; `30` ms for normal non-send dictations with async late-polish patching).
    nonisolated static func polishKeyUpDeadlineMs(willPressReturn: Bool) -> Int {
        willPressReturn ? sendKeyUpPolishDeadlineMs : keyUpPolishDeadlineMs
    }

    /// Evaluates before calling `resolveFinalWithDeadline` whether the take will immediately
    /// execute a send/submit/key action (e.g. trailing `"send message"` or auto-send app),
    /// preventing late-polish patching after delivery.
    nonisolated static func willPressReturnBeforePolish(
        raw: String,
        format: Bool,
        voiceCommands: [VoiceCommandRule],
        autoSendsReturn: Bool,
        suppressPostActions: Bool = false
    ) -> Bool {
        guard !suppressPostActions else { return false }
        if autoSendsReturn { return true }
        guard !voiceCommands.isEmpty else { return false }
        if let matched = VoiceCommandMatcher.match(in: raw, rules: voiceCommands),
           matched.rule.action != .hook
        {
            return true
        }
        if format {
            let formatted = Formatter.format(raw)
            if let matched = VoiceCommandMatcher.match(in: formatted, rules: voiceCommands),
               matched.rule.action != .hook
            {
                return true
            }
        }
        return false
    }

    static let liveFinalizer: Finalizer = { work in
        await Dictation.finalizeDetailed(
            from: work.raw,
            format: work.context.format,
            localPolish: work.localPolish,
            screen: work.screen,
            bundleIdentifier: work.context.bundleIdentifier,
            inlineCode: work.context.inlineCode,
            learned: work.context.learned,
            acoustic: work.acoustic,
            itn: work.context.enableITN,
            voiceCommands: work.context.voiceCommands,
            llmPriority: work.priority,
            llmGroup: work.group,
            llmSeq: work.seq,
            llmDraftHint: work.draftHint)
    }

    private let finalizer: Finalizer
    private let syncMemo = SyncPolishMemo()
    private var activeTakeID: UInt64 = 0
    private var seqByTake: [UInt64: Int] = [:]
    private var inFlight: [PolishRequestKey: Task<SyncPolishMemo.Entry, Never>] = [:]
    private var latestSpeculativeKey: PolishRequestKey?
    private var lastDraftByTake: [UInt64: String] = [:]
    private var lastWarmAt: TimeInterval = 0
    private var lastWarmWords: Int = 0

    init(finalizer: @escaping Finalizer = SpeculativePolisher.liveFinalizer) {
        self.finalizer = finalizer
    }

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

    /// Key-up resolve with a hard deadline (P0 latency guard).
    ///
    /// - Memoized polish → `.ready` in 0 ms.
    /// - Polish off → deterministic formatting, `.ready` (no LLM, nothing to wait for).
    /// - Otherwise joins/starts the `.final` polish and races it against `deadlineMs`. When the
    ///   polish misses, returns `.deadlineFallback` with the deterministic formatting (computed in
    ///   parallel from the start) and the still-running polish task for an optional late patch.
    func resolveFinalWithDeadline(
        key: PolishRequestKey,
        acoustic: [String: Float] = [:],
        context: TakePolishContext,
        screen: ScreenVocabulary?,
        deadlineMs: Int = SpeculativePolisher.keyUpPolishDeadlineMs
    ) async -> KeyUpPolishResolution {
        if let cached = syncMemo.get(key) {
            return .ready(cached)
        }
        guard context.localPolish else {
            return .ready(await resolveFinal(key: key, acoustic: acoustic, context: context, screen: screen))
        }

        let polishTask: Task<SyncPolishMemo.Entry, Never>
        if let existing = inFlight[key] {
            polishTask = existing
        } else {
            cancelOtherSpeculativeTasks(keeping: key)
            polishTask = ensureTask(key: key, acoustic: acoustic, context: context, screen: screen, priority: "final")
        }

        let finalizer = self.finalizer
        let deterministicTask = Task<SyncPolishMemo.Entry, Never>(priority: .userInitiated) {
            let t0 = CFAbsoluteTimeGetCurrent()
            let output = await finalizer(PolishWork(
                raw: key.raw, context: context, screen: screen, acoustic: acoustic,
                localPolish: false, priority: nil, group: nil, seq: nil, draftHint: nil))
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
            return SyncPolishMemo.Entry(output: output, elapsedMs: elapsedMs)
        }

        if let polished = await Self.value(of: polishTask, within: max(0, deadlineMs)) {
            deterministicTask.cancel()
            return .ready(polished)
        }
        let fallback = await deterministicTask.value
        // Polish may have landed while deterministic formatting finished; prefer it if so.
        if let cached = syncMemo.get(key) {
            return .ready(cached)
        }
        return .deadlineFallback(fallback: fallback, late: polishTask)
    }

    /// Awaits `task` for at most `milliseconds`, returning `nil` on timeout without cancelling it.
    nonisolated static func value<T: Sendable>(of task: Task<T, Never>, within milliseconds: Int) async -> T? {
        await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let box = FirstResumeBox<T?>(cont)
            Task.detached(priority: .userInitiated) {
                box.resume(await task.value)
            }
            DispatchQueue.global(qos: .userInteractive).asyncAfter(
                deadline: .now() + .milliseconds(milliseconds)
            ) {
                box.resume(nil)
            }
        }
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
        let finalizer = self.finalizer

        let task = Task<SyncPolishMemo.Entry, Never>(priority: .userInitiated) {
            let t0 = CFAbsoluteTimeGetCurrent()
            let output = await finalizer(PolishWork(
                raw: key.raw, context: context, screen: screen, acoustic: acoustic,
                localPolish: context.localPolish, priority: priority, group: group,
                seq: nextSeq, draftHint: draftHint))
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

/// Decides whether a polish that missed the key-up deadline may be patched into the field
/// after the deterministic text already landed. Conservative by design: any doubt → skip.
enum LatePolishPatcher {
    enum Decision: Equatable {
        case apply(KeyUpPatch)
        case skip(String)
    }

    /// Whether a late-polish patch may be scheduled after delivery. Never schedule once Return /
    /// a post-paste key action has fired (`sent == true` or `postAction != nil`).
    static func shouldSchedule(postAction: PostPasteAction?, sent: Bool) -> Bool {
        !sent && postAction == nil
    }

    /// - Parameters:
    ///   - delivered: exact text that was inserted (paste text incl. any trailing space).
    ///   - polished: the late polish resolved through the same delivery payload rules.
    ///   - fieldTextBeforeCaret: AX text immediately before the caret, `nil` if unreadable.
    ///   - selectionLength: AX selected range length (a non-empty selection means the user acted).
    static func decide(
        delivered: String,
        polished: String,
        sameTake: Bool,
        sameFocus: Bool,
        postActionRan: Bool,
        fieldTextBeforeCaret: String?,
        selectionLength: Int
    ) -> Decision {
        guard sameTake else { return .skip("new take started") }
        guard !postActionRan else { return .skip("post-paste action ran") }
        guard sameFocus else { return .skip("focus moved") }
        guard !delivered.isEmpty, !polished.isEmpty else { return .skip("empty text") }
        guard delivered != polished else { return .skip("polish unchanged") }
        guard let before = fieldTextBeforeCaret else { return .skip("field unreadable") }
        guard selectionLength == 0 else { return .skip("selection active") }
        guard before.hasSuffix(delivered) else { return .skip("field edited or caret moved") }
        let patch = KeyUpSuffixDiff.compute(alreadyTyped: delivered, finalText: polished)
        guard !patch.preservedEarlyParagraph else { return .skip("diff too large") }
        guard patch.backspaceCount > 0 || !patch.textToInsert.isEmpty else { return .skip("no-op patch") }
        return .apply(patch)
    }
}
