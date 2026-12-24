import Accelerate
import Foundation

// MARK: - Uncommitted Ambient audio

/// One contiguous run of 16 kHz audio that Ambient has captured but not yet committed.
struct LiveAudioTailChunk: Sendable {
    /// Nil until the episode's first slice commits and a session folder exists.
    var sessionId: String?
    var episodeCreatedAt: Date
    /// Episode-relative sample of `micSamples[0]`.
    var startSample: Int64
    var micSamples: [Float]
    var systemSamples: [Float]?
    /// The slice still being captured: its end moves with every peek.
    var isOpenSlice: Bool

    var episodeRelativeStartSeconds: Double { Double(startSample) / QuickRecapLiveTail.sampleRate }
    var durationSeconds: Double { Double(micSamples.count) / QuickRecapLiveTail.sampleRate }
    var episodeRelativeEndSeconds: Double { episodeRelativeStartSeconds + durationSeconds }
    var startDate: Date { episodeCreatedAt.addingTimeInterval(episodeRelativeStartSeconds) }
    var endDate: Date { episodeCreatedAt.addingTimeInterval(episodeRelativeEndSeconds) }
}

/// Everything between the last committed Ambient transcript and now, oldest chunk first.
/// `sessionId` and `episodeCreatedAt` describe the newest chunk's episode.
struct LiveAmbientAudioTail: Sendable {
    var sessionId: String?
    var episodeCreatedAt: Date
    var chunks: [LiveAudioTailChunk]

    var totalSeconds: Double { chunks.reduce(0) { $0 + $1.durationSeconds } }
}

struct QuickRecapLiveASRWord: Codable, Equatable, Sendable {
    var text: String
    /// Seconds from the start of the transcribed audio.
    var start: Double
    var end: Double
}

struct QuickRecapLiveASRResult: Equatable, Sendable {
    var text: String
    var words: [QuickRecapLiveASRWord] = []
}

// MARK: - Splitting, turns and merge (pure)

enum QuickRecapLiveTail {
    static let sampleRate: Double = 16_000
    /// Less speech than this in the whole tail is not worth a transcription pass.
    static let minimumNonSilentSeconds: Double = 1.5
    /// Pieces are cut on a fixed episode-clock grid, so the same audio yields the same pieces
    /// on every peek and their transcripts can be reused.
    static let pieceSeconds: Double = 45
    /// Each cut moves back to the quietest moment in this span before the grid line.
    static let cutLookbackSeconds: Double = 5
    static let minimumPieceSeconds: Double = 2
    static let silenceRMS: Float = 0.003

    /// How far back to ask Ambient for audio: the window plus two pieces. The piece cut short
    /// where the cap falls then ends before the window starts, so every piece that is actually
    /// transcribed sits on the grid and can be reused.
    static func tailSeconds(for window: QuickRecapWindow) -> Double {
        window.seconds + 2 * pieceSeconds
    }

