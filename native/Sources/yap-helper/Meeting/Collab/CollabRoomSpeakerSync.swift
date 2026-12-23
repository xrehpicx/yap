import Foundation

// MARK: - Wire

/// One voice vector shared for a room speaker. Only the embedding travels: never audio, labels,
/// notes, or the ids of other meetings the voice was heard in.
struct RoomSpeakerSharedSample: Codable, Equatable, Sendable {
    var id: String
    var embedding: [Float]
}

/// A speaker who actually spoke in one shared room meeting, as one Yapper knows them.
/// `speakerId` is the speaker's id in the room's final transcript, which every Mac in the room shares.
struct RoomSpeakerShareCard: Codable, Equatable, Sendable {
    var speakerId: String
    var name: String
    var role: String?
    var colorHex: String?
    /// Set when the profile is bound to a Yap Mac (`CollabHello.deviceId`).
    var linkedDeviceId: String?
    var modelVersion: String
    var samples: [RoomSpeakerSharedSample]

    static let maxSamples = 8

    /// A cleaned copy, or nil if the card is not something we would ever apply.
    func sanitized() -> RoomSpeakerShareCard? {
        let cleanName = String(CollabNames.sanitize(name).prefix(VoiceprintSyncCard.maxNameLength))
        let cleanSpeaker = String(speakerId.filter { $0.isLetter || $0.isNumber || "_-:.".contains($0) }.prefix(80))
        guard !cleanName.isEmpty, !cleanSpeaker.isEmpty, !MeetingSpeaker.isUnnamedLabel(cleanName) else { return nil }
        var dimension: Int?
        var clean: [RoomSpeakerSharedSample] = []
        for sample in samples.prefix(Self.maxSamples) {
            guard !sample.embedding.isEmpty, sample.embedding.count <= VoiceprintSyncCard.maxDimensions,
                  sample.embedding.allSatisfy(\.isFinite)
            else { continue }
            if let dimension, dimension != sample.embedding.count { continue }
            let unit = SpeakerVoiceprintStore.normalize(sample.embedding)
            guard !unit.isEmpty else { continue }
            dimension = unit.count
            let id = String(sample.id.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(64))
            clean.append(RoomSpeakerSharedSample(id: id.isEmpty ? "s\(clean.count)" : id, embedding: unit))
        }
        guard !clean.isEmpty else { return nil }
        var copy = self
        copy.speakerId = cleanSpeaker
        copy.name = cleanName
        copy.role = role.map { String(CollabNames.sanitize($0).prefix(80)) }.flatMap { $0.isEmpty ? nil : $0 }
        copy.colorHex = SpeakerVoiceprintStore.normalizedHex(colorHex)
        copy.linkedDeviceId = CollabRoomSpeakerSync.cleanDeviceId(linkedDeviceId)
        copy.modelVersion = String(modelVersion.prefix(40))
        copy.samples = clean
        return copy
    }
}

/// Everything one Mac shares about the speakers of one room meeting (`CollabRoomMessage.roomSpeakerSync`).
struct CollabRoomSpeakerSyncPayload: Codable, Equatable, Sendable {
    var roomId: String
    /// The Mac whose voiceprint library produced these cards (relays keep the original source).
    var sourceDeviceId: String
    var sourceDisplayName: String
    var cards: [RoomSpeakerShareCard]

    static let maxCards = 32

    func sanitized() -> CollabRoomSpeakerSyncPayload? {
        let cleanRoom = String(roomId.prefix(80))
        guard !cleanRoom.isEmpty, let source = CollabRoomSpeakerSync.cleanDeviceId(sourceDeviceId) else { return nil }
        var seen: Set<String> = []
        let clean = cards.prefix(Self.maxCards).compactMap { $0.sanitized() }.filter { seen.insert($0.speakerId).inserted }
        guard !clean.isEmpty else { return nil }
        let name = CollabNames.sanitize(sourceDisplayName)
        return CollabRoomSpeakerSyncPayload(
            roomId: cleanRoom, sourceDeviceId: source, sourceDisplayName: name.isEmpty ? "Yapper" : name, cards: clean)
    }
}

// MARK: - Per-Session State

