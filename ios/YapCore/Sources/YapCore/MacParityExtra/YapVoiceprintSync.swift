import Foundation

// Named voiceprints, both ways. The record and its merge are the same on the Mac
// (`PhoneSyncParityVoiceprints.swift`), rule for rule: two devices that hold the same two
// records make the same third one, whichever of them does it and in whichever order.

/// One person's voice as it goes between a Mac and an iPhone. No audio, and nothing about where
/// they were heard.
public struct YapVoiceprintSyncRecord: Codable, Equatable, Identifiable, Sendable {
    public static let dimensions = 256
    public static let maxNameLength = 80
    public static let maxSampleCount = 10_000
    public static let maxSyncVersion = 1_000_000_000
    /// A clock may run a day ahead. Further than that a record would win for ever.
    public static let maxClockSkew: Double = 24 * 60 * 60

    public var id: String
    public var displayName: String
    /// 256 numbers of length one. Empty in a tombstone: a deleted voice is not kept.
    public var embedding: [Float]
    public var sampleCount: Int
    /// Seconds since 1970.
    public var updatedAt: Double
    public var syncVersion: Int
    /// The voiceprint was deleted. It stays deleted: enrolling the person again makes a new `id`.
    public var isDeleted: Bool
    /// The voice of the user of both devices: "You" on the iPhone, their own Voice ID on the Mac.
    /// Left out for everybody else, and by a Yap from before 0.1.91.
    public var isSelfProfile: Bool?

    public init(
        id: String = UUID().uuidString, displayName: String, embedding: [Float], sampleCount: Int = 1,
        updatedAt: Double = Date().timeIntervalSince1970, syncVersion: Int = 1, isDeleted: Bool = false,
        isSelfProfile: Bool? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.embedding = embedding
        self.sampleCount = sampleCount
        self.updatedAt = updatedAt
        self.syncVersion = syncVersion
        self.isDeleted = isDeleted
        self.isSelfProfile = isSelfProfile
    }

    /// The record as it may be stored, or nil when it may not be: an identifier that is not one,
    /// anything but 256 finite numbers, a vector with no direction, or counts that make no sense.
    public func validated(now: Double = Date().timeIntervalSince1970) -> YapVoiceprintSyncRecord? {
        guard let id = YapParityText.id(id), updatedAt.isFinite, updatedAt >= 0,
              updatedAt <= now + Self.maxClockSkew, (0...Self.maxSyncVersion).contains(syncVersion)
        else { return nil }
        if isDeleted { return tombstone }
        guard let name = YapParityText.line(displayName, limit: Self.maxNameLength),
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

    /// This voiceprint, deleted here and now.
    public func deleted(at now: Double = Date().timeIntervalSince1970) -> YapVoiceprintSyncRecord {
        var record = tombstone
        record.updatedAt = max(now, updatedAt)
        record.syncVersion = min(Self.maxSyncVersion, syncVersion + 1)
        return record
    }

    /// `vector` at length one, or nil unless it is 256 finite numbers that point somewhere. One
    /// already that long is left to the bit, so checking a record twice does not change it.
    public static func unit(_ vector: [Float]) -> [Float]? {
        guard vector.count == dimensions, vector.allSatisfy(\.isFinite) else { return nil }
        let length = vector.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
        guard length.isFinite, length > 1e-6 else { return nil }
        guard abs(length - 1) > 1e-4 else { return vector }
        return vector.map { Float(Double($0) / length) }
    }
}

public enum YapVoiceprintMerge {
    /// Two records of one person this unlike are not averaged: one of them is somebody else.
    public static let sameVoiceCosine = 0.5

