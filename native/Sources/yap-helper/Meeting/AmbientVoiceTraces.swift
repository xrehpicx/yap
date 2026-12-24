import Foundation

/// What a conversation has taught Yap about voices, outside the conversation's own folder. The vault
/// seals the folder; without this, whose voice was in it, under which title and in which words they
/// talk would stay readable beside it.
///
/// So nothing is learned from a sealed conversation, and what was learned from one before it was
/// sealed is forgotten: Voice ID samples, speaking habits, answers about guesses, what is agreed with
/// an iPhone, and the copies Sync History keeps for taking a change back.
enum AmbientVoiceTraces {
    /// Every conversation that is sealed now.
    static func sealedSessions(root: URL) -> Set<String> {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return Set(folders.filter { AmbientVault.isSessionEncrypted(in: $0) }.map(\.lastPathComponent))
    }

    static func isSealed(_ sessionId: String?, root: URL) -> Bool {
        guard let sessionId, SessionFolder.isSafeName(sessionId) else { return false }
        return AmbientVault.isSessionEncrypted(in: MeetingStore.sessionDirectory(id: sessionId, root: root))
    }

    /// `true` for an Ambient conversation, else nil, as `VoiceSample.fromAmbient` has it.
    static func mark(_ sessionId: String?, root: URL) -> Bool? {
        guard let sessionId, SessionFolder.isSafeName(sessionId) else { return nil }
        let dir = MeetingStore.sessionDirectory(id: sessionId, root: root)
        let isAmbient = MeetingStore.loadSummary(in: dir)?.isAmbient ?? MeetingStore.loadTranscript(in: dir)?.isAmbient
        return isAmbient == true ? true : nil
    }

    /// Forgets what sealed conversations taught. Run whenever one is sealed, and when Yap starts:
    /// what could not be done the last time, as when a file was in use, is done then.
    ///
    /// - Parameters:
    ///   - also: sealed just now, under an id its folder may not be named after.
    ///   - includingDeleted: also what Ambient conversations taught that are deleted by now. There
    ///     is nothing left of those to seal, so with the vault on nothing is left of this either.
    /// - Returns: false when something may be left.
    @discardableResult
    static func sweep(root: URL = MeetingStore.rootDirectory, also: Set<String> = [], includingDeleted: Bool = false) -> Bool {
        guard !TestDataGuard.refusesToTouch(root) else { return true }
        var sealed = sealedSessions(root: root).union(also)
        if includingDeleted {
            sealed.formUnion(SpeakerVoiceprintStore.load(root: root).flatMap { entry in
                entry.samples.filter { $0.fromAmbient == true }.compactMap(\.meetingId) + [entry.ambientSessionId].compactMap { $0 }
            }.filter { SessionFolder.isSafeName($0) && !FileManager.default.fileExists(atPath: MeetingStore.sessionDirectory(id: $0, root: root).path) })
        }
        guard !sealed.isEmpty else { return true }
        // One date for a profile and for the copies of it, so that they are still told to be the same.
        let stamp = ISO8601DateFormatter().string(from: Date())
        var isDone = true
        do {
            let gone = try forgetSamples(of: sealed, stamp: stamp, root: root)
            SpeakerAdaptationStore(root: root).delete(profileIds: gone)
            let people = PeopleVoicesStore(root: root)
            gone.forEach { people.forget(profileId: $0) }
        } catch {
            isDone = false
        }
        SpeakerAdaptationStore(root: root).forget(sessionIds: sealed)
        PeopleVoicesStore(root: root).forget(sessionIds: sealed)
        do {
            try PhoneSyncVoiceprintLedger(root: root).refresh()
            try SyncProvenanceLedger.forMeetings(root).forgetVoices(of: sealed, stamp: stamp)
        } catch {
            isDone = false
        }
        if !forgetUndoCopies(of: sealed, root: root) { isDone = false }
        if !isDone { Log.info("vault: some of what sealed moments taught about voices is still to be forgotten") }
        return isDone
    }

    /// Returns the ids of the profiles there was nothing else to.
    private static func forgetSamples(of sealed: Set<String>, stamp: String, root: URL) throws -> Set<String> {
        try MeetingStore.withSpeakerReviewLock {
            let before = try SpeakerVoiceprintStore.loadThrowing(root: root)
            func isNamedThere(_ entry: SpeakerVoiceprintStore.Entry) -> Bool { entry.ambientSessionId.map(sealed.contains) == true }
            guard before.contains(where: { $0.hasSamples(from: sealed) || isNamedThere($0) }) else { return [] }
            var after = before.map { $0.withoutSamples(from: sealed, stamp: stamp) }
            // A name nothing else is known of is from the sealed conversation too. Unless somebody of
            // that name is in one that can still be read.
            let bare = zip(before, after).filter { ($0.samples != $1.samples || isNamedThere($0)) && $1.isBare }.map(\.1)
            let known = bare.isEmpty ? [] : readableNames(root: root, except: sealed)
            let gone = Set(bare.filter { !known.contains($0.name.lowercased()) }.map(\.id))
            after.removeAll { gone.contains($0.id) }
            for i in after.indices where isNamedThere(after[i]) { after[i].ambientSessionId = nil }
            try SpeakerVoiceprintStore.saveThrowing(after, root: root)
            return gone
        }
    }

