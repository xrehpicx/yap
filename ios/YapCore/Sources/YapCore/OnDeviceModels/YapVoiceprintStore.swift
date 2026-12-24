import Foundation

// Remembering a voice from one day to the next.
//
// `YapMobileSpeakerClusterer` tells the voices of one meeting apart and forgets them when
// it is saved. This store is the other half, and only for people who asked for it: once
// the user says "That's Maya", the average of Maya's voiceprints is kept, and the next
// meeting can call them Maya.
//
// The numbers are the 256 the WeSpeaker model gives. Nothing said can be read back from
// them, but they do identify a person, so:
//
//   - nothing is stored, learned or matched until the user opts in, here or by having voices on
//     their own paired Mac, and opting out deletes every voice on this iPhone and none on the Mac;
//   - a voice that could be two people is nobody's: it stays unlabeled;
//   - somebody who was deleted is not brought back by the next sync with the Mac, and only
//     somebody the user deleted one by one is deleted there too;
//   - with Privacy Lock on every name reads "Speaker".
//
// The app is the only writer. The keyboard and the widgets have no use for this file.

// MARK: - Embeddings

/// The arithmetic on WeSpeaker embeddings. The same as `SpeakerVoiceprintStore` on the Mac.
public enum YapVoiceprintMath {
    public static let dimension = 256
    /// What the Mac calls the embedding space these numbers are in. Vectors of two spaces
    /// are never compared.
    public static let modelVersion = "wespeaker-v1"

    public enum Problem: Error, Equatable, Sendable {
        case wrongDimension
        /// NaN or infinity somewhere in it.
        case notFinite
        /// All zeros, or as good as: it points nowhere.
        case zero
    }

    /// `raw` at unit length, or why it cannot be used.
    public static func validated(_ raw: [Float]) -> Result<[Float], Problem> {
        guard raw.count == dimension else { return .failure(.wrongDimension) }
        guard raw.allSatisfy(\.isFinite) else { return .failure(.notFinite) }
        // In Double: the squares of large but finite Floats overflow a Float.
        let length = raw.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
        guard length > 1e-6 else { return .failure(.zero) }
        // Already there, give or take what a Float rounds off: a voiceprint that is saved
        // and read again stays the same to the last bit.
        if abs(length - 1) <= 1e-7 { return .success(raw) }
        return .success(raw.map { Float(Double($0) / length) })
    }

    /// The cosine of the angle between two embeddings of any length, -1 to 1. `nil` when
    /// either cannot be used.
    public static func cosine(_ a: [Float], _ b: [Float]) -> Float? {
        guard case .success(let first) = validated(a), case .success(let second) = validated(b) else { return nil }
        return Float(similarity(first, second))
    }

    /// The same for two that are known to be usable. In Double and by their true lengths, so
    /// that rounding never lifts a voice over a limit it is under.
    static func similarity(_ a: [Float], _ b: [Float]) -> Double {
        var dot = 0.0, aa = 0.0, bb = 0.0
        for index in 0..<min(a.count, b.count) {
            let x = Double(a[index]), y = Double(b[index])
            dot += x * y
            aa += x * x
            bb += y * y
        }
        let lengths = (aa * bb).squareRoot()
        return lengths > 0 ? min(1, max(-1, dot / lengths)) : -1
    }

    /// The weighted average of unit vectors, at unit length: one sum, in the order given, and
    /// brought to length once. `nil` when they cancel out.
    static func average(_ parts: [(unit: [Float], weight: Double)]) -> [Float]? {
        guard let first = parts.first, parts.allSatisfy({ $0.unit.count == dimension }) else { return nil }
        if parts.count == 1 { return first.unit }
        var sum = [Double](repeating: 0, count: dimension)
        for part in parts {
            for index in 0..<dimension { sum[index] += Double(part.unit[index]) * part.weight }
        }
        let length = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length > 1e-6 else { return nil }
        return sum.map { Float($0 / length) }
    }
}

// MARK: - Profile

/// One person whose voice the user asked Yap to remember.
///
/// Its JSON is what the Mac's `voiceprints.json` has for a person (`name`, `centroid`,
/// `sampleCount`, an ISO 8601 `updatedAt`), so either side decodes the other's.
public struct YapVoiceprintProfile: Codable, Equatable, Identifiable, Sendable, YapPrivateContent {
    public static let topicLimit = 12
    public static let topicLengthLimit = 40

    /// A `UUID`, or "id-" and a number made from an id that is not one. The Mac's oldest
    /// profiles have the person's name for an id, and an id is shown to nobody but is kept
    /// after they are deleted: it must not say who they are.
    public let id: String
    /// What to call them. Their `givenName`, or with a number after it while somebody else has
    /// the same: "Alex 2".
    public internal(set) var displayName: String
    /// The name they were given last, on whichever device. Two people can end up with the same
    /// one when they are renamed on two devices. Merges go by this and never by the number.
    var givenName: String
    /// 256 numbers, at unit length. Empty only in a copy redacted for Privacy Lock.
    public internal(set) var centroid: [Float]
    /// How many confirmed voiceprints the centroid is the average of.
    public internal(set) var sampleCount: Int
    /// What they were heard talking about, the latest first.
    public internal(set) var heardTopics: [String]
    /// In whole seconds, as the Mac writes it.
    public internal(set) var updatedAt: Date
    /// Goes up by one with every change made here; a merge takes the higher of the two. 0 for
    /// a profile from a Mac, which does not count.
    public internal(set) var syncVersion: Int
    /// What each profile of this person brought, by its id: this one's own samples, and those
    /// of the profiles made elsewhere that were added to it. What a Mac sent is under a key of
    /// its own (`contributorKey`). `centroid`, `sampleCount` and `heardTopics` are worked out
    /// from these and nothing else, and of two states of one contribution the later is kept.
    /// So it does not matter in which order they came. Empty only in a redacted copy.
    var contributions: [String: Contribution]
    /// Profiles learned on this iPhone that the user said are this same person. What was learned of
    /// them is part of this one's own contribution since, and their ids still lead here.
    var absorbed: Set<String> = []
    /// The contact this person is (`YapperContact.id`), when the user said so. Known on this iPhone
    /// only: it goes to no Mac, comes from none, and moves neither the date nor the version.
    public internal(set) var linkedYapperID: String?
    /// When the name was given. Not always `updatedAt`: a merge can bring newer samples and
    /// an older name.
    var named: Stamp

    struct Stamp: Codable, Equatable, Sendable {
        var updatedAt: Date
        var syncVersion: Int
    }

    struct Contribution: Codable, Equatable, Sendable {
        var sampleCount: Int
        var centroid: [Float]
        var updatedAt: Date
        var syncVersion: Int
        var heardTopics: [String]

        /// Of two states of the same contribution one is always the older, whichever is
        /// asked about first. The date comes before the version: a Mac does not count those.
        func isOlder(than other: Contribution) -> Bool {
            let mine = (updatedAt, syncVersion, sampleCount), theirs = (other.updatedAt, other.syncVersion, other.sampleCount)
            if mine != theirs { return mine < theirs }
            if centroid != other.centroid { return centroid.lexicographicallyPrecedes(other.centroid) }
            return heardTopics.lexicographicallyPrecedes(other.heardTopics)
        }
    }

    static let sampleCountLimit = 1_000_000

    private static let macPrefix = "legacy:"

    /// Who a contribution is from. A Mac sends one voice under the profile's id, without a
    /// version and without saying whose samples are in it. That is kept next to what the
    /// iPhones contributed under the same id, never in its place.
    static func contributorKey(_ id: String, syncVersion: Int) -> String {
        syncVersion == 0 ? macPrefix + id : id
    }

    /// The id in a contributor's key.
    static func origin(of key: String) -> String {
        key.hasPrefix(macPrefix) ? String(key.dropFirst(macPrefix.count)) : key
    }

    /// The ids of the profiles that are in this one.
    var origins: Set<String> { Set(contributions.keys.map(Self.origin)).union(absorbed).union([id]) }