    /// Seconds of 20 ms frames louder than the silence floor.
    static func nonSilentSeconds(_ samples: [Float]) -> Double {
        let frame = 320
        guard samples.count >= frame else { return 0 }
        var loud = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset + frame <= buffer.count {
                var rms: Float = 0
                vDSP_rmsqv(base + offset, 1, &rms, vDSP_Length(frame))
                if rms >= silenceRMS { loud += 1 }
                offset += frame
            }
        }
        return Double(loud * frame) / sampleRate
    }

    /// A slice of a chunk short enough for one ASR call.
    struct Piece: Sendable {
        var sessionId: String?
        var episodeCreatedAt: Date
        var startSample: Int64
        var mic: [Float]
        var system: [Float]?
        /// The last piece of the open slice: it is longer on the next peek.
        var isLiveEdge: Bool

        var startSeconds: Double { Double(startSample) / QuickRecapLiveTail.sampleRate }
        var durationSeconds: Double { Double(mic.count) / QuickRecapLiveTail.sampleRate }
        var endDate: Date { episodeCreatedAt.addingTimeInterval(startSeconds + durationSeconds) }
    }

    static func pieces(from chunk: LiveAudioTailChunk) -> [Piece] {
        let count = chunk.micSamples.count
        guard count > 0 else { return [] }
        let grid = Int64(pieceSeconds * sampleRate)
        let minimum = Int(minimumPieceSeconds * sampleRate)
        let end = chunk.startSample + Int64(count)

        var cuts: [Int] = []
        var line = (chunk.startSample / grid + 1) * grid
        while line < end {
            let cut = quietestCut(chunk.micSamples, before: Int(line - chunk.startSample))
            if cut - (cuts.last ?? 0) >= minimum { cuts.append(cut) }
            line += grid
        }
        if let last = cuts.last, count - last < minimum { cuts.removeLast() }

        let bounds = [0] + cuts + [count]
        return (0..<(bounds.count - 1)).map { i in
            let range = bounds[i]..<bounds[i + 1]
            return Piece(
                sessionId: chunk.sessionId,
                episodeCreatedAt: chunk.episodeCreatedAt,
                startSample: chunk.startSample + Int64(range.lowerBound),
                mic: Array(chunk.micSamples[range]),
                system: chunk.systemSamples.flatMap { $0.count == count ? Array($0[range]) : nil },
                isLiveEdge: chunk.isOpenSlice && i == bounds.count - 2)
        }
    }

    /// The middle of the quietest 100 ms frame in the lookback span ending at `boundary`.
    /// Frames are anchored at the boundary, so the answer does not depend on where the chunk starts.
    private static func quietestCut(_ samples: [Float], before boundary: Int) -> Int {
        let frame = 1_600
        let lookback = Int(cutLookbackSeconds * sampleRate)
        var best = boundary
        var bestEnergy = Float.greatestFiniteMagnitude
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var frameEnd = boundary
            while frameEnd - frame >= max(0, boundary - lookback) {
                var energy: Float = 0
                vDSP_measqv(base + (frameEnd - frame), 1, &energy, vDSP_Length(frame))
                if energy < bestEnergy {
                    bestEnergy = energy
                    best = frameEnd - frame / 2
                }
                frameEnd -= frame
            }
        }
        return best
    }

    /// Splits one piece's transcript into turns at pauses and sentence ends, timed on the wall
    /// clock. Whose they are nobody knows yet (`CatchUpTailAttribution`).
    static func turns(from result: QuickRecapLiveASRResult, piece: Piece, isFarEnd: Bool = false) -> [QuickRecapTurn] {
        let channelTag = isFarEnd ? "s" : "m"
        let duration = piece.durationSeconds
        var words = result.words.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if words.isEmpty {
            // No timings from this model: spread the words evenly over the piece.
            let tokens = result.text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !tokens.isEmpty else { return [] }
            let step = duration / Double(tokens.count)
            words = tokens.enumerated().map { i, token in
                QuickRecapLiveASRWord(text: token, start: Double(i) * step, end: Double(i + 1) * step)
            }
        }

        var groups: [[QuickRecapLiveASRWord]] = []
        var current: [QuickRecapLiveASRWord] = []
        for word in words {
            if let last = current.last, let first = current.first {
                let sentenceEnded = last.text.last.map { ".?!".contains($0) } ?? false
                let longEnough = current.count >= 12 || last.end - first.start >= 10
                if word.start - last.end >= 1.2 || (sentenceEnded && longEnough) || current.count >= 48 {
                    groups.append(current)
                    current = []
                }
            }
            current.append(word)
        }
        if !current.isEmpty { groups.append(current) }

        let episodeKey = Int64(piece.episodeCreatedAt.timeIntervalSince1970)
        return groups.enumerated().map { index, group in
            let start = min(duration, max(0, group[0].start))
            let end = min(duration, max(start, group[group.count - 1].end))
            let offset = piece.startSeconds + start
            return QuickRecapTurn(
                id: "live-\(episodeKey)-\(piece.startSample)-\(channelTag)\(index)",
                sessionId: piece.sessionId ?? "",
                isAmbient: true,
                isLiveMeeting: false,
                speakerLabel: YapCatchUpSpeaker.unidentifiedName,
                text: group.map(\.text).joined(separator: " "),
                timestamp: piece.episodeCreatedAt.addingTimeInterval(offset),
                endTimestamp: piece.episodeCreatedAt.addingTimeInterval(piece.startSeconds + end),
                sessionOffsetSeconds: offset,
                isLiveTail: true,
                isFarEnd: isFarEnd)
        }
    }

    /// The audio of one turn, from the channel it was heard on.
    static func samples(of turn: QuickRecapTurn, in piece: Piece) -> [Float] {
        let audio = turn.isFarEnd ? piece.system ?? [] : piece.mic
        let start = turn.sessionOffsetSeconds - piece.startSeconds
        let from = min(audio.count, max(0, Int(start * sampleRate)))
        let to = min(audio.count, max(from, Int((start + turn.endTimestamp.timeIntervalSince(turn.timestamp)) * sampleRate)))
        return Array(audio[from..<to])
    }

    /// How far the committed transcript of the open Ambient episode reaches.
    struct CommittedCoverage: Equatable, Sendable {
        var episodeCreatedAt: Date
        var end: Date
    }

    static func committedCoverage(from live: LiveAmbientRecapInput?) -> CommittedCoverage? {
        guard let doc = live?.activeDocument,
              let created = QuickRecapCollector.parseISO8601(doc.createdAt)
        else { return nil }
        return CommittedCoverage(
            episodeCreatedAt: created,
            end: created.addingTimeInterval(max(0, doc.metrics.durationSeconds)))
    }

    /// Adds the live turns to a snapshot of committed turns. Where both cover the same moment
    /// the committed (diarized) turn wins, so a slice that committed while the tail was being
    /// transcribed never shows up twice.
    static func merge(
        _ base: QuickRecapActivitySnapshot, liveTurns: [QuickRecapTurn], coverage: CommittedCoverage?
    ) -> QuickRecapActivitySnapshot {
        let upperSlack = base.collectedAt.addingTimeInterval(30)
        var committedEnd: [String: Date] = [:]
        for turn in base.turns where turn.isAmbient && !turn.sessionId.isEmpty {
            committedEnd[turn.sessionId] = max(committedEnd[turn.sessionId] ?? .distantPast, turn.endTimestamp)
        }
        var fresh = liveTurns.filter { turn in
            guard turn.endTimestamp >= base.windowStart, turn.timestamp <= upperSlack else { return false }
            let middle = turn.timestamp.addingTimeInterval(turn.endTimestamp.timeIntervalSince(turn.timestamp) / 2)
            if let coverage, middle <= coverage.end {
                let episodeStart = turn.timestamp.addingTimeInterval(-turn.sessionOffsetSeconds)
                if abs(episodeStart.timeIntervalSince(coverage.episodeCreatedAt)) < 1 { return false }
            }
            if let end = committedEnd[turn.sessionId], middle <= end { return false }
            return true
        }
        fresh = QuickRecapCollector.deduplicateAmbient(fresh, against: base.turns)
        guard !fresh.isEmpty else { return base }

        var merged = QuickRecapCollector.makeSnapshot(
            window: base.window,
            now: base.collectedAt,
            turns: QuickRecapCollector.sorted(base.turns + fresh),
            lockedAmbientCount: base.lockedAmbientSessionCount,
            ambientIsEnabled: base.ambientIsEnabled,
            activeMeetingSessionId: nil,
            meetingIsRecording: base.meetingIsRecording)
        merged.listenerNames = base.listenerNames
        return merged
    }
}

