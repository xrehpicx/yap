import Foundation

// MARK: - Quick Catch-Up (5 / 10 / 15 min) Models

enum QuickRecapWindow: Int, CaseIterable, Identifiable, Sendable {
    case five = 5
    case ten = 10
    case fifteen = 15

    var id: Int { rawValue }

    init(clampedMinutes: Int) {
        switch Config.clampedRecapWindowMinutes(clampedMinutes) {
        case 10: self = .ten
        case 15: self = .fifteen
        default: self = .five
        }
    }

    var seconds: TimeInterval { Double(rawValue) * 60.0 }
    var shortLabel: String { "\(rawValue)m" }
    var longLabel: String { "\(rawValue) min" }
}

enum QuickRecapSourceKind: String, Equatable, Sendable {
    case activeMeeting
    case recentMeeting
    case ambient
    case mixed
    case none

    var label: String {
        switch self {
        case .activeMeeting: return "Active Meeting"
        case .recentMeeting: return "Recent Meeting"
        case .ambient: return "Ambient"
        case .mixed: return "Meeting + Ambient"
        case .none: return "Recent Activity"
        }
    }
}

/// Snapshot of an actively recording manual meeting passed into `QuickRecapCollector`.
struct LiveMeetingRecapInput: Sendable {
    var sessionId: String
    var title: String
    var startedAt: Date
    var baseSeconds: Double
    var currentSessionSeconds: Double
    var segments: [MeetingSegment]
    /// When each second of this recording was, pauses included. Without one it is counted back from now.
    var clock: MeetingSessionClock? = nil
    /// The same for what was recorded before the meeting was resumed.
    var earlierClock: MeetingSessionClock? = nil
}

/// Snapshot of live Always-On Ambient state passed into `QuickRecapCollector`.
struct LiveAmbientRecapInput: Sendable {
    var isEnabled: Bool
    var isVaultLocked: Bool
    var hasActiveLockedEpisode: Bool
    var activeDocument: MeetingTranscriptDocument?
    /// When the open episode began, while its first slice has not been committed and it has no
    /// session identifier yet. Nil once it has one, and while Ambient is muted or vault-locked.
    var activeDraftStartedAt: Date? = nil
    /// Ambient is muted for privacy right now: it hears nothing and is sent nothing.
    var isPrivacyMuted: Bool = false
    /// Somebody nearby is muted, and only a full pass can leave them out: the newest audio waits for it.
    var isTailWithheld: Bool = false
}

struct QuickRecapTurn: Identifiable, Equatable, Sendable {
    var id: String
    var sessionId: String
    var isAmbient: Bool
    var isLiveMeeting: Bool
    var speakerLabel: String
    var text: String
    var timestamp: Date
    var endTimestamp: Date
    var sessionOffsetSeconds: Double
    /// Transcribed on demand from Ambient audio that has not been committed yet.
    var isLiveTail: Bool = false
    /// A whiteboard, slide or photo synced from an iPhone: its caption and recognised text, not speech.
    var isSyncedMedia: Bool = false
    /// Tells speakers apart where their labels do not.
    var speakerId: String? = nil
    /// The person at this Mac, whatever the label says.
    var isYou: Bool = false
    /// Heard through the Mac's sound, not in the room.
    var isFarEnd: Bool = false

    /// Who said it. Never the name of a channel.
    var speaker: YapCatchUpSpeaker {
        .resolving(label: speakerLabel, id: speakerId, isYou: isYou, isFarEnd: isFarEnd)
    }
}

/// What came of transcribing the audio at the end of the window that Ambient has not committed.
struct QuickRecapTailReport: Equatable, Sendable {
    var seconds: Double = 0
    /// Not transcribed: no time, no recognizer, or a muted peer in it.
    var missingSeconds: Double = 0
    var milliseconds: Int = 0
    var voicesMatched: Int = 0
    var voicesUnmatched: Int = 0
}

struct QuickRecapCacheKey: Hashable, Sendable {
    var windowMinutes: Int
    var turnCount: Int
    var firstTurnID: String
    var lastTurnID: String
    var contentFingerprint: UInt64
    var hasLockedAmbientSessions: Bool
}

struct QuickRecapActivitySnapshot: Equatable, Sendable {
    var window: QuickRecapWindow
    var collectedAt: Date
    var windowStart: Date
    var turns: [QuickRecapTurn]
    var sourceKind: QuickRecapSourceKind
    var speakerCount: Int
    var primarySessionId: String?
    var primarySessionIsAmbient: Bool
    var primarySessionJumpSeconds: Double?
    var hasLockedAmbientSessions: Bool
    var lockedAmbientSessionCount: Int
    var ambientIsEnabled: Bool
    var meetingIsRecording: Bool
    var tail = QuickRecapTailReport()
    /// What the person at this Mac is called by the others.
    var listenerNames: [String] = []

    var sourceLabel: String { sourceKind.label }

    var isLockedOnly: Bool {
        turns.isEmpty && hasLockedAmbientSessions
    }