/// `room_speaker_sync.json` in a room meeting's session folder: what this Mac shares about the
/// room's speakers, and what other Macs in the room shared (kept so late or relayed deliveries
/// apply once the final transcript exists).
struct CollabRoomSpeakerSyncState: Codable, Equatable, Sendable {
    static let fileName = "room_speaker_sync.json"

    var roomId: String
    /// True once this folder holds the room's final transcript and embeddings.
    var ready = false
    var outbound: CollabRoomSpeakerSyncPayload?
    var inbound: [String: CollabRoomSpeakerSyncPayload] = [:]

    static func load(in sessionDir: URL) -> CollabRoomSpeakerSyncState? {
        guard let data = try? Data(contentsOf: sessionDir.appendingPathComponent(fileName)) else { return nil }
        return try? JSONDecoder().decode(CollabRoomSpeakerSyncState.self, from: data)
    }

    func save(in sessionDir: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: sessionDir.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// What to send `recipient`: this Mac's own cards plus relays of everyone else's.
    func payloads(for recipient: String) -> [CollabRoomSpeakerSyncPayload] {
        let others = inbound.keys.sorted().filter { $0 != recipient }.compactMap { inbound[$0] }
        return (outbound.map { [$0] } ?? []) + others
    }
}

// MARK: - Engine

/// Meeting-scoped speaker auto-sync for shared rooms, plus binding a room participant's Mac to a
/// speaker profile (`SpeakerVoiceprintStore.Entry.linkedDeviceId`).
///
/// Privacy invariant: a payload only ever describes speakers who spoke in *this* meeting and
/// matched a local profile confidently. Nothing else in `voiceprints.json` is read into it, and a
/// peer card can never change this Mac's own Voice ID.
enum CollabRoomSpeakerSync {
    /// Only clear matches are shared (`SpeakerMatchSensitivity.balanced`); `?` guesses never are.
    static let confidentCosine: Float = SpeakerMatchSensitivity.balanced.confidentCosine
    /// A shared voice this close to an existing profile is that person.
    static let profileVoiceMatchCosine: Float = 0.72
    /// Samples at least this similar to one already stored add nothing.
    static let duplicateSampleCosine: Float = 0.96
    static let sampleSource = "collab-room"

    static func cleanDeviceId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = String(raw.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(64))
        return clean.isEmpty ? nil : clean
    }

    static func shortHash(_ parts: String...) -> String {
        String(Data(parts.joined(separator: "|").utf8).sha256Hex.prefix(16))
    }

    private static func bestScore(_ vectors: [[Float]], against entry: SpeakerVoiceprintStore.Entry) -> Float? {
        var best: Float?
        for v in vectors {
            var candidates = entry.samples.map(\.embedding)
            if !entry.centroid.isEmpty { candidates.append(entry.centroid) }
            for c in candidates where c.count == v.count {
                let score = SpeakerVoiceprintStore.cosine(v, c)
                if best == nil || score > best! { best = score }
            }
        }
        return best
    }

    // MARK: Outbound

    /// Cards for the speakers of one finished room meeting that this Mac recognizes confidently.
    /// - Only speakers present in the transcript with an embedding (they spoke) are considered.
    /// - This Mac's own user is never described (everyone already has their Voice ID card).
    /// - A Mac owner's close-mic speaker resolves through the profile linked to that Mac; everyone
    ///   else needs a confident voice match. Unsure matches are never shared.
    static func outboundCards(
        speakers: [MeetingSpeaker],
        embeddings: [String: [Float]],
        entries: [SpeakerVoiceprintStore.Entry],
        localDeviceId: String?
    ) -> [RoomSpeakerShareCard] {
        let local = cleanDeviceId(localDeviceId)
        var spoken: [String: (speaker: MeetingSpeaker, unit: [Float])] = [:]
        for speaker in speakers where !speaker.isYou {
            if let local, speaker.id == MeetingMultiMicFusion.speakerId(forDevice: local) { continue }
            let unit = SpeakerVoiceprintStore.normalize(embeddings[speaker.id] ?? speaker.embedding ?? [])
            guard !unit.isEmpty else { continue }
            spoken[speaker.id] = (speaker, unit)
        }

        var cards: [RoomSpeakerShareCard] = []
        var claimed: Set<String> = []
        var unbound: [String: [Float]] = [:]
        for id in spoken.keys.sorted() {
            let (speaker, unit) = spoken[id]!
            if let device = cleanDeviceId(speaker.deviceId), device != local,
               id == MeetingMultiMicFusion.speakerId(forDevice: device),
               let entry = entries.first(where: { !$0.isSelfProfile && $0.linkedDeviceId == device }),
               claimed.insert(entry.id).inserted
            {
                cards.append(card(for: entry, speakerId: id, meetingEmbedding: unit))
            } else {
                unbound[id] = unit
            }
        }

        let match = SpeakerVoiceprintStore.matchDetailed(embeddings: unbound, against: entries, sensitivity: .balanced)
        for id in match.confident.keys.sorted() {
            guard let name = match.confident[id], let unit = unbound[id],
                  let entry = entries.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
                  !entry.isSelfProfile,
                  let score = bestScore([unit], against: entry), score >= confidentCosine,
                  claimed.insert(entry.id).inserted
            else { continue }
            cards.append(card(for: entry, speakerId: id, meetingEmbedding: unit))
        }
        return Array(cards.sorted { $0.speakerId < $1.speakerId }.prefix(CollabRoomSpeakerSyncPayload.maxCards))
    }

