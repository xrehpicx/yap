import Foundation

/// Makes what `YapSavedItemRationaleAttacher` quotes from out of the turns Yap keeps.
///
/// A turn has the time it began and its words, and no more: how long it took is worked out from
/// how many there are. That is good enough to tell what was said near the save. It is not good
/// enough to play the words from, and nothing does.
public enum YapShareRationaleSource {
    /// An item is looked at once it is this old. What was said right after the save has been heard
    /// and written down by then.
    public static let settleSeconds: TimeInterval = 30
    /// Turns this far before or after the save are looked at. What is quoted is nearer.
    public static let reachSeconds: TimeInterval = 60
    static let wordsPerSecond = 2.6

    /// Whether it is time to look at an item saved at `savedAt`.
    public static func isDue(savedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(savedAt) >= settleSeconds
    }

    /// What this iPhone heard around `savedAt`. Not what a paired Mac did: that may have been in
    /// another room.
    ///
    /// - Parameters:
    ///   - meetings: for when a meeting began. One that is not in here is counted from midnight.
    ///   - lockedSpans: when Privacy Lock was on. A turn that runs into one is there and may not
    ///     be quoted, nor anything across it.
    public static func moments(
        around savedAt: Date,
        turns: [YapTranscriptTurn],
        meetings: [YapMeetingSession] = [],
        lockedSpans: [ClosedRange<Date>] = [],
        calendar: Calendar = .current
    ) -> [YapSpokenMoment] {
        heard(
            around: savedAt, turns: turns, meetings: meetings, lockedSpans: lockedSpans, calendar: calendar
        ).map(\.moment)
    }

    struct Heard {
        var turnID: UUID
        var moment: YapSpokenMoment
    }

    static func heard(
        around savedAt: Date, turns: [YapTranscriptTurn], meetings: [YapMeetingSession],
        lockedSpans: [ClosedRange<Date>], calendar: Calendar
    ) -> [Heard] {
        guard savedAt.timeIntervalSinceReferenceDate.isFinite else { return [] }
        let begun = Dictionary(meetings.map { ($0.id, $0.startedAt) }, uniquingKeysWith: { first, _ in first })
        let near = turns.compactMap { turn -> (turn: YapTranscriptTurn, seconds: Double)? in
            guard turn.origin == nil, turn.timestamp.timeIntervalSinceReferenceDate.isFinite else { return nil }
            let words = YapSpokenText.wordCount(turn.text)
            guard words > 0 else { return nil }
            let seconds = Double(words) / wordsPerSecond
            let end = turn.timestamp.addingTimeInterval(seconds)
            guard turn.timestamp.timeIntervalSince(savedAt) <= reachSeconds,
                  savedAt.timeIntervalSince(end) <= reachSeconds else { return nil }
            return (turn, seconds)
        }.sorted { $0.turn.timestamp < $1.turn.timestamp }

        var heard: [Heard] = []
        // Where the turn before this one ended. One after another, never two at once: the words of
        // two that overlapped would be quoted in among each other.
        var spokenUntil = Date.distantPast
        for (index, entry) in near.enumerated() {
            let turn = entry.turn
            let start = max(turn.timestamp, spokenUntil)
            // Somebody who talks fast is done before the estimate says so.
            let room = index + 1 < near.count ? near[index + 1].turn.timestamp.timeIntervalSince(start) : .infinity
            let seconds = min(entry.seconds, max(room, entry.seconds * 0.4))
            let end = start.addingTimeInterval(seconds)
            spokenUntil = end
            let recordingID: String
            var offset = start.timeIntervalSince(calendar.startOfDay(for: start))
            if turn.source == .meeting, let session = turn.sessionId {
                recordingID = session.uuidString
                if let began = begun[session], start >= began { offset = start.timeIntervalSince(began) }
            } else {
                recordingID = "ambient-" + YapVibesDates.dayKey(for: start, calendar: calendar)
            }
            guard let span = YapTapeSpan(startSeconds: offset, endSeconds: offset + seconds) else { continue }
            heard.append(Heard(turnID: turn.id, moment: YapSpokenMoment(
                recordingID: recordingID, text: turn.text, startedAt: start, span: span,
                // From when it was really begun: the turn before it may have moved `start` past
                // the end of a lock.
                isSuppressed: lockedSpans.contains { $0.lowerBound <= end && turn.timestamp <= $0.upperBound }
            )))
        }
        return heard
    }
}

/// Decides about the shared items that nothing has been decided about yet.
public enum YapShareRationaleSettler {
    /// Returns whether anything was decided.
    ///
    /// While Privacy Lock is on, or there is no telling, nothing is. Once it is off again, an item
    /// saved before it went on is refused: what was said under the lock is among the turns by then,
    /// and only the item itself still tells that there was one (`privacyLockGeneration`). One that
    /// was saved under it has been refused already, by the share sheet.
    ///
    /// - Parameters:
    ///   - unlockedGeneration: `YapSharedStore.confirmedUnlockedGeneration`, now. Asked again for
    ///     each item, and once more before its words are written down.
    ///   - isStillThere: whether the item is still in the inbox. Asked after its words are written
    ///     down: of one that was deleted meanwhile they go again.
    ///   - turns: only asked for when there is an item to decide about.
    ///   - lockedSpans: when Privacy Lock was on, for the words from before the save.
    @discardableResult
    public static func settle(
        _ items: [YapShareInboxItem],
        in rationales: YapShareRationaleStore,
        now: Date = Date(),
        unlockedGeneration: () -> UInt64?,
        isStillThere: (UUID) -> Bool = { _ in true },
        turns: () -> [YapTranscriptTurn],
        meetings: () -> [YapMeetingSession] = { [] },
        lockedSpans: [ClosedRange<Date>] = [],
        calendar: Calendar = .current
    ) -> Bool {
        let due = items.filter {
            YapShareRationaleSource.isDue(savedAt: $0.createdAt, now: now) && rationales.load(id: $0.id) == nil
        }
        guard !due.isEmpty, unlockedGeneration() != nil else { return false }
        let spoken = turns(), recorded = meetings()
        var decided = false
        for item in due {
            guard let generation = unlockedGeneration() else { break }
            guard item.privacyLockGeneration == generation else {
                guard (try? rationales.refuse(id: item.id)) != nil else { continue }
                decided = true
                if !isStillThere(item.id) { try? rationales.remove(id: item.id) }
                continue
            }
            let heard = YapShareRationaleSource.heard(
                around: item.createdAt, turns: spoken, meetings: recorded, lockedSpans: lockedSpans, calendar: calendar
            )
            let saved = YapSavedItemRationaleAttacher.item(
                id: item.id,
                savedAt: item.createdAt,
                urls: item.canonicalURL.map { [$0] } ?? [],
                nearby: heard.map(\.moment),
                // There is no vault on this iPhone.
                locks: YapTapeLocks(privacyLocked: false, vaultLocked: false),
                isSensitiveMoment: false
            )
            guard unlockedGeneration() == generation else { break }
            let reach = YapSavedItemRationaleAttacher.windowSeconds
            let quotable = heard.filter { entry in
                let start = entry.moment.startedAt.timeIntervalSince(item.createdAt)
                return start <= reach && start + entry.moment.span.durationSeconds >= -reach
            }
            // One that could not be written is tried again the next time.
            let record = YapShareRationaleRecord(id: item.id, rationale: saved.rationale, turnIDs: quotable.map(\.turnID))
            guard (try? rationales.save(record)) != nil else { continue }
            decided = true
            if !isStillThere(item.id) { try? rationales.remove(id: item.id) }
        }
        return decided
    }
}