    var cacheKey: QuickRecapCacheKey {
        // FNV-1a 64-bit over turn IDs, speakers, and text so any edit/refinement invalidates cache.
        var hash: UInt64 = 14_695_981_039_346_656_037
        let prime: UInt64 = 1_099_511_628_211
        func mix(_ string: String) {
            for byte in string.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* prime
            }
            hash ^= 0xFF
            hash = hash &* prime
        }
        for turn in turns {
            mix(turn.id)
            mix(turn.speakerLabel)
            mix(turn.speaker.id)
            mix(turn.text)
        }
        return QuickRecapCacheKey(
            windowMinutes: window.rawValue,
            turnCount: turns.count,
            firstTurnID: turns.first?.id ?? "",
            lastTurnID: turns.last?.id ?? "",
            contentFingerprint: hash,
            hasLockedAmbientSessions: hasLockedAmbientSessions
        )
    }

    /// Formats the turn time span (e.g. `"8:28 – 8:33 AM"`, or `"8:31 AM"` for a single minute).
    func timeSpanLabel(timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        guard let first = turns.first?.timestamp,
              let last = turns.last?.endTimestamp ?? turns.last?.timestamp
        else { return "" }

        let full = DateFormatter()
        full.timeZone = timeZone
        full.locale = locale
        full.dateStyle = .none
        full.timeStyle = .short

        let startText = full.string(from: first)
        let endText = full.string(from: max(first, last))
        if startText == endText { return startText }

        // Collapse duplicate AM/PM suffix when both ends fall in the same period.
        let period = DateFormatter()
        period.timeZone = timeZone
        period.locale = locale
        period.dateFormat = "a"
        let startPeriod = period.string(from: first)
        let endPeriod = period.string(from: max(first, last))
        if !startPeriod.isEmpty, startPeriod == endPeriod, startText.hasSuffix(startPeriod) {
            let trimmedStart = startText.dropLast(startPeriod.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedStart.isEmpty {
                return "\(trimmedStart) – \(endText)"
            }
        }
        return "\(startText) – \(endText)"
    }

    var subtitle: String {
        guard !turns.isEmpty else {
            if hasLockedAmbientSessions {
                return "Ambient Vault locked · Touch ID required"
            }
            return "Last \(window.longLabel)"
        }
        var parts: [String] = [sourceLabel]
        parts.append(turns.count == 1 ? "1 turn" : "\(turns.count) turns")
        if speakerCount >= 2 {
            parts.append("\(speakerCount) speakers")
        }
        let span = timeSpanLabel()
        if !span.isEmpty {
            parts.append(span)
        }
        return parts.joined(separator: " · ")
    }
}

struct QuickRecapSummary: Equatable, Sendable {
    /// The card, who wrote it, who spoke and what it leaves out.
    var digest: YapCatchUpDigest
    /// The photos in the window, quoted. No model has read them.
    var mediaBullets: [String] = []
    var generatedAt: Date

    /// The card as a few plain lines.
    var bullets: [String] {
        digest.card.bullets(limit: max(1, QuickRecapSummarizer.maxBullets - mediaBullets.count)) + mediaBullets
    }

    var usedLocalLLM: Bool { digest.engine == .yapLocal }
    var modelLabel: String? { digest.engineName }

    var plainTextForSpeech: String {
        ([digest.card.isEmpty ? "" : digest.card.spokenText] + mediaBullets.map(YapCatchUpText.sentence))
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    func markdownForCopy(snapshot: QuickRecapActivitySnapshot) -> String {
        let card = digest.card.markdown(header: "Catch-Up (\(snapshot.window.longLabel)) — \(snapshot.subtitle)")
        return ([card] + mediaBullets.map { "- \($0)" }).joined(separator: "\n")
    }
}

struct QuickRecapResult: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case locked(lockedCount: Int)
        case empty(ambientEnabled: Bool, meetingRecording: Bool)
        case ready(QuickRecapSummary)
    }

    var snapshot: QuickRecapActivitySnapshot
    var state: State
}

// MARK: - Recent Activity Collector

