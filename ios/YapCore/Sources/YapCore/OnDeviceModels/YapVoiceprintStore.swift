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
//   - nothing is stored, learned or matched until the user opts in, and opting out deletes
//     every voice;
//   - a voice that could be two people is nobody's: it stays unlabeled;
//   - somebody who was deleted is not brought back by the next sync with the Mac;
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
        return .success(raw.map { Float(Double($0) / length) })
    }

    /// The cosine of the angle between two embeddings of any length, -1 to 1. `nil` when
    /// either cannot be used.
    public static func cosine(_ a: [Float], _ b: [Float]) -> Float? {
        guard case .success(let first) = validated(a), case .success(let second) = validated(b) else { return nil }
        return unitCosine(first, second)
    }

    /// The same for two that are known to be of unit length.
    static func unitCosine(_ a: [Float], _ b: [Float]) -> Float {
        var dot = 0.0
        for index in 0..<min(a.count, b.count) { dot += Double(a[index]) * Double(b[index]) }
        return Float(min(1, max(-1, dot)))
    }

    /// The weighted average of two unit vectors, at unit length. `nil` when they cancel out.
    static func blend(_ a: [Float], weight aWeight: Double, _ b: [Float], weight bWeight: Double) -> [Float]? {
        guard a.count == b.count else { return nil }
        let sum = a.indices.map { Float(Double(a[$0]) * aWeight + Double(b[$0]) * bWeight) }
        return try? validated(sum).get()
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
    public internal(set) var displayName: String
    /// 256 numbers, at unit length. Empty only in a copy redacted for Privacy Lock.
    public internal(set) var centroid: [Float]
    /// How many confirmed voiceprints the centroid is the average of.
    public internal(set) var sampleCount: Int
    /// What they were heard talking about, the latest first.
    public internal(set) var heardTopics: [String]
    /// In whole seconds, as the Mac writes it.
    public internal(set) var updatedAt: Date
    /// Goes up by one with every change. 0 for a profile from a Mac, which does not count.
    public internal(set) var syncVersion: Int
    /// Profiles of the same person made elsewhere that have been added to this one, and how
    /// many samples of their own each brought, so that none is ever counted twice.
    var absorbed: [String: Int]

    static let sampleCountLimit = 1_000_000

    /// Whose samples are in this profile: its own, and those of every profile in it.
    var contributions: [String: Int] {
        var all = absorbed
        all[id] = max(0, sampleCount - absorbed.values.reduce(0, +))
        return all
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
        self.centroid = unit
        self.sampleCount = min(Self.sampleCountLimit, max(1, sampleCount))
        self.heardTopics = Self.topics(heardTopics)
        self.updatedAt = Self.wholeSeconds(updatedAt)
        self.syncVersion = max(0, syncVersion)
        self.absorbed = [:]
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
        copy.centroid = []
        copy.heardTopics = []
        copy.absorbed = [:]
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName = "name"
        case centroid, sampleCount, heardTopics, updatedAt, syncVersion, modelVersion, absorbed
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
                  sampleCount: (try? c.decodeIfPresent(Int.self, forKey: .sampleCount)) ?? 1,
                  heardTopics: (try? c.decodeIfPresent([String].self, forKey: .heardTopics)) ?? [],
                  updatedAt: (try? c.decodeIfPresent(String.self, forKey: .updatedAt))
                      .flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date(timeIntervalSince1970: 0),
                  syncVersion: (try? c.decodeIfPresent(Int.self, forKey: .syncVersion)) ?? 0
              ) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a usable voiceprint"))
        }
        self = profile
        let others = (try? c.decodeIfPresent([String: Int].self, forKey: .absorbed)) ?? [:]
        for (id, count) in others { absorbed[Self.opaqueID(id)] = min(Self.sampleCountLimit, max(0, count)) }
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
        if !absorbed.isEmpty { try c.encode(absorbed, forKey: .absorbed) }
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
}

