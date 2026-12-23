import Foundation

// MARK: - Wire Card

/// What one speaker profile looks like to a nearby Mac. Notes, individual samples, meeting ids and
/// timestamps of where a voice was heard never leave this Mac: only the name, role, color, the
/// averaged voice centroid, and which embedding model made it.
struct VoiceprintSyncCard: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var role: String?
    var colorHex: String?
    var centroid: [Float]
    var modelVersion: String
    var updatedAt: String

    static let maxNameLength = 80
    static let maxDimensions = 1024
    static let maxCards = 500

    init(id: String, name: String, role: String?, colorHex: String?, centroid: [Float], modelVersion: String, updatedAt: String) {
        self.id = id
        self.name = name
        self.role = role
        self.colorHex = colorHex
        self.centroid = centroid
        self.modelVersion = modelVersion
        self.updatedAt = updatedAt
    }

    init(entry: SpeakerVoiceprintStore.Entry) {
        let versions = Set(entry.samples.map(\.resolvedModelVersion))
        self.init(
            id: entry.id,
            name: entry.name,
            role: entry.role,
            colorHex: entry.colorHex,
            centroid: entry.centroid,
            modelVersion: versions.count == 1 ? versions.first! : SpeakerVoiceprintStore.currentModelVersion,
            updatedAt: entry.updatedAt)
    }

    /// A cleaned copy, or nil if the card is not something we would ever store.
    func sanitized() -> VoiceprintSyncCard? {
        let cleanName = CollabNames.sanitize(name).prefix(Self.maxNameLength)
        guard !cleanName.isEmpty,
              !centroid.isEmpty, centroid.count <= Self.maxDimensions,
              centroid.allSatisfy(\.isFinite)
        else { return nil }
        let unit = SpeakerVoiceprintStore.normalize(centroid)
        guard !unit.isEmpty else { return nil }
        var copy = self
        copy.id = String(id.prefix(80))
        copy.name = String(cleanName)
        copy.role = role.map { String(CollabNames.sanitize($0).prefix(80)) }.flatMap { $0.isEmpty ? nil : $0 }
        copy.colorHex = SpeakerVoiceprintStore.normalizedHex(colorHex)
        copy.centroid = unit
        copy.modelVersion = String(modelVersion.prefix(40))
        copy.updatedAt = String(updatedAt.prefix(40))
        return copy
    }
}

enum VoiceprintSyncRequest: Codable, Equatable, Sendable {
    case listCards
    case push([VoiceprintSyncCard])
    case finish
}

enum VoiceprintSyncResponse: Codable, Equatable, Sendable {
    case cards([VoiceprintSyncCard])
    case pushResult(VoiceprintSyncApplyResult)
    case finished
}

struct VoiceprintSyncApplyResult: Codable, Equatable, Sendable {
    var added: [String] = []
    var samplesAdded: [String] = []
    var skipped: [String] = []
    /// Waiting for the other Mac's user to agree. Nil from a Mac that does not hold anything.
    var held: [String]? = nil

    var summary: String {
        var parts: [String] = []
        if !added.isEmpty { parts.append(added.count == 1 ? "1 new profile" : "\(added.count) new profiles") }
        if !samplesAdded.isEmpty {
            parts.append(samplesAdded.count == 1 ? "1 profile updated" : "\(samplesAdded.count) profiles updated")
        }
        if !skipped.isEmpty { parts.append("\(skipped.count) skipped") }
        if let held, !held.isEmpty { parts.append("\(held.count) waiting for review") }
        return parts.isEmpty ? "Nothing to change" : parts.joined(separator: ", ")
    }
}

// MARK: - Diff

enum VoiceprintSyncDiffKind: Equatable, Sendable {
    /// No profile here has this name or voice.
    case new
    /// A profile with the same name exists; the card adds another voice sample to it.
    case addsSample(localName: String)
    /// The voice closely matches a profile here with a different name. Never applied automatically.
    case nameConflict(localName: String, similarity: Float)
    /// Already have this exact voice under this name.
    case upToDate
    /// Made by a different embedding model, so the numbers are not comparable.
    case incompatible
}

struct VoiceprintSyncDiffItem: Identifiable, Equatable, Sendable {
    var card: VoiceprintSyncCard
    var kind: VoiceprintSyncDiffKind

    var id: String { card.id }