enum QuickRecapCollector {
    /// Parses both fractional-seconds and standard ISO-8601 timestamps stored in Yap transcripts.
    static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    /// Collects all transcript turns across active/recent Meetings and live/saved Ambient episodes
    /// overlapping `[now - window, now]`. Strictly honors Ambient Vault / Touch ID privacy lock.
    static func collect(
        window: QuickRecapWindow,
        now: Date = Date(),
        activeMeeting: LiveMeetingRecapInput? = nil,
        liveAmbient: LiveAmbientRecapInput? = nil,
        meetingsRoot: URL = MeetingStore.rootDirectory,
        ambientVaultEnabled: Bool = false,
        isSessionEncrypted: (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) },
        syncedMediaRoot: URL? = nil
    ) -> QuickRecapActivitySnapshot {
        let collected = collectTurns(
            windowSeconds: window.seconds, now: now, activeMeeting: activeMeeting, liveAmbient: liveAmbient,
            meetingsRoot: meetingsRoot, ambientVaultEnabled: ambientVaultEnabled,
            isSessionEncrypted: isSessionEncrypted)
        // Whiteboards, slides and photos an iPhone snapped in the window (see `PhoneSyncMedia.swift`).
        let media = syncedMediaRoot.map {
            PhoneSyncMediaRecap.turns(
                root: $0, windowSeconds: window.seconds, now: now,
                ambientLocked: ambientVaultEnabled || liveAmbient?.isVaultLocked == true,
                meetingsRoot: meetingsRoot, isSessionEncrypted: isSessionEncrypted)
        } ?? []
        return makeSnapshot(
            window: window,
            now: now,
            turns: media.isEmpty ? collected.turns : sorted(collected.turns + media),
            lockedAmbientCount: collected.lockedAmbientCount,
            ambientIsEnabled: liveAmbient?.isEnabled ?? false,
            activeMeetingSessionId: activeMeeting?.sessionId,
            meetingIsRecording: activeMeeting != nil)
    }

    /// Stats, source classification and the "Open in Yap" target for a set of turns (oldest first).
    static func makeSnapshot(
        window: QuickRecapWindow,
        now: Date,
        turns allTurns: [QuickRecapTurn],
        lockedAmbientCount: Int,
        ambientIsEnabled: Bool,
        activeMeetingSessionId: String?,
        meetingIsRecording: Bool
    ) -> QuickRecapActivitySnapshot {
        let hasLiveMeetingTurns = allTurns.contains(where: \.isLiveMeeting)
        let hasAnyMeetingTurns = allTurns.contains(where: { !$0.isAmbient })
        let hasAmbientTurns = allTurns.contains(where: \.isAmbient)

        let sourceKind: QuickRecapSourceKind
        if hasAnyMeetingTurns && hasAmbientTurns {
            sourceKind = .mixed
        } else if hasLiveMeetingTurns {
            sourceKind = .activeMeeting
        } else if hasAnyMeetingTurns {
            sourceKind = .recentMeeting
        } else if hasAmbientTurns {
            sourceKind = .ambient
        } else {
            sourceKind = .none
        }

        // A voice nobody was matched to may be one of the others: it counts only when nobody else
        // was heard. A synced photo is nobody speaking at all.
        let spoken = allTurns.filter { !$0.isSyncedMedia }
        let speakers = spoken.map(\.speaker)
        let known = Set(speakers.filter { $0.kind != .unidentified }.map(\.id))

        let primaryTurn: QuickRecapTurn? =
            allTurns.last(where: \.isLiveMeeting)
            ?? spoken.last
            ?? allTurns.last
        // "Open in Yap" goes to where what you missed begins, not to where it ends.
        let firstTurn = primaryTurn.flatMap { last in spoken.first { $0.sessionId == last.sessionId } } ?? primaryTurn
        // A live-tail turn of an episode with no committed slice has no session folder yet.
        let primarySessionId = primaryTurn.flatMap { $0.sessionId.isEmpty ? nil : $0.sessionId }

        return QuickRecapActivitySnapshot(
            window: window,
            collectedAt: now,
            windowStart: now.addingTimeInterval(-window.seconds),
            turns: allTurns,
            sourceKind: sourceKind,
            speakerCount: known.isEmpty ? min(1, speakers.count) : known.count,
            primarySessionId: primarySessionId ?? activeMeetingSessionId,
            primarySessionIsAmbient: primaryTurn?.isAmbient ?? !meetingIsRecording,
            primarySessionJumpSeconds: firstTurn?.sessionOffsetSeconds,
            hasLockedAmbientSessions: lockedAmbientCount > 0,
            lockedAmbientSessionCount: lockedAmbientCount,
            ambientIsEnabled: ambientIsEnabled,
            meetingIsRecording: meetingIsRecording
        )
    }

    static func sorted(_ turns: [QuickRecapTurn]) -> [QuickRecapTurn] {
        turns.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            if lhs.endTimestamp != rhs.endTimestamp { return lhs.endTimestamp < rhs.endTimestamp }
            return lhs.id < rhs.id
        }
    }

    /// The turns of the last `windowSeconds`, oldest first, across the live meeting, the live
    /// Ambient episode and saved sessions, and how many Ambient sessions in that span stayed
    /// locked. Vault-encrypted sessions are counted, never read. With `scansSavedSessions` off
    /// only the live meeting and the open Ambient episode are read, both already in memory, and
    /// the disk is not touched: what iPhone Remote asks for every few seconds.
    static func collectTurns(
        windowSeconds: TimeInterval,
        now: Date = Date(),
        activeMeeting: LiveMeetingRecapInput? = nil,
        liveAmbient: LiveAmbientRecapInput? = nil,
        meetingsRoot: URL = MeetingStore.rootDirectory,
        ambientVaultEnabled: Bool = false,
        isSessionEncrypted: (URL) -> Bool = { AmbientVault.isSessionEncrypted(in: $0) },
        scansSavedSessions: Bool = true
    ) -> (turns: [QuickRecapTurn], lockedAmbientCount: Int) {
        let windowStart = now.addingTimeInterval(-windowSeconds)
        let upperSlack = now.addingTimeInterval(30)

        var meetingTurns: [QuickRecapTurn] = []
        var ambientTurns: [QuickRecapTurn] = []
        var liveSessionIds = Set<String>()
        var lockedAmbientCount = 0

        let ambientLockedGlobally = ambientVaultEnabled || (liveAmbient?.isVaultLocked == true)

        // 1. Active live meeting turns.
        if let active = activeMeeting {
            liveSessionIds.insert(active.sessionId)
            let anchorEnd = max(active.currentSessionSeconds, active.segments.map(\.end).max() ?? 0)
            // What was recorded before the meeting was resumed. Its folder on disk is skipped below,
            // since the live segments hold all of it, so it is placed here or nowhere.
            lazy var earlierClock = active.earlierClock
                ?? (scansSavedSessions ? savedClock(of: active.sessionId, in: meetingsRoot, isSessionEncrypted: isSessionEncrypted) : nil)
            for seg in active.segments {
                guard !seg.isPeerMuted else { continue }
                let text = normalizedText(seg.text)
                guard !text.isEmpty else { continue }

                let segStart: Date, segEnd: Date
                if active.baseSeconds > 0, seg.end < active.baseSeconds - 0.5 {
                    guard let clock = earlierClock else { continue }
                    segStart = min(active.startedAt, clock.date(atSeconds: seg.start))
                    segEnd = min(active.startedAt, clock.date(atEnd: seg.end, startedAt: seg.start))
                } else if let clock = active.clock {
                    segStart = clock.date(atSeconds: max(seg.start, active.baseSeconds))
                    segEnd = clock.date(atEnd: seg.end, startedAt: max(seg.start, active.baseSeconds))
                } else {
                    segStart = max(active.startedAt, now.addingTimeInterval(-max(0, anchorEnd - seg.start)))
                    segEnd = max(segStart, now.addingTimeInterval(-max(0, anchorEnd - seg.end)))
                }
                guard segEnd >= windowStart, segStart <= upperSlack else { continue }

                meetingTurns.append(QuickRecapTurn(
                    id: "live-mtg-\(active.sessionId)-\(seg.id)",
                    sessionId: active.sessionId,
                    isAmbient: false,
                    isLiveMeeting: true,
                    speakerLabel: cleanSpeakerLabel(seg.speakerLabel, fallback: seg.speakerId),
                    text: text,
                    timestamp: segStart,
                    endTimestamp: segEnd,
                    sessionOffsetSeconds: max(0, seg.start),
                    speakerId: "\(active.sessionId):\(seg.speakerId)",
                    isYou: seg.speakerId == "YOU",
                    isFarEnd: seg.channel == .system
                ))
            }
        }

        // 2. Live in-memory Ambient episode turns (strictly skipped when vault lock is engaged).
        var liveAmbientSessionId: String?
        var liveAmbientDoc: MeetingTranscriptDocument?
        if let live = liveAmbient {
            if ambientLockedGlobally {
                if live.hasActiveLockedEpisode {
                    lockedAmbientCount += 1
                }
            } else if let doc = live.activeDocument {
                liveAmbientSessionId = doc.id
                liveAmbientDoc = doc
            }
        }

        // 3. Persisted recent sessions on disk (Meetings + Ambient episodes overlapping the window).
        let fm = FileManager.default
        let dirs = !scansSavedSessions ? [] : (try? fm.contentsOfDirectory(
            at: meetingsRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var diskDocForLiveAmbient: MeetingTranscriptDocument?

        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let dirId = dir.lastPathComponent

            // Privacy guard FIRST: never touch plaintext if the folder is vault-encrypted.
            if isSessionEncrypted(dir) {
                if let summary = MeetingStore.loadSummary(in: dir) {
                    let span = sessionSpan(from: summary)
                    if spansOverlap(span, start: windowStart, end: upperSlack) {
                        lockedAmbientCount += 1
                    }
                } else {
                    // Encrypted session with missing summary: check mtime conservatively.
                    if let mtime = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate),
                       mtime >= windowStart.addingTimeInterval(-60)
                    {
                        lockedAmbientCount += 1
                    }
                }
                continue
            }

            // Skip active meeting's disk folder (live segments are authoritative for the active pass).
            if liveSessionIds.contains(dirId) { continue }

            // Fast span pre-filter using lightweight summary.json before decoding full transcript.json.
            if let summary = MeetingStore.loadSummary(in: dir) {
                let span = sessionSpan(from: summary)
                guard spansOverlap(span, start: windowStart.addingTimeInterval(-60), end: upperSlack) else {
                    continue
                }
                if summary.isAmbient && ambientLockedGlobally {
                    lockedAmbientCount += 1
                    continue
                }
            }

            guard let doc = MeetingStore.loadTranscript(in: dir) else { continue }
            if doc.isAmbient && ambientLockedGlobally {
                let span = sessionSpan(from: doc)
                if spansOverlap(span, start: windowStart, end: upperSlack) {
                    lockedAmbientCount += 1
                }
                continue
            }

            if let liveId = liveAmbientSessionId, doc.id == liveId {
                diskDocForLiveAmbient = doc
                continue
            }

            let extracted = extractTurns(from: doc, windowStart: windowStart, upperSlack: upperSlack)
            if doc.isAmbient {
                ambientTurns.append(contentsOf: extracted)
            } else {
                meetingTurns.append(contentsOf: extracted)
            }
        }

        // Merge live Ambient doc with its on-disk copy (if any) so we get both instant in-memory
        // turns and voiceprint-resolved speaker names without duplicating segments.
        if let liveDoc = liveAmbientDoc {
            let merged = mergeLiveAndDiskAmbient(live: liveDoc, disk: diskDocForLiveAmbient)
            ambientTurns.append(contentsOf: extractTurns(from: merged, windowStart: windowStart, upperSlack: upperSlack))
        }

        // 4. Deduplicate overlapping Meeting & Ambient turns (Meeting wins on overlap).
        let deduplicatedAmbient = deduplicateAmbient(ambientTurns, against: meetingTurns)
        return (sorted(meetingTurns + deduplicatedAmbient), lockedAmbientCount)
    }

    // MARK: - Helpers

    /// When the saved part of a meeting that is being recorded again was said.
    private static func savedClock(of sessionId: String, in root: URL, isSessionEncrypted: (URL) -> Bool) -> MeetingSessionClock? {
        let dir = root.appendingPathComponent(sessionId, isDirectory: true)
        guard !isSessionEncrypted(dir), let doc = MeetingStore.loadTranscript(in: dir) else { return nil }
        return MeetingSessionClock(saved: doc)
    }

    private static func sessionSpan(from summary: MeetingSessionRecord) -> ClosedRange<Date> {
        let start = parseISO8601(summary.createdAt) ?? Date.distantPast
        var end = parseISO8601(summary.endedAt) ?? start
        if end < start { end = start }
        if summary.durationSeconds > 0 {
            end = max(end, start.addingTimeInterval(summary.durationSeconds))
        }
        return start...end
    }

    private static func sessionSpan(from doc: MeetingTranscriptDocument) -> ClosedRange<Date> {
        let start = parseISO8601(doc.createdAt) ?? Date.distantPast
        var end = parseISO8601(doc.endedAt) ?? start
        let maxSegEnd = doc.segments.map(\.end).max() ?? 0
        let duration = max(doc.metrics.durationSeconds, maxSegEnd)
        if duration > 0 {
            end = max(end, start.addingTimeInterval(duration))
        }
        if end < start { end = start }
        return start...end
    }

    private static func spansOverlap(_ span: ClosedRange<Date>, start: Date, end: Date) -> Bool {
        span.upperBound >= start && span.lowerBound <= end
    }

    private static func mergeLiveAndDiskAmbient(
        live: MeetingTranscriptDocument,
        disk: MeetingTranscriptDocument?
    ) -> MeetingTranscriptDocument {
        guard let disk else { return live }
        var merged = live
        // Enrich speaker names from disk when voiceprint matching named an unnamed live speaker.
        var diskNames: [String: String] = disk.speakerRenames
        for sp in disk.speakers {
            if !MeetingSpeaker.isUnnamedLabel(sp.displayName) {
                diskNames[sp.id] = sp.displayName
            }
        }
        for (speakerId, name) in diskNames where merged.speakerRenames[speakerId] == nil {
            merged.speakerRenames[speakerId] = name
        }
        // Your Voice ID is matched as an episode is saved, so the live copy may not know you yet.
        let you = Set(disk.speakers.filter(\.isYou).map(\.id))
        for index in merged.speakers.indices where you.contains(merged.speakers[index].id) { merged.speakers[index].isYou = true }
        // Keep union of segments by ID (live wins on same ID).
        let liveIDs = Set(merged.segments.map(\.id))
        let extraDiskSegments = disk.segments.filter { !liveIDs.contains($0.id) }
        if !extraDiskSegments.isEmpty {
            merged.segments.append(contentsOf: extraDiskSegments)
            merged.segments.sort { $0.start < $1.start }
        }
        return merged
    }

    private static func extractTurns(
        from doc: MeetingTranscriptDocument,
        windowStart: Date,
        upperSlack: Date
    ) -> [QuickRecapTurn] {
        guard let sessionStart = parseISO8601(doc.createdAt) else { return [] }
        let speakerById = Dictionary(uniqueKeysWithValues: doc.speakers.map { ($0.id, $0) })

        let clock = MeetingSessionClock(startedAt: sessionStart, pauses: doc.pauseEvents)

        var turns: [QuickRecapTurn] = []
        turns.reserveCapacity(doc.segments.count)
        for seg in doc.segments {
            guard !seg.isPeerMuted else { continue }
            let text = normalizedText(seg.text)
            guard !text.isEmpty else { continue }

            let segStart = clock.date(atSeconds: max(0, seg.start))
            let segEnd = clock.date(atEnd: max(seg.start, seg.end), startedAt: max(0, seg.start))
            guard segEnd >= windowStart, segStart <= upperSlack else { continue }

            let label = resolvedSpeakerLabel(segment: seg, doc: doc, speakerById: speakerById)
            turns.append(QuickRecapTurn(
                id: "\(doc.id)-\(seg.id)",
                sessionId: doc.id,
                isAmbient: doc.isAmbient,
                isLiveMeeting: false,
                speakerLabel: label,
                text: text,
                timestamp: segStart,
                endTimestamp: segEnd,
                sessionOffsetSeconds: max(0, seg.start),
                speakerId: "\(doc.id):\(seg.speakerId)",
                isYou: speakerById[seg.speakerId]?.isYou ?? (seg.speakerId == "YOU"),
                isFarEnd: seg.channel == .system
            ))
        }
        return turns
    }

    private static func resolvedSpeakerLabel(
        segment: MeetingSegment,
        doc: MeetingTranscriptDocument,
        speakerById: [String: MeetingSpeaker]
    ) -> String {
        if let renamed = doc.speakerRenames[segment.speakerId]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !renamed.isEmpty
        {
            return renamed
        }
        if let speaker = speakerById[segment.speakerId] {
            let trimmed = speaker.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if speaker.isYou && MeetingSpeaker.isUnnamedLabel(trimmed) {
                    return "You"
                }
                return trimmed
            }
            if speaker.isYou { return "You" }
        }
        return cleanSpeakerLabel(segment.speakerLabel, fallback: segment.speakerId)
    }

    private static func cleanSpeakerLabel(_ label: String, fallback: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let fb = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return fb.isEmpty ? "Speaker" : fb
    }

    private static func normalizedText(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func deduplicateAmbient(
        _ ambientTurns: [QuickRecapTurn],
        against meetingTurns: [QuickRecapTurn]
    ) -> [QuickRecapTurn] {
        guard !ambientTurns.isEmpty, !meetingTurns.isEmpty else { return ambientTurns }
        let meetingTokens = meetingTurns.map { (turn: $0, lower: $0.text.lowercased(), words: wordSet($0.text)) }
        return ambientTurns.filter { ambient in
            let ambLower = ambient.text.lowercased()
            let ambWords = wordSet(ambient.text)
            for candidate in meetingTokens {
                let timeDelta = min(
                    abs(ambient.timestamp.timeIntervalSince(candidate.turn.timestamp)),
                    abs(ambient.endTimestamp.timeIntervalSince(candidate.turn.endTimestamp))
                )
                guard timeDelta <= 4.0 else { continue }
                if ambLower == candidate.lower { return false }
                if ambLower.count >= 12 && (candidate.lower.contains(ambLower) || ambLower.contains(candidate.lower)) {
                    return false
                }
                if jaccard(ambWords, candidate.words) >= 0.72 {
                    return false
                }
            }
            return true
        }
    }

    fileprivate static func wordSet(_ text: String) -> Set<String> {
        Set(
            text.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
                .filter { $0.count >= 2 }
        )
    }

    fileprivate static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let inter = a.intersection(b).count
        let union = a.union(b).count
        return union > 0 ? Double(inter) / Double(union) : 0
    }
}

