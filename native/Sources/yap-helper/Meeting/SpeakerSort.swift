import CryptoKit
import Foundation

// Sorting out who is who in saved transcripts, from the command line (`yap speakers`).
//
// Built for coding agents as much as for people, so it is careful with both. An agent, which is
// anybody who has not shown to be the user, may say who it thinks somebody is. That name waits for
// the user behind a `?`, like Yap's own guesses. It may not touch a name the user gave, and nothing
// it does ever reaches a Voice ID. Nobody can say there that a voice is the user's own. Every change
// is one line in a journal that is only ever added to, and can be taken back.
//
// Quick Sort in Yap's window goes through the same journal (`People/QuickSortDesk.swift`). What only
// the user may do is marked `inApp`, which the command line never passes.

// MARK: - Journal

/// One thing done to the speakers of one session.
struct SpeakerOperation: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case assign, merge, skip, undo
        // Only from Yap's own window.
        /// This voice is the user.
        case assignSelf
        /// A television or a crowd: never asked about again.
        case notAPerson
        /// The user agrees with two voices an agent took for one.
        case approve
        /// This was not the person it was named after.
        case split
    }

    struct Actor: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case user, agent }
        var kind: Kind
        var name: String?

        static let user = Actor(kind: .user, name: nil)
        static func agent(_ name: String) -> Actor { Actor(kind: .agent, name: name) }
        /// Somebody at the command line who did not say, or could not show, that they are the user.
        static let cli = agent("cli")
        var isAgent: Bool { kind == .agent }
    }

    enum Approval: String, Codable, Sendable {
        case applied
        /// Done, and shown with a `?` until the user agrees.
        case pendingApproval
    }

    /// How one speaker was shown.
    struct SpeakerState: Codable, Equatable, Sendable {
        var id: String
        var label: String
        /// False for a placeholder and for a `?` guess.
        var isConfirmed: Bool
        var isYou: Bool
        var turnIds: [String]
    }

    /// What `undo` needs. It lives in the session's own folder and is deleted, or sealed, with it.
    struct Inverse: Codable, Equatable, Sendable {
        /// The transcript as it was. Nil when it was not changed (`skip`).
        var transcript: MeetingTranscriptDocument?
        /// Voice ID samples a name given by the user added, to be taken out again. Whole, because one
        /// that is recorded again later keeps its id and is no longer this operation's.
        var addedVoices: [SpeakerVoiceprintStore.VoiceSample]?
        /// The samples that made room for them, or were overwritten.
        var displacedVoices: [DisplacedVoice]?
        /// The Voice ID profile that did not exist before.
        var createdProfileId: String?
        /// The turns that went from one speaker to another.
        var movedTurns: [MovedTurn]?
        /// What the user had called these speakers by hand, as the manifest says it.
        var manualNames: [String: String]?
    }

    /// A sample a Voice ID had before, and where in it.
    struct DisplacedVoice: Codable, Equatable, Sendable {
        var index: Int
        var sample: SpeakerVoiceprintStore.VoiceSample
        /// What was written over it. Nil when it was dropped.
        var replacedBy: SpeakerVoiceprintStore.VoiceSample?
    }

    struct MovedTurn: Codable, Equatable, Sendable {
        var id: String
        var from: String
        var to: String
    }

    var operationId: String
    var kind: Kind
    var actor: Actor
    var at: String
    var sessionId: String
    /// Every speaker this changed: also the one a voice disappeared into.
    var clusterIds: [String]
    var approval: Approval
    var baseTranscriptHash: String
    var resultTranscriptHash: String
    var before: [SpeakerState]
    var after: [SpeakerState]
    var inverse: Inverse?
    var reason: String?
    /// The operation this one takes back.
    var undoes: String?
    /// What was left as it is, and why.
    var note: String?
}

/// `speaker-operations.jsonl` in the folder of the session it is about.
enum SpeakerOperationJournal {
    static let fileName = "speaker-operations.jsonl"

    static func load(in dir: URL) -> [SpeakerOperation] {
        guard let folder = try? SessionFolder(dir), let data = try? folder.read(fileName) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(SpeakerOperation.self, from: Data($0)) }
    }

    static func append(_ operation: SpeakerOperation, in dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try SessionFolder(dir).append(encoder.encode(operation) + Data([0x0A]), to: fileName, sync: true)
    }

    /// Removes the journal, sealed or not. It keeps the transcript as it was for `undo`, so when
    /// words are erased from that transcript for good, the way back has to go as well.
    static func erase(in dir: URL) {
        guard let folder = try? SessionFolder(dir) else { return }
        for name in [fileName, AmbientVault.encryptedURL(for: fileName, in: dir).lastPathComponent] {
            try? folder.remove(name)
        }
    }

    private static func isDisplaced(_ voice: SpeakerOperation.DisplacedVoice, from sessions: Set<String>) -> Bool {
        [voice.sample.meetingId, voice.replacedBy?.meetingId].contains { $0.map(sessions.contains) == true }
    }

    static func hasDisplacedVoices(of sessions: Set<String>, in dir: URL) -> Bool {
        // Few journals have any, and each line has a whole transcript in it.
        guard let folder = try? SessionFolder(dir), let data = try? folder.read(fileName), data.range(of: Data("displacedVoices".utf8)) != nil
        else { return false }
        return load(in: dir).contains { $0.inverse?.displacedVoices?.contains { isDisplaced($0, from: sessions) } == true }
    }

    /// Takes voices of these conversations out of what `undo` would put back. Every line stays, and
    /// one that cannot be read as it is. The caller holds the session's lock.
    static func forgetDisplacedVoices(of sessions: Set<String>, in dir: URL) throws {
        let folder = try SessionFolder(dir)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.outputFormatting = [.sortedKeys]
        var out = Data()
        for raw in try folder.read(fileName).split(separator: 0x0A) {
            var line = Data(raw)
            if var operation = try? decoder.decode(SpeakerOperation.self, from: line),
               operation.inverse?.displacedVoices?.contains(where: { isDisplaced($0, from: sessions) }) == true {
                operation.inverse?.displacedVoices?.removeAll { isDisplaced($0, from: sessions) }
                line = try encoder.encode(operation)
            }
            out += line + Data([0x0A])
        }
        try folder.write(out, to: fileName)
    }

    /// Operations nobody has taken back.
    static func standing(_ operations: [SpeakerOperation]) -> [SpeakerOperation] {
        let undone = Set(operations.compactMap(\.undoes))
        return operations.filter { $0.kind != .undo && !undone.contains($0.operationId) }
    }
}

// MARK: - Queue