    /// Whether the user can tick it at all.
    var isSelectable: Bool {
        switch kind {
        case .new, .addsSample: return true
        case .nameConflict, .upToDate, .incompatible: return false
        }
    }

    var label: String {
        switch kind {
        case .new: return "New"
        case .addsSample: return "Adds sample"
        case .nameConflict: return "Name conflict"
        case .upToDate: return "Up to date"
        case .incompatible: return "Different model"
        }
    }

    var detail: String? {
        switch kind {
        case .addsSample(let local) where local != card.name: return "Adds to \(local)"
        case .nameConflict(let local, let similarity):
            return "Sounds like \(local) here (\(Int((similarity * 100).rounded()))% match)"
        default: return nil
        }
    }
}

// MARK: - Engine

/// Computes and applies Voice ID sync between this Mac's `SpeakerVoiceprintStore` and a nearby
/// Mac's cards, and runs the request/response conversation over any `CollabSecureChannel`.
enum VoiceprintSyncEngine {
    /// Two different names whose voices are at least this similar are flagged as a conflict.
    static let conflictCosine: Float = 0.78
    /// The same name with a voice this close is already in sync.
    static let sameVoiceCosine: Float = 0.97
    static let requestTimeout: TimeInterval = 30

    /// Cards for every profile that has a voice (profiles with only a name have nothing to share).
    static func cards(from entries: [SpeakerVoiceprintStore.Entry]) -> [VoiceprintSyncCard] {
        entries.filter(\.hasVoiceprint).prefix(VoiceprintSyncCard.maxCards).map(VoiceprintSyncCard.init(entry:))
    }

    static func diff(remote: [VoiceprintSyncCard], local: [SpeakerVoiceprintStore.Entry]) -> [VoiceprintSyncDiffItem] {
        remote.prefix(VoiceprintSyncCard.maxCards).compactMap { raw in
            guard let card = raw.sanitized() else { return nil }
            return VoiceprintSyncDiffItem(card: card, kind: classify(card, against: local))
        }
    }

    static func classify(_ card: VoiceprintSyncCard, against local: [SpeakerVoiceprintStore.Entry]) -> VoiceprintSyncDiffKind {
        guard card.modelVersion == SpeakerVoiceprintStore.currentModelVersion else { return .incompatible }
        let unit = SpeakerVoiceprintStore.normalize(card.centroid)
        if let same = local.first(where: { $0.name.caseInsensitiveCompare(card.name) == .orderedSame }) {
            let syncId = "sync-" + card.id.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(64)
            if same.samples.contains(where: { $0.id == String(syncId) }) { return .upToDate }
            let best = bestSimilarity(unit, to: same)
            if let best, best >= sameVoiceCosine { return .upToDate }
            return .addsSample(localName: same.name)
        }
        var conflict: (name: String, score: Float)?
        for entry in local where entry.hasVoiceprint {
            guard let score = bestSimilarity(unit, to: entry), score >= conflictCosine else { continue }
            if conflict == nil || score > conflict!.score { conflict = (entry.name, score) }
        }
        if let conflict { return .nameConflict(localName: conflict.name, similarity: conflict.score) }
        return .new
    }

    private static func bestSimilarity(_ unit: [Float], to entry: SpeakerVoiceprintStore.Entry) -> Float? {
        var best: Float?
        if entry.centroid.count == unit.count {
            best = SpeakerVoiceprintStore.cosine(unit, entry.centroid)
        }
        for sample in entry.samples where sample.embedding.count == unit.count {
            let score = SpeakerVoiceprintStore.cosine(unit, sample.embedding)
            if best == nil || score > best! { best = score }
        }
        return best
    }

    /// Applies cards from `peerName`, re-checking each against the store as it is now. Only `.new`
    /// and `.addsSample` are applied; conflicts are always left for a person to resolve.
    @discardableResult
    static func apply(_ cards: [VoiceprintSyncCard], from peerName: String, root: URL = MeetingStore.rootDirectory) -> VoiceprintSyncApplyResult {
        var result = VoiceprintSyncApplyResult()
        for raw in cards.prefix(VoiceprintSyncCard.maxCards) {
            guard let card = raw.sanitized() else {
                result.skipped.append(raw.name)
                continue
            }
            let local = SpeakerVoiceprintStore.load(root: root)
            switch classify(card, against: local) {
            case .new, .addsSample:
                let outcome = SpeakerVoiceprintStore.importSyncedProfile(
                    name: card.name, role: card.role, colorHex: card.colorHex, centroid: card.centroid,
                    modelVersion: card.modelVersion, sourceProfileId: card.id, syncedFrom: peerName, root: root)
                switch outcome {
                case .created: result.added.append(card.name)
                case .sampleAdded: result.samplesAdded.append(card.name)
                case .alreadyPresent, .rejected: result.skipped.append(card.name)
                }
            case .nameConflict, .upToDate, .incompatible:
                result.skipped.append(card.name)
            }
        }
        return result
    }

