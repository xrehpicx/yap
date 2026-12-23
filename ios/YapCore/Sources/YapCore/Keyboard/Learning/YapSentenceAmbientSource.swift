import Foundation

// What the sentence engine may know of what was heard, dictated and promised lately. It is
// read out of the shared store, handed over as a few short lines, and never written down.

extension YapSentencePredictionEngine {
    /// How far back "lately" goes.
    static let ambientWindow: TimeInterval = 7 * 86_400
    static let maximumAmbientTurns = 160
    static let maximumDictations = 20
    static let maximumSnippetCharacters = 240

    /// Short lines from the store for `updateAmbientContext(snippets:)`, what matters most
    /// first: promises that are still open, what was left to do and decided in Ambient's
    /// moments (marked ones before the others), what each was about, and the last dictations.
    ///
    /// Empty with Privacy Lock on, and where there is no telling whether it is. Nothing is
    /// taken from a moment that is locked with Touch ID on the Mac, from anything said while
    /// one was going on, or from the Mac at all while it withholds its Ambient moments. A line
    /// that looks like a password, a code or an address is left out.
    ///
    /// It reads a few files, none of them larger than 4 MB: call it off the main thread, when
    /// the keyboard appears.
    public static func extractAmbientPhrases(from store: YapSharedStore) -> [String] {
        extractAmbientPhrases(from: store, now: Date())
    }

    static func extractAmbientPhrases(from store: YapSharedStore, now: Date) -> [String] {
        let files = YapDrawerSharedFiles(store: store)
        guard let generation = files.unlockedGeneration() else { return [] }
        let since = now.addingTimeInterval(-ambientWindow)

        var lines = autoreleasepool { openPromises(in: store.containerURL) }
        // Extract lightweight interval + summary data from vibes and drop the full decoded
        // snapshot immediately so vibes, turns, and history are never resident simultaneously
        // inside the ~60 MB keyboard extension jetsam ceiling.
        let vibesSummary: (locked: [ClosedRange<Date>], unlockedMac: [ClosedRange<Date>], summaryLines: [String]) = autoreleasepool {
            let vibes = (try? files.vibes()) ?? nil
            return (
                locked: lockedIntervals(vibes),
                unlockedMac: unlockedMacIntervals(vibes),
                summaryLines: summaries(vibes, since: since)
            )
        }
        lines += autoreleasepool {
            moments(files, locked: vibesSummary.locked, unlockedMac: vibesSummary.unlockedMac, since: since)
        }
        lines += vibesSummary.summaryLines
        lines += autoreleasepool {
            let dictations = ((try? files.history()) ?? []).prefix(maximumDictations).filter { $0.createdAt >= since }
            return dictations.map(\.formattedText)
        }

        var seen = Set<String>()
        var safe: [String] = []
        for line in lines where safe.count < maximumAmbientPhrases {
            guard let text = YapSensitiveText.redacted(String(line.prefix(maximumSnippetCharacters * 4))) else { continue }
            let short = String(YapEcosystemText.singleLine(text).prefix(maximumSnippetCharacters))
            guard !short.isEmpty, seen.insert(short.lowercased()).inserted else { continue }
            safe.append(short)
        }
        // The lock went on while the files were being read, or was on for a moment.
        return files.unlockedGeneration() == generation ? safe : []
    }

    /// The promises `YapCrossDeviceOpenLoopTracker` still has open.
    private static func openPromises(in container: URL) -> [String] {
        let url = container.appendingPathComponent("mac-parity/\(YapCrossDeviceOpenLoopTracker.fileName)", isDirectory: false)
        let loops = YapLockedJSONFile<[YapLossyCodable<YapOpenLoop>]>(url: url).read() ?? []
        return loops.compactMap(\.value).filter { $0.status == .open }
            .sorted { $0.createdAt > $1.createdAt }.prefix(12).map(\.summary)
    }

    private static func moments(
        _ files: YapDrawerSharedFiles,
        locked: [ClosedRange<Date>],
        unlockedMac: [ClosedRange<Date>],
        since: Date
    ) -> [String] {
        let all: [YapTranscriptTurn] = (try? files.turns()) ?? []
        let turns = all.filter { turn in
            guard turn.source == .ambient, turn.timestamp >= since else { return false }
            guard !locked.contains(where: { $0.contains(turn.timestamp) }) else { return false }
            if turn.origin != nil {
                return unlockedMac.contains { $0.contains(turn.timestamp) }
            }
            return true
        }
        guard !turns.isEmpty else { return [] }
        let recent = Array(turns.sorted { $0.timestamp < $1.timestamp }.suffix(maximumAmbientTurns))
        let days = YapAmbientTimeline.days(turns: recent, bookmarks: (try? files.bookmarks()) ?? [])
        let episodes = days.flatMap(\.items).compactMap { item -> YapAmbientEpisode? in
            if case .episode(let episode) = item { return episode }
            return nil
        }
        // Newest first already. What the user marked, they thought worth keeping.
        let ordered = episodes.filter { !$0.bookmarks.isEmpty } + episodes.filter(\.bookmarks.isEmpty)
        let toDo = ordered.flatMap { $0.openLoops + $0.decisions }.filter { !$0.hasSuffix("?") }
        return toDo + ordered.map(\.headline)
    }