/// One voice nobody has put a name to yet.
struct SpeakerQueueItem: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        /// `Speaker 3`.
        case unsorted
        /// Yap's own guess, shown with a `?`.
        case guess
        /// An agent's answer, waiting for the user.
        case pendingApproval
        case skipped
    }

    struct Interval: Codable, Equatable, Sendable {
        var segmentId: String
        var start: Double
        var end: Double
        var text: String?
    }

    struct Candidate: Codable, Equatable, Sendable {
        var profileId: String
        var name: String
        var score: Double
        /// The user's own profile. An agent may not pick it.
        var isSelf: Bool
    }

    /// `<session>:<cluster>`, which every command takes.
    var id: String
    var sessionId: String
    var sessionTitle: String
    var createdAt: String
    var clusterId: String
    var label: String
    var state: State
    var transcriptHash: String
    /// Short form of the hash: changes whenever the transcript does.
    var transcriptRevision: String
    var turnCount: Int
    var cleanSeconds: Double
    var overlapRatio: Double
    var farFieldRatio: Double
    var diarizerConfidence: Double?
    /// The longest clean turns, longest first.
    var sampleIntervals: [Interval]
    /// The recording on this Mac, when it is still there.
    var audioPath: String?
    /// Older recordings: transcript time `t` plays at `t - audioOffsetSeconds`.
    var audioOffsetSeconds: Double?
    var candidates: [Candidate]
}

struct SpeakerSort {
    struct Failure: LocalizedError, Equatable {
        enum Code: String { case usage, notFound, ambiguous, refused, changed, busy }
        var code: Code
        var message: String
        var errorDescription: String? { message }

        init(_ code: Code, _ message: String) {
            self.code = code
            self.message = message
        }
    }

    static let maxSamples = 5
    static let maxCandidates = 5

    var root: URL = MeetingStore.rootDirectory
    var now: () -> Date = Date.init

    struct Session {
        var dir: URL
        var doc: MeetingTranscriptDocument
        var hash: String
        var operations: [SpeakerOperation]
    }

    // MARK: Reading

    static func transcriptHash(in dir: URL) -> String? {
        guard let folder = try? SessionFolder(dir), let data = try? folder.read("transcript.json") else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func read(_ dir: URL) -> Session? {
        // Read between two looks at the hash, so the two belong together.
        guard !AmbientVault.isSessionEncrypted(in: dir), let hash = Self.transcriptHash(in: dir),
              let doc = MeetingStore.loadTranscript(in: dir), doc.id == dir.lastPathComponent,
              Self.transcriptHash(in: dir) == hash
        else { return nil }
        return Session(dir: dir, doc: doc, hash: hash, operations: SpeakerOperationJournal.load(in: dir))
    }

    func sessionFolders() -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    private func session(matching prefix: String) throws -> Session {
        let folders = sessionFolders()
        let exact = folders.filter { $0.lastPathComponent == prefix }
        let found = exact.isEmpty ? folders.filter { !prefix.isEmpty && $0.lastPathComponent.hasPrefix(prefix) } : exact
        guard let dir = found.first else { throw Failure(.notFound, "no session matching \"\(prefix)\"") }
        guard found.count == 1 else {
            throw Failure(.ambiguous, "\"\(prefix)\" matches \(found.count) sessions; use more of the id")
        }
        guard let session = read(dir) else {
            throw Failure(.notFound, "session \(dir.lastPathComponent) has no transcript that can be read (still recording, or encrypted)")
        }
        return session
    }

    /// `id` is `<session>:<cluster>`, or one of the two with the other beside it.
    private func locate(_ id: String?, session: String?, cluster: String?) throws -> (Session, MeetingSpeaker) {
        var session = session, cluster = cluster
        if let id {
            let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                (session, cluster) = (parts[0], cluster ?? parts[1])
            } else if cluster != nil {
                session = session ?? id
            } else {
                cluster = id
            }
        }
        guard let cluster else { throw Failure(.usage, "which speaker? Give <session>:<cluster>, or --cluster <id>") }
        guard let session else {
            throw Failure(.usage, "\"\(cluster)\" is only unique inside a session. Give <session>:\(cluster), or --session <id>")
        }
        let found = try self.session(matching: session)
        guard let speaker = found.doc.speakers.first(where: { $0.id == cluster }) else {
            throw Failure(.notFound, "session \(found.doc.id) has no speaker \"\(cluster)\"")
        }
        return (found, speaker)
    }

    static func isConfirmed(_ id: String, in doc: MeetingTranscriptDocument) -> Bool {
        doc.agentSpeakerEdits?[id]?.kind != .assign && doc.activeSuggestion(for: id) == nil
            && !MeetingSpeaker.isUnnamedLabel(doc.resolvedLabel(for: id))
    }

    func item(_ speaker: MeetingSpeaker, in session: Session, entries: [SpeakerVoiceprintStore.Entry]) -> SpeakerQueueItem? {
        let doc = session.doc
        guard speaker.id != AmbientDiarizationGuard.unknownSpeakerId, !speaker.isYou, speaker.id != "YOU",
              !doc.isMarkedUnknown(speaker.id)
        else { return nil }
        let state: SpeakerQueueItem.State
        if doc.agentSpeakerEdits?[speaker.id] != nil {
            state = .pendingApproval
        } else if Self.isConfirmed(speaker.id, in: doc) {
            return nil
        } else if SpeakerOperationJournal.standing(session.operations).contains(where: { $0.kind == .skip && $0.clusterIds == [speaker.id] }) {
            state = .skipped
        } else {
            state = doc.activeSuggestion(for: speaker.id) == nil ? .unsorted : .guess
        }
        return describe(speaker, state: state, in: session, entries: entries)
    }

