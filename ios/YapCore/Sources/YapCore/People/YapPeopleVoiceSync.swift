import Foundation

/// People & Voices in step with the user's own Mac: `POST /v1/sync/voiceprints`, taken into the
/// store that People & Voices shows and matches against.
///
/// - Whoever turned Remember Voices off is left alone: the Mac is not even asked.
/// - Whoever never said either way, and has voices on their Mac, gets them, and Remember Voices
///   with them.
/// - Only somebody deleted one by one is deleted on the Mac. Turning Remember Voices off is about
///   this iPhone, and says nothing to anybody.
/// - Privacy Lock is read before anything is sent, before the answer is looked at, and before
///   anything is written.
///
/// It may take two requests. The first says what the Mac knows, and only then can this iPhone tell
/// who is new to it, who it still has that was deleted here, and whether it knows the user's voice.
public enum YapPeopleVoiceSync {
    /// Numbers only, so it can be logged.
    public struct Outcome: Equatable, Sendable {
        /// Remember Voices was turned on, because the Mac had voices.
        public var optedIn = false
        public var added = 0
        public var updated = 0
        /// Deleted here because they were on the Mac.
        public var removed = 0
        /// People the Mac was told of.
        public var sent = 0
        /// People the Mac was asked to delete.
        public var deleted = 0
        public init() {}
        public var changedPeople: Bool { optedIn || added + updated + removed > 0 }
    }

    static let maxRecords = 500

    /// Throws a `YapMacParityExtraFailure` when the Mac cannot be asked, `.unsupported` when it is
    /// from before it could do this. Nothing has changed here then.
    ///
    /// - Parameter isCurrent: whether this is still the Mac to sync with. Asked after every wait.
    @MainActor
    public static func run(
        with mac: YapPairedMac, over client: YapMacParityClient, library: YapPeopleLibrary, journal: YapSyncJournal?,
        now: Date = Date(), isCurrent: @MainActor () -> Bool = { true }
    ) async throws -> Outcome {
        var outcome = Outcome()
        let voices = library.voiceprints, macID = mac.id.uuidString
        try client.requireUnlocked()
        // Also when that cannot be read, as before the first unlock.
        guard !voices.hasOptedOut else { return outcome }
        var records = try voices.outgoing(to: macID, includingNew: false, includingYou: false)
        for round in 0..<2 {
            if round > 0, records.isEmpty { break }
            records = Array(records.prefix(maxRecords))
            try voices.noteSending(records, to: macID)
            let answer: YapVoiceprintsResponse = try await client.post(
                .voiceprints, YapVoiceprintsRequest(requestId: UUID().uuidString, records: records, selfProfiles: true), to: mac)
            // Unpaired, locked or called off while the Mac was answering.
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            var seen = Set<String>()
            let theirs = answer.records.elements.prefix(maxRecords).compactMap { $0.validated() }.filter { seen.insert($0.id).inserted }
            try client.requireUnlocked()
            guard let change = try library.take(theirs, from: macID, sent: Set(records.map(\.id)), willChange: { change in
                try journal?.record(
                    YapSyncJournal.changes(of: change), deviceID: macID, deviceName: mac.macName,
                    // Only a Mac the user has paired gets here.
                    deviceSymbol: mac.resolvedIconSymbolName, trust: .ownDevice, now: now)
                try client.requireUnlocked()
            }) else { return outcome }
            outcome.optedIn = outcome.optedIn || change.optsIn
            outcome.added += change.result.added
            outcome.updated += change.result.updated
            outcome.removed += change.removed.count
            outcome.sent += records.filter { !$0.isDeleted }.count
            outcome.deleted += records.filter(\.isDeleted).count
            // One that has the user's own voice keeps it, and so does one where it was deleted. One
            // that does not know what that is would take "You" for somebody of that name.
            records = change.tombstones + (try voices.outgoing(
                to: macID, includingNew: true,
                includingYou: answer.selfProfiles == true && !theirs.contains { $0.isSelfProfile == true }))
        }
        return outcome
    }
}
