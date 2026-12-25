import Foundation

// The real things behind `PhoneSyncParityHost`: the isolator, SenseVoice, the meeting generators,
// the archive, FLUX.2 and the hook engine this Mac already runs. No model is ever downloaded for
// an iPhone: one that is not on disk is `unavailable`, and the iPhone does the work itself.

extension PhoneSyncParityHost {
    /// - Parameters:
    ///   - gate: read afresh for every request, and again before every answer.
    ///   - compute: the engine's own compute host, for the recognizer and for whether this Mac is
    ///     dictating.
    ///   - allowedHookEvents: what the owner of this Mac lets an iPhone fire.
    static func live(
        gate: @escaping () async -> PhoneSyncParityGate,
        compute: PhoneSyncComputeHost,
        hookEngine: HookEngine,
        allowedHookEvents: @escaping () async -> Set<PhoneSyncHookEvent>,
        meetingsRoot root: URL = MeetingStore.rootDirectory
    ) -> PhoneSyncParityHost {
        var host = PhoneSyncParityHost()
        host.gate = gate
        host.isDictating = { await MainActor.run { compute.isInteractiveDictationActive() } }
        host.isolateVoice = { try await PhoneSyncParityLive.isolate($0) }
        host.transcribe = { samples in
            try await compute.transcribe(PhoneSyncTranscribeJob(samples: samples, options: .recognizeOnly)).rawText
        }
        host.analyzeMood = { try await PhoneSyncParityLive.mood($0) }
        host.intel = PhoneSyncParityLive.intel
        host.search = PhoneSyncParityLive.searchers(root: root)
        host.updateVoiceprints = { peer, merge in
            // No receipt, no change: the iPhone is told it did not work, and tries again.
            try PhoneSyncVoiceprintLedger(root: root).update(from: peer, saving: { old, new, save in
                // Told apart by name here: the merge is not handed the iPhone's identifier.
                try SyncProvenanceLedger.forMeetings(root).record(
                    peer: SyncPeer(id: "iphone:\(peer)", name: peer, kind: .iPhone),
                    items: SyncLedgerDiff.people(from: old, to: new),
                    direction: .bidirectional, protocolVersion: PhoneSyncProtocol.version, applying: save)
            }, merge)
        }
        host.renderCover = { try await PhoneSyncParityLive.render($0) }
        host.allowedHookEvents = allowedHookEvents
        host.fireHook = { PhoneSyncParityLive.fire($0, on: hookEngine) }
        host.panels = PhoneSyncParityLive.panels(root: root)
        return host
    }
}

enum PhoneSyncParityLive {
    // MARK: Audio

    /// The recording as 16 kHz samples, every one of them a number. A float file can hold NaN and
    /// infinity, and a model given one returns nothing but: such a file is `invalid`.
    static func samples(
        of audio: PhoneSyncParityAudio, maxSeconds: TimeInterval = PhoneSyncAudioDecoder.maxSeconds
    ) throws -> [Float] {
        let samples = try PhoneSyncAudioDecoder.file(
            audio.data, pathExtension: audio.format.rawValue, directory: FileManager.default.temporaryDirectory,
            maxSeconds: maxSeconds)
        guard samples.allSatisfy(\.isFinite) else { throw PhoneSyncParityFailure.invalid }
        return samples
    }

    /// The recording is read before the model is looked for, so a broken one is `invalid` on every
    /// Mac, and never `unavailable` on some.
    static func isolate(_ audio: PhoneSyncParityAudio) async throws -> PhoneSyncIsolatedVoice {
        let samples = try samples(of: audio, maxSeconds: maxMeetingSeconds)
        guard MeetingVoiceIsolator.isModelCached else { throw PhoneSyncParityFailure.unavailable }
        // An hour of it takes a while: a dictation that starts on this Mac stops it.
        let clean = try await MeetingVoiceIsolator.shared.enhanceSamples(samples, stopsWhenCancelled: true)
        try Task.checkCancellation()
        guard clean.allSatisfy(\.isFinite) else { throw PhoneSyncParityFailure.unavailable }
        return PhoneSyncIsolatedVoice(
            audio: try m4a(clean), format: .m4a, samples: clean,
            audioSeconds: Double(clean.count) / PhoneSyncAudioDecoder.sampleRate,
            snrBeforeDb: PhoneSyncVoiceIsolation.estimatedSNR(samples),
            snrAfterDb: PhoneSyncVoiceIsolation.estimatedSNR(clean))
    }