    private static func card(
        for entry: SpeakerVoiceprintStore.Entry, speakerId: String, meetingEmbedding unit: [Float]
    ) -> RoomSpeakerShareCard {
        var samples = [RoomSpeakerSharedSample(id: "m-" + shortHash(entry.id, speakerId), embedding: unit)]
        let stored = entry.samples.filter {
            $0.embedding.count == unit.count && $0.resolvedModelVersion == SpeakerVoiceprintStore.currentModelVersion
        }
        for sample in stored.suffix(RoomSpeakerShareCard.maxSamples - 1) {
            samples.append(RoomSpeakerSharedSample(id: "p-" + shortHash(entry.id, sample.id), embedding: sample.embedding))
        }
        return RoomSpeakerShareCard(
            speakerId: speakerId, name: entry.name, role: entry.role, colorHex: entry.colorHex,
            linkedDeviceId: entry.linkedDeviceId, modelVersion: SpeakerVoiceprintStore.currentModelVersion,
            samples: samples)
    }

    // MARK: Profile Resolution & Merging

    enum ProfileResolution: Equatable {
        case existing(index: Int)
        case create
        /// Never merge (e.g. the voice is this Mac's own user, or a profile bound to another Mac).
        case skip
    }

    /// Which local profile a shared person belongs to:
    /// 1. the profile already linked to `deviceId`;
    /// 2. a confident voice match (`>= 0.72`);
    /// 3. the same name, when the embeddings are compatible (or the profile has none);
    /// 4. otherwise a new profile.
    /// "Your Voice ID" is never a target, and neither is a profile bound to a different Mac.
    static func resolveProfile(
        deviceId: String?,
        name: String,
        vectors: [[Float]],
        in entries: [SpeakerVoiceprintStore.Entry]
    ) -> ProfileResolution {
        let device = cleanDeviceId(deviceId)
        if let device, let i = entries.firstIndex(where: { $0.linkedDeviceId == device }) {
            return entries[i].isSelfProfile ? .skip : .existing(index: i)
        }
        func eligible(_ e: SpeakerVoiceprintStore.Entry) -> Bool {
            !e.isSelfProfile && (e.linkedDeviceId == nil || e.linkedDeviceId == device)
        }
        var best: (index: Int, score: Float)?
        for (i, entry) in entries.enumerated() where entry.hasVoiceprint {
            guard let score = bestScore(vectors, against: entry) else { continue }
            if best == nil || score > best!.score { best = (i, score) }
        }
        if let best, best.score >= profileVoiceMatchCosine {
            return eligible(entries[best.index]) ? .existing(index: best.index) : .skip
        }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
            let compatible = vectors.allSatisfy { SpeakerVoiceprintStore.acceptsEmbedding($0, into: entries[i]) }
            return eligible(entries[i]) && compatible ? .existing(index: i) : .skip
        }
        return .create
    }

    /// Adds shared samples to a profile: same embedding space only, skipping repeats and
    /// near-identical vectors, and at the cap dropping the oldest *shared* sample before any
    /// sample recorded on this Mac. Returns how many were added.
    @discardableResult
    static func mergeSamples(_ incoming: [SpeakerVoiceprintStore.VoiceSample], into entry: inout SpeakerVoiceprintStore.Entry) -> Int {
        var samples = entry.samples
        var dimension = SpeakerVoiceprintStore.embeddingDimension(of: entry)
        var added = 0
        for sample in incoming {
            let unit = SpeakerVoiceprintStore.normalize(sample.embedding)
            guard !unit.isEmpty, sample.resolvedModelVersion == SpeakerVoiceprintStore.currentModelVersion else { continue }
            if let dimension, dimension != unit.count { continue }
            if samples.contains(where: { $0.id == sample.id }) { continue }
            if samples.contains(where: {
                $0.embedding.count == unit.count && SpeakerVoiceprintStore.cosine($0.embedding, unit) >= duplicateSampleCosine
            }) { continue }
            var copy = sample
            copy.embedding = unit
            if samples.count >= SpeakerVoiceprintStore.maxSamplesPerProfile {
                samples.remove(at: samples.firstIndex(where: \.isShared) ?? 0)
            }
            samples.append(copy)
            dimension = unit.count
            added += 1
        }
        if added > 0 {
            entry.samples = samples
            entry.centroid = SpeakerVoiceprintStore.recomputeCentroid(from: samples)
            entry.sampleCount = samples.count
        }
        return added
    }

    struct AbsorbOutcome: Equatable {
        /// The local profile's name (which may differ from the sender's spelling).
        var localName: String
        var samplesAdded: Int
        var created: Bool
        var linked: Bool
    }

    /// Merges one shared person into `entries` (see `resolveProfile`). Nil when nothing may change.
    static func absorb(
        name: String,
        role: String?,
        colorHex: String?,
        deviceId: String?,
        deviceName: String?,
        samples: [SpeakerVoiceprintStore.VoiceSample],
        into entries: inout [SpeakerVoiceprintStore.Entry],
        localDeviceId: String?,
        now: String
    ) -> AbsorbOutcome? {
        let device = cleanDeviceId(deviceId)
        if let device, device == cleanDeviceId(localDeviceId) { return nil }
        let units = samples.map { SpeakerVoiceprintStore.normalize($0.embedding) }.filter { !$0.isEmpty }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch resolveProfile(deviceId: device, name: cleanName, vectors: units, in: entries) {
        case .skip:
            return nil
        case .existing(let index):
            var entry = entries[index]
            var linked = false
            if let device, entry.linkedDeviceId != device {
                entry.linkedDeviceId = device
                linked = true
            }
            if device != nil, let deviceName = deviceName.flatMap({ CollabNames.sanitize($0).isEmpty ? nil : CollabNames.sanitize($0) }),
               entry.linkedDeviceName != deviceName
            {
                entry.linkedDeviceName = deviceName
                linked = true
            }
            let added = mergeSamples(samples, into: &entry)
            if entry.role == nil, let role { entry.role = role }
            if entry.colorHex == nil { entry.colorHex = SpeakerVoiceprintStore.normalizedHex(colorHex) }
            if added > 0 || linked { entry.updatedAt = now }
            entries[index] = entry
            return AbsorbOutcome(localName: entry.name, samplesAdded: added, created: false, linked: linked)
        case .create:
            guard !cleanName.isEmpty, !MeetingSpeaker.isUnnamedLabel(cleanName) else { return nil }
            var entry = SpeakerVoiceprintStore.Entry(
                name: cleanName, role: role, colorHex: colorHex, updatedAt: now,
                linkedDeviceId: device, linkedDeviceName: deviceName.map(CollabNames.sanitize))
            let added = mergeSamples(samples, into: &entry)
            guard added > 0 else { return nil }
            entry.updatedAt = now
            entries.append(entry)
            return AbsorbOutcome(localName: entry.name, samplesAdded: added, created: true, linked: device != nil)
        }
    }

    // MARK: Device Binding

    /// Links every other Mac in a finished room to a local profile and feeds it that person's
    /// shared Voice ID and the clean close-mic embedding their own Mac captured. Returns the names
    /// of profiles that changed.
    @discardableResult
    static func bindRoomDevices(
        doc: MeetingTranscriptDocument,
        embeddings: [String: [Float]],
        roomVoiceCards: [String: VoiceprintSyncCard],
        into entries: inout [SpeakerVoiceprintStore.Entry],
        localDeviceId: String?,
        now: String
    ) -> [String] {
        guard let collab = doc.collab else { return [] }
        let local = cleanDeviceId(localDeviceId ?? collab.localDeviceId)
        let roomId = collab.roomId
        var changed: [String] = []
        for participant in collab.participants {
            guard let device = cleanDeviceId(participant.deviceId), device != local else { continue }
            let displayName = CollabNames.sanitize(participant.displayName)
            let card = roomVoiceCards[device]?.sanitized() ?? roomVoiceCards[participant.deviceId]?.sanitized()
            var samples: [SpeakerVoiceprintStore.VoiceSample] = []
            if let card, card.modelVersion == SpeakerVoiceprintStore.currentModelVersion {
                samples.append(SpeakerVoiceprintStore.VoiceSample(
                    id: "voiceid-" + shortHash(device, card.id, card.updatedAt),
                    label: "Voice ID shared by \(displayName.isEmpty ? card.name : displayName)",
                    embedding: card.centroid, createdAt: now, modelVersion: card.modelVersion,
                    syncedFrom: displayName.isEmpty ? nil : displayName, source: sampleSource, roomId: roomId))
            }
            let speakerId = MeetingMultiMicFusion.speakerId(forDevice: device)
            if let close = embeddings[speakerId], !close.isEmpty {
                samples.append(SpeakerVoiceprintStore.VoiceSample(
                    id: "closemic-" + shortHash(roomId, device),
                    label: "Close mic in a shared room",
                    meetingId: doc.id, speakerId: speakerId, embedding: close, createdAt: now,
                    source: sampleSource, roomId: roomId))
            }
            guard !samples.isEmpty else { continue }
            let name = card?.name ?? displayName
            guard let outcome = absorb(
                name: name, role: card?.role, colorHex: card?.colorHex, deviceId: device, deviceName: displayName,
                samples: samples, into: &entries, localDeviceId: local, now: now)
            else { continue }
            if outcome.samplesAdded > 0 || outcome.created || outcome.linked { changed.append(outcome.localName) }
        }
        return changed
    }

    // MARK: Inbound

    struct ApplyResult: Equatable {
        /// `speakerId -> name` applied to still-unnamed speakers in the transcript.
        var renamed: [String: String] = [:]
        /// Local profiles that gained samples, were created, or were linked to a Mac.
        var profilesUpdated: [String] = []
        /// The same, but waiting in the sync ledger for the user to keep them.
        var profilesHeld: [String] = []

        var isEmpty: Bool { renamed.isEmpty && profilesUpdated.isEmpty && profilesHeld.isEmpty }
    }

    /// What other people's Macs would change in this Mac's profiles is held for the user, one
    /// receipt for each Mac. `source` is nil when the profiles say themselves whose they are.
    /// False when there was nothing the user has not been offered before.
    @discardableResult
    private static func hold(
        from old: [SpeakerVoiceprintStore.Entry], to new: [SpeakerVoiceprintStore.Entry], roomId: String,
        source: SyncPeer?, root: URL
    ) -> Bool {
        guard old != new else { return false }
        var isNews = false
        let known = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let changed = new.filter { known[$0.id] != $0 }
        let groups = Dictionary(grouping: changed) { entry -> SyncPeer in
            source ?? SyncPeer(
                id: entry.linkedDeviceId ?? "room:\(roomId)", name: entry.linkedDeviceName ?? entry.name, kind: .mac)
        }
        let ledger = SyncProvenanceLedger.forMeetings(root)
        for (peer, entries) in groups.sorted(by: { $0.key.id < $1.key.id }) {
            do {
                let receipt = try ledger.record(
                    peer: peer, items: SyncLedgerDiff.people(from: entries.compactMap { known[$0.id] }, to: entries),
                    protocolVersion: "collab-\(CollabProtocolConstants.version)")
                if receipt != nil { isNews = true }
            } catch {
                Log.info("collab: shared speakers were not kept (\(error.localizedDescription))")
            }
        }
        return isNews
    }

    /// Names still-unnamed (`Speaker N`) speakers. Never touches "You", a name the local user
    /// typed (`protectedSpeakerIds` / any non-placeholder name), or a "mark as unknown" decision.
    @discardableResult
    static func applyNames(
        _ names: [String: String],
        to doc: inout MeetingTranscriptDocument,
        protectedSpeakerIds: Set<String>
    ) -> [String: String] {
        var used = Set(doc.speakers.map(\.displayName).filter { !MeetingSpeaker.isUnnamedLabel($0) }.map { $0.lowercased() })
        var applied: [String: String] = [:]
        for id in names.keys.sorted() {
            guard let name = names[id], !MeetingSpeaker.isUnnamedLabel(name),
                  !protectedSpeakerIds.contains(id), doc.speakerMatchDecisions?[id] == nil,
                  let index = doc.speakers.firstIndex(where: { $0.id == id }),
                  !doc.speakers[index].isYou,
                  MeetingSpeaker.isUnnamedLabel(doc.speakers[index].displayName),
                  doc.speakerRenames[id].map(MeetingSpeaker.isUnnamedLabel) ?? true,
                  used.insert(name.lowercased()).inserted
            else { continue }
            doc.speakerRenames[id] = name
            doc.speakers[index].displayName = name
            doc.speakerSuggestions?[id] = nil
            for i in doc.segments.indices where doc.segments[i].speakerId == id {
                doc.segments[i].speakerLabel = name
            }
            applied[id] = name
        }
        return applied
    }

    /// Applies one peer's payload: merges each card's samples into `entries` and, when `doc` is the
    /// room's final transcript, names the matching still-unnamed speakers.
    static func apply(
        _ payload: CollabRoomSpeakerSyncPayload,
        to doc: inout MeetingTranscriptDocument?,
        entries: inout [SpeakerVoiceprintStore.Entry],
        localDeviceId: String?,
        protectedSpeakerIds: Set<String> = [],
        now: String = ISO8601DateFormatter().string(from: Date())
    ) -> ApplyResult {
        let local = cleanDeviceId(localDeviceId)
        guard let payload = payload.sanitized(), payload.sourceDeviceId != local else { return ApplyResult() }
        var result = ApplyResult()
        var names: [String: String] = [:]
        for card in payload.cards where card.modelVersion == SpeakerVoiceprintStore.currentModelVersion {
            if let local, card.linkedDeviceId == local { continue }
            if let speaker = doc?.speakers.first(where: { $0.id == card.speakerId }),
               speaker.isYou || (local != nil && speaker.id == MeetingMultiMicFusion.speakerId(forDevice: local!))
            { continue }
            let samples = card.samples.map { s in
                SpeakerVoiceprintStore.VoiceSample(
                    id: "room-" + shortHash(payload.roomId, payload.sourceDeviceId, card.speakerId, s.id),
                    label: "Shared by \(payload.sourceDisplayName) in a room",
                    meetingId: doc?.id, speakerId: card.speakerId, embedding: s.embedding, createdAt: now,
                    modelVersion: card.modelVersion, syncedFrom: payload.sourceDisplayName,
                    source: sampleSource, roomId: payload.roomId)
            }
            guard let outcome = absorb(
                name: card.name, role: card.role, colorHex: card.colorHex, deviceId: card.linkedDeviceId,
                deviceName: nil, samples: samples, into: &entries, localDeviceId: local, now: now)
            else { continue }
            names[card.speakerId] = outcome.localName
            if outcome.samplesAdded > 0 || outcome.created || outcome.linked {
                result.profilesUpdated.append(outcome.localName)
            }
        }
        if var d = doc {
            result.renamed = applyNames(names, to: &d, protectedSpeakerIds: protectedSpeakerIds)
            doc = d
        }
        return result
    }

    /// Speakers the local user named or marked unknown by hand (from `manifest.jsonl`).
    static func protectedSpeakerIds(in sessionDir: URL) -> Set<String> {
        var ids: Set<String> = []
        for event in MeetingStore.readManifest(in: sessionDir) {
            switch event {
            case .speakerRenamed(let id, _), .speakerMarkedUnknown(let id): ids.insert(id)
            default: break
            }
        }
        return ids
    }

    // MARK: Session Folder I/O

    /// Run once this Mac holds a room's final transcript (host after finalizing, peers after
    /// importing the package): links room Macs to profiles, works out what this Mac shares, and
    /// applies anything peers already sent. Returns the payload to send (nil when off or empty)
    /// and whether the transcript changed.
    @discardableResult
    static func prepareLocal(
        sessionDir: URL,
        roomId: String,
        localDeviceId: String,
        localDisplayName: String,
        voiceprintRoot: URL,
        autoSync: Bool,
        now: String = ISO8601DateFormatter().string(from: Date())
    ) -> (payload: CollabRoomSpeakerSyncPayload?, transcriptChanged: Bool) {
        guard autoSync, let doc = MeetingStore.loadTranscript(in: sessionDir) else { return (nil, false) }
        let embeddings = MeetingStore.loadSpeakerEmbeddings(in: sessionDir)
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let original = SpeakerVoiceprintStore.load(root: voiceprintRoot)
        var entries = original
        bindRoomDevices(
            doc: doc, embeddings: embeddings, roomVoiceCards: CollabRoomVoiceIDs.load(in: sessionDir).cards,
            into: &entries, localDeviceId: localDeviceId, now: now)
        hold(from: original, to: entries, roomId: roomId, source: nil, root: voiceprintRoot)

        let cards = outboundCards(speakers: doc.speakers, embeddings: embeddings, entries: entries, localDeviceId: localDeviceId)
        let payload = CollabRoomSpeakerSyncPayload(
            roomId: roomId, sourceDeviceId: localDeviceId, sourceDisplayName: localDisplayName, cards: cards
        ).sanitized()
        var state = CollabRoomSpeakerSyncState.load(in: sessionDir) ?? CollabRoomSpeakerSyncState(roomId: roomId)
        state.roomId = roomId
        state.ready = true
        state.outbound = payload
        state.save(in: sessionDir)
        let applied = applyStored(Array(state.inbound.values), sessionDir: sessionDir, localDeviceId: localDeviceId,
                                  voiceprintRoot: voiceprintRoot, now: now)
        return (payload, !applied.renamed.isEmpty)
    }

    enum ReceiveOutcome: Equatable {
        /// Auto-sync is off, or the payload was invalid / from this Mac.
        case ignored
        /// Kept until this folder holds the room's final transcript.
        case stored
        case applied(ApplyResult)
    }

    /// Stores a peer's payload with the room meeting and applies it once the final transcript is here.
    @discardableResult
    static func receive(
        _ payload: CollabRoomSpeakerSyncPayload,
        sessionDir: URL,
        localDeviceId: String,
        voiceprintRoot: URL,
        autoSync: Bool,
        now: String = ISO8601DateFormatter().string(from: Date())
    ) -> ReceiveOutcome {
        guard autoSync, let clean = payload.sanitized(), clean.sourceDeviceId != cleanDeviceId(localDeviceId) else {
            return .ignored
        }
        var state = CollabRoomSpeakerSyncState.load(in: sessionDir) ?? CollabRoomSpeakerSyncState(roomId: clean.roomId)
        guard state.roomId == clean.roomId else { return .ignored }
        state.inbound[clean.sourceDeviceId] = clean
        state.save(in: sessionDir)
        guard state.ready else { return .stored }
        return .applied(applyStored([clean], sessionDir: sessionDir, localDeviceId: localDeviceId,
                                    voiceprintRoot: voiceprintRoot, now: now))
    }

    private static func applyStored(
        _ payloads: [CollabRoomSpeakerSyncPayload],
        sessionDir: URL,
        localDeviceId: String,
        voiceprintRoot: URL,
        now: String
    ) -> ApplyResult {
        guard !payloads.isEmpty else { return ApplyResult() }
        var doc = MeetingStore.loadTranscript(in: sessionDir)
        let protected = protectedSpeakerIds(in: sessionDir)
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let original = SpeakerVoiceprintStore.load(root: voiceprintRoot)
        var total = ApplyResult()
        for payload in payloads.sorted(by: { $0.sourceDeviceId < $1.sourceDeviceId }) {
            var entries = original
            let r = apply(payload, to: &doc, entries: &entries, localDeviceId: localDeviceId,
                          protectedSpeakerIds: protected, now: now)
            total.renamed.merge(r.renamed) { a, _ in a }
            let source = SyncPeer(id: payload.sourceDeviceId, name: payload.sourceDisplayName, kind: .mac)
            if hold(from: original, to: entries, roomId: payload.roomId, source: source, root: voiceprintRoot) {
                total.profilesHeld += r.profilesUpdated
            }
        }
        if !total.renamed.isEmpty, let doc { try? MeetingStore.saveTranscript(doc, in: sessionDir) }
        return total
    }
}
