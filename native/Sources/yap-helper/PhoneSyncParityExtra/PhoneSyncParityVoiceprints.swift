import CryptoKit
import Foundation

// Named voiceprints, both ways. The record and its merge are the same on the iPhone
// (`YapVoiceprintSync.swift` in YapCore), rule for rule: two devices that hold the same two
// records make the same third one, whichever of them does it and in whichever order.

/// One person's voice as it goes between a Mac and an iPhone. No audio, no sample of where they
/// were heard, no notes.
struct YapVoiceprintSyncRecord: Codable, Equatable, Identifiable, Sendable {
    static let dimensions = 256
    static let maxNameLength = 80
    static let maxSampleCount = 10_000
    static let maxSyncVersion = 1_000_000_000
    /// A clock may run a day ahead. Further than that a record would win for ever.
    static let maxClockSkew: Double = 24 * 60 * 60

    var id: String
    var displayName: String
    /// 256 numbers of length one. Empty in a tombstone: a deleted voice is not kept.
    var embedding: [Float]
    var sampleCount: Int
    /// Seconds since 1970.
    var updatedAt: Double
    var syncVersion: Int
    /// The voiceprint was deleted. It stays deleted: enrolling the person again makes a new `id`.
    var isDeleted: Bool
    /// The voice of the user of both devices: "You" on the iPhone, their own Voice ID on the Mac.
    /// Left out for everybody else, and by a Yap from before 0.1.91.
    var isSelfProfile: Bool?

    /// The record as it may be stored, or nil when it may not be: an identifier that is not one,
    /// anything but 256 finite numbers, a vector with no direction, or counts that make no sense.
    func validated(now: Double) -> YapVoiceprintSyncRecord? {
        guard let id = PhoneSyncParityText.id(id), updatedAt.isFinite, updatedAt >= 0,
              updatedAt <= now + Self.maxClockSkew, (0...Self.maxSyncVersion).contains(syncVersion)
        else { return nil }
        if isDeleted { return tombstone }
        guard let name = PhoneSyncParityText.line(displayName, limit: Self.maxNameLength),
              (1...Self.maxSampleCount).contains(sampleCount), let unit = Self.unit(embedding)
        else { return nil }
        var record = self
        record.id = id
        record.displayName = name
        record.embedding = unit
        if isSelfProfile != true { record.isSelfProfile = nil }
        return record
    }

    /// The same record deleted: neither the voice nor the name is left in it.
    var tombstone: YapVoiceprintSyncRecord {
        YapVoiceprintSyncRecord(
            id: id, displayName: "", embedding: [], sampleCount: 0, updatedAt: updatedAt, syncVersion: syncVersion,
            isDeleted: true, isSelfProfile: isSelfProfile == true ? true : nil)
    }

    /// `vector` at length one, or nil unless it is 256 finite numbers that point somewhere. One
    /// already that long is left to the bit, so checking a record twice does not change it.
    static func unit(_ vector: [Float]) -> [Float]? {
        guard vector.count == dimensions, vector.allSatisfy(\.isFinite) else { return nil }
        let length = vector.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
        guard length.isFinite, length > 1e-6 else { return nil }
        guard abs(length - 1) > 1e-4 else { return vector }
        return vector.map { Float(Double($0) / length) }
    }
}

enum YapVoiceprintMerge {
    /// Two records of one person this unlike are not averaged: one of them is somebody else.
    static let sameVoiceCosine = 0.5