// MARK: - On-demand ASR with a short-lived cache

/// Transcribes the uncommitted Ambient tail when Quick Catch-Up asks for it, and compares its
/// voices with those already known: no diarization, mood or sound tagging. It holds no timer and
/// no model, so it costs nothing until the panel opens.
final class QuickRecapLiveTailTranscriber: @unchecked Sendable {
    /// Returns nil when ASR is unavailable right now (model loading, dictation in progress), which
    /// ends the pass. Throws when it could not read this one piece; the next is still tried.
    typealias ASR = @Sendable (_ samples16k: [Float]) async throws -> QuickRecapLiveASRResult?
    private enum Heard: Sendable { case words(QuickRecapLiveASRResult), nothing, busy }
    /// What each clip's voice sounded like, in the same order. Nil for one that says too little.
    typealias Voices = @Sendable (_ clips16k: [[Float]]) async -> [[Float]?]
    /// The people in People & Voices, and how sure to be of one.
    typealias Enrolled = @Sendable () -> (people: [SpeakerVoiceprintStore.Entry], sensitivity: SpeakerMatchSensitivity)

    /// The turns of a tail, and what became of it.
    struct Reading: Sendable {
        var turns: [QuickRecapTurn] = []
        var report = QuickRecapTailReport()
    }

    private struct CacheKey: Hashable {
        var episode: Int64
        var startSample: Int64
        var isSystem: Bool
    }

    private struct CacheEntry {
        var sampleCount: Int
        var result: QuickRecapLiveASRResult
        var cachedAt: Date
    }