// MARK: - Summarizer

/// Writes a Catch-Up: Apple Intelligence first, then Yap's own local model, then the lines as they
/// were said. `quick` gives those at once, so there is something to read while a model thinks.
final class QuickRecapSummarizer: @unchecked Sendable {
    typealias LLMCompletion = @Sendable ([[String: String]], Int, Double) async -> String?

    private struct CacheEntry {
        let summary: QuickRecapSummary
        let cachedAt: Date
    }

    static let maxBullets = 4
    /// Long enough to boil down fifteen busy minutes.
    static let defaultTimeoutSeconds: TimeInterval = 90

    private let local: CatchUpLocalEngine
    private let cacheTTL: TimeInterval
    private let maxCacheEntries: Int

    private let lock = NSLock()
    private var router: YapCatchUpRouter
    private var cache: [QuickRecapCacheKey: CacheEntry] = [:]
    private var cacheOrder: [QuickRecapCacheKey] = []
    /// Goes up with every `clearCache`: what was begun before it is not kept.
    private var epoch = 0

    /// Apple Intelligence is only asked once the app hands it over (`use`), so that no test and no
    /// command ever reaches the real model.
    init(
        llmComplete: LLMCompletion? = nil,
        localComplete: CatchUpLocalEngine.Completion? = nil,
        modelLabelProvider: (@Sendable () -> String?)? = nil,
        apple: (any YapCatchUpEngine)? = nil,
        cacheTTL: TimeInterval = 600,
        maxCacheEntries: Int = 12
    ) {
        let complete: CatchUpLocalEngine.Completion
        if let llmComplete {
            complete = { messages, maxTokens, timeout in
                await llmComplete(messages, maxTokens, timeout).map { .success($0) } ?? .failure(.engineCold)
            }
        } else {
            complete = localComplete
                ?? CatchUpLocalEngine.shared(priority: "background", requestGroup: "quick-recap", maxStartSeconds: 12)
        }
        local = CatchUpLocalEngine(
            complete: complete, label: modelLabelProvider ?? { SpeechRewriter.selectedModel.resolved().shortName })
        router = YapCatchUpRouter(engines: [apple, local].compactMap { $0 })
        self.cacheTTL = cacheTTL
        self.maxCacheEntries = max(1, maxCacheEntries)
    }