    /// What the Mac made of its own Ambient moments.
    private static func summaries(_ vibes: YapVibesSnapshot?, since: Date) -> [String] {
        guard let vibes, !vibes.ambientLocked else { return [] }
        return vibes.meetings
            .filter { $0.isAmbient && !$0.isLocked && ($0.createdDate ?? .distantPast) >= since }
            .prefix(10)
            .flatMap { $0.highlights.prefix(3) + [$0.summary].compactMap { $0 } }
    }

    private static func lockedIntervals(_ vibes: YapVibesSnapshot?) -> [ClosedRange<Date>] {
        (vibes?.meetings ?? []).filter(\.isLocked).compactMap { moment in
            guard let start = moment.createdDate else { return nil }
            let length = moment.durationSeconds.isFinite ? min(max(moment.durationSeconds, 0), 86_400) : 86_400
            // A minute either side: the two clocks need not agree.
            return start.addingTimeInterval(-60)...start.addingTimeInterval(length + 60)
        }
    }

    private static func unlockedMacIntervals(_ vibes: YapVibesSnapshot?) -> [ClosedRange<Date>] {
        guard let vibes, !vibes.ambientLocked else { return [] }
        return vibes.meetings.filter { $0.isAmbient && !$0.isLocked }.compactMap { moment in
            guard let start = moment.createdDate else { return nil }
            let length = moment.durationSeconds.isFinite ? min(max(moment.durationSeconds, 0), 86_400) : 0
            // A minute either side: the two clocks need not agree.
            return start.addingTimeInterval(-60)...start.addingTimeInterval(length + 60)
        }
    }

    /// Reads the store and takes over what is in it now. Off the main thread.
    public func refreshAmbientContext(from store: YapSharedStore) {
        guard useAmbientContextForPredictions, isLearningEnabled, !isPrivacyLocked else { return }
        updateAmbientContext(snippets: Self.extractAmbientPhrases(from: store))
    }

    /// Takes in what was learned before and what is in the store now: for an engine that was made
    /// with nothing read, each time the keyboard appears. Off the main thread.
    ///
    /// - Returns: `false` when the store has Privacy Lock on, or there is no telling whether it
    ///   is. Nothing was read then, and nothing may be learned: turn `isPrivacyLocked` on.
    public func load(from store: YapSharedStore) -> Bool {
        guard !isPrivacyLocked, !YapDrawerSharedFiles(store: store).isPrivacyLocked else { return false }
        refresh()
        refreshAmbientContext(from: store)
        return true
    }
}

public extension YapSharedStore {
    /// Where the keyboard's learned sentences are kept.
    var sentenceModelURL: URL {
        YapSentencePredictionEngine.storageURL(inContainer: containerURL)
    }

    /// The sentence engine for this store, with Privacy Lock and "Use Ambient context" as they
    /// are saved, and Ambient's phrases in it. It reads files: make it off the main thread,
    /// and keep its `isPrivacyLocked` and `useAmbientContextForPredictions` as the settings
    /// are from then on.
    func makeSentencePredictionEngine(isLearningEnabled: Bool = true) -> YapSentencePredictionEngine {
        let engine = YapSentencePredictionEngine(
            storageURL: sentenceModelURL,
            isLearningEnabled: isLearningEnabled,
            isPrivacyLocked: YapDrawerSharedFiles(store: self).isPrivacyLocked,
            useAmbientContextForPredictions: loadKeyboardPreferences().useAmbientContextForPredictions
        )
        engine.refreshAmbientContext(from: self)
        return engine
    }

    /// The same engine with nothing in it yet, for the main thread: no file is read. Give it what
    /// there is with `load(from:)`, off the main thread.
    func makeUnloadedSentencePredictionEngine(
        isLearningEnabled: Bool = true, useAmbientContextForPredictions: Bool = true
    ) -> YapSentencePredictionEngine {
        YapSentencePredictionEngine(
            storageURL: sentenceModelURL,
            isLearningEnabled: isLearningEnabled,
            useAmbientContextForPredictions: useAmbientContextForPredictions,
            loadsNow: false
        )
    }
}