    private let asr: ASR
    private let voices: Voices?
    private let enrolled: Enrolled
    private let cacheTTL: TimeInterval
    private let pieceTimeoutSeconds: Double
    private let totalBudgetSeconds: Double
    /// A cached live-edge piece is reused while the open slice has grown by less than this.
    private let liveEdgeSlackSamples = 32_000

    private let lock = NSLock()
    private var cache: [CacheKey: CacheEntry] = [:]
    /// By turn, and only as long as the transcript of its piece. Numbers that no voice can be made from.
    private var voiceCache: [String: [Float]] = [:]
    /// Goes up with every `clearCache`: what was begun before it is not kept.
    private var epoch = 0

    init(
        asr: @escaping ASR,
        voices: Voices? = nil,
        enrolled: @escaping Enrolled = { ([], .balanced) },
        cacheTTL: TimeInterval = 180,
        pieceTimeoutSeconds: Double = 10,
        totalBudgetSeconds: Double = 25
    ) {
        self.asr = asr
        self.voices = voices
        self.enrolled = enrolled
        self.cacheTTL = cacheTTL
        self.pieceTimeoutSeconds = pieceTimeoutSeconds
        self.totalBudgetSeconds = totalBudgetSeconds
    }

    /// Drops every cached transcript and voice (Forget, a lock, or anything else that must leave
    /// nothing behind).
    func clearCache() {
        lock.lock()
        cache.removeAll()
        voiceCache.removeAll()
        epoch += 1
        lock.unlock()
    }

    /// The snapshot for `window` including whatever Ambient has heard but not committed yet.
    /// The tail is read before the committed turns, so a slice that commits in between is
    /// covered twice (and deduplicated) rather than missed.
    ///
    /// - Parameters:
    ///   - budgetSeconds: how long recognizing the tail may take, when not as long as usual.
    ///   - onCommitted: given what is committed already, before the tail is recognized, so there is
    ///     something to read meanwhile.
    func snapshot(
        window: QuickRecapWindow,
        liveTail: @escaping @Sendable (_ maxTailSeconds: Double) -> LiveAmbientAudioTail?,
        collectCommitted: @Sendable () async -> (snapshot: QuickRecapActivitySnapshot, liveAmbient: LiveAmbientRecapInput?),
        onTranscribing: (@Sendable () -> Void)? = nil,
        onCommitted: (@Sendable (QuickRecapActivitySnapshot) -> Void)? = nil,
        budgetSeconds: Double? = nil,
        now: Date = Date()
    ) async -> QuickRecapActivitySnapshot {
        let windowStart = now.addingTimeInterval(-window.seconds)
        let tail = await Self.offMain { liveTail(QuickRecapLiveTail.tailSeconds(for: window)) }
        var reading = Reading()
        if let tail {
            var known: [CatchUpTailAttribution.Known] = []
            if onCommitted != nil || voices != nil {
                let early = await collectCommitted()
                known = CatchUpTailAttribution.known(in: early.liveAmbient?.activeDocument, shownAs: early.snapshot.turns)
                if !Task.isCancelled { onCommitted?(early.snapshot) }
            }
            reading = await read(
                tail, windowStart: windowStart, now: now, known: known, budgetSeconds: budgetSeconds, onTranscribing: onTranscribing)
        } else {
            // Muted, locked, off or silent: keep no transcript of audio we may no longer read.
            clearCache()
        }
        if Task.isCancelled {
            // The panel was dismissed or switched windows: nobody reads this result.
            return QuickRecapCollector.makeSnapshot(
                window: window, now: now, turns: [], lockedAmbientCount: 0, ambientIsEnabled: false,
                activeMeetingSessionId: nil, meetingIsRecording: false)
        }
        let committed = await collectCommitted()
        let coverage = QuickRecapLiveTail.committedCoverage(from: committed.liveAmbient)
        var snapshot = reading.turns.isEmpty
            ? committed.snapshot
            : QuickRecapLiveTail.merge(committed.snapshot, liveTurns: reading.turns, coverage: coverage)
        if tail == nil, committed.liveAmbient?.isTailWithheld == true, let coverage {
            // How long since the transcript ends. Some of it may have been silence.
            reading.report.missingSeconds = max(0, now.timeIntervalSince(max(coverage.end, windowStart)))
        }
        snapshot.tail = reading.report
        return snapshot
    }