    /// A folder only this user can read, gone again when `work` is done.
    private static func withPrivateFolder<Value>(_ work: (URL) async throws -> Value) async throws -> Value {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await work(folder)
    }

    private static func m4a(_ samples: [Float]) throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yap-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("voices.m4a")
        guard MeetingStorageTier.writeCompactAAC(samples16k: samples, to: file) else {
            throw PhoneSyncParityFailure.unavailable
        }
        return try Data(contentsOf: file)
    }

    /// The longest meeting that is decoded, for its voices or its mood: an hour is 230 MB of
    /// samples. A dictation's limit (`PhoneSyncAudioDecoder.maxSeconds`) is ten minutes.
    static let maxMeetingSeconds: TimeInterval = 60 * 60

    static func mood(_ job: PhoneSyncMoodJob) async throws -> [PhoneSyncMoodRibbonPoint] {
        let samples = try samples(of: job.audio, maxSeconds: maxMeetingSeconds)
        guard MeetingEmotionAnalyzer.isModelCached else { throw PhoneSyncParityFailure.unavailable }
        let segments = job.turns.map {
            MeetingSegment(speakerId: "S1", start: $0.start, end: $0.end, text: "", channel: .mic)
        }
        // Off the Neural Engine, which a dictation on this Mac needs, and a few turns at a time, so
        // a dictation that starts stops this within seconds.
        var tagged: [MeetingSegment] = []
        for start in stride(from: 0, to: segments.count, by: 20) {
            try Task.checkCancellation()
            tagged += await MeetingEmotionAnalyzer.offANE.annotate(
                segments: Array(segments[start..<min(segments.count, start + 20)]), mic: samples, sys: [])
        }
        try Task.checkCancellation()
        return tagged.compactMap { segment in
            guard let tone = segment.parsedEmotion else { return nil }
            let first = min(samples.count, Int(segment.start * PhoneSyncAudioDecoder.sampleRate))
            let last = min(samples.count, Int(segment.end * PhoneSyncAudioDecoder.sampleRate))
            var sum = 0.0
            for sample in samples[first..<last] { sum += Double(sample) * Double(sample) }
            return PhoneSyncMoodRibbon.point(
                at: (segment.start + segment.end) / 2, tone: tone, confidence: Double(segment.emotionScore ?? 0),
                loudness: last > first ? (sum / Double(last - first)).squareRoot() : 0)
        }
    }

    // MARK: Meetings

    /// The iPhone's meeting as this Mac's generators read one. It is never written down here.
    static func document(_ meeting: PhoneSyncIntelMeeting) -> MeetingTranscriptDocument {
        var ids: [String: String] = [:]
        var speakers: [MeetingSpeaker] = []
        let segments = meeting.turns.map { turn -> MeetingSegment in
            let id = ids[turn.speaker] ?? "S\(ids.count + 1)"
            if ids[turn.speaker] == nil {
                ids[turn.speaker] = id
                speakers.append(MeetingSpeaker(id: id, displayName: turn.speaker))
            }
            return MeetingSegment(
                id: turn.id, speakerId: id, speakerLabel: turn.speaker, start: turn.start, end: turn.end, text: turn.text)
        }
        return MeetingTranscriptDocument(
            id: meeting.id, title: meeting.title ?? "Meeting",
            createdAt: ISO8601DateFormatter().string(from: meeting.startedAt), speakers: speakers, segments: segments)
    }

    private static func requireLLM() throws {
        guard SpeechRewriter.isEngineAvailable, SpeechRewriter.isModelCachedOnDisk else {
            throw PhoneSyncParityFailure.unavailable
        }
    }

    static var intel: PhoneSyncIntelGenerators {
        PhoneSyncIntelGenerators(
            brief: { meeting in
                try requireLLM()
                return await MeetingBriefGenerator.generate(for: document(meeting), notes: "", keepServerWarm: true)
            },
            recap: { await recap($0) },
            title: { meeting in
                try requireLLM()
                return await MeetingTitleGenerator.generate(for: document(meeting))
            },
            moments: { meeting in
                let segments = MeetingStore.momentContextSegments(from: document(meeting))
                var moments: [PhoneSyncIntelMoment] = []
                for mark in meeting.marks {
                    try Task.checkCancellation()
                    let context = MeetingStore.extractContextWindow(timestamp: mark, from: segments)
                    guard !context.quote.isEmpty else { continue }
                    var note: String?
                    if SpeechRewriter.isModelCachedOnDisk {
                        note = await MeetingMomentSummarizer.summarize(quote: context.quote, startServerIfNeeded: true)
                    }
                    moments.append(PhoneSyncIntelMoment(offsetSeconds: mark, note: note ?? context.quote))
                }
                return moments
            },
            clean: { turns in
                // Without the names of the people whose voices this Mac knows: this answers while the
                // Ambient Vault is locked too, and those stay here.
                let context = MeetingVocabularyContext.from(
                    config: Config.load(), learned: LearnedStore.load(), enrolledSpeakers: [])
                return turns.map { turn in
                    var turn = turn
                    turn.text = MeetingVocabularyCorrector.correctText(turn.text, context: context)
                    return turn
                }
            })
    }

    /// The last fifteen minutes, by the same summarizer as Quick Catch-Up. Without a language
    /// model it picks sentences out instead, so this always has an answer.
    static func recap(_ meeting: PhoneSyncIntelMeeting) async -> [String] {
        let window = QuickRecapWindow.fifteen
        let end = meeting.turns.map(\.end).max() ?? 0
        let turns = meeting.turns.filter { $0.end >= end - window.seconds }.map { turn in
            QuickRecapTurn(
                id: turn.id, sessionId: meeting.id, isAmbient: false, isLiveMeeting: false, speakerLabel: turn.speaker,
                text: turn.text, timestamp: meeting.startedAt.addingTimeInterval(turn.start),
                endTimestamp: meeting.startedAt.addingTimeInterval(turn.end), sessionOffsetSeconds: turn.start)
        }
        let snapshot = QuickRecapCollector.makeSnapshot(
            window: window, now: meeting.startedAt.addingTimeInterval(end), turns: turns, lockedAmbientCount: 0,
            ambientIsEnabled: false, activeMeetingSessionId: nil, meetingIsRecording: false)
        let summarizer = QuickRecapSummarizer(localComplete: PhoneSyncRemoteRecapEngine.localComplete)
        guard case .ready(let summary) = await summarizer.summarize(
            snapshot, allowCache: false, timeout: PhoneSyncRemoteRecapEngine.answerSeconds
        ).state else { return [] }
        return summary.bullets
    }

    // MARK: The archive

    /// The sessions on this Mac, read through folders that are held open. No link is ever followed:
    /// not in place of the archive, of a session or of a file in one. What was checked is what is
    /// read, whatever is moved into its place meanwhile. `MeetingStore` reads by path, and would
    /// follow a link out of the archive.
    final class Archive {
        /// Bigger than any session writes. A bigger file is not read.
        static let maxFileBytes = 16 * 1024 * 1024

        private let root: URL
        private let descriptor: Int32

        /// Nil when there is no archive, or something else is in its place.
        init?(root: URL) {
            descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            self.root = root
        }

        deinit { if descriptor >= 0 { close(descriptor) } }

        /// The names of the session folders, the last changed first: saving a moment or pinning a
        /// session changes its folder. Only names and dates are read here.
        func newest(_ limit: Int = .max) -> [String] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            let dated = names.compactMap { name -> (name: String, seconds: Int, nanoseconds: Int)? in
                var info = stat()
                guard !name.hasPrefix("."), fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFDIR
                else { return nil }
                return (name, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
            }
            return dated.sorted { ($0.seconds, $0.nanoseconds) > ($1.seconds, $1.nanoseconds) }
                .prefix(max(0, limit)).map(\.name)
        }

        /// Nil unless it is a real folder of the archive, and not in the vault.
        func session(_ name: String) -> Session? {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else { return nil }
            let folder = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { return nil }
            let session = Session(descriptor: folder)
            return session.has(AmbientVault.envelopeFileName) ? nil : session
        }
    }

    final class Session {
        private let descriptor: Int32

        fileprivate init(descriptor: Int32) { self.descriptor = descriptor }

        deinit { close(descriptor) }

        /// Whether anything at all goes by that name, a link to nowhere too. Yes when in doubt.
        func has(_ name: String) -> Bool {
            var info = stat()
            return fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT
        }

        /// What a file holds, or nil unless it is a regular file of no more than `limit` bytes.
        func read<Value: Decodable>(_ type: Value.Type, _ name: String, limit: Int = Archive.maxFileBytes) -> Value? {
            let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= limit,
                  let data = try? handle.read(upToCount: Int(info.st_size))
            else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }

        /// The summary of a finished session that is not in the vault.
        func summary(limit: Int = Archive.maxFileBytes) -> MeetingSessionRecord? {
            guard let record = read(MeetingSessionRecord.self, "summary.json", limit: limit), !record.isEncrypted,
                  record.status == .completed
            else { return nil }
            return record
        }

        func transcript(limit: Int = Archive.maxFileBytes) -> MeetingTranscriptDocument? {
            read(MeetingTranscriptDocument.self, "transcript.json", limit: limit)
        }
    }

    static func searchers(root: URL) -> PhoneSyncArchiveSearchers {
        PhoneSyncArchiveSearchers(
            ambient: { try searchAmbient($0, root: root) },
            meetings: { searchMeetings($0, root: root) },
            saved: { searchSaved($0, root: root) },
            web: { text in
                // `search` sends nothing but a plain factual question, and refuses private words.
                guard let question = AmbientSearchPrompt.question(text),
                      let answer = await AmbientWebAnswer.search(question, summarize: false)
                else { return nil }
                return PhoneSyncWebAnswer(
                    title: answer.source.title, passage: answer.source.passage, url: answer.source.url.absoluteString)
            })
    }

    /// The words of a query worth looking for, and how well a text matches them.
    struct Terms {
        let phrase: String
        let words: [String]

        init(_ query: String) {
            let all = AmbientLiveSearch.words(query)
            phrase = all.joined(separator: " ")
            let long = all.filter { $0.count >= 3 }
            words = Array(Set(long.isEmpty ? all : long)).sorted()
        }

        /// 0...1. The whole phrase is a certain match, all of the words a good one.
        func score(_ text: String) -> Double {
            guard !words.isEmpty else { return 0 }
            let spoken = AmbientLiveSearch.words(text)
            if (" " + spoken.joined(separator: " ") + " ").contains(" " + phrase + " ") { return 1 }
            let found = words.filter { word in spoken.contains { $0.hasPrefix(word) } }.count
            return 0.8 * Double(found) / Double(words.count)
        }
    }

    static let minimumScore = 0.4
    static let maxHitsPerSession = 3

    /// Said in Ambient. The rules of `AmbientSearch`, which reads by path and would follow a link:
    /// nothing muted, unfinished or said while Ambient was paused, at the times it is shown at.
    static func searchAmbient(_ query: PhoneSyncSearchQuery, root: URL) throws -> [PhoneSyncSearchHit] {
        let terms = Terms(query.text)
        guard !terms.words.isEmpty, let archive = Archive(root: root) else { return [] }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var best = BestHits(limit: query.limit + 1)
        for id in archive.newest() {
            try Task.checkCancellation()
            guard let session = archive.session(id) else { continue }
            let record = session.summary()
            // A session need not have a summary yet. One that is there and does not read is a no.
            guard record?.isAmbient ?? !session.has("summary.json") else { continue }
            if let record, let start = record.createdDate {
                if let to = query.to, start > to { continue }
                let end = max(
                    start.addingTimeInterval(record.durationSeconds),
                    record.endedAt.flatMap(PageLoading.parseISO8601Date) ?? start)
                if let from = query.from, end > start, end < from { continue }
            }
            guard let doc = session.transcript(), doc.isAmbient, doc.id == id, doc.status == .completed,
                  let start = PageLoading.parseISO8601Date(doc.createdAt) ?? fractional.date(from: doc.createdAt)
            else { continue }
            let clock = AmbientMomentClock(doc: doc, fallbackDuration: doc.metrics.durationSeconds)
            for segment in doc.segments where !segment.isPeerMuted && !segment.isProvisional && !segment.text.isEmpty {
                let offset = clock.display(segment.start), date = start.addingTimeInterval(offset)
                guard query.covers(date), !doc.pauseEvents.contains(where: {
                    segment.end > $0.pausedAtSessionSeconds && segment.start < ($0.resumedAtSessionSeconds ?? .infinity)
                }) else { continue }
                let score = terms.score(segment.text)
                guard score >= minimumScore else { continue }
                best.add(PhoneSyncSearchHit(
                    momentID: "\(id)#\(segment.id)", sessionID: id, source: .ambient, title: record?.title ?? "Ambient",
                    snippet: segment.text, timestamp: date.timeIntervalSince1970, offsetSeconds: offset, score: score))
            }
        }
        // Forgotten or sealed while the rest was read: not in the answer either.
        return best.ranked.filter { archive.session($0.sessionID) != nil }
    }

    static func searchMeetings(
        _ query: PhoneSyncSearchQuery, root: URL, index: MeetingSearchIndex = .shared
    ) -> [PhoneSyncSearchHit] {
        let terms = Terms(query.text)
        guard let archive = Archive(root: root) else { return [] }
        return index.search(query: query.text, limit: 100).flatMap { id -> [PhoneSyncSearchHit] in
            guard !Task.isCancelled, let session = archive.session(id), let record = session.summary(), !record.isAmbient,
                  let doc = session.transcript()
            else { return [] }
            var turns = Int.max
            return spoken(in: doc, record: record, terms: terms, query: query, source: .meeting, turns: &turns)
        }
    }

    /// The most one search of the saved archive may read, however much is saved. Each count is
    /// what is left of it.
    struct ScanBudget: Equatable {
        /// Session summaries read.
        var sessions = 2_000
        var moments = 5_000
        /// Transcripts of pinned sessions read, and the turns in them compared.
        var transcripts = 100
        var turns = 50_000
        /// A bigger file than this is not opened.
        var maxFileBytes = Archive.maxFileBytes
    }

    /// The best hits so far, never more than twice `limit` of them.
    struct BestHits {
        let limit: Int
        private var hits: [PhoneSyncSearchHit] = []

        var held: Int { hits.count }

        init(limit: Int) { self.limit = max(1, limit) }

        mutating func add(_ hit: PhoneSyncSearchHit) {
            hits.append(hit)
            if hits.count >= limit * 2 { hits = ranked }
        }

        var ranked: [PhoneSyncSearchHit] { Array(hits.sorted(by: PhoneSyncArchiveSearch.precedes).prefix(limit)) }
    }

    /// Bookmarked moments everywhere, and what was said in pinned sessions.
    static func searchSaved(_ query: PhoneSyncSearchQuery, root: URL) -> [PhoneSyncSearchHit] {
        var budget = ScanBudget()
        return searchSaved(query, root: root, budget: &budget)
    }

    /// The same within `budget`, newest first, so what a budget leaves out is the oldest. It does
    /// not go through `MeetingStore.listSessions`, which reads every session there is.
    static func searchSaved(
        _ query: PhoneSyncSearchQuery, root: URL, budget: inout ScanBudget
    ) -> [PhoneSyncSearchHit] {
        let terms = Terms(query.text)
        guard !terms.words.isEmpty, let archive = Archive(root: root) else { return [] }
        // One more than was asked for, which is how `search` knows there was more.
        var best = BestHits(limit: query.limit + 1)
        for name in archive.newest(budget.sessions) {
            guard !Task.isCancelled, budget.sessions > 0 else { break }
            budget.sessions -= 1
            guard let session = archive.session(name), let record = session.summary(limit: budget.maxFileBytes),
                  let created = record.createdDate
            else { continue }
            if budget.moments > 0,
               let all = session.read([MeetingMoment].self, "moments.json", limit: budget.maxFileBytes) {
                let moments = all.sorted { $0.timestampSeconds < $1.timestampSeconds }.prefix(budget.moments)
                budget.moments -= moments.count
                for moment in moments {
                    let score = terms.score([moment.displayNote, moment.sourceQuote ?? ""].joined(separator: " "))
                    let date = created.addingTimeInterval(moment.timestampSeconds)
                    guard score >= minimumScore, query.covers(date) else { continue }
                    best.add(PhoneSyncSearchHit(
                        momentID: moment.id, sessionID: record.id, source: .saved, title: record.title,
                        snippet: moment.displayNote, timestamp: date.timeIntervalSince1970,
                        offsetSeconds: moment.timestampSeconds, score: score))
                }
            }
            if record.isPinned, budget.transcripts > 0, budget.turns > 0 {
                budget.transcripts -= 1
                guard let doc = session.transcript(limit: budget.maxFileBytes) else { continue }
                spoken(in: doc, record: record, terms: terms, query: query, source: .saved, turns: &budget.turns)
                    .forEach { best.add($0) }
            }
        }
        return best.ranked
    }

    /// What was said in a session, from no more than `turns` turns, which are taken off it.
    private static func spoken(
        in doc: MeetingTranscriptDocument, record: MeetingSessionRecord, terms: Terms, query: PhoneSyncSearchQuery,
        source: PhoneSyncSearchHit.Source, turns: inout Int
    ) -> [PhoneSyncSearchHit] {
        guard let created = record.createdDate else { return [] }
        let segments = doc.segments.prefix(turns)
        turns -= segments.count
        let hits = segments.compactMap { segment -> PhoneSyncSearchHit? in
            guard !segment.isPeerMuted, !segment.isProvisional else { return nil }
            let score = terms.score(segment.text)
            let date = created.addingTimeInterval(segment.start)
            guard score >= minimumScore, query.covers(date) else { return nil }
            return PhoneSyncSearchHit(
                momentID: "\(record.id)#\(segment.id)", sessionID: record.id, source: source, title: record.title,
                snippet: segment.text, timestamp: date.timeIntervalSince1970, offsetSeconds: segment.start, score: score)
        }
        return Array(hits.sorted { ($0.score, $1.offsetSeconds) > ($1.score, $0.offsetSeconds) }.prefix(maxHitsPerSession))
    }

    // MARK: Cover art

    static func render(_ job: PhoneSyncCoverRender) async throws -> Data {
        guard LocalImageGenerator.isCached else { throw PhoneSyncParityFailure.unavailable }
        return try await withPrivateFolder { folder in
            // `backgroundCover`: it gives way to a dictation or a recording on this Mac.
            try await LocalImageGenerator.shared.generate(
                prompt: job.prompt, outputURL: folder.appendingPathComponent("cover.png"), seed: job.seed,
                backgroundCover: true
            ).pngData
        }
    }

    // MARK: Hooks

    /// The hook event of this Mac that stands for one from an iPhone. Nil where there is none:
    /// nothing on this Mac listens for a saved share or for Ambient being switched on.
    static func hookType(for event: PhoneSyncHookEvent) -> HookEventType? {
        switch event {
        case .meetingEnded: return .meetingStopped
        case .momentMarked: return .meetingMomentAdded
        case .ambientStopped: return .ambientEpisodeFinalized
        case .shareItemSaved, .ambientStarted: return nil
        }
    }

    static func hookEvent(for trigger: PhoneSyncHookTrigger) -> HookEvent? {
        guard let type = hookType(for: trigger.event) else { return nil }
        // No meeting folder and no paths: the meeting is on the iPhone.
        return HookEvent(
            type: type,
            data: [
                "origin": .string("iphone"),
                "iphoneEvent": .string(trigger.event.rawValue),
                "iphoneEventId": .string(trigger.eventID),
                "timestampEpochSeconds": .seconds(trigger.timestamp),
                "momentId": .optional(trigger.momentID),
                "mediaKind": .optional(trigger.mediaKind?.rawValue),
            ])
    }

    /// Hands the event to the engine, which runs only hooks that were approved on this Mac and
    /// keeps its own cooldowns and limits. The counts are of the hooks that listen for it.
    static func fire(_ trigger: PhoneSyncHookTrigger, on engine: HookEngine) -> PhoneSyncHookCounts {
        guard let event = hookEvent(for: trigger) else { return PhoneSyncHookCounts() }
        let snapshot = engine.currentSnapshot
        guard snapshot.document.enabled, !snapshot.failedClosed else { return PhoneSyncHookCounts() }
        let listening = snapshot.document.hooks.filter { $0.events.contains(event.type) && $0.makima == nil }
        let ready = listening.filter {
            $0.enabled && $0.autoDisabledReason == nil && snapshot.approvals[$0.id]?.isApproved == true
                && HookEngine.filterMatches($0.filter, context: event.context)
        }
        if !ready.isEmpty { engine.emit(event) }
        return PhoneSyncHookCounts(triggered: ready.count, skipped: listening.count - ready.count)
    }

    // MARK: Agent panels

    static let recapPanelID = "yap-recap"

    static func panels(root: URL) -> PhoneSyncAgentPanelSource {
        func surface(_ meetingID: String) -> MeetingAgentSurface? {
            // Folders are named by UUID, so nothing else is ever looked for on disk.
            guard UUID(uuidString: meetingID) != nil else { return nil }
            guard let session = Archive(root: root)?.session(meetingID),
                  let surface = session.read(
                      MeetingAgentSurface.self, MeetingAgentPanelStore.panelsFileName, limit: MeetingAgentSurface.maxFileBytes)
            else { return nil }
            let state = session.read(MeetingAgentPanelState.self, MeetingAgentPanelStore.stateFileName)
            return surface.clamped().merged(with: state ?? MeetingAgentPanelState())
        }
        return PhoneSyncAgentPanelSource(
            list: { meetingID in
                var panels: [PhoneSyncAgentPanel] = []
                if SpeechRewriter.isEngineAvailable, SpeechRewriter.isModelCachedOnDisk {
                    panels.append(.init(id: MeetingBriefGenerator.panelId, title: "Brief", kind: .builtIn))
                }
                panels.append(.init(id: recapPanelID, title: "Quick Catch-Up", kind: .builtIn))
                let written = meetingID.flatMap(surface)?.renderablePanels ?? []
                return panels + written.filter { panel in !panels.contains { $0.id == panel.id } }
                    .map { PhoneSyncAgentPanel(id: $0.id, title: $0.title, kind: .agent) }
            },
            run: { run in
                let meeting = PhoneSyncIntelMeeting(id: run.meetingID, startedAt: Date(), turns: run.turns)
                switch run.panelID {
                case MeetingBriefGenerator.panelId:
                    guard let brief = try await intel.brief(meeting), !brief.isEmpty else {
                        throw PhoneSyncParityFailure.unavailable
                    }
                    return output(from: MeetingBriefGenerator.panel(from: brief), updatedAt: Date())
                case recapPanelID:
                    let bullets = await recap(meeting)
                    return PhoneSyncAgentPanelOutput(
                        panelID: recapPanelID, title: "Quick Catch-Up",
                        blocks: [.init(type: "list", items: bullets.map { .init(text: $0) })],
                        updatedAt: Date().timeIntervalSince1970)
                default: throw PhoneSyncParityFailure.unavailable
                }
            },
            fetch: { meetingID, panelID in
                guard let surface = surface(meetingID), let panel = surface.panels.first(where: { $0.id == panelID })
                else { return nil }
                return output(from: panel, updatedAt: ISO8601DateFormatter().date(from: surface.updatedAt) ?? Date())
            })
    }

    /// A panel as text. Links stay on this Mac: an agent wrote them, for this Mac to open.
    static func output(from panel: AgentPanel, updatedAt: Date) -> PhoneSyncAgentPanelOutput {
        let blocks = panel.blocks.compactMap { block -> PhoneSyncAgentPanelOutput.Block? in
            switch block {
            case .markdown(let b): return .init(type: "markdown", text: b.text)
            case .callout(let b): return .init(type: "callout", title: b.title, text: b.text)
            case .checklist(let b):
                return .init(type: "checklist", title: b.title, items: b.items.map { item in
                    let detail = [item.assignee, item.due].compactMap { $0 }.joined(separator: " · ")
                    return .init(text: item.text, detail: detail, checked: item.checked)
                })
            case .list(let b):
                return .init(type: "list", title: b.title, items: b.items.map { .init(text: $0.text, detail: $0.detail) })
            case .facts(let b):
                return .init(type: "facts", title: b.title, items: b.items.map { .init(text: $0.label, detail: $0.value) })
            case .unknown: return nil
            }
        }
        return PhoneSyncAgentPanelOutput(
            panelID: panel.id, title: panel.title, blocks: blocks, updatedAt: updatedAt.timeIntervalSince1970)
    }
}
