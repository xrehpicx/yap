import Foundation

// Keeps Spotlight at what `YapSpotlightIndexPolicy` allows. Nothing here knows of CoreSpotlight:
// the app hands in the index itself, and no extension has one.

/// Spotlight was told, and has not said that it is done. It may still be.
public struct YapSpotlightNoAnswer: Error {
    public init() {}
}

/// The part of Spotlight that is Yap's. Everything here ends, one way or the other: what Spotlight
/// does not answer in time is a `YapSpotlightNoAnswer`.
public protocol YapSpotlightIndex: Sendable {
    /// Adds the entries, or replaces the ones with the same identifiers.
    func add(_ items: [YapSpotlightItem]) async throws
    func remove(_ identifiers: [String]) async throws
    func removeAll() async throws
}

/// What there is to find: the meetings recorded on this iPhone, the marks in them, and the
/// whiteboards and slides that were photographed.
public struct YapSpotlightContent: Equatable, Sendable {
    public var meetings: [YapSpotlightMeeting]
    public var moments: [YapSpotlightMoment]
    public var whiteboards: [YapSpotlightWhiteboard]

    public init(
        meetings: [YapSpotlightMeeting] = [], moments: [YapSpotlightMoment] = [], whiteboards: [YapSpotlightWhiteboard] = []
    ) {
        self.meetings = meetings
        self.moments = moments
        self.whiteboards = whiteboards
    }

    /// A meeting that is still being recorded is left out until it is over. One from a Mac is left to
    /// that Mac, and what Ambient Listening heard is left out altogether. A photo that is locked, or that something was painted
    /// over, is not described at all.
    public init(entries: [YapMeetingLibraryEntry], bookmarks: [YapMomentBookmark], visualMoments: [YapVisualMoment]) {
        meetings = entries.compactMap { entry in
            guard let session = entry.session, !entry.isAmbient, !entry.isRecording else { return nil }
            return YapSpotlightMeeting(
                id: session.id, title: entry.title, startedAt: entry.startedAt, durationSeconds: entry.durationSeconds,
                summary: entry.brief.summary, participants: entry.speakers.filter { !YapSpeakerLabel.isGenerated($0) },
                isLocked: entry.isLocked
            )
        }
        moments = bookmarks.compactMap { bookmark in
            guard bookmark.source == .meeting, let meeting = bookmark.sessionId else { return nil }
            return YapSpotlightMoment(
                id: bookmark.id, meetingID: meeting, timestamp: bookmark.timestamp, offsetSeconds: bookmark.offsetSeconds
            )
        }
        whiteboards = visualMoments.compactMap { moment in
            guard moment.kind.isMeetingMaterial, !moment.isLocked, !moment.isRedacted,
                  let caption = moment.trimmedCaption ?? moment.trimmedOCRText else { return nil }
            return YapSpotlightWhiteboard(
                id: moment.id, meetingID: moment.meetingId, capturedAt: moment.capturedAt, caption: caption
            )
        }
    }
}