    /// The turns `read` finds.
    func turns(
        for tail: LiveAmbientAudioTail, windowStart: Date, now: Date = Date(), onTranscribing: (@Sendable () -> Void)? = nil
    ) async -> [QuickRecapTurn] {
        await read(tail, windowStart: windowStart, now: now, onTranscribing: onTranscribing).turns
    }

    /// Live turns for the part of `tail` that ends after `windowStart`, oldest first. Pieces are
    /// transcribed newest first, so running out of time costs the oldest audio, not the freshest;
    /// how much it cost is in the report.
    func read(
        _ tail: LiveAmbientAudioTail,
        windowStart: Date,
        now: Date = Date(),
        known: [CatchUpTailAttribution.Known] = [],
        budgetSeconds: Double? = nil,
        onTranscribing: (@Sendable () -> Void)? = nil
    ) async -> Reading {
        let started = DispatchTime.now().uptimeNanoseconds
        let epoch = lock.withLock { self.epoch }
        let pieces = tail.chunks
            .flatMap(QuickRecapLiveTail.pieces(from:))
            .filter { $0.endDate >= windowStart }
        prune(keeping: pieces, now: now)

        let budget = min(budgetSeconds ?? totalBudgetSeconds, totalBudgetSeconds)
        let deadline = started + UInt64(max(0, budget) * 1_000_000_000)
        var announced = false
        var aborted = false
        func transcript(_ samples: [Float], piece: QuickRecapLiveTail.Piece, isSystem: Bool) async -> QuickRecapLiveASRResult? {
            let key = CacheKey(
                episode: Int64(piece.episodeCreatedAt.timeIntervalSince1970 * 1_000),
                startSample: piece.startSample, isSystem: isSystem)
            if let hit = cached(key, sampleCount: samples.count, isLiveEdge: piece.isLiveEdge, now: now) {
                return hit
            }
            guard QuickRecapLiveTail.nonSilentSeconds(samples) >= 0.3 else {
                return QuickRecapLiveASRResult(text: "")
            }
            guard !aborted, !Task.isCancelled, DispatchTime.now().uptimeNanoseconds < deadline else {
                aborted = true
                return nil
            }
            if !announced {
                announced = true
                onTranscribing?()
            }
            let asr = self.asr
            let heard = await Self.withTimeout(seconds: pieceTimeoutSeconds) { () async -> Heard? in
                do { return try await asr(samples).map { .words($0) } ?? .busy } catch { return .nothing }
            }
            let result: QuickRecapLiveASRResult
            switch heard {
            case .words(let words): result = words
            case .nothing: return nil
            case .busy, nil:
                aborted = true
                return nil
            }
            store(key, CacheEntry(sampleCount: samples.count, result: result, cachedAt: now), epoch: epoch)
            return result
        }

        var turns: [QuickRecapTurn] = []
        var clips: [(turn: String, samples: [Float], isLiveEdge: Bool)] = []
        var report = QuickRecapTailReport()
        for piece in pieces.reversed() {
            report.seconds += piece.durationSeconds
            var far: [QuickRecapTurn] = []
            var isMissing = false
            if let system = piece.system {
                if let result = await transcript(system, piece: piece, isSystem: true) {
                    far = QuickRecapLiveTail.turns(from: result, piece: piece, isFarEnd: true)
                } else {
                    isMissing = true
                }
            }
            var near: [QuickRecapTurn] = []
            if let result = await transcript(piece.mic, piece: piece, isSystem: false) {
                // The microphone hears whoever is in the room. Speakers bleeding into it would
                // repeat the far end word for word.
                near = QuickRecapCollector.deduplicateAmbient(QuickRecapLiveTail.turns(from: result, piece: piece), against: far)
            } else {
                isMissing = true
            }
            if isMissing { report.missingSeconds += piece.durationSeconds }
            for turn in near + far where turn.endTimestamp.timeIntervalSince(turn.timestamp) >= CatchUpTailAttribution.minimumSeconds {
                clips.append((turn.id, QuickRecapLiveTail.samples(of: turn, in: piece), piece.isLiveEdge))
            }
            turns += near + far
        }
        guard !Task.isCancelled else { return Reading() }
        turns = QuickRecapCollector.sorted(turns)
        if !turns.isEmpty, voices != nil {
            // Told apart in what is left of the time, or left unidentified.
            let left = max(1.5, Double(Int64(deadline) - Int64(DispatchTime.now().uptimeNanoseconds)) / 1_000_000_000)
            let heard = await listen(to: clips, within: min(left, 6), epoch: epoch)
            guard !Task.isCancelled else { return Reading() }
            let (people, sensitivity) = enrolled()
            let named = CatchUpTailAttribution.attributed(
                turns, voices: heard, enrolled: people, known: known, sensitivity: sensitivity)
            turns = named.turns
            report.voicesMatched = named.matched
            report.voicesUnmatched = named.unmatched
        }
        report.milliseconds = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        return Reading(turns: turns, report: report)
    }