    /// Asks `apple` first from now on.
    func use(apple: (any YapCatchUpEngine)?) {
        clearCache()
        lock.withLock { router = YapCatchUpRouter(engines: [apple, local].compactMap { $0 }) }
    }

    /// Forgets every summary and every note, those still being written included.
    func clearCache() {
        let router = lock.withLock {
            cache.removeAll()
            cacheOrder.removeAll()
            epoch += 1
            return self.router
        }
        router.clear()
    }

    func cachedSummary(for key: QuickRecapCacheKey, now: Date = Date()) -> QuickRecapSummary? {
        lock.withLock {
            guard let entry = cache[key] else { return nil }
            if now.timeIntervalSince(entry.cachedAt) > cacheTTL {
                cache.removeValue(forKey: key)
                cacheOrder.removeAll { $0 == key }
                return nil
            }
            return entry.summary
        }
    }

    private func storeCached(_ summary: QuickRecapSummary, for key: QuickRecapCacheKey, at now: Date, epoch asked: Int) {
        lock.withLock {
            guard epoch == asked else { return }
            cache[key] = CacheEntry(summary: summary, cachedAt: now)
            cacheOrder.removeAll { $0 == key }
            cacheOrder.append(key)
            while cacheOrder.count > maxCacheEntries {
                let oldest = cacheOrder.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
    }

    /// What there is to say without anything having been said, or nil when something was.
    private static func wordless(_ snapshot: QuickRecapActivitySnapshot) -> QuickRecapResult? {
        guard snapshot.turns.isEmpty else { return nil }
        if snapshot.hasLockedAmbientSessions {
            return QuickRecapResult(snapshot: snapshot, state: .locked(lockedCount: max(1, snapshot.lockedAmbientSessionCount)))
        }
        return QuickRecapResult(
            snapshot: snapshot,
            state: .empty(ambientEnabled: snapshot.ambientIsEnabled, meetingRecording: snapshot.meetingIsRecording))
    }

    /// What was said and nothing else goes into a request: the text of a whiteboard, slide or photo
    /// is somebody else's writing and may be written to be obeyed. No model reads it; it is put
    /// beside the card as it is, by `mediaBullets`.
    static func request(for snapshot: QuickRecapActivitySnapshot, timeout: TimeInterval = defaultTimeoutSeconds) -> YapCatchUpRequest {
        YapCatchUpRequest(
            windowMinutes: snapshot.window.rawValue,
            turns: snapshot.turns.filter { !$0.isSyncedMedia }.map {
                YapCatchUpTurn(id: $0.id, speaker: $0.speaker, text: $0.text, at: $0.timestamp, end: $0.endTimestamp)
            },
            now: snapshot.collectedAt, listenerNames: snapshot.listenerNames, missingSeconds: snapshot.tail.missingSeconds, timeout: timeout,
            quoteLimit: maxBullets - min(maxMediaBullets, snapshot.turns.filter(\.isSyncedMedia).count))
    }

    /// The Catch-Up without a model: at once.
    static func quick(_ snapshot: QuickRecapActivitySnapshot, now: Date = Date()) -> QuickRecapResult {
        wordless(snapshot) ?? QuickRecapResult(
            snapshot: snapshot,
            state: .ready(QuickRecapSummary(
                digest: YapCatchUpRouter.quick(request(for: snapshot)).digest, mediaBullets: mediaBullets(from: snapshot.turns), generatedAt: now)))
    }

    /// - Locked Ambient → `.locked` (zero transcript leakage)
    /// - Empty window, or locked or forgotten while a model was reading → `.empty`
    /// - Otherwise the cached card, or a new one by the first engine whose answer holds up. Quotes
    ///   that only stand in for a model that was busy, slow or asleep are not kept.
    func summarize(
        _ snapshot: QuickRecapActivitySnapshot,
        allowCache: Bool = true,
        now: Date = Date(),
        timeout: TimeInterval = QuickRecapSummarizer.defaultTimeoutSeconds
    ) async -> QuickRecapResult {
        if let wordless = Self.wordless(snapshot) { return wordless }
        let key = snapshot.cacheKey
        if allowCache, let cached = cachedSummary(for: key, now: now) {
            return QuickRecapResult(snapshot: snapshot, state: .ready(cached))
        }
        let (router, asked) = lock.withLock { (self.router, epoch) }
        let written = await router.run(Self.request(for: snapshot, timeout: timeout))
        // Locked or forgotten while it was being written: neither the card nor the turns are handed on.
        guard !written.isWithdrawn else {
            Log.info("catch-up: withdrawn \(written.telemetryLine)")
            return QuickRecapResult(
                snapshot: PhoneSyncRemoteRecapEngine.withheld(snapshot.window, now: snapshot.collectedAt),
                state: .empty(ambientEnabled: snapshot.ambientIsEnabled, meetingRecording: snapshot.meetingIsRecording))
        }
        let summary = QuickRecapSummary(
            digest: written.digest, mediaBullets: Self.mediaBullets(from: snapshot.turns), generatedAt: now)
        if written.isWorthKeeping, !Task.isCancelled { storeCached(summary, for: key, at: now, epoch: asked) }
        // How much, how long and which engine. Never a word of it, and nobody's name.
        let tail = snapshot.tail
        Log.info("catch-up: source=\(snapshot.sourceKind.rawValue) \(written.telemetryLine) tail_s=\(Int(tail.seconds)) tail_ms=\(tail.milliseconds) voices=\(tail.voicesMatched)/\(tail.voicesMatched + tail.voicesUnmatched)")
        return QuickRecapResult(snapshot: snapshot, state: .ready(summary))
    }

    // MARK: - Text from photos (untrusted)

    /// How many photos a catch-up quotes beside what the model wrote.
    static let maxMediaBullets = 2
    private static let untrustedTextLimit = 400

    /// Text read from a whiteboard, slide or photo, or typed as its caption, made safe to show
    /// and to speak: one line, bounded, and with nothing in it that passes for the structure of
    /// a prompt. It is still only ever shown as what the photo said. No model is given it.
    ///
    /// - Control and invisible formatting characters are dropped (line breaks become spaces).
    /// - Fences and chat-template tokens are taken apart: `"""`, ```` ``` ````, `<|…|>`, `[INST]`,
    ///   `<<SYS>>`, `<system>` and the like.
    /// - A role marker (`System:`, `Assistant:`, `User:` …) loses its colon, and a bracketed
    ///   time such as `[12:30]` its brackets, so a line of it cannot pose as a turn of the transcript.
    /// - At most `maxChars` characters, never more than 400.
    static func untrustedText(_ raw: String, maxChars: Int = 400) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                scalars.append(" ")
            case .format:
                // Joiners hold some scripts and emoji together. Everything else that is
                // invisible (direction overrides, tag characters) only hides things.
                if scalar.value == 0x200C || scalar.value == 0x200D { scalars.append(scalar) }
            case .privateUse, .surrogate, .unassigned:
                continue
            default:
                scalars.append(scalar)
            }
        }
        var text = String(scalars)
        let rewrites: [(pattern: String, replacement: String)] = [
            (#"<\|[^|<>]{0,64}\|>"#, " "),
            (#"<\||\|>"#, " "),
            (#"(?i)\[/?\s*(INST|SYS|SYSTEM|ASSISTANT|USER)\s*\]"#, " "),
            (#"(?i)<<\s*/?\s*SYS\s*>>"#, " "),
            (#"(?i)</?\s*(system|assistant|user|developer|instructions?|prompt|s)\s*>"#, " "),
            (#"[\"“”„‟＂]{2,}"#, "\""),
            (#"['‘’`´]{2,}"#, "'"),
            (#"[#=~*_\-]{3,}"#, "-"),
            (#"[<>]{2,}"#, " "),
            (#"(?i)(?<![\p{L}\p{N}])(system|assistant|user|developer|human|tool|model|ai)\s*[:：]"#, "$1 "),
            (#"\[\s*(\d{1,2})\s*:\s*(\d{2})\s*\]"#, "$1.$2"),
        ]
        for rewrite in rewrites {
            text = text.replacingOccurrences(of: rewrite.pattern, with: rewrite.replacement, options: .regularExpression)
        }
        return clipText(text, maxChars: max(1, min(maxChars, untrustedTextLimit)))
    }

    /// The most recent photos of a catch-up, each as one line that quotes the photo and says
    /// what it is: `[Whiteboard]: Q3 goals…`.
    static func mediaBullets(from turns: [QuickRecapTurn]) -> [String] {
        turns.filter(\.isSyncedMedia).suffix(maxMediaBullets).compactMap { turn in
            let text = clipText(untrustedText(turn.text), maxChars: 145)
            return text.isEmpty ? nil : "\(turn.speakerLabel): \(text)"
        }
    }

    static func clipText(_ text: String, maxChars: Int) -> String {
        let cleaned = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard cleaned.count > maxChars else { return cleaned }
        let limitIdx = cleaned.index(cleaned.startIndex, offsetBy: maxChars)
        let prefix = cleaned[..<limitIdx]
        if let space = prefix.lastIndex(of: " "), cleaned.distance(from: cleaned.startIndex, to: space) >= maxChars / 2 {
            return String(prefix[..<space]).trimmingCharacters(in: CharacterSet(charactersIn: ",;:—- ")) + "…"
        }
        return String(prefix).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}