    /// What two records with one `id` come to. The same whichever way round they are given.
    ///
    /// A deletion beats everything. Otherwise the higher `syncVersion` wins whole. Two different
    /// records of one version were changed apart, and are combined into the next version: the
    /// voices averaged by how many samples each was made from, under the newer name.
    public static func merge(_ a: YapVoiceprintSyncRecord, _ b: YapVoiceprintSyncRecord) -> YapVoiceprintSyncRecord {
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
    public static func merge(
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
    public static func capped(_ records: [YapVoiceprintSyncRecord], to limit: Int) -> [YapVoiceprintSyncRecord] {
        guard records.count > limit else { return records.sorted { $0.id < $1.id } }
        let ranked = records.sorted { a, b in
            if a.isDeleted != b.isDeleted { return b.isDeleted }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.id < b.id
        }
        return ranked.prefix(max(0, limit)).sorted { $0.id < $1.id }
    }
}

// MARK: - Keeping and syncing them

struct YapVoiceprintsRequest: Encodable {
    var requestId: String
    var records: [YapVoiceprintSyncRecord]
    /// Asks the Mac whether it knows `isSelfProfile`. One that does not would take "You" for somebody
    /// of that name, so it is not sent that record.
    var selfProfiles: Bool?
}

struct YapVoiceprintsResponse: Decodable {
    var records: YapParityLossyList<YapVoiceprintSyncRecord>
    var selfProfiles: Bool?
}

/// Records in a file of their own. People & Voices does not read it: what the app syncs is
/// `YapVoiceprintStore`, through `YapPeopleVoiceSync`.
public actor YapVoiceprintLibrary {
    /// The most that is ever kept or sent, tombstones included.
    public static let maxRecords = 500
    static let path = "voiceprints/voiceprints.json"

    private let store: YapParityPrivateStore

    public init(store: YapParityPrivateStore) {
        self.store = store
    }

    /// Everyone, tombstones included. Throws when the file is there and cannot be read: it must
    /// never pass for an empty one.
    public func records() throws -> [YapVoiceprintSyncRecord] {
        guard let data = try store.read(Self.path) else { return [] }
        return try JSONDecoder().decode([YapVoiceprintSyncRecord].self, from: data)
    }

    /// The people who can be recognized.
    public func voices() throws -> [YapVoiceprintSyncRecord] {
        try records().filter { !$0.isDeleted }
    }

    /// Adds a voiceprint, or changes one there already. False when it is not a voiceprint, or was
    /// deleted: a deleted `id` does not come back.
    @discardableResult
    public func save(_ record: YapVoiceprintSyncRecord) throws -> Bool {
        guard !record.isDeleted, let valid = record.validated() else { return false }
        var all = try records()
        if let index = all.firstIndex(where: { $0.id == valid.id }) {
            guard !all[index].isDeleted else { return false }
            var changed = valid
            changed.syncVersion = min(YapVoiceprintSyncRecord.maxSyncVersion, all[index].syncVersion + 1)
            all[index] = changed
        } else {
            // A deletion makes room for a person. Another person does not.
            guard all.filter({ !$0.isDeleted }).count < Self.maxRecords else { return false }
            all = YapVoiceprintMerge.capped(all, to: Self.maxRecords - 1) + [valid]
        }
        try write(all)
        return true
    }

    public func delete(id: String) throws {
        var all = try records()
        guard let index = all.firstIndex(where: { $0.id == id }), !all[index].isDeleted else { return }
        all[index] = all[index].deleted()
        try write(all)
    }

    /// Sends everything to `mac`, and keeps what both sides know after it.
    @discardableResult
    public func sync(with mac: YapPairedMac, over client: YapMacParityClient) async throws -> [YapVoiceprintSyncRecord] {
        try client.requireUnlocked()
        let sent = YapVoiceprintMerge.capped(try records().compactMap { $0.validated() }, to: Self.maxRecords)
        let answer: YapVoiceprintsResponse = try await client.post(
            .voiceprints, YapVoiceprintsRequest(requestId: UUID().uuidString, records: sent), to: mac)
        let theirs = answer.records.elements.prefix(Self.maxRecords).compactMap { $0.validated() }
        // Read again: a name may have been typed here while the Mac was answering.
        // Capped after merging, so a deletion there is no room to remember is still carried out.
        return try write(YapVoiceprintMerge.merge(try records(), theirs))
    }

    /// Everything written goes through here, so the file never holds more than `maxRecords`.
    @discardableResult
    private func write(_ records: [YapVoiceprintSyncRecord]) throws -> [YapVoiceprintSyncRecord] {
        let kept = YapVoiceprintMerge.capped(records, to: Self.maxRecords)
        try store.write(try JSONEncoder().encode(kept), to: Self.path)
        return kept
    }
}