    /// What two records with one `id` come to. The same whichever way round they are given.
    ///
    /// A deletion beats everything. Otherwise the higher `syncVersion` wins whole. Two different
    /// records of one version were changed apart, and are combined into the next version: the
    /// voices averaged by how many samples each was made from, under the newer name.
    static func merge(_ a: YapVoiceprintSyncRecord, _ b: YapVoiceprintSyncRecord) -> YapVoiceprintSyncRecord {
        let isSelf: Bool? = a.isSelfProfile == true || b.isSelfProfile == true ? true : nil
        if a.isDeleted || b.isDeleted {
            var gone = (a.isDeleted ? a : b).tombstone
            gone.isSelfProfile = isSelf
            gone.updatedAt = max(a.updatedAt, b.updatedAt)
            gone.syncVersion = max(a.syncVersion, b.syncVersion)
            return gone
        }
        if a.syncVersion != b.syncVersion { return a.syncVersion > b.syncVersion ? a : b }
        if a == b { return a }
        let (newer, older) = precedes(a, b) ? (b, a) : (a, b)
        var merged = newer
        merged.isSelfProfile = isSelf
        merged.syncVersion = min(YapVoiceprintSyncRecord.maxSyncVersion, newer.syncVersion + 1)
        guard newer.embedding != older.embedding, newer.embedding.count == older.embedding.count else {
            merged.sampleCount = max(newer.sampleCount, older.sampleCount)
            return merged
        }
        var cosine = 0.0
        for (newValue, oldValue) in zip(newer.embedding, older.embedding) {
            cosine += Double(newValue) * Double(oldValue)
        }
        guard cosine >= sameVoiceCosine else { return merged }
        let newWeight = Double(newer.sampleCount)
        let oldWeight = Double(older.sampleCount)
        let totalWeight = Double(newer.sampleCount + older.sampleCount)
        let mixed: [Float] = zip(newer.embedding, older.embedding).map { (newValue: Float, oldValue: Float) -> Float in
            let weightedSum = Double(newValue) * newWeight + Double(oldValue) * oldWeight
            return Float(weightedSum / totalWeight)
        }
        guard let unit = YapVoiceprintSyncRecord.unit(mixed) else { return merged }
        merged.embedding = unit
        merged.sampleCount = min(YapVoiceprintSyncRecord.maxSampleCount, newer.sampleCount + older.sampleCount)
        return merged
    }

    /// `a` is the older of the two. Records of the same moment are still told apart, the same way
    /// on every device.
    private static func precedes(_ a: YapVoiceprintSyncRecord, _ b: YapVoiceprintSyncRecord) -> Bool {
        if a.updatedAt != b.updatedAt { return a.updatedAt < b.updatedAt }
        if a.displayName != b.displayName {
            return a.displayName.unicodeScalars.lexicographicallyPrecedes(b.displayName.unicodeScalars)
        }
        if a.sampleCount != b.sampleCount { return a.sampleCount < b.sampleCount }
        return a.embedding.lexicographicallyPrecedes(b.embedding)
    }

    /// Everything both sides know, one record to an `id`, ordered by it.
    static func merge(
        _ local: [YapVoiceprintSyncRecord], _ remote: [YapVoiceprintSyncRecord]
    ) -> [YapVoiceprintSyncRecord] {
        var byID: [String: YapVoiceprintSyncRecord] = [:]
        for record in local + remote {
            byID[record.id] = byID[record.id].map { merge($0, record) } ?? record
        }
        return byID.values.sorted { $0.id < $1.id }
    }

    /// No more than `limit` of `records`, ordered by `id`. People come before deletions, then what
    /// changed last, then the lower `id`, so the same records always leave the same ones.
    static func capped(_ records: [YapVoiceprintSyncRecord], to limit: Int) -> [YapVoiceprintSyncRecord] {
        guard records.count > limit else { return records.sorted { $0.id < $1.id } }
        let ranked = records.sorted { a, b in
            if a.isDeleted != b.isDeleted { return b.isDeleted }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.id < b.id
        }
        return ranked.prefix(max(0, limit)).sorted { $0.id < $1.id }
    }
}

// MARK: - The endpoint

/// `POST /v1/sync/voiceprints` body: everything the iPhone has, tombstones included.
struct PhoneSyncVoiceprintsRequest: Decodable, Sendable {
    var requestId: String?
    var records: [YapVoiceprintSyncRecord]
    /// The iPhone knows `isSelfProfile` and asks whether this Mac does.
    var selfProfiles: Bool?
}

/// Everything both sides know now, for the iPhone to keep as its own.
struct PhoneSyncVoiceprintsResponse: Codable, Equatable, Sendable {
    var requestId: String?
    var records: [YapVoiceprintSyncRecord]
    /// How many of the iPhone's records were not voiceprints, and were left out.
    var rejected: Int
    var serverTime: Double
    /// True for an iPhone that asked: it can send its user's own voice.
    var selfProfiles: Bool?
}

enum PhoneSyncVoiceprints {
    /// The most that is ever taken, kept or answered with, tombstones included.
    static let maxRecords = 500
}