    /// The voice of each clip by its turn, measured once.
    private func listen(
        to clips: [(turn: String, samples: [Float], isLiveEdge: Bool)], within seconds: Double, epoch: Int
    ) async -> [String: [Float]] {
        guard let voices else { return [:] }
        var heard = lock.withLock { voiceCache }
        heard = heard.filter { entry in clips.contains { $0.turn == entry.key } }
        let fresh = clips.filter { heard[$0.turn] == nil && QuickRecapLiveTail.nonSilentSeconds($0.samples) >= 1 }
        guard !fresh.isEmpty else { return heard }
        let samples = fresh.map(\.samples)
        guard let found = await Self.withTimeout(seconds: seconds, { await voices(samples) }), found.count == fresh.count else { return heard }
        for (clip, voice) in zip(fresh, found) {
            guard let voice, !voice.isEmpty else { continue }
            heard[clip.turn] = voice
            // At the live edge the same turn is a longer one the next time.
            if !clip.isLiveEdge {
                lock.withLock { if self.epoch == epoch { voiceCache[clip.turn] = voice } }
            }
        }
        return heard
    }

    // MARK: Cache

    private func cached(_ key: CacheKey, sampleCount: Int, isLiveEdge: Bool, now: Date) -> QuickRecapLiveASRResult? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[key], now.timeIntervalSince(entry.cachedAt) <= cacheTTL else { return nil }
        let grown = sampleCount - entry.sampleCount
        guard grown == 0 || (isLiveEdge && grown > 0 && grown <= liveEdgeSlackSamples) else { return nil }
        return entry.result
    }

    private func store(_ key: CacheKey, _ entry: CacheEntry, epoch asked: Int) {
        lock.lock()
        if epoch == asked { cache[key] = entry }
        lock.unlock()
    }

    /// Keeps only fresh entries for audio that is still uncommitted, so text for audio that was
    /// committed, forgotten or aged out of the window does not linger.
    private func prune(keeping pieces: [QuickRecapLiveTail.Piece], now: Date) {
        var live = Set<CacheKey>()
        for piece in pieces {
            let episode = Int64(piece.episodeCreatedAt.timeIntervalSince1970 * 1_000)
            live.insert(CacheKey(episode: episode, startSample: piece.startSample, isSystem: false))
            live.insert(CacheKey(episode: episode, startSample: piece.startSample, isSystem: true))
        }
        lock.lock()
        cache = cache.filter { live.contains($0.key) && now.timeIntervalSince($0.value.cachedAt) <= cacheTTL }
        let ids = pieces.map { "live-\(Int64($0.episodeCreatedAt.timeIntervalSince1970))-\($0.startSample)-" }
        voiceCache = voiceCache.filter { entry in ids.contains { entry.key.hasPrefix($0) } }
        lock.unlock()
    }

    // MARK: Helpers

    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    /// Resumes exactly once: with the operation's value, or nil on timeout or cancellation.
    private final class Race<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        private var finished = false
        private var tasks: [Task<Void, Never>] = []

        func install(_ continuation: CheckedContinuation<T?, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func track(_ task: Task<Void, Never>) {
            lock.lock()
            let done = finished
            if !done { tasks.append(task) }
            lock.unlock()
            if done { task.cancel() }
        }

        func finish(_ value: T?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let pending = continuation
            let running = tasks
            continuation = nil
            tasks = []
            lock.unlock()
            running.forEach { $0.cancel() }
            pending?.resume(returning: value)
        }
    }

    /// An inference that overruns cannot be interrupted, but the caller stops waiting for it.
    private static func withTimeout<T: Sendable>(
        seconds: Double, _ operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        let race = Race<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                race.install(continuation)
                race.track(Task { race.finish(await operation()) })
                race.track(Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                    if !Task.isCancelled { race.finish(nil) }
                })
            }
        } onCancel: {
            race.finish(nil)
        }
    }
}