    private func describe(
        _ speaker: MeetingSpeaker, state: SpeakerQueueItem.State, in session: Session,
        entries: [SpeakerVoiceprintStore.Entry]
    ) -> SpeakerQueueItem {
        let doc = session.doc
        let turns = doc.segments.filter { $0.speakerId == speaker.id && !$0.isPeerMuted }
        let total = turns.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        let clean = turns.reduce(0.0) { $0 + AmbientDiarizationGuard.cleanSeconds(of: $1) }
        let far = turns.reduce(0.0) {
            $0 + AmbientPresenceLog.overlap($1.start, $1.end, with: doc.ambientPresence?.farField ?? [])
        }
        let voice = SpeakerVoiceprintStore.unit(
            speaker.embedding ?? MeetingStore.loadSpeakerEmbeddings(in: session.dir)[speaker.id])
        var candidates: [SpeakerQueueItem.Candidate] = []
        if let voice {
            for entry in entries where entry.hasVoiceprint {
                let score = Self.rounded(Double(SpeakerVoiceprintStore.profileScore(voice, entry)))
                guard score > 0 else { continue }
                candidates.append(.init(profileId: entry.id, name: entry.name, score: score, isSelf: entry.isSelfProfile))
            }
            candidates.sort { a, b in a.score != b.score ? a.score > b.score : a.name < b.name }
        }
        let audio = ["audio.m4a", "audio.wav", "mic.m4a", "mic.wav"].map { session.dir.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        return SpeakerQueueItem(
            id: "\(doc.id):\(speaker.id)", sessionId: doc.id, sessionTitle: doc.title, createdAt: doc.createdAt,
            clusterId: speaker.id, label: doc.resolvedLabel(for: speaker.id), state: state,
            transcriptHash: session.hash, transcriptRevision: String(session.hash.prefix(12)),
            turnCount: turns.count, cleanSeconds: Self.rounded(clean),
            overlapRatio: total > 0 ? Self.rounded(1 - clean / total) : 0,
            farFieldRatio: total > 0 ? Self.rounded(far / total) : 0,
            diarizerConfidence: speaker.diarizerConfidence.map { Self.rounded(Double($0)) },
            sampleIntervals: Self.samples(turns, limit: Self.maxSamples, withText: false),
            audioPath: audio?.path, audioOffsetSeconds: doc.audioStartOffsetSeconds,
            candidates: Array(candidates.prefix(Self.maxCandidates)))
    }

    private static func rounded(_ value: Double) -> Double { value.isFinite ? (value * 1000).rounded() / 1000 : 0 }

    private static func samples(_ turns: [MeetingSegment], limit: Int, withText: Bool) -> [SpeakerQueueItem.Interval] {
        turns.filter { AmbientDiarizationGuard.cleanSeconds(of: $0) > 0 }
            .sorted {
                let a = AmbientDiarizationGuard.cleanSeconds(of: $0), b = AmbientDiarizationGuard.cleanSeconds(of: $1)
                return a != b ? a > b : $0.start < $1.start
            }.prefix(limit).map {
                .init(segmentId: $0.id, start: rounded($0.start), end: rounded($0.end), text: withText ? $0.text : nil)
            }
    }

    /// Voices still to be named, newest session first. `all`: also the skipped ones, and those an
    /// agent has answered.
    func queue(session: String? = nil, all: Bool = false) throws -> [SpeakerQueueItem] {
        let entries = SpeakerVoiceprintStore.load(root: root)
        let sessions: [Session]
        if let session {
            sessions = [try self.session(matching: session)]
        } else {
            sessions = sessionFolders().filter { !MeetingStore.isSessionLocked($0) }.compactMap(read)
        }
        let newestFirst = sessions.sorted { (a: Session, b: Session) -> Bool in
            a.doc.createdAt != b.doc.createdAt ? a.doc.createdAt > b.doc.createdAt : a.doc.id < b.doc.id
        }
        var out: [SpeakerQueueItem] = []
        for session in newestFirst {
            for speaker in session.doc.speakers {
                guard let item = item(speaker, in: session, entries: entries) else { continue }
                if all || item.state == .unsorted || item.state == .guess { out.append(item) }
            }
        }
        return out
    }

    struct Detail: Codable, Equatable, Sendable {
        var speaker: SpeakerQueueItem
        var samples: [SpeakerQueueItem.Interval]
        var operations: [OperationSummary]
    }

    /// An operation without the transcript it keeps for `undo`.
    struct OperationSummary: Codable, Equatable, Sendable {
        var operationId: String
        var kind: SpeakerOperation.Kind
        var actor: SpeakerOperation.Actor
        var at: String
        var approval: SpeakerOperation.Approval
        var isUndone: Bool
        var reason: String?
    }

    func show(_ id: String?, session: String? = nil, cluster: String? = nil, sampleLimit: Int = 20) throws -> Detail {
        let (found, speaker) = try locate(id, session: session, cluster: cluster)
        let entries = SpeakerVoiceprintStore.load(root: root)
        let state = item(speaker, in: found, entries: entries)?.state
        let turns = found.doc.segments.filter { $0.speakerId == speaker.id && !$0.isPeerMuted }
        let standing = Set(SpeakerOperationJournal.standing(found.operations).map(\.operationId))
        return Detail(
            speaker: describe(speaker, state: state ?? .unsorted, in: found, entries: entries),
            samples: Self.samples(turns, limit: sampleLimit, withText: true),
            operations: found.operations.filter { $0.clusterIds.contains(speaker.id) }.map {
                OperationSummary(
                    operationId: $0.operationId, kind: $0.kind, actor: $0.actor, at: $0.at, approval: $0.approval,
                    isUndone: $0.kind != .undo && !standing.contains($0.operationId), reason: $0.reason)
            })
    }

    // MARK: Writing

    /// Holds the session's recording lock while `body` runs, so neither Yap nor another command
    /// writes the transcript in between. A session that is being recorded is left alone.
    private func changing<T>(_ session: Session, _ body: () throws -> T) throws -> T {
        guard let lock = MeetingStore.acquireSessionLock(in: session.dir) else {
            throw Failure(.busy, "session \(session.doc.id) is being recorded or finalized; try again when it is done")
        }
        defer { lock.release() }
        guard Self.transcriptHash(in: session.dir) == session.hash else {
            throw Failure(.changed, "the transcript changed meanwhile; look at the queue again")
        }
        return try MeetingStore.withSpeakerReviewLock {
            let names = MeetingStore.manualSpeakerNames(in: session.dir)
            let folder = try SessionFolder(session.dir)
            let journaled = try folder.size(of: SpeakerOperationJournal.fileName)
            do {
                return try body()
            } catch {
                // All of it or nothing. A change that is not in the journal could not be undone, and
                // the journal must not tell of one that was not made. Voice IDs are written last and
                // in one step, so they need no putting back.
                do {
                    try folder.cutBack(SpeakerOperationJournal.fileName, to: journaled)
                    if Self.transcriptHash(in: session.dir) != session.hash {
                        try MeetingStore.saveTranscript(session.doc, in: session.dir)
                    }
                    try Self.settleManualNames(to: names, in: session.doc, dir: session.dir)
                } catch let second {
                    throw Failure(.changed, "\(error.localizedDescription) The transcript of \(session.doc.id) "
                        + "could not be put back either: \(second.localizedDescription)")
                }
                throw error
            }
        }
    }

    /// Makes the manifest say again what the user had called each speaker, `ids` or all of them.
    private static func settleManualNames(
        to names: [String: String], ids: [String]? = nil, in doc: MeetingTranscriptDocument, dir: URL
    ) throws {
        let now = MeetingStore.manualSpeakerNames(in: dir)
        for id in (ids ?? Array(Set(now.keys).union(names.keys))).sorted() where now[id] != names[id] {
            let placeholder = doc.placeholderLabel(for: id)
            try MeetingStore.appendManifestEvent(
                .speakerRenamed(speakerId: id, displayName: names[id] ?? placeholder), in: dir)
        }
    }

    private static func movedTurns(
        from old: MeetingTranscriptDocument, to new: MeetingTranscriptDocument
    ) -> [SpeakerOperation.MovedTurn] {
        let before = Dictionary(old.segments.map { ($0.id, $0.speakerId) }, uniquingKeysWith: { a, _ in a })
        return new.segments.compactMap { turn in
            guard let from = before[turn.id], from != turn.speakerId else { return nil }
            return .init(id: turn.id, from: from, to: turn.speakerId)
        }
    }

    private func newOperationId(_ session: Session) -> String {
        "op-\(session.doc.id.prefix(8))-\(UUID().uuidString.prefix(8).lowercased())"
    }

    private static func state(_ ids: [String], in doc: MeetingTranscriptDocument) -> [SpeakerOperation.SpeakerState] {
        ids.compactMap { id in
            guard let speaker = doc.speakers.first(where: { $0.id == id }) else { return nil }
            return .init(
                id: id, label: doc.resolvedLabel(for: id), isConfirmed: isConfirmed(id, in: doc), isYou: speaker.isYou,
                turnIds: doc.segments.filter { $0.speakerId == id }.map(\.id))
        }
    }

    /// Notes what was just done to the transcript. When it cannot be, `changing` puts that back.
    private func record(_ operation: SpeakerOperation, in session: Session) throws -> SpeakerOperation {
        var operation = operation
        operation.resultTranscriptHash = Self.transcriptHash(in: session.dir) ?? ""
        try SpeakerOperationJournal.append(operation, in: session.dir)
        return operation
    }

    /// Whether `name` means the person this Mac belongs to.
    static func meansSelf(_ name: String, entries: [SpeakerVoiceprintStore.Entry]) -> Bool {
        let typed = AmbientNameCallout.fold(name).trimmingCharacters(in: .whitespacesAndNewlines)
        if ["me", "you", "myself", "self", "yourself", "i"].contains(typed) { return true }
        guard let mine = SpeakerVoiceprintStore.selfEntry(in: entries) else { return false }
        let own = AmbientNameCallout.fold(mine.name)
        if typed == own { return true }
        // "Raj" for "Raj Sharma", unless somebody else is enrolled as Raj.
        let isSomeoneElse = entries.contains { !$0.isSelfProfile && AmbientNameCallout.fold($0.name) == typed }
        return !isSomeoneElse && !typed.isEmpty && (own.hasPrefix(typed + " ") || typed.hasPrefix(own + " "))
    }

    /// Names a voice: a person by name (`to`), or an enrolled one by its id (`profileId`).
    ///
    /// - Parameters:
    ///   - enrollingVoice: the user also wants the voice added to that person's Voice ID.
    ///   - creatingProfile: somebody new is remembered by name also when the voice is not added.
    func assign(
        _ id: String?, to name: String?, profileId: String? = nil, session: String? = nil, cluster: String? = nil,
        by actor: SpeakerOperation.Actor, enrollingVoice: Bool = false, creatingProfile: Bool = false,
        reason: String? = nil
    ) throws -> SpeakerOperation {
        guard !(actor.isAgent && (enrollingVoice || creatingProfile)) else {
            throw Failure(.refused, "refused: an agent never adds to a Voice ID")
        }
        let entries = SpeakerVoiceprintStore.load(root: root)
        var person = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var isSelf = Self.meansSelf(person, entries: entries)
        if let profileId {
            guard let entry = entries.first(where: { $0.id == profileId }) else {
                throw Failure(.notFound, "no Voice ID profile \"\(profileId)\"")
            }
            guard person.isEmpty || person.caseInsensitiveCompare(entry.name) == .orderedSame else {
                throw Failure(.usage, "--to and --profile name two different people")
            }
            person = entry.name
            isSelf = entry.isSelfProfile
        }
        guard !person.isEmpty else { throw Failure(.usage, "who is it? Give --to \"<person>\" or --profile <id>") }
        // Before anything else, so the answer does not depend on which speaker it was about.
        guard !isSelf else {
            throw Failure(.refused, "refused: neither an agent nor anybody else can say here that a voice is the user. "
                + "That is confirmed in Yap.")
        }
        guard !MeetingSpeaker.isUnnamedLabel(person) else {
            throw Failure(.usage, "\"\(person)\" is a placeholder, not a person")
        }
        person = SpeakerVoiceprintStore.canonicalName(for: person, enrolled: entries.map(\.name))

        let (found, speaker) = try locate(id, session: session, cluster: cluster)
        guard speaker.id != AmbientDiarizationGuard.unknownSpeakerId else {
            throw Failure(.refused, "\"Unknown\" is scattered fragments of several voices, not one person")
        }
        guard !speaker.isYou, speaker.id != "YOU" else {
            throw Failure(.refused, "refused: \"\(found.doc.resolvedLabel(for: speaker.id))\" is the user. That is changed in Yap.")
        }
        if actor.isAgent {
            guard !Self.isConfirmed(speaker.id, in: found.doc), !found.doc.isMarkedUnknown(speaker.id)
            else { throw Failure(.refused, "refused: the user already said who \"\(found.doc.resolvedLabel(for: speaker.id))\" is") }
        }

        // Somebody of that name may be here already. The user is not joined under another name either.
        guard !found.doc.speakers.contains(where: {
            $0.isYou && found.doc.resolvedLabel(for: $0.id).caseInsensitiveCompare(person) == .orderedSame
        }) else { throw Failure(.refused, "refused: \"\(person)\" is what the user is called in this session") }

        return try changing(found) {
            // As they are now that nobody else in Yap can change them.
            let changesVoices = enrollingVoice || creatingProfile
            let known = changesVoices ? try SpeakerVoiceprintStore.loadThrowing(root: root) : entries
            guard !Self.meansSelf(person, entries: known) else {
                throw Failure(.refused, "refused: \"\(person)\" is the user. That is confirmed in Yap.")
            }
            var operation = SpeakerOperation(
                operationId: newOperationId(found), kind: .assign, actor: actor, at: stamp(), sessionId: found.doc.id,
                clusterIds: [speaker.id], approval: actor.isAgent ? .pendingApproval : .applied,
                baseTranscriptHash: found.hash, resultTranscriptHash: "", before: Self.state([speaker.id], in: found.doc),
                after: [], inverse: .init(
                    transcript: found.doc, manualNames: MeetingStore.manualSpeakerNames(in: found.dir)), reason: reason)
            var voices: [SpeakerVoiceprintStore.Entry]?
            if actor.isAgent {
                var doc = found.doc
                let voice = SpeakerVoiceprintStore.unit(speaker.embedding)
                let score = voice.flatMap { unit in
                    entries.first { $0.name.caseInsensitiveCompare(person) == .orderedSame }
                        .map { SpeakerVoiceprintStore.profileScore(unit, $0) }
                }
                let placeholder = doc.placeholderLabel(for: speaker.id)
                doc.speakerRenames[speaker.id] = person
                var guesses = doc.speakerSuggestions ?? [:]
                guesses[speaker.id] = SpeakerMatchSuggestion(
                    assumedName: person, confidencePercent: score.map(SpeakerMatchSuggestion.percent(forCosine:)) ?? 0,
                    originalLabel: placeholder)
                doc.speakerSuggestions = guesses
                var edits = doc.agentSpeakerEdits ?? [:]
                edits[speaker.id] = AgentSpeakerEdit(
                    kind: .assign, operationId: operation.operationId, agent: actor.name ?? "agent", at: operation.at)
                doc.agentSpeakerEdits = edits
                for i in doc.speakers.indices where doc.speakers[i].id == speaker.id { doc.speakers[i].displayName = person }
                for i in doc.segments.indices where doc.segments[i].speakerId == speaker.id && !doc.segments[i].isPeerMuted {
                    doc.segments[i].speakerLabel = person
                }
                try MeetingStore.saveTranscript(doc, in: found.dir)
                operation.after = Self.state([speaker.id], in: doc)
            } else {
                if enrollingVoice {
                    voices = try voicesAfterEnrolling(speaker, as: person, in: found, entries: known, operation: &operation)
                } else if creatingProfile, !known.contains(where: { $0.name.caseInsensitiveCompare(person) == .orderedSame }) {
                    let made = SpeakerVoiceprintStore.Entry(
                        name: person, updatedAt: stamp(), ambientSessionId: found.doc.isAmbient ? found.doc.id : nil)
                    operation.inverse?.createdProfileId = made.id
                    voices = known + [made]
                }
                // The same as typing the name in Yap. The voice is kept out of it for now.
                guard let renamed = try MeetingStore.renameSpeakerFindingSurvivor(
                    id: found.doc.id, speakerId: speaker.id, displayName: person, enrollVoiceprint: false, root: root)
                else { throw Failure(.changed, "the transcript of \(found.doc.id) could not be read again") }
                var doc = renamed.doc
                let shown = renamed.survivorId
                if shown != speaker.id {
                    // Somebody of that name was here already, and this voice went to them.
                    operation.clusterIds.append(shown)
                    operation.before = Self.state(operation.clusterIds, in: found.doc)
                    operation.inverse?.movedTurns = Self.movedTurns(from: found.doc, to: doc)
                }
                if !enrollingVoice {
                    // Nor may it be picked up later, as other names in saved sessions are.
                    doc.voiceOptOutSpeakers = (doc.voiceOptOutSpeakers ?? []).filter { $0 != shown } + [shown]
                    try MeetingStore.saveTranscript(doc, in: found.dir)
                }
                operation.after = Self.state([shown], in: doc)
            }
            let recorded = try record(operation, in: found)
            // Only now: a voice nobody could take back must never be learned.
            if let voices { try save(voices, over: known) }
            return recorded
        }
    }

    /// The Voice IDs as they will be with this voice in `person`'s, with what `undo` needs noted in
    /// `operation`. Nothing is written.
    private func voicesAfterEnrolling(
        _ speaker: MeetingSpeaker, as person: String, in session: Session, entries: [SpeakerVoiceprintStore.Entry],
        operation: inout SpeakerOperation
    ) throws -> [SpeakerVoiceprintStore.Entry] {
        guard !session.doc.segments.contains(where: { $0.excludedFromSpeakerID == speaker.id }) else {
            throw Failure(.refused, "this speaker is more than one voice, so it cannot be added to a Voice ID")
        }
        let voice = speaker.embedding ?? MeetingStore.loadSpeakerEmbeddings(in: session.dir)[speaker.id]
        guard let voice, !voice.isEmpty else {
            throw Failure(.refused, "there is no voice sample of this speaker to add; leave out --enroll-voice")
        }
        let after = SpeakerVoiceprintStore.enrolling(
            name: person, embedding: voice, sourceLabel: session.doc.title, meetingId: session.doc.id,
            speakerId: speaker.id, fromAmbient: session.doc.isAmbient ? true : nil, in: entries)
            .map(SpeakerVoiceprintStore.asSaved) ?? entries
        let samplesBefore = Set(entries.flatMap(\.samples).map(\.id))
        let displaced = entries.flatMap { entry -> [SpeakerOperation.DisplacedVoice] in
            let kept = after.first { $0.id == entry.id }?.samples ?? []
            return entry.samples.enumerated().compactMap { index, sample in
                // This journal is sealed with its own conversation and no other: a sample from
                // another Ambient one is not written into it, and does not come back with `undo`.
                guard sample.meetingId == session.doc.id
                        || (sample.fromAmbient ?? AmbientVoiceTraces.mark(sample.meetingId, root: root)) != true else { return nil }
                let now = kept.first { $0.id == sample.id }
                return now == sample ? nil : .init(index: index, sample: sample, replacedBy: now)
            }
        }
        operation.inverse?.displacedVoices = displaced.isEmpty ? nil : displaced
        operation.inverse?.addedVoices = after.flatMap(\.samples).filter { !samplesBefore.contains($0.id) }
        operation.inverse?.createdProfileId = after.first { entry in !entries.contains { $0.id == entry.id } }?.id
        return after
    }

    /// Says that two voices of one session are the same person. `drop` disappears into `keep`.
    func merge(
        session: String, keep: String, drop: String, by actor: SpeakerOperation.Actor, reason: String? = nil
    ) throws -> SpeakerOperation {
        guard keep != drop else { throw Failure(.usage, "--keep and --drop are the same speaker") }
        let (found, kept) = try locate(nil, session: session, cluster: keep)
        guard let dropped = found.doc.speakers.first(where: { $0.id == drop }) else {
            throw Failure(.notFound, "session \(found.doc.id) has no speaker \"\(drop)\"")
        }
        for speaker in [kept, dropped] where speaker.id == AmbientDiarizationGuard.unknownSpeakerId {
            throw Failure(.refused, "\"Unknown\" is scattered fragments of several voices, not one person")
        }
        let entries = SpeakerVoiceprintStore.load(root: root)
        for speaker in [kept, dropped] {
            let label = found.doc.resolvedLabel(for: speaker.id)
            if speaker.isYou || speaker.id == "YOU"
                || (!MeetingSpeaker.isUnnamedLabel(label) && Self.meansSelf(label, entries: entries)) {
                throw Failure(.refused, "refused: neither an agent nor anybody else can merge a voice with the user here")
            }
        }
        if actor.isAgent {
            if Self.isConfirmed(drop, in: found.doc) || found.doc.isMarkedUnknown(drop) {
                throw Failure(.refused, "refused: the user already said who \"\(found.doc.resolvedLabel(for: drop))\" is")
            }
        }
        return try changing(found) {
            var operation = SpeakerOperation(
                operationId: newOperationId(found), kind: .merge, actor: actor, at: stamp(), sessionId: found.doc.id,
                clusterIds: [keep, drop], approval: actor.isAgent ? .pendingApproval : .applied,
                baseTranscriptHash: found.hash, resultTranscriptHash: "",
                before: Self.state([keep, drop], in: found.doc), after: [], inverse: .init(
                    transcript: found.doc, manualNames: MeetingStore.manualSpeakerNames(in: found.dir)), reason: reason)
            var doc = found.doc
            AmbientSpeakerCleanup.apply([(drop: drop, keep: keep)], to: &doc)
            var edits = doc.agentSpeakerEdits ?? [:]
            edits[drop] = nil
            if actor.isAgent {
                edits[keep] = AgentSpeakerEdit(
                    kind: .merge, operationId: operation.operationId, agent: actor.name ?? "agent", at: operation.at)
            }
            doc.agentSpeakerEdits = edits
            if let name = doc.speakerRenames[keep] {
                for i in doc.segments.indices where doc.segments[i].speakerId == keep && !doc.segments[i].isPeerMuted {
                    doc.segments[i].speakerLabel = name
                }
                for i in doc.speakers.indices where doc.speakers[i].id == keep { doc.speakers[i].displayName = name }
            }
            try MeetingStore.saveTranscript(doc, in: found.dir)
            operation.after = Self.state([keep], in: doc)
            operation.inverse?.movedTurns = Self.movedTurns(from: found.doc, to: doc)
            return try record(operation, in: found)
        }
    }

    /// Leaves a voice unnamed and takes it off the queue. The transcript stays as it is.
    func skip(
        _ id: String?, session: String? = nil, cluster: String? = nil, by actor: SpeakerOperation.Actor, reason: String? = nil
    ) throws -> SpeakerOperation {
        let (found, speaker) = try locate(id, session: session, cluster: cluster)
        return try changing(found) {
            let state = Self.state([speaker.id], in: found.doc)
            return try record(SpeakerOperation(
                operationId: newOperationId(found), kind: .skip, actor: actor, at: stamp(), sessionId: found.doc.id,
                clusterIds: [speaker.id], approval: .applied, baseTranscriptHash: found.hash, resultTranscriptHash: "",
                before: state, after: state, inverse: .init(transcript: nil), reason: reason), in: found)
        }
    }

    // MARK: Only in Yap's window

    /// The user says that this voice is their own.
    func assignSelf(_ id: String, enrollingVoice: Bool) throws -> SpeakerOperation {
        let (found, speaker) = try locate(id, session: nil, cluster: nil)
        guard speaker.id != AmbientDiarizationGuard.unknownSpeakerId else {
            throw Failure(.refused, "\"Unknown\" is scattered fragments of several voices, not one person")
        }
        return try changing(found) {
            let known = try SpeakerVoiceprintStore.loadThrowing(root: root)
            let name = SpeakerVoiceprintStore.selfEntry(in: known)?.name ?? "You"
            var operation = SpeakerOperation(
                operationId: newOperationId(found), kind: .assignSelf, actor: .user, at: stamp(), sessionId: found.doc.id,
                clusterIds: [speaker.id], approval: .applied, baseTranscriptHash: found.hash, resultTranscriptHash: "",
                before: Self.state([speaker.id], in: found.doc), after: [], inverse: .init(
                    transcript: found.doc, manualNames: MeetingStore.manualSpeakerNames(in: found.dir)))
            // Only somebody who has recorded their own voice has a profile it can be added to: a
            // first voice taken from a conversation would open "Only me" to whoever that was.
            let voices = enrollingVoice && name != "You"
                ? try voicesAfterEnrolling(speaker, as: name, in: found, entries: known, operation: &operation) : nil
            guard let renamed = try MeetingStore.renameSpeakerFindingSurvivor(
                id: found.doc.id, speakerId: speaker.id, displayName: name, markAsSelf: true, enrollVoiceprint: false, root: root)
            else { throw Failure(.changed, "the transcript of \(found.doc.id) could not be read again") }
            if renamed.survivorId != speaker.id {
                operation.clusterIds.append(renamed.survivorId)
                operation.before = Self.state(operation.clusterIds, in: found.doc)
                operation.inverse?.movedTurns = Self.movedTurns(from: found.doc, to: renamed.doc)
            }
            var doc = renamed.doc
            if voices == nil {
                doc.voiceOptOutSpeakers = (doc.voiceOptOutSpeakers ?? []).filter { $0 != renamed.survivorId } + [renamed.survivorId]
                try MeetingStore.saveTranscript(doc, in: found.dir)
            }
            operation.after = Self.state([renamed.survivorId], in: doc)
            let recorded = try record(operation, in: found)
            if let voices { try save(voices, over: known) }
            return recorded
        }
    }

    /// The user says that this is nobody: it goes back to its placeholder and is not asked about
    /// again.
    func markNotAPerson(_ id: String) throws -> SpeakerOperation {
        try editing(id, .notAPerson) { doc, speaker, dir in
            guard !speaker.isYou, speaker.id != "YOU" else { throw Failure(.refused, "refused: this voice is the user") }
            try MeetingStore.appendManifestEvent(.speakerMarkedUnknown(speakerId: speaker.id), in: dir)
            doc.applyUnknownDecision(for: speaker.id)
        }
    }

    /// The user agrees that two voices an agent took for one are one. Its names are approved with
    /// `assign`.
    func approveMerge(_ id: String) throws -> SpeakerOperation {
        try editing(id, .approve) { doc, speaker, _ in
            guard doc.agentSpeakerEdits?[speaker.id]?.kind == .merge else {
                throw Failure(.changed, "there is nothing left to approve here")
            }
            doc.agentSpeakerEdits?[speaker.id] = nil
        }
    }

    /// The user says that this was not the person it was named after. It is unsorted again, and
    /// Yap does not name it by itself: its voice is what misled it.
    func unname(_ id: String) throws -> SpeakerOperation {
        try editing(id, .split) { doc, speaker, dir in
            guard !speaker.isYou, speaker.id != "YOU" else { throw Failure(.refused, "refused: this voice is the user") }
            doc.speakerRenames[speaker.id] = nil
            let taken = Set(doc.speakers.filter { $0.id != speaker.id }.map { doc.resolvedLabel(for: $0.id).lowercased() })
            var number = 1
            while taken.contains("speaker \(number)") { number += 1 }
            let placeholder = "Speaker \(number)"
            for i in doc.speakers.indices where doc.speakers[i].id == speaker.id { doc.speakers[i].displayName = placeholder }
            for i in doc.segments.indices where doc.segments[i].speakerId == speaker.id && !doc.segments[i].isPeerMuted {
                doc.segments[i].speakerLabel = placeholder
            }
            doc.clearMatchState(for: speaker.id)
            doc.voiceOptOutSpeakers = (doc.voiceOptOutSpeakers ?? []) + [speaker.id]
            try MeetingStore.appendManifestEvent(.speakerRenamed(speakerId: speaker.id, displayName: placeholder), in: dir)
        }
    }

    /// One change by the user to one speaker's place in a transcript, journaled.
    private func editing(
        _ id: String, _ kind: SpeakerOperation.Kind,
        _ change: (inout MeetingTranscriptDocument, MeetingSpeaker, URL) throws -> Void
    ) throws -> SpeakerOperation {
        let (found, speaker) = try locate(id, session: nil, cluster: nil)
        return try changing(found) {
            var operation = SpeakerOperation(
                operationId: newOperationId(found), kind: kind, actor: .user, at: stamp(), sessionId: found.doc.id,
                clusterIds: [speaker.id], approval: .applied, baseTranscriptHash: found.hash, resultTranscriptHash: "",
                before: Self.state([speaker.id], in: found.doc), after: [], inverse: .init(
                    transcript: found.doc, manualNames: MeetingStore.manualSpeakerNames(in: found.dir)))
            var doc = found.doc
            try change(&doc, speaker, found.dir)
            try MeetingStore.saveTranscript(doc, in: found.dir)
            operation.after = Self.state([speaker.id], in: doc)
            return try record(operation, in: found)
        }
    }

    /// Yap itself may be running beside a command, and does not wait for it.
    private func save(_ voices: [SpeakerVoiceprintStore.Entry], over known: [SpeakerVoiceprintStore.Entry]) throws {
        guard try SpeakerVoiceprintStore.loadThrowing(root: root) == known else {
            throw Failure(.changed, "the Voice IDs changed meanwhile; try again")
        }
        try SpeakerVoiceprintStore.saveThrowing(voices, root: root)
    }

    /// Takes one operation back. A transcript nothing else has touched since becomes exactly what
    /// it was. In one that has changed, only the speakers of this operation go back.
    ///
    /// - Parameters:
    ///   - session: the session it is in, when that is known. Without it every journal is read.
    ///   - inApp: the user is taking it back in Yap's window, which alone may touch their own voice.
    func undo(
        _ operationId: String, session: String? = nil, by actor: SpeakerOperation.Actor, inApp: Bool = false,
        reason: String? = nil
    ) throws -> SpeakerOperation {
        let folders = session.map { [MeetingStore.sessionDirectory(id: $0, root: root)] } ?? sessionFolders()
        guard let dir = folders.first(where: { dir in
            SpeakerOperationJournal.load(in: dir).contains { $0.operationId == operationId }
        }) else { throw Failure(.notFound, "no operation \"\(operationId)\"") }
        guard let found = read(dir), let index = found.operations.firstIndex(where: { $0.operationId == operationId })
        else { throw Failure(.notFound, "the transcript of operation \"\(operationId)\" cannot be read") }
        let operation = found.operations[index]
        guard operation.kind != .undo else { throw Failure(.refused, "\"\(operationId)\" is itself an undo") }
        let standing = SpeakerOperationJournal.standing(found.operations)
        guard standing.contains(where: { $0.operationId == operationId }) else {
            throw Failure(.refused, "\"\(operationId)\" was already undone")
        }
        if actor.isAgent, !operation.actor.isAgent {
            throw Failure(.refused, "refused: \"\(operationId)\" was done by the user")
        }
        let later = found.operations[(index + 1)...].last { next in
            standing.contains { $0.operationId == next.operationId } && next.kind != .skip
                && !Set(next.clusterIds).isDisjoint(with: operation.clusterIds)
        }
        if let later { throw Failure(.changed, "undo \"\(later.operationId)\" first: it changed the same speaker later") }
        if operation.kind == .assignSelf, !inApp {
            throw Failure(.refused, "refused: \"\(operationId)\" said that a voice is the user. That is changed in Yap.")
        }
        if operation.kind != .assignSelf, let earlier = operation.inverse?.transcript,
           let mine = found.doc.speakers.first(where: { speaker in
               speaker.isYou && operation.clusterIds.contains(speaker.id)
                   && earlier.speakers.first { $0.id == speaker.id }?.isYou != true
           }) {
            throw Failure(.refused, "refused: \"\(found.doc.resolvedLabel(for: mine.id))\" was confirmed to be the user since. "
                + "That is changed in Yap.")
        }

        return try changing(found) {
            let base = Self.state(operation.clusterIds, in: found.doc)
            let mayTouchOwn = inApp && operation.kind == .assignSelf
            let voices = try operation.inverse.flatMap { try voicesTakingBack($0, includingOwn: mayTouchOwn) }
            var restored = found.doc
            if let earlier = operation.inverse?.transcript {
                if found.hash == operation.resultTranscriptHash {
                    restored = earlier
                } else {
                    try Self.restore(operation, from: earlier, in: &restored)
                }
                try MeetingStore.saveTranscript(restored, in: dir)
            }
            if operation.inverse?.transcript != nil {
                // The name is no longer something the user said.
                try Self.settleManualNames(
                    to: operation.inverse?.manualNames ?? [:], ids: operation.clusterIds, in: restored, dir: dir)
                if operation.kind == .notAPerson {
                    // "Unknown" is a line in the manifest of its own, which only a later name lifts.
                    for id in operation.clusterIds where operation.inverse?.manualNames?[id] == nil {
                        try MeetingStore.appendManifestEvent(
                            .speakerRenamed(speakerId: id, displayName: restored.placeholderLabel(for: id)), in: dir)
                    }
                }
            }
            let recorded = try record(SpeakerOperation(
                operationId: newOperationId(found), kind: .undo, actor: actor, at: stamp(), sessionId: found.doc.id,
                clusterIds: operation.clusterIds, approval: .applied, baseTranscriptHash: found.hash,
                resultTranscriptHash: "", before: base, after: Self.state(operation.clusterIds, in: restored),
                inverse: nil, reason: reason, undoes: operationId,
                note: voices?.isOwn == true ? "The Voice ID it added to is the user's own now, and was left as it is." : nil),
                in: found)
            // Worked out once more: Yap may have changed them while the transcript was written.
            if let after = try operation.inverse.flatMap({ try voicesTakingBack($0, includingOwn: mayTouchOwn) })?.after {
                try SpeakerVoiceprintStore.saveThrowing(after, root: root)
            }
            return recorded
        }
    }

    /// Puts the speakers of `operation` back as `earlier` had them, in a transcript that has been
    /// changed elsewhere since.
    private static func restore(
        _ operation: SpeakerOperation, from earlier: MeetingTranscriptDocument, in doc: inout MeetingTranscriptDocument
    ) throws {
        // Somebody has since given another answer: that one stays.
        for state in operation.after {
            guard doc.speakers.contains(where: { $0.id == state.id }), doc.resolvedLabel(for: state.id) == state.label,
                  isConfirmed(state.id, in: doc) == state.isConfirmed
            else { throw Failure(.changed, "\"\(state.label)\" was changed since; there is nothing left to undo") }
        }
        // Only the turns this operation moved, and only those still where it put them.
        let moved = Dictionary((operation.inverse?.movedTurns ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let into = Dictionary(moved.values.map { ($0.from, $0.to) }, uniquingKeysWith: { a, _ in a })
        let touched = Set(operation.clusterIds)
        let before = Dictionary(earlier.segments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var movedBack: Set<String> = []
        // Saving a transcript with one speaker left in it clears every overlap.
        let hadOneSpeaker = doc.hasAtMostOneSpeaker
        for i in doc.segments.indices {
            let turn = doc.segments[i]
            guard let was = before[turn.id] else { continue }
            // The turn as this operation left it. What still looks like that goes back; the rest is
            // somebody's later work.
            var left = was
            if let move = moved[turn.id] {
                left.speakerId = move.to
                for w in left.words.indices { left.words[w].speakerId = move.to }
            }
            left.relabelOverlap { into[$0] ?? $0 }
            if let move = moved[turn.id], turn.speakerId == move.to {
                movedBack.insert(turn.id)
                doc.segments[i].speakerId = move.from
                let sameWords = turn.words.count == was.words.count
                for w in turn.words.indices where turn.words[w].speakerId == move.to {
                    doc.segments[i].words[w].speakerId = sameWords ? was.words[w].speakerId : move.from
                }
            }
            if turn.words.count == was.words.count {
                for w in turn.words.indices
                where (turn.words[w].overlapWith == left.words[w].overlapWith && turn.words[w].isOverlap == left.words[w].isOverlap)
                    || (hadOneSpeaker && !turn.words[w].isOverlap)
                {
                    doc.segments[i].words[w].overlapWith = was.words[w].overlapWith
                    doc.segments[i].words[w].isOverlap = was.words[w].isOverlap
                }
                if turn.isOverlap == left.isOverlap || hadOneSpeaker { doc.segments[i].isOverlap = was.isOverlap }
            }
        }
        guard moved.isEmpty || !movedBack.isEmpty else {
            throw Failure(.changed, "the turns this moved have all been changed since; there is nothing left to undo")
        }

        for id in operation.clusterIds {
            guard let speaker = earlier.speakers.first(where: { $0.id == id }) else { continue }
            if let now = doc.speakers.firstIndex(where: { $0.id == id }) {
                doc.speakers[now].displayName = speaker.displayName
                if operation.kind == .assignSelf || operation.kind == .notAPerson { doc.speakers[now].isYou = speaker.isYou }
                // A merge may have lent it the other one's voice.
                if speaker.embedding == nil { doc.speakers[now].embedding = nil }
            } else {
                var back = speaker
                // Without all of its turns, its voice is no longer known to be only its own.
                if moved.values.contains(where: { $0.from == id && !movedBack.contains($0.id) }) { back.embedding = nil }
                let place = earlier.speakers.firstIndex { $0.id == id } ?? doc.speakers.count
                doc.speakers.insert(back, at: min(place, doc.speakers.count))
            }
            doc.speakerRenames[id] = earlier.speakerRenames[id]
            var guesses = doc.speakerSuggestions ?? [:]
            guesses[id] = earlier.speakerSuggestions?[id]
            doc.speakerSuggestions = guesses
            var decisions = doc.speakerMatchDecisions ?? [:]
            decisions[id] = earlier.speakerMatchDecisions?[id]
            doc.speakerMatchDecisions = decisions
            var edits = doc.agentSpeakerEdits ?? [:]
            edits[id] = earlier.agentSpeakerEdits?[id]
            doc.agentSpeakerEdits = edits
            let optedOut = earlier.voiceOptOutSpeakers?.contains(id) == true
            doc.voiceOptOutSpeakers = (doc.voiceOptOutSpeakers ?? []).filter { $0 != id } + (optedOut ? [id] : [])
        }
        for i in doc.segments.indices where touched.contains(doc.segments[i].speakerId) && !doc.segments[i].isPeerMuted {
            let was = before[doc.segments[i].id].flatMap { $0.speakerId == doc.segments[i].speakerId ? $0.speakerLabel : nil }
            doc.segments[i].speakerLabel = was ?? doc.resolvedLabel(for: doc.segments[i].speakerId)
        }
        if !moved.isEmpty { doc.recountTurns(of: touched) }
        if hadOneSpeaker { doc.metrics.overlapWordRatio = earlier.metrics.overlapWordRatio }
        doc.metrics.speakerCount = doc.visibleSpeakerCount
    }

    /// The Voice IDs without what an operation added to them, and with what that pushed out. `after`
    /// is nil when nothing of it is left to take back. The user's own profile is never touched, also
    /// when it became theirs only later: `isOwn`. `includingOwn` is for taking back "this is me".
    private func voicesTakingBack(
        _ inverse: SpeakerOperation.Inverse, includingOwn: Bool = false
    ) throws -> (after: [SpeakerVoiceprintStore.Entry]?, isOwn: Bool)? {
        let added = inverse.addedVoices ?? []
        let displaced = inverse.displacedVoices ?? []
        guard !added.isEmpty || !displaced.isEmpty || inverse.createdProfileId != nil else { return nil }
        var entries = try SpeakerVoiceprintStore.loadThrowing(root: root)
        let before = entries
        var isOwn = false
        for i in entries.indices {
            var samples = entries[i].samples
            // A sample that was written again since is no longer this operation's.
            let overwritten = displaced.filter { voice in voice.replacedBy.map(samples.contains) == true }
            // Where the operation's own sample is gone, so is its claim on this profile: a Voice ID
            // the user cleared must not fill up again.
            guard !overwritten.isEmpty || samples.contains(where: added.contains) else { continue }
            guard includingOwn || !entries[i].isSelfProfile else {
                isOwn = true
                continue
            }
            samples.removeAll(where: added.contains)
            for voice in overwritten {
                if let at = samples.firstIndex(where: { $0.id == voice.sample.id }) { samples[at] = voice.sample }
            }
            for voice in displaced where voice.replacedBy == nil && !AmbientVoiceTraces.isSealed(voice.sample.meetingId, root: root)
                && samples.count < SpeakerVoiceprintStore.maxSamplesPerProfile
                && !samples.contains(where: { $0.id == voice.sample.id }) {
                samples.insert(voice.sample, at: min(voice.index, samples.count))
            }
            entries[i].samples = samples
            entries[i].centroid = SpeakerVoiceprintStore.recomputeCentroid(from: samples)
            entries[i].sampleCount = samples.count
            entries[i].updatedAt = stamp()
        }
        entries.removeAll {
            $0.id == inverse.createdProfileId && (includingOwn || !$0.isSelfProfile) && $0.samples.isEmpty && $0.notes == nil && $0.role == nil
        }
        return (entries == before ? nil : entries, isOwn)
    }

    private func stamp() -> String { ISO8601DateFormatter().string(from: now()) }
}