    /// What this profile started with, which a stranger's voice is held against. When that was
    /// taken out of it since, the first of what is left: the same one on every device.
    var ownContribution: Contribution? {
        contributions[id] ?? contributions[Self.contributorKey(id, syncVersion: 0)]
            ?? contributions.min { $0.key < $1.key }?.value
    }

    /// The contributions of a profile that nothing was added to.
    private var undivided: [String: Contribution] {
        [Self.contributorKey(id, syncVersion: syncVersion): Contribution(
            sampleCount: sampleCount, centroid: centroid, updatedAt: updatedAt, syncVersion: syncVersion, heardTopics: heardTopics
        )]
    }

    /// Takes in contributions, and of one that is known the later state.
    mutating func take(_ others: [String: Contribution]) {
        contributions.merge(others) { $0.isOlder(than: $1) ? $1 : $0 }
    }

    /// Makes another profile part of this one. What was learned on this iPhone of the two is one
    /// contribution from now on, so that taking a voice out of it takes all of it out. What came
    /// from elsewhere stays under the id it came with.
    mutating func absorb(_ other: YapVoiceprintProfile) {
        var theirs = other.contributions
        if let part = theirs.removeValue(forKey: other.id) {
            var own = contributions[id] ?? part
            if let mine = contributions[id] {
                own.centroid = YapVoiceprintMath.average([mine, part].map {
                    (unit: $0.centroid, weight: Double(min($0.sampleCount, YapVoiceprintStore.maxCentroidWeight)))
                }) ?? mine.centroid
                own.sampleCount = min(Self.sampleCountLimit, mine.sampleCount + part.sampleCount)
                own.heardTopics = Self.topics(mine.heardTopics + part.heardTopics)
            }
            own.updatedAt = updatedAt
            own.syncVersion = syncVersion
            contributions[id] = own
        }
        take(theirs)
        absorbed.formUnion(other.absorbed.union([other.id]))
        linkedYapperID = linkedYapperID ?? other.linkedYapperID
        settle()
    }

    /// An earlier Yap left what was learned here of somebody under their own id when they were made
    /// part of this one, where taking a voice out of this one did not reach it. That Yap took in no
    /// iPhone's profiles, so whatever is under another id and not from a Mac was learned here. It
    /// becomes one contribution, as in `absorb`.
    mutating func gatherMerged() {
        let merged = contributions.filter { $0.key != id && !$0.key.hasPrefix(Self.macPrefix) }
        guard !merged.isEmpty else { return }
        let parts = contributions.filter { !$0.key.hasPrefix(Self.macPrefix) }.sorted { $0.key < $1.key }.map(\.value)
        let own = Contribution(
            sampleCount: min(Self.sampleCountLimit, parts.reduce(0) { $0 + $1.sampleCount }),
            centroid: YapVoiceprintMath.average(parts.map {
                (unit: $0.centroid, weight: Double(min($0.sampleCount, YapVoiceprintStore.maxCentroidWeight)))
            }) ?? (contributions[id] ?? parts[0]).centroid,
            // Never 0: that is a Mac's.
            updatedAt: updatedAt, syncVersion: max(1, syncVersion),
            heardTopics: Self.topics(parts.sorted { $1.isOlder(than: $0) }.flatMap(\.heardTopics))
        )
        contributions = contributions.filter { $0.key.hasPrefix(Self.macPrefix) }
        contributions[id] = own
        absorbed.formUnion(merged.keys)
        settle()
    }

    /// Works out everything that comes from the contributions again. In the order of their
    /// keys, so that the same ones give the same bits on every device.
    mutating func settle() {
        let parts = contributions.sorted { $0.key < $1.key }.map(\.value)
        guard let first = parts.first else { return }
        // No two samples of one person are opposites. If they are, one of them is taken, and
        // always the same one.
        centroid = YapVoiceprintMath.average(parts.map {
            (unit: $0.centroid, weight: Double(min($0.sampleCount, YapVoiceprintStore.maxCentroidWeight)))
        }) ?? first.centroid
        sampleCount = min(Self.sampleCountLimit, parts.reduce(0) { $0 + $1.sampleCount })
        heardTopics = Self.topics(parts.sorted { $1.isOlder(than: $0) }.flatMap(\.heardTopics))
    }

    /// Adds one sample to what was contributed here, which takes the profile's date and
    /// version. `false`, and nothing changed, when it is the opposite of what is known.
    mutating func learn(_ unit: [Float], heardTopics: [String]) -> Bool {
        // The first one learned here of somebody a Mac sent.
        var own = contributions[id] ?? Contribution(
            sampleCount: 0, centroid: unit, updatedAt: updatedAt, syncVersion: syncVersion, heardTopics: []
        )
        if own.sampleCount > 0 {
            guard let average = YapVoiceprintMath.average([
                (unit: own.centroid, weight: Double(min(own.sampleCount, YapVoiceprintStore.maxCentroidWeight - 1))),
                (unit: unit, weight: 1),
            ]) else { return false }
            own.centroid = average
        }
        own.sampleCount = min(Self.sampleCountLimit, own.sampleCount + 1)
        own.updatedAt = updatedAt
        own.syncVersion = syncVersion
        own.heardTopics = Self.topics(heardTopics + own.heardTopics)
        contributions[id] = own
        settle()
        return true
    }

    /// `nil` when the name is empty or one Yap makes up ("Speaker 2"), or the centroid is not
    /// a usable embedding.
    public init?(
        id: String = UUID().uuidString,
        displayName: String,
        centroid: [Float],
        sampleCount: Int = 1,
        heardTopics: [String] = [],
        updatedAt: Date = Date(),
        syncVersion: Int = 1
    ) {
        guard !id.isEmpty, let name = Self.usableName(displayName),
              case .success(let unit) = YapVoiceprintMath.validated(centroid) else { return nil }
        self.id = Self.opaqueID(id)
        self.displayName = name
        self.givenName = name
        self.centroid = unit
        self.sampleCount = min(Self.sampleCountLimit, max(1, sampleCount))
        self.heardTopics = Self.topics(heardTopics)
        self.updatedAt = Self.wholeSeconds(updatedAt)
        self.syncVersion = max(0, syncVersion)
        self.contributions = [:]
        self.named = Stamp(updatedAt: self.updatedAt, syncVersion: self.syncVersion)
        self.contributions = undivided
    }