    /// Takes cards from another person's Mac and keeps a receipt of it.
    ///
    /// - Parameter accepted: the user of this Mac picked these cards. Without that nothing changes
    ///   yet: they are held in the sync ledger until the user keeps them (`yap sync keep`).
    @discardableResult
    static func receive(
        _ cards: [VoiceprintSyncCard], from peer: SyncPeer, accepted: Bool, root: URL = MeetingStore.rootDirectory,
        ledger: SyncProvenanceLedger? = nil
    ) -> VoiceprintSyncApplyResult {
        let ledger = ledger ?? .forMeetings(root)
        return MeetingStore.withSpeakerReviewLock {
            guard let before = try? SpeakerVoiceprintStore.loadThrowing(root: root) else {
                Log.info("collab: the Voice IDs here could not be read, so no shared ones were taken")
                return VoiceprintSyncApplyResult(skipped: cards.map(\.name))
            }
            var result = VoiceprintSyncApplyResult(skipped: cards.map(\.name))
            let after: [SpeakerVoiceprintStore.Entry]
            do {
                // Worked out, not written.
                after = try SpeakerVoiceprintStore.proposing(before) { result = apply(cards, from: peer.name, root: $0) }
            } catch {
                Log.info("collab: shared Voice IDs could not be looked at (code \((error as NSError).code))")
                return VoiceprintSyncApplyResult(skipped: cards.map(\.name))
            }
            let changed = result.added + result.samplesAdded
            if !accepted {
                result.held = changed
                (result.added, result.samplesAdded) = ([], [])
            }
            do {
                // The receipt first: what has none cannot be taken back.
                try ledger.record(
                    peer: peer, items: SyncLedgerDiff.people(from: before, to: after),
                    protocolVersion: "collab-\(CollabProtocolConstants.version)", accepted: accepted
                ) {
                    if accepted, !changed.isEmpty { try SpeakerVoiceprintStore.saveThrowing(after, root: root) }
                }
            } catch {
                Log.info("collab: shared Voice IDs were not taken, as they or their receipt could not be written")
                result = VoiceprintSyncApplyResult(skipped: result.skipped + changed)
            }
            return result
        }
    }

    // MARK: Conversation

    /// Host side: answers list/push requests until the joiner finishes or disconnects.
    ///
    /// - Parameter isShut: whether People & Voices is locked here. Asked about every request, and
    ///   once more before each answer leaves, as an answer has names in it too: a connection made
    ///   while it was open stays only that long.
    static func serve(
        channel: CollabSecureChannel,
        peerName: String,
        peerId: String? = nil,
        root: URL = MeetingStore.rootDirectory,
        idleTimeout: TimeInterval = 300,
        isVaultOn: @escaping @Sendable () async -> Bool = { false },
        isShut: @escaping @Sendable () async -> Bool = { false },
        onApplied: (@Sendable (VoiceprintSyncApplyResult) async -> Void)? = nil
    ) async throws {
        func checkIsOpen() async throws {
            guard await isShut() else { return }
            await channel.close()
            throw CollabError.denied("People & Voices is locked.")
        }
        while true {
            let message = try await channel.receiveMessage(timeout: idleTimeout)
            try await checkIsOpen()
            switch message {
            case .voiceprintRequest(.listCards):
                let cards = cards(from: AmbientVoiceTraces.shareable(root: root, isVaultOn: await isVaultOn()))
                try await checkIsOpen()
                try await channel.send(.voiceprintResponse(.cards(cards)))
            case .voiceprintRequest(.push(let cards)):
                // Nobody on this Mac asked for them.
                let result = receive(
                    cards, from: SyncPeer(id: peerId ?? "mac:\(peerName)", name: peerName, kind: .mac), accepted: false, root: root)
                // It may have been locked meanwhile. What was held stays held, and nobody is told.
                try await checkIsOpen()
                try await channel.send(.voiceprintResponse(.pushResult(result)))
                await onApplied?(result)
            case .voiceprintRequest(.finish):
                try? await channel.send(.voiceprintResponse(.finished))
                await channel.close()
                return
            case .bye:
                await channel.close()
                return
            default:
                await channel.close()
                throw CollabError.unexpectedMessage(message.kind)
            }
        }
    }