extension PhoneSyncParityHandler {
    func syncVoiceprints(
        _ request: PhoneSyncVoiceprintsRequest, device: PhoneSyncDevice
    ) async throws -> PhoneSyncVoiceprintsResponse {
        guard request.records.count <= PhoneSyncVoiceprints.maxRecords else { throw PhoneSyncParityFailure.tooLarge }
        let now = host.now().timeIntervalSince1970
        let incoming = request.records.compactMap { $0.validated(now: now) }
        let kept = try await host.updateVoiceprints(PhoneSyncText.clean(device.deviceName, limit: 64)) { local in
            YapVoiceprintMerge.merge(local.compactMap { $0.validated(now: now) }, incoming)
        }
        // A voice this iPhone still has and that was deleted is said first, however full the answer:
        // left out, the iPhone would send it back at the next sync.
        let has = Set(incoming.filter { !$0.isDeleted }.map(\.id)), agreed = kept.compactMap { $0.validated(now: now) }
        let deletions = agreed.filter { $0.isDeleted && has.contains($0.id) }
        let rest = YapVoiceprintMerge.capped(
            agreed.filter { !$0.isDeleted || !has.contains($0.id) }, to: PhoneSyncVoiceprints.maxRecords - deletions.count)
        return PhoneSyncVoiceprintsResponse(
            requestId: PhoneSyncParityText.id(request.requestId), records: (deletions + rest).sorted { $0.id < $1.id },
            rejected: request.records.count - incoming.count, serverTime: now,
            selfProfiles: request.selfProfiles == true ? true : nil)
    }
}

// MARK: - This Mac's voiceprints

/// Keeps `SpeakerVoiceprintStore` and what was last agreed with an iPhone in step.
///
/// The store knows nothing of versions or deletions, so those are kept beside it, in
/// `voiceprint-sync.json` (mode 0600). A profile that changed since the last sync goes out as the
/// next version, and one that was synced and is gone goes out as a tombstone. So does one whose
/// voice was cleared and whose profile stayed: its embedding leaves the ledger the next time
/// `update` runs, before anything is merged or sent. That is for good. A voice enrolled into the
/// same profile later stays on this Mac, because a store that got the old one back would look
/// just the same.
struct PhoneSyncVoiceprintLedger {
    static let fileName = "voiceprint-sync.json"

    struct Item: Codable, Equatable {
        var record: YapVoiceprintSyncRecord
        /// The store's own `updatedAt` for the profile when `record` was agreed. Nil when the
        /// record has no profile of its own here: it is then never taken for a deleted one.
        var profileUpdatedAt: String?
        /// What the profile itself was then (`digest`): two changes can have the same date, which
        /// counts whole seconds. Nil in a file from before this was noted.
        var profileDigest: String?

        /// Whether `profile` is still as it was when `record` was agreed.
        func isAbout(_ profile: SpeakerVoiceprintStore.Entry) -> Bool {
            guard profileUpdatedAt == profile.updatedAt else { return false }
            // Also for a file from before records said whose voice is the user's own.
            guard (record.isSelfProfile == true) == profile.isSelfProfile else { return false }
            if let profileDigest { return profileDigest == PhoneSyncVoiceprintLedger.digest(profile) }
            // It cannot be told, unless the voice is the very one that was sent.
            return record.displayName == profile.name && record.embedding == YapVoiceprintSyncRecord.unit(profile.centroid)
        }
    }

    /// Changes with everything a record has of a profile.
    static func digest(_ profile: SpeakerVoiceprintStore.Entry) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(profile.name.utf8.count) \(profile.name) \(profile.sampleCount)".utf8))
        for value in profile.centroid { withUnsafeBytes(of: value.bitPattern.littleEndian) { hash.update(bufferPointer: $0) } }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    var root: URL = MeetingStore.rootDirectory
    var now: () -> Date = Date.init
    /// What the user of this Mac is called when their voice comes from an iPhone, where it is "You".
    var ownName: () -> String = { NSFullUserName() }

    private var url: URL { root.appendingPathComponent(Self.fileName) }

    typealias Saving = (
        _ old: [SpeakerVoiceprintStore.Entry], _ new: [SpeakerVoiceprintStore.Entry], _ save: () throws -> Void
    ) throws -> Void