    /// The same for the same id, on every device.
    static func opaqueID(_ raw: String) -> String {
        if UUID(uuidString: raw) != nil { return raw }
        if raw.hasPrefix("id-"), raw.utf8.count == 19, raw.dropFirst(3).allSatisfy(\.isHexDigit) { return raw }
        let hash = raw.lowercased().utf8.reduce(UInt64(0xcbf2_9ce4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        let hex = String(hash, radix: 16)
        return "id-" + String(repeating: "0", count: 16 - hex.count) + hex
    }

    static func usableName(_ raw: String) -> String? {
        guard let name = YapSpeakerLabel.cleaned(raw), !YapSpeakerLabel.isGenerated(name) else { return nil }
        return name
    }

    /// The same for names that only differ in upper and lower case.
    static func nameKey(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: nil)
    }

    /// "Alex 2", no longer than a name may be.
    static func numbered(_ name: String, _ number: Int) -> String {
        let ending = " \(number)"
        return name.prefix(YapSpeakerLabel.nameLimit - ending.count).trimmingCharacters(in: .whitespaces) + ending
    }

    static func wholeSeconds(_ date: Date) -> Date {
        let seconds = date.timeIntervalSince1970
        return Date(timeIntervalSince1970: seconds.isFinite ? seconds.rounded(.down) : 0)
    }

    /// Topics on one line each, without blanks or repeats.
    static func topics(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var kept: [String] = []
        for topic in raw {
            let line = topic.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let short = String(line.prefix(topicLengthLimit)).trimmingCharacters(in: .whitespaces)
            guard !short.isEmpty, seen.insert(short.lowercased()).inserted else { continue }
            kept.append(short)
            if kept.count == topicLimit { break }
        }
        return kept
    }

    /// What may be shown while Privacy Lock is on: that there is somebody, and nothing about
    /// who, what they talk about or what they sound like.
    public var redacted: YapVoiceprintProfile {
        var copy = self
        copy.displayName = YapSpeakerLabel.unknown
        copy.givenName = YapSpeakerLabel.unknown
        copy.centroid = []
        copy.heardTopics = []
        copy.contributions = [:]
        copy.absorbed = []
        copy.linkedYapperID = nil
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName = "name"
        case centroid, sampleCount, heardTopics, updatedAt, syncVersion, modelVersion, contributions, named, givenName, absorbed
        case linkedYapperID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .displayName)
        let version = try c.decodeIfPresent(String.self, forKey: .modelVersion) ?? YapVoiceprintMath.modelVersion
        guard version == YapVoiceprintMath.modelVersion,
              let profile = YapVoiceprintProfile(
                  id: try c.decodeIfPresent(String.self, forKey: .id) ?? name.lowercased(),
                  displayName: name,
                  centroid: try c.decode([Float].self, forKey: .centroid),
                  sampleCount: try c.decodeIfPresent(Int.self, forKey: .sampleCount) ?? 1,
                  heardTopics: try c.decodeIfPresent([String].self, forKey: .heardTopics) ?? [],
                  updatedAt: try c.decodeIfPresent(String.self, forKey: .updatedAt)
                      .flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date(timeIntervalSince1970: 0),
                  syncVersion: try c.decodeIfPresent(Int.self, forKey: .syncVersion) ?? 0
              ) else {
            throw Self.unusable(decoder)
        }
        self = profile
        if let stamp = try c.decodeIfPresent(Stamp.self, forKey: .named) {
            named = Stamp(updatedAt: Self.wholeSeconds(stamp.updatedAt), syncVersion: max(0, stamp.syncVersion))
        }
        if let given = try c.decodeIfPresent(String.self, forKey: .givenName) {
            guard let name = Self.usableName(given) else { throw Self.unusable(decoder) }
            givenName = name
        }
        absorbed = Set(try c.decodeIfPresent([String].self, forKey: .absorbed)?.map(Self.opaqueID) ?? [])
        linkedYapperID = try c.decodeIfPresent(String.self, forKey: .linkedYapperID)
        guard let parts = try c.decodeIfPresent([String: Contribution].self, forKey: .contributions) else { return }
        contributions = [:]
        for (raw, part) in parts {
            guard case .success(let unit) = YapVoiceprintMath.validated(part.centroid) else { throw Self.unusable(decoder) }
            let version = max(0, part.syncVersion)
            take([Self.contributorKey(Self.opaqueID(Self.origin(of: raw)), syncVersion: version): Contribution(
                sampleCount: min(Self.sampleCountLimit, max(1, part.sampleCount)), centroid: unit,
                updatedAt: Self.wholeSeconds(part.updatedAt), syncVersion: version, heardTopics: Self.topics(part.heardTopics)
            )])
        }
        guard ownContribution != nil else { throw Self.unusable(decoder) }
        settle()
    }

    private static func unusable(_ decoder: Decoder) -> DecodingError {
        .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a usable voiceprint"))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(centroid, forKey: .centroid)
        try c.encode(sampleCount, forKey: .sampleCount)
        try c.encode(heardTopics, forKey: .heardTopics)
        try c.encode(ISO8601DateFormatter().string(from: updatedAt), forKey: .updatedAt)
        try c.encode(syncVersion, forKey: .syncVersion)
        try c.encode(YapVoiceprintMath.modelVersion, forKey: .modelVersion)
        // Left out when it would only say the same again.
        if contributions != undivided { try c.encode(contributions, forKey: .contributions) }
        if named != Stamp(updatedAt: updatedAt, syncVersion: syncVersion) { try c.encode(named, forKey: .named) }
        if givenName != displayName { try c.encode(givenName, forKey: .givenName) }
        if !absorbed.isEmpty { try c.encode(absorbed.sorted(), forKey: .absorbed) }
        try c.encodeIfPresent(linkedYapperID, forKey: .linkedYapperID)
    }

    /// The usable profiles in a JSON list, such as a Mac's `voiceprints.json`. One without a
    /// voice, or of another embedding model, is left out and does not cost the others.
    public static func list(fromJSON data: Data) throws -> [YapVoiceprintProfile] {
        try JSONDecoder().decode([Lossy].self, from: data).compactMap(\.profile)
    }

    struct Lossy: Decodable {
        var profile: YapVoiceprintProfile?
        init(from decoder: Decoder) throws { profile = try? YapVoiceprintProfile(from: decoder) }
    }
}

// MARK: - Matching

/// How sure Yap has to be before it puts a name on a voice.
public struct YapVoiceprintMatchPolicy: Equatable, Sendable {
    /// The least alike a voice and a person may be.
    public let threshold: Float
    /// How much more alike than the next person.
    public let margin: Float

    /// A threshold under 0.5 is raised to it: there, different voices begin to pass.
    public init(threshold: Float = 0.72, margin: Float = 0.06) {
        self.threshold = threshold.isFinite ? min(1, max(0.5, threshold)) : 0.72
        self.margin = margin.isFinite ? min(1, max(0, margin)) : 0.06
    }

    public static let strict = YapVoiceprintMatchPolicy()
}

public struct YapVoiceprintMatch: Equatable, Sendable, YapPrivateContent {
    public var profileID: String
    /// What to call the speaker: "Speaker" while Privacy Lock is on.
    public var label: String
    public var similarity: Float
}

public enum YapVoiceprintDecision: Equatable, Sendable {
    public enum Reason: String, Equatable, Sendable {
        case notOptedIn
        case invalidEmbedding
        case nobodyKnown
        case belowThreshold
        /// Two people are about as likely. Better nobody's than the wrong person's.
        case ambiguous
        /// The voices cannot be read now. See `YapVoiceprintStore.storageProblem`.
        case storageUnavailable
    }

    case matched(YapVoiceprintMatch)
    case unlabeled(Reason)

    public var match: YapVoiceprintMatch? {
        if case .matched(let match) = self { return match }
        return nil
    }
}

// MARK: - Store

public enum YapVoiceprintError: Error, Equatable, Sendable {
    case notOptedIn
    case invalidName
    case invalidEmbedding(YapVoiceprintMath.Problem)
    case unknownSpeaker
    /// Somebody else has that name.
    case nameTaken
    case tooManySpeakers
    /// The file is there and cannot be read or written now, as before the first unlock.
    /// Nothing was changed.
    case storageUnavailable
    /// The file is there and is not one this store wrote whole: it is damaged, or a link to
    /// somewhere else. It is left as it is, and nothing is learned or changed, until
    /// `reset()`. When the file or any folder on the way to it is a link, `reset()` throws
    /// this too and leaves the link: this store did not make it.
    case storageCorrupt
}

/// What became of "That's Maya".
public enum YapVoiceprintConfirmation: Equatable, Sendable {
    case created(YapVoiceprintProfile)
    case updated(YapVoiceprintProfile)
    /// The person is known and this did not sound like them, so their voice was left as it
    /// was: one wrong clip would spoil every match after it. The turn can still be theirs.
    case keptOut(YapVoiceprintProfile)

    public var profile: YapVoiceprintProfile {
        switch self {
        case .created(let profile), .updated(let profile), .keptOut(let profile): return profile
        }
    }
}

/// How many of the other side's profiles went where. No names, so it can be logged.
public struct YapVoiceprintMergeResult: Equatable, Sendable {
    public var added = 0
    public var updated = 0
    public var unchanged = 0
    /// Deleted on this iPhone, and left deleted.
    public var skippedDeleted = 0
    /// The same name on a clearly different voice. This iPhone's is kept.
    public var conflicts = 0
    /// No room left (`YapVoiceprintStore.profileLimit`).
    public var overLimit = 0

    public init() {}
    public var changedAnything: Bool { added + updated > 0 }

    mutating func add(_ other: YapVoiceprintMergeResult) {
        added += other.added
        updated += other.updated
        unchanged += other.unchanged
        skippedDeleted += other.skippedDeleted
        conflicts += other.conflicts
        overLimit += other.overLimit
    }
}