public final class YapVoiceprintStore: @unchecked Sendable {
    public static let fileName = "voiceprints.json"
    public static let profileLimit = 200
    /// A sample counts for no less than one part in this many, so a voice that changes over
    /// the years is followed. The Mac keeps as many samples of a person.
    public static let maxCentroidWeight = 24
    /// Under this, a sample is not the voice of somebody with two or more samples. The Mac's
    /// `outlierEnrollCosine`.
    public static let outlierSimilarity: Float = 0.55
    static let deletedLimit = 1_000

    private struct State: Codable, Equatable {
        var optedIn = false
        var profiles: [YapVoiceprintProfile] = []
        /// Ids of people who were deleted, oldest first. Ids only: not who they were.
        var deleted: [String] = []

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            optedIn = try c.decodeIfPresent(Bool.self, forKey: .optedIn) ?? false
            profiles = (try c.decodeIfPresent([YapVoiceprintProfile.Lossy].self, forKey: .profiles) ?? []).compactMap(\.profile)
            deleted = try c.decodeIfPresent([String].self, forKey: .deleted) ?? []
        }
    }

    public let fileURL: URL
    private let policy: YapVoiceprintMatchPolicy
    private let lock = NSLock()
    /// `nil` until the file has been read.
    private var loaded: State?

    /// - Parameter directory: a folder of its own in Yap's container. It is kept out of
    ///   backups, so the voices stay on this iPhone.
    public init(directory: URL, policy: YapVoiceprintMatchPolicy = .strict) {
        self.fileURL = directory.appendingPathComponent(Self.fileName, isDirectory: false)
        self.policy = policy
    }

    // MARK: Opting in

    public var isOptedIn: Bool {
        lock.withLock { (try? state())?.optedIn ?? false }
    }

    public func optIn() throws {
        try change { $0.optedIn = true }
    }

    /// Stops matching and learning, and deletes every voice unless told to keep them.
    public func optOut(keepingProfiles: Bool = false) throws {
        try change { state in
            state.optedIn = false
            if !keepingProfiles { Self.forgetEverybody(in: &state) }
        }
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
        guard let state = lock.withLock({ try? self.state() }), state.optedIn else { return .unlabeled(.notOptedIn) }
        guard case .success(let unit) = YapVoiceprintMath.validated(embedding) else { return .unlabeled(.invalidEmbedding) }

        var best: (profile: YapVoiceprintProfile, similarity: Float)?
        var second: Float = -1
        for profile in state.profiles {
            let similarity = YapVoiceprintMath.unitCosine(unit, profile.centroid)
            if let current = best, similarity <= current.similarity {
                second = max(second, similarity)
            } else {
                second = best?.similarity ?? second
                best = (profile, similarity)
            }
        }
        guard let best else { return .unlabeled(.nobodyKnown) }
        // Float rounding must not decide a voice that is exactly on the line.
        let rounding: Float = 1e-5
        guard best.similarity >= policy.threshold - rounding else { return .unlabeled(.belowThreshold) }
        guard state.profiles.count == 1 || best.similarity - second >= policy.margin - rounding else {
            return .unlabeled(.ambiguous)
        }
        return .matched(YapVoiceprintMatch(
            profileID: best.profile.id,
            label: privacyLockEnabled ? YapSpeakerLabel.unknown : best.profile.displayName,
            similarity: best.similarity
        ))
    }

    // MARK: Learning

    /// The user said whose voice this is. Someone new is remembered; for someone known the
    /// voiceprint joins the average of theirs.
    @discardableResult
    public func confirm(
        name: String, embedding: [Float], heardTopics: [String] = [], now: Date = Date()
    ) throws -> YapVoiceprintConfirmation {
        guard let name = YapVoiceprintProfile.usableName(name) else { throw YapVoiceprintError.invalidName }
        let unit: [Float]
        switch YapVoiceprintMath.validated(embedding) {
        case .success(let vector): unit = vector
        case .failure(let problem): throw YapVoiceprintError.invalidEmbedding(problem)
        }
        return try change { state in
            guard state.optedIn else { throw YapVoiceprintError.notOptedIn }
            guard let index = Self.index(named: name, in: state) else {
                guard state.profiles.count < Self.profileLimit else { throw YapVoiceprintError.tooManySpeakers }
                guard let profile = YapVoiceprintProfile(
                    displayName: name, centroid: unit, heardTopics: heardTopics, updatedAt: now
                ) else { throw YapVoiceprintError.invalidName }
                state.profiles.append(profile)
                return .created(profile)
            }
            var profile = state.profiles[index]
            let isOutlier = profile.sampleCount >= 2
                && YapVoiceprintMath.unitCosine(unit, profile.centroid) < Self.outlierSimilarity
            guard !isOutlier, let centroid = YapVoiceprintMath.blend(
                profile.centroid, weight: Double(min(profile.sampleCount, Self.maxCentroidWeight - 1)), unit, weight: 1
            ) else { return .keptOut(profile) }
            profile.centroid = centroid
            profile.sampleCount += 1
            profile.heardTopics = YapVoiceprintProfile.topics(heardTopics + profile.heardTopics)
            Self.stamp(&profile, now: now)
            state.profiles[index] = profile
            return .updated(profile)
        }
    }

    public func rename(id: String, to newName: String, now: Date = Date()) throws {
        guard let name = YapVoiceprintProfile.usableName(newName) else { throw YapVoiceprintError.invalidName }
        try change { state in
            guard let index = state.profiles.firstIndex(where: { $0.id == id }) else { throw YapVoiceprintError.unknownSpeaker }
            if let other = Self.index(named: name, in: state), other != index { throw YapVoiceprintError.nameTaken }
            guard state.profiles[index].displayName != name else { return }
            state.profiles[index].displayName = name
            Self.stamp(&state.profiles[index], now: now)
        }
    }

    // MARK: Forgetting

    /// Deletes a person: their voice, name and topics. Works whether or not the user is
    /// still opted in. Returns `false` when there was nobody with that id.
    @discardableResult
    public func delete(id: String) throws -> Bool {
        try change { state in
            guard let index = state.profiles.firstIndex(where: { $0.id == id }) else { return false }
            Self.bury([state.profiles.remove(at: index)], in: &state)
            return true
        }
    }

    public func deleteAll() throws {
        try change { Self.forgetEverybody(in: &$0) }
    }

    // MARK: Syncing with the Mac

    /// Takes in the profiles of a paired Mac or another iPhone. Doing it twice is the same
    /// as doing it once.
    ///
    /// - The same id is the same profile: the later version is kept, whole.
    /// - The same name under another id is the same person when the voices agree. Their
    ///   samples are added to this iPhone's, which keeps its id.
    /// - Somebody deleted here stays deleted, unless `restoringDeleted`.
    @discardableResult
    public func merge(
        remote: [YapVoiceprintProfile], restoringDeleted: Bool = false, now: Date = Date()
    ) throws -> YapVoiceprintMergeResult {
        try change { state in
            guard state.optedIn else { throw YapVoiceprintError.notOptedIn }
            var result = YapVoiceprintMergeResult()
            for incoming in remote {
                // A redacted copy has no voice in it.
                guard incoming.centroid.count == YapVoiceprintMath.dimension else { continue }
                // Deleted here, or made there from the voice of somebody who was.
                let contributors = incoming.contributions
                if state.deleted.contains(where: { contributors[$0] != nil }) {
                    guard restoringDeleted else {
                        result.skippedDeleted += 1
                        continue
                    }
                    state.deleted.removeAll { contributors[$0] != nil }
                }
                if let index = state.profiles.firstIndex(where: { $0.id == incoming.id }) {
                    Self.replace(index, with: incoming, in: &state, result: &result)
                } else if let index = state.profiles.firstIndex(where: { $0.absorbed[incoming.id] != nil || contributors[$0.id] != nil })
                            ?? Self.index(named: incoming.displayName, in: state) {
                    Self.absorb(incoming, into: index, in: &state, now: now, result: &result)
                } else if state.profiles.count >= Self.profileLimit {
                    result.overLimit += 1
                } else {
                    state.profiles.append(incoming)
                    result.added += 1
                }
            }
            return result
        }
    }

    private static func isNewer(_ a: YapVoiceprintProfile, than b: YapVoiceprintProfile) -> Bool {
        // The Mac does not count versions; there the date says.
        if a.syncVersion > 0, b.syncVersion > 0, a.syncVersion != b.syncVersion { return a.syncVersion > b.syncVersion }
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.sampleCount > b.sampleCount
    }

    private static func replace(
        _ index: Int, with incoming: YapVoiceprintProfile, in state: inout State, result: inout YapVoiceprintMergeResult
    ) {
        let current = state.profiles[index]
        guard isNewer(incoming, than: current) else {
            result.unchanged += 1
            return
        }
        var next = incoming
        next.syncVersion = max(incoming.syncVersion, current.syncVersion)
        // The Mac has no topics to send, which is not the same as there being none.
        if next.heardTopics.isEmpty { next.heardTopics = current.heardTopics }
        // Renamed over there to what somebody else is called here.
        if let other = Self.index(named: next.displayName, in: state), other != index {
            next.displayName = current.displayName
        }
        state.profiles[index] = next
        result.updated += 1
    }

    private static func absorb(
        _ incoming: YapVoiceprintProfile, into index: Int, in state: inout State, now: Date,
        result: inout YapVoiceprintMergeResult
    ) {
        var profile = state.profiles[index]
        // Only what this profile has not counted: not its own samples coming back, and not
        // those of a third device that reached both.
        let theirs = incoming.contributions.filter { $0.key != profile.id }
        let fresh = theirs.reduce(0) { $0 + max(0, $1.value - (profile.absorbed[$1.key] ?? 0)) }
        guard fresh > 0 else {
            result.unchanged += 1
            return
        }
        guard YapVoiceprintMath.unitCosine(profile.centroid, incoming.centroid) >= outlierSimilarity,
              let centroid = YapVoiceprintMath.blend(
                  profile.centroid, weight: Double(min(profile.sampleCount, maxCentroidWeight)),
                  incoming.centroid, weight: Double(min(fresh, maxCentroidWeight))
              ) else {
            result.conflicts += 1
            return
        }
        profile.centroid = centroid
        profile.sampleCount += fresh
        profile.absorbed.merge(theirs) { max($0, $1) }
        profile.heardTopics = YapVoiceprintProfile.topics(profile.heardTopics + incoming.heardTopics)
        stamp(&profile, now: now)
        state.profiles[index] = profile
        result.updated += 1
    }

    // MARK: State

    private static func index(named name: String, in state: State) -> Int? {
        state.profiles.firstIndex { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
    }

    private static func stamp(_ profile: inout YapVoiceprintProfile, now: Date) {
        profile.updatedAt = YapVoiceprintProfile.wholeSeconds(now)
        profile.syncVersion = profile.syncVersion == .max ? .max : profile.syncVersion + 1
    }

    private static func bury(_ profiles: [YapVoiceprintProfile], in state: inout State) {
        for id in profiles.flatMap({ [$0.id] + $0.absorbed.keys.sorted() }) where !state.deleted.contains(id) {
            state.deleted.append(id)
        }
        state.deleted.removeFirst(max(0, state.deleted.count - deletedLimit))
    }

    private static func forgetEverybody(in state: inout State) {
        bury(state.profiles, in: &state)
        state.profiles = []
    }

    /// The state, read from disk the first time. Throws when the file is there and cannot be
    /// read, and is tried again the next time: taking that for "nobody is known" would write
    /// an empty file over everybody.
    private func state() throws -> State {
        if let loaded { return loaded }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            loaded = State()
            return State()
        } catch {
            throw YapVoiceprintError.storageUnavailable
        }
        let state = (try? JSONDecoder().decode(State.self, from: data)) ?? State()
        loaded = state
        return state
    }

    /// Changes the state and the file together: when the file cannot be written, or `body`
    /// throws, neither has changed.
    @discardableResult
    private func change<T>(_ body: (inout State) throws -> T) throws -> T {
        try lock.withLock {
            let before = try state()
            var after = before
            let value = try body(&after)
            guard after != before else { return value }
            do {
                try write(after)
            } catch {
                throw YapVoiceprintError.storageUnavailable
            }
            loaded = after
            return value
        }
    }

    private func write(_ state: State) throws {
        var directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        // On the folder: an atomic write replaces the file, and what was set on it.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        try JSONEncoder().encode(state).write(
            to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }
}