    /// Returns all that was agreed, also the deletions the file had no room for.
    ///
    /// - Parameter saving: told what the profiles are and what they are about to be, and writes them by
    ///   calling `save`. When it throws, neither they nor the file beside them are touched.
    func update(
        from peer: String,
        saving: Saving = { _, _, save in try save() },
        _ merge: ([YapVoiceprintSyncRecord]) -> [YapVoiceprintSyncRecord]
    ) throws -> [YapVoiceprintSyncRecord] {
        // Held throughout: two iPhones, or a name typed on this Mac, cannot come in between.
        MeetingStore.reviewLock.lock()
        defer { MeetingStore.reviewLock.unlock() }
        let known = try readLedger()
        let profiles = try readProfiles(ledgerIsEmpty: known.isEmpty)
        let local = current(profiles: profiles, known: known)
        let merged = merge(local.map(\.record))
        // A deletion is carried out even when there is no room to remember it, and a voice there is
        // no room for never becomes a profile. One that has a profile already keeps it.
        let limit = PhoneSyncVoiceprints.maxRecords
        let room = Set(YapVoiceprintMerge.capped(merged, to: limit).map(\.id))
        let applied = try apply(
            merged.filter { $0.isDeleted || room.contains($0.id) }, over: local, profiles: profiles, from: peer,
            saving: saving)
        let ids = Set(YapVoiceprintMerge.capped(applied.map(\.record), to: limit).map(\.id))
        let kept = applied.filter { ids.contains($0.record.id) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try AtomicFileWriter.write(try encoder.encode(kept), to: url, mode: 0o600)
        return applied.map(\.record)
    }

    /// Takes over what the profiles are now: a voice that has changed or gone here is not kept as it
    /// was until an iPhone next asks.
    func refresh() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        _ = try update(from: "") { $0 }
    }