public final class YapVoiceprintStore: @unchecked Sendable {
    public static let fileName = "voiceprints.json"
    public static let profileLimit = 200
    /// A sample counts for no less than one part in this many of what its device knows, so a
    /// voice that changes over the years is followed. The Mac keeps as many samples of a person.
    public static let maxCentroidWeight = 24
    /// Under this, a sample is not the voice of somebody with two or more samples. The Mac's
    /// `outlierEnrollCosine`.
    public static let outlierSimilarity = 0.55
    static let deletedLimit = 1_000

    /// Every key has to be there and every profile whole: a file that is only partly what was
    /// written must not be taken for all there was, and then written over.
    fileprivate struct State: Codable, Equatable {
        var optedIn = false
        var profiles: [YapVoiceprintProfile] = []
        /// Ids of people who were deleted, oldest first. Ids only: not who they were.
        var deleted: [String] = []
        /// `nil` in a file from before what was merged here became one contribution.
        var format: Int? = 2
        /// `true`: the user turned Remember Voices off, and a Mac does not turn it on again. `nil`
        /// while they have never said either way.
        var optedOut: Bool?
        /// Ids of people the user deleted one by one, oldest first. Only these are deleted on a Mac.
        var forgotten: [String]?
        /// What was last agreed with each paired Mac, by the id a person has there.
        var macs: [String: [String: MacMark]]?

        /// Brings what an earlier Yap wrote to what is written now.
        mutating func settleFormat() {
            guard format == nil else { return }
            for index in profiles.indices { profiles[index].gatherMerged() }
            format = 2
        }
    }

    public let fileURL: URL
    private let policy: YapVoiceprintMatchPolicy
    private let lock = NSLock()
    /// `nil` until the file has been read.
    private var loaded: State?

    /// - Parameter directory: a folder of its own in Yap's container. It is kept out of
    ///   backups, so the voices leave this iPhone only sealed, for the user's own paired Mac.
    public init(directory: URL, policy: YapVoiceprintMatchPolicy = .strict) {
        self.fileURL = directory.appendingPathComponent(Self.fileName, isDirectory: false)
        self.policy = policy
    }

    // MARK: A file that cannot be used

    /// Why the voices cannot be read, or `nil` when they can. While there is a problem
    /// nobody is matched or listed, and every change throws it.
    public var storageProblem: YapVoiceprintError? {
        lock.withLock {
            do {
                _ = try state()
                return nil
            } catch {
                return error as? YapVoiceprintError ?? .storageUnavailable
            }
        }
    }

    /// Deletes the file, damaged or not but never a link, and starts over: nobody is known and
    /// the user is not opted in. Only for when the user says so. Who had been deleted is
    /// forgotten as well, so a later sync can bring them back.
    public func reset() throws {
        try lock.withLock {
            try Self.reportingProblems {
                if let folder = try YapPrivateFolder.open(directory) {
                    // Only a plain file is one this store made.
                    let isThere = try folder.file(Self.fileName) != nil
                    try folder.removeDrafts(of: Self.fileName)
                    if isThere { try folder.remove(Self.fileName) }
                }
            }
            loaded = State()
        }
    }

    /// Gives a file from an earlier Yap the protection it has now, without reading it.
    func protectFile() throws {
        try lock.withLock { try YapPrivateFolder.open(directory)?.protect(Self.fileName, .unlessOpen) }
    }

    // MARK: Opting in

    public var isOptedIn: Bool {
        lock.withLock { (try? state())?.optedIn ?? false }
    }

    /// The user turned Remember Voices off themselves. Also `true` when that cannot be read: a sync
    /// may then not turn it on.
    public var hasOptedOut: Bool {
        lock.withLock { (try? state()).map { $0.optedOut == true } ?? true }
    }

    /// The user does not want voices remembered, and the file says so. `false` also when it cannot
    /// be read: nothing is to be deleted on a guess.
    var isKnownOptedOut: Bool {
        lock.withLock { (try? state()).map { !$0.optedIn } ?? false }
    }

    public func optIn() throws {
        try change { Self.turnOn(&$0) }
    }

    private static func turnOn(_ state: inout State) {
        state.optedIn = true
        state.optedOut = nil
    }

    /// Stops matching and learning, and deletes every voice unless told to keep them.
    ///
    /// Nobody is noted as deleted: this is about this iPhone. A Mac keeps its voices, and they come
    /// back from it when the user opts in again.
    public func optOut(keepingProfiles: Bool = false) throws {
        try change { Self.turnOff(&$0, keepingProfiles: keepingProfiles, byUser: true) }
    }

    /// Takes back an opting in that came to nothing. Whether the user had said no before stands.
    func takeBackOptIn(hadOptedOut: Bool) throws {
        try change { Self.turnOff(&$0, keepingProfiles: false, byUser: hadOptedOut) }
    }

    private static func turnOff(_ state: inout State, keepingProfiles: Bool, byUser: Bool) {
        state.optedIn = false
        state.optedOut = byUser
        state.macs = nil
        if !keepingProfiles { state.profiles = [] }
    }

    // MARK: Reading