/// Writes to the index, one thing after the other, and empties it the moment Privacy Lock is on.
///
/// Nobody knows what an earlier run left in there, so the first thing it does is empty it. From
/// then on it knows what it has, and only what changed is written. The lock is asked again before
/// every write and after the last one. An index that could not be emptied is tried again until it
/// was, however long that takes, and nothing is added before that. Only with the lock off, a
/// Spotlight that was told to empty itself and does not answer is taken to have heard.
public actor YapSpotlightIndexer {
    static let batchSize = 100

    private let index: any YapSpotlightIndex
    private let isPrivacyLocked: @Sendable () -> Bool
    private let retryDelay: TimeInterval
    /// What is in the index, by identifier.
    private var indexed: [String: YapSpotlightItem] = [:]
    private var waiting: YapSpotlightContent?
    private var mustPurge = true
    /// Spotlight itself has said that nothing is in there, and nothing was added since. Having been
    /// told to empty itself is not that: `indexed` only knows what this run put there.
    private var isConfirmedEmpty = false
    private var isRunning = false
    private var retry: Task<Void, Never>?
    /// Since the last time that something worked.
    private var failures = 0

    private enum Outcome {
        case written
        /// The lock came on meanwhile.
        case locked
        case failed
    }

    /// - Parameter isPrivacyLocked: the lock as it is right now, read again each time. When there is
    ///   no telling it has to say that it is on.
    public init(
        index: any YapSpotlightIndex, retryDelay: TimeInterval = 30, isPrivacyLocked: @escaping @Sendable () -> Bool
    ) {
        self.index = index
        self.retryDelay = retryDelay
        self.isPrivacyLocked = isPrivacyLocked
    }

    /// This is what there is now.
    public func update(_ content: YapSpotlightContent) async {
        waiting = content
        await run()
    }

    /// Privacy Lock came on: everything goes, now.
    ///
    /// - Parameter again: also when Spotlight has said that nothing is left. It can go on showing
    ///   what it has let go of.
    public func purge(again: Bool = false) async {
        // Nobody but this writes to it: an index that said it is empty still is.
        guard again || isRunning || mustPurge || !indexed.isEmpty || !isConfirmedEmpty else { return }
        mustPurge = true
        // What failed before is no reason to wait longer with this.
        failures = 0
        // Unless it is off again by now, and what waits is from after that.
        if isPrivacyLocked() { waiting = nil }
        guard isRunning else { return await run() }
        // Something is being written, and may take its time. The index is not left as it is for that
        // long; whatever still comes through is taken out behind it, so this confirms nothing.
        let known = indexed.keys.sorted()
        if !known.isEmpty { try? await index.remove(known) }
        try? await index.removeAll()
    }

    private func run() async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        // This is that try. If it fails too, it says itself when the next one is.
        retry?.cancel()
        retry = nil
        while true {
            if mustPurge {
                mustPurge = false
                guard await empty() else {
                    mustPurge = true
                    return retryLater()
                }
                continue
            }
            guard let content = waiting else { return }
            waiting = nil
            let directive = YapSpotlightIndexPolicy.directive(
                meetings: content.meetings, moments: content.moments, whiteboards: content.whiteboards,
                indexed: Set(indexed.keys), isPrivacyLocked: isPrivacyLocked(),
                // An iPhone has no vault, and the switch is the one iOS has for every app.
                isVaultLocked: false, spotlightIndexingEnabled: true
            )
            switch directive {
            case .purgeAll:
                if !indexed.isEmpty || !isConfirmedEmpty { mustPurge = true }
            case .update(let items, let removing):
                switch await write(items, removing: removing) {
                case .written:
                    failures = 0
                case .locked:
                    mustPurge = true
                case .failed:
                    // There is no telling what is in it: from the start, unless something newer waits.
                    mustPurge = true
                    waiting = waiting ?? content
                    return retryLater()
                }
            }
        }
    }

    /// By name first: Spotlight answers that at once, when it may take its time over the rest.
    private func empty() async -> Bool {
        let known = indexed.keys.sorted()
        if !known.isEmpty, (try? await index.remove(known)) != nil {
            known.forEach { indexed[$0] = nil }
        }
        do {
            try await index.removeAll()
            isConfirmedEmpty = true
        } catch is YapSpotlightNoAnswer {
            guard indexed.isEmpty, !isPrivacyLocked() else { return false }
        } catch {
            return false
        }
        indexed = [:]
        return true
    }

    private func write(_ items: [YapSpotlightItem], removing: [String]) async -> Outcome {
        do {
            if !removing.isEmpty {
                try await index.remove(removing)
                removing.forEach { indexed[$0] = nil }
            }
            let changed = items.filter { indexed[$0.uniqueIdentifier] != $0 }
            for start in stride(from: 0, to: changed.count, by: Self.batchSize) {
                guard !mustPurge, !isPrivacyLocked() else { return .locked }
                let batch = Array(changed[start..<min(start + Self.batchSize, changed.count)])
                // Counted as in there before it is known to be: half of it may be.
                batch.forEach { indexed[$0.uniqueIdentifier] = $0 }
                isConfirmedEmpty = false
                try await index.add(batch)
            }
            return isPrivacyLocked() ? .locked : .written
        } catch {
            return .failed
        }
    }

    /// For tests.
    var isRetryPending: Bool { retry != nil }

    /// Later each time, up to half an hour.
    private func retryLater() {
        let delay = min(max(0, retryDelay) * pow(2, Double(min(failures, 6))), 1_800)
        failures += 1
        retry?.cancel()
        retry = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            retry = nil
            await run()
        }
    }
}