    private func readLedger() throws -> [Item] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([Item].self, from: Data(contentsOf: url))
    }

    /// The profiles, or an error when they cannot be read. An unreadable file must not look like
    /// one with nobody in it: every voice would go out as deleted.
    private func readProfiles(ledgerIsEmpty: Bool) throws -> [SpeakerVoiceprintStore.Entry] {
        let file = SpeakerVoiceprintStore.fileURL(root: root)
        guard FileManager.default.fileExists(atPath: file.path) else {
            guard ledgerIsEmpty else { throw PhoneSyncParityFailure.unavailable }
            return []
        }
        _ = try JSONDecoder().decode([SpeakerVoiceprintStore.Entry].self, from: Data(contentsOf: file))
        return SpeakerVoiceprintStore.load(root: root)
    }

    /// The profile is there and the voice in it is not.
    private static func isCleared(_ profile: SpeakerVoiceprintStore.Entry) -> Bool {
        !profile.hasVoiceprint || profile.centroid.isEmpty
    }

    /// What this Mac holds right now, with what changed here since the last sync counted.
    private func current(profiles: [SpeakerVoiceprintStore.Entry], known: [Item]) -> [Item] {
        let time = now().timeIntervalSince1970
        var items = Dictionary(known.map { ($0.record.id, $0) }, uniquingKeysWith: { first, _ in first })
        let present = Set(profiles.map(\.id)), cleared = Set(profiles.filter(Self.isCleared).map(\.id))
        for (id, item) in items where !item.record.isDeleted {
            guard cleared.contains(id) || (item.profileUpdatedAt != nil && !present.contains(id)) else { continue }
            var gone = item.record.tombstone
            gone.syncVersion = min(YapVoiceprintSyncRecord.maxSyncVersion, gone.syncVersion + 1)
            gone.updatedAt = time
            items[id] = Item(record: gone, profileUpdatedAt: nil)
        }
        for profile in profiles where !Self.isCleared(profile) {
            if let item = items[profile.id], item.record.isDeleted || item.isAbout(profile) { continue }
            let version = items[profile.id].map {
                min(YapVoiceprintSyncRecord.maxSyncVersion, $0.record.syncVersion + 1)
            } ?? 1
            let changed = ISO8601DateFormatter().date(from: profile.updatedAt)?.timeIntervalSince1970 ?? time
            let record = YapVoiceprintSyncRecord(
                id: profile.id, displayName: profile.name, embedding: profile.centroid,
                sampleCount: min(YapVoiceprintSyncRecord.maxSampleCount, max(1, profile.sampleCount)),
                updatedAt: min(changed, time), syncVersion: version, isDeleted: false,
                isSelfProfile: profile.isSelfProfile ? true : nil)
            // A voice from another model (192 numbers, say) stays on this Mac.
            guard let valid = record.validated(now: time) else { continue }
            items[profile.id] = Item(record: valid, profileUpdatedAt: profile.updatedAt, profileDigest: Self.digest(profile))
        }
        return items.values.sorted { $0.record.id < $1.record.id }
    }

    /// Puts what was agreed into the profiles. Your own Voice ID is never changed or deleted from
    /// an iPhone. One comes from an iPhone only while this Mac has none and none was deleted here.
    private func apply(
        _ merged: [YapVoiceprintSyncRecord], over local: [Item], profiles: [SpeakerVoiceprintStore.Entry],
        from peer: String, saving: Saving
    ) throws -> [Item] {
        let before = Dictionary(local.map { ($0.record.id, $0) }, uniquingKeysWith: { first, _ in first })
        let stamp = ISO8601DateFormatter().string(from: now())
        var entries = profiles
        var changed = false
        var kept: [Item] = []
        let takesOwnVoice = !merged.contains { $0.isDeleted && $0.isSelfProfile == true }
        for record in merged {
            if let item = before[record.id], item.record == record {
                kept.append(item)
                continue
            }
            let index = entries.firstIndex { $0.id == record.id }
            if let index, entries[index].isSelfProfile {
                if let item = before[record.id] { kept.append(item) }
                continue
            }
            if record.isDeleted {
                // Only a deletion that is news takes the profile. One made by clearing the voice
                // here leaves the name and the notes the user kept.
                if let index, before[record.id]?.record.isDeleted != true {
                    entries.remove(at: index)
                    changed = true
                }
                kept.append(Item(record: record, profileUpdatedAt: nil))
                continue
            }
            if let index, Self.isCleared(entries[index]) {
                // The iPhone still has a voice that was cleared here before the ledger knew of it.
                var gone = record.tombstone
                gone.syncVersion = min(YapVoiceprintSyncRecord.maxSyncVersion, gone.syncVersion + 1)
                kept.append(Item(record: gone, profileUpdatedAt: nil))
                continue
            }
            if record.isSelfProfile == true, index != nil || !takesOwnVoice || entries.contains(where: \.isSelfProfile) {
                // Whose voice is "yours" on this Mac is only ever changed on this Mac.
                kept.append(before[record.id] ?? Item(record: record, profileUpdatedAt: nil))
                continue
            }
            var name = record.displayName
            if record.isSelfProfile == true, ["you", "me"].contains(name.lowercased()) {
                name = PhoneSyncParityText.line(ownName(), limit: YapVoiceprintSyncRecord.maxNameLength) ?? name
            }
            // When the voice changed, not when it got here: a profile the ledger has no room for is
            // then as old at the next sync as it was at this one, and does not push out another.
            let changedAt = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: record.updatedAt))
            let sample = SpeakerVoiceprintStore.VoiceSample(
                id: "sync-" + record.id, label: "Synced from \(peer)", embedding: record.embedding, createdAt: stamp,
                syncedFrom: peer)
            if let index {
                guard SpeakerVoiceprintStore.acceptsEmbedding(record.embedding, into: entries[index]) else {
                    let item = before[record.id]
                    kept.append(Item(record: record, profileUpdatedAt: item?.profileUpdatedAt, profileDigest: item?.profileDigest))
                    continue
                }
                var samples = entries[index].samples.filter { $0.id != sample.id }
                if samples.count >= SpeakerVoiceprintStore.maxSamplesPerProfile { samples.removeFirst() }
                samples.append(sample)
                entries[index].name = record.displayName
                entries[index].samples = samples
                entries[index].centroid = SpeakerVoiceprintStore.recomputeCentroid(from: samples)
                entries[index].sampleCount = samples.count
                entries[index].updatedAt = changedAt
            } else if entries.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                // This Mac already knows somebody of that name. Theirs is kept beside it rather
                // than mixed into a voice the user of this Mac enrolled.
                kept.append(Item(record: record, profileUpdatedAt: nil))
                continue
            } else {
                entries.append(
                    SpeakerVoiceprintStore.Entry(
                        id: record.id, name: name, samples: [sample], updatedAt: changedAt,
                        isSelf: record.isSelfProfile))
            }
            changed = true
            kept.append(Item(record: record, profileUpdatedAt: changedAt))
        }
        if changed {
            // As they are read again: a save leaves out samples that do not fit.
            let saved = Dictionary(SpeakerVoiceprintStore.asSaved(entries).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for i in kept.indices where kept[i].profileUpdatedAt != nil && kept[i].record != before[kept[i].record.id]?.record {
                if let entry = saved[kept[i].record.id], entry.updatedAt == kept[i].profileUpdatedAt { kept[i].profileDigest = Self.digest(entry) }
            }
            try saving(profiles, entries) { try SpeakerVoiceprintStore.saveThrowing(entries, root: root) }
        }
        return kept
    }
}