    static func fetchRemoteCards(channel: CollabSecureChannel) async throws -> [VoiceprintSyncCard] {
        try await channel.send(.voiceprintRequest(.listCards))
        let reply = try await channel.receiveMessage(timeout: requestTimeout)
        guard case .voiceprintResponse(.cards(let cards)) = reply else {
            throw CollabError.unexpectedMessage(reply.kind)
        }
        return Array(cards.prefix(VoiceprintSyncCard.maxCards))
    }

    static func push(_ cards: [VoiceprintSyncCard], channel: CollabSecureChannel) async throws -> VoiceprintSyncApplyResult {
        try await channel.send(.voiceprintRequest(.push(cards)))
        let reply = try await channel.receiveMessage(timeout: requestTimeout)
        guard case .voiceprintResponse(.pushResult(let result)) = reply else {
            throw CollabError.unexpectedMessage(reply.kind)
        }
        return result
    }

    static func finish(channel: CollabSecureChannel) async {
        try? await channel.send(.voiceprintRequest(.finish))
        _ = try? await channel.receiveMessage(timeout: 5)
        await channel.close()
    }
}

// MARK: - Your Voice ID Enrollment

/// Shared rules for the 10-second "Enroll My Voice ID" recording. The embedding always comes from
/// the `speaker-embed` child process, so WeSpeaker never loads into the menu-bar process.
enum SelfVoiceEnrollment {
    static let recordingSeconds: TimeInterval = 10
    /// Stopping earlier than this is "too short".
    static let minimumSeconds: Double = 4
    /// At least this much of the clip must sound like speech.
    static let minimumVoicedSeconds: Double = 1.5
    static let sampleRate: Double = 16_000

    static let sampleSentence =
        "“The quick brown fox jumps over the lazy dog. I’m reading this so Yap can recognize my voice in meetings.”"

    enum Issue: Error, Equatable, LocalizedError {
        case tooShort(seconds: Double)
        case noSpeech

        var errorDescription: String? {
            switch self {
            case .tooShort(let s):
                return String(format: "Too short (%.0f s). Keep reading for at least %.0f seconds.", s, SelfVoiceEnrollment.minimumSeconds)
            case .noSpeech:
                return "Yap didn’t hear speech. Check your microphone and read the sentence aloud."
            }
        }
    }

    /// Checks a 16 kHz mono clip before spending a child process on it.
    static func evaluate(samples16k: [Float]) -> Issue? {
        let seconds = Double(samples16k.count) / sampleRate
        if seconds < minimumSeconds { return .tooShort(seconds: seconds) }
        let frame = Int(sampleRate * 0.03)
        var voicedFrames = 0
        var start = 0
        while start + frame <= samples16k.count {
            var sum: Float = 0
            for i in start..<(start + frame) { sum += samples16k[i] * samples16k[i] }
            if (sum / Float(frame)).squareRoot() > 0.012 { voicedFrames += 1 }
            start += frame
        }
        let voiced = Double(voicedFrames * frame) / sampleRate
        return voiced < minimumVoicedSeconds ? .noSpeech : nil
    }

    /// Writes the clip to a temp WAV and runs `<executable> speaker-embed --wav <path>`. Blocking:
    /// call off the main thread.
    static func extractEmbedding(samples16k: [Float], executable: String) throws -> [Float] {
        let tmpWav = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-voice-sample-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }
        let wav = try PCM16WAVFile(creating: tmpWav, sampleRate: 16_000)
        try wav.append(floats: samples16k)
        wav.close(sync: false)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = ["speaker-embed", "--wav", tmpWav.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        struct EmbedOut: Decodable { let embedding: [Float] }
        guard proc.terminationStatus == 0,
              let decoded = try? JSONDecoder().decode(EmbedOut.self, from: outData),
              !decoded.embedding.isEmpty
        else {
            let errStr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(
                domain: "Yap", code: 25,
                userInfo: [NSLocalizedDescriptionKey: errStr.isEmpty ? "Could not extract voice signature." : errStr])
        }
        return decoded.embedding
    }
}