    /// Everybody remembered, by name. With Privacy Lock on, copies with nothing about them.
    public func profiles(privacyLockEnabled: Bool) -> [YapVoiceprintProfile] {
        let known = lock.withLock { (try? state())?.profiles ?? [] }
        guard !privacyLockEnabled else { return known.map(\.redacted) }
        return known.sorted {
            let order = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    /// What to call somebody. `nil` when they are not known, or no longer.
    public func displayName(for id: String, privacyLockEnabled: Bool) -> String? {
        let name = lock.withLock { (try? state())?.profiles.first { $0.id == id }?.displayName }
        return name.map { privacyLockEnabled ? YapSpeakerLabel.unknown : $0 }
    }

    /// Whose voice this is, when it is clear.
    public func match(_ embedding: [Float], privacyLockEnabled: Bool) -> YapVoiceprintDecision {
        guard let state = lock.withLock({ try? self.state() }) else { return .unlabeled(.storageUnavailable) }
        guard state.optedIn else { return .unlabeled(.notOptedIn) }
        guard case .success(let unit) = YapVoiceprintMath.validated(embedding) else { return .unlabeled(.invalidEmbedding) }

        var best: (profile: YapVoiceprintProfile, similarity: Double)?
        var second = -1.0
        for profile in state.profiles {
            let similarity = YapVoiceprintMath.similarity(unit, profile.centroid)
            if let current = best, similarity <= current.similarity {
                second = max(second, similarity)
            } else {
                second = best?.similarity ?? second
                best = (profile, similarity)
            }
        }
        guard let best else { return .unlabeled(.nobodyKnown) }
        guard best.similarity >= Double(policy.threshold) else { return .unlabeled(.belowThreshold) }
        guard state.profiles.count == 1 || best.similarity - second >= Double(policy.margin) else {
            return .unlabeled(.ambiguous)
        }
        return .matched(YapVoiceprintMatch(
            profileID: best.profile.id,
            label: privacyLockEnabled ? YapSpeakerLabel.unknown : best.profile.displayName,
            similarity: Float(best.similarity)
        ))
    }

    // MARK: Learning

    /// The user said whose voice this is. Someone new is remembered; for someone known the
    /// voiceprint joins the average of theirs.
    ///
    /// - Parameter optingIn: the user asked for this very voice to be remembered. Remembering is
    ///   then turned on together with keeping it, in one write, and not at all when it is not kept.
    @discardableResult
    public func confirm(
        name: String, embedding: [Float], heardTopics: [String] = [], optingIn: Bool = false, now: Date = Date()
    ) throws -> YapVoiceprintConfirmation {
        guard let name = YapVoiceprintProfile.usableName(name) else { throw YapVoiceprintError.invalidName }
        let unit: [Float]
        switch YapVoiceprintMath.validated(embedding) {
        case .success(let vector): unit = vector
        case .failure(let problem): throw YapVoiceprintError.invalidEmbedding(problem)
        }
        return try change { state in
            guard state.optedIn || optingIn else { throw YapVoiceprintError.notOptedIn }
            guard let index = Self.index(named: name, in: state) else {
                guard state.profiles.count < Self.profileLimit else { throw YapVoiceprintError.tooManySpeakers }
                guard let profile = YapVoiceprintProfile(
                    displayName: name, centroid: unit, heardTopics: heardTopics, updatedAt: now
                ) else { throw YapVoiceprintError.invalidName }
                state.profiles.append(profile)
                Self.turnOn(&state)
                return .created(profile)
            }
            let known = state.profiles[index]
            let isOutlier = known.sampleCount >= 2
                && YapVoiceprintMath.similarity(unit, known.centroid) < Self.outlierSimilarity
            var profile = known
            Self.stamp(&profile, now: now)
            guard !isOutlier, profile.learn(unit, heardTopics: heardTopics) else { return .keptOut(known) }
            state.profiles[index] = profile
            Self.turnOn(&state)
            return .updated(profile)
        }
    }

    public func rename(id: String, to newName: String, now: Date = Date()) throws {
        guard let name = YapVoiceprintProfile.usableName(newName) else { throw YapVoiceprintError.invalidName }
        try change { state in
            guard let index = state.profiles.firstIndex(where: { $0.id == id }) else { throw YapVoiceprintError.unknownSpeaker }
            if let other = Self.index(named: name, in: state), other != index { throw YapVoiceprintError.nameTaken }
            guard state.profiles[index].givenName != name else { return }
            state.profiles[index].givenName = name
            Self.stamp(&state.profiles[index], now: now)
            state.profiles[index].named = .init(
                updatedAt: state.profiles[index].updatedAt, syncVersion: state.profiles[index].syncVersion
            )
        }
    }

    /// Says which contact a person is, or with nil that they are none. One contact is one person.
    /// - Parameter known: every ID the contact has or had (`YapperContact.allIDs`): whoever is linked to
    ///   any of them no longer is.
    public func link(id: String, toYapperID yapperID: String?, known: [String] = []) throws {
        try change { state in
            guard let index = state.profiles.firstIndex(where: { $0.id == id }) else { throw YapVoiceprintError.unknownSpeaker }
            let theirs = Set(known + [yapperID].compactMap { $0 })
            for other in state.profiles.indices where state.profiles[other].linkedYapperID.map(theirs.contains) == true {
                state.profiles[other].linkedYapperID = nil
            }
            state.profiles[index].linkedYapperID = yapperID
        }
    }

    // MARK: Taking back

    /// One person as they are now, for `restore`.
    func profile(id: String) -> YapVoiceprintProfile? {
        lock.withLock { (try? state())?.profiles.first { $0.id == id } }
    }

    /// Puts a person back as they were before their voice was confirmed, or takes them out when
    /// there was nobody. Only while they are still as that left them: `false`, and nothing
    /// changed, when more has been learned since.
    @discardableResult
    func restore(_ before: YapVoiceprintProfile?, insteadOf after: YapVoiceprintProfile, now: Date = Date()) throws -> Bool {
        try change { state in
            let there = state.profiles.first { $0.id == after.id }
            guard Self.putBack(before, insteadOf: after, now: now, in: &state) else { return false }
            if before == nil, let there { Self.keepOut(there, in: &state) }
            return true
        }
    }

    private static func putBack(
        _ before: YapVoiceprintProfile?, insteadOf after: YapVoiceprintProfile, now: Date, in state: inout State
    ) -> Bool {
        // By what is known and not by its date: taking back a later answer has moved that on.
        guard let index = state.profiles.firstIndex(where: { $0.id == after.id }),
              state.profiles[index].centroid == after.centroid, state.profiles[index].sampleCount == after.sampleCount,
              state.profiles[index].givenName == after.givenName else { return false }
        let after = state.profiles[index]
        guard var back = before else {
            state.profiles.remove(at: index)
            return true
        }
        // Later than what it replaces, so that no other device brings that back.
        back.syncVersion = after.syncVersion
        back.updatedAt = after.updatedAt
        stamp(&back, now: now)
        if var own = back.contributions[back.id] {
            own.updatedAt = back.updatedAt
            own.syncVersion = back.syncVersion
            back.contributions[back.id] = own
        }
        state.profiles[index] = back
        return true
    }

    /// Puts each `to` where its `from` is: all of them in one write, or none. One that is not as
    /// `from` says any more is left as it is, so doing this twice is the same as doing it once.
    func exchange(_ steps: [(from: YapVoiceprintProfile?, to: YapVoiceprintProfile?)], now: Date = Date()) throws {
        guard !steps.isEmpty else { return }
        try change { state in
            for step in steps {
                if let from = step.from {
                    let there = state.profiles.first { $0.id == from.id }
                    if Self.putBack(step.to, insteadOf: from, now: now, in: &state), step.to == nil, let there {
                        Self.keepOut(there, in: &state)
                    }
                } else if let to = step.to, !state.profiles.contains(where: { $0.id == to.id }) {
                    _ = try Self.takeIn([to], restoringDeleted: true, in: &state)
                }
            }
        }
    }

    /// The ids what was learned here of a person may be noted under: theirs, and those of the
    /// people who turned out to be them.
    func identities(of id: String) -> Set<String> { (profile(id: id)?.absorbed ?? []).union([id]) }

    /// Makes what this iPhone has learned of a person the average of these voices and no others.
    /// What a Mac or another iPhone contributed stays. With nothing left they are forgotten.
    ///
    /// - Parameter splitting: a voice was taken out because it is somebody else's. Then what a Mac
    ///   knew of the people who were made part of this one stays only if it sounds like what is left:
    ///   it may be that very voice. A Mac that still has it sends it again.
    func relearn(id: String, from vectors: [[Float]], splitting: Bool = false, now: Date = Date()) throws {
        let units = vectors.compactMap { try? YapVoiceprintMath.validated($0).get() }
        try change { state in
            guard let index = state.profiles.firstIndex(where: { $0.id == id }) else { return }
            var profile = state.profiles[index]
            Self.stamp(&profile, now: now)
            if let average = YapVoiceprintMath.average(units.map { (unit: $0, weight: 1) }) {
                profile.contributions[id] = .init(
                    sampleCount: units.count, centroid: average, updatedAt: profile.updatedAt,
                    syncVersion: profile.syncVersion, heardTopics: profile.contributions[id]?.heardTopics ?? []
                )
            } else {
                profile.contributions[id] = nil
            }
            if splitting {
                let own = profile.contributions[id]
                profile.contributions = profile.contributions.filter { key, part in
                    guard profile.absorbed.contains(YapVoiceprintProfile.origin(of: key)) else { return true }
                    return own.map { YapVoiceprintMath.similarity($0.centroid, part.centroid) >= Self.outlierSimilarity } ?? false
                }
            }
            guard !profile.contributions.isEmpty else {
                Self.keepOut(state.profiles.remove(at: index), in: &state)
                return
            }
            profile.settle()
            state.profiles[index] = profile
        }
    }

    /// The user says that two people are one. `dropped` goes into `kept`, whose id and name stay.
    public func merge(_ dropped: String, into kept: String, now: Date = Date()) throws {
        try change { state in
            guard dropped != kept, let from = state.profiles.firstIndex(where: { $0.id == dropped }),
                  let into = state.profiles.firstIndex(where: { $0.id == kept }) else { throw YapVoiceprintError.unknownSpeaker }
            var profile = state.profiles[into]
            Self.stamp(&profile, now: now)
            profile.absorb(state.profiles[from])
            state.profiles[into] = profile
            state.profiles.remove(at: from)
        }
    }

    /// Lets go of what was read. It is read from the file again when it is next asked for.
    public func releaseMemory() {
        lock.withLock { loaded = nil }
    }

    // MARK: Forgetting

    /// Deletes a person: their voice, name and topics. Works whether or not the user is
    /// still opted in. Returns `false` when there was nobody with that id.
    @discardableResult
    public func delete(id: String) throws -> Bool {
        try change { state in
            guard let index = state.profiles.firstIndex(where: { $0.id == id }) else { return false }
            let gone = state.profiles.remove(at: index)
            Self.bury([gone], in: &state)
            // The user said so, about this very person: their Mac is told.
            let ids = gone.origins.sorted()
            state.forgotten = ((state.forgotten ?? []).filter { !ids.contains($0) } + ids).suffix(Self.deletedLimit)
            Self.dropMarks(of: gone.origins, in: &state)
            return true
        }
    }

    public func deleteAll() throws {
        try change { Self.forgetEverybody(in: &$0) }
    }

    // MARK: Syncing with the Mac

    /// Takes in the profiles of a paired Mac or another iPhone. Doing it twice is the same as
    /// doing it once, and the order of the list makes no difference.
    ///
    /// - The same id is the same profile: the later name is kept, and the later state of each
    ///   contribution. What a Mac sent is one contribution, next to those of the iPhones.
    ///   Who is called what is settled for everybody at the end (`nameEverybody`), so people
    ///   can be renamed to each other's names.
    /// - The same name under another id is the same person when the voices agree. Their
    ///   samples are added to this iPhone's, which keeps its id. When they do not agree, only
    ///   somebody whose own device told the two apart by a number is taken in.
    /// - Somebody deleted here stays deleted, unless `restoringDeleted`.
    @discardableResult
    public func merge(remote: [YapVoiceprintProfile], restoringDeleted: Bool = false) throws -> YapVoiceprintMergeResult {
        try change { try Self.takeIn(remote, restoringDeleted: restoringDeleted, in: &$0) }
    }

    private static func takeIn(
        _ remote: [YapVoiceprintProfile], restoringDeleted: Bool, in state: inout State
    ) throws -> YapVoiceprintMergeResult {
        guard state.optedIn else { throw YapVoiceprintError.notOptedIn }
        var result = YapVoiceprintMergeResult()
        var incoming: [String: YapVoiceprintProfile] = [:]
        // A redacted copy has no voice in it.
        for var profile in remote where profile.centroid.count == YapVoiceprintMath.dimension {
            // Only this iPhone says who is which contact here. Taking something back here is no other device.
            if !restoringDeleted { profile.linkedYapperID = nil }
            // Deleted here, or made there from the voice of somebody who was.
            let origins = profile.origins
            if state.deleted.contains(where: origins.contains) {
                guard restoringDeleted else {
                    result.skippedDeleted += 1
                    continue
                }
                state.deleted.removeAll(where: origins.contains)
                state.forgotten?.removeAll(where: origins.contains)
            }
            incoming[profile.id] = incoming[profile.id].map { Self.joined($0, profile) } ?? profile
        }

        // First everybody who is known here by their id. After that nobody's given name
        // changes any more, and the others can be looked up by theirs.
        for index in state.profiles.indices {
            let current = state.profiles[index]
            guard let theirs = incoming.removeValue(forKey: current.id) else { continue }
            let next = Self.joined(current, theirs)
            state.profiles[index] = next
            if next == current { result.unchanged += 1 } else { result.updated += 1 }
        }
        // Somebody added can be who another one of the list was waiting for.
        var waiting = incoming.values.sorted { $0.id < $1.id }
        var known = 0
        repeat {
            known = state.profiles.count
            waiting = waiting.filter { !Self.place($0, in: &state, result: &result) }
        } while !waiting.isEmpty && state.profiles.count > known
        result.conflicts += waiting.count
        return result
    }

    private static func hasOlderName(_ a: YapVoiceprintProfile, than b: YapVoiceprintProfile) -> Bool {
        (a.named.updatedAt, a.named.syncVersion, a.givenName) < (b.named.updatedAt, b.named.syncVersion, b.givenName)
    }

    /// Two states of the same profile. Each part goes by its own date or is worked out from
    /// the contributions, and who else is called the same does not matter here. So any number
    /// of them can come in any order.
    private static func joined(_ current: YapVoiceprintProfile, _ incoming: YapVoiceprintProfile) -> YapVoiceprintProfile {
        var next = current
        next.absorbed.formUnion(incoming.absorbed)
        // What was learned of somebody absorbed is in the own contribution of whoever absorbed them.
        next.take(incoming.contributions)
        let rest = next.contributions.filter { !next.absorbed.contains($0.key) }
        if !rest.isEmpty { next.contributions = rest }
        next.settle()
        if hasOlderName(current, than: incoming) {
            next.givenName = incoming.givenName
            next.named = incoming.named
        }
        next.updatedAt = max(current.updatedAt, incoming.updatedAt)
        next.syncVersion = max(current.syncVersion, incoming.syncVersion)
        return next
    }

    /// Works out what everybody is called, from the given names and ids of all of them and
    /// nothing else. Of people with the same name the one with the lowest id has it, and the
    /// others get the first number that nobody is called.
    private static func nameEverybody(in state: inout State) {
        // Also what makes "the first" profile the same one on every device.
        state.profiles.sort { $0.id < $1.id }
        var taken = Set<String>()
        var others: [Int] = []
        for index in state.profiles.indices {
            let name = state.profiles[index].givenName
            if taken.insert(YapVoiceprintProfile.nameKey(name)).inserted {
                state.profiles[index].displayName = name
            } else {
                others.append(index)
            }
        }
        for index in others {
            var number = 2
            var name = YapVoiceprintProfile.numbered(state.profiles[index].givenName, number)
            while !taken.insert(YapVoiceprintProfile.nameKey(name)).inserted {
                number += 1
                name = YapVoiceprintProfile.numbered(state.profiles[index].givenName, number)
            }
            state.profiles[index].displayName = name
        }
    }

    /// Finds a place for a profile whose id is not known here. `false` when somebody with
    /// another voice has their name.
    private static func place(
        _ incoming: YapVoiceprintProfile, in state: inout State, result: inout YapVoiceprintMergeResult
    ) -> Bool {
        let byID = state.profiles.indices.sorted { state.profiles[$0].id < state.profiles[$1].id }
        let origins = incoming.origins
        if let index = byID.first(where: { !state.profiles[$0].origins.isDisjoint(with: origins) }) {
            return absorb(incoming, into: index, in: &state, result: &result)
        }
        let key = YapVoiceprintProfile.nameKey(incoming.givenName)
        let namesakes = byID.filter { YapVoiceprintProfile.nameKey(state.profiles[$0].givenName) == key }
        for index in namesakes where absorb(incoming, into: index, in: &state, result: &result) { return true }
        guard namesakes.isEmpty || incoming.displayName != incoming.givenName else { return false }
        if state.profiles.count >= profileLimit {
            result.overLimit += 1
        } else {
            state.profiles.append(incoming)
            result.added += 1
        }
        return true
    }

    /// The same person under another id. `false`, and nothing changed, when it is not.
    private static func absorb(
        _ incoming: YapVoiceprintProfile, into index: Int, in state: inout State, result: inout YapVoiceprintMergeResult
    ) -> Bool {
        let current = state.profiles[index]
        var next = current
        var isSomebodyElse = false
        // Somebody the user has made part of this one: they are in it already.
        for (key, theirs) in incoming.contributions where !current.absorbed.contains(key) {
            if let mine = current.contributions[key], !mine.isOlder(than: theirs) { continue }
            // Held against what this profile started with: against the average, who fits
            // would depend on who came first.
            if YapVoiceprintProfile.origin(of: key) != current.id, let own = current.ownContribution,
               YapVoiceprintMath.similarity(own.centroid, theirs.centroid) < outlierSimilarity {
                isSomebodyElse = true
                continue
            }
            next.take([key: theirs])
        }
        guard next.contributions != current.contributions else {
            if !isSomebodyElse { result.unchanged += 1 }
            return !isSomebodyElse
        }
        next.settle()
        next.updatedAt = max(current.updatedAt, incoming.updatedAt)
        next.syncVersion = max(current.syncVersion, incoming.syncVersion)
        state.profiles[index] = next
        result.updated += 1
        return true
    }

    // MARK: A paired Mac's voices

    /// What was last agreed with a Mac about one person. No name and no voice: only numbers made
    /// from them, to tell what has changed since.
    struct MacMark: Codable, Equatable {
        var version = 0
        /// The Mac's record as it was last seen.
        var seen: String?
        /// The record this iPhone last sent, and what it had been made from (`ownDigest`). Written
        /// before it is sent, so that it is known again when the answer never came.
        var sent: String?
        var sentOwn: String?
        /// What was known here (`ownDigest`) when both sides last agreed.
        var own: String?
        /// It is the Mac's user's own voice.
        var isSelf: Bool?
        /// Deleted there.
        var isDeleted: Bool?
    }

    /// What a Mac's answer comes to. Nothing has changed until `commit`.
    struct MacChange {
        fileprivate var before: State
        fileprivate var after: State
        var result = YapVoiceprintMergeResult()
        /// People the Mac says are deleted.
        var removed: [YapVoiceprintProfile] = []
        /// To be deleted on the Mac: the user deleted them here one by one, and it still has them.
        var tombstones: [YapVoiceprintSyncRecord] = []
        /// The user has said nothing about Remember Voices, and their Mac has voices.
        var optsIn: Bool { !before.optedIn && after.optedIn }
        var changesPeople: Bool { before.profiles != after.profiles }
        /// Nothing at all to write.
        var isEmpty: Bool { before == after }
        var old: [YapVoiceprintProfile] { before.profiles }
        var new: [YapVoiceprintProfile] { after.profiles }
    }

    /// Numbers that change with everything given. FNV-1a: it only has to notice a change.
    private static func digest(_ words: [String], _ vector: [Float]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func add(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        for word in words {
            word.utf8.forEach(add)
            add(0xFF)
        }
        for value in vector { withUnsafeBytes(of: value.bitPattern.littleEndian) { $0.forEach(add) } }
        return String(hash, radix: 16)
    }

    private static func digest(_ record: YapVoiceprintSyncRecord) -> String {
        digest([
            record.displayName, "\(record.sampleCount)", "\(record.updatedAt)", "\(record.syncVersion)",
            "\(record.isDeleted)", "\(record.isSelfProfile == true)",
        ], record.embedding)
    }

    /// What this iPhone itself knows of somebody: their name, and what it has learned of them. Not
    /// what came from a Mac, or that would go back and forth for ever.
    private static func ownDigest(_ profile: YapVoiceprintProfile) -> String {
        let own = profile.contributions[profile.id]
        return digest([profile.givenName, "\(own?.sampleCount ?? 0)"], own?.centroid ?? [])
    }

    /// Somebody was taken back here, and was not deleted by name. A Mac that has heard of them keeps
    /// them, and does not bring them back.
    private static func keepOut(_ profile: YapVoiceprintProfile, in state: inout State) {
        let ids = profile.origins
        let isKnown = state.macs?.values.contains { $0.keys.contains { ids.contains(YapVoiceprintProfile.opaqueID($0)) } } ?? false
        if isKnown { bury([profile], in: &state) }
    }

    private static func dropMarks(of ids: Set<String>, in state: inout State) {
        state.macs = state.macs?.mapValues { $0.filter { !ids.contains(YapVoiceprintProfile.opaqueID($0.key)) } }
    }

    /// What this iPhone has that the Mac should hear of: people it has learned more of since, or
    /// renamed. Never a deletion: the Mac's answer says which of those it needs (`tombstones`).
    ///
    /// - Parameters:
    ///   - includingNew: also people the Mac has never heard of. Only after its answer was taken in:
    ///     it may know them by another id.
    ///   - includingYou: the user's own voice as well. Only for a Mac that has none.
    func outgoing(to mac: String, includingNew: Bool, includingYou: Bool) throws -> [YapVoiceprintSyncRecord] {
        let state = try lock.withLock { try self.state() }
        guard state.optedIn else { return [] }
        let marks = state.macs?[mac] ?? [:]
        return state.profiles.compactMap { profile in
            let origins = profile.origins, isYou = YapSpeakerPalette.isYou(profile.givenName)
            // Not under the id of somebody the user made part of them: the Mac may still have the two apart.
            let ids = origins.subtracting(profile.absorbed)
            let known = marks.filter { ids.contains(YapVoiceprintProfile.opaqueID($0.key)) && $0.value.seen != nil }
            let id: String, version: Int
            if known.isEmpty {
                guard includingNew, profile.contributions[profile.id] != nil, !isYou || includingYou else { return nil }
                (id, version) = (profile.id, max(1, (marks[profile.id]?.version ?? 0) + 1))
            } else {
                // The user's own voice is never changed on the Mac from here, and nobody is brought back.
                guard !isYou, !known.values.contains(where: { $0.isSelf == true || $0.isDeleted == true }),
                      let mark = known.first(where: { $0.key == profile.id }) ?? known.min(by: { $0.key < $1.key }),
                      mark.value.own != Self.ownDigest(profile) else { return nil }
                (id, version) = (mark.key, mark.value.version + 1)
            }
            return YapVoiceprintSyncRecord(
                id: id, displayName: profile.givenName, embedding: profile.centroid,
                sampleCount: min(YapVoiceprintSyncRecord.maxSampleCount, profile.sampleCount),
                updatedAt: profile.updatedAt.timeIntervalSince1970,
                syncVersion: min(YapVoiceprintSyncRecord.maxSyncVersion, version), isSelfProfile: isYou ? true : nil
            ).validated()
        }
    }

    /// Writes down what is about to be sent to a Mac. Call it right before.
    func noteSending(_ records: [YapVoiceprintSyncRecord], to mac: String) throws {
        try change { state in
            for record in records where !record.isDeleted {
                guard let profile = Self.holder(of: record.id, in: state) else { continue }
                var mark = state.macs?[mac]?[record.id] ?? MacMark()
                mark.sent = Self.digest(record)
                mark.sentOwn = Self.ownDigest(profile)
                state.macs = state.macs ?? [:]
                state.macs?[mac, default: [:]][record.id] = mark
            }
        }
    }

    private static func holder(of id: String, in state: State) -> YapVoiceprintProfile? {
        let id = YapVoiceprintProfile.opaqueID(id)
        return state.profiles.first { $0.id == id } ?? state.profiles.first { $0.origins.contains(id) }
    }

    /// Works out what a Mac's answer changes here. `nil` when the user has turned Remember Voices
    /// off, or has said nothing about it and the Mac has no voice to offer.
    ///
    /// - Parameter sent: the ids that were in the request this is the answer to.
    func change(from mac: String, answer: [YapVoiceprintSyncRecord], sent: Set<String> = []) throws -> MacChange? {
        let before = try lock.withLock { try state() }
        var change = MacChange(before: before, after: before)
        if !before.optedIn {
            guard before.optedOut != true else { return nil }
            Self.turnOn(&change.after)
        }
        var marks = before.macs?[mac] ?? [:]
        let forgotten = Set(before.forgotten ?? [])
        for record in answer {
            Self.take(record, wasSent: sent.contains(record.id), forgotten, &marks, &change)
        }
        guard before.optedIn || !change.after.profiles.isEmpty else { return nil }
        if marks != before.macs?[mac] ?? [:] {
            change.after.macs = change.after.macs ?? [:]
            change.after.macs?[mac] = marks
        }
        Self.nameEverybody(in: &change.after)
        return change
    }

    private static func take(
        _ record: YapVoiceprintSyncRecord, wasSent: Bool, _ forgotten: Set<String>, _ marks: inout [String: MacMark],
        _ change: inout MacChange
    ) {
        let id = YapVoiceprintProfile.opaqueID(record.id), key = YapVoiceprintProfile.contributorKey(id, syncVersion: 0)
        let current = digest(record), isSelf = record.isSelfProfile == true
        if record.isDeleted {
            // Seen before, so whoever is here was brought back by the user since.
            guard marks[record.id]?.seen != current, let there = holder(of: record.id, in: change.after) else { return }
            marks[record.id] = MacMark(version: record.syncVersion, seen: current, isDeleted: true)
            guard let index = change.after.profiles.firstIndex(where: { $0.id == there.id }) else { return }
            if YapSpeakerPalette.isYou(there.givenName) || there.absorbed.contains(id),
               there.contributions.keys.contains(where: { $0 != key }) {
                // What the user recorded of themselves on this iPhone stays, and so does whoever the
                // user made this one part of.
                guard there.contributions[key] != nil else { return }
                change.after.profiles[index].contributions[key] = nil
                change.after.profiles[index].settle()
                change.result.updated += 1
            } else {
                change.removed.append(change.after.profiles.remove(at: index))
                bury([there], in: &change.after)
            }
            return
        }
        if forgotten.contains(id) {
            // The Mac's user's own voice is theirs to delete, there.
            if !isSelf { change.tombstones.append(record.deleted()) }
            change.result.skippedDeleted += 1
            return
        }
        var mark = marks[record.id] ?? MacMark()
        guard mark.seen != current else {
            change.result.unchanged += 1
            return
        }
        let known = holder(of: record.id, in: change.after)
        if mark.sent == current {
            mark.own = mark.sentOwn
        } else {
            // One named "You" that the Mac does not say is its user's would pass for the user here.
            guard isSelf || !YapSpeakerPalette.isYou(record.displayName),
                  let incoming = YapVoiceprintProfile(
                      id: record.id, displayName: isSelf ? YapPeopleLibrary.selfName : record.displayName, centroid: record.embedding,
                      sampleCount: record.sampleCount, updatedAt: Date(timeIntervalSince1970: record.updatedAt), syncVersion: 0
                  ) else { return }
            if isSelf {
                takeYou(incoming, &change)
            } else {
                if mark.isSelf == true { separate(key, in: &change.after) }
                // Still part of "You": what this iPhone recorded is kept as it is.
                if let holder = holder(of: record.id, in: change.after), YapSpeakerPalette.isYou(holder.givenName) {
                    change.result.conflicts += 1
                    return
                }
                guard let result = try? takeIn([incoming], restoringDeleted: false, in: &change.after) else { return }
                change.result.add(result)
            }
            // Somebody there was no place for is offered again the next time.
            guard let holder = holder(of: record.id, in: change.after), holder.contributions[key] != nil else { return }
            let agreed = wasSent ? mark.sentOwn : mark.own
            let isPending = known.map { mark.seen == nil && !wasSent ? $0.contributions[$0.id] != nil : ownDigest($0) != agreed }
                ?? (holder.contributions[holder.id] != nil)
            mark.own = isPending ? agreed : ownDigest(holder)
        }
        mark.version = record.syncVersion
        mark.seen = current
        mark.isSelf = isSelf ? true : nil
        mark.isDeleted = nil
        marks[record.id] = mark
    }

    /// Takes a voice out of whoever has it, and them too when it was all there was.
    private static func separate(_ key: String, in state: inout State) {
        guard let index = state.profiles.firstIndex(where: { $0.contributions[key] != nil }) else { return }
        state.profiles[index].contributions[key] = nil
        if state.profiles[index].contributions.isEmpty {
            state.profiles.remove(at: index)
        } else {
            state.profiles[index].settle()
        }
    }

    /// The Mac's user's own voice is "You" here, whatever they are called there.
    private static func takeYou(_ incoming: YapVoiceprintProfile, _ change: inout MacChange) {
        guard !change.after.deleted.contains(where: incoming.origins.contains) else {
            change.result.skippedDeleted += 1
            return
        }
        func isYou(_ profile: YapVoiceprintProfile) -> Bool { YapSpeakerPalette.isYou(profile.givenName) }
        let there = change.after.profiles.firstIndex { $0.origins.contains(incoming.id) }
        guard let you = change.after.profiles.firstIndex(where: isYou) else {
            if let there {
                // Known under their name, from a Mac that did not say yet that it is the user.
                change.after.profiles[there] = joined(change.after.profiles[there], incoming)
                change.after.profiles[there].givenName = incoming.givenName
                change.after.profiles[there].named = incoming.named
                change.result.updated += 1
            } else if change.after.profiles.count < profileLimit {
                change.after.profiles.append(incoming)
                change.result.added += 1
            } else {
                change.result.overLimit += 1
            }
            return
        }
        let isKnown = change.after.profiles[you].origins.contains(incoming.id)
        // Not a voice that is nothing like what the user recorded here.
        guard isKnown || change.after.profiles[you].ownContribution.map({
            YapVoiceprintMath.similarity($0.centroid, incoming.centroid) >= outlierSimilarity
        }) ?? true else {
            change.result.conflicts += 1
            return
        }
        var next = change.after.profiles[you]
        if let there, there != you { next.absorb(change.after.profiles[there]) }
        next.take(incoming.contributions)
        next.settle()
        next.updatedAt = max(next.updatedAt, incoming.updatedAt)
        change.after.profiles[you] = next
        change.result.updated += 1
        if let there, there != you { change.after.profiles.remove(at: there) }
    }

    /// Makes a change that was worked out before. `false`, and nothing changed, when something else
    /// has been since: the next sync works it out anew.
    func commit(_ change: MacChange) throws -> Bool {
        try self.change { state in
            guard state == change.before else { return false }
            state = change.after
            return true
        }
    }

    // MARK: State

    private static func index(named name: String, in state: State) -> Int? {
        let key = YapVoiceprintProfile.nameKey(name)
        return state.profiles.firstIndex { YapVoiceprintProfile.nameKey($0.displayName) == key }
    }

    private static func stamp(_ profile: inout YapVoiceprintProfile, now: Date) {
        // Never back: a change made after the clock was set back is still the later one.
        profile.updatedAt = max(profile.updatedAt, YapVoiceprintProfile.wholeSeconds(now))
        profile.syncVersion = profile.syncVersion == .max ? .max : profile.syncVersion + 1
    }

    private static func bury(_ profiles: [YapVoiceprintProfile], in state: inout State) {
        for id in profiles.flatMap({ $0.origins.sorted() }) where !state.deleted.contains(id) {
            state.deleted.append(id)
        }
        state.deleted.removeFirst(max(0, state.deleted.count - deletedLimit))
    }

    private static func forgetEverybody(in state: inout State) {
        bury(state.profiles, in: &state)
        state.profiles = []
    }

    private var directory: URL { fileURL.deletingLastPathComponent() }

    /// Runs `body`, and throws what went wrong on disk as an error of this store.
    private static func reportingProblems<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as YapVoiceprintError {
            throw error
        } catch YapPrivateFolder.Problem.link {
            throw YapVoiceprintError.storageCorrupt
        } catch {
            throw YapVoiceprintError.storageUnavailable
        }
    }

    /// The state, read from disk the first time; where it is kept is looked at every time.
    /// Only when there is no file is nobody known. One that cannot be read or understood
    /// throws, and is tried again the next time: taking that for "nobody" would write an empty
    /// file over everybody.
    private func state() throws -> State {
        try Self.reportingProblems {
            let folder = try YapPrivateFolder.open(directory)
            _ = try folder?.file(Self.fileName)
            if let loaded { return loaded }
            var state = State()
            if let data = try folder?.read(Self.fileName, protection: .unlessOpen) {
                guard var read = try? JSONDecoder().decode(State.self, from: data) else { throw YapVoiceprintError.storageCorrupt }
                read.settleFormat()
                // Before it was written down who had turned it off, only the user could have.
                if !read.optedIn, read.optedOut == nil { read.optedOut = true }
                state = read
            }
            loaded = state
            return state
        }
    }

    /// Changes the state and the file together: when the file cannot be written, or `body`
    /// throws, neither has changed.
    @discardableResult
    private func change<T>(_ body: (inout State) throws -> T) throws -> T {
        try lock.withLock {
            let before = try state()
            var after = before
            let value = try body(&after)
            Self.nameEverybody(in: &after)
            guard after != before else { return value }
            try Self.reportingProblems { try write(after) }
            loaded = after
            return value
        }
    }

    private func write(_ state: State) throws {
        let data = try JSONEncoder().encode(state)
        guard let folder = try YapPrivateFolder.open(directory, creating: true) else { throw YapPrivateFolder.Problem.unusable }
        // They hold voices too, perhaps of somebody who is being deleted.
        try folder.removeDrafts(of: Self.fileName)
        // On the folder: a write replaces the file, and what was set on it.
        try? folder.excludeFromBackup()
        try folder.write(data, to: Self.fileName, protection: .unlessOpen)
    }
}