    /// A sample that made room for another one is kept for `undo` in the folder of the conversation
    /// where that happened, which may not be the one it is from.
    private static func forgetUndoCopies(of sealed: Set<String>, root: URL) -> Bool {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        var isDone = true
        for dir in folders where !sealed.contains(dir.lastPathComponent) {
            guard SpeakerOperationJournal.hasDisplacedVoices(of: sealed, in: dir) else { continue }
            // Being written to: the next time.
            guard let lock = MeetingStore.acquireSessionLock(in: dir) else {
                isDone = false
                continue
            }
            defer { lock.release() }
            do { try SpeakerOperationJournal.forgetDisplacedVoices(of: sealed, in: dir) } catch { isDone = false }
        }
        return isDone
    }

    /// The profiles another Mac may have a copy of. With the vault on, nothing of them that is from
    /// Ambient, sealed or not.
    static func shareable(root: URL = MeetingStore.rootDirectory, isVaultOn: Bool) -> [SpeakerVoiceprintStore.Entry] {
        let entries = SpeakerVoiceprintStore.load(root: root)
        guard isVaultOn else { return entries }
        // One that cannot be told is taken for Ambient.
        let heardIn = Set(entries.flatMap(\.samples).compactMap(\.meetingId)).filter(SessionFolder.isSafeName)
        let ambient = heardIn.filter { id in
            let dir = MeetingStore.sessionDirectory(id: id, root: root)
            return FileManager.default.fileExists(atPath: dir.path) && MeetingStore.loadSummary(in: dir)?.isAmbient != false
        }
        let (left, ambientOnly) = SpeakerVoiceprintStore.Entry.withoutAmbient(entries, ambient: ambient)
        return left.filter { !ambientOnly.contains($0.id) }
    }

    private static func readableNames(root: URL, except sealed: Set<String>) -> Set<String> {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return Set(folders.filter { !sealed.contains($0.lastPathComponent) }.compactMap(MeetingStore.loadSummary(in:))
            .filter { !$0.isEncrypted }.flatMap(\.speakerNames).map { $0.lowercased() })
    }
}

extension SpeakerVoiceprintStore.Entry {
    func hasSamples(from sessions: Set<String>) -> Bool { samples.contains { $0.meetingId.map(sessions.contains) == true } }

    /// Without what these conversations taught. The same entry when that was nothing.
    func withoutSamples(from sessions: Set<String>, stamp: String) -> Self {
        guard hasSamples(from: sessions) else { return self }
        return keeping(samples.filter { $0.meetingId.map(sessions.contains) != true }, stamp: stamp)
    }

    func keeping(_ samples: [SpeakerVoiceprintStore.VoiceSample], stamp: String) -> Self {
        var entry = self
        entry.samples = samples
        entry.centroid = SpeakerVoiceprintStore.recomputeCentroid(from: samples)
        entry.sampleCount = samples.count
        entry.updatedAt = stamp
        return entry
    }

    /// There is a name, and nothing the user added to it.
    var isBare: Bool {
        samples.isEmpty && !isSelfProfile && role == nil && notes == nil && colorHex == nil && linkedDeviceId == nil
            && linkedYapperID == nil
    }

    /// As they may be shown or shared while the vault is on: without samples from Ambient, sealed or
    /// not, and with no trace of who is known from there alone. `ambient`: its conversations, for
    /// samples that were learned before Yap noted where they are from.
    static func withoutAmbient(_ entries: [Self], ambient: Set<String>) -> (entries: [Self], ambientOnly: Set<String>) {
        var ambientOnly = Set<String>()
        let out = entries.map { entry -> Self in
            if entry.isBare, entry.ambientSessionId != nil { ambientOnly.insert(entry.id) }
            let kept = entry.samples.filter { $0.fromAmbient != true && $0.meetingId.map(ambient.contains) != true }
            guard kept.count != entry.samples.count else { return entry }
            let left = entry.keeping(kept, stamp: entry.updatedAt)
            if left.isBare { ambientOnly.insert(entry.id) }
            return left
        }
        return (out, ambientOnly)
    }
}
